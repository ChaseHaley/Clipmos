package main

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:slice"
import "core:strings"
import "core:thread"
import "core:time"
import "clipmos:buffer"
import "clipmos:config"
import "clipmos:events"
import "clipmos:gsi"
import "clipmos:montage"
import "clipmos:process"
import "clipmos:recorder"
import "clipmos:timeline"
import "cosmos:host"

// Edits to events.json and montage.json are written once they have been quiet this long, so a burst of
// GSI events or slider drags costs one write.
SERVICES_SAVE_DEBOUNCE_MS :: 1000
// How often the saved-clips folder is listed again (spec-buffer-ui 8: the prototype polled every 3 s).
SERVICES_CLIPS_EVERY_MS :: 3000

/*
The UI thread's side of the background services: the inbox batches it drains each pass, the debounce
deadlines of the two JSON files it persists, the clips refresh timer, and the CS2 GSI installer, which
runs on a short thread of its own because finding Steam reads the registry and the disk. The installer
runs once at startup when cs2.exe is watched (writing the cfg only when missing or stale) and again on
every click of the top bar's CS2 GSI button.
*/
Services :: struct {
	waker:            host.Waker,
	recorder_batch:   [dynamic]recorder.Message,
	gsi_batch:        [dynamic]gsi.Message,
	events_pending:   bool,
	events_save_at:   i64,
	montage_pending:  bool,
	montage_save_at:  i64,
	// config.json edits that need no recorder command (the Buffer view's volume), written when quiet.
	config_pending:   bool,
	config_save_at:   i64,
	clips_at:         i64,
	// Set whenever the events or the buffer span change, so services_poll rebuilds a.sessions once.
	sessions_dirty:   bool,
	// Delete-session replies the recorder still owes; each one rescans the buffer when it lands.
	deletes_pending:  int,
	install:          Services_Install,
}

// The installer thread and the inbox its one result comes back through. `auto` marks the startup run,
// which only writes a missing or stale cfg and stays quiet when there is nothing to do. `outcome` is what
// the last finished run found, for the setup checklist; `checked` is false until a run finished.
Services_Install :: struct {
	thread:  ^thread.Thread,
	port:    int,
	auto:    bool,
	results: host.Inbox(Services_Install_Result),
	outcome: gsi.Ensure_Outcome,
	checked: bool,
}

// The installer's outcome: `message` is the toast text (owned), `ok` picks its kind, and a `quiet` result
// (the startup run found no CS2 or an up-to-date cfg) is dropped without a toast. A button run reports
// `outcome` as .Installed or .Failed.
Services_Install_Result :: struct {
	message: string,
	ok:      bool,
	quiet:   bool,
	outcome: gsi.Ensure_Outcome,
}

/*
Starts the recorder service and the GSI server when the app runs with services (headless tests run
without them). A GSI port that cannot be bound leaves the app running: the server posts a status whose
bind_error the top bar shows. With cs2.exe among the watched games, the installer then makes sure CS2's
GSI cfg is installed and current.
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
	a.recorder_running = recorder.service_start(&a.recorder_service, a.config, a.paths, s.waker, {}, a.kept[:])
	if !a.recorder_running {
		notify(a, .Error, "Could not start the recorder service")
	}
	a.gsi_running = gsi.server_start(&a.gsi_server, a.config.gsi_port, a.config.multikill_window_secs, s.waker)
	for game in a.config.watched_games {
		if strings.equal_fold(game, "cs2.exe") {
			services_install_start(a, true)
			break
		}
	}
}

/*
Stops the services, writes any pending events.json and montage.json, and frees what services own:
the snapshot, the GSI status, the sessions and the clips list.
*/
services_destroy :: proc(a: ^App) {
	s := &a.services
	// The GSI port goes first: stopping the recorder can wait on OBS, and a Clipmos started meanwhile
	// needs the port.
	if a.options.services {gsi.server_stop(&a.gsi_server)}
	a.gsi_running = false
	if a.recorder_running {
		recorder.service_stop(&a.recorder_service)
		a.recorder_running = false
	}
	if s.install.thread != nil {
		thread.join(s.install.thread)
		thread.destroy(s.install.thread)
		s.install.thread = nil
	}
	host.inbox_destroy(&s.install.results, services_install_result_destroy)
	obs_setup_destroy(a)
	if a.event_store.changed {_ = events.store_save(&a.event_store)}
	if a.montage.changed {_ = montage.montage_save(&a.montage, a.paths.montage_file)}
	if s.config_pending {_, _ = config.config_save(a.config, a.paths)}

	for &m in s.recorder_batch {recorder.message_destroy(&m)}
	delete(s.recorder_batch)
	for &m in s.gsi_batch {gsi.message_destroy(&m)}
	delete(s.gsi_batch)
	services_snapshot_drop(a)
	status: gsi.Message = a.gsi_status
	gsi.message_destroy(&status)
	a.gsi_status = {}
	events.sessions_destroy(&a.sessions)
	buffer.clips_destroy(&a.clips)
	s^ = {}
}

