package main

import "core:math"
import "core:time"
import "cosmos:platform"
import "cosmos:render"
import "cosmos:ui"

// The Buffer view's fullscreen mode: the window covers its monitor with no frame, the video fills it, and the
// rails and the dock come back over the video while the pointer is in the area they cover, as islands of
// frosted glass inset from the screen's edges, or briefly to show the effect of a key or button
// (fullscreen_flash). The dock can be pinned: it then stays along the bottom and the video fits above it.

// How long a panel slides in or out.
@(private = "file")
FULLSCREEN_SLIDE :: 150 * time.Millisecond
// The space around and between the islands, which is also the pinned dock's padding above and below it, and
// how far the dock stays from the screen's sides, in DIPs.
@(private = "file")
FULLSCREEN_GAP :: 8
@(private = "file")
FULLSCREEN_DOCK_SIDE :: 10
// The widest the floating dock grows, in DIPs; on a wider screen it is centred.
@(private = "file")
FULLSCREEN_DOCK_MAX :: 1280

Fullscreen_Panel :: enum {
	Left,
	Right,
	Bottom,
}

/*
Whether fullscreen is on and, per panel, whether it shows and how far it has slid in (0 hidden, 1 shown).
A flashed panel shows until `flash_until` while `flashing`; `flash_only` while it is out, or sliding back,
for nothing but the flash, which leaves the resting cursor hidden.
*/
Fullscreen :: struct {
	on:          bool,
	shown:       [Fullscreen_Panel]bool,
	slide:       [Fullscreen_Panel]ui.Motion,
	flashing:    [Fullscreen_Panel]bool,
	flash_until: [Fullscreen_Panel]time.Tick,
	flash_only:  [Fullscreen_Panel]bool,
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
		on = !f.on,
	}
	// The cursor stays for the whole hide delay after the switch.
	pointer_wake(a)
	popup_close(a)
	a.dirty = true
}

/*
Brings `panel` out in fullscreen for the Settings' fullscreen timeline duration, as after play or pause, a
volume change or a skip (the dock) and Add to Editor (the right rail). The pointer entering the panel's area
ends the flash, so the panel then goes as soon as the pointer leaves, as usual. A pinned dock has nothing
to show.
*/
fullscreen_flash :: proc(a: ^App, panel: Fullscreen_Panel) {
	f := &a.fullscreen
	if !f.on || (panel == .Bottom && fullscreen_dock_pinned(a)) {return}
	if !f.shown[panel] {f.flash_only[panel] = true}
	f.flashing[panel] = true
	duration := time.Duration(a.config.fullscreen_flash_ms) * time.Millisecond
	f.flash_until[panel] = time.tick_add(a.ui.now, duration)
	a.dirty = true
}

// When the earliest running flash ends, so the loop wakes to hide its panel with nothing else to do.
fullscreen_flash_deadline :: proc(a: ^App) -> (deadline: time.Tick, found: bool) {
	f := &a.fullscreen
	if !f.on {return}
	for panel in Fullscreen_Panel {
		if !f.flashing[panel] {continue}
		until := f.flash_until[panel]
		if !found || time.tick_diff(until, deadline) > 0 {deadline, found = until, true}
	}
	return
}

