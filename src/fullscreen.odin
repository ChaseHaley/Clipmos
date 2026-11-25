package main

import "core:time"
import "cosmos:host"
import "cosmos:platform"
import "cosmos:render"
import "cosmos:ui"

// The Buffer view's fullscreen mode: the window covers its monitor with no frame, the video fills it, and the
// rails and the dock come back as panels over the video while the pointer is in the area they cover. The
// dock can be pinned: it then stays along the bottom and the video fits above it.

// How long a panel slides in or out.
@(private = "file")
FULLSCREEN_SLIDE :: 150 * time.Millisecond
// How long the pointer rests over the video, playing or paused, before it hides.
@(private = "file")
FULLSCREEN_CURSOR_IDLE :: 2 * time.Second
// The soft shadow around a panel, in DIPs.
@(private = "file")
FULLSCREEN_SHADOW :: 16

Fullscreen_Panel :: enum {
	Left,
	Right,
	Bottom,
}

// Whether fullscreen is on and, per panel, whether it shows and how far it has slid in (0 hidden, 1 shown).
Fullscreen :: struct {
	on:       bool,
	shown:    [Fullscreen_Panel]bool,
	slide:    [Fullscreen_Panel]ui.Motion,
	// When the pointer last moved, for hiding it while it rests over the video.
	moved_at: time.Tick,
}

// Whether the Buffer view is fullscreen.
app_fullscreen :: proc(a: ^App) -> bool {
	return a.fullscreen.on
}

// Whether the dock stays along the bottom in fullscreen, kept between runs.
fullscreen_dock_pinned :: proc(a: ^App) -> bool {
	return a.config.fullscreen_dock_pinned
}

// Pins the fullscreen dock, or lets it float and hide again.
fullscreen_toggle_pin :: proc(a: ^App) {
	a.config.fullscreen_dock_pinned = !a.config.fullscreen_dock_pinned
	services_config_changed(a)
	a.dirty = true
}

// Covers the monitor with the Buffer view, or restores the window. Only the Buffer view goes fullscreen.
app_toggle_fullscreen :: proc(a: ^App) {
	f := &a.fullscreen
	if !f.on && a.mode != .Buffer {return}
	if platform.window_set_screen(&a.desktop, a.window, !f.on) != .None {
		notify(a, .Error, f.on ? "Could not leave fullscreen" : "Could not go fullscreen")
		return
	}
	f^ = {
		on       = !f.on,
		moved_at = host.clock_now(&a.clock),
	}
	timeline_menu_close(a)
	a.dirty = true
}

// Notes pointer movement, which brings the cursor back.
fullscreen_pointer_moved :: proc(a: ^App) {
	a.fullscreen.moved_at = host.clock_now(&a.clock)
}

// Decides, before the frame draws, which panels show: one whose area holds the pointer, one that holds a
// drag, the timeline menu, a group popover, a focused field or an open modal, and a pinned dock. A panel
// that is no longer wanted hides at once. Then samples their slides for the frame; a pinned dock is in place
// from the first frame.
fullscreen_update :: proc(a: ^App) {
	f := &a.fullscreen
	if !f.on {return}
	for panel in Fullscreen_Panel {
		f.shown[panel] = fullscreen_wanted(a, panel)
		m := &f.slide[panel]
		animate := a.ui.animations && !(panel == .Bottom && fullscreen_dock_pinned(a))
		ui.motion_target(m, f.shown[panel] ? 1 : 0, FULLSCREEN_SLIDE, .Decelerate, animate)
		_ = ui.motion_update(m, a.ui.frame)
		if ui.motion_active(m^) {a.ui.animating = true}
	}
}

// Whether `panel` should show now.
@(private = "file")
fullscreen_wanted :: proc(a: ^App, panel: Fullscreen_Panel) -> bool {
	f := &a.fullscreen
	u := &a.ui
	if panel == .Bottom && fullscreen_dock_pinned(a) {return true}
	// The dock's popups (the group popover, the menus) float above it, over the rails' areas: the pointer on
	// them keeps the dock and brings no rail out.
	dock_popup := timeline_menu_is_open(a) || a.export_quality.open
	if panel == .Bottom && dock_popup {return true}
	in_area := u.pointer_inside && rect_contains(fullscreen_panel_area(a, panel), u.pointer)
	if in_area && !(panel != .Bottom && dock_popup) {return true}
	if !f.shown[panel] {return false}
	r := fullscreen_panel_rect(a, panel)
	if .Left in u.mouse_down && rect_contains(r, u.press_at[.Left].pos) {return true}
	return text_focused(a) || modal_open(a)
}

