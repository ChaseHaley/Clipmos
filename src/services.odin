package main

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:thread"
import "core:time"
import "clipmos:buffer"
import "clipmos:config"
import "clipmos:events"
import "clipmos:games"
import "clipmos:gsi"
import "clipmos:montage"
import "clipmos:process"
import "clipmos:recorder"
import "clipmos:timeline"
import "cosmos:host"

// Edits to events.json, montage.json and config.json are written once they have been quiet this long, so a
// burst of GSI events or slider drags costs one write.
SERVICES_SAVE_DEBOUNCE_MS :: 1000
// How often the saved-clips folder is listed again (spec-buffer-ui 8: the prototype polled every 3 s).
SERVICES_CLIPS_EVERY_MS :: 3000

// A save that waits until its edits have been quiet for SERVICES_SAVE_DEBOUNCE_MS.
Debounced :: struct {
	pending: bool,
	at:      i64,
}

// Marks an edit at `now`; the save comes due SERVICES_SAVE_DEBOUNCE_MS after the last one.
debounce_touch :: proc(d: ^Debounced, now: i64) {
	d.pending = true
	d.at = now + SERVICES_SAVE_DEBOUNCE_MS
}

// Whether the save is due at `now`; true once per run of edits, which it then clears.
debounce_due :: proc(d: ^Debounced, now: i64) -> bool {
	if !d.pending || now < d.at {return false}
	d.pending = false
	return true
}

/*
The background services and the UI thread's side of them: the recorder thread and the GSI server (started
only when the app runs with services; headless tests run without them), the latest recorder snapshot and GSI
status, the inbox batches drained each pass, the debounced saves of the JSON files, the clips refresh timer,
and the CS2 GSI installer, which runs on a short thread of its own because finding Steam reads the registry
and the disk. The installer runs once at startup when cs2.exe is watched (writing the cfg only when missing
or stale) and again on every click of Install.
*/
Services :: struct {
	waker:            host.Waker,
	recorder_service: recorder.Service,
	recorder_running: bool,
	gsi_server:       gsi.Server,
	// Whether the GSI server was started; it then posts its status, a bind error included, until stopped.
	gsi_started:      bool,
	// The latest recorder snapshot, owned (a deep copy).
	snapshot:         Maybe(recorder.Snapshot),
	gsi_status:       gsi.Status,
	recorder_batch:   [dynamic]recorder.Message,
	gsi_batch:        [dynamic]gsi.Message,
	events_save:      Debounced,
	// The montage revision montage.json holds and the revision services_poll last saw.
	montage_saved:    u64,
	montage_seen:     u64,
	montage_save:     Debounced,
	// config.json edits that need no service (the Buffer view's volume), written when quiet.
	config_save:      Debounced,
	clips_at:         i64,
	// Set whenever the events or the buffer span change, so services_poll rebuilds a.sessions once.
	sessions_dirty:   bool,
	// Delete-session replies the recorder still owes; each one rescans the buffer when it lands.
	deletes_pending:  int,
	install:          Services_Install,
}

// What Clipmos knows of the CS2 GSI cfg: no run finished yet, a run going, or what the last run found
// (no CS2 cfg folder, so CS2 is taken as not installed; the cfg in place; the install failed).
Gsi_Install_State :: enum {
	Unknown,
	Running,
	No_Cs2,
	Installed,
	Failed,
}

// The installer thread and the inbox its one result comes back through. `auto` marks the startup run,
// which only writes a missing or stale cfg and stays quiet when there is nothing to do.
Services_Install :: struct {
	thread:  ^thread.Thread,
	port:    int,
	auto:    bool,
	results: host.Inbox(Services_Install_Result),
	state:   Gsi_Install_State,
}

// The installer's outcome and its toast text (owned).
Services_Install_Result :: struct {
	message: string,
	outcome: gsi.Ensure_Outcome,
}

