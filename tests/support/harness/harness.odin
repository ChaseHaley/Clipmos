#+build windows
/*
Drives the whole Clipmos app on the headless platform and WARP for the *_headless tests: a rig runs the app
on a thread of its own in a temporary folder, turns its loop, sends it the pointer and keys a user would,
finds its controls where the last frame drew them, and writes captures of what it drew to
build/test/captures for review. The app's setup checklist reads the rig's `probe` in place of the disk, so
no test sees the machine's own OBS or FFmpeg.
*/
package harness

import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "clipmos:buffer"
import "clipmos:config"
import "clipmos:mpv"
import "clipmos:recorder"
import "cosmos:host"
import "cosmos:input"
import "cosmos:pixels"
import "cosmos:render"
import clipmos "../../../src"

CAPTURES :: "build/test/captures"

// How long a wait gives the app by default: generous, since WARP renders slowly under the test budget.
WAIT :: 30 * time.Second

Rig :: struct {
	t:         ^testing.T,
	app:       ^clipmos.App,
	// The test's temporary folder, removed after it.
	root:      string,
	// What the setup checklist's disk checks find: a fresh machine until the test says otherwise.
	probe:     clipmos.Setup_Probe,
	// When the last mouse button event happened, in the events' nanoseconds.
	input_ns:  i64,
	// Every line logged on the app's thread and its workers, owned, guarded by `log_mutex`.
	log_mutex: sync.Mutex,
	log_lines: [dynamic]string,
	log_next:  log.Logger,
}

/*
Runs `body` with a rig on a thread of its own, then stops the app it started and removes its folder. mpv's
Direct3D 11 setup throws and catches C++ exceptions, and the test runner stops a test at the first exception
raised on the test's own thread, even a caught one.
*/
run :: proc(t: ^testing.T, body: proc(t: ^testing.T, h: ^Rig)) {
	root, temp_error := os.make_directory_temp("", "clipmos-test-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	h := Rig {
		t    = t,
		root = root,
	}
	worker := thread.create_and_start_with_poly_data2(&h, body, run_body, context)
	thread.join(worker)
	thread.destroy(worker)
	for line in h.log_lines {delete(line)}
	delete(h.log_lines)
	_ = os.remove_all(root)
	delete(root)
}

@(private = "file")
run_body :: proc(h: ^Rig, body: proc(t: ^testing.T, h: ^Rig)) {
	h.log_next = context.logger
	context.logger = {log_line, h, h.log_next.lowest_level, h.log_next.options}
	body(h.t, h)
	stop(h)
}

@(private = "file")
log_line :: proc(
	data: rawptr,
	level: log.Level,
	text: string,
	options: log.Options,
	location := #caller_location,
) {
	h := (^Rig)(data)
	sync.mutex_guard(&h.log_mutex)
	append(&h.log_lines, strings.clone(text))
	h.log_next.procedure(h.log_next.data, level, text, options, location)
}

// How many lines logged so far contain `text`.
logged :: proc(h: ^Rig, text: string) -> int {
	sync.mutex_guard(&h.log_mutex)
	n := 0
	for line in h.log_lines {
		if strings.contains(line, text) {n += 1}
	}
	return n
}

// The data and videos folders under the rig's root, allocated; app_init takes ownership of them.
paths :: proc(h: ^Rig) -> config.Paths {
	data, _ := os.join_path({h.root, "data"}, context.temp_allocator)
	videos, _ := os.join_path({h.root, "videos"}, context.temp_allocator)
	return config.paths_at(data, videos)
}

// A test's app: its folders under the rig's root, every player silent, the test's single-instance id and
// the rig's probe, without the recorder or the GSI server.
options :: proc(h: ^Rig) -> clipmos.App_Options {
	return {paths = paths(h), silent = true, app_id = clipmos.TEST_APP_ID, setup_probe = &h.probe}
}

