#+build windows
package viewer_headless_test

import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import w "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"
import "clipmos:buffer"
import "clipmos:events"
import "clipmos:config"
import "clipmos:recorder"
import "clipmos:mpv"
import "clipmos:timeline"
import "cosmos:input"
import "cosmos:ui"
import app "../../src"

// The Buffer view's viewer and timeline edges the owner sees, on the headless platform and WARP with three
// ffmpeg-generated 15 s segments: speed and frame stepping reach mpv, Start clip opens a 30 s range, Alt+drag
// on a handle moves the whole range, and the paused viewer does not reload while the buffer grows or prunes
// elsewhere, but reloads once when the playhead's own segment goes. Without ffmpeg the test logs and passes.

foreign import kernel32 "system:kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	SetFileTime :: proc(file: w.HANDLE, creation, last_access, last_write: ^w.FILETIME) -> w.BOOL ---
}

@(private = "file")
SEGMENTS :: 3
@(private = "file")
SEGMENT_MS :: 15_000

@(test)
viewer_edges :: proc(t: ^testing.T) {
	root, temp_error := os.make_directory_temp("", "clipmos-viewer-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(root)
	defer {_ = os.remove_all(root)}
	media, _ := os.join_path({root, "media"}, context.allocator)
	defer delete(media)
	base := time.time_to_unix_nano(time.now()) / i64(time.Millisecond) - 10 * 60 * 1000
	if !make_segments(t, media, base) {
		log.info("ffmpeg is unavailable: the viewer test needs footage and is skipped")
		return
	}
	// mpv's Direct3D 11 setup throws and catches C++ exceptions, which stop a test on its own thread, so the
	// app runs on a thread of its own (see tests/mpv_headless).
	worker := thread.create_and_start_with_poly_data3(t, root, media, run, context)
	thread.join(worker)
	thread.destroy(worker)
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
run :: proc(t: ^testing.T, root, media: string) {
	data, _ := os.join_path({root, "data"}, context.temp_allocator)
	videos, _ := os.join_path({root, "videos"}, context.temp_allocator)
	a := new(app.App)
	defer free(a)
	options := app.App_Options {
		paths    = config.paths_at(data, videos),
		services = false,
		silent   = true,
		app_id   = app.TEST_APP_ID,
	}
	started := app.app_init(a, .Warp, options)
	defer app.app_destroy(a)
	if !testing.expect(t, started, "Clipmos did not start") {return}
	cache: buffer.Probe_Cache
	buffer.cache_init(&cache, &a.tools)
	now := time.time_to_unix_nano(time.now()) / i64(time.Millisecond)
	a.services.snapshot = recorder.Snapshot{buffer = buffer.scan(media, &cache, false, now), scanned_ms = now}
	buffer.cache_destroy(&cache)
	add_events(a)
	segs := &app.services_snapshot(a).buffer.segments
	if !testing.expectf(t, len(segs) == SEGMENTS, "scanned %d segments", len(segs)) {return}
	pump(a, 2, nil)
	app.viewer_seek_ms(a, segs[1].start_ms + 1500)
	if !testing.expect(t, pump(a, 600, shows), "the viewer showed no frame") {return}

	check_speed(t, a)
	check_step(t, a)
	check_mark_in(t, a)
	check_alt_drag(t, a)
	check_video_clicks(t, a)
	check_start_button(t, a)
	check_volume(t, a)
	check_track_click(t, a)
	check_group_popover(t, a)
	check_group_click(t, a)
	check_wheel(t, a)
	check_pan_while_playing(t, a)
	check_reload_cadence(t, a)
}

// viewer_set_speed reaches mpv, down to the slowest chip.
@(private = "file")
check_speed :: proc(t: ^testing.T, a: ^app.App) {
	app.viewer_set_speed(a, 0.1)
	pump(a, 100, proc(a: ^app.App) -> bool {return abs(mpv_double(a, "speed") - 0.1) < 1e-6})
	speed := mpv_double(a, "speed")
	testing.expectf(t, abs(speed - 0.1) < 1e-6, "mpv speed %v", speed)
	app.viewer_set_speed(a, 1)
}

// A frame step while paused moves on by one 30 fps frame.
@(private = "file")
check_step :: proc(t: ^testing.T, a: ^app.App) {
	testing.expect(t, !app.viewer_playing(a), "the viewer is playing")
	before := a.viewer.player.state.time_pos
	app.viewer_step_frame(a, true)
	// mpv plays up to the next frame and pauses again, which takes a few loop turns.
	for _ in 0 ..< 300 {
		pump(a, 1, nil)
		s := a.viewer.player.state
		if s.time_pos != before && s.paused {break}
	}
	pump(a, 20, nil)
	delta := a.viewer.player.state.time_pos - before
	testing.expectf(t, delta > 0 && delta < 0.1, "a frame step moved %.4f s", delta)
	testing.expect(t, !app.viewer_playing(a), "stepping started playback")
}

// Start clip with no range opens a 30 s range, ending at the buffer's end at most.
@(private = "file")
check_mark_in :: proc(t: ^testing.T, a: ^app.App) {
	segs := app.services_snapshot(a).buffer.segments
	timeline.range_clear(&a.buf.range)
	at := segs[0].start_ms + 1000
	app.mark_in(a, at)
	testing.expect(t, a.buf.range.has_in && a.buf.range.has_out, "Start clip opened no range")
	testing.expect_value(t, a.buf.range.out_ms - a.buf.range.in_ms, i64(30_000))
	timeline.range_clear(&a.buf.range)
	end := a.track.items[len(a.track.items) - 1].end_ms
	app.mark_in(a, end - 5000)
	testing.expect(t, a.buf.range.has_out, "Start clip near the end opened no range")
	testing.expect_value(t, a.buf.range.out_ms, end)
	timeline.range_clear(&a.buf.range)
}

// Alt+drag on the End handle shifts both bounds by the same amount and keeps the length.
@(private = "file")
check_alt_drag :: proc(t: ^testing.T, a: ^app.App) {
	segs := app.services_snapshot(a).buffer.segments
	timeline.range_clear(&a.buf.range)
	start := segs[0].start_ms + 2000
	app.mark_in(a, start)
	timeline.range_mark_out(&a.buf.range, start + 5000)
	pump(a, 3, nil)
	tl := a.timeline
	sec := timeline.abs_to_pos_snapped(a.track, a.buf.range.out_ms)
	x := app.timeline_x(a, sec)
	y := tl.track.y + tl.track.height / 2
	alt := input.Modifiers{.Alt}
	dx := f32(60)
	move(a, {x, y}, {}, alt)
	button(a, {x, y}, true, 0, alt)
	move(a, {x + dx, y}, {.Left}, alt)
	button(a, {x + dx, y}, false, 0, alt)
	moved_in := a.buf.range.in_ms - start
	moved_out := a.buf.range.out_ms - (start + 5000)
	testing.expectf(t, moved_in > 0, "the range did not move (in moved %d ms)", moved_in)
	testing.expect_value(t, moved_out, moved_in)
	testing.expect_value(t, a.buf.range.out_ms - a.buf.range.in_ms, i64(5000))
	timeline.range_clear(&a.buf.range)
	pump(a, 10, nil)
}

// A click on the video toggles play; a double-click toggles fullscreen and leaves play where it was.
@(private = "file")
check_video_clicks :: proc(t: ^testing.T, a: ^app.App) {
	app.viewer_set_playing(a, false)
	pump(a, 3, nil)
	box := app.viewer_box(a)
	at := [2]f32{box.x + box.width / 2, box.y + box.height / 2}
	move(a, at)
	click(a, at, 1_000_000_000)
	testing.expect(t, app.viewer_playing(a), "a click on the video did not play")
	click(a, at, 3_000_000_000)
	testing.expect(t, !app.viewer_playing(a), "a second click on the video did not pause")
	click(a, at, 5_000_000_000)
	click(a, at, 5_100_000_000)
	testing.expect(t, app.app_fullscreen(a), "a double-click on the video did not go fullscreen")
	testing.expect(t, !app.viewer_playing(a), "a double-click left the video playing")
	app.app_toggle_fullscreen(a)
	pump(a, 10, nil)
	testing.expect(t, !app.app_fullscreen(a), "fullscreen did not end")
}

// The dock's Start clip button with no range starts it at the playhead and ends it 30 s later.
@(private = "file")
check_start_button :: proc(t: ^testing.T, a: ^app.App) {
	segs := app.services_snapshot(a).buffer.segments
	timeline.range_clear(&a.buf.range)
	app.viewer_seek_ms(a, segs[0].start_ms + 2000)
	if !testing.expect(t, pump(a, 300, shows), "the seek showed no frame") {return}
	pump(a, 40, nil)
	playhead, _ := app.viewer_current_ms(a)
	start, found := region(a, "dock.start_clip")
	if !testing.expect(t, found, "the dock drew no Start clip button") {return}
	at := [2]f32{start.x + start.width / 2, start.y + start.height / 2}
	move(a, at)
	click(a, at, 8_000_000_000)
	testing.expect(t, a.buf.range.has_in && a.buf.range.has_out, "Start clip opened no range")
	testing.expect_value(t, a.buf.range.in_ms, playhead)
	testing.expect_value(t, a.buf.range.out_ms - a.buf.range.in_ms, i64(30_000))
	timeline.range_clear(&a.buf.range)
	pump(a, 3, nil)
}

// The dock's volume slider sets mpv's volume and the level survives a clip preview and the buffer reload
// after it; the speaker button mutes mpv (volume 0) and unmutes it.
@(private = "file")
check_volume :: proc(t: ^testing.T, a: ^app.App) {
	pump(a, 3, nil)
	r, shown := region(a, "dock.volume_slider")
	if !testing.expect(t, shown, "the inline volume slider is not shown") {return}
	thumb := ui.SLIDER_THUMB * a.scale
	at := [2]f32{r.x + thumb / 2 + (r.width - thumb) * 0.3, r.y + r.height / 2}
	move(a, at)
	click(a, at, 20_000_000_000)
	level :: proc(a: ^app.App) -> int {return app.volume_level(app.volume_of(a, .Viewer))}
	testing.expectf(t, abs(level(a) - 30) <= 1, "the slider set %d%%", level(a))
	reaches :: proc(a: ^app.App) -> bool {
		want := 0.0 if app.volume_of(a, .Viewer).muted^ else f64(level(a))
		return abs(mpv_double(a, "volume") - want) < 0.5
	}
	testing.expectf(t, pump(a, 100, reaches), "mpv's volume is %v", mpv_double(a, "volume"))

	// A clip preview and the buffer reload after it keep the level.
	segs := app.services_snapshot(a).buffer.segments
	app.viewer_preview_clip(a, buffer.Clip{filename = "segment_1.mp4", path = segs[0].path})
	pump(a, 300, shows)
	pump(a, 10, nil)
	testing.expectf(t, reaches(a), "after the preview load mpv's volume is %v", mpv_double(a, "volume"))
	app.viewer_exit_preview(a)
	pump(a, 300, shows)
	pump(a, 10, nil)
	testing.expectf(t, reaches(a), "after the buffer reload mpv's volume is %v", mpv_double(a, "volume"))

	speaker, _ := region(a, "dock.volume")
	centre := [2]f32{speaker.x + speaker.width / 2, speaker.y + speaker.height / 2}
	move(a, centre)
	click(a, centre, 23_000_000_000)
	muted :: proc(a: ^app.App) -> bool {return app.volume_of(a, .Viewer).muted^}
	testing.expect(t, muted(a), "the speaker button did not mute")
	testing.expectf(t, pump(a, 100, reaches), "muted, mpv's volume is %v", mpv_double(a, "volume"))
	click(a, centre, 26_000_000_000)
	testing.expect(t, !muted(a), "the speaker button did not unmute")
	testing.expectf(t, pump(a, 100, reaches), "unmuted, mpv's volume is %v", mpv_double(a, "volume"))
}

// A left click on the track seeks the playhead to the clicked time, within one frame.
@(private = "file")
check_track_click :: proc(t: ^testing.T, a: ^app.App) {
	pump(a, 10, nil)
	tl := a.timeline
	at := [2]f32{math.round(tl.track.x + tl.track.width * 0.7), tl.track.y + tl.track.height / 2}
	sec := timeline.view_sec(tl.view, app.timeline_scale(a), tl.track.width, at.x - tl.track.x)
	want := timeline.pos_to_abs(a.track, sec)
	move(a, at)
	click(a, at, 11_000_000_000)
	pump(a, 300, shows)
	pump(a, 60, nil)
	got, _ := app.viewer_current_ms(a)
	testing.expectf(t, abs(got - want) <= 34, "a click at %v seeked to %v", want, got)
}

// Adds two isolated events and a dense run of ten within 2.7 s, 20 s into the buffer.
@(private = "file")
add_events :: proc(a: ^app.App) {
	base := app.services_snapshot(a).buffer.segments[0].start_ms
	add :: proc(a: ^app.App, i: int, at: i64, kind: events.Kind, label: string) {
		e := events.Event {
			id           = fmt.tprintf("event-%d", i),
			timestamp_ms = at,
			kind         = kind,
			label        = label,
			game         = "CS2",
			map_name     = "de_dust2",
			round        = -1,
		}
		events.store_add(&a.event_store, e)
	}
	add(a, 0, base + 5000, .Kill, "Isolated kill")
	add(a, 1, base + 35_000, .Bookmark, "Isolated bookmark")
	kinds := [?]events.Kind {
		.Kill, .Headshot, .Kill, .Multikill_3k, .Kill, .Death, .Kill, .Headshot, .Mvp, .Kill,
	}
	for kind, i in kinds {
		add(a, 2 + i, base + 20_000 + i64(i) * 300, kind, fmt.tprintf("Dense %d", i))
	}
}

// The group pill nearest the middle of the dense run add_events adds, as laid out last frame.
@(private = "file")
dense_group :: proc(a: ^app.App) -> (group: app.Timeline_Group, ok: bool) {
	base := app.services_snapshot(a).buffer.segments[0].start_ms
	x := app.timeline_x(a, timeline.abs_to_pos_snapped(a.track, base + 21_350))
	nearest := max(f32)
	for g in a.timeline.groups {
		if d := abs(g.pill.x + g.pill.width / 2 - x); d < nearest {
			group, ok, nearest = g, true, d
		}
	}
	return
}

// The rows of the group popover as drawn last frame, top to bottom. Frame scratch.
@(private = "file")
popover_rows :: proc(a: ^app.App) -> []app.Rect {
	rows := make([dynamic]app.Rect, context.temp_allocator)
	for i := 0; ; i += 1 {
		found := false
		for g in a.ui.regions {
			if g.id == app.id_of("timeline.popover.row", i) {
				append(&rows, g.rect)
				found = true
				break
			}
		}
		if !found {return rows[:]}
	}
}

// Hovering the dense group opens its popover; clicking its second row seeks five seconds before that event.
@(private = "file")
check_group_popover :: proc(t: ^testing.T, a: ^app.App) {
	pump(a, 5, nil)
	group, ok := dense_group(a)
	if !testing.expect(t, ok, "the dense run is not grouped") {return}
	pill := group.pill
	move(a, {pill.x + pill.width / 2, pill.y + pill.height / 2})
	pump(a, 2, nil)
	rows := popover_rows(a)
	members := len(a.timeline.group_members)
	listed := members >= 5 && len(rows) == members
	if !testing.expectf(t, listed, "the popover lists %d rows for %d events", len(rows), members) {return}
	row := rows[1]
	row_ms := a.timeline.group_members[1].ms
	at := [2]f32{row.x + row.width / 2, row.y + row.height / 2}
	move(a, at)
	testing.expect(t, app.timeline_group_open(a), "the popover closed on the way to its rows")
	click(a, at, 14_000_000_000)
	testing.expect(t, !app.timeline_group_open(a), "choosing a row left the popover open")
	pump(a, 300, shows)
	pump(a, 60, nil)
	got, _ := app.viewer_current_ms(a)
	testing.expectf(t, abs(got - (row_ms - 5000)) <= 34, "the row seeked to %v, not %v", got, row_ms - 5000)
}

// Clicking the group pill seeks five seconds before its first event, as a single marker does, and leaves
// the zoom alone.
@(private = "file")
check_group_click :: proc(t: ^testing.T, a: ^app.App) {
	app.timeline_fit(a)
	pump(a, 5, nil)
	group, ok := dense_group(a)
	if !testing.expect(t, ok, "no group to click") {return}
	zoom := a.timeline.view.zoom
	pill := group.pill
	at := [2]f32{pill.x + pill.width / 2, pill.y + pill.height / 2}
	move(a, at)
	pump(a, 2, nil)
	if !testing.expect(t, app.timeline_group_open(a), "hovering the group opened no popover") {return}
	first_ms := a.timeline.group_members[0].ms
	click(a, at, 17_000_000_000)
	pump(a, 3, nil)
	testing.expect_value(t, a.timeline.view.zoom, zoom)
	want := max(first_ms - 5000, a.track.items[0].start_ms)
	got, _ := app.viewer_current_ms(a)
	testing.expectf(t, abs(got - want) <= 34, "the group click seeked to %v, not %v", got, want)
}

// The plain wheel over the timeline pans without zooming (down = later, a tenth of the visible span a notch);
// Ctrl+wheel zooms and keeps the time under the cursor in place.
@(private = "file")
check_wheel :: proc(t: ^testing.T, a: ^app.App) {
	app.timeline_fit(a)
	app.timeline_zoom(a, 4, a.track.total_secs / 2)
	pump(a, 3, nil)
	tl := &a.timeline
	zoom, start := tl.view.zoom, tl.view.start_secs
	visible := timeline.view_span(tl.view, app.timeline_scale(a))
	at := [2]f32{math.round(tl.track.x + tl.track.width / 2), math.round(tl.track.y + tl.track.height * 0.2)}
	move(a, at)
	wheel(a, at, -1, {})
	testing.expect_value(t, tl.view.zoom, zoom)
	moved := tl.view.start_secs - start
	want := visible / 10
	testing.expectf(t, abs(moved - want) < 0.01, "a wheel notch panned %.3f s, not %.3f", moved, want)

	at.x = math.round(tl.track.x + tl.track.width * 0.3)
	move(a, at)
	sec := timeline.view_sec(tl.view, app.timeline_scale(a), tl.track.width, at.x - tl.track.x)
	zoom = tl.view.zoom
	wheel(a, at, 1, {.Control})
	testing.expectf(t, tl.view.zoom > zoom, "Ctrl+wheel left the zoom at %v", tl.view.zoom)
	after := app.timeline_x(a, sec)
	testing.expectf(t, abs(after - at.x) <= 1, "the time under the cursor moved from x %v to %v", at.x, after)
	app.timeline_fit(a)
	pump(a, 3, nil)
}

// While playing, a pan that leaves the playhead outside the window keeps the window where the user put it
// instead of paging back to the playhead; a seek lets the window follow the playhead again.
@(private = "file")
check_pan_while_playing :: proc(t: ^testing.T, a: ^app.App) {
	segs := &app.services_snapshot(a).buffer.segments
	tl := &a.timeline
	app.timeline_fit(a)
	app.viewer_seek_ms(a, segs[1].start_ms + 7000)
	pump(a, 300, shows)
	app.timeline_zoom(a, 8, app.viewer_position_secs(a))
	app.viewer_set_playing(a, true)
	pump(a, 5, nil)
	if !testing.expect(t, app.viewer_playing(a), "the viewer did not play") {return}
	at := [2]f32{math.round(tl.track.x + tl.track.width / 2), math.round(tl.track.y + tl.track.height * 0.2)}
	move(a, at)
	// Up is earlier: fifteen notches move the window one and a half widths back, behind the playhead.
	for _ in 0 ..< 15 {wheel(a, at, 1, {})}
	start := tl.view.start_secs
	playhead_in_view :: proc(a: ^app.App) -> bool {
		return timeline.view_contains(a.timeline.view, app.timeline_scale(a), app.viewer_position_secs(a))
	}
	testing.expect(t, !playhead_in_view(a), "the pan left the playhead in the window")
	pump(a, 20, nil)
	moved := tl.view.start_secs
	testing.expectf(t, moved == start, "while playing the window moved from %.3f s to %.3f s", start, moved)

	app.viewer_seek_ms(a, segs[2].start_ms + 3000)
	pump(a, 3, nil)
	testing.expect(t, playhead_in_view(a), "after a seek the window did not follow the playhead")
	app.viewer_set_playing(a, false)
	app.timeline_fit(a)
	pump(a, 3, nil)
}

// Turns the wheel `notches` (positive = away from the user) at `at`, then gives the app a turn of its loop.
@(private = "file")
wheel :: proc(a: ^app.App, at: [2]f32, notches: f32, modifiers: input.Modifiers) {
	e := input.Mouse_Wheel_Event {
		window    = a.window,
		x         = i32(at.x),
		y         = i32(at.y),
		delta_y   = notches,
		modifiers = modifiers,
	}
	app.app_event(a, e)
	pump(a, 1, nil)
}

// Paused, the viewer never reloads for a growing recording or for pruning elsewhere; losing the playhead's
// own segment reloads exactly once.
@(private = "file")
check_reload_cadence :: proc(t: ^testing.T, a: ^app.App) {
	segs := &app.services_snapshot(a).buffer.segments
	app.viewer_seek_ms(a, segs[1].start_ms + 1500)
	pump(a, 300, shows)
	loads := a.viewer.loads
	last := &segs[len(segs) - 1]
	last.is_active = true
	for _ in 0 ..< 10 {
		last.duration_secs += 3
		last.modified_ms += 3000
		last.end_ms += 3000
		pump(a, 15, nil)
	}
	testing.expectf(t, a.viewer.loads == loads, "a growing segment reloaded %d times", a.viewer.loads - loads)

	before, _ := app.viewer_current_ms(a)
	pruned := segs[0]
	ordered_remove(segs, 0)
	pump(a, 20, nil)
	testing.expectf(t, a.viewer.loads == loads, "pruning reloaded %d times", a.viewer.loads - loads)
	after, _ := app.viewer_current_ms(a)
	testing.expectf(t, abs(after - before) < 100, "the playhead moved from %v to %v", before, after)

	removed := segs[0]
	ordered_remove(segs, 0)
	pump(a, 1, nil)
	_, _, kept := app.viewer_video_image(a)
	testing.expect(t, kept, "the picture was dropped during the reload")
	pump(a, 300, shows)
	testing.expectf(t, a.viewer.loads == loads + 1, "removal reloaded %d times", a.viewer.loads - loads)
	for s in ([2]buffer.Segment{pruned, removed}) {
		delete(s.filename)
		delete(s.path)
	}
}

// Moves the pointer, then gives the app a turn of its loop.
@(private = "file")
move :: proc(a: ^app.App, at: [2]f32, buttons: input.Mouse_Buttons = {}, modifiers: input.Modifiers = {}) {
	e := input.Mouse_Move_Event {
		window    = a.window,
		x         = i32(at.x),
		y         = i32(at.y),
		buttons   = buttons,
		modifiers = modifiers,
	}
	app.app_event(a, e)
	pump(a, 1, nil)
}

// Presses or releases the left button at `at` (`time_ns` dates a press for double-click detection), then
// gives the app a turn of its loop.
@(private = "file")
button :: proc(a: ^app.App, at: [2]f32, pressed: bool, time_ns: i64, modifiers: input.Modifiers = {}) {
	e := input.Mouse_Button_Event {
		window    = a.window,
		button    = .Left,
		pressed   = pressed,
		x         = i32(at.x),
		y         = i32(at.y),
		modifiers = modifiers,
		time_ns   = time_ns,
	}
	app.app_event(a, e)
	pump(a, 1, nil)
}

@(private = "file")
click :: proc(a: ^app.App, at: [2]f32, time_ns: i64) {
	button(a, at, true, time_ns)
	button(a, at, false, time_ns + 50_000_000)
}

@(private = "file")
pump :: proc(a: ^app.App, frames: int, done: proc(a: ^app.App) -> bool) -> bool {
	for _ in 0 ..< frames {
		a.dirty = true
		app.app_tick(a)
		free_all(context.temp_allocator)
		if done != nil && done(a) {return true}
		time.sleep(10 * time.Millisecond)
	}
	return done == nil
}

@(private = "file")
shows :: proc(a: ^app.App) -> bool {
	_, _, shown := app.viewer_video_image(a)
	return shown && !mpv.player_busy(&a.viewer.player)
}

// The number property `name` of the viewer's player, as mpv has it now.
@(private = "file")
mpv_double :: proc(a: ^app.App, name: cstring) -> f64 {
	value: f64
	_ = mpv.lib.get_property(a.viewer.player.handle, name, .Double, &value)
	return value
}

// Where the widget `key` was laid out last frame.
@(private = "file")
region :: proc(a: ^app.App, key: string) -> (r: app.Rect, found: bool) {
	for g in a.ui.regions {
		if g.id == app.id_of(key) {return g.rect, true}
	}
	return
}

// Writes SEGMENTS 30 fps test-pattern segments into `dir`, each created SEGMENT_MS after the last from
// `base`, as OBS's split recording would leave them. False when ffmpeg cannot run.
@(private = "file")
make_segments :: proc(t: ^testing.T, dir: string, base: i64) -> bool {
	if os.make_directory_all(dir) != nil {return false}
	for i in 0 ..< SEGMENTS {
		path := fmt.tprintf("%s/segment_%d.mp4", dir, i + 1)
		state, stdout, stderr, exec_error := os.process_exec(
			{
				command = {
					"ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
					"-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30",
					"-t", "15", "-pix_fmt", "yuv420p", "-c:v", "libx264", "-preset", "ultrafast", path,
				},
			},
			context.allocator,
		)
		delete(stdout)
		defer delete(stderr)
		if exec_error != nil {return false}
		if !testing.expectf(t, state.exit_code == 0, "ffmpeg failed: %s", string(stderr)) {return false}
		created := base + i64(i) * SEGMENT_MS
		if !set_times(t, path, created, created + SEGMENT_MS) {return false}
	}
	return true
}

// Sets a file's creation and modified times, in Unix milliseconds.
@(private = "file")
set_times :: proc(t: ^testing.T, path: string, created_ms, modified_ms: i64) -> bool {
	handle := w.CreateFileW(
		w.utf8_to_wstring(path, context.temp_allocator),
		w.FILE_WRITE_ATTRIBUTES,
		w.FILE_SHARE_READ | w.FILE_SHARE_WRITE,
		nil,
		w.OPEN_EXISTING,
		0,
		nil,
	)
	if !testing.expectf(t, handle != w.INVALID_HANDLE_VALUE, "opening %s failed", path) {return false}
	defer w.CloseHandle(handle)
	created, modified := file_time(created_ms), file_time(modified_ms)
	return testing.expectf(t, SetFileTime(handle, &created, nil, &modified) != w.FALSE, "dating %s failed", path)
}

// A Win32 file time for Unix milliseconds.
@(private = "file")
file_time :: proc(ms: i64) -> w.FILETIME {
	ticks := u64(ms + 11_644_473_600_000) * 10_000
	return {dwLowDateTime = w.DWORD(ticks & 0xFFFF_FFFF), dwHighDateTime = w.DWORD(ticks >> 32)}
}
