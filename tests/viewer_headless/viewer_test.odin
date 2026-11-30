#+build windows
package viewer_headless_test

import "core:testing"
import "core:time"
import "clipmos:buffer"
import "clipmos:mpv"
import "clipmos:recorder"
import "cosmos:ui"
import app "../../src"
import "../support/footage"
import "../support/harness"

// The Buffer view's viewer, on the headless platform and WARP with three ffmpeg-generated 15 s segments:
// speed and frame stepping reach mpv, a click on the video plays and a double-click goes fullscreen, the
// dock's Start clip opens a 30 s range, its volume reaches mpv, and the paused viewer does not reload while
// the buffer grows or prunes elsewhere, but reloads once when the playhead's own segment goes.

@(private = "file")
FOOTAGE :: footage.Spec {
	segments = 3,
	secs     = 15,
	fps      = 30,
}

@(test)
viewer_edges :: proc(t: ^testing.T) {
	harness.run(t, run)
}

// Absolute time maps onto a buffer EDL and back: a time in a gap goes to the next part's start, a part's end
// is inside it, an EDL position on a boundary belongs to the later part, and times outside go to the ends.
@(test)
buffer_edl_maps_absolute_time :: proc(t: ^testing.T) {
	parts := []app.Buffer_Part{{path = "a", start_ms = 10_000, length = 2}, {path = "b", start_ms = 15_000, length = 3}}
	Case :: struct {
		ms:     i64,
		secs:   f64,
		inside: bool,
	}
	cases := [?]Case {
		{9_000, 0, false},
		{10_000, 0, true},
		{11_500, 1.5, true},
		{12_000, 2, true},
		{13_000, 2, false},
		{16_000, 3, true},
		{20_000, 5, false},
	}
	for c in cases {
		secs, inside := app.buffer_parts_secs(parts, c.ms)
		testing.expectf(t, secs == c.secs && inside == c.inside, "%d ms: got %v s, inside %v", c.ms, secs, inside)
	}
	testing.expect_value(t, app.buffer_parts_ms(parts, 1), i64(11_000))
	testing.expect_value(t, app.buffer_parts_ms(parts, 2), i64(15_000))
	testing.expect_value(t, app.buffer_parts_ms(parts, 9), i64(18_000))
	testing.expect_value(t, app.buffer_parts_index(parts, 13_000), 1)
	testing.expect_value(t, app.buffer_parts_index(parts, 30_000), 1)
	testing.expect_value(t, app.buffer_parts_total(parts), 5.0)
}

@(private = "file")
run :: proc(t: ^testing.T, h: ^harness.Rig) {
	media, made := footage.segments(t, FOOTAGE, footage.now_ms() - 10 * 60 * 1000)
	if !made {return}
	defer delete(media)
	if !harness.start(h) || !harness.load_buffer(h, media, FOOTAGE.segments) {return}
	a := h.app
	harness.pump(h, 2)
	app.viewer_seek_ms(a, app.services_segments(a)[1].start_ms + 1500)
	if !testing.expect(t, harness.wait(h, shows), "the viewer showed no frame") {return}

	check_speed(h)
	check_step(h)
	check_video_clicks(h)
	check_start_button(h)
	check_volume(h)
	check_reload_cadence(h)
}

// viewer_set_speed reaches mpv, down to the slowest chip.
@(private = "file")
check_speed :: proc(h: ^harness.Rig) {
	app.viewer_set_speed(h.app, 0.1)
	slowest :: proc(a: ^app.App) -> bool {return abs(mpv_double(a, "speed") - 0.1) < 1e-6}
	testing.expectf(h.t, harness.wait(h, slowest), "mpv speed %v", mpv_double(h.app, "speed"))
	app.viewer_set_speed(h.app, 1)
}

