package recorder

import "base:runtime"
import "clipmos:buffer"
import "clipmos:obs"
import "clipmos:process"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "cosmos:host"

// Spec-recording 3.3 defaults: the loop period and the prune period.
DEFAULT_TICK :: 3 * time.Second
DEFAULT_PRUNE_EVERY :: 15 * time.Second
// How often the scene OBS outputs is checked for a capture source while connected (it is also checked
// on every connect).
DEFAULT_SCENE_CHECK_EVERY :: 30 * time.Second
// OBS is launched at most once per cooldown.
LAUNCH_COOLDOWN :: 30 * time.Second
// When SplitRecordFile fails the recording is stopped and restarted; OBS needs a moment to finalize the
// file before StartRecord works, so the restart waits and then retries until OBS reports it is active.
SPLIT_FALLBACK_SLEEP :: 450 * time.Millisecond
RESTART_ATTEMPTS :: 4
RESTART_RETRY_SLEEP :: 250 * time.Millisecond

/*
The settings the recorder works by, already kept within their ranges (config.config_clamp). The service
owns a copy; whoever builds one for `service_start` or Cmd_Settings may borrow every string.
*/
Settings :: struct {
	obs_host:                string,
	obs_port:                int,
	obs_password:            string,
	obs_exe_path:            string,
	buffer_dir:              string,
	rolling_minutes:         int,
	segment_seconds:         int,
	auto_record:             bool,
	auto_launch_obs:         bool,
	use_clipmos_obs_profile: bool,
	auto_stop_delay_secs:    int,
	// Trimmed and not empty.
	watched_games:           []string,
}

Cmd_Connect :: struct {}
// Drops the OBS connection; auto-record may reconnect on a later tick while it wants OBS.
Cmd_Disconnect :: struct {}
Cmd_Start :: struct {}
Cmd_Stop :: struct {}
// Replaces the service's settings from the next tick; a false->true `auto_record` edge clears a suppression
// (spec-recording 1.4).
Cmd_Settings :: struct {
	settings: Settings,
}
Cmd_Clear_Buffer :: struct {}
// Deletes the finished segments lying entirely within [start_ms, end_ms] (buffer.delete_range); `title`
// names the session in the reply.
Cmd_Delete_Range :: struct {
	start_ms, end_ms: i64,
	title:            string,
}
// Finalizes the active segment now, with the same split and fallback as the split timer.
Cmd_Split_Now :: struct {}
// Posts a fresh snapshot without waiting for the next tick.
Cmd_Rescan :: struct {}
// Replaces the kept ranges that pruning and Clear Buffer spare (buffer.Kept); the ids are not used.
Cmd_Set_Kept :: struct {
	kept: []buffer.Kept,
}

// What the UI asks the service to do; `service_post` copies the strings and settings it carries.
Command :: union {
	Cmd_Connect,
	Cmd_Disconnect,
	Cmd_Start,
	Cmd_Stop,
	Cmd_Settings,
	Cmd_Clear_Buffer,
	Cmd_Delete_Range,
	Cmd_Split_Now,
	Cmd_Rescan,
	Cmd_Set_Kept,
}

// Whether OBS's program scene has a video source; named here because Snapshot's `obs` field hides the
// package inside the struct.
Scene_Check :: obs.Scene_Check

// Everything the UI shows about recording, captured at `scanned_ms`. The snapshot owns its strings and
// buffer summary.
Snapshot :: struct {
	obs:                 obs.Status,
	auto:                Auto,
	detected_game:       string, // the configured watched entry, trimmed, original case; "" = none
	obs_process_running: bool,
	// Whether OBS's program scene has a video source (.Unknown while disconnected), and that scene's name.
	scene_check:         Scene_Check,
	scene_name:          string,
	buffer:              buffer.Summary,
	scanned_ms:          i64,
}

// A toast text for the UI: what a command did, or why it failed.
Notice :: struct {
	failed: bool,
	text:   string,
}