/*
Starts the services when the app runs with them: fills in the OBS settings a fresh install lacks, then
starts the recorder service and the GSI server. A GSI port that cannot be bound leaves the app running: the
server posts a status whose bind_error the top bar shows. With cs2.exe among the watched games, the
installer then makes sure CS2's GSI cfg is installed and current.
*/
services_init :: proc(a: ^App) {
	s := &a.services
	s.waker = host.waker_platform(&a.desktop)
	s.recorder_batch = make([dynamic]recorder.Message)
	s.gsi_batch = make([dynamic]gsi.Message)
	s.sessions_dirty = true
	host.inbox_init(&s.install.results, s.waker)
	a.sessions = make([dynamic]events.Session_Block)
	a.clips = make([dynamic]buffer.Clip)
	if !a.options.services {return}
	onboarding_autodetect(a)
	settings := services_recorder_settings(&a.config)
	cache_file := a.paths.probe_cache_file
	kept := a.kept[:]
	s.recorder_running = recorder.service_start(&s.recorder_service, settings, cache_file, s.waker, {}, kept)
	if !s.recorder_running {
		notify(a, .Error, "Could not start the recorder service")
	}
	s.gsi_started = true
	if !gsi.server_start(&s.gsi_server, a.config.gsi_port, a.config.multikill_window_secs, s.waker) {
		log.error("could not start the GSI listener thread")
	}
	if games.watches(a.config.watched_games[:], config.DEFAULT_WATCHED_GAME) {
		services_install_gsi(a, auto = true)
	}
}

/*
Stops the services, writes any pending events.json, montage.json and config.json, and frees what services
own: the snapshot, the GSI status, the sessions and the clips list.
*/
services_destroy :: proc(a: ^App) {
	s := &a.services
	// The GSI port goes first: stopping the recorder can wait on OBS, and a Clipmos started meanwhile
	// needs the port.
	gsi.server_stop(&s.gsi_server)
	s.gsi_started = false
	if s.recorder_running {
		recorder.service_stop(&s.recorder_service)
		s.recorder_running = false
	}
	if s.install.thread != nil {
		thread.join(s.install.thread)
		thread.destroy(s.install.thread)
		s.install.thread = nil
	}
	host.inbox_destroy(&s.install.results, services_install_result_destroy)
	obs_setup_destroy(a)
	if a.event_store.changed {_ = events.store_save(&a.event_store)}
	if a.montage.revision != s.montage_saved {_ = montage.montage_save(a.montage, a.paths.montage_file)}
	if s.config_save.pending {_, _ = config.config_save(a.config, a.paths)}

	for &m in s.recorder_batch {recorder.message_destroy(&m)}
	delete(s.recorder_batch)
	for &m in s.gsi_batch {gsi.message_destroy(&m)}
	delete(s.gsi_batch)
	services_snapshot_drop(a)
	status: gsi.Message = s.gsi_status
	gsi.message_destroy(&status)
	events.sessions_destroy(&a.sessions)
	buffer.clips_destroy(&a.clips)
	s^ = {}
}

/*
Drains the recorder, GSI and installer inboxes, rebuilds the sessions when their inputs changed,
refreshes the clips list every 3 s, and writes events.json, montage.json and config.json once their edits
have been quiet for a second.
*/
services_poll :: proc(a: ^App) {
	s := &a.services
	now := services_now_ms(a)
	if s.recorder_running {
		_ = host.inbox_take(recorder.service_inbox(&s.recorder_service), &s.recorder_batch)
		for &m in s.recorder_batch {
			services_recorder_message(a, &m)
			recorder.message_destroy(&m)
		}
		if len(s.recorder_batch) > 0 {a.dirty = true}
		clear(&s.recorder_batch)
	}
	if s.gsi_started {
		_ = host.inbox_take(gsi.server_inbox(&s.gsi_server), &s.gsi_batch)
		for &m in s.gsi_batch {
			services_gsi_message(a, &m)
			gsi.message_destroy(&m)
		}
		if len(s.gsi_batch) > 0 {a.dirty = true}
		clear(&s.gsi_batch)
	}
	services_install_poll(a)

	if s.sessions_dirty {services_rebuild_sessions(a, now)}
	if now >= s.clips_at {
		services_refresh_clips(a)
		// Without footage the open session ends at the wall clock, so it moves with the clips poll.
		if len(services_segments(a)) == 0 {services_rebuild_sessions(a, now)}
	}

	if a.event_store.changed && !s.events_save.pending {debounce_touch(&s.events_save, now)}
	if debounce_due(&s.events_save, now) && !events.store_save(&a.event_store) {
		notify(a, .Error, "Could not save events.json")
	}
	if a.montage.revision != s.montage_seen {
		s.montage_seen = a.montage.revision
		debounce_touch(&s.montage_save, now)
	}
	if debounce_due(&s.montage_save, now) && a.montage.revision != s.montage_saved {
		if montage.montage_save(a.montage, a.paths.montage_file) {
			s.montage_saved = a.montage.revision
		} else {
			notify(a, .Error, "Could not save montage.json")
		}
	}
	if debounce_due(&s.config_save, now) {
		if message, ok := config.config_save(a.config, a.paths); !ok {
			notify(a, .Error, fmt.tprintf("Failed to save settings: %s", message))
		}
	}
}