// A frame step while paused moves on by one 30 fps frame.
@(private = "file")
check_step :: proc(h: ^harness.Rig) {
	t, a := h.t, h.app
	testing.expect(t, !app.viewer_playing(a), "the viewer is playing")
	Step :: struct {
		before: f64,
	}
	step := Step{mpv_double(a, "time-pos")}
	app.viewer_step_frame(a, true)
	// mpv plays up to the next frame and pauses again, which takes a few loop turns.
	stepped :: proc(a: ^app.App, step: ^Step) -> bool {
		return mpv_double(a, "time-pos") != step.before && mpv_flag(a, "pause")
	}
	testing.expect(t, harness.wait_with(h, &step, stepped), "the frame step never landed")
	harness.idle(h, 200 * time.Millisecond)
	delta := mpv_double(a, "time-pos") - step.before
	testing.expectf(t, delta > 0 && delta < 0.1, "a frame step moved %.4f s", delta)
	testing.expect(t, !app.viewer_playing(a), "stepping started playback")
}

// A click on the video toggles play; a double-click toggles fullscreen and leaves play where it was.
@(private = "file")
check_video_clicks :: proc(h: ^harness.Rig) {
	t, a := h.t, h.app
	app.viewer_set_playing(a, false)
	harness.pump(h, 3)
	at := harness.centre(app.viewer_box(a))
	harness.click(h, at)
	testing.expect(t, app.viewer_playing(a), "a click on the video did not play")
	harness.click(h, at)
	testing.expect(t, !app.viewer_playing(a), "a second click on the video did not pause")
	harness.double_click(h, at)
	testing.expect(t, app.app_fullscreen(a), "a double-click on the video did not go fullscreen")
	testing.expect(t, !app.viewer_playing(a), "a double-click left the video playing")
	app.app_toggle_fullscreen(a)
	harness.pump(h, 10)
	testing.expect(t, !app.app_fullscreen(a), "fullscreen did not end")
}

// The dock's Start clip button with no range starts it at the playhead and ends it 30 s later.
@(private = "file")
check_start_button :: proc(h: ^harness.Rig) {
	t, a := h.t, h.app
	app.buffer_action_run(a, .Clear_Range)
	app.viewer_seek_ms(a, app.services_segments(a)[0].start_ms + 2000)
	if !testing.expect(t, harness.wait(h, shows), "the seek showed no frame") {return}
	playhead, _ := app.viewer_current_ms(a)
	if !harness.click_control(h, "dock.start_clip") {return}
	r := a.clip_range
	testing.expect(t, r.has_in && r.has_out, "Start clip opened no range")
	testing.expect_value(t, r.in_ms, playhead)
	testing.expect_value(t, r.out_ms - r.in_ms, i64(30_000))
	app.buffer_action_run(a, .Clear_Range)
	harness.pump(h, 3)
}

// The dock's volume slider sets mpv's volume and the level survives a clip preview and the buffer reload
// after it; the speaker button mutes mpv (volume 0) and unmutes it.
@(private = "file")
check_volume :: proc(h: ^harness.Rig) {
	t, a := h.t, h.app
	harness.pump(h, 3)
	r, shown := harness.control(h, "dock.volume_slider")
	if !testing.expect(t, shown, "the inline volume slider is not shown") {return}
	thumb := ui.SLIDER_THUMB * a.scale
	harness.click(h, {r.x + thumb / 2 + (r.width - thumb) * 0.3, r.y + r.height / 2})
	level := app.volume_of(a, .Viewer).level
	testing.expectf(t, abs(level - 30) <= 1, "the slider set %d%%", level)
	reaches :: proc(a: ^app.App) -> bool {
		v := app.volume_of(a, .Viewer)
		want := 0.0 if v.muted else f64(v.level)
		return abs(mpv_double(a, "volume") - want) < 0.5
	}
	testing.expectf(t, harness.wait(h, reaches), "mpv's volume is %v", mpv_double(a, "volume"))

	// A clip preview and the buffer reload after it keep the level.
	segments := app.services_segments(a)
	app.viewer_preview_clip(a, buffer.Clip{filename = "segment_1.mp4", path = segments[0].path})
	if testing.expect(t, harness.wait(h, shows), "the preview showed no frame") {
		testing.expectf(t, harness.wait(h, reaches), "previewing, mpv's volume is %v", mpv_double(a, "volume"))
	}
	app.viewer_exit_preview(a)
	if testing.expect(t, harness.wait(h, shows), "the buffer did not come back") {
		testing.expectf(t, harness.wait(h, reaches), "after the buffer reload mpv's volume is %v",
			mpv_double(a, "volume"))
	}

	muted :: proc(a: ^app.App) -> bool {return app.volume_of(a, .Viewer).muted}
	if !harness.click_control(h, "dock.volume") {return}
	testing.expect(t, muted(a), "the speaker button did not mute")
	testing.expectf(t, harness.wait(h, reaches), "muted, mpv's volume is %v", mpv_double(a, "volume"))
	if !harness.click_control(h, "dock.volume") {return}
	testing.expect(t, !muted(a), "the speaker button did not unmute")
	testing.expectf(t, harness.wait(h, reaches), "unmuted, mpv's volume is %v", mpv_double(a, "volume"))
}