// The index in a.sessions of the current session, the one owning the playhead's part of the buffer
// (events.session_at). The playhead is the remembered buffer position while previewing a clip. Without
// footage there is no playhead and the newest session is current. -1 only when there are no sessions.
services_current_session :: proc(a: ^App) -> int {
	ms, ok := viewer_current_ms(a)
	if !ok {return len(a.sessions) - 1}
	return events.session_at(a.sessions[:], ms)
}

/*
Drains the recorder, GSI and installer inboxes, rebuilds the sessions when their inputs changed,
refreshes the clips list every 3 s, and writes events.json / montage.json once their edits have been
quiet for a second.
*/
services_poll :: proc(a: ^App) {
	s := &a.services
	now := services_now_ms(a)
	if a.recorder_running {
		_ = host.inbox_take(recorder.service_inbox(&a.recorder_service), &s.recorder_batch)
		for &m in s.recorder_batch {
			services_recorder_message(a, &m)
			recorder.message_destroy(&m)
		}
		if len(s.recorder_batch) > 0 {a.dirty = true}
		clear(&s.recorder_batch)
	}
	if a.options.services {
		_ = host.inbox_take(gsi.server_inbox(&a.gsi_server), &s.gsi_batch)
		for &m in s.gsi_batch {
			services_gsi_message(a, &m)
			gsi.message_destroy(&m)
		}
		if len(s.gsi_batch) > 0 {a.dirty = true}
		clear(&s.gsi_batch)
	}
	services_install_poll(a)
	obs_setup_poll(a)
	settings_poll(a)

	if s.sessions_dirty {services_rebuild_sessions(a, now)}
	if now >= s.clips_at {
		services_refresh_clips(a)
		// Without footage the open session ends at the wall clock, so it moves with the clips poll.
		if len(services_segments(a)) == 0 {services_rebuild_sessions(a, now)}
	}

	if a.event_store.changed && !s.events_pending {
		s.events_pending = true
		s.events_save_at = now + SERVICES_SAVE_DEBOUNCE_MS
	}
	if s.events_pending && now >= s.events_save_at {
		s.events_pending = false
		if !events.store_save(&a.event_store) {
			notify(a, .Error, "Could not save events.json")
		}
	}
	if a.montage.changed && !s.montage_pending {
		s.montage_pending = true
		s.montage_save_at = now + SERVICES_SAVE_DEBOUNCE_MS
	}
	if s.montage_pending && now >= s.montage_save_at {
		s.montage_pending = false
		if !montage.montage_save(&a.montage, a.paths.montage_file) {
			notify(a, .Error, "Could not save montage.json")
		}
	}
	if s.config_pending && now >= s.config_save_at {
		s.config_pending = false
		if message, ok := config.config_save(a.config, a.paths); !ok {
			notify(a, .Error, fmt.tprintf("Failed to save settings: %s", message))
		}
	}
}

// Called after every montage edit: the edit joins the undo history, and montage.json is written once edits
// stop for a second.
montage_changed :: proc(a: ^App) {
	a.history.pending = true
	montage_save_soon(a)
}

// Writes montage.json once the montage has not changed for a second.
montage_save_soon :: proc(a: ^App) {
	a.services.montage_pending = true
	a.services.montage_save_at = services_now_ms(a) + SERVICES_SAVE_DEBOUNCE_MS
}

// Called after a config field that only the UI uses changes (the Buffer view's volume and mute, the event
// filter): config.json is written silently once changes stop for a second.
services_config_changed :: proc(a: ^App) {
	a.services.config_pending = true
	a.services.config_save_at = services_now_ms(a) + SERVICES_SAVE_DEBOUNCE_MS
}

