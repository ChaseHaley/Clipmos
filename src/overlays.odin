package main

import "core:log"
import "core:math"
import "core:strings"
import "core:time"
import "cosmos:host"
import "cosmos:ui"

// What a toast reports; Success and Error carry a status dot.
Notice_Kind :: enum {
	Info,
	Success,
	Error,
}

// The confirmation that clears the whole rolling buffer.
Confirm_Clear_Buffer :: struct {}

// The confirmation that deletes sessions' spans of the buffer. The dialog owns `ids` and their strings.
Confirm_Delete_Sessions :: struct {
	ids: []string,
}

// The confirmation that restarts Clipmos into the build an update installed (update.odin).
Confirm_Restart :: struct {}

// What a confirmed dialog does.
Confirm_Action :: union {
	Confirm_Clear_Buffer,
	Confirm_Delete_Sessions,
	Confirm_Restart,
}

// How long a toast shows.
@(private = "file")
TOAST_DURATION :: 3800 * time.Millisecond

// The floating surfaces over every view: one toast at a time and the modal confirm dialog. The tooltip's
// state lives in the widget layer, which decides what the pointer rests on; it is drawn here.
Overlays :: struct {
	toast_text:    string,
	toast_kind:    Notice_Kind,
	toast_until:   time.Tick,
	toast_shown:   bool,
	confirm_shown: bool,
	confirm_text:  string,
	confirm_label: string,
	confirm:       Confirm_Action,
	// Where the frame being built lets the toast sit: centred along its width, just above its bottom, so
	// it covers no controls. Each build sets it through toast_area_set; empty means the whole window.
	toast_area:    Rect,
}

// Tells the toast where it may sit this frame: the views call it while they lay out (the Buffer view's video
// slot, the Editor's preview column, fullscreen's video above the dock overlay).
toast_area_set :: proc(a: ^App, r: Rect) {
	a.overlays.toast_area = r
}

overlays_init :: proc(a: ^App) {
	a.overlays = {}
}

overlays_destroy :: proc(a: ^App) {
	o := &a.overlays
	delete(o.toast_text)
	confirm_release(a)
	o^ = {}
}

// Shows `text` as the toast, replacing any other, for its full time again even when it repeats the shown
// message. The text is copied.
notify :: proc(a: ^App, kind: Notice_Kind, text: string) {
	// Every toast is on record. Error toasts log as warnings: they report what the user was told, and the
	// failures behind them log their own errors where they happen.
	if kind == .Error {log.warnf("toast (error): %s", text)} else {log.infof("toast: %s", text)}
	o := &a.overlays
	delete(o.toast_text)
	o.toast_text = strings.clone(text)
	o.toast_kind = kind
	o.toast_until = time.tick_add(host.clock_now(&a.clock), TOAST_DURATION)
	o.toast_shown = true
	a.dirty = true
}

// Asks before `action` runs: `message` above Cancel and the `confirm_label` button, destructive unless the
// action is a restart. Copies the two strings; takes ownership of the strings inside `action`. A question
// still open is dropped.
confirm_open :: proc(a: ^App, message: string, confirm_label: string, action: Confirm_Action) {
	confirm_release(a)
	o := &a.overlays
	o.confirm_text = strings.clone(message)
	o.confirm_label = strings.clone(confirm_label)
	o.confirm = action
	o.confirm_shown = true
	focus_clear(a)
	a.dirty = true
}

// Whether a modal surface has the input: the confirm dialog or the settings panel.
modal_open :: proc(a: ^App) -> bool {
	return a.overlays.confirm_shown || settings_is_open(a)
}

// Frees the open question, if any.
@(private = "file")
confirm_release :: proc(a: ^App) {
	o := &a.overlays
	delete(o.confirm_text)
	delete(o.confirm_label)
	if v, ok := o.confirm.(Confirm_Delete_Sessions); ok {
		for id in v.ids {delete(id)}
		delete(v.ids)
	}
	o.confirm_text, o.confirm_label, o.confirm, o.confirm_shown = "", "", nil, false
}

// Hides the toast once its time is up; true when it did.
overlays_tick :: proc(a: ^App, now: time.Tick) -> bool {
	o := &a.overlays
	if !o.toast_shown || time.tick_diff(o.toast_until, now) < 0 {return false}
	delete(o.toast_text)
	o.toast_text, o.toast_shown = "", false
	return true
}

