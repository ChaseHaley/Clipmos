#+build windows
package app_headless_test

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "clipmos:config"
import "clipmos:events"
import "clipmos:mpv"
import "clipmos:montage"
import "clipmos:timeline"
import "cosmos:input"
import "cosmos:platform"
import app "../../src"
import "../support/footage"
import "../support/harness"

/*
Clipmos on the headless platform and WARP, one view or behaviour per test: each starts the app on temporary
folders without the recorder or the GSI server, sets the scene through the app's own procedures or the
pointer and keys, and leaves captures in build/test/captures for review. The scenes with footage play three
4 s segments with a tone, generated with ffmpeg once and kept in build/test/footage.
*/

@(private)
FOOTAGE :: footage.Spec {
	segments = 3,
	secs     = 4,
	fps      = 30,
	tone     = true,
}

// How far before now the generated buffer begins.
@(private)
BUFFER_AGE_MS :: 10 * 60 * 1000

/*
Starts Clipmos on the generated buffer with a CS2 session over it: three rounds with kills, a 3K, an ace, a
plant and a bookmark; marks a 3 s clip, queues two montage parts and shows the middle segment in the viewer.
False (reported) when any of it failed.
*/
@(private)
start_scene :: proc(h: ^harness.Rig) -> bool {
	t := h.t
	media, made := footage.segments(t, FOOTAGE, footage.now_ms() - BUFFER_AGE_MS)
	if !made {return false}
	defer delete(media)
	if !harness.start(h) || !harness.load_buffer(h, media, FOOTAGE.segments) {return false}
	a := h.app
	base := buffer_start(a)
	Spec :: struct {
		at:    i64,
		kind:  events.Kind,
		label: string,
		round: int,
		kills: int,
	}
	specs := [?]Spec {
		{200, .Session_Change, "de_dust2", -1, 0},
		{500, .Round_Start, "Round start", 0, 0},
		{1500, .Kill, "AK-47", 0, 1},
		{2200, .Headshot, "AK-47 HS", 0, 1},
		{3000, .Round_End, events.ROUND_WON_LABEL, 0, 0},
		{3500, .Round_Start, "Round start", 1, 0},
		{4500, .Kill, "M4A1-S", 1, 1},
		{5000, .Multikill_3k, "3K", 1, 3},
		{6000, .Bomb_Planted, "Bomb planted", 1, 0},
		{7000, .Round_End, events.ROUND_LOST_LABEL, 1, 0},
		{7500, .Round_Start, "Round start", 2, 0},
		{9500, .Multikill_5k, "ACE", 2, 5},
		{10500, .Round_End, events.ROUND_WON_LABEL, 2, 0},
		{11000, .Bookmark, "Bookmark", -1, 0},
	}
	for spec, i in specs {
		e := events.Event {
			id           = fmt.tprintf("event-%d", i),
			timestamp_ms = base + spec.at,
			kind         = spec.kind,
			label        = spec.label,
			game         = "CS2",
			map_name     = "de_dust2",
			mode         = "competitive",
			round        = spec.round,
			activity     = "playing",
			kills        = spec.kills,
		}
		events.store_add(&a.event_store, e)
	}
	// A turn rebuilds the sessions after the store changed, as after a GSI event.
	harness.pump(h)
	dust2 := false
	for session in a.sessions.blocks {
		if session.title == "de_dust2" {dust2 = true}
	}
	if !testing.expect(t, dust2, "no de_dust2 session was derived") {return false}
	app.buffer_action_run(a, .Start_Clip, base + 4000)
	app.buffer_action_run(a, .End_Clip, base + 7000)
	_ = montage.add_part(&a.montage, base + 1000, base + 3000, "Round 1")
	_ = montage.add_part(&a.montage, base + 5000, base + 8000, "3K")
	harness.pump(h, 2)
	segments := app.services_segments(a)
	app.viewer_seek_ms(a, segments[1].start_ms + 1500)
	if !testing.expect(t, harness.wait(h, viewer_shows), "the viewer showed no frame") {return false}
	at, known := app.viewer_current_ms(a)
	in_middle := known && at >= segments[1].start_ms && at < segments[2].start_ms
	return testing.expectf(t, in_middle, "the playhead is at %v, not in segment 2", at)
}