// When the resting pointer hides, so the loop wakes for it with nothing else to do.
fullscreen_deadline :: proc(a: ^App) -> (deadline: time.Tick, found: bool) {
	f := &a.fullscreen
	if !f.on {return}
	if fullscreen_cursor_may_hide(a) && !fullscreen_cursor_hidden(a) {
		deadline, found = time.tick_add(f.moved_at, FULLSCREEN_CURSOR_IDLE), true
	}
	return
}

// Whether the cursor should hide: a pointer resting over the video, playing or paused, with no panel out but
// a pinned dock.
fullscreen_cursor_hidden :: proc(a: ^App) -> bool {
	idle := time.tick_diff(a.fullscreen.moved_at, a.ui.now)
	return fullscreen_cursor_may_hide(a) && idle >= FULLSCREEN_CURSOR_IDLE
}

// Whether the pointer is over the fullscreen video with no panel out but a pinned dock, so resting there
// hides it.
@(private = "file")
fullscreen_cursor_may_hide :: proc(a: ^App) -> bool {
	f := &a.fullscreen
	if !f.on || !a.ui.pointer_inside {return false}
	pinned := fullscreen_dock_pinned(a)
	if pinned && rect_contains(fullscreen_panel_area(a, .Bottom), a.ui.pointer) {return false}
	for panel in Fullscreen_Panel {
		if panel == .Bottom && pinned {continue}
		if f.slide[panel].value > 0 {return false}
	}
	return true
}

// The area `panel` covers when fully shown, which is also where the pointer brings it out: the dock across
// the bottom, the rails on their sides above it. The areas do not overlap, so every part of the dock's
// timeline is reachable without a rail coming out over it.
fullscreen_panel_area :: proc(a: ^App, panel: Fullscreen_Panel) -> Rect {
	w, h := f32(a.width), f32(a.height)
	dock := dp(a, DOCK_HEIGHT) + 2 * dp(a, CENTER_PADDING_Y)
	switch panel {
	case .Left:
		return {0, 0, dp(a, LEFT_RAIL_WIDTH), h - dock}
	case .Right:
		width := dp(a, RIGHT_RAIL_WIDTH)
		return {w - width, 0, width, h - dock}
	case .Bottom:
		return {0, h - dock, w, dock}
	}
	return {}
}

// Where `panel` is at its current slide: its area, moved off its edge by the part not yet slid in.
@(private = "file")
fullscreen_panel_rect :: proc(a: ^App, panel: Fullscreen_Panel) -> Rect {
	r := fullscreen_panel_area(a, panel)
	hidden := 1 - a.fullscreen.slide[panel].value
	switch panel {
	case .Left:
		r.x -= hidden * r.width
	case .Right:
		r.x += hidden * r.width
	case .Bottom:
		r.y += hidden * r.height
	}
	return r
}

// Draws the fullscreen Buffer view: the video over the whole window, or above a pinned dock, then each panel
// that shows, on a surface with a hairline border and, floating over the video, a soft shadow, fading with
// its slide.
fullscreen_draw :: proc(a: ^App, full: Rect) {
	f := &a.fullscreen
	p := palette(a)
	pinned := fullscreen_dock_pinned(a)
	video := full
	if pinned {video.height = fullscreen_panel_area(a, .Bottom).y}
	viewer_draw(a, video)
	// The toast sits above the dock while it shows, else near the window's bottom; so does the event ribbon.
	if f.slide[.Bottom].value > 0 {toast_area_set(a, {0, 0, full.width, fullscreen_panel_rect(a, .Bottom).y})}
	timeline_top := fullscreen_panel_rect(a, .Bottom).y if f.slide[.Bottom].value > 0 else full.height
	event_ribbon_draw(a, video, timeline_top)
	order := [?]Fullscreen_Panel{.Bottom, .Left, .Right}
	for panel in order {
		t := f.slide[panel].value
		if t <= 0 {continue}
		r := fullscreen_panel_rect(a, panel)
		mark := render.draw_mark(&a.list)
		layer_push(a, full)
		if !(panel == .Bottom && pinned) {glow(a, r, a.theme.shadow, 0, dp(a, FULLSCREEN_SHADOW))}
		fill(a, r, p.surface)
		stroke(a, r, p.border)
		switch panel {
		case .Left:
			left_rail_draw(a, r)
		case .Right:
			right_rail_draw(a, r)
		case .Bottom:
			dock_draw(a, rect_inset(r, dp(a, CENTER_PADDING_X), dp(a, CENTER_PADDING_Y)))
		}
		layer_pop(a)
		if t < 1 {ui.fade_draw(&a.list, mark, {opacity = t})}
	}
}
