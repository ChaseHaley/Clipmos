package recorder_test

import fake_obs "../support/fake_obs"
import "clipmos:obs"
import "clipmos:process"
import "clipmos:recorder"
import "cosmos:host"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// The prototype's auto-recorder vectors (spec-recording 3.1): 3 s ticks, 6 s grace, auto-record on.
ELAPSED :: 3
DELAY :: 6

@(private = "file")
expect_tick :: proc(
	t: ^testing.T,
	a: ^recorder.Auto,
	game, connected, recording: bool,
	want_state: recorder.Auto_State,
	want_secs: int,
	want_action: recorder.Action,
	loc := #caller_location,
) {
	next, action := recorder.auto_tick(a^, true, game, connected, recording, ELAPSED, DELAY)
	testing.expect_value(t, next.state, want_state, loc = loc)
	testing.expect_value(t, next.secs_without_game, want_secs, loc = loc)
	testing.expect_value(t, action, want_action, loc = loc)
	a^ = next
}

@(test)
auto_starts_with_the_game_and_stops_after_the_grace_period :: proc(t: ^testing.T) {
	a: recorder.Auto
	expect_tick(t, &a, true, true, false, .Recording, 0, .Start_Recording)
	expect_tick(t, &a, false, true, true, .Game_Exited, 3, .None)
	expect_tick(t, &a, true, true, true, .Recording, 0, .None)
	expect_tick(t, &a, false, true, true, .Game_Exited, 3, .None)
	expect_tick(t, &a, false, true, true, .Idle, 0, .Stop_Recording)
}

@(test)
auto_manual_stop_suppresses_until_the_game_exits :: proc(t: ^testing.T) {
	a := recorder.Auto{state = .Recording}
	recorder.auto_on_manual_stop(&a)
	testing.expect_value(t, a.state, recorder.Auto_State.Suppressed)
	expect_tick(t, &a, true, true, false, .Suppressed, 0, .None)
	testing.expect(t, !recorder.wants_obs(a, true, true), "a suppressed recorder must not want OBS")
	expect_tick(t, &a, false, true, false, .Idle, 0, .None)
	expect_tick(t, &a, true, true, false, .Recording, 0, .Start_Recording)
}

@(test)
auto_adopts_a_manual_start_while_the_game_runs :: proc(t: ^testing.T) {
	a := recorder.Auto{state = .Recording}
	recorder.auto_on_manual_start(&a)
	testing.expect_value(t, a.state, recorder.Auto_State.Idle)
	// The game runs and OBS records: the recording is adopted, so closing the game stops it.
	expect_tick(t, &a, true, true, true, .Recording, 0, .None)
	expect_tick(t, &a, false, true, true, .Game_Exited, 3, .None)
	expect_tick(t, &a, false, true, true, .Idle, 0, .Stop_Recording)
}

@(test)
auto_adopts_a_recording_that_ran_before_the_game :: proc(t: ^testing.T) {
	a: recorder.Auto
	// OBS records with no game: the user's recording, left alone.
	expect_tick(t, &a, false, true, true, .Idle, 0, .None)
	// The game starts: adopted without a new StartRecord.
	expect_tick(t, &a, true, true, true, .Recording, 0, .None)
	expect_tick(t, &a, false, true, true, .Game_Exited, 3, .None)
	// The game comes back within the grace delay: the stop is cancelled.
	expect_tick(t, &a, true, true, true, .Recording, 0, .None)
	expect_tick(t, &a, false, true, true, .Game_Exited, 3, .None)
	expect_tick(t, &a, false, true, true, .Idle, 0, .Stop_Recording)
}

@(test)
auto_never_stops_a_manual_start_without_a_game :: proc(t: ^testing.T) {
	a := recorder.Auto{state = .Game_Exited, secs_without_game = 3}
	recorder.auto_on_manual_start(&a)
	for _ in 0 ..< 5 {expect_tick(t, &a, false, true, true, .Idle, 0, .None)}
}

@(test)
auto_never_stops_while_disabled :: proc(t: ^testing.T) {
	a: recorder.Auto
	for game in ([]bool{true, false, false, false}) {
		next, action := recorder.auto_tick(a, false, game, true, true, ELAPSED, DELAY)
		testing.expect_value(t, next.state, recorder.Auto_State.Idle)
		testing.expect_value(t, action, recorder.Action.None)
		a = next
	}
}

