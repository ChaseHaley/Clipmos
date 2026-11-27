package main

import "clipmos:events"

// How far the arrow keys (and the dock's skip buttons) seek, in milliseconds, without and with Shift.
SEEK_STEP_MS :: 5000
@(private = "file")
SEEK_FINE_MS :: 1000
// How far before the buffer's end the End key lands, in milliseconds.
@(private = "file")
END_MARGIN_MS :: 1000

// The Buffer view's keyboard shortcuts (spec-buffer-ui 4.9), taken before the frame draws so they act on it.
// They stay out of the way of a focused text field, the settings panel and the confirm dialog; the Editor
// handles its own keys while it draws.
shortcuts_frame :: proc(a: ^App) {
	if a.mode != .Buffer || text_focused(a) || modal_open(a) {
		// A held frame key or Space stops once the keys go elsewhere.
		viewer_frame_key(a, 0, 0)
		_ = viewer_fast_hold(a, &a.viewer.space_hold, false, false)
		return
	}
	if key_pressed(a, .Escape) {
		switch {
		case timeline_menu_is_open(a):
			timeline_menu_close(a)
		case a.export_quality.open:
			a.export_quality.open = false
		case a.topbar.menu_open:
			a.topbar.menu_open = false
		case app_fullscreen(a):
			app_toggle_fullscreen(a)
		case viewer_previewing(a):
			viewer_exit_preview(a)
		}
	}
	if key_pressed(a, .F) || key_pressed(a, .F11) {app_toggle_fullscreen(a)}
	// Space toggles play on release, or plays at 2x while held; K toggles at once.
	space_tapped := viewer_fast_hold(a, &a.viewer.space_hold, key_pressed(a, .Space), key_held(a, .Space))
	if space_tapped || key_pressed(a, .K) {viewer_toggle_play(a)}
	if key_pressed(a, .Arrow_Left) {shortcuts_seek_by(a, -SEEK_STEP_MS)}
	if key_pressed(a, .Arrow_Right) {shortcuts_seek_by(a, SEEK_STEP_MS)}
	if key_pressed(a, .Arrow_Left, {.Shift}) {shortcuts_seek_by(a, -SEEK_FINE_MS)}
	if key_pressed(a, .Arrow_Right, {.Shift}) {shortcuts_seek_by(a, SEEK_FINE_MS)}
	// Ctrl+Left and Ctrl+Right, or H and L, jump to the previous and next event.
	if key_pressed(a, .Arrow_Left, {.Control}) || key_pressed(a, .H) {shortcuts_jump_event(a, -1)}
	if key_pressed(a, .Arrow_Right, {.Control}) || key_pressed(a, .L) {shortcuts_jump_event(a, 1)}
	// Up and Down are the quality popup's while it is open.
	if !a.export_quality.open {
		if key_pressed(a, .Arrow_Up) {viewer_set_volume(a, viewer_volume(a) + VOLUME_WHEEL_STEP)}
		if key_pressed(a, .Arrow_Down) {viewer_set_volume(a, viewer_volume(a) - VOLUME_WHEEL_STEP)}
	}
	// `,` `.` and `<` `>` (Shift on the same keys) step one frame; held, they play backward or forward slowly.
	pressed := 0
	if key_pressed(a, .Comma) || key_pressed(a, .Comma, {.Shift}) {pressed = -1}
	if key_pressed(a, .Period) || key_pressed(a, .Period, {.Shift}) {pressed = 1}
	held := 0
	if key_held(a, .Comma) {held = -1}
	if key_held(a, .Period) {held = 1}
	viewer_frame_key(a, pressed, held)
	if key_pressed(a, .I) {
		if ms, ok := viewer_current_ms(a); ok {mark_in(a, ms)}
	}
	if key_pressed(a, .O) {
		if ms, ok := viewer_current_ms(a); ok {mark_out(a, ms)}
	}
	if key_pressed(a, .M) && range_valid(a) {add_range_to_montage(a)}
	if key_pressed(a, .B) {services_add_bookmark(a, shortcuts_bookmark_ms(a))}
	if key_pressed(a, .X) {clear_range(a)}
	can_export := !jobs_busy(a) && range_valid(a)
	if key_pressed(a, .S, {.Control}) && can_export {export_quality_toggle(a, .Clip, .Save)}
	if key_pressed(a, .C, {.Control}) && can_export {export_quality_toggle(a, .Clip, .Copy)}
	zoom_in := key_pressed(a, .Equal) || key_pressed(a, .Equal, {.Shift}) || key_pressed(a, .Numpad_Add)
	if zoom_in {timeline_zoom(a, TIMELINE_BUTTON_ZOOM, viewer_position_secs(a))}
	if key_pressed(a, .Minus) || key_pressed(a, .Numpad_Subtract) {
		timeline_zoom(a, 1 / TIMELINE_BUTTON_ZOOM, viewer_position_secs(a))
	}
	if key_pressed(a, .Digit_0) || key_pressed(a, .Numpad_0) {timeline_fit(a)}
	if key_pressed(a, .Digit_0, {.Shift}) {timeline_fit_session(a)}
	if key_pressed(a, .Bracket_Left) {shortcuts_step_speed(a, -1)}
	if key_pressed(a, .Bracket_Right) {shortcuts_step_speed(a, 1)}
	segments := services_segments(a)
	if len(segments) > 0 {
		if key_pressed(a, .Home) {viewer_seek_ms(a, segments[0].start_ms)}
		if key_pressed(a, .End) {
			last := segments[len(segments) - 1]
			viewer_seek_ms(a, max(last.start_ms, last.end_ms - END_MARGIN_MS))
		}
	}
}

