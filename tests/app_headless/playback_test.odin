#+build windows
package app_headless_test

import "core:fmt"
import "core:math"
import "core:testing"
import "core:time"
import "clipmos:events"
import "clipmos:mpv"
import "cosmos:platform"
import app "../../src"
import "../support/harness"

/*
Windowed, the cursor resting on the video hides after the Hide Cursor delay and comes back when it moves.
Resting on the timeline, or with the setting at Off, it stays. The capture shows the loaded Buffer view with
a toast.
*/
@(test)
resting_cursor_hides_on_the_video :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		app.viewer_set_playing(a, false)
		app.services_set_setting(a, .Cursor_Hide_Ms, 250)
		video := harness.centre(app.viewer_box(a))
		harness.move(h, video)
		hid := harness.wait(h, harness.cursor_hidden)
		if !testing.expect(t, hid, "the cursor resting on the video did not hide") {return}
		harness.move(h, video + {4, 0})
		testing.expect(t, !harness.cursor_hidden(a), "moving did not bring the cursor back")
		// Four times the delay.
		rest :: time.Second
		harness.move(h, harness.centre(track_rect(h)))
		testing.expect(t, !harness.wait(h, harness.cursor_hidden, rest), "the cursor hid on the timeline")
		app.services_set_setting(a, .Cursor_Hide_Ms, 0)
		harness.move(h, video)
		testing.expect(t, !harness.wait(h, harness.cursor_hidden, rest), "the cursor hid with the setting off")

		app.notify(a, .Success, "Added clip to Editor")
		harness.pump(h, 10)
		harness.capture(h, "buffer_loaded")
	})
}

/*
Fullscreen, paused, with the pointer resting over the middle of the video and no panel out, the cursor hides
after the idle time; the loop is woken for it. Panels come out while the pointer is in the area they cover
and go as soon as it leaves; a volume key and Add to Editor bring theirs out briefly; the dock stays while
the pointer is on a group popover above it; a pinned dock stays with the video fitted above it, and the
resting cursor still hides over the video. Each panel, fully out, is captured as fullscreen_left,
fullscreen_right and fullscreen_dock.
*/
@(test)
fullscreen_panels_follow_the_pointer :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		app.app_toggle_fullscreen(a)
		if !testing.expect(t, app.app_fullscreen(a), "fullscreen did not turn on") {return}
		harness.pump(h, 3)
		app.viewer_set_playing(a, false)
		w, ht := f32(a.width), f32(a.height)
		harness.move(h, {w / 2, ht / 2})
		_, wakes := app.viewer_cursor_deadline(a)
		testing.expect(t, wakes, "nothing wakes the loop to hide the cursor")
		testing.expect(t, harness.wait(h, harness.cursor_hidden), "the resting cursor did not hide while paused")
		harness.capture(h, "fullscreen")

		dock_top := app.fullscreen_panel_area(a, .Bottom).y
		// Well inside the rail's width, not just at the edge.
		harness.move(h, {150 * a.scale, ht / 2})
		expect_panels(h, {.Left}, "inside the left rail's area")
		harness.idle(h, 300 * time.Millisecond)
		harness.capture(h, "fullscreen_left")
		harness.move(h, {w - 150 * a.scale, ht / 2})
		expect_panels(h, {.Right}, "inside the right rail's area")
		harness.idle(h, 300 * time.Millisecond)
		harness.capture(h, "fullscreen_right")
		// The bottom-left corner is the dock's area: the rail goes.
		harness.move(h, {2, ht - 2})
		expect_panels(h, {.Bottom}, "in the bottom corner")
		harness.idle(h, 300 * time.Millisecond)
		harness.capture(h, "fullscreen_dock")
		harness.move(h, {w / 2, ht / 2})
		expect_panels(h, {}, "over the video")

		// A volume key brings the dock out for the Settings' duration, here its 1 s minimum rather than the 3 s
		// default.
		app.services_set_setting(a, .Fullscreen_Flash_Ms, 1000)
		flashed := time.tick_now()
		harness.key(h, .Arrow_Up)
		testing.expectf(t, panels(h) == {.Bottom}, "after a volume key, panels %v", panels(h))
		expect_panels(h, {}, "after the volume key's flash")
		lasted := time.tick_since(flashed)
		in_time := lasted >= 900 * time.Millisecond && lasted < 2800 * time.Millisecond
		testing.expectf(t, in_time, "a volume key showed the dock for %v, not 1 s", lasted)
		// The pointer entering the flashed dock ends the flash: the dock stays while it is there, and goes as
		// soon as it leaves.
		harness.key(h, .Arrow_Down)
		harness.move(h, {w / 2, ht - 2})
		harness.idle(h, 1500 * time.Millisecond)
		testing.expectf(t, panels(h) == {.Bottom}, "the dock hid under the pointer: panels %v", panels(h))
		harness.move(h, {w / 2, ht / 2})
		expect_panels(h, {}, "leaving the dock")
		// Add to Editor brings the right rail out.
		app.buffer_action_run(a, .Add_To_Editor)
		harness.pump(h)
		testing.expectf(t, panels(h) == {.Right}, "after Add to Editor, panels %v", panels(h))
		expect_panels(h, {}, "after Add to Editor's flash")

		// Over a group pill, then up onto its popover above the dock: the dock stays. The fullscreen track is
		// wider, so the run is closer together to group.
		harness.move(h, {w / 2, ht - 2})
		pill, grouped := dense_group(h, 50)
		if !grouped {return}
		harness.move(h, harness.centre(pill))
		rows := popover_rows(h)
		if !testing.expect(t, len(rows) > 0, "the popover did not open") {return}
		row := rows[0]
		testing.expect(t, row.y + row.height / 2 < dock_top, "the popover's first row is on the dock")
		harness.move(h, harness.centre(row))
		testing.expect(t, len(popover_rows(h)) > 0, "the popover closed on its way up")
		testing.expectf(t, panels(h) == {.Bottom}, "on the open popover, panels %v", panels(h))

		// Pinned, the dock stays over the video's resting pointer, the video ends above it and the cursor
		// hides.
		app.fullscreen_toggle_pin(a)
		harness.move(h, {w / 2, ht / 4})
		harness.idle(h, 500 * time.Millisecond)
		testing.expectf(t, panels(h) == {.Bottom}, "with the dock pinned, panels %v", panels(h))
		box := app.viewer_box(a)
		testing.expectf(t, box.y + box.height <= dock_top, "the video %v runs under the dock at %v", box, dock_top)
		hid := harness.wait(h, harness.cursor_hidden)
		testing.expect(t, hid, "the resting cursor did not hide with the dock pinned")
	})
}