@(test)
auto_keeps_ownership_while_obs_is_disconnected :: proc(t: ^testing.T) {
	// The game exits while OBS is unreachable: the owning state stays so a reconnect can still stop it.
	a := recorder.Auto{state = .Recording}
	expect_tick(t, &a, false, false, false, .Recording, 0, .None)
	a = {state = .Game_Exited, secs_without_game = 3}
	expect_tick(t, &a, false, false, false, .Game_Exited, 3, .None)
	// Reconnected and OBS still records: the grace period resumes and the stop happens.
	expect_tick(t, &a, false, true, true, .Idle, 0, .Stop_Recording)
	// Connected and OBS no longer records: someone else stopped it.
	a = {state = .Recording}
	expect_tick(t, &a, false, true, false, .Idle, 0, .None)
}

@(test)
auto_disable_and_enable_rules :: proc(t: ^testing.T) {
	next, action := recorder.auto_tick({state = .Recording}, false, true, true, true, ELAPSED, DELAY)
	testing.expect_value(t, next.state, recorder.Auto_State.Idle)
	testing.expect_value(t, action, recorder.Action.None)

	a := recorder.Auto{state = .Suppressed}
	recorder.auto_on_enabled(&a)
	testing.expect_value(t, a.state, recorder.Auto_State.Idle)
	a = {state = .Game_Exited, secs_without_game = 3}
	recorder.auto_on_enabled(&a)
	testing.expect_value(t, a.state, recorder.Auto_State.Game_Exited)

	testing.expect(t, recorder.wants_obs({}, true, true), "an idle recorder wants OBS while the game runs")
	testing.expect(t, !recorder.wants_obs({}, false, true), "a disabled recorder never wants OBS")
	testing.expect(t, !recorder.wants_obs({}, true, false), "without a game OBS is not needed")

	// A zero grace period stops on the first tick without the game.
	next, action = recorder.auto_tick({state = .Recording}, true, false, true, true, ELAPSED, 0)
	testing.expect_value(t, next.state, recorder.Auto_State.Idle)
	testing.expect_value(t, action, recorder.Action.Stop_Recording)
}

// A recorder service wired to a fake OBS and a temp buffer folder. The watched game is this test
// executable, so the auto-recorder sees its game running for the whole test.
@(private = "file")
Rig :: struct {
	fake:               fake_obs.Server,
	service:            recorder.Service,
	root:               string,
	buffer_dir:         string,
	cache_file:         string,
	// Resolved without a tools folder, so the test never reads the user's.
	tools:              process.Tools,
	port:               int,
	exe:                string,
	snapshots:          int,
	// A snapshot count to wait past.
	mark:               int,
	recording_snapshot: bool,
	// Whether a snapshot showed OBS disconnected; cleared by the test before it disconnects.
	disconnected_seen:  bool,
	notices:            [dynamic]string,
	cleared:            int,
	deleted_ranges:     int,
	fake_started:       bool,
	service_started:    bool,
	// The scene check and scene name of the latest snapshot; the name is owned.
	scene_check:        obs.Scene_Check,
	scene_name:         string,
}

// This executable's file name as the process list shows it.
@(private = "file")
own_exe_name :: proc(allocator := context.allocator) -> string {
	name := os.base(os.args[0])
	if strings.has_suffix(strings.to_lower(name, context.temp_allocator), ".exe") {
		return strings.clone(name, allocator)
	}
	return strings.concatenate({name, ".exe"}, allocator)
}

@(private = "file")
join :: proc(dir, name: string) -> string {
	joined, _ := os.join_path({dir, name}, context.allocator)
	return joined
}

// The test settings: fake OBS, the temp buffer folder, no OBS launch. The strings are borrowed from the rig
// and `watched`; service_start and service_post copy what they keep.
@(private = "file")
rig_settings :: proc(
	r: ^Rig,
	watched: []string,
	auto_record: bool,
	stop_delay_secs := 0,
) -> recorder.Settings {
	return recorder.Settings {
		obs_host = "127.0.0.1",
		obs_port = r.port,
		buffer_dir = r.buffer_dir,
		rolling_minutes = 120,
		segment_seconds = 60,
		auto_record = auto_record,
		auto_stop_delay_secs = stop_delay_secs,
		watched_games = watched,
	}
}

