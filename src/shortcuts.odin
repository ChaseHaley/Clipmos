package main

import "cosmos:input"
import "clipmos:events"
import "clipmos:timeline"

@(private = "file")
SEEK_FINE_MS :: 1000
// How far before the buffer's end the End key lands, in milliseconds.
@(private = "file")
END_MARGIN_MS :: 1000

// The Buffer view's keyboard shortcuts (spec-buffer-ui 4.9), taken after the popups took their keys (an open
// popup has Escape, and some the arrow keys). They stay out of the way of a focused text field, the settings
// panel and the confirm dialog; the Editor handles its own keys while it draws. A disabled action leaves its
// keys alone.
shortcuts_frame :: proc(a: ^App) {
	if a.mode != .Buffer || text_focused(a) || modal_open(a) {
		// Handed no keys, a held frame key or Space stops (viewer_holds_update).
		return
	}
	if shortcut_pressed(a, .Escape) {
		switch {
		case app_fullscreen(a):
			app_toggle_fullscreen(a)
		case viewer_previewing(a):
			viewer_exit_preview(a)
		}
	}
	for info, action in BUFFER_ACTIONS {
		if info.keys[0].key == .Unidentified || !buffer_action_enabled(a, action) {continue}
		for chord in info.keys {
			if chord.key != .Unidentified && shortcut_pressed(a, chord.key, chord.modifiers) {
				buffer_action_run(a, action)
				break
			}
		}
	}
	if shortcut_pressed(a, .Arrow_Left, {.Shift}) {buffer_seek_by(a, -SEEK_FINE_MS)}
	if shortcut_pressed(a, .Arrow_Right, {.Shift}) {buffer_seek_by(a, SEEK_FINE_MS)}
	// Ctrl+Left and Ctrl+Right, or H and L, jump to the previous and next event.
	if shortcut_pressed(a, .Arrow_Left, {.Control}) || shortcut_pressed(a, .H) {shortcuts_jump_event(a, -1)}
	if shortcut_pressed(a, .Arrow_Right, {.Control}) || shortcut_pressed(a, .L) {shortcuts_jump_event(a, 1)}
	if first_ms, last_ms, ok := timeline.track_span(a.track); ok {
		if shortcut_pressed(a, .Home) {viewer_seek_ms(a, first_ms)}
		if shortcut_pressed(a, .End) {viewer_seek_ms(a, max(first_ms, last_ms - END_MARGIN_MS))}
	}
	// Space toggles play on release, or plays at 2x while held. `,` `.` and `<` `>` (Shift on the same keys)
	// step one frame; held, they play backward or forward slowly.
	keys := Viewer_Hold_Keys {
		space_pressed = shortcut_pressed(a, .Space),
		space_held    = key_held(a, .Space),
	}
	if shortcut_pressed(a, .Comma) || shortcut_pressed(a, .Comma, {.Shift}) {keys.frame_pressed = -1}
	if shortcut_pressed(a, .Period) || shortcut_pressed(a, .Period, {.Shift}) {keys.frame_pressed = 1}
	if key_held(a, .Comma) {keys.frame_held = -1}
	if key_held(a, .Period) {keys.frame_held = 1}
	viewer_set_hold_keys(a, keys)
}

// Takes a shortcut's key press (key_pressed). The views drew before the shortcuts ran, so a taken press asks
// for another frame to show what it did.
@(private = "file")
shortcut_pressed :: proc(a: ^App, key: input.Key, modifiers: input.Modifiers = {}) -> bool {
	if !key_pressed(a, key, modifiers) {return false}
	a.dirty = true
	return true
}

// The events the jump keys stop at and the ribbon names, oldest first: the ones on the timeline in the
// categories neither hidden nor skipped by the jump in Settings, while one the jump keeps shows
// (events.jump_hidden). Frame scratch.
jump_events :: proc(a: ^App) -> []events.Event {
	hidden := events.jump_hidden(event_filter_hidden(a), a.config.jump_skipped_event_categories)
	return track_events(a, hidden)
}

// Seeks before the next (`dir` 1) or previous (-1) jump event, counted from viewer_event_anchor_ms, so
// repeated presses step through the events one by one.
@(private = "file")
shortcuts_jump_event :: proc(a: ^App, dir: int) {
	from, ok := viewer_event_anchor_ms(a)
	if !ok {return}
	stops := jump_events(a)
	found := false
	best: i64
	if dir > 0 {
		for e in stops {
			if e.timestamp_ms > from {best, found = e.timestamp_ms, true;break}
		}
	} else {
		#reverse for e in stops {
			if e.timestamp_ms < from {best, found = e.timestamp_ms, true;break}
		}
	}
	if !found {
		notify(a, .Info, "No later event" if dir > 0 else "No earlier event")
		return
	}
	viewer_seek_event(a, best)
	event_ribbon_show(a)
}