// The buffer was pruned: events older than `oldest_ms` (the oldest kept segment) should be dropped.
Pruned :: struct {
	oldest_ms: i64,
}

// Clear Buffer finished: the UI clears all events (spec-recording 4.5).
Cleared :: struct {
	deleted: int,
}

// Delete-range finished: the UI removes the events in [start_ms, end_ms] (spec-recording 4.6).
Deleted_Range :: struct {
	start_ms, end_ms: i64,
	deleted:          int,
	title:            string,
}

/*
What the service posts to its inbox. Every message is allocated with the allocator that was current
when `service_start` ran; whoever takes one frees it with `message_destroy` under that allocator.
*/
Message :: union {
	Snapshot,
	Notice,
	Pruned,
	Cleared,
	Deleted_Range,
}

// Frees what `m` owns (with `context.allocator`) and leaves it nil.
message_destroy :: proc(m: ^Message) {
	switch &v in m^ {
	case Snapshot:
		delete(v.obs.record_timecode)
		delete(v.obs.last_error)
		delete(v.detected_game)
		delete(v.scene_name)
		buffer.summary_destroy(&v.buffer)
	case Notice:
		delete(v.text)
	case Deleted_Range:
		delete(v.title)
	case Pruned, Cleared:
	}
	m^ = nil
}

/*
Timing of the loop. A zero field takes the spec default: `tick` 3 s, `split_every` the settings'
segment_seconds, `prune_every` 15 s, `scene_check_every` 30 s. Tests shorten them; the grace period after a
game exits is still counted in real seconds.
*/
Options :: struct {
	tick:              time.Duration,
	split_every:       time.Duration,
	prune_every:       time.Duration,
	scene_check_every: time.Duration,
}

/*
The recorder service: one thread that owns the OBS client, the probe cache and its own settings copy,
and runs spec-recording 3.3 every tick plus the UI's commands in between. Only `service_post`,
`service_inbox` and `service_auto` may be used from other threads while it runs.
*/
Service :: struct {
	allocator:           runtime.Allocator,
	options:             Options,
	thread:              ^thread.Thread,
	inbox:               host.Inbox(Message),
	// Guards `queue` and `stopping`; `queue_cond` wakes the loop for a command or a stop.
	queue_mutex:         sync.Mutex,
	queue_cond:          sync.Cond,
	queue:               [dynamic]Command,
	stopping:            bool,
	// Guards `auto`, and is held across every observe -> OBS call -> commit sequence (spec-recording
	// 3.2) so a manual Record/Stop can never land between an automatic stop and restart.
	state_mutex:         sync.Mutex,
	auto:                Auto,
	// Owned by the service thread.
	cfg:                 Settings,
	cache_path:          string,
	client:              obs.Client,
	cache:               buffer.Probe_Cache,
	// The kept ranges (ids empty) that pruning and Clear Buffer spare.
	kept:                [dynamic]buffer.Kept,
	detected_game:       string,
	obs_process_running: bool,
	// The last scene check while connected; the toast fires on each change to .Empty.
	scene_check:         obs.Scene_Check,
	scene_name:          string,
	since_split:         time.Duration,
	since_prune:         time.Duration,
	since_scene:         time.Duration,
	grace_carry:         time.Duration,
	launched:            bool,
	last_launch:         time.Tick,
}

