#+build windows
package app_headless_test

import "core:math"
import "core:testing"
import "core:time"
import "clipmos:events"
import app "../../src"
import "../support/harness"

// A right click on the track opens the timeline menu at the clicked time (captured), and its Start clip
// starts the clip there.
@(test)
right_click_opens_the_timeline_menu :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		app.buffer_action_run(a, .Clear_Range)
		track := track_rect(h)
		at := [2]f32{x_of(a, app.services_segments(a)[1].start_ms + 2000), track.y + track.height * 0.15}
		want := time_at(h, at.x)
		harness.right_click(h, at)
		start_item := int(app.Buffer_Action.Start_Clip)
		if !testing.expect(t, harness.wait_drawn(h, "timeline_menu.item", start_item), "no timeline menu") {return}
		harness.capture(h, "timeline_menu")
		if !harness.click_control(h, "timeline_menu.item", start_item) {return}
		r := a.clip_range
		testing.expectf(t, r.has_in && r.in_ms == want, "the menu's Start clip started the clip at %v, not %v",
			r.in_ms, want)
	})
}

// The plain wheel over the timeline pans without zooming (down = later, a tenth of the visible span a notch);
// Ctrl+wheel zooms and keeps the time under the cursor in place. The zoomed timeline is captured.
@(test)
wheel_pans_and_ctrl_wheel_zooms :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		app.timeline_fit(a)
		app.timeline_zoom(a, 4, a.track.total_secs / 2)
		harness.pump(h, 3)
		track := track_rect(h)
		at := [2]f32{math.round(track.x + track.width / 2), math.round(track.y + track.height * 0.2)}
		ms := time_at(h, at.x)
		before, second := x_of(a, ms), x_of(a, ms + 1000) - x_of(a, ms)
		harness.move(h, at)
		harness.wheel(h, at, -1)
		moved := before - x_of(a, ms)
		testing.expectf(t, abs(moved - track.width / 10) <= 1, "a wheel notch panned %.1f px, not %.1f", moved,
			track.width / 10)
		testing.expect_value(t, x_of(a, ms + 1000) - x_of(a, ms), second)

		at.x = math.round(track.x + track.width * 0.3)
		harness.move(h, at)
		under := time_at(h, at.x)
		harness.wheel(h, at, 1, {.Control})
		testing.expectf(t, x_of(a, ms + 1000) - x_of(a, ms) > second, "Ctrl+wheel did not zoom in")
		after := x_of(a, under)
		testing.expectf(t, abs(after - at.x) <= 1, "the time under the cursor moved from x %v to %v", at.x, after)
		harness.capture(h, "zoomed")
	})
}

// While playing, a pan that leaves the playhead outside the window keeps the window where the user put it
// instead of paging back to the playhead; a seek lets the window follow the playhead again.
@(test)
pan_while_playing_keeps_the_window :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		segments := app.services_segments(a)
		app.timeline_fit(a)
		app.viewer_seek_ms(a, segments[1].start_ms + 2000)
		if !testing.expect(t, harness.wait(h, viewer_shows), "the seek showed no frame") {return}
		app.timeline_zoom(a, 8, app.viewer_position_secs(a))
		app.viewer_set_playing(a, true)
		harness.pump(h, 5)
		if !testing.expect(t, app.viewer_playing(a), "the viewer did not play") {return}
		track := track_rect(h)
		at := [2]f32{math.round(track.x + track.width / 2), math.round(track.y + track.height * 0.2)}
		harness.move(h, at)
		// Up is earlier: fifteen notches move the window one and a half widths back, behind the playhead.
		for _ in 0 ..< 15 {harness.wheel(h, at, 1)}
		playhead_in_view :: proc(_: ^app.App, h: ^harness.Rig) -> bool {
			x := app.timeline_x(h.app, app.viewer_position_secs(h.app))
			track := track_rect(h)
			return x >= track.x && x <= track.x + track.width
		}
		testing.expect(t, !playhead_in_view(a, h), "the pan left the playhead in the window")
		ms := time_at(h, at.x)
		harness.idle(h, 500 * time.Millisecond)
		testing.expectf(t, x_of(a, ms) == at.x, "while playing the window moved: %d ms is at x %v, not %v", ms,
			x_of(a, ms), at.x)

		app.viewer_seek_ms(a, segments[2].start_ms + 1000)
		followed := harness.wait_with(h, h, playhead_in_view)
		testing.expect(t, followed, "after a seek the window did not follow the playhead")
	})
}

