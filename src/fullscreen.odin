package main

import "core:time"
import "cosmos:host"
import "cosmos:platform"
import "cosmos:render"
import "cosmos:ui"

// The Buffer view's fullscreen mode: the window covers its monitor with no frame, the video fills it, and the
// rails and the dock come back as panels over the video while the pointer is near their edge or on them.

// How near an edge the pointer brings its panel out, in DIPs.
@(private = "file")
FULLSCREEN_EDGE :: 24
// How long a panel stays after the pointer leaves it, and how long it slides in or out.
@(private = "file")
FULLSCREEN_HIDE_DELAY :: 400 * time.Millisecond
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

// Whether fullscreen is on and, per panel, whether it shows, when a pending hide is due and how far it has
// slid in (0 hidden, 1 shown).
Fullscreen :: struct {
	on:       bool,
	shown:    [Fullscreen_Panel]bool,
	hiding:   [Fullscreen_Panel]bool,
	hide_at:  [Fullscreen_Panel]time.Tick,
	slide:    [Fullscreen_Panel]ui.Motion,
	// When the pointer last moved, for hiding it while it rests over the video.
	moved_at: time.Tick,
}

// Whether the Buffer view is fullscreen.
app_fullscreen :: proc(a: ^App) -> bool {
	return a.fullscreen.on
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

// Decides, before the frame draws, which panels show: one the pointer is near or on, or one that holds a
// drag, the timeline menu, a focused field or an open modal; a panel the pointer left hides
// FULLSCREEN_HIDE_DELAY later. Then samples their slides for the frame.
fullscreen_update :: proc(a: ^App) {
	f := &a.fullscreen
	if !f.on {return}
	now := a.ui.now
	for panel in Fullscreen_Panel {
		switch {
		case fullscreen_wanted(a, panel):
			f.shown[panel], f.hiding[panel] = true, false
		case !f.shown[panel]:
		case !f.hiding[panel]:
			f.hiding[panel], f.hide_at[panel] = true, time.tick_add(now, FULLSCREEN_HIDE_DELAY)
		case time.tick_diff(f.hide_at[panel], now) >= 0:
			f.shown[panel], f.hiding[panel] = false, false
		}
		m := &f.slide[panel]
		ui.motion_target(m, f.shown[panel] ? 1 : 0, FULLSCREEN_SLIDE, .Decelerate, a.ui.animations)
		_ = ui.motion_update(m, a.ui.frame)
		if ui.motion_active(m^) {a.ui.animating = true}
	}
}

// Whether `panel` should show now.
@(private = "file")
fullscreen_wanted :: proc(a: ^App, panel: Fullscreen_Panel) -> bool {
	f := &a.fullscreen
	u := &a.ui
	if u.pointer_inside {
		edge := dp(a, FULLSCREEN_EDGE)
		near: bool
		switch panel {
		case .Left:
			near = u.pointer.x < edge
		case .Right:
			near = u.pointer.x >= f32(a.width) - edge
		case .Bottom:
			near = u.pointer.y >= f32(a.height) - edge
		}
		if near {return true}
	}
	if !f.shown[panel] {return false}
	r := fullscreen_panel_rect(a, panel)
	if u.pointer_inside && rect_contains(r, u.pointer) {return true}
	if .Left in u.mouse_down && rect_contains(r, u.press_at[.Left].pos) {return true}
	if panel == .Bottom && (timeline_menu_is_open(a) || a.export_quality.open) {return true}
	return text_focused(a) || modal_open(a)
}

// When the next hide is due (a panel's, or the pointer's while it rests with no panel out), so the loop wakes
// for it with nothing else to do.
fullscreen_deadline :: proc(a: ^App) -> (deadline: time.Tick, found: bool) {
	f := &a.fullscreen
	if !f.on {return}
	for panel in Fullscreen_Panel {
		if f.hiding[panel] {deadline, found = host.earliest(deadline, found, f.hide_at[panel])}
	}
	if fullscreen_cursor_may_hide(a) && !fullscreen_cursor_hidden(a) {
		deadline, found = host.earliest(deadline, found, time.tick_add(f.moved_at, FULLSCREEN_CURSOR_IDLE))
	}
	return
}

// Whether the cursor should hide: a pointer resting over the video, playing or paused, with no panel out.
fullscreen_cursor_hidden :: proc(a: ^App) -> bool {
	idle := time.tick_diff(a.fullscreen.moved_at, a.ui.now)
	return fullscreen_cursor_may_hide(a) && idle >= FULLSCREEN_CURSOR_IDLE
}

// Whether the pointer is over the fullscreen video with no panel out, so resting there hides it.
@(private = "file")
fullscreen_cursor_may_hide :: proc(a: ^App) -> bool {
	f := &a.fullscreen
	if !f.on || !a.ui.pointer_inside {return false}
	for panel in Fullscreen_Panel {
		if f.slide[panel].value > 0 {return false}
	}
	return true
}

// Where `panel` is at its current slide: the rails at full height on their sides, the dock along the bottom
// between the rails that show.
@(private = "file")
fullscreen_panel_rect :: proc(a: ^App, panel: Fullscreen_Panel) -> Rect {
	f := &a.fullscreen
	w, h := f32(a.width), f32(a.height)
	left_width, right_width := dp(a, LEFT_RAIL_WIDTH), dp(a, RIGHT_RAIL_WIDTH)
	switch panel {
	case .Left:
		return {-(1 - f.slide[.Left].value) * left_width, 0, left_width, h}
	case .Right:
		return {w - f.slide[.Right].value * right_width, 0, right_width, h}
	case .Bottom:
		x0, x1 := f32(0), w
		if f.slide[.Left].value > 0 {
			left := fullscreen_panel_rect(a, .Left)
			x0 = max(0, left.x + left.width)
		}
		if f.slide[.Right].value > 0 {x1 = fullscreen_panel_rect(a, .Right).x}
		height := dp(a, DOCK_HEIGHT) + 2 * dp(a, CENTER_PADDING_Y)
		return {x0, h - f.slide[.Bottom].value * height, max(0, x1 - x0), height}
	}
	return {}
}

// Draws the fullscreen Buffer view: the video over the whole window, then each panel that shows, on a
// surface with a hairline border and a soft shadow, fading with its slide.
fullscreen_draw :: proc(a: ^App, full: Rect) {
	f := &a.fullscreen
	p := palette(a)
	viewer_draw(a, full)
	// The toast sits above the dock while it shows, else near the window's bottom.
	if f.slide[.Bottom].value > 0 {toast_area_set(a, {0, 0, full.width, fullscreen_panel_rect(a, .Bottom).y})}
	order := [?]Fullscreen_Panel{.Bottom, .Left, .Right}
	for panel in order {
		t := f.slide[panel].value
		if t <= 0 {continue}
		r := fullscreen_panel_rect(a, panel)
		mark := render.draw_mark(&a.list)
		layer_push(a, full)
		glow(a, r, a.theme.shadow, 0, dp(a, FULLSCREEN_SHADOW))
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