/*
Starts the service thread with a copy of `settings` and of the `kept` ranges it spares from pruning,
loading the probe cache from `probe_cache_file` and probing with ffprobe as `tools` resolves it, which must
outlive the service. Messages are allocated with `context.allocator`, which must
stay usable until `service_stop`; the waker is run after each post. Returns false (and owns nothing) when
the thread cannot start.
*/
@(require_results)
service_start :: proc(
	s: ^Service,
	settings: Settings,
	probe_cache_file: string,
	tools: ^process.Tools,
	waker: host.Waker,
	options: Options = {},
	kept: []buffer.Kept = nil,
) -> bool {
	s^ = {}
	s.allocator = context.allocator
	s.options = options
	if s.options.tick <= 0 {s.options.tick = DEFAULT_TICK}
	if s.options.prune_every <= 0 {s.options.prune_every = DEFAULT_PRUNE_EVERY}
	if s.options.scene_check_every <= 0 {s.options.scene_check_every = DEFAULT_SCENE_CHECK_EVERY}
	s.cfg = settings_clone(settings, s.allocator)
	s.cache_path = strings.clone(probe_cache_file)
	s.kept = make([dynamic]buffer.Kept)
	for k in kept {append(&s.kept, buffer.Kept{start_ms = k.start_ms, end_ms = k.end_ms})}
	s.queue = make([dynamic]Command)
	host.inbox_init(&s.inbox, waker)
	buffer.cache_init(&s.cache, tools, s.allocator)
	buffer.cache_load(&s.cache, s.cache_path)
	s.thread = thread.create_and_start_with_poly_data(s, service_run, init_context = context)
	if s.thread == nil {
		service_free(s)
		return false
	}
	return true
}

// Queues `cmd` for the service thread; the strings and settings it carries are copied.
service_post :: proc(s: ^Service, cmd: Command) {
	owned := command_clone(cmd, s.allocator)
	sync.mutex_lock(&s.queue_mutex)
	append(&s.queue, owned)
	sync.mutex_unlock(&s.queue_mutex)
	sync.cond_signal(&s.queue_cond)
}

// The inbox the service posts `Message`s to; the UI drains it with `host.inbox_take`.
service_inbox :: proc(s: ^Service) -> ^host.Inbox(Message) {
	return &s.inbox
}

// The current auto-recorder state, safe to read from any thread.
service_auto :: proc(s: ^Service) -> Auto {
	sync.mutex_lock(&s.state_mutex)
	defer sync.mutex_unlock(&s.state_mutex)
	return s.auto
}

/*
Stops the thread after its current tick or command, joins it, saves the probe cache and frees
everything, including untaken inbox messages and unrun commands. Before the thread exits it stops an
OBS recording the auto-recorder owns (nobody would prune the buffer once Clipmos is gone); a recording
the user started is left running.
*/
service_stop :: proc(s: ^Service) {
	context.allocator = s.allocator
	sync.mutex_lock(&s.queue_mutex)
	s.stopping = true
	sync.mutex_unlock(&s.queue_mutex)
	sync.cond_signal(&s.queue_cond)
	thread.join(s.thread)
	thread.destroy(s.thread)
	s.thread = nil
	buffer.cache_save(&s.cache, s.cache_path)
	service_free(s)
}

@(private)
service_free :: proc(s: ^Service) {
	context.allocator = s.allocator
	for &cmd in s.queue {command_destroy(&cmd)}
	delete(s.queue)
	host.inbox_destroy(&s.inbox, message_destroy)
	obs.client_destroy(&s.client)
	buffer.cache_destroy(&s.cache)
	settings_destroy(&s.cfg, s.allocator)
	delete(s.cache_path)
	delete(s.kept)
	delete(s.detected_game)
	delete(s.scene_name)
	s^ = {}
}

@(private)
command_clone :: proc(cmd: Command, allocator: runtime.Allocator) -> Command {
	#partial switch v in cmd {
	case Cmd_Settings:
		return Cmd_Settings{settings = settings_clone(v.settings, allocator)}
	case Cmd_Delete_Range:
		return Cmd_Delete_Range{start_ms = v.start_ms, end_ms = v.end_ms, title = strings.clone(v.title, allocator)}
	case Cmd_Set_Kept:
		return Cmd_Set_Kept{kept = kept_ranges(v.kept, allocator)}
	}
	return cmd
}