// When the toast leaves, if one shows.
overlays_deadline :: proc(a: ^App) -> (time.Tick, bool) {
	return a.overlays.toast_until, a.overlays.toast_shown
}

// Draws the confirm dialog, the tooltip and the toast, in that order, each on a layer of its own.
overlays_draw :: proc(a: ^App) {
	if a.overlays.confirm_shown {confirm_draw(a)}
	if tooltip_due(a) && !modal_open(a) {tooltip_draw(a)}
	if a.overlays.toast_shown {toast_draw(a)}
}

// The dialog's width, inner padding and gaps, in DIPs.
@(private = "file")
CONFIRM_WIDTH :: 440
@(private = "file")
CONFIRM_BUTTON_GAP :: 8

// The modal question over a scrim: its message, Cancel and the confirm button. Escape cancels; Enter
// confirms. The scrim takes the pointer from everything under it.
@(private = "file")
confirm_draw :: proc(a: ^App) {
	o := &a.overlays
	full := Rect{0, 0, f32(a.width), f32(a.height)}
	layer_push(a, full)
	defer layer_pop(a)
	fill(a, full, a.colors.scrim)
	_ = interact(a, id_of("confirm.scrim"), full)
	padding := ui.DIALOG_PADDING * a.scale
	width := min(dp(a, CONFIRM_WIDTH), f32(a.width) - 2 * padding)
	body_width := max(1, width - 2 * padding)
	body_height := text_wrap_height(a, body_width, o.confirm_text, .Body)
	button_height := dp(a, ui.HEIGHT_STANDARD)
	height := padding + body_height + padding + button_height + padding
	panel := Rect {
		math.round((f32(a.width) - width) / 2),
		math.round((f32(a.height) - height) / 2),
		width,
		height,
	}
	glass_popup(a, panel)
	_ = interact(a, id_of("confirm.panel"), panel)
	body := Rect{panel.x + padding, panel.y + padding, body_width, body_height}
	_ = text_wrap(a, body, o.confirm_text, .Body, a.colors.text)
	row := Rect{panel.x + padding, panel.y + height - padding - button_height, body_width, button_height}
	// Restarting into an update deletes nothing, so it is the primary action; the other questions delete.
	_, restart := o.confirm.(Confirm_Restart)
	kind := Button_Kind.Primary if restart else .Danger
	confirm_width := button_width(a, o.confirm_label, .None, kind)
	confirm_rect := cut_right(&row, confirm_width)
	_ = cut_right(&row, dp(a, CONFIRM_BUTTON_GAP))
	cancel_rect := cut_right(&row, button_width(a, "Cancel"))
	cancel := button(a, id_of("confirm.cancel"), cancel_rect, "Cancel")
	accept := button(a, id_of("confirm.accept"), confirm_rect, o.confirm_label, kind)
	if key_pressed(a, .Escape) {cancel = true}
	if key_pressed(a, .Enter) || key_pressed(a, .Numpad_Enter) {accept = true}
	switch {
	case accept:
		confirm_run(a)
	case cancel:
		confirm_release(a)
	}
	a.dirty = a.dirty || accept || cancel
}

// Runs the confirmed action, then lets the question go.
@(private = "file")
confirm_run :: proc(a: ^App) {
	switch v in a.overlays.confirm {
	case Confirm_Clear_Buffer:
		services_clear_buffer(a)
	case Confirm_Delete_Sessions:
		services_delete_sessions(a, v.ids)
	case Confirm_Restart:
		host.restart(&a.run)
	}
	confirm_release(a)
}

// The tooltip's distance from the pointer, its widest before it wraps and its vertical padding, in DIPs.
@(private = "file")
TOOLTIP_OFFSET :: 16
@(private = "file")
TOOLTIP_MAX_WIDTH :: 320
@(private = "file")
TOOLTIP_PADDING_Y :: 4