// When the buffer's first segment begins.
@(private)
buffer_start :: proc(a: ^app.App) -> i64 {
	return app.services_segments(a)[0].start_ms
}

// The viewer shows a frame and mpv is done loading or seeking.
@(private)
viewer_shows :: proc(a: ^app.App) -> bool {
	_, _, shown := app.viewer_video_image(a)
	return shown && !mpv.player_busy(harness.viewer_player(a))
}

// The Buffer timeline's track as the last frame laid it out.
@(private)
track_rect :: proc(h: ^harness.Rig) -> app.Rect {
	r, drawn := harness.control(h, "timeline.track")
	testing.expect(h.t, drawn, "the timeline's track was not drawn")
	return r
}

// The window x of absolute time `ms` on the Buffer timeline.
@(private)
x_of :: proc(a: ^app.App, ms: i64) -> f32 {
	return math.round(app.timeline_x(a, timeline.abs_to_pos_snapped(a.track, ms)))
}

// The time a press at window x finds on the Buffer timeline.
@(private)
time_at :: proc(h: ^harness.Rig, x: f32) -> i64 {
	return app.timeline_time_at(h.app, track_rect(h), x)
}

// The rows of the open group popover as the last frame drew them, top to bottom; frame scratch.
@(private)
popover_rows :: proc(h: ^harness.Rig) -> []app.Rect {
	rows := make([dynamic]app.Rect, context.temp_allocator)
	for i := 0; ; i += 1 {
		row, drawn := harness.control(h, "timeline.popover.row", i)
		if !drawn {return rows[:]}
		append(&rows, row)
	}
}

// Adds a run of ten events `step_ms` apart from 1 s into the buffer, fits the timeline to the whole buffer
// and returns the marker group's pill nearest the run's middle.
@(private)
dense_group :: proc(h: ^harness.Rig, step_ms: i64) -> (pill: app.Rect, ok: bool) {
	a := h.app
	base := buffer_start(a)
	kinds := [?]events.Kind{.Kill, .Headshot, .Kill, .Multikill_3k, .Kill, .Death, .Kill, .Headshot, .Mvp, .Kill}
	for kind, i in kinds {
		e := events.Event {
			id           = fmt.tprintf("dense-%d", i),
			timestamp_ms = base + 1000 + i64(i) * step_ms,
			kind         = kind,
			label        = fmt.tprintf("Dense event %d", i + 1),
			game         = "CS2",
			map_name     = "de_dust2",
			mode         = "competitive",
			round        = 0,
			activity     = "playing",
		}
		events.store_add(&a.event_store, e)
	}
	app.timeline_fit(a)
	harness.pump(h, 5)
	x := x_of(a, base + 1000 + i64(len(kinds) - 1) * step_ms / 2)
	nearest := max(f32)
	for g in a.timeline.groups {
		if d := abs(g.pill.x + g.pill.width / 2 - x); d < nearest {
			pill, ok, nearest = g.pill, true, d
		}
	}
	ok = testing.expect(h.t, ok, "the dense run is not grouped")
	return
}