// A click on the track seeks the playhead to the clicked time, within one frame; it never sets the clip,
// though it lands in a round.
@(test)
track_click_seeks_without_setting_the_clip :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		app.viewer_set_playing(a, false)
		app.buffer_action_run(a, .Clear_Range)
		round: events.Round_Block
		for session in a.sessions.blocks {
			if len(session.rounds) > 1 {round = session.rounds[1]}
		}
		if !testing.expect(t, round.end_ms > round.start_ms, "no second round") {return}
		track := track_rect(h)
		at := [2]f32{x_of(a, (round.start_ms + round.end_ms) / 2), track.y + track.height * 0.15}
		want := time_at(h, at.x)
		harness.click(h, at)
		if !testing.expect(t, harness.wait(h, viewer_shows), "the click showed no frame") {return}
		got, _ := app.viewer_current_ms(a)
		testing.expectf(t, abs(got - want) <= 34, "a click at %v seeked to %v", want, got)
		unset := !a.clip_range.has_in && !a.clip_range.has_out
		testing.expect(t, unset, "a track click set the clip")
	})
}

/*
A run of ten events within 2.7 s groups into one pill; hovering it at 1x lists the run in its popover
(captured). A click on the pill seeks before its first event, as a single marker does, and the popover stays
while the pointer rests on the pill; a click on a row seeks the lead-in before that row's event and closes it.
*/
@(test)
dense_markers_group_under_a_popover :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		pill, grouped := dense_group(h, 300)
		if !grouped {return}
		harness.move(h, harness.centre(pill))
		harness.pump(h, 2)
		rows := len(popover_rows(h))
		if !testing.expectf(t, rows >= 5, "the popover lists %d of the dense run's events", rows) {return}
		harness.capture(h, "timeline_dense")

		harness.click(h, harness.centre(pill))
		harness.pump(h, 3)
		first, seeked := app.viewer_seeked_event(a)
		at, _ := app.viewer_current_ms(a)
		testing.expectf(t, seeked && at <= first, "the pill click left the playhead at %d, after %d", at, first)
		testing.expect_value(t, len(popover_rows(h)), rows)

		row := popover_rows(h)[1]
		harness.move(h, harness.centre(row))
		testing.expect(t, app.timeline_group_open(a), "the popover closed on the way to its rows")
		harness.click(h, harness.centre(row))
		testing.expect(t, !app.timeline_group_open(a), "choosing a row left the popover open")
		if !testing.expect(t, harness.wait(h, viewer_shows), "the row's seek showed no frame") {return}
		event, chosen := app.viewer_seeked_event(a)
		at, _ = app.viewer_current_ms(a)
		lead := max(event - app.EVENT_PREROLL_MS, buffer_start(a))
		ok := chosen && event > first && abs(at - lead) <= 34
		testing.expectf(t, ok, "the row went to event %d with the playhead at %d, not %d", event, at, lead)
	})
}

// Ends the de_dust2 session at a menu marker 8 s in and fits the timeline to it, as clicking its card does:
// with the playhead in it, de_dust2 is the current session and the timeline spans it. The capture shows the
// whole buffer: every session's events, de_dust2 tinted as current.
@(test)
session_card_fits_the_timeline :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		base := buffer_start(a)
		menu := events.Event {
			id           = "menu",
			timestamp_ms = base + 8000,
			kind         = .Session_Change,
			label        = events.MAIN_MENU_LABEL,
			game         = "CS2",
			round        = -1,
			activity     = "menu",
		}
		events.store_add(&a.event_store, menu)
		harness.pump(h, 3)
		current := app.sessions_current(a)
		ends := current >= 0 && a.sessions.blocks[current].title == "de_dust2" && a.sessions.blocks[current].end_ms == base + 8000
		if !testing.expect(t, ends, "de_dust2 does not end at the menu") {return}
		session := a.sessions.blocks[current]
		app.timeline_fit_session(a)
		harness.pump(h, 2)
		track := track_rect(h)
		from, to := x_of(a, session.start_ms), x_of(a, session.end_ms)
		fits := from >= track.x - 2 && to <= track.x + track.width + 2 && to - from >= track.width * 0.9
		testing.expectf(t, fits, "the session spans x %v to %v of the track %v", from, to, track)
		app.timeline_fit(a)
		harness.pump(h, 10)
		harness.capture(h, "session_zoom")
	})
}