@(private = "file")
rig_start :: proc(
	t: ^testing.T,
	r: ^Rig,
	options: recorder.Options,
	split_supported := true,
	auto_record := true,
	empty_scene := false,
) -> bool {
	root, dir_err := os.make_directory_temp("", "clipmos_recorder_*", context.allocator)
	if !testing.expectf(t, dir_err == nil, "temp dir: %v", dir_err) {return false}
	r.root = root
	r.buffer_dir = join(root, "buffer")
	r.cache_file = join(root, "probe_cache.json")
	r.exe = own_exe_name()
	r.notices = make([dynamic]string)

	port, ok := fake_obs.start(&r.fake, "")
	r.port = port
	if !testing.expect(t, ok, "fake OBS did not start") {return false}
	r.fake_started = true
	fake_obs.set_split_supported(&r.fake, split_supported)
	if empty_scene {
		// Only audio and a hidden capture: nothing that records video.
		items := []fake_obs.Scene_Item {
			{name = "Mic", kind = "wasapi_input_capture", enabled = true},
			{name = "Display Capture", kind = "monitor_capture", enabled = false},
		}
		fake_obs.set_scene(&r.fake, "Empty", items)
	}

	settings := rig_settings(r, {r.exe}, auto_record)
	process.tools_init(&r.tools, "")
	r.service_started = recorder.service_start(
		&r.service,
		settings,
		r.cache_file,
		&r.tools,
		host.Waker{},
		options,
	)
	return testing.expect(t, r.service_started, "the recorder service did not start")
}

// Stops the service (checking that the join is prompt) and the fake, and removes the temp folder.
@(private = "file")
rig_stop :: proc(t: ^testing.T, r: ^Rig) {
	if r.service_started {
		started := time.tick_now()
		recorder.service_stop(&r.service)
		took := time.tick_since(started)
		testing.expectf(t, took < 5 * time.Second, "service_stop took %v", took)
	}
	if r.fake_started {fake_obs.stop(&r.fake)}
	process.tools_destroy(&r.tools)
	if r.root != "" {_ = os.remove_all(r.root)}
	delete(r.root)
	delete(r.buffer_dir)
	delete(r.cache_file)
	delete(r.exe)
	for text in r.notices {delete(text)}
	delete(r.notices)
	delete(r.scene_name)
}

// Takes every queued message, records what the tests look for, and frees them.
@(private = "file")
drain :: proc(t: ^testing.T, r: ^Rig) {
	messages: [dynamic]recorder.Message
	defer delete(messages)
	err := host.inbox_take(recorder.service_inbox(&r.service), &messages)
	testing.expectf(t, err == nil, "inbox_take: %v", err)
	for &m in messages {
		switch v in m {
		case recorder.Snapshot:
			r.snapshots += 1
			if !v.obs.connected {r.disconnected_seen = true}
			game_seen := strings.equal_fold(v.detected_game, r.exe)
			if v.obs.connected && game_seen && v.auto.state == .Recording {r.recording_snapshot = true}
			r.scene_check = v.scene_check
			if v.scene_name != r.scene_name {
				delete(r.scene_name)
				r.scene_name = strings.clone(v.scene_name)
			}
		case recorder.Notice:
			append(&r.notices, strings.clone(v.text))
		case recorder.Cleared:
			r.cleared += 1
		case recorder.Deleted_Range:
			r.deleted_ranges += 1
		case recorder.Pruned:
		}
		recorder.message_destroy(&m)
	}
}

// Polls `done` (draining the inbox in between) until it holds or `timeout` passes.
@(private = "file")
wait_until :: proc(
	t: ^testing.T,
	r: ^Rig,
	done: proc(t: ^testing.T, r: ^Rig) -> bool,
	timeout := 8 * time.Second,
) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < timeout {
		drain(t, r)
		if done(t, r) {return true}
		time.sleep(10 * time.Millisecond)
	}
	drain(t, r)
	return done(t, r)
}

@(private = "file")
index_of :: proc(log: []string, name: string, from := 0) -> int {
	for i in from ..< len(log) {
		if log[i] == name {return i}
	}
	return -1
}

@(private = "file")
count_of :: proc(log: []string, name: string, from := 0) -> int {
	count := 0
	for i in from ..< len(log) {
		if log[i] == name {count += 1}
	}
	return count
}

@(private = "file")
has_notice :: proc(r: ^Rig, text: string) -> bool {
	for notice in r.notices {
		if notice == text {return true}
	}
	return false
}

@(private = "file")
is_recording :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return fake_obs.recording(&r.fake)
}

@(private = "file")
is_stopped :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return !fake_obs.recording(&r.fake)
}