// The fullscreen panels the last frame drew, each known by a control it always holds.
@(private = "file")
panels :: proc(h: ^harness.Rig) -> (shown: bit_set[app.Fullscreen_Panel]) {
	keys := [app.Fullscreen_Panel]string {
		.Left   = "left_rail.head",
		.Right  = "right_rail.tabs",
		.Bottom = "dock.play",
	}
	for key, panel in keys {
		if _, drawn := harness.control(h, key); drawn {shown += {panel}}
	}
	return
}

// Runs the loop until the panels drawn are `want`, which they reach once any leaving panel slid out.
@(private = "file")
expect_panels :: proc(h: ^harness.Rig, want: bit_set[app.Fullscreen_Panel], where_: string,
	loc := #caller_location) {
	Want :: struct {
		h:      ^harness.Rig,
		panels: bit_set[app.Fullscreen_Panel],
	}
	w := Want{h, want}
	reached :: proc(_: ^app.App, w: ^Want) -> bool {return panels(w.h) == w.panels}
	ok := harness.wait_with(h, &w, reached, 5 * time.Second)
	testing.expectf(h.t, ok, "%s, panels %v, not %v", where_, panels(h), want, loc = loc)
}

// Ctrl+Right or L and Ctrl+Left or H step through the timeline's events one at a time from the playhead,
// each landing before its event, even where events sit closer together than the lead-in and the lead-in
// clamps to the buffer's start.
@(test)
jump_keys_step_through_events :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		app.viewer_set_playing(a, false)
		base := buffer_start(a)
		// Six kills 150 ms apart between the scene's first round start (500 ms) and its first kill (1.5 s).
		times: [6]i64
		for &at, i in times {
			at = base + 600 + i64(i) * 150
			e := events.Event {
				id           = fmt.tprintf("run-%d", i),
				timestamp_ms = at,
				kind         = .Kill,
				label        = fmt.tprintf("Run kill %d", i + 1),
				game         = "CS2",
				map_name     = "de_dust2",
				round        = 0,
				activity     = "playing",
			}
			events.store_add(&a.event_store, e)
		}
		harness.pump(h, 2)
		app.viewer_seek_ms(a, times[0] - 1)
		harness.pump(h, 3)
		landed :: proc(h: ^harness.Rig, want: i64, how: string, loc := #caller_location) {
			event, seeked := app.viewer_seeked_event(h.app)
			at, _ := app.viewer_current_ms(h.app)
			lead := max(want - app.EVENT_PREROLL_MS, buffer_start(h.app))
			ok := seeked && event == want && abs(at - lead) <= 34
			testing.expectf(h.t, ok, "%s went to event %d with the playhead at %d, want %d before %d", how, event, at,
				lead, want, loc = loc)
		}
		for want, i in times {
			if i < 3 {harness.key(h, .Arrow_Right, {.Control})} else {harness.key(h, .L)}
			landed(h, want, fmt.tprintf("jump %d", i))
		}
		harness.key(h, .Arrow_Left, {.Control})
		landed(h, times[4], "Ctrl+Left")
		harness.key(h, .H)
		landed(h, times[3], "H")
	})
}