// The tooltip of the control the pointer rests on: a card sized to its whole text, wrapped beyond
// TOOLTIP_MAX_WIDTH, below and right of the pointer (above it near the window's bottom), moved to stay
// inside the window rather than shrunk.
@(private = "file")
tooltip_draw :: proc(a: ^App) {
	label := tooltip_text(a)
	if label == "" {return}
	inset := ui.CONTROL_INSET * a.scale
	margin := dp(a, ui.SPACE_1)
	room := min(dp(a, TOOLTIP_MAX_WIDTH), f32(a.width) - 2 * margin) - 2 * inset
	content, lines := overlay_measure(a, label, .Small, room)
	width := content + 2 * inset
	height := max(dp(a, ui.HEIGHT_COMPACT), lines + 2 * dp(a, TOOLTIP_PADDING_Y))
	offset := dp(a, TOOLTIP_OFFSET)
	x := a.ui.pointer.x + offset / 2
	y := a.ui.pointer.y + offset
	if y + height > f32(a.height) - margin {y = a.ui.pointer.y - offset / 2 - height}
	x = clamp(x, margin, max(margin, f32(a.width) - margin - width))
	y = clamp(y, margin, max(margin, f32(a.height) - margin - height))
	card := Rect{math.round(x), math.round(y), width, height}
	layer_push(a, {0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	single_tip := lines <= a.ui.styles[.Small].line_height
	glass_popup(a, card, ui.pill_radius(card) if single_tip else dp(a, CARD_RADIUS))
	layer_push(a, card)
	body := Rect{card.x + inset, card.y + (height - lines) / 2, content, lines}
	overlay_text(a, body, label, .Small, a.colors.text, .Left)
	layer_pop(a)
}

// The toast's distance from the window's bottom and its padding, and how far its widest stays from the
// window's sides, in DIPs.
@(private = "file")
TOAST_BOTTOM :: 14
@(private = "file")
TOAST_PADDING_X :: 15
@(private = "file")
TOAST_PADDING_Y :: 7
@(private = "file")
TOAST_DOT :: 6
@(private = "file")
TOAST_DOT_GAP :: 8
@(private = "file")
TOAST_SIDE_MARGIN :: 24

// The toast over everything, modals included, centred just above the bottom of the area the view gave it: a
// pill sized to its whole message, which wraps onto more lines (on a rounded card) once it would pass the
// area's side margins.
@(private = "file")
toast_draw :: proc(a: ^App) {
	o := &a.overlays
	dot := o.toast_kind != .Info
	padding_x := dp(a, TOAST_PADDING_X)
	lead := dot ? dp(a, TOAST_DOT + TOAST_DOT_GAP) : 0
	area := a.overlays.toast_area
	if area.width <= 0 || area.height <= 0 {area = {0, 0, f32(a.width), f32(a.height)}}
	room := area.width - 2 * dp(a, TOAST_SIDE_MARGIN) - 2 * padding_x - lead
	content, lines := overlay_measure(a, o.toast_text, .Body, room)
	width := content + lead + 2 * padding_x
	height := lines + 2 * dp(a, TOAST_PADDING_Y)
	card := Rect {
		math.round(area.x + (area.width - width) / 2),
		area.y + area.height - dp(a, TOAST_BOTTOM) - height,
		width,
		height,
	}
	single := lines <= a.ui.styles[.Body].line_height
	layer_push(a, {0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	glass_popup(a, card, ui.pill_radius(card) if single else dp(a, ISLAND_RADIUS))
	x := card.x + padding_x
	if dot {
		size := dp(a, TOAST_DOT)
		line := a.ui.styles[.Body].line_height
		mark := Rect{x, math.round(card.y + dp(a, TOAST_PADDING_Y) + (line - size) / 2), size, size}
		color := o.toast_kind == .Error ? a.colors.danger : a.colors.success
		fill(a, mark, color, ui.pill_radius(mark))
	}
	layer_push(a, card)
	body := Rect{x + lead, card.y + dp(a, TOAST_PADDING_Y), content, lines}
	overlay_text(a, body, o.toast_text, .Body, a.colors.text, .Center)
	layer_pop(a)
}

// The width `s` takes in `kind`, whole when it fits on one line of `room` pixels and wrapped to `room`
// otherwise, and the height of its lines. The width is rounded up to whole pixels so drawing it never elides.
@(private = "file")
overlay_measure :: proc(a: ^App, s: string, kind: Text_Kind, room: f32) -> (width, height: f32) {
	room_px := max(1, math.floor(room))
	single := math.ceil(text_width(a, s, kind)) + 1
	if single <= room_px {return single, a.ui.styles[kind].line_height}
	return room_px, text_wrap_height(a, room_px, s, kind)
}

// Draws `s` in the block overlay_measure sized: one aligned line when it is one line tall, wrapped lines
// from the top otherwise.
@(private = "file")
overlay_text :: proc(a: ^App, r: Rect, s: string, kind: Text_Kind, color: [4]f32, align: Align) {
	if r.height <= a.ui.styles[kind].line_height {
		text(a, r, s, kind, color, align)
		return
	}
	_ = text_wrap(a, r, s, kind, color)
}