// Starts Clipmos with `options` and turns its loop `turns` times; false (reported) when it did not start.
@(require_results)
start_with :: proc(h: ^Rig, options: clipmos.App_Options, turns := 3) -> bool {
	stop(h)
	h.app = new(clipmos.App)
	if !testing.expect(h.t, clipmos.app_init(h.app, .Warp, options), "Clipmos did not start") {return false}
	pump(h, turns)
	return true
}

@(require_results)
start :: proc(h: ^Rig) -> bool {
	return start_with(h, options(h))
}

// Stops the app, if one runs; a later start begins afresh.
stop :: proc(h: ^Rig) {
	if h.app == nil {return}
	clipmos.app_destroy(h.app)
	free(h.app)
	h.app = nil
	free_all(context.temp_allocator)
}

// Turns the app's loop `turns` times, drawing a frame each time.
pump :: proc(h: ^Rig, turns := 1) {
	for _ in 0 ..< turns {
		h.app.dirty = true
		clipmos.app_tick(h.app)
		free_all(context.temp_allocator)
	}
}

// Runs the app's loop as its main loop does, sleeping until something wakes it, until `done` holds after a
// turn; false once `timeout` passed without it.
@(require_results)
wait :: proc(h: ^Rig, done: proc(a: ^clipmos.App) -> bool, timeout := WAIT) -> bool {
	start := time.tick_now()
	for {
		turn(h)
		if done(h.app) {return true}
		if time.tick_since(start) >= timeout {return false}
	}
}

// wait with `data` handed to `done`.
@(require_results)
wait_with :: proc(
	h: ^Rig,
	data: ^$T,
	done: proc(a: ^clipmos.App, data: ^T) -> bool,
	timeout := WAIT,
) -> bool {
	start := time.tick_now()
	for {
		turn(h)
		if done(h.app, data) {return true}
		if time.tick_since(start) >= timeout {return false}
	}
}

// Runs the loop for `duration`, as wait does.
idle :: proc(h: ^Rig, duration: time.Duration) {
	start := time.tick_now()
	for time.tick_since(start) < duration {turn(h)}
}

@(private = "file")
turn :: proc(h: ^Rig) {
	clipmos.app_wait(h.app)
	clipmos.app_tick(h.app)
	free_all(context.temp_allocator)
}

// Where the last frame drew the control `key` (with `index`); not found when it did not draw it.
control :: proc(h: ^Rig, key: string, index := 0) -> (r: clipmos.Rect, found: bool) {
	id := clipmos.id_of(key, index)
	for region in h.app.ui.regions {
		if region.id == id {return region.rect, true}
	}
	return
}

centre :: proc(r: clipmos.Rect) -> [2]f32 {
	return {r.x + r.width / 2, r.y + r.height / 2}
}

// Clicks the middle of the control `key`; false (reported) when the last frame did not draw it.
@(require_results)
click_control :: proc(h: ^Rig, key: string, index := 0, loc := #caller_location) -> bool {
	r, found := control(h, key, index)
	if !testing.expectf(h.t, found, "%s %d was not drawn", key, index, loc = loc) {return false}
	click(h, centre(r))
	return true
}

// Runs the loop as wait does until a frame drew the control `key` (with `index`), or, without `drawn`, a
// frame left it out; false once `timeout` passed.
@(require_results)
wait_drawn :: proc(h: ^Rig, key: string, index := 0, drawn := true, timeout := WAIT) -> bool {
	start := time.tick_now()
	for {
		turn(h)
		if _, found := control(h, key, index); found == drawn {return true}
		if time.tick_since(start) >= timeout {return false}
	}
}

@(private = "file")
pixel :: proc(p: [2]f32) -> [2]i32 {
	return {i32(math.round(p.x)), i32(math.round(p.y))}
}

// Moves the pointer to `at`, with `buttons` held, and turns the loop once.
move :: proc(h: ^Rig, at: [2]f32, buttons: input.Mouse_Buttons = {}, modifiers: input.Modifiers = {}) {
	p := pixel(at)
	e := input.Mouse_Move_Event {
		window    = h.app.window,
		x         = p.x,
		y         = p.y,
		buttons   = buttons,
		modifiers = modifiers,
		time_ns   = h.input_ns,
	}
	clipmos.app_event(h.app, e)
	pump(h)
}