// Called after a config field that only the UI uses changes (the Buffer view's volume and mute, the event
// filter): config.json is written silently once changes stop for a second.
services_config_changed :: proc(a: ^App) {
	debounce_touch(&a.services.config_save, services_now_ms(a))
}

/*
Makes `c` the settings: clamped, its folders checked, saved, then handed to the recorder and the GSI
server; the clips list follows a changed clips folder and an open Settings panel shows the new values. On
failure nothing changes and `message` says why, a static sentence.
*/
@(require_results)
services_apply_config :: proc(a: ^App, c: config.Config) -> (message: string, ok: bool) {
	next := config.config_clone(c)
	config.config_clamp(&next)
	if message, ok = config.config_check_dirs(next); ok {
		message, ok = config.config_save(next, a.paths)
	}
	if !ok {
		config.config_destroy(&next)
		return
	}
	old := a.config
	a.config = next
	// The whole config was just written, so a pending UI-only save has nothing left to do.
	a.services.config_save.pending = false
	s := &a.services
	if s.recorder_running {
		recorder.service_post(&s.recorder_service, recorder.Cmd_Settings{services_recorder_settings(&a.config)})
	}
	if s.gsi_started {gsi.server_set_window(&s.gsi_server, a.config.multikill_window_secs)}
	services_refresh_clips(a)
	settings_config_changed(a, &old)
	config.config_destroy(&old)
	return "", true
}

// What the recorder reads of `c`, borrowing its strings.
@(private = "file")
services_recorder_settings :: proc(c: ^config.Config) -> recorder.Settings {
	return {
		obs_host = c.obs_host,
		obs_port = c.obs_port,
		obs_password = c.obs_password,
		obs_exe_path = c.obs_exe_path,
		buffer_dir = c.buffer_dir,
		rolling_minutes = c.rolling_minutes,
		segment_seconds = c.segment_seconds,
		auto_record = c.auto_record,
		auto_launch_obs = c.auto_launch_obs,
		use_clipmos_obs_profile = c.use_clipmos_obs_profile,
		auto_stop_delay_secs = c.auto_stop_delay_secs,
		watched_games = c.watched_games[:],
	}
}

// The latest recorder snapshot; nil before the first.
services_snapshot :: proc(a: ^App) -> ^recorder.Snapshot {
	if snapshot, ok := &a.services.snapshot.?; ok {return snapshot}
	return nil
}

// Connect OBS when it is offline, otherwise disconnect; the recorder answers a connect with the toast.
services_connect_toggle :: proc(a: ^App) {
	s := &a.services
	if !s.recorder_running {return}
	if snapshot := services_snapshot(a); snapshot != nil && snapshot.obs.connected {
		recorder.service_post(&s.recorder_service, recorder.Cmd_Disconnect{})
		notify(a, .Info, "Disconnected from OBS")
	} else {
		recorder.service_post(&s.recorder_service, recorder.Cmd_Connect{})
	}
}

// Start or stop the rolling buffer; only while OBS is connected (E28).
services_record_toggle :: proc(a: ^App) {
	s := &a.services
	snapshot := services_snapshot(a)
	if !s.recorder_running || snapshot == nil || !snapshot.obs.connected {return}
	if snapshot.obs.recording {
		recorder.service_post(&s.recorder_service, recorder.Cmd_Stop{})
	} else {
		recorder.service_post(&s.recorder_service, recorder.Cmd_Start{})
	}
}

/*
Arms or pauses auto-record. The config is the source of truth for the toggle's next value (E14), so it
is saved here at once rather than waiting for the recorder's next snapshot; arming clears a suppression.
*/
services_set_auto :: proc(a: ^App, enabled: bool) {
	c := config.config_clone(a.config, context.temp_allocator)
	c.auto_record = enabled
	if message, ok := services_apply_config(a, c); !ok {
		notify(a, .Error, message)
		return
	}
	notify(a, .Success, enabled ? "Auto-Record armed for watched games" : "Auto-Record paused")
}

// Clears the rolling buffer; the recorder deletes the files and replies with Cleared (events reset there).
services_clear_buffer :: proc(a: ^App) {
	if !a.services.recorder_running {return}
	recorder.service_post(&a.services.recorder_service, recorder.Cmd_Clear_Buffer{})
}