// L from just after round 3's start jumps before its ACE and the ribbon names it: at the bottom of the video
// in the window, then at the bottom of the screen in fullscreen with the dock hidden. The windowed one is
// captured as event_ribbon.
@(test)
event_ribbon_names_the_jumped_event :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		app.viewer_set_playing(a, false)
		base := buffer_start(a)
		app.viewer_seek_ms(a, base + 7600)
		harness.pump(h, 3)
		harness.key(h, .L)
		if !testing.expect(t, harness.wait(h, viewer_shows), "the jump showed no frame") {return}
		event, seeked := app.viewer_seeked_event(a)
		ribbon := a.event_ribbon.rect
		shown := seeked && event == base + 9500 && ribbon.height > 0
		if !testing.expectf(t, shown, "no ribbon for the ACE (went to %v, ribbon %v)", event, ribbon) {return}
		box := app.viewer_box(a)
		video_bottom := box.y + box.height
		inside := ribbon.y >= box.y && ribbon.y + ribbon.height <= video_bottom
		low := ribbon.y + ribbon.height >= video_bottom - 40 * a.scale
		testing.expectf(t, inside && low, "ribbon %v is not at the bottom of the video %v", ribbon, box)
		harness.capture(h, "event_ribbon")

		app.services_set_setting(a, .Fullscreen_Dock_Pinned, false)
		app.app_toggle_fullscreen(a)
		harness.move(h, {f32(a.width) / 2, f32(a.height) / 2})
		harness.pump(h, 30)
		ribbon = a.event_ribbon.rect
		bottom := ribbon.height > 0 && ribbon.y + ribbon.height >= f32(a.height) - 40 * a.scale
		testing.expectf(t, bottom, "fullscreen ribbon %v is not at the bottom of %d", ribbon, a.height)
	})
}

// Holding `,` plays backward past the hold delay, at the configured 25 %, without sound; releasing it pauses
// where it got to, and the sound comes back.
@(test)
holding_comma_plays_backward :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		Hold :: struct {
			start: i64,
		}
		hold: Hold
		hold.start, _ = app.viewer_current_ms(a)
		harness.key_event(h, .Comma, true)
		harness.pump(h, 10)
		harness.key_event(h, .Comma, true, repeat = true)
		if !testing.expect(t, harness.wait(h, app.viewer_frame_key_playing), "holding , did not start playing") {
			return
		}
		// mpv turns round before it plays backward, decoding again from a keyframe up to 3 s back; the key
		// stays down until the playhead went clearly past a single frame step (1/30 s).
		went_back :: proc(a: ^app.App, hold: ^Hold) -> bool {
			at, _ := app.viewer_current_ms(a)
			return hold.start - at > 80
		}
		testing.expect(t, harness.wait_with(h, &hold, went_back), "holding , did not play backward")
		harness.key_event(h, .Comma, false)
		testing.expect(t, !app.viewer_frame_key_playing(a), "releasing , did not stop")
		stopped, _ := app.viewer_current_ms(a)
		back := hold.start - stopped
		testing.expectf(t, back > 80 && back < 1500, "moved back %d ms", back)
		// The hold plays without the audio track, which comes back once mpv has turned round, leaving the
		// frame.
		audio_back :: proc(a: ^app.App) -> bool {
			_, has := harness.property(harness.viewer_player(a), "current-tracks/audio/id")
			return has
		}
		testing.expect(t, harness.wait(h, audio_back), "the sound did not come back after the hold")
		harness.idle(h, 500 * time.Millisecond)
		after, _ := app.viewer_current_ms(a)
		testing.expectf(t, after == stopped, "still moving after release (%d -> %d)", stopped, after)
	})
}