@(private)
settings_clone :: proc(settings: Settings, allocator: runtime.Allocator) -> Settings {
	copied := settings
	copied.obs_host = strings.clone(settings.obs_host, allocator)
	copied.obs_password = strings.clone(settings.obs_password, allocator)
	copied.obs_exe_path = strings.clone(settings.obs_exe_path, allocator)
	copied.buffer_dir = strings.clone(settings.buffer_dir, allocator)
	copied.watched_games = make([]string, len(settings.watched_games), allocator)
	for name, i in settings.watched_games {copied.watched_games[i] = strings.clone(name, allocator)}
	return copied
}

@(private)
settings_destroy :: proc(settings: ^Settings, allocator: runtime.Allocator) {
	delete(settings.obs_host, allocator)
	delete(settings.obs_password, allocator)
	delete(settings.obs_exe_path, allocator)
	delete(settings.buffer_dir, allocator)
	for name in settings.watched_games {delete(name, allocator)}
	delete(settings.watched_games, allocator)
	settings^ = {}
}

// Copies the ranges of `kept` without their ids, which the service does not need.
@(private)
kept_ranges :: proc(kept: []buffer.Kept, allocator: runtime.Allocator) -> []buffer.Kept {
	ranges := make([]buffer.Kept, len(kept), allocator)
	for k, i in kept {ranges[i] = {start_ms = k.start_ms, end_ms = k.end_ms}}
	return ranges
}

@(private)
command_destroy :: proc(cmd: ^Command) {
	#partial switch &v in cmd^ {
	case Cmd_Settings:
		settings_destroy(&v.settings, context.allocator)
	case Cmd_Delete_Range:
		delete(v.title)
	case Cmd_Set_Kept:
		delete(v.kept)
	}
	cmd^ = nil
}

/*
The service thread: waits for a command or the next tick, runs queued commands (each followed by a
snapshot when no tick is due), and runs a tick when one is due. It starts with a snapshot of the buffer
that waits for neither OBS nor ffprobe, and the first tick straight after, so the app shows the buffer and
OBS's state as soon as it opens rather than a period later.
*/
@(private)
service_run :: proc(s: ^Service) {
	// The thread gets its own scratch arena so it never shares the starting thread's temp allocator.
	temp: runtime.Default_Temp_Allocator
	runtime.default_temp_allocator_init(&temp, 64 * runtime.Kilobyte, runtime.heap_allocator())
	defer runtime.default_temp_allocator_destroy(&temp)
	context.temp_allocator = runtime.default_temp_allocator(&temp)

	batch := make([dynamic]Command)
	defer delete(batch)
	post_snapshot(s, probe = false)
	last_tick := time.tick_now()
	service_tick(s, 0)
	free_all(context.temp_allocator)
	for !take_commands(s, &batch, last_tick) {
		for &cmd in batch {
			run_command(s, &cmd)
			command_destroy(&cmd)
		}
		ran := len(batch) > 0
		clear(&batch)
		elapsed := time.tick_since(last_tick)
		if elapsed >= s.options.tick {
			last_tick = time.tick_now()
			service_tick(s, elapsed)
		} else if ran {
			post_snapshot(s)
		}
		free_all(context.temp_allocator)
	}
	stop_owned_recording(s)
}

// Stops the recording if the auto-recorder started it and OBS is reachable; the request timeout bounds it.
@(private)
stop_owned_recording :: proc(s: ^Service) {
	sync.mutex_lock(&s.state_mutex)
	defer sync.mutex_unlock(&s.state_mutex)
	owned := s.auto.state == .Recording || s.auto.state == .Game_Exited
	if !owned || !obs.client_connected(&s.client) {return}
	if obs.stop_recording(&s.client) == .None {s.auto = {}}
}