// Finalizes the segment being recorded now (used before exporting a range that reaches into it).
services_split_now :: proc(a: ^App) {
	if !a.services.recorder_running {return}
	recorder.service_post(&a.services.recorder_service, recorder.Cmd_Split_Now{})
}

// Asks for a fresh buffer scan and lists the clips folder again.
services_refresh :: proc(a: ^App) {
	if a.services.recorder_running {recorder.service_post(&a.services.recorder_service, recorder.Cmd_Rescan{})}
	services_refresh_clips(a)
}

// Lists the saved clips folder (one directory listing, cheap enough for the UI thread), newest first.
services_refresh_clips :: proc(a: ^App) {
	buffer.clips_destroy(&a.clips)
	a.clips = buffer.list_clips(a.config.clips_dir)
	a.dirty = true
	a.services.clips_at = services_now_ms(a) + SERVICES_CLIPS_EVERY_MS
}

services_open_folder :: proc(a: ^App, path: string) {
	if err := process.start_detached([]string{"explorer.exe", path}, "", .Normal); err != .None {
		notify(a, .Error, fmt.tprintf("Could not open %s", path))
	}
}

// The buffer segments of the latest snapshot, oldest first; empty before the first snapshot.
services_segments :: proc(a: ^App) -> []buffer.Segment {
	snapshot := services_snapshot(a)
	if snapshot == nil {return nil}
	return snapshot.buffer.segments[:]
}

/*
The events the Events list shows (spec-buffer-ui 5.2): visible against the buffer span (E11) and matching
the filter chip, oldest first, from every session wherever the playhead is. The slice is allocated with
`allocator`; its strings borrow from the store.
*/
services_scoped_events :: proc(a: ^App, allocator := context.temp_allocator) -> []events.Event {
	return services_events_between(a, a.buf.hidden_events, min(i64), max(i64), allocator)
}

// The scoped events in the categories `hidden` leaves showing that lie on the timeline's track, oldest
// first: the markers (with the filter) and the jump keys (jump_events).
services_track_events :: proc(
	a: ^App,
	hidden: events.Hidden,
	allocator := context.temp_allocator,
) -> []events.Event {
	first, last, ok := timeline.track_span(a.track)
	if !ok {return nil}
	return services_events_between(a, hidden, first, last, allocator)
}

// The scoped events (services_scoped_events) in the categories `hidden` leaves showing between `first_ms`
// and `last_ms`, oldest first. The Buffer timeline's and the Editor's markers both show these.
services_events_between :: proc(
	a: ^App,
	hidden: events.Hidden,
	first_ms, last_ms: i64,
	allocator: runtime.Allocator,
) -> []events.Event {
	segments := services_segments(a)
	has_buffer := len(segments) > 0
	oldest, newest: i64
	if has_buffer {
		snapshot := services_snapshot(a)
		oldest, newest = snapshot.buffer.oldest_ms, snapshot.buffer.newest_ms
	}
	all := a.event_store.events[:]
	// The store is sorted by time; start at the first event in range.
	first, past := 0, len(all)
	for first < past {
		mid := (first + past) / 2
		if all[mid].timestamp_ms < first_ms {first = mid + 1} else {past = mid}
	}
	scoped := make([dynamic]events.Event, allocator)
	for e in all[first:] {
		if e.timestamp_ms > last_ms {break}
		if !events.filter_match(e.kind, hidden) {continue}
		if !events.event_visible(e, oldest, newest, has_buffer) {continue}
		append(&scoped, e)
	}
	return scoped[:]
}

// The wall clock in Unix epoch milliseconds, from the app clock so headless tests can step it. Unlike
// a.now_ms it is current outside the frame build too.
services_now_ms :: proc(a: ^App) -> i64 {
	return time.time_to_unix_nano(host.clock_wall(&a.clock)) / i64(time.Millisecond)
}

/*
Writes the CS2 GSI cfg on a short thread (it searches the registry and Steam libraries) and toasts the
result when it comes back: `auto`, the startup run, only writes a missing or stale cfg and stays quiet when
there is nothing to do; otherwise the cfg is always written. A call while an install runs is ignored.
*/
services_install_gsi :: proc(a: ^App, auto: bool) {
	install := &a.services.install
	if install.thread != nil {return}
	install.port = a.config.gsi_port
	install.auto = auto
	install.thread = thread.create(services_install_run)
	if install.thread == nil {
		notify(a, .Error, "Could not start the CS2 GSI installer")
		return
	}
	install.state = .Running
	install.thread.data = install
	install.thread.init_context = context
	thread.start(install.thread)
}