// Connect OBS when it is offline, otherwise disconnect; the recorder answers with the toast.
services_connect_toggle :: proc(a: ^App) {
	if !a.recorder_running {return}
	if a.has_snapshot && a.snapshot.obs.connected {
		recorder.service_post(&a.recorder_service, recorder.Cmd_Disconnect{})
	} else {
		recorder.service_post(&a.recorder_service, recorder.Cmd_Connect{})
	}
}

// Start or stop the rolling buffer; only while OBS is connected (E28).
services_record_toggle :: proc(a: ^App) {
	if !a.recorder_running || !a.has_snapshot || !a.snapshot.obs.connected {return}
	if a.snapshot.obs.recording {
		recorder.service_post(&a.recorder_service, recorder.Cmd_Stop{})
	} else {
		recorder.service_post(&a.recorder_service, recorder.Cmd_Start{})
	}
}

/*
Arms or pauses auto-record. The config is the source of truth for the toggle's next value (E14), so it
is updated and saved here at once rather than waiting for the recorder's next snapshot.
*/
services_set_auto :: proc(a: ^App, enabled: bool) {
	a.config.auto_record = enabled
	if message, ok := config.config_save(a.config, a.paths); !ok {
		notify(a, .Error, message)
		return
	}
	if a.recorder_running {
		recorder.service_post(&a.recorder_service, recorder.Cmd_Set_Auto{enabled = enabled})
	}
	notify(a, .Success, enabled ? "Auto-Record armed for watched games" : "Auto-Record paused")
}

// Writes the CS2 GSI cfg on a short thread (it searches the registry and Steam libraries) and toasts the
// result when it comes back. A click while an install runs (the startup one included) is ignored.
services_install_gsi :: proc(a: ^App) {
	services_install_start(a, false)
}

/*
Validates and saves the settings: numbers are clamped, the clips and buffer folders must not overlap.
On success the app's config is replaced, the recorder and GSI server get the new values, and the clips
list follows a changed clips folder. On failure the toast says why and the caller keeps its draft.
*/
services_save_config :: proc(a: ^App, c: config.Config) -> bool {
	draft := config.config_clone(c)
	config.config_clamp(&draft)
	if message, ok := config.config_check_dirs(draft); !ok {
		notify(a, .Error, fmt.tprintf("Failed to save settings: %s", message))
		config.config_destroy(&draft)
		return false
	}
	if message, ok := config.config_save(draft, a.paths); !ok {
		notify(a, .Error, fmt.tprintf("Failed to save settings: %s", message))
		config.config_destroy(&draft)
		return false
	}
	config.config_destroy(&a.config)
	a.config = draft
	// The whole config was just written, so a pending volume save has nothing left to do.
	a.services.config_pending = false
	if a.recorder_running {
		recorder.service_post(&a.recorder_service, recorder.Cmd_Config{config = a.config})
	}
	if a.gsi_running {gsi.server_set_window(&a.gsi_server, a.config.multikill_window_secs)}
	notify(a, .Success, "Settings saved")
	services_refresh_clips(a)
	return true
}

// Clears the rolling buffer; the recorder deletes the files and replies with Cleared (events reset there).
services_clear_buffer :: proc(a: ^App) {
	if !a.recorder_running {return}
	recorder.service_post(&a.recorder_service, recorder.Cmd_Clear_Buffer{})
}

/*
Deletes the sessions with the given ids (unknown ids are skipped): their events go at once, their footage
on the recorder thread. Adjacent sessions are deleted as one range, so footage lying across their shared
boundary goes too. Events are removed over [start_ms, end_ms), since the next block opens at a block's
end_ms with a packet whose events share that millisecond; a range ending with the last block takes every
later event with it. Only segments lying entirely within a range are deleted (buffer.delete_range), so
footage shared with a kept neighbour stays. A clip range with a bound inside a deleted range is cleared
(E18), and the marked sessions are unmarked.
*/
services_delete_sessions :: proc(a: ^App, ids: []string) {
	if !a.recorder_running {return}
	for run in services_session_runs(a, ids) {
		first, last := a.sessions[run[0]], a.sessions[run[1]]
		start_ms, end_ms := first.start_ms, last.end_ms
		events_end := end_ms
		if run[1] == len(a.sessions) - 1 {events_end = max(i64)}
		events.store_delete_range(&a.event_store, start_ms, events_end)
		for session in a.sessions[run[0]:run[1] + 1] {
			services_keep_session(a, session.id, false)
		}
		timeline.range_clear_if_touching(&a.buf.range, start_ms, events_end)
		count := run[1] - run[0] + 1
		title := first.title if count == 1 else fmt.tprintf("%d sessions", count)
		a.services.deletes_pending += 1
		recorder.service_post(&a.recorder_service, recorder.Cmd_Delete_Range{start_ms, end_ms, title})
	}
	services_unmark_sessions(a)
	a.services.sessions_dirty = true
}