@(private = "file")
has_split :: proc(t: ^testing.T, r: ^Rig) -> bool {
	log := fake_obs.request_log(&r.fake, context.allocator)
	defer fake_obs.log_destroy(log, context.allocator)
	return index_of(log, "SplitRecordFile") >= 0
}

@(private = "file")
stopped_notice :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return has_notice(r, "Stopped rolling buffer")
}

@(private = "file")
saw_recording_snapshot :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return r.recording_snapshot
}

@(test)
service_auto_records_splits_and_honours_manual_stop :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	r: Rig
	options := recorder.Options {
		tick        = 50 * time.Millisecond,
		split_every = 400 * time.Millisecond,
		prune_every = 200 * time.Millisecond,
	}
	// Taken before the service can start recording, so the time to the split is never undercounted.
	started := time.tick_now()
	if !rig_start(t, &r, options) {
		rig_stop(t, &r)
		return
	}
	defer rig_stop(t, &r)

	if !testing.expect(t, wait_until(t, &r, is_recording), "the auto-recorder never started OBS") {return}
	{
		log := fake_obs.request_log(&r.fake, context.allocator)
		defer fake_obs.log_destroy(log, context.allocator)
		set_dir := index_of(log, "SetRecordDirectory")
		start := index_of(log, "StartRecord")
		testing.expectf(t, set_dir >= 0 && set_dir < start, "SetRecordDirectory must precede StartRecord: %v", log)
		directory := fake_obs.record_directory(&r.fake, context.allocator)
		defer delete(directory)
		testing.expect_value(t, directory, r.buffer_dir)
	}

	if !testing.expect(t, wait_until(t, &r, has_split), "the split timer never split the recording") {return}
	// The split waits for split_every of observed recording, minus at most one tick of slack.
	since := time.tick_since(started)
	testing.expectf(t, since >= 350 * time.Millisecond, "the split came after only %v", since)

	testing.expect(t, wait_until(t, &r, saw_recording_snapshot), "no snapshot showed the auto recording")

	recorder.service_post(&r.service, recorder.Cmd_Stop{})
	if !testing.expect(t, wait_until(t, &r, is_stopped), "manual Stop did not stop the recording") {return}
	// The notice follows OBS's reply, so it may arrive a moment after the fake has stopped.
	testing.expect(t, wait_until(t, &r, stopped_notice), "manual Stop posted no notice")

	starts_before: int
	{
		log := fake_obs.request_log(&r.fake, context.allocator)
		defer fake_obs.log_destroy(log, context.allocator)
		starts_before = count_of(log, "StartRecord")
	}
	// Ten ticks (each posts a snapshot) with the game still running must not restart a recording the user
	// stopped.
	r.mark = r.snapshots
	testing.expect(t, wait_until(t, &r, ten_more_snapshots), "the loop stopped ticking")
	testing.expect(t, !fake_obs.recording(&r.fake), "the recording restarted after a manual Stop")
	testing.expect_value(t, recorder.service_auto(&r.service).state, recorder.Auto_State.Suppressed)
	{
		log := fake_obs.request_log(&r.fake, context.allocator)
		defer fake_obs.log_destroy(log, context.allocator)
		testing.expect_value(t, count_of(log, "StartRecord"), starts_before)
	}
	testing.expect(t, r.snapshots > 0, "no snapshots arrived")
}

@(private = "file")
ten_more_snapshots :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return r.snapshots >= r.mark + 10
}

// After the first SplitRecordFile, a StopRecord, then two StartRecords (the first restart is made to
// fail), with OBS recording again.
@(private = "file")
fell_back :: proc(t: ^testing.T, r: ^Rig) -> bool {
	log := fake_obs.request_log(&r.fake, context.allocator)
	defer fake_obs.log_destroy(log, context.allocator)
	split := index_of(log, "SplitRecordFile")
	if split < 0 {return false}
	stop := index_of(log, "StopRecord", split + 1)
	if stop < 0 {return false}
	return count_of(log, "StartRecord", stop + 1) >= 2 && fake_obs.recording(&r.fake)
}