/*
Presses or releases the `which` button at `at` and turns the loop twice. The event happens `after` the last
one; the default second keeps two presses from making a double click.
*/
button :: proc(
	h: ^Rig,
	at: [2]f32,
	pressed: bool,
	modifiers: input.Modifiers = {},
	after := time.Second,
	which := input.Mouse_Button.Left,
) {
	h.input_ns += i64(after)
	p := pixel(at)
	e := input.Mouse_Button_Event {
		window    = h.app.window,
		button    = which,
		pressed   = pressed,
		x         = p.x,
		y         = p.y,
		modifiers = modifiers,
		time_ns   = h.input_ns,
	}
	clipmos.app_event(h.app, e)
	pump(h, 2)
}

// Moves to `at` and clicks there with the left button.
click :: proc(h: ^Rig, at: [2]f32, modifiers: input.Modifiers = {}) {
	move(h, at, {}, modifiers)
	button(h, at, true, modifiers)
	button(h, at, false, modifiers, 50 * time.Millisecond)
}

// Moves to `at` and clicks there with the right button.
right_click :: proc(h: ^Rig, at: [2]f32) {
	move(h, at)
	button(h, at, true, which = .Right)
	button(h, at, false, {}, 50 * time.Millisecond, .Right)
}

// Two clicks at `at` 100 ms apart.
double_click :: proc(h: ^Rig, at: [2]f32) {
	click(h, at)
	button(h, at, true, {}, 50 * time.Millisecond)
	button(h, at, false, {}, 50 * time.Millisecond)
}

// Drags the left button from `from` to `to` in eight moves with `modifiers` held and releases it unless
// `hold`. With `double`, the press is the second of a double click.
drag :: proc(h: ^Rig, from, to: [2]f32, modifiers: input.Modifiers = {}, hold := false, double := false) {
	move(h, from, {}, modifiers)
	if double {
		button(h, from, true, modifiers)
		button(h, from, false, modifiers, 50 * time.Millisecond)
	}
	button(h, from, true, modifiers, 50 * time.Millisecond if double else time.Second)
	for i in 1 ..= 8 {
		h.input_ns += i64(50 * time.Millisecond)
		move(h, from + (to - from) * f32(i) / 8, {.Left}, modifiers)
	}
	if !hold {button(h, to, false, modifiers, 50 * time.Millisecond)}
}

// Presses or releases `k` with `modifiers` held and turns the loop twice.
key_event :: proc(h: ^Rig, k: input.Key, pressed: bool, modifiers: input.Modifiers = {}, repeat := false,
	text := "") {
	e := input.Key_Event {
		window    = h.app.window,
		key       = k,
		modifiers = modifiers,
		pressed   = pressed,
		repeat    = repeat,
		text      = text,
	}
	clipmos.app_event(h.app, e)
	pump(h, 2)
}

// Presses and releases `k` with `modifiers` held.
key :: proc(h: ^Rig, k: input.Key, modifiers: input.Modifiers = {}) {
	key_event(h, k, true, modifiers)
	key_event(h, k, false, modifiers)
}

// Turns the wheel `notches` (positive away from the user) at `at` and turns the loop once.
wheel :: proc(h: ^Rig, at: [2]f32, notches: f32, modifiers: input.Modifiers = {}) {
	p := pixel(at)
	e := input.Mouse_Wheel_Event {
		window    = h.app.window,
		x         = p.x,
		y         = p.y,
		delta_y   = notches,
		modifiers = modifiers,
	}
	clipmos.app_event(h.app, e)
	pump(h)
}