// Whether the session `id` is kept out of the rolling buffer.
services_session_kept :: proc(a: ^App, id: string) -> bool {
	for k in a.kept {
		if k.id == id {return true}
	}
	return false
}

/*
Keeps the session `id` out of the rolling buffer, or releases it: its footage and events are then spared
by pruning and Clear Buffer and its footage leaves the rolling total, until it is released or deleted.
Unknown sessions and unchanged states do nothing.
*/
services_keep_session :: proc(a: ^App, id: string, keep: bool) {
	for k, i in a.kept {
		if k.id != id {continue}
		if !keep {
			delete(k.id)
			ordered_remove(&a.kept, i)
			log.infof("released kept session %s", id)
			services_kept_changed(a)
		}
		return
	}
	if !keep {return}
	for session in a.sessions {
		if session.id != id {continue}
		append(&a.kept, buffer.Kept{strings.clone(id), session.start_ms, session.end_ms})
		log.infof("kept session %s (%s, %d s)", id, session.title, (session.end_ms - session.start_ms) / 1000)
		services_kept_changed(a)
		return
	}
}

// Saves the kept sessions and hands their ranges to the event store and the recorder.
@(private = "file")
services_kept_changed :: proc(a: ^App) {
	if !buffer.kept_save(a.kept[:], a.paths.kept_file) {
		notify(a, .Error, "Could not save the kept sessions")
	}
	events.store_set_kept(&a.event_store, services_kept_spans(a))
	if a.recorder_running {recorder.service_post(&a.recorder_service, recorder.Cmd_Set_Kept{a.kept[:]})}
}

// The kept sessions' [start_ms, end_ms) spans, allocated with the temp allocator.
services_kept_spans :: proc(a: ^App) -> [][2]i64 {
	spans := make([][2]i64, len(a.kept), context.temp_allocator)
	for k, i in a.kept {spans[i] = {k.start_ms, k.end_ms}}
	return spans
}

// The rolling buffer's footage, kept sessions left out, and the kept footage's length.
services_rolling_totals :: proc(a: ^App) -> (secs: f64, size: i64, kept_secs: f64) {
	if !a.has_snapshot {return}
	kept_size: i64
	kept_secs, kept_size = buffer.kept_totals(services_segments(a), a.kept[:])
	secs = a.snapshot.buffer.total_duration_secs - kept_secs
	size = a.snapshot.buffer.total_size - kept_size
	return
}

/*
The runs of adjacent sessions among `ids`, each as the first and last index into a.sessions, oldest
first. Allocated with the temp allocator.
*/
services_session_runs :: proc(a: ^App, ids: []string) -> [][2]int {
	runs := make([dynamic][2]int, context.temp_allocator)
	for session, i in a.sessions {
		if !slice.contains(ids, session.id) {continue}
		if n := len(runs); n > 0 && runs[n - 1][1] == i - 1 {
			runs[n - 1][1] = i
		} else {
			append(&runs, [2]int{i, i})
		}
	}
	return runs[:]
}

/*
The confirmation text for deleting the sessions with the given ids: what it removes, counted with the
same rule the recorder deletes by. Allocated with the temp allocator.
*/
services_delete_sessions_prompt :: proc(a: ^App, ids: []string) -> string {
	runs := services_session_runs(a, ids)
	sessions, count := 0, 0
	secs: f64
	for run in runs {
		n, s := buffer.segments_in_range(
			services_segments(a),
			a.sessions[run[0]].start_ms,
			a.sessions[run[1]].end_ms,
		)
		sessions += run[1] - run[0] + 1
		count += n
		secs += s
	}
	what := fmt.tprintf("%d sessions", sessions)
	if sessions == 1 {what = fmt.tprintf(`session "%s"`, a.sessions[runs[0][0]].title)}
	if count == 0 {
		return fmt.tprintf(
			`Delete %s? Their footage is shared with other sessions, so only their events are removed. ` +
			`(Saved clips are untouched.)`,
			what,
		)
	}
	duration_buf: [16]u8
	return fmt.tprintf(
		`Delete %s and %d buffered segment%s (%s)? (Saved clips are untouched.)`,
		what,
		count,
		count == 1 ? "" : "s",
		timeline.format_duration(secs, duration_buf[:]),
	)
}