@(test)
service_falls_back_to_stop_and_start_when_split_is_unsupported :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	r: Rig
	options := recorder.Options {
		tick        = 50 * time.Millisecond,
		// Long enough that the restarted recording stays observable before the next fallback stops it.
		split_every = time.Second,
	}
	if !rig_start(t, &r, options, split_supported = false) {
		rig_stop(t, &r)
		return
	}
	defer rig_stop(t, &r)

	if !testing.expect(t, wait_until(t, &r, is_recording), "the auto-recorder never started OBS") {return}
	// The restart right after the fallback's stop fails once, so the retry has to bring it back.
	fake_obs.set_start_fails(&r.fake, 1)
	if !wait_until(t, &r, fell_back) {
		log := fake_obs.request_log(&r.fake, context.allocator)
		defer fake_obs.log_destroy(log, context.allocator)
		testing.expectf(t, false, "the split fallback did not stop and restart the recording: %v", log)
	}
}

@(private = "file")
reconnected :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return fake_obs.connections(&r.fake) >= 2 && fake_obs.recording(&r.fake)
}

@(private = "file")
saw_disconnected :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return r.disconnected_seen
}

@(private = "file")
connected_notice :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return has_notice(r, "Connected to OBS WebSocket")
}

@(private = "file")
buffer_replies :: proc(t: ^testing.T, r: ^Rig) -> bool {
	if r.cleared != 1 || r.deleted_ranges != 1 {return false}
	if !has_notice(r, "Cleared buffer (0 segments deleted)") {return false}
	return has_notice(r, `Deleted "Mirage" (0 segments removed)`)
}

@(test)
service_commands_split_now_reconnect_and_reply :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	r: Rig
	// The split timer is out of the way, so only Cmd_Split_Now can split.
	options := recorder.Options {
		tick        = 50 * time.Millisecond,
		split_every = time.Hour,
	}
	if !rig_start(t, &r, options) {
		rig_stop(t, &r)
		return
	}
	defer rig_stop(t, &r)

	if !testing.expect(t, wait_until(t, &r, is_recording), "the auto-recorder never started OBS") {return}

	// A dropped connection is reconnected by the loop while the game runs.
	fake_obs.drop_connection(&r.fake)
	testing.expect(t, wait_until(t, &r, reconnected), "the loop did not reconnect to OBS")

	recorder.service_post(&r.service, recorder.Cmd_Split_Now{})
	testing.expect(t, wait_until(t, &r, has_split), "Cmd_Split_Now did not split the recording")

	r.disconnected_seen = false
	recorder.service_post(&r.service, recorder.Cmd_Disconnect{})
	testing.expect(t, wait_until(t, &r, saw_disconnected), "Cmd_Disconnect did not disconnect")

	recorder.service_post(&r.service, recorder.Cmd_Connect{})
	testing.expect(t, wait_until(t, &r, connected_notice), "Cmd_Connect posted no success notice")

	recorder.service_post(&r.service, recorder.Cmd_Clear_Buffer{})
	recorder.service_post(&r.service, recorder.Cmd_Delete_Range{start_ms = 0, end_ms = 1, title = "Mirage"})
	testing.expect(t, wait_until(t, &r, buffer_replies), "Clear/Delete-range replies are missing")

	r.mark = r.snapshots
	recorder.service_post(&r.service, recorder.Cmd_Rescan{})
	testing.expect(t, wait_until(t, &r, snapshot_after_mark), "Cmd_Rescan posted no snapshot")
}

@(private = "file")
snapshot_after_mark :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return r.snapshots > r.mark
}

// Stops the service now (so the test can look at OBS afterwards); rig_stop then skips it.
@(private = "file")
stop_service :: proc(r: ^Rig) {
	recorder.service_stop(&r.service)
	r.service_started = false
}

@(test)
service_stop_ends_a_recording_the_auto_recorder_owns :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	r: Rig
	if !rig_start(t, &r, {tick = 50 * time.Millisecond, split_every = time.Hour}) {
		rig_stop(t, &r)
		return
	}
	defer rig_stop(t, &r)

	if !testing.expect(t, wait_until(t, &r, is_recording), "the auto-recorder never started OBS") {return}
	testing.expect(t, wait_until(t, &r, saw_recording_snapshot), "no snapshot showed the auto recording")
	stop_service(&r)
	testing.expect(t, !fake_obs.recording(&r.fake), "an auto-started recording outlived the service")
}