// Waits until a command is queued, the tick is due or a stop is requested, then moves the queued
// commands to `out`. Returns true when the service is stopping.
@(private)
take_commands :: proc(s: ^Service, out: ^[dynamic]Command, last_tick: time.Tick) -> (stopping: bool) {
	sync.mutex_lock(&s.queue_mutex)
	defer sync.mutex_unlock(&s.queue_mutex)
	for len(s.queue) == 0 && !s.stopping {
		remaining := s.options.tick - time.tick_since(last_tick)
		if remaining <= 0 {break}
		_ = sync.cond_wait_with_timeout(&s.queue_cond, &s.queue_mutex, remaining)
	}
	if s.stopping {return true}
	append(out, ..s.queue[:])
	clear(&s.queue)
	return false
}

// One iteration of spec-recording 3.3; `elapsed` is the real time since the previous tick.
@(private)
service_tick :: proc(s: ^Service, elapsed: time.Duration) {
	game_running := scan_processes(s)
	enabled := s.cfg.auto_record

	if wants_obs(service_auto(s), enabled, game_running) && !obs.client_connected(&s.client) {
		if connect_obs(s) != .None {maybe_launch_obs(s)}
	}
	if obs.client_connected(&s.client) {
		s.since_scene += elapsed
		if s.since_scene >= s.options.scene_check_every {check_scene(s)}
	}

	sync.mutex_lock(&s.state_mutex)
	connected := obs.client_connected(&s.client)
	obs_recording := observe_recording(s)
	// The grace period counts whole real seconds; the remainder carries over while it runs.
	s.grace_carry += elapsed
	elapsed_secs := int(s.grace_carry / time.Second)
	s.grace_carry -= time.Duration(elapsed_secs) * time.Second
	next, action := auto_tick(
		s.auto,
		enabled,
		game_running,
		connected,
		obs_recording,
		elapsed_secs,
		s.cfg.auto_stop_delay_secs,
	)
	committed := true
	switch action {
	case .None:
	case .Start_Recording:
		committed = obs.start_recording(&s.client, s.cfg.buffer_dir) == .None
	case .Stop_Recording:
		committed = obs.stop_recording(&s.client) == .None
	}
	if committed {s.auto = next}
	if s.auto.state != .Game_Exited {s.grace_carry = 0}
	sync.mutex_unlock(&s.state_mutex)

	is_recording := observe_recording(s)
	if is_recording {
		s.since_split += elapsed
		if s.since_split >= split_interval(s) {
			split_recording(s)
			s.since_split = 0
		}
	} else {
		s.since_split = 0
	}

	s.since_prune += elapsed
	prune := s.since_prune >= s.options.prune_every
	if prune {s.since_prune = 0}
	post_snapshot(s, prune = prune)
}

// Runs one UI command on the service thread and posts its notices and replies.
@(private)
run_command :: proc(s: ^Service, cmd: ^Command) {
	switch &c in cmd^ {
	case Cmd_Connect:
		err := connect_obs(s)
		if err == .None {
			notice(s, "Connected to OBS WebSocket")
		} else {
			failure(s, "OBS error: %s", s.client.status.last_error)
		}
	case Cmd_Disconnect:
		obs.client_disconnect(&s.client)
	case Cmd_Start:
		sync.mutex_lock(&s.state_mutex)
		auto_on_manual_start(&s.auto)
		err := obs.start_recording(&s.client, s.cfg.buffer_dir)
		sync.mutex_unlock(&s.state_mutex)
		if err == .None {
			notice(s, "Started rolling buffer")
		} else {
			failure(s, "Recording error: %s", s.client.status.last_error)
		}
	case Cmd_Stop:
		sync.mutex_lock(&s.state_mutex)
		auto_on_manual_stop(&s.auto)
		err := obs.stop_recording(&s.client)
		sync.mutex_unlock(&s.state_mutex)
		if err == .None {
			notice(s, "Stopped rolling buffer")
		} else {
			failure(s, "Recording error: %s", s.client.status.last_error)
		}
	case Cmd_Settings:
		was_enabled := s.cfg.auto_record
		settings_destroy(&s.cfg, s.allocator)
		// The command's settings move into the service; the emptied command is then destroyed safely.
		s.cfg = c.settings
		c.settings = {}
		if !was_enabled && s.cfg.auto_record {
			sync.mutex_lock(&s.state_mutex)
			auto_on_enabled(&s.auto)
			sync.mutex_unlock(&s.state_mutex)
		}
	case Cmd_Clear_Buffer:
		summary := buffer.scan(s.cfg.buffer_dir, &s.cache, s.client.status.recording, now_ms())
		defer buffer.summary_destroy(&summary)
		deleted := buffer.clear(&summary, s.kept[:])
		post(s, Cleared{deleted = deleted})
		notice(s, "Cleared buffer (%d segments deleted)", deleted)
	case Cmd_Delete_Range:
		summary := buffer.scan(s.cfg.buffer_dir, &s.cache, s.client.status.recording, now_ms())
		defer buffer.summary_destroy(&summary)
		deleted := buffer.delete_range(&summary, c.start_ms, c.end_ms)
		post(
			s,
			Deleted_Range {
				start_ms = c.start_ms,
				end_ms = c.end_ms,
				deleted = deleted,
				title = strings.clone(c.title, s.allocator),
			},
		)
		notice(s, `Deleted "%s" (%d segments removed)`, c.title, deleted)
	case Cmd_Split_Now:
		if observe_recording(s) {
			split_recording(s)
			s.since_split = 0
			if !s.client.status.recording {
				failure(s, "Recording error: %s", s.client.status.last_error)
			}
		}
	case Cmd_Rescan:
	case Cmd_Set_Kept:
		clear(&s.kept)
		append(&s.kept, ..c.kept)
	}
}