// Draws one more frame and reads it back as BGRA rows of the window's width; frame scratch.
@(require_results)
frame_pixels :: proc(h: ^Rig, loc := #caller_location) -> (bgra: []u8, ok: bool) {
	a := h.app
	clipmos.app_frame(a)
	surface := host.surface_get(a.surface)
	if !testing.expect(h.t, surface != nil, "no surface", loc = loc) {return}
	err: render.Error
	bgra, err = render.surface_read_pixels(a.device, surface, context.temp_allocator)
	return bgra, testing.expectf(h.t, err == .None, "reading the frame failed: %v", err, loc = loc)
}

// Draws one more frame and writes it to CAPTURES as `name`.png for review.
capture :: proc(h: ^Rig, name: string, loc := #caller_location) {
	bgra, ok := frame_pixels(h, loc)
	if !ok {return}
	a := h.app
	img, image_error := pixels.image_from_bgra(bgra, int(a.width), {0, 0, int(a.width), int(a.height)})
	if !testing.expectf(h.t, image_error == .None, "%s: converting the frame failed", name, loc = loc) {return}
	defer pixels.image_destroy(&img)
	if !testing.expect_value(h.t, os.make_directory_all(CAPTURES), nil, loc = loc) {return}
	path := fmt.tprintf("%s/%s.png", CAPTURES, name)
	testing.expectf(h.t, pixels.png_write(path, img) == .None, "writing %s failed", path, loc = loc)
}

// Scans `dir` as the recorder scans the buffer folder and hands the app the result as the recorder's
// snapshot; false (reported) unless it holds `want` segments.
@(require_results)
load_buffer :: proc(h: ^Rig, dir: string, want: int, loc := #caller_location) -> bool {
	cache: buffer.Probe_Cache
	buffer.cache_init(&cache, &h.app.tools)
	now := time.time_to_unix_nano(time.now()) / i64(time.Millisecond)
	snapshot: recorder.Message = recorder.Snapshot {
		buffer     = buffer.scan(dir, &cache, false, now),
		scanned_ms = now,
	}
	buffer.cache_destroy(&cache)
	hand_snapshot(h, &snapshot)
	got := len(clipmos.services_segments(h.app))
	return testing.expectf(h.t, got == want, "scanned %d segments, not %d", got, want, loc = loc)
}

// Hands the app `snapshot` as the recorder would, then frees what it kept.
hand_snapshot :: proc(h: ^Rig, snapshot: ^recorder.Message) {
	clipmos.services_recorder_message(h.app, snapshot)
	recorder.message_destroy(snapshot)
}

// The cursor shape the app last gave the platform is the hidden one.
cursor_hidden :: proc(a: ^clipmos.App) -> bool {
	return a.ui.cursor == .Hidden
}

// The viewer's mpv player, whose properties tell what mpv plays.
viewer_player :: proc(a: ^clipmos.App) -> ^mpv.Player {
	return &a.viewer.player
}

// The Editor's initialized players of `kind`, borrowed until the next turn; frame scratch. The harness
// locates them so tests can ask mpv what it plays without depending on the preview's player-ring layout.
editor_players :: proc(a: ^clipmos.App, kind: mpv.Player_Kind) -> []^mpv.Player {
	players := make([dynamic]^mpv.Player, context.temp_allocator)
	if kind == .Audio {
		for &audio in a.editor.player.audio {
			if audio.player.handle != nil {append(&players, &audio.player)}
		}
	} else {
		for &slot in a.editor.player.slots {
			if slot.player.handle != nil {append(&players, &slot.player)}
		}
	}
	return players[:]
}

// The number property `name` as mpv reports it for `p` now; not ok while mpv has none.
property :: proc(p: ^mpv.Player, name: cstring) -> (value: f64, ok: bool) {
	ok = mpv.Mpv_Error(mpv.lib.get_property(p.handle, name, .Double, &value)) == .Success
	return
}

// The flag property `name` as mpv reports it for `p` now; not ok while mpv has none.
property_flag :: proc(p: ^mpv.Player, name: cstring) -> (value: bool, ok: bool) {
	flag: b32
	ok = mpv.Mpv_Error(mpv.lib.get_property(p.handle, name, .Flag, &flag)) == .Success
	return bool(flag), ok
}