@(test)
service_stop_leaves_a_user_recording_running :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	r: Rig
	// Auto-record is off, so the only recording is the one the user starts.
	if !rig_start(t, &r, {tick = 50 * time.Millisecond, split_every = time.Hour}, auto_record = false) {
		rig_stop(t, &r)
		return
	}
	defer rig_stop(t, &r)

	recorder.service_post(&r.service, recorder.Cmd_Connect{})
	testing.expect(t, wait_until(t, &r, connected_notice), "Cmd_Connect posted no success notice")
	recorder.service_post(&r.service, recorder.Cmd_Start{})
	if !testing.expect(t, wait_until(t, &r, is_recording), "Cmd_Start did not start OBS") {return}
	testing.expect_value(t, recorder.service_auto(&r.service).state, recorder.Auto_State.Idle)
	stop_service(&r)
	testing.expect(t, fake_obs.recording(&r.fake), "service_stop stopped a recording the user started")
}

@(private = "file")
is_auto_recording :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return recorder.service_auto(&r.service).state == .Recording
}

@(test)
service_stops_an_adopted_user_recording_after_the_game_exits :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	r: Rig
	// Auto-record starts off, so the service's first tick, which runs at once, leaves OBS alone and the
	// recording Cmd_Start makes is the user's.
	options := recorder.Options {
		tick        = 300 * time.Millisecond,
		split_every = time.Hour,
	}
	if !rig_start(t, &r, options, auto_record = false) {
		rig_stop(t, &r)
		return
	}
	defer rig_stop(t, &r)

	recorder.service_post(&r.service, recorder.Cmd_Connect{})
	recorder.service_post(&r.service, recorder.Cmd_Start{})
	if !testing.expect(t, wait_until(t, &r, is_recording), "Cmd_Start did not start OBS") {return}
	recorder.service_post(&r.service, recorder.Cmd_Settings{rig_settings(&r, {r.exe}, true)})
	testing.expect(t, wait_until(t, &r, is_auto_recording), "the user's recording was not adopted")
	{
		log := fake_obs.request_log(&r.fake, context.allocator)
		defer fake_obs.log_destroy(log, context.allocator)
		testing.expect_value(t, count_of(log, "StartRecord"), 1)
	}

	// The game "exits": the watched list no longer names a running process.
	exited := time.tick_now()
	settings := rig_settings(&r, {"clipmos_not_running.exe"}, true, 1)
	recorder.service_post(&r.service, recorder.Cmd_Settings{settings})
	stopped := wait_until(t, &r, is_stopped)
	testing.expect(t, stopped, "the adopted recording was not stopped after the game exited")
	// One second of grace, of which at most one tick may have passed before the settings changed.
	waited := time.tick_since(exited)
	testing.expectf(t, waited >= 600 * time.Millisecond, "stopped after only %v", waited)
	testing.expect_value(t, recorder.service_auto(&r.service).state, recorder.Auto_State.Idle)
}

@(private = "file")
EMPTY_SCENE_NOTICE :: "OBS scene 'Empty' has no capture source"

@(private = "file")
scene_is_empty :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return r.scene_check == .Empty && has_notice(r, EMPTY_SCENE_NOTICE)
}

@(private = "file")
scene_is_ok :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return r.scene_check == .Ok && r.scene_name == "Gameplay"
}

@(test)
service_warns_once_about_an_empty_obs_scene :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	r: Rig
	options := recorder.Options {
		tick              = 50 * time.Millisecond,
		split_every       = time.Hour,
		scene_check_every = 100 * time.Millisecond,
	}
	if !rig_start(t, &r, options, empty_scene = true) {
		rig_stop(t, &r)
		return
	}
	defer rig_stop(t, &r)

	if !testing.expect(t, wait_until(t, &r, scene_is_empty), "the empty scene was not reported") {return}
	testing.expect_value(t, r.scene_name, "Empty")
	// Later checks find the same empty scene and stay quiet.
	r.mark = scene_checks(&r)
	testing.expect(t, wait_until(t, &r, checked_three_more_times), "the scene was not checked again")
	warnings := 0
	for text in r.notices {
		if text == EMPTY_SCENE_NOTICE {warnings += 1}
	}
	testing.expect_value(t, warnings, 1)

	gameplay := []fake_obs.Scene_Item{{name = "Display Capture", kind = "monitor_capture", enabled = true}}
	fake_obs.set_scene(&r.fake, "Gameplay", gameplay)
	testing.expect(t, wait_until(t, &r, scene_is_ok), "the scene with a capture source was not seen")
}

@(private = "file")
scene_checks :: proc(r: ^Rig) -> int {
	log := fake_obs.request_log(&r.fake, context.allocator)
	defer fake_obs.log_destroy(log, context.allocator)
	return count_of(log, "GetSceneItemList")
}

@(private = "file")
checked_three_more_times :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return scene_checks(r) >= r.mark + 3
}