@(private = "file")
services_recorder_message :: proc(a: ^App, m: ^recorder.Message) {
	switch &v in m^ {
	case recorder.Snapshot:
		old := services_segments(a)
		changed := len(old) != len(v.buffer.segments)
		if previous := services_snapshot(a); !changed && len(old) > 0 {
			changed = previous.buffer.oldest_ms != v.buffer.oldest_ms
			changed ||= previous.buffer.newest_ms != v.buffer.newest_ms
		}
		if changed {a.services.sessions_dirty = true}
		services_snapshot_drop(a)
		// The snapshot moves into the services; the message is left empty so its destroy frees nothing.
		a.services.snapshot = v
		v = {}
	case recorder.Notice:
		notify(a, .Error if v.failed else .Success, v.text)
	case recorder.Pruned:
		events.store_prune_before(&a.event_store, v.oldest_ms)
		a.services.sessions_dirty = true
	case recorder.Cleared:
		// The recorder already posted the "Cleared buffer" toast; reset what pointed into the old buffer (E18).
		events.store_clear(&a.event_store)
		clear_range(a)
		a.services.sessions_dirty = true
	case recorder.Deleted_Range:
		// The events and the selection changed when the delete was asked; the recorder has posted the
		// toast, and the snapshot after its rescan shows the files gone.
		a.services.deletes_pending = max(a.services.deletes_pending - 1, 0)
		a.services.sessions_dirty = true
	}
}

@(private = "file")
services_gsi_message :: proc(a: ^App, m: ^gsi.Message) {
	switch &v in m^ {
	case events.Event:
		events.store_add(&a.event_store, v)
		a.services.sessions_dirty = true
	case gsi.Status:
		telemetry_gsi_status(a.services.gsi_status, v)
		old: gsi.Message = a.services.gsi_status
		gsi.message_destroy(&old)
		// The status moves into the services; the message keeps nothing to free.
		a.services.gsi_status = v
		v = {}
	}
}

@(private = "file")
services_snapshot_drop :: proc(a: ^App) {
	snapshot, ok := a.services.snapshot.?
	if !ok {return}
	old: recorder.Message = snapshot
	recorder.message_destroy(&old)
	a.services.snapshot = nil
}

// Toasts the installer's result and joins its thread, which has finished once it posted. A startup run
// that found no CS2 or an up-to-date cfg is not toasted.
@(private = "file")
services_install_poll :: proc(a: ^App) {
	install := &a.services.install
	if !host.inbox_pending(&install.results) {return}
	results := make([dynamic]Services_Install_Result, context.temp_allocator)
	_ = host.inbox_take(&install.results, &results)
	for &result in results {
		switch result.outcome {
		case .No_Cs2:
			install.state = .No_Cs2
		case .Up_To_Date, .Installed:
			install.state = .Installed
		case .Failed:
			install.state = .Failed
		}
		quiet := install.auto && (result.outcome == .No_Cs2 || result.outcome == .Up_To_Date)
		if !quiet {notify(a, .Error if result.outcome == .Failed else .Success, result.message)}
		services_install_result_destroy(&result)
	}
	if install.thread != nil {
		thread.join(install.thread)
		thread.destroy(install.thread)
		install.thread = nil
	}
}

@(private = "file")
services_install_result_destroy :: proc(result: ^Services_Install_Result) {
	delete(result.message)
}

// The installer thread: writes the cfg (or, for the startup run, ensures it) and posts what gsi found
// with its message (the installed path or the error).
@(private = "file")
services_install_run :: proc(t: ^thread.Thread) {
	install := (^Services_Install)(t.data)
	// The thread gets its own scratch arena so it never shares the UI thread's temp allocator.
	temp: runtime.Default_Temp_Allocator
	runtime.default_temp_allocator_init(&temp, 64 * runtime.Kilobyte, runtime.heap_allocator())
	defer runtime.default_temp_allocator_destroy(&temp)
	context.temp_allocator = runtime.default_temp_allocator(&temp)

	result: Services_Install_Result
	if install.auto {
		result.outcome, result.message = gsi.ensure_cs2_cfg(install.port)
	} else {
		message, ok := gsi.install_cs2_cfg(install.port)
		result = {message, .Installed if ok else .Failed}
	}
	if host.inbox_push(&install.results, result) != nil {services_install_result_destroy(&result)}
}