// A Ctrl+click on a session card marks that session alone. The current session, de_dust2 with the playhead
// in it, shows selected while nothing is marked, but the click does not mark it, so deleting the marked
// sessions never takes the session being watched: the owner lost his latest game that way.
@(test)
ctrl_click_marks_only_the_clicked_session :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		menu := events.Event {
			id           = "menu",
			timestamp_ms = buffer_start(a) + 8000,
			kind         = .Session_Change,
			label        = events.MAIN_MENU_LABEL,
			game         = "CS2",
			round        = -1,
			activity     = "menu",
		}
		events.store_add(&a.event_store, menu)
		harness.pump(h, 3)
		// The scene's later de_dust2 events make a third session after the menu.
		ready := len(a.sessions.blocks) > 1 && a.sessions.blocks[1].id == "menu" && app.sessions_current(a) == 0
		if !testing.expect(t, ready, "de_dust2 is not the current session with the menu after it") {return}
		card, drawn := harness.control(h, "left_rail.session", 1)
		if !testing.expect(t, drawn, "the menu's session card was not drawn") {return}

		harness.click(h, harness.centre(card), {.Control})
		marked := app.sessions_marked(a)
		only_menu := len(marked) == 1 && marked[0] == "menu"
		testing.expectf(t, only_menu, "Ctrl+click marked %v, not the menu alone", marked)
		harness.click(h, harness.centre(card), {.Control})
		testing.expect_value(t, len(app.sessions_marked(a)), 0)
	})
}

// Show all turns everything off from all shown, and back on; Rounds hidden leaves the timeline and the Events
// list, captured with the topbar's Filter popup open.
@(test)
event_filter_hides_categories :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		app.event_filter_toggle_all(a)
		testing.expect(t, len(app.scoped_events(a)) == 0, "Show all did not hide every event")
		app.event_filter_toggle_all(a)
		testing.expect(t, len(app.scoped_events(a)) > 0, "Show all did not show them again")
		app.event_filter_toggle(a, .Rounds)
		for e in app.scoped_events(a) {
			testing.expect(t, e.kind != .Round_Start && e.kind != .Round_End, "a round event shows")
		}
		if !harness.click_control(h, "topbar.filter") {return}
		testing.expect(t, app.popup_is_open(a, app.id_of("topbar.filter")), "the filter popup did not open")
		harness.pump(h, 10)
		harness.capture(h, "event_filter")
	})
}