// Holding Space plays at 2x while held and pauses again on release; a tap toggles play.
@(test)
holding_space_plays_fast :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		speed :: proc(a: ^app.App) -> f64 {
			value, _ := harness.property(harness.viewer_player(a), "speed")
			return value
		}
		harness.key_event(h, .Space, true)
		// mpv reports the new speed a poll or two after it is set.
		fast :: proc(a: ^app.App) -> bool {return app.viewer_playing(a) && speed(a) == 2}
		if !testing.expect(t, harness.wait(h, fast), "holding Space did not play at 2x") {return}
		harness.key_event(h, .Space, false)
		paused :: proc(a: ^app.App) -> bool {return !app.viewer_playing(a) && speed(a) == 1}
		testing.expectf(t, harness.wait(h, paused), "releasing Space left it playing %v at %v",
			app.viewer_playing(a), speed(a))
		harness.key(h, .Space)
		testing.expect(t, app.viewer_playing(a), "tapping Space did not play")
	})
}

// Play clip plays the clip range from its start and pauses at its end.
@(test)
play_clip_stops_at_the_clip_end :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		start := app.services_segments(a)[1].start_ms + 500
		app.buffer_action_run(a, .Clear_Range)
		app.buffer_action_run(a, .Start_Clip, start)
		app.buffer_action_run(a, .End_Clip, start + 1000)
		app.buffer_action_run(a, .Play_Clip)
		testing.expect(t, app.viewer_playing(a), "Play clip did not play")
		paused :: proc(a: ^app.App) -> bool {return !app.viewer_playing(a)}
		if !testing.expect(t, harness.wait(h, paused), "the clip played on past its end") {return}
		at, _ := app.viewer_current_ms(a)
		out := a.buf.range.out_ms
		testing.expectf(t, at >= out && at < out + 500, "Play clip paused at %v, not at the clip's end %v", at, out)
	})
}

/*
Hovering the bare track, above the markers, shows the thumbnail of the hovered time once the pointer rests,
exact to a 30 fps frame as mpv reports it, and moving along the track brings it to the new time; the playhead
stays, and the viewer's picture stays lit under the thumbnail. The capture shows the second one.
*/
@(test)
hover_thumbnail_shows_the_exact_frame :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		playhead, _ := app.viewer_current_ms(a)
		track := track_rect(h)
		Want :: struct {
			ms:   i64,
			secs: f64,
		}
		for share in ([2]f32{0.2, 0.8}) {
			at := [2]f32{math.round(track.x + track.width * share), track.y + 3 * a.scale}
			want := Want {
				ms = time_at(h, at.x),
			}
			want.secs, _ = app.buffer_parts_secs(app.buffer_parts(a), want.ms)
			harness.move(h, at)
			exact :: proc(a: ^app.App, want: ^Want) -> bool {
				hover, hovered := app.timeline_hover(a)
				p := &a.thumbnail.player
				pos, known := harness.property(p, "time-pos")
				return hovered && hover.ms == want.ms && !mpv.player_busy(p) && known && abs(pos - want.secs) <= 0.034
			}
			testing.expectf(t, harness.wait_with(h, &want, exact), "no exact thumbnail of %d ms at %.1f", want.ms,
				share)
		}
		at, _ := app.viewer_current_ms(a)
		testing.expectf(t, at == playhead, "hovering moved the playhead from %d to %d", playhead, at)
		// The pictures' images leave the viewer's picture alone: uploading one after mpv had drawn blanked it.
		bgra, read := harness.frame_pixels(h)
		if !read {return}
		box := app.viewer_box(a)
		lit := 0
		for row in 1 ..< 8 {
			for column in 1 ..< 8 {
				x := int(box.x + box.width * f32(column) / 8)
				y := int(box.y + box.height * f32(row) / 8)
				i := (y * int(a.width) + x) * 4
				if int(bgra[i]) + int(bgra[i + 1]) + int(bgra[i + 2]) > 150 {lit += 1}
			}
		}
		testing.expectf(t, lit > 10, "the viewer went dark under the thumbnail (%d of 49 points lit)", lit)
		harness.capture(h, "timeline_thumbnail")
	})
}

// The smallest window, where the dock's controls row folds the most.
@(test)
dock_folds_at_the_smallest_window :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		min_w, min_h := i32(f32(app.WINDOW_MIN_WIDTH) * a.scale), i32(f32(app.WINDOW_MIN_HEIGHT) * a.scale)
		app.app_event(a, platform.Resize_Event{window = a.window, width = min_w, height = min_h})
		harness.pump(h, 10)
		for key in ([?]string{"dock.play", "dock.start_clip", "dock.end_clip"}) {
			r, drawn := harness.control(h, key)
			inside := drawn && r.x >= 0 && r.x + r.width <= f32(a.width) && r.y + r.height <= f32(a.height)
			testing.expectf(t, inside, "%s is at %v, outside the %dx%d window", key, r, a.width, a.height)
		}
		harness.capture(h, "dock_narrow")
	})
}