/*
Finds the watched game and whether OBS runs (spec-recording 3.5): watched entries are compared
case-insensitively with each whole process name, and the first matching process wins. A failed process
scan reports neither. Returns whether a watched game runs.
*/
@(private)
scan_processes :: proc(s: ^Service) -> (game_running: bool) {
	game := ""
	obs_running := false
	names, err := process.running_names(context.temp_allocator)
	if err == .None {
		for name in names {
			if obs.is_obs_process(name) {obs_running = true}
			if game != "" {continue}
			for entry in s.cfg.watched_games {
				if strings.equal_fold(entry, name) {
					game = entry
					break
				}
			}
		}
	}
	s.obs_process_running = obs_running
	if game != s.detected_game {
		delete(s.detected_game)
		s.detected_game = strings.clone(game)
	}
	return game != ""
}

// Launches OBS after a failed connect when auto-launch is on, no OBS process runs, the cooldown has passed
// and OBS's WebSocket server is on. With it off (as before OBS first ran) Clipmos could not connect, and the
// running OBS would keep Set Up OBS from turning it on. Launch errors are ignored, as in the prototype.
@(private)
maybe_launch_obs :: proc(s: ^Service) {
	if !s.cfg.auto_launch_obs || s.obs_process_running {return}
	if s.launched && time.tick_since(s.last_launch) < LAUNCH_COOLDOWN {return}
	if !obs.websocket_enabled() {return}
	// Any message text the launch allocates is scratch.
	context.allocator = context.temp_allocator
	_, _ = obs.launch_obs(s.cfg.obs_exe_path, s.cfg.obs_port, s.cfg.use_clipmos_obs_profile)
	s.launched = true
	s.last_launch = time.tick_now()
}

// Connects to OBS with the configured address and password and, once connected, checks its scene.
@(private)
connect_obs :: proc(s: ^Service) -> obs.Error {
	err := obs.client_connect(&s.client, s.cfg.obs_host, s.cfg.obs_port, s.cfg.obs_password)
	if err == .None {check_scene(s)}
	return err
}

/*
Asks OBS whether its program scene has a video source and keeps the answer and the scene's name; a
failed check keeps the previous answer. Each change to .Empty posts one warning notice, so a user who
leaves the scene empty is told once rather than every check.
*/
@(private)
check_scene :: proc(s: ^Service) {
	s.since_scene = 0
	name, check, err := obs.check_program_scene(&s.client, context.temp_allocator)
	if err != .None {return}
	if check == .Empty && s.scene_check != .Empty {
		failure(s, "OBS scene '%s' has no capture source", name)
	}
	s.scene_check = check
	if name != s.scene_name {
		delete(s.scene_name)
		s.scene_name = strings.clone(name)
	}
}