// Decides, before the frame draws, which panels show: one whose area holds the pointer, one that holds a
// drag, the timeline menu, a group popover, a focused field or an open modal, a pinned dock, and a flashed
// one. A panel that is no longer wanted hides at once. Then samples their slides for the frame; a pinned
// dock is in place from the first frame.
fullscreen_update :: proc(a: ^App) {
	f := &a.fullscreen
	if !f.on {return}
	u := &a.ui
	for panel in Fullscreen_Panel {
		in_area := u.pointer_inside && rect_contains(fullscreen_panel_area(a, panel), u.pointer)
		if in_area || time.tick_diff(f.flash_until[panel], u.now) >= 0 {f.flashing[panel] = false}
		wanted := fullscreen_wanted(a, panel)
		if wanted {f.flash_only[panel] = false}
		f.shown[panel] = wanted || f.flashing[panel]
		m := &f.slide[panel]
		animate := a.ui.animations && !(panel == .Bottom && fullscreen_dock_pinned(a))
		ui.motion_target(m, f.shown[panel] ? 1 : 0, FULLSCREEN_SLIDE, .Decelerate, animate)
		_ = ui.motion_update(m, a.ui.frame)
		if ui.motion_active(m^) {a.ui.animating = true}
		if !f.shown[panel] && m.value == 0 {f.flash_only[panel] = false}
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
	dock_popup := fullscreen_dock_popup_open(a)
	if panel == .Bottom && dock_popup {return true}
	in_area := u.pointer_inside && rect_contains(fullscreen_panel_area(a, panel), u.pointer)
	if in_area && !(panel != .Bottom && dock_popup) {return true}
	if !f.shown[panel] {return false}
	r := fullscreen_panel_rect(a, panel)
	if .Left in u.mouse_down && rect_contains(r, u.press_at[.Left].pos) {return true}
	return text_focused(a) || modal_open(a)
}

// Whether the open popup is anchored in the dock, which keeps the dock out.
@(private = "file")
fullscreen_dock_popup_open :: proc(a: ^App) -> bool {
	at := popup_anchor_rect(a) or_return
	_, inside := rect_clip(at, fullscreen_panel_area(a, .Bottom))
	return inside
}

// Whether a panel other than a pinned dock or a flashed one is out over the video, even partly, which keeps
// the cursor.
fullscreen_panel_out :: proc(a: ^App) -> bool {
	f := &a.fullscreen
	for panel in Fullscreen_Panel {
		if panel == .Bottom && fullscreen_dock_pinned(a) {continue}
		if f.slide[panel].value > 0 && !f.flash_only[panel] {return true}
	}
	return false
}

// The area `panel` covers when fully shown, which is also where the pointer brings it out: the dock across
// the bottom, the rails on their sides above it. The areas do not overlap, so every part of the dock's
// timeline is reachable without a rail coming out over it.
fullscreen_panel_area :: proc(a: ^App, panel: Fullscreen_Panel) -> Rect {
	w, h := f32(a.width), f32(a.height)
	dock := dock_height(a) + 2 * dp(a, FULLSCREEN_GAP)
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
// that shows, fading with its slide. A pinned dock is a bar along the bottom; every other panel is drawn as
// islands of glass over the video (fullscreen_islands). Returns where a toast covers no controls: above the
// dock while it shows, else the whole window, and above the event ribbon.
fullscreen_draw :: proc(a: ^App, full: Rect) -> (toast_area: Rect) {
	f := &a.fullscreen
	p := palette(a)
	pinned := fullscreen_dock_pinned(a)
	video := full
	if pinned {video.height = fullscreen_panel_area(a, .Bottom).y}
	viewer_draw(a, video)
	toast_area = full
	if f.slide[.Bottom].value > 0 {toast_area.height = fullscreen_panel_rect(a, .Bottom).y}
	event_ribbon_draw(a, video, toast_area.height)
	order := [?]Fullscreen_Panel{.Bottom, .Left, .Right}
	for panel in order {
		t := f.slide[panel].value
		if t <= 0 {continue}
		r := fullscreen_panel_rect(a, panel)
		mark := render.draw_mark(&a.list)
		layer_push(a, full)
		if panel == .Bottom && pinned {
			fill(a, r, p.surface)
			stroke(a, r, p.border)
			dock_draw(a, rect_inset(r, dp(a, FULLSCREEN_DOCK_SIDE), dp(a, FULLSCREEN_GAP)))
		} else {
			fullscreen_islands(a, panel, r)
		}
		layer_pop(a)
		if t < 1 {fade_layers(a, mark, t)}
	}
	return event_ribbon_toast_area(a, toast_area)
}

// Fades what was drawn since `mark` to opacity `t`; the glass drawn there clears with it.
fade_layers :: proc(a: ^App, mark: render.Draw_Mark, t: f32) {
	ui.fade_draw(&a.list, mark, {opacity = t})
	for &layer in a.list.layers[mark.layers:] {layer.blur *= t}
}

// Draws `panel`, at `r`, as islands: the left rail as one, as tall as its content up to the space there is;
// the right rail as the montage queue, as tall as its content up to its usual share, over the Events / Clips
// lists; the dock centred along the bottom, no wider than FULLSCREEN_DOCK_MAX. The video between them stays
// in view. An island sized from last frame's content asks for another frame when the content changed.
@(private = "file")
fullscreen_islands :: proc(a: ^App, panel: Fullscreen_Panel, r: Rect) {
	gap := dp(a, FULLSCREEN_GAP)
	switch panel {
	case .Left:
		height, known := left_rail_height(a)
		island := Rect{r.x + gap, r.y + gap, r.width - gap, r.height - 2 * gap}
		if known {island.height = min(island.height, height)}
		glass_overlay(a, island)
		left_rail_content(a, island)
		if after, _ := left_rail_height(a); after != height {a.dirty = true}
	case .Right:
		height, known := right_rail_montage_height(a)
		rail := Rect{r.x, r.y + gap, r.width - gap, r.height - 2 * gap}
		montage_r, lists := right_rail_split(rail, gap, height if known else rail.height)
		glass_overlay(a, montage_r)
		glass_overlay(a, lists)
		right_rail_montage(a, montage_r)
		right_rail_lists(a, lists)
		if after, _ := right_rail_montage_height(a); after != height {a.dirty = true}
	case .Bottom:
		width := min(r.width - 2 * dp(a, FULLSCREEN_DOCK_SIDE), dp(a, FULLSCREEN_DOCK_MAX))
		island := Rect{r.x + math.round((r.width - width) / 2), r.y + gap, width, dock_height(a)}
		glass_overlay(a, island)
		dock_content(a, island)
	}
}