// Whether the session `id` is marked for a multi-session delete.
services_session_marked :: proc(a: ^App, id: string) -> bool {
	return slice.contains(a.buf.marked_sessions[:], id)
}

// Marks or unmarks the session `id`; the marks own their ids.
services_mark_session :: proc(a: ^App, id: string, mark: bool) {
	for marked, i in a.buf.marked_sessions {
		if marked != id {continue}
		if !mark {
			delete(marked)
			ordered_remove(&a.buf.marked_sessions, i)
		}
		return
	}
	if mark {append(&a.buf.marked_sessions, strings.clone(id))}
}

// Clears the marks; the array keeps its capacity.
services_unmark_sessions :: proc(a: ^App) {
	for id in a.buf.marked_sessions {delete(id)}
	clear(&a.buf.marked_sessions)
}

// Finalizes the segment being recorded now (used before exporting a range that reaches into it).
services_split_now :: proc(a: ^App) {
	if !a.recorder_running {return}
	recorder.service_post(&a.recorder_service, recorder.Cmd_Split_Now{})
}

// Asks for a fresh buffer scan and lists the clips folder again.
services_refresh :: proc(a: ^App) {
	if a.recorder_running {recorder.service_post(&a.recorder_service, recorder.Cmd_Rescan{})}
	services_refresh_clips(a)
}

// Lists the saved clips folder (one directory listing, cheap enough for the UI thread), newest first.
services_refresh_clips :: proc(a: ^App) {
	buffer.clips_destroy(&a.clips)
	a.clips = buffer.list_clips(a.config.clips_dir)
	a.dirty = true
	a.services.clips_at = services_now_ms(a) + SERVICES_CLIPS_EVERY_MS
}

// Adds a bookmark at `ms` (buffer_action_ms). The bookmark carries the map CS2 reports now.
services_add_bookmark :: proc(a: ^App, ms: i64) {
	clock_buf: [16]u8
	clock := timeline.format_clock(ms, clock_buf[:])
	events.store_add_bookmark(&a.event_store, ms, fmt.tprintf("Bookmark @ %s", clock), a.gsi_status.current_map)
	a.services.sessions_dirty = true
	notify(a, .Success, fmt.tprintf("Bookmarked %s", clock))
}

// Opens `path` in Explorer.
services_open_folder :: proc(a: ^App, path: string) {
	if err := process.start_detached([]string{"explorer.exe", path}, "", .Normal); err != .None {
		notify(a, .Error, fmt.tprintf("Could not open %s", path))
	}
}