// Whether OBS is connected and reports an active recording; a failed status request counts as not.
@(private)
observe_recording :: proc(s: ^Service) -> bool {
	if !obs.client_connected(&s.client) {return false}
	if obs.refresh_record_status(&s.client) != .None {return false}
	return s.client.status.recording
}

@(private)
split_interval :: proc(s: ^Service) -> time.Duration {
	if s.options.split_every > 0 {return s.options.split_every}
	return time.Duration(s.cfg.segment_seconds) * time.Second
}

/*
Finalizes the current segment: SplitRecordFile first (it is retried every time, since the OBS setting
may change), otherwise stop, wait for OBS to finalize, and start again until OBS reports the
recording active. The fallback holds the state lock throughout so no manual action interleaves.
*/
@(private)
split_recording :: proc(s: ^Service) {
	if obs.split_record_file(&s.client) == .None {return}
	sync.mutex_lock(&s.state_mutex)
	defer sync.mutex_unlock(&s.state_mutex)
	_ = obs.stop_recording(&s.client)
	time.sleep(SPLIT_FALLBACK_SLEEP)
	for attempt in 0 ..< RESTART_ATTEMPTS {
		if attempt > 0 {time.sleep(RESTART_RETRY_SLEEP)}
		if obs.start_recording(&s.client, s.cfg.buffer_dir) == .None && s.client.status.recording {return}
	}
}

// Scans the buffer with the cached recording flag, prunes it when `prune` is set, saves the probe cache if
// the scan changed it, and posts the snapshot. Without `probe`, files the cache lacks are not probed (see
// buffer.scan).
@(private)
post_snapshot :: proc(s: ^Service, probe := true, prune := false) {
	now := now_ms()
	// A lost connection forgets the scene check, so reconnecting to an empty scene warns again.
	if !obs.client_connected(&s.client) {s.scene_check = .Unknown}
	status := s.client.status
	status.record_timecode = strings.clone(status.record_timecode, s.allocator)
	status.last_error = strings.clone(status.last_error, s.allocator)
	summary := buffer.scan(s.cfg.buffer_dir, &s.cache, status.recording, now, s.allocator, probe)
	if prune {
		oldest_ms, has := buffer.prune(&summary, s.cfg.rolling_minutes, s.kept[:])
		if has {post(s, Pruned{oldest_ms = oldest_ms})}
	}
	snapshot := Snapshot {
		obs                 = status,
		auto                = service_auto(s),
		detected_game       = strings.clone(s.detected_game, s.allocator),
		obs_process_running = s.obs_process_running,
		scene_check         = s.scene_check,
		scene_name          = strings.clone(s.scene_name, s.allocator),
		buffer              = summary,
		scanned_ms          = now,
	}
	buffer.cache_save(&s.cache, s.cache_path)
	post(s, snapshot)
}

@(private)
notice :: proc(s: ^Service, format: string, args: ..any) {
	post(s, Notice{text = fmt.aprintf(format, ..args, allocator = s.allocator)})
}

@(private)
failure :: proc(s: ^Service, format: string, args: ..any) {
	post(s, Notice{failed = true, text = fmt.aprintf(format, ..args, allocator = s.allocator)})
}

// Pushes `m` to the inbox; if the push fails the message is freed here.
@(private)
post :: proc(s: ^Service, m: Message) {
	m := m
	if host.inbox_push(&s.inbox, m) != nil {
		context.allocator = s.allocator
		message_destroy(&m)
	}
}

@(private)
now_ms :: proc() -> i64 {
	return time.time_to_unix_nano(time.now()) / i64(time.Millisecond)
}