/*
A double click on the timeline starts a clip there: with automatic clip bounds off the start shows alone
(captured as clip_marks_start) and its handle drags; with them on it opens the default end. A double click
on an event marker starts the clip under the pointer, not before the event, and leaves the playhead there.
Dragging on from the double click pulls the end out to the pointer, and back past the start it becomes the
start.
*/
@(test)
double_click_marks_the_clip :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		segments := app.services_segments(a)
		base := segments[0].start_ms
		track := track_rect(h)
		// Low on the track, under the event markers.
		y := track.y + track.height - 3

		app.services_set_setting(a, .Auto_Clip_Bounds, false)
		app.buffer_action_run(a, .Clear_Range)
		x := x_of(a, base + 6500)
		harness.double_click(h, {x, y})
		b := a.clip_range
		want := time_at(h, x)
		lone := b.has_in && !b.has_out && b.in_ms == want
		testing.expectf(t, lone, "the double click left in %v %v, out %v %v; want in %v", b.has_in, b.in_ms,
			b.has_out, b.out_ms, want)
		harness.capture(h, "clip_marks_start")
		moved_x := x_of(a, base + 8000)
		harness.drag(h, {x, y}, {moved_x, y})
		// A press right after a handle's release is swallowed.
		harness.pump(h, 10)
		b = a.clip_range
		want = time_at(h, moved_x)
		testing.expectf(t, b.has_in && !b.has_out && b.in_ms == want, "the lone start went to %v, not %v",
			b.in_ms, want)

		// Inside round 1 (3.5 s to 7 s), the clip gets the default end, not the round's.
		app.services_set_setting(a, .Auto_Clip_Bounds, true)
		app.buffer_action_run(a, .Clear_Range)
		x = x_of(a, base + 4500)
		harness.double_click(h, {x, y})
		b = a.clip_range
		buffer_end := segments[len(segments) - 1].end_ms
		want = time_at(h, x)
		opened := b.has_in && b.in_ms == want && b.has_out && b.out_ms == buffer_end
		testing.expectf(t, opened, "the double click made %v-%v, want %v to the buffer's end %v", b.in_ms,
			b.out_ms, want, buffer_end)

		// On the ACE marker, a little right of the event's time.
		app.buffer_action_run(a, .Clear_Range)
		x = x_of(a, base + 9500) + 4
		marker_y := track.y + track.height * app.TIMELINE_MARKER_ROW
		harness.double_click(h, {x, marker_y})
		b = a.clip_range
		want = time_at(h, x)
		at, _ := app.viewer_current_ms(a)
		on_marker := b.has_in && b.in_ms == want && abs(at - want) <= 5
		testing.expectf(t, on_marker, "a marker double click started the clip at %v, the playhead at %v, not %v",
			b.in_ms, at, want)

		// Held, the double click's drag pulls the end out to the pointer.
		app.buffer_action_run(a, .Clear_Range)
		x = x_of(a, base + 2000)
		end_x := x_of(a, base + 5000)
		harness.drag(h, {x, y}, {end_x, y}, double = true)
		b = a.clip_range
		want_in, want_out := time_at(h, x), time_at(h, end_x)
		pulled := b.has_in && b.has_out && b.in_ms == want_in && b.out_ms == want_out
		testing.expectf(t, pulled, "the double-click drag made %v-%v, want %v-%v", b.in_ms, b.out_ms, want_in,
			want_out)

		// Back past the start, the pointer drives the start and the double click's time ends the clip.
		app.buffer_action_run(a, .Clear_Range)
		x = x_of(a, base + 6000)
		back_x := x_of(a, base + 3000)
		harness.drag(h, {x, y}, {back_x, y}, double = true)
		b = a.clip_range
		want_in, want_out = time_at(h, back_x), time_at(h, x)
		swapped := b.has_in && b.has_out && b.in_ms == want_in && b.out_ms == want_out
		testing.expectf(t, swapped, "dragged back, the clip is %v-%v, want %v-%v", b.in_ms, b.out_ms, want_in,
			want_out)
		harness.pump(h, 10)
		harness.capture(h, "clip_marks")
	})
}

// Alt+drag on the End handle shifts both bounds by the same amount and keeps the length.
@(test)
alt_drag_moves_the_whole_range :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		start := buffer_start(a) + 2000
		app.buffer_action_run(a, .Clear_Range)
		app.buffer_action_run(a, .Start_Clip, start)
		app.buffer_action_run(a, .End_Clip, start + 5000)
		harness.pump(h, 3)
		track := track_rect(h)
		from := [2]f32{x_of(a, start + 5000), track.y + track.height / 2}
		harness.drag(h, from, from + {60, 0}, {.Alt})
		moved_in := a.clip_range.in_ms - start
		moved_out := a.clip_range.out_ms - (start + 5000)
		testing.expectf(t, moved_in > 0, "the range did not move (in moved %d ms)", moved_in)
		testing.expect_value(t, moved_out, moved_in)
		testing.expect_value(t, a.clip_range.out_ms - a.clip_range.in_ms, i64(5000))
	})
}