// A message too long for one line wraps on its card rather than eliding; the log file has the start and the
// error toast. The capture shows the empty Buffer view with the toast.
@(test)
error_toast_is_logged :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !harness.start(h) {return}
		a := h.app
		{
			// Posted with the app's logger, as the main loop does.
			context.logger = a.telemetry.logger
			app.notify(
				a,
				.Error,
				"OBS error: could not connect to ws://127.0.0.1:4455 because the connection was refused by the " +
				"remote host; check that OBS is running, that its WebSocket server is enabled in Tools, and " +
				"that the port and password in Clipmos Settings match the ones OBS shows there.",
			)
		}
		logs, _ := os.join_path({a.paths.data_dir, "logs"}, context.temp_allocator)
		infos, dir_err := os.read_all_directory_by_path(logs, context.temp_allocator)
		text: string
		for info in infos {
			bytes, read_err := os.read_entire_file(info.fullpath, context.temp_allocator)
			text = string(bytes)
			testing.expectf(t, read_err == nil, "reading %s: %v", info.fullpath, read_err)
		}
		started := strings.contains(text, "Clipmos started")
		testing.expectf(t, started, "no start line in %s (%d files, %v)", logs, len(infos), dir_err)
		logged := strings.contains(text, "toast (error): OBS error")
		testing.expectf(t, logged, "the error toast is not in the log:\n%s", text)
		harness.pump(h, 10)
		harness.capture(h, "buffer_empty")
	})
}

/*
The settings form takes typing: a click focuses the clipboard limit field, Ctrl+A selects it, and keys
typed before the next frame land in order, a Backspace among them, which Save keeps. The form scrolls under
the wheel while its Save button stays inside the window; scrolled back to the top, it is captured.
*/
@(test)
settings_form_takes_typing_and_scrolls :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !harness.start(h) {return}
		a := h.app
		app.settings_open(a)
		harness.pump(h, 3)
		limit, found := harness.control(h, "settings.copy_limit")
		if !testing.expect(t, found, "the clipboard limit field was not drawn") {return}
		at := harness.centre(limit)
		harness.click(h, at)
		app.app_event(a, input.Key_Event{window = a.window, key = .A, modifiers = {.Control}, pressed = true})
		keys := [?]struct {
			key:  input.Key,
			text: string,
		}{{.Digit_4, "4"}, {.Digit_4, "4"}, {.Digit_5, "5"}, {.Digit_7, "7"}, {.Backspace, ""}, {.Digit_6, "6"}}
		for k in keys {
			app.app_event(a, input.Key_Event{window = a.window, key = k.key, pressed = true, text = k.text})
		}
		harness.pump(h, 2)

		harness.wheel(h, at, -20)
		harness.pump(h)
		scrolled, still := harness.control(h, "settings.copy_limit")
		testing.expectf(t, !still || scrolled.y < limit.y, "the wheel did not scroll the form (%v)", scrolled)
		save, shown := harness.control(h, "settings.save")
		inside := shown && save.y >= 0 && save.y + save.height <= f32(a.height)
		testing.expectf(t, inside, "Save Settings is at %v, outside the window", save)
		harness.wheel(h, at, 20)
		harness.pump(h)
		back, _ := harness.control(h, "settings.copy_limit")
		testing.expectf(t, back.y == limit.y, "the form did not scroll back to the top (%v, not %v)", back, limit)
		harness.capture(h, "settings")

		if !harness.click_control(h, "settings.save") {return}
		testing.expect_value(t, a.config.copy_limit_mb, 4456)
	})
}

// Escape declines a question and Enter accepts one; the capture shows a third one asking.
@(test)
confirm_answers_by_key :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !harness.start(h) {return}
		a := h.app
		message := "Delete all completed segments and events in your rolling buffer? (Saved clips are untouched.)"
		answers := [?]struct {
			key:      input.Key,
			accepted: bool,
		}{{.Escape, false}, {.Enter, true}}
		for want in answers {
			question := app.confirm_open(a, message, "Clear Buffer", destructive = true)
			testing.expect(t, app.modal_open(a), "the question is not modal")
			harness.key_event(h, want.key, true)
			answered, accepted := app.confirm_answer(a, &question)
			testing.expectf(t, answered && accepted == want.accepted, "%v answered %v", want.key, accepted)
			testing.expect(t, !app.modal_open(a), "the answered question is still modal")
		}
		_ = app.confirm_open(a, message, "Clear Buffer", destructive = true)
		harness.pump(h, 10)
		harness.capture(h, "confirm")
	})
}