// The buffer segments of the latest snapshot, oldest first; empty before the first snapshot.
services_segments :: proc(a: ^App) -> []buffer.Segment {
	if !a.has_snapshot {return nil}
	return a.snapshot.buffer.segments[:]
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

@(private = "file")
services_events_between :: proc(
	a: ^App,
	hidden: events.Hidden,
	first_ms, last_ms: i64,
	allocator: runtime.Allocator,
) -> []events.Event {
	segments := services_segments(a)
	has_buffer := len(segments) > 0
	oldest, newest: i64
	if has_buffer {oldest, newest = a.snapshot.buffer.oldest_ms, a.snapshot.buffer.newest_ms}
	scoped := make([dynamic]events.Event, 0, len(a.event_store.events), allocator)
	for e in a.event_store.events {
		if e.timestamp_ms < first_ms || e.timestamp_ms > last_ms {continue}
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

@(private = "file")
services_recorder_message :: proc(a: ^App, m: ^recorder.Message) {
	switch &v in m^ {
	case recorder.Snapshot:
		old := services_segments(a)
		changed := len(old) != len(v.buffer.segments)
		if !changed && len(old) > 0 {
			old_oldest, old_newest := a.snapshot.buffer.oldest_ms, a.snapshot.buffer.newest_ms
			changed = old_oldest != v.buffer.oldest_ms || old_newest != v.buffer.newest_ms
		}
		if changed {a.services.sessions_dirty = true}
		services_snapshot_drop(a)
		// The snapshot moves into the app; the message is left empty so its destroy frees nothing.
		a.snapshot = v
		a.has_snapshot = true
		v = {}
	case recorder.Notice:
		notify(a, services_notice_kind(v.kind), v.text)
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
		telemetry_gsi_status(a.gsi_status, v)
		old: gsi.Message = a.gsi_status
		gsi.message_destroy(&old)
		// The status moves into the app; the message keeps nothing to free.
		a.gsi_status = v
		v = {}
	}
}

// Frees the current snapshot and marks it absent.
@(private = "file")
services_snapshot_drop :: proc(a: ^App) {
	if !a.has_snapshot {return}
	old: recorder.Message = a.snapshot
	recorder.message_destroy(&old)
	a.snapshot = {}
	a.has_snapshot = false
}

/*
Rebuilds a.sessions from the events and the buffer span. The current session follows from the playhead,
so nothing points into the old list.
*/
@(private = "file")
services_rebuild_sessions :: proc(a: ^App, now: i64) {
	a.services.sessions_dirty = false
	segments := services_segments(a)
	has_buffer := len(segments) > 0
	oldest, newest := i64(0), now
	if has_buffer {oldest, newest = a.snapshot.buffer.oldest_ms, a.snapshot.buffer.newest_ms}
	events.sessions_destroy(&a.sessions)
	a.sessions = events.build_sessions(a.event_store.events[:], oldest, newest, has_buffer)
	// A kept session's range follows the session while it is still being played.
	moved := false
	for &k in a.kept {
		for session in a.sessions {
			if session.id != k.id {continue}
			if session.start_ms != k.start_ms || session.end_ms != k.end_ms {
				k.start_ms, k.end_ms = session.start_ms, session.end_ms
				moved = true
			}
		}
	}
	if moved {services_kept_changed(a)}
}

@(private = "file")
services_notice_kind :: proc(k: recorder.Notice_Kind) -> Notice_Kind {
	switch k {
	case .Info:
		return .Info
	case .Success:
		return .Success
	case .Error:
		return .Error
	}
	return .Info
}

// Toasts the installer's result and joins its thread, which has finished once it posted.
@(private = "file")
services_install_poll :: proc(a: ^App) {
	install := &a.services.install
	if !host.inbox_pending(&install.results) {return}
	results := make([dynamic]Services_Install_Result, context.temp_allocator)
	_ = host.inbox_take(&install.results, &results)
	for &result in results {
		install.outcome, install.checked = result.outcome, true
		if !result.quiet {
			notify(a, result.ok ? Notice_Kind.Success : Notice_Kind.Error, result.message)
		}
		services_install_result_destroy(&result)
	}
	if install.thread != nil {
		thread.join(install.thread)
		thread.destroy(install.thread)
		install.thread = nil
	}
}

// Starts the installer thread unless one is running: `auto` ensures the cfg (startup), otherwise it is
// always written (button).
@(private = "file")
services_install_start :: proc(a: ^App, auto: bool) {
	install := &a.services.install
	if install.thread != nil {return}
	install.port = a.config.gsi_port
	install.auto = auto
	install.thread = thread.create(services_install_run)
	if install.thread == nil {
		notify(a, .Error, "Could not start the CS2 GSI installer")
		return
	}
	install.thread.data = install
	install.thread.init_context = context
	thread.start(install.thread)
}

@(private = "file")
services_install_result_destroy :: proc(result: ^Services_Install_Result) {
	delete(result.message)
}

// The installer thread: writes the cfg (or, for the startup run, ensures it) and posts the message gsi
// returns (the installed path or the error); a startup run with nothing to do posts a quiet result.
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
		outcome, message := gsi.ensure_cs2_cfg(install.port)
		result = Services_Install_Result {
			message = message,
			ok      = outcome != .Failed,
			quiet   = outcome == .No_Cs2 || outcome == .Up_To_Date,
			outcome = outcome,
		}
	} else {
		message, ok := gsi.install_cs2_cfg(install.port)
		result = Services_Install_Result {
			message = message,
			ok      = ok,
			outcome = gsi.Ensure_Outcome.Installed if ok else gsi.Ensure_Outcome.Failed,
		}
	}
	if host.inbox_push(&install.results, result) != nil {services_install_result_destroy(&result)}
}