// The line the app logs for each viewer load.
@(private = "file")
LOAD_LINE :: "viewer load #"

// Paused, the viewer never reloads for a growing recording or for pruning elsewhere; losing the playhead's
// own segment reloads exactly once.
@(private = "file")
check_reload_cadence :: proc(h: ^harness.Rig) {
	t, a := h.t, h.app
	app.viewer_seek_ms(a, app.services_segments(a)[1].start_ms + 1500)
	if !testing.expect(t, harness.wait(h, shows), "the seek showed no frame") {return}
	loads := harness.logged(h, LOAD_LINE)
	for _ in 0 ..< 10 {
		rescan(h, proc(s: ^buffer.Summary) {
			last := &s.segments[len(s.segments) - 1]
			last.is_active = true
			last.duration_secs += 3
			last.modified_ms += 3000
			last.end_ms += 3000
		})
		harness.idle(h, 150 * time.Millisecond)
	}
	grown := harness.logged(h, LOAD_LINE) - loads
	testing.expectf(t, grown == 0, "a growing segment reloaded %d times", grown)

	before, _ := app.viewer_current_ms(a)
	rescan(h, prune_oldest)
	harness.idle(h, 200 * time.Millisecond)
	pruned := harness.logged(h, LOAD_LINE) - loads
	testing.expectf(t, pruned == 0, "pruning reloaded %d times", pruned)
	after, _ := app.viewer_current_ms(a)
	testing.expectf(t, abs(after - before) < 100, "the playhead moved from %v to %v", before, after)

	rescan(h, prune_oldest)
	harness.pump(h)
	_, _, kept := app.viewer_video_image(a)
	testing.expect(t, kept, "the picture was dropped during the reload")
	testing.expect(t, harness.wait(h, shows), "the reload showed no frame")
	harness.idle(h, 200 * time.Millisecond)
	removed := harness.logged(h, LOAD_LINE) - loads
	testing.expectf(t, removed == 1, "removal reloaded %d times", removed)
}

// Hands the app a rescan of the buffer it has, changed by `change`, as the recorder's next snapshot.
@(private = "file")
rescan :: proc(h: ^harness.Rig, change: proc(s: ^buffer.Summary)) {
	summary := buffer.summary_clone(app.services_snapshot(h.app).buffer)
	change(&summary)
	snapshot: recorder.Message = recorder.Snapshot {
		buffer     = summary,
		scanned_ms = footage.now_ms(),
	}
	harness.hand_snapshot(h, &snapshot)
}

@(private = "file")
prune_oldest :: proc(s: ^buffer.Summary) {
	oldest := s.segments[0]
	delete(oldest.filename, s.segments.allocator)
	delete(oldest.path, s.segments.allocator)
	ordered_remove(&s.segments, 0)
	s.oldest_ms = s.segments[0].start_ms
}

@(private = "file")
shows :: proc(a: ^app.App) -> bool {
	_, _, shown := app.viewer_video_image(a)
	return shown && !mpv.player_busy(harness.viewer_player(a))
}

// The number property `name` of the viewer's player, as mpv has it now.
@(private = "file")
mpv_double :: proc(a: ^app.App, name: cstring) -> f64 {
	value, _ := harness.property(harness.viewer_player(a), name)
	return value
}

@(private = "file")
mpv_flag :: proc(a: ^app.App, name: cstring) -> bool {
	value, _ := harness.property_flag(harness.viewer_player(a), name)
	return value
}