// The event filter survives a restart: what was hidden at exit is hidden at the next start, and showing
// everything again is kept too.
@(test)
event_filter_survives_restart :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		// Each run starts Clipmos on the same folders, expects `want` hidden, changes the filter and exits.
		Run :: struct {
			want:   events.Hidden,
			change: proc(a: ^app.App),
		}
		runs := [?]Run {
			{{}, proc(a: ^app.App) {app.event_filter_chip_click(a, .Kills)}},
			{events.HIDE_ALL &~ {.Kills}, proc(a: ^app.App) {app.event_filter_toggle(a, .Rounds)}},
			{events.HIDE_ALL &~ {.Kills, .Rounds}, proc(a: ^app.App) {app.event_filter_toggle_all(a)}},
			{{}, nil},
		}
		for run, i in runs {
			if !harness.start(h) {return}
			hidden := app.event_filter_hidden(h.app)
			testing.expectf(t, hidden == run.want, "run %d: hidden %v, want %v", i, hidden, run.want)
			if run.change != nil {run.change(h.app)}
			harness.stop(h)
		}
	})
}

// Each appearance style updates the window's requested DWM backdrop and reveals only the sliders that apply
// to it; cancelling restores the saved style and backdrop.
@(test)
appearance_styles_sync_window_backdrop :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !harness.start(h) {return}
		a := h.app
		testing.expect_value(t, a.config.appearance_style, config.Appearance_Style.Ambient)
		testing.expect_value(t, platform.window_backdrop(&a.desktop, a.window), platform.Window_Backdrop.None)

		if !harness.click_control(h, "topbar.settings") {return}
		panel, ok := harness.control(h, "settings.panel")
		if !testing.expect(t, ok, "Settings panel did not open") {return}
		// Scroll down until the Appearance section is visible.
		harness.wheel(h, harness.centre(panel), -18)
		harness.pump(h, 4)

		Case :: struct {
			style:    config.Appearance_Style,
			backdrop: platform.Window_Backdrop,
			ambient:  bool,
			frost:    bool,
		}
		cases := [?]Case {
			{.Mica, .Mica_Alt, false, true},
			{.Adaptive, .Mica_Alt, true, true},
			{.Opaque, .None, false, false},
			{.Ambient, .None, true, true},
		}
		for tc in cases {
			if !harness.click_control(h, "settings.style", int(tc.style)) {return}
			harness.pump(h, 3)
			testing.expect_value(t, a.settings.draft.appearance_style, tc.style)
			testing.expect_value(t, platform.window_backdrop(&a.desktop, a.window), tc.backdrop)
			_, has_ambient := harness.control(h, "settings.ambient_brightness")
			_, has_frost := harness.control(h, "settings.glass_frost")
			testing.expect_value(t, has_ambient, tc.ambient)
			testing.expect_value(t, has_frost, tc.frost)
			if tc.style == .Adaptive {
				harness.pump(h, 8)
				harness.capture(h, "settings_appearance")
			}
		}

		// Save Adaptive, then confirm fullscreen drops the backdrop and leaving fullscreen restores it.
		if !harness.click_control(h, "settings.style", int(config.Appearance_Style.Adaptive)) {return}
		if !harness.click_control(h, "settings.save") {return}
		harness.pump(h, 2)
		testing.expect_value(t, a.config.appearance_style, config.Appearance_Style.Adaptive)
		testing.expect_value(
			t,
			platform.window_backdrop(&a.desktop, a.window),
			platform.Window_Backdrop.Mica_Alt,
		)
		app.app_toggle_fullscreen(a)
		harness.pump(h, 2)
		testing.expect_value(t, platform.window_backdrop(&a.desktop, a.window), platform.Window_Backdrop.None)
		app.app_toggle_fullscreen(a)
		harness.pump(h, 2)
		testing.expect_value(
			t,
			platform.window_backdrop(&a.desktop, a.window),
			platform.Window_Backdrop.Mica_Alt,
		)
	})
}