// Seeks the buffer `delta_ms` from the playhead; in fullscreen the timeline comes out briefly to show where.
shortcuts_seek_by :: proc(a: ^App, delta_ms: i64) {
	if ms, ok := viewer_current_ms(a); ok {
		viewer_seek_ms(a, ms + delta_ms)
		fullscreen_flash(a, .Bottom)
	}
}

// Seeks before the next (`dir` 1) or previous (-1) event the timeline shows, counted from
// viewer_event_anchor_ms, so repeated presses step through the events one by one. Categories the jump
// skips in Settings are passed over while one it keeps shows (events.jump_hidden).
@(private = "file")
shortcuts_jump_event :: proc(a: ^App, dir: int) {
	from, ok := viewer_event_anchor_ms(a)
	if !ok {return}
	items := a.track.items
	first_ms, last_ms := items[0].start_ms, items[len(items) - 1].end_ms
	skipped := events.hidden_from_names(a.config.jump_skipped_event_categories[:])
	passed := events.jump_hidden(a.buf.hidden_events, skipped)
	best: i64
	found := false
	for e in services_scoped_events(a) {
		t := e.timestamp_ms
		if !events.filter_match(e.kind, passed) || t < first_ms || t > last_ms {continue}
		ahead := t > from if dir > 0 else t < from
		closer := !found || (t < best if dir > 0 else t > best)
		if ahead && closer {best, found = t, true}
	}
	if !found {
		notify(a, .Info, "No later event" if dir > 0 else "No earlier event")
		return
	}
	viewer_seek_event(a, best)
	event_ribbon_show(a, best)
}

// Where B bookmarks: the playhead, else the buffer's newest moment, else now (spec E20).
@(private = "file")
shortcuts_bookmark_ms :: proc(a: ^App) -> i64 {
	if ms, ok := viewer_current_ms(a); ok {return ms}
	if a.has_snapshot && len(a.snapshot.buffer.segments) > 0 {return a.snapshot.buffer.newest_ms}
	return a.now_ms
}

// Moves the playback speed one step through the speed chips, from the chip nearest the current speed.
@(private = "file")
shortcuts_step_speed :: proc(a: ^App, step: int) {
	speeds := VIEWER_SPEEDS
	current := viewer_speed(a)
	nearest := 0
	for speed, i in speeds {
		if abs(speed - current) < abs(speeds[nearest] - current) {nearest = i}
	}
	viewer_set_speed(a, speeds[clamp(nearest + step, 0, len(speeds) - 1)])
}
