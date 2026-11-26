// The immediate-mode widget layer every view draws with. One frame calls the views' draw procs in order;
// each control draws itself and reports what the input gathered since the last frame did to it. Hit tests
// use this frame's rects, and which control is on top comes from the order the previous frame registered
// them in (the last registered is on top), so overlays drawn after content take the pointer from it.
package main

import "core:math"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import "cosmos:host"
import "cosmos:input"
import "cosmos:platform"
import "cosmos:render"
import "cosmos:ui"

// A control's identity across frames.
Id :: distinct u64

// The body text size in DIPs; every Text_Kind derives from it.
BODY_DIPS :: 13

// How long the caret shows and hides while it blinks.
@(private = "file")
CARET_BLINK :: 530 * time.Millisecond
// How long the pointer rests on a control before its tooltip shows.
@(private = "file")
TOOLTIP_DELAY :: 500 * time.Millisecond
// How far one wheel notch scrolls a list, in DIPs.
@(private = "file")
SCROLL_NOTCH_DIPS :: 48
// The longest tooltip kept, in bytes.
@(private = "file")
TOOLTIP_BYTES :: 256
// The modifiers shortcuts compare; the side and lock flags are left out.
@(private = "file")
SHORTCUT_MODIFIERS :: input.Modifiers{.Shift, .Control, .Alt, .Super}

// The FNV-1a hash of `label` followed by the eight bytes of `index`, for rows that share a label.
id_of :: proc(label: string, index: int = 0) -> Id {
	hash := u64(14695981039346656037)
	for i in 0 ..< len(label) {
		hash ~= u64(label[i])
		hash *= 1099511628211
	}
	rest := u64(index)
	for _ in 0 ..< 8 {
		hash ~= rest & 0xff
		hash *= 1099511628211
		rest >>= 8
	}
	return Id(hash)
}

// A design length in DIPs as whole physical pixels.
dp :: proc(a: ^App, dips: f32) -> f32 {
	return math.round(dips * a.scale)
}

// `r` shrunk by `dx` on the left and right and `dy` on the top and bottom, never below empty.
rect_inset :: proc(r: Rect, dx, dy: f32) -> Rect {
	return {r.x + dx, r.y + dy, max(0, r.width - 2 * dx), max(0, r.height - 2 * dy)}
}

// Takes `w` pixels off the left of `r` and returns them; `r` keeps the rest.
cut_left :: proc(r: ^Rect, w: f32) -> Rect {
	cut := clamp(w, 0, r.width)
	taken := Rect{r.x, r.y, cut, r.height}
	r.x += cut
	r.width -= cut
	return taken
}

// Takes `w` pixels off the right of `r` and returns them; `r` keeps the rest.
cut_right :: proc(r: ^Rect, w: f32) -> Rect {
	cut := clamp(w, 0, r.width)
	r.width -= cut
	return {r.x + r.width, r.y, cut, r.height}
}

// Takes `h` pixels off the top of `r` and returns them; `r` keeps the rest.
cut_top :: proc(r: ^Rect, h: f32) -> Rect {
	cut := clamp(h, 0, r.height)
	taken := Rect{r.x, r.y, r.width, cut}
	r.y += cut
	r.height -= cut
	return taken
}

// Takes `h` pixels off the bottom of `r` and returns them; `r` keeps the rest.
cut_bottom :: proc(r: ^Rect, h: f32) -> Rect {
	cut := clamp(h, 0, r.height)
	r.height -= cut
	return {r.x, r.y + r.height, r.width, cut}
}

// Half-open containment, as render.rect_contains.
rect_contains :: proc(r: Rect, p: [2]f32) -> bool {
	return render.rect_contains(r, p.x, p.y)
}

// The overlap of two rects; empty when they do not meet.
@(private = "file")
rect_intersect :: proc(a, b: Rect) -> Rect {
	x0, y0 := max(a.x, b.x), max(a.y, b.y)
	x1, y1 := min(a.x + a.width, b.x + b.width), min(a.y + a.height, b.y + b.height)
	return {x0, y0, max(0, x1 - x0), max(0, y1 - y0)}
}

// The semantic colours the views draw with, taken from the family theme's roles. `track` is the timeline
// viewport's background: the pane colour, except on fullscreen's glass.
Palette :: struct {
	window, surface, surface_raised, text, muted, faint, accent, accent_text, border, selection: [4]f32,
	success, warning, danger, info, scrim, video_bg, track:                                      [4]f32,
}

palette :: proc(a: ^App) -> ^Palette {
	return &a.colors
}

// Maps the theme's roles onto the palette: the rails sit on the pane colour, cards and dialogs on the
// surface colour; video letterboxing is always black.
palette_from :: proc(t: ui.Theme) -> Palette {
	return {
		window = t.window,
		surface = t.pane,
		surface_raised = t.surface,
		text = t.text,
		muted = t.muted,
		faint = t.faint,
		accent = t.accent,
		accent_text = t.accent_text,
		border = t.border,
		selection = t.selection,
		success = t.success,
		warning = t.warning,
		danger = t.error,
		info = t.info,
		scrim = t.scrim,
		video_bg = {0, 0, 0, 1},
		track = t.pane,
	}
}

// Fills `r` on the current layer.
fill :: proc(a: ^App, r: Rect, color: [4]f32, radius: f32 = 0) {
	if r.width <= 0 || r.height <= 0 || color.a <= 0 {return}
	_ = render.push_rect(&a.list, {rect = r, color = color, radius = radius})
}

// Outlines the inside of `r` with a ring `width` pixels wide.
stroke :: proc(a: ^App, r: Rect, color: [4]f32, radius: f32 = 0, width: f32 = 1) {
	if r.width <= 0 || r.height <= 0 || color.a <= 0 {return}
	_ = render.push_rect(&a.list, {rect = r, color = color, radius = radius, stroke = width})
}

// A vertical line `width` pixels wide whose left edge is at `x`.
line_v :: proc(a: ^App, x, y0, y1: f32, color: [4]f32, width: f32 = 1) {
	fill(a, {x, min(y0, y1), width, abs(y1 - y0)}, color)
}

// A horizontal line `width` pixels tall whose top edge is at `y`.
line_h :: proc(a: ^App, x0, x1, y: f32, color: [4]f32, width: f32 = 1) {
	fill(a, {min(x0, x1), y, abs(x1 - x0), width}, color)
}

// A soft halo `spread` pixels wide around `r`, drawn under what follows on the layer.
glow :: proc(a: ^App, r: Rect, color: [4]f32, radius, spread: f32) {
	halo := Rect{r.x - spread, r.y - spread, r.width + 2 * spread, r.height + 2 * spread}
	_ = render.push_rect(&a.list, {rect = halo, color = color, radius = radius + spread, softness = spread})
}

// Starts a new layer clipped to `clip` within the enclosing clip; it draws over every earlier layer.
layer_push :: proc(a: ^App, clip: Rect) {
	u := &a.ui
	inner := rect_intersect(clip, u.clips[u.clip_depth])
	scope, _ := render.clip_push(&a.list, inner)
	if u.clip_depth + 1 < len(u.clips) {
		u.clip_depth += 1
		u.clips[u.clip_depth] = inner
		u.clip_scopes[u.clip_depth] = scope
	}
}

// Returns to the enclosing clip, on a new layer over everything drawn so far.
layer_pop :: proc(a: ^App) {
	u := &a.ui
	if u.clip_depth > 0 {
		scope := u.clip_scopes[u.clip_depth]
		u.clip_depth -= 1
		_ = render.clip_pop(&a.list, scope)
	}
}

// What text looks like. Caption is the tiny size in capitals with letter spacing; Mono sets timecodes in
// the monospaced family so digits keep their columns.
Text_Kind :: enum {
	Body,
	Small,
	Tiny,
	Caption,
	Strong,
	Title,
	Mono,
}

Align :: enum {
	Left,
	Center,
	Right,
}

// Remakes the styled text of every kind after the body text changed size. Small is the 0.9 step Cosmos
// gives code text, in the interface family: 12 DIPs beside a 13 DIP body.
ui_styles_rebuild :: proc(a: ^App) {
	s := &a.ui.styles
	s[.Body] = a.text
	s[.Small] = ui.text_mono(&a.text, a.text.family)
	s[.Tiny] = ui.text_styled(&a.text, .Detail)
	s[.Caption] = s[.Tiny]
	s[.Strong] = ui.text_styled(&a.text, .Strong)
	s[.Title] = ui.text_styled(&a.text, .Title)
	s[.Mono] = ui.text_mono(&a.text, a.mono_family)
}

// The letter spacing of captions, as a share of their size.
@(private = "file")
CAPTION_TRACKING :: f32(0.06)

// One line of `s` in `r`, centred vertically, aligned horizontally and elided where it does not fit.
text :: proc(a: ^App, r: Rect, s: string, kind: Text_Kind, color: [4]f32, align: Align = .Left) {
	if s == "" || r.width <= 0 {return}
	t := &a.ui.styles[kind]
	shown := ui.clip_bytes(s, ui.CLIP_BYTES)
	if kind == .Caption {shown = strings.to_upper(shown, context.temp_allocator)}
	width := min(text_width(a, shown, kind), r.width)
	x := r.x
	switch align {
	case .Left:
	case .Center:
		x += (r.width - width) / 2
	case .Right:
		x += r.width - width
	}
	baseline := ui.baseline_in(r.y, r.height, t)
	if kind != .Caption {
		// Text that fits by text_width's measure; the extra pixel keeps a sub-pixel difference from eliding it.
		_ = ui.draw_text(t, &a.list, shown, math.round(x), baseline, color, r.width + 1)
		return
	}
	// Captions draw rune by rune to space their letters; what passes the rect's end is left out.
	tracking := CAPTION_TRACKING * t.size_px
	pen := math.round(x)
	for ch, offset in shown {
		piece := shown[offset:offset + utf8.rune_size(ch)]
		advance := ui.text_width(t, piece)
		if pen + advance > r.x + r.width + 0.5 {break}
		_ = ui.draw_text(t, &a.list, piece, pen, baseline, color)
		pen += advance + tracking
	}
}

// How wide one line of `s` is in `kind`, in pixels.
text_width :: proc(a: ^App, s: string, kind: Text_Kind) -> f32 {
	t := &a.ui.styles[kind]
	shown := ui.clip_bytes(s, ui.CLIP_BYTES)
	if kind != .Caption {return ui.text_width(t, shown)}
	upper := strings.to_upper(shown, context.temp_allocator)
	return ui.text_width(t, upper) + CAPTION_TRACKING * t.size_px * f32(max(0, utf8.rune_count(upper) - 1))
}

// Draws `s` wrapped at spaces to the width of `r`, from its top, and returns the height the lines take.
text_wrap :: proc(a: ^App, r: Rect, s: string, kind: Text_Kind, color: [4]f32) -> f32 {
	return text_lines(a, r, s, kind, color, true)
}

// The height `s` takes wrapped to `width` pixels, without drawing it.
text_wrap_height :: proc(a: ^App, width: f32, s: string, kind: Text_Kind) -> f32 {
	return text_lines(a, {0, 0, width, 0}, s, kind, {}, false)
}

@(private = "file")
text_lines :: proc(a: ^App, r: Rect, s: string, kind: Text_Kind, color: [4]f32, draw: bool) -> f32 {
	if s == "" || r.width <= 0 {return 0}
	t := &a.ui.styles[kind]
	lines := ui.Wrap_Lines {
		text  = t,
		s     = s,
		width = r.width,
	}
	y := r.y
	for {
		start, end, ok := ui.wrap_next(&lines)
		if !ok {break}
		// The line fits by wrap's own measure; the extra pixel keeps a sub-pixel difference from eliding it.
		if draw {_ = ui.draw_text(t, &a.list, s[start:end], r.x, y + t.ascent, color, r.width + 1)}
		y += t.line_height
	}
	return y - r.y
}

// What the input did to a control this frame. `pressed`, `double_clicked` fire on the Left press;
// `clicked` and `right_clicked` on the release over the control that took the press; `dragging` holds from
// the Left press until its release, wherever the pointer goes; `press_pos` is where the Left press landed.
Interaction :: struct {
	hovered, pressed, clicked, right_clicked, released, dragging, double_clicked: bool,
	press_pos, pos:                                                               [2]f32,
}

// One mouse button press or release, queued by the event pass for the next build.
@(private = "file")
Ui_Button :: struct {
	button:    input.Mouse_Button,
	pressed:   bool,
	pos:       [2]f32,
	time_ns:   i64,
	modifiers: input.Modifiers,
	taken:     bool,
}

// One key press queued for the next build, with the span of `key_text` holding what it types. The Windows
// platform delivers typing on the key press itself; text events carry only text no key press made (an IME).
@(private = "file")
Ui_Key :: struct {
	event: input.Key_Event,
	text:  [2]int,
	taken: bool,
}

// A control's rect as registered in a frame, for the next frame's stacking.
@(private = "file")
Ui_Region :: struct {
	id:   Id,
	rect: Rect,
}

@(private = "file")
Ui_Motion :: struct {
	motion: ui.Control_Motion,
	build:  u64,
}

// The tooltip: the control the pointer rests on, since when, and its text.
Ui_Tooltip :: struct {
	id:         Id,
	since:      time.Tick,
	text:       [TOOLTIP_BYTES]u8,
	length:     int,
	// The control this frame offered a tooltip for, and its text.
	offered:    Id,
	next:       [TOOLTIP_BYTES]u8,
	next_len:   int,
	// A press hides the tooltip of the control it landed on until the pointer moves to another.
	suppressed: Id,
	// Whether the last frame drawn showed it, so the loop draws once more when its delay ends.
	shown:      bool,
}

// The widget layer's state: the input gathered since the last frame, the pointer's owners and the focus.
Ui :: struct {
	// The pointer in window pixels, the modifiers held, and the buttons held, pressed and released since the
	// last frame. Views may read these without consuming anything.
	pointer:        [2]f32,
	pointer_inside: bool,
	modifiers:      input.Modifiers,
	mouse_down:     input.Mouse_Buttons,
	mouse_pressed:  input.Mouse_Buttons,
	mouse_released: input.Mouse_Buttons,
	buttons:        [dynamic]Ui_Button,
	keys:           [dynamic]Ui_Key,
	// The keys held down now, from their press until their release (key_held).
	keys_down:      [input.Key]bool,
	typed:          strings.Builder,
	// The text of this frame's key presses; each Ui_Key holds its span. The platform's own text lasts only
	// until its next poll, which may come before the frame.
	key_text:       strings.Builder,
	wheel:          [2]f32,
	wheel_pos:      [2]f32,
	wheel_shift:    bool,
	wheel_taken:    bool,
	regions:        [dynamic]Ui_Region,
	regions_prev:   [dynamic]Ui_Region,
	// The control each button's press went to, until its release.
	active:         [input.Mouse_Button]Id,
	press_at:       [input.Mouse_Button]Ui_Button,
	last_click:     Ui_Button,
	last_click_id:  Id,
	focus:          Id,
	focus_seen:     bool,
	blink:          host.Blink,
	// True while the modal surfaces build: only they take input while one is open.
	in_modal:       bool,
	// True on the second build of a frame after an atlas reset: the first build already acted on the input.
	replay:         bool,
	attempt:        int,
	clips:          [16]Rect,
	clip_scopes:    [16]render.Clip_Scope,
	clip_depth:     int,
	cursor:         platform.Cursor_Shape,
	styles:         [Text_Kind]ui.Text,
	motions:        map[Id]Ui_Motion,
	frame:          ui.Frame_Time,
	now:            time.Tick,
	animations:     bool,
	animating:      bool,
	build:          u64,
	tooltip:        Ui_Tooltip,
}

ui_init :: proc(a: ^App) {
	u := &a.ui
	u.buttons = make([dynamic]Ui_Button)
	u.keys = make([dynamic]Ui_Key)
	u.regions = make([dynamic]Ui_Region)
	u.regions_prev = make([dynamic]Ui_Region)
	u.motions = make(map[Id]Ui_Motion)
	strings.builder_init(&u.typed)
	strings.builder_init(&u.key_text)
	u.pointer = {-1, -1}
	ui_styles_rebuild(a)
}

ui_destroy :: proc(a: ^App) {
	u := &a.ui
	delete(u.buttons)
	delete(u.keys)
	delete(u.regions)
	delete(u.regions_prev)
	delete(u.motions)
	strings.builder_destroy(&u.typed)
	strings.builder_destroy(&u.key_text)
}

// Gathers one platform event's input for the next build.
ui_event :: proc(a: ^App, event: platform.Event) {
	u := &a.ui
	#partial switch e in event {
	case input.Mouse_Move_Event:
		u.pointer, u.pointer_inside = {f32(e.x), f32(e.y)}, true
		u.modifiers, u.mouse_down = e.modifiers, e.buttons
	case input.Mouse_Button_Event:
		u.pointer, u.pointer_inside, u.modifiers = {f32(e.x), f32(e.y)}, true, e.modifiers
		append(&u.buttons, Ui_Button{e.button, e.pressed, u.pointer, e.time_ns, e.modifiers, false})
		if e.pressed {
			u.mouse_down += {e.button}
			u.mouse_pressed += {e.button}
		} else {
			u.mouse_down -= {e.button}
			u.mouse_released += {e.button}
		}
	case input.Mouse_Wheel_Event:
		u.wheel += {e.delta_x, e.delta_y}
		u.wheel_pos, u.wheel_shift, u.modifiers = {f32(e.x), f32(e.y)}, .Shift in e.modifiers, e.modifiers
	case input.Key_Event:
		u.modifiers = e.modifiers
		u.keys_down[e.key] = e.pressed
		if !e.pressed {break}
		key := e
		key.text = ""
		from := strings.builder_len(u.key_text)
		strings.write_string(&u.key_text, e.text)
		append(&u.keys, Ui_Key{event = key, text = {from, strings.builder_len(u.key_text)}})
		host.blink_reset(&u.blink, host.clock_now(&a.clock))
	case input.Text_Event:
		strings.write_string(&u.typed, e.text)
	case platform.Mouse_Leave_Event:
		u.pointer_inside = false
	case platform.Capture_Lost_Event:
		u.active = {}
		u.mouse_down = {}
	case platform.Focus_Event:
		if !e.focused {
			u.active = {}
			u.mouse_down = {}
			u.keys_down = {}
		}
	}
}

// Starts a frame's input pass: the regions the last build registered become the stacking order.
ui_frame_begin :: proc(a: ^App, frame: ui.Frame_Time, now: time.Tick) {
	u := &a.ui
	u.regions, u.regions_prev = u.regions_prev, u.regions
	clear(&u.regions)
	u.build += 1
	u.attempt = 0
	u.frame, u.now = frame, now
	u.animations = platform.client_animations_enabled()
	u.animating = false
	// Input taken before the build (the shortcuts) is live and outside any modal surface.
	u.replay, u.in_modal = false, false
	u.clip_depth = 0
	u.clips[0] = {0, 0, f32(a.width), f32(a.height)}
	u.tooltip.shown = tooltip_due(a)
}

// Starts one build of the frame's draw list. A second build after an atlas reset redraws without acting on
// the input again.
ui_build_begin :: proc(a: ^App) {
	u := &a.ui
	u.attempt += 1
	u.replay = u.attempt > 1
	clear(&u.regions)
	u.clip_depth = 0
	u.clips[0] = {0, 0, f32(a.width), f32(a.height)}
	u.in_modal = false
	u.focus_seen = false
	u.cursor = .Arrow
	u.tooltip.offered = 0
}

// Ends a frame: releases nobody took still end their presses, the input is spent, the focus leaves a field
// that was not drawn, and the tooltip, cursor and caret follow what the frame showed.
ui_frame_end :: proc(a: ^App) {
	u := &a.ui
	for b in u.buttons {
		if !b.pressed {u.active[b.button] = 0}
	}
	if u.mouse_pressed != {} {u.tooltip.suppressed = u.tooltip.offered}
	clear(&u.buttons)
	clear(&u.keys)
	strings.builder_reset(&u.typed)
	strings.builder_reset(&u.key_text)
	u.wheel, u.wheel_taken = {}, false
	u.mouse_pressed, u.mouse_released = {}, {}
	if u.focus != 0 && !u.focus_seen {u.focus = 0}
	tooltip_commit(a)
	if u.pointer_inside || u.active[.Left] != 0 || u.active[.Right] != 0 {
		_ = platform.window_set_cursor(&a.desktop, a.window, u.cursor)
	}
	host.blink_observe(&u.blink, u.focus != 0, CARET_BLINK, u.now)
	stale := make([dynamic]Id, context.temp_allocator)
	for id, m in u.motions {
		if m.build != u.build {append(&stale, id)}
	}
	for id in stale {delete_key(&u.motions, id)}
}

// The earliest moment the widget layer needs a frame without input: a tooltip due or the caret's flip.
ui_deadline :: proc(a: ^App) -> (deadline: time.Tick, found: bool) {
	tip := &a.ui.tooltip
	if tip.id != 0 && tip.length > 0 && !tooltip_due(a) {
		deadline, found = host.earliest(deadline, found, time.tick_add(tip.since, TOOLTIP_DELAY))
	}
	if t, ok := host.blink_deadline(a.ui.blink); ok {deadline, found = host.earliest(deadline, found, t)}
	return
}

// Advances the widget layer's timers; true when something they show changed.
ui_tick :: proc(a: ^App, now: time.Tick) -> bool {
	u := &a.ui
	u.now = now
	changed := host.blink_tick(&u.blink, now)
	if tooltip_due(a) != u.tooltip.shown {changed = true}
	return changed
}

// Whether a control eases its hover or press, so the loop keeps drawing.
ui_animating :: proc(a: ^App) -> bool {
	return a.ui.animating
}

// Controls under an open modal take no input; the modal surfaces build with in_modal set.
@(private = "file")
ui_blocked :: proc(a: ^App) -> bool {
	return !a.ui.in_modal && modal_open(a)
}

@(private = "file")
ui_clip :: proc(a: ^App, r: Rect) -> Rect {
	return rect_intersect(r, a.ui.clips[a.ui.clip_depth])
}

// Whether the point `p` reaches control `id`, whose visible rect is `r`: the control the last frame put on
// top there, or any control there when the last frame had none at that point.
@(private = "file")
ui_owns :: proc(a: ^App, id: Id, r: Rect, p: [2]f32) -> bool {
	if !rect_contains(r, p) {return false}
	#reverse for region in a.ui.regions_prev {
		if rect_contains(region.rect, p) {return region.id == id}
	}
	return true
}

// Registers control `id` at `r` and reports what the input did to it. A Left or Right press on it captures
// that button: the release comes back to it wherever the pointer is. `cursor` shows while it is hovered
// or held.
interact :: proc(a: ^App, id: Id, r: Rect, cursor: platform.Cursor_Shape = .Arrow) -> Interaction {
	u := &a.ui
	result := Interaction {
		pos = u.pointer,
	}
	if ui_blocked(a) {return result}
	clip := ui_clip(a, r)
	append(&u.regions, Ui_Region{id, clip})
	if !u.replay {
		for &b in u.buttons {
			if b.taken || (b.button != .Left && b.button != .Right) {continue}
			if b.pressed {
				if u.active[b.button] != 0 || !ui_owns(a, id, clip, b.pos) {continue}
				b.taken = true
				u.active[b.button] = id
				u.press_at[b.button] = b
				if b.button != .Left {continue}
				result.pressed = true
				last := u.last_click
				near := abs(b.pos.x - last.pos.x) <= ui.DOUBLE_CLICK_DISTANCE * a.scale &&
					abs(b.pos.y - last.pos.y) <= ui.DOUBLE_CLICK_DISTANCE * a.scale
				if u.last_click_id == id && b.time_ns - last.time_ns <= ui.DOUBLE_CLICK_NS && near {
					result.double_clicked = true
					u.last_click_id = 0
				} else {
					u.last_click, u.last_click_id = b, id
				}
			} else if u.active[b.button] == id {
				b.taken = true
				u.active[b.button] = 0
				inside := rect_contains(clip, b.pos)
				if b.button == .Left {
					result.released, result.clicked = true, inside
				} else {
					result.right_clicked = inside
				}
			}
		}
	}
	held := u.active[.Left] == id
	result.dragging = held && .Left in u.mouse_down
	if held || result.released {result.press_pos = u.press_at[.Left].pos}
	available := u.active[.Left] == 0 || held
	result.hovered = available && u.pointer_inside && ui_owns(a, id, clip, u.pointer)
	if result.hovered || held {u.cursor = cursor}
	return result
}

// Takes the wheel turned since the last frame when the pointer was over `r`, in notches (positive = away
// from the user). Shift turns a vertical wheel into a horizontal one. Only the first taker gets it.
wheel_take :: proc(a: ^App, r: Rect) -> (notches_y, notches_x: f32) {
	u := &a.ui
	if u.replay || u.wheel_taken || (u.wheel.x == 0 && u.wheel.y == 0) || ui_blocked(a) {return}
	if !rect_contains(ui_clip(a, r), u.wheel_pos) {return}
	u.wheel_taken = true
	notches_x, notches_y = u.wheel.x, u.wheel.y
	if u.wheel_shift && notches_x == 0 {notches_x, notches_y = notches_y, 0}
	return
}

// The control's eased hover and press, for the raised-hover look.
@(private = "file")
ui_motion :: proc(a: ^App, id: Id, hover, press: bool) -> (h, p: f32) {
	u := &a.ui
	m, found := &u.motions[id]
	if !found {
		u.motions[id] = {}
		m = &u.motions[id]
	}
	if m.build != u.build {
		_ = ui.control_update(&m.motion, hover, press, u.animations, u.frame)
		m.build = u.build
	}
	if ui.control_active(m.motion) {u.animating = true}
	return m.motion.hover.value, m.motion.press.value
}

// How a button looks and what its action weighs: Hero is the one most important action on screen.
Button_Kind :: enum {
	Normal,
	Primary,
	Hero,
	Danger,
	Ghost,
	Chip,
	Tab,
	Segment,
}

// Inner padding of a button's content, in DIPs, and the glyph beside a label.
@(private = "file")
BUTTON_PADDING :: 10
@(private = "file")
CHIP_PADDING :: 8
@(private = "file")
BUTTON_GLYPH :: 14
@(private = "file")
BUTTON_GAP :: 6
@(private = "file")
FILLED_HOVER_ALPHA :: f32(0.14)

@(private = "file")
button_text_kind :: proc(kind: Button_Kind) -> Text_Kind {
	#partial switch kind {
	case .Primary, .Hero, .Danger:
		return .Strong
	case .Chip:
		return .Small
	}
	return .Body
}

// Steps a UI slide motion (0..1) toward `target` over 160 ms, keeping the loop animating while it moves.
slide_step :: proc(a: ^App, m: ^ui.Motion, target: f32) -> f32 {
	ui.motion_target(m, target, 160 * time.Millisecond, .Decelerate, a.ui.animations)
	_ = ui.motion_update(m, a.ui.frame)
	if ui.motion_active(m^) {a.ui.animating = true}
	return m.value
}

// Draws a pill-shaped 2-option segmented button group whose accent pill smoothly slides between options.
segment_pair :: proc(
	a: ^App,
	group: Rect,
	left_r, right_r: Rect,
	slide: ^ui.Motion,
	selected_right: bool,
	left_id, right_id: Id,
	left_label, right_label: string,
	bordered := false,
	live := true,
) -> (
	clicked_left, clicked_right: bool,
) {
	pal := palette(a)
	track := pal.window if glass_is_opaque(a) else GLASS_TRACK
	fill(a, group, track, ui.pill_radius(group))
	if bordered {stroke(a, group, pal.border, ui.pill_radius(group), 1)}

	hit_l := interact(a, left_id, left_r, .Hand)
	hit_r := interact(a, right_id, right_r, .Hand)
	clicked_left = hit_l.clicked && live
	clicked_right = hit_r.clicked && live

	t := slide_step(a, slide, 1 if selected_right else 0)
	indicator := Rect {
		math.lerp(left_r.x, right_r.x, t),
		left_r.y,
		math.lerp(left_r.width, right_r.width, t),
		left_r.height,
	}
	if hit_l.hovered && selected_right && live {
		fill(a, left_r, rail_alpha(pal.text, GLASS_CARD_ALPHA), ui.pill_radius(left_r))
	}
	if hit_r.hovered && !selected_right && live {
		fill(a, right_r, rail_alpha(pal.text, GLASS_CARD_ALPHA), ui.pill_radius(right_r))
	}
	fill(a, indicator, pal.accent, ui.pill_radius(indicator))

	ink_l := pal.accent_text if !selected_right else (pal.text if hit_l.hovered else pal.muted)
	ink_r := pal.accent_text if selected_right else (pal.text if hit_r.hovered else pal.muted)
	text(a, left_r, left_label, .Strong if !selected_right else .Body, ink_l, .Center)
	text(a, right_r, right_label, .Strong if selected_right else .Body, ink_r, .Center)
	return
}

// The width a button needs to show `label` and `glyph` whole.
button_width :: proc(a: ^App, label: string, glyph: Glyph = .None, kind: Button_Kind = .Normal) -> f32 {
	padding := f32(kind == .Chip ? CHIP_PADDING : BUTTON_PADDING)
	w := 2 * padding * a.scale
	if glyph != .None {
		w += (label == "" ? ui.ICON_BUTTON : BUTTON_GLYPH) * a.scale
		if label != "" {w += BUTTON_GAP * a.scale}
	}
	if label != "" {w += text_width(a, label, button_text_kind(kind))}
	return math.ceil(w)
}

// A button; true when it was clicked. A disabled button shows faded, keeps its tooltip and never fires.
button :: proc(
	a: ^App,
	id: Id,
	r: Rect,
	label: string,
	kind: Button_Kind = .Normal,
	glyph: Glyph = .None,
	enabled := true,
	selected := false,
	tooltip := "",
) -> bool {
	clicked, face, ink := button_face(a, id, r, kind, enabled, selected, tooltip)
	button_content(a, face, label, glyph, button_text_kind(kind), ink)
	return clicked
}

// A button's surface without content, for a caller that draws its own in `face` with `ink`; `clicked` as
// button reports it.
button_face :: proc(
	a: ^App,
	id: Id,
	r: Rect,
	kind: Button_Kind = .Normal,
	enabled := true,
	selected := false,
	tooltip := "",
) -> (
	clicked: bool,
	face: Rect,
	ink: [4]f32,
) {
	it := interact(a, id, r)
	h, p := ui_motion(a, id, enabled && (it.hovered || it.dragging), enabled && it.dragging && it.hovered)
	if tooltip != "" && it.hovered {tooltip_offer(a, id, tooltip)}
	face, ink = button_surface(a, r, kind, h, p, enabled, selected)
	return enabled && it.clicked, face, ink
}

// A button showing only `glyph`, with its tooltip.
icon_button :: proc(
	a: ^App,
	id: Id,
	r: Rect,
	glyph: Glyph,
	tooltip: string,
	enabled := true,
	kind: Button_Kind = .Ghost,
	selected := false,
) -> bool {
	return button(a, id, r, "", kind, glyph, enabled, selected, tooltip)
}

// Draws a button's surface for its kind and returns where the content goes and its ink.
@(private = "file")
button_surface :: proc(
	a: ^App,
	r: Rect,
	kind: Button_Kind,
	h, p: f32,
	enabled, selected: bool,
) -> (
	face: Rect,
	ink: [4]f32,
) {
	t := a.theme
	pointer := a.ui.pointer
	switch kind {
	case .Normal, .Ghost:
		pill_r := ui.pill_radius(r)
		b := ui.Button {
			rect     = r,
			hover    = h,
			press    = p,
			radius   = pill_r / a.scale,
			selected = selected,
			disabled = !enabled,
		}
		face, ink, _ = ui.button_draw(&a.list, t, b, a.scale, pointer)
		if kind == .Normal {stroke(a, face, t.border, ui.pill_radius(face), 1)}
	case .Primary, .Hero, .Danger:
		color := kind == .Danger ? t.error : t.accent
		face, ink = button_filled(a, r, color, kind == .Hero, h, p, enabled)
	case .Chip:
		b := ui.Button {
			rect     = r,
			hover    = h,
			press    = p,
			radius   = ui.pill_radius(r) / a.scale,
			surface  = .Flat,
			selected = selected,
			disabled = !enabled,
		}
		face, ink, _ = ui.button_draw(&a.list, t, b, a.scale, pointer)
		stroke(a, face, selected ? t.accent : t.border, ui.pill_radius(face), 1)
		if selected && enabled {ink = t.text}
	case .Tab:
		b := ui.Button {
			rect     = r,
			hover    = h,
			press    = p,
			radius   = ui.RADIUS_CONTROL,
			surface  = .Flat,
			disabled = !enabled,
		}
		face, ink, _ = ui.button_draw(&a.list, t, b, a.scale, pointer)
		if selected {
			if enabled {ink = t.text}
			thickness := dp(a, 2)
			line_h(a, r.x, r.x + r.width, r.y + r.height - thickness, t.accent, thickness)
		}
	case .Segment:
		pill_r := ui.pill_radius(r)
		if selected {
			face = r
			fill(a, r, t.accent, pill_r)
			ink = t.accent_text
			if !enabled {ink.a *= ui.DISABLED_ALPHA}
		} else {
			b := ui.Button {
				rect     = r,
				hover    = h,
				press    = p,
				radius   = pill_r / a.scale,
				surface  = .Flat,
				disabled = !enabled,
			}
			face, ink, _ = ui.button_draw(&a.list, t, b, a.scale, pointer)
		}
	}
	return
}

// A button filled with `color`, lifted on hover as the Cosmos primary button; a Hero also glows.
@(private = "file")
button_filled :: proc(
	a: ^App,
	r: Rect,
	color: [4]f32,
	hero: bool,
	hover, press: f32,
	enabled: bool,
) -> (
	face: Rect,
	ink: [4]f32,
) {
	t := a.theme
	radius := ui.pill_radius(r)
	fill_color := color
	ink = t.accent_text
	if !enabled {
		fill_color.a *= ui.DISABLED_ALPHA
		ink.a *= ui.DISABLED_ALPHA
		fill(a, r, fill_color, radius)
		return r, ink
	}
	face = r
	face.y -= ui.hover_lift_at(t, hover, a.scale)
	if hero {
		halo := color
		halo.a *= 0.35 + 0.25 * hover
		glow(a, face, halo, radius, dp(a, 6))
	}
	if hover > 0 {_ = ui.hover_shadow_draw(&a.list, t, face, radius, hover, a.scale)}
	fill(a, face, fill_color, radius)
	lighten := ink
	lighten.a *= FILLED_HOVER_ALPHA * hover
	fill(a, face, lighten, radius)
	dim := t.pressed
	dim.a *= press
	fill(a, face, dim, radius)
	if hover > 0 {_ = ui.hover_rim_draw(&a.list, t, face, radius, hover, a.scale, a.ui.pointer, false)}
	return face, ink
}

// Centres a glyph and a label in `face`, eliding the label when the face is too narrow.
@(private = "file")
button_content :: proc(a: ^App, face: Rect, label: string, glyph: Glyph, kind: Text_Kind, ink: [4]f32) {
	if label == "" {
		// An icon button centres its glyph on the face itself, whatever the face's padding would leave.
		if glyph == .None {return}
		size := min(ui.ICON_BUTTON * a.scale, face.width, face.height)
		glyph_draw(a, glyph, {face.x + (face.width - size) / 2, face.y + (face.height - size) / 2, size, size}, ink)
		return
	}
	glyph_size := BUTTON_GLYPH * a.scale
	inset := min(dp(a, CHIP_PADDING), face.width / 4)
	room := max(0, face.width - 2 * inset)
	total: f32
	if glyph != .None {total += glyph_size}
	label_width: f32
	if label != "" {
		label_width = text_width(a, label, kind)
		if glyph != .None {total += BUTTON_GAP * a.scale}
		total += label_width
	}
	x := face.x + inset + max(0, (room - total) / 2)
	if glyph != .None {
		glyph_draw(a, glyph, {math.round(x), face.y, glyph_size, face.height}, ink)
		x += glyph_size + BUTTON_GAP * a.scale
	}
	if label != "" {
		text(a, {math.round(x), face.y, max(0, face.x + face.width - inset - x), face.height}, label, kind, ink)
	}
}

// The status dot of a pill.
Dot :: enum {
	None,
	Ok,
	Warning,
	Danger,
	Muted,
}

@(private = "file")
PILL_DOT :: 6
@(private = "file")
PILL_GLYPH :: 12

@(private = "file")
dot_color :: proc(a: ^App, dot: Dot) -> [4]f32 {
	switch dot {
	case .None:
	case .Ok:
		return a.colors.success
	case .Warning:
		return a.colors.warning
	case .Danger:
		return a.colors.danger
	case .Muted:
		return a.colors.faint
	}
	return {}
}

// The width a pill needs for its dot, glyph and label.
pill_width :: proc(a: ^App, label: string, dot: Dot = .None, glyph: Glyph = .None) -> f32 {
	w := 2 * BUTTON_PADDING * a.scale + text_width(a, label, .Small)
	if dot != .None {w += (PILL_DOT + BUTTON_GAP) * a.scale}
	if glyph != .None {w += (PILL_GLYPH + BUTTON_GAP) * a.scale}
	return math.ceil(w)
}

// An inert status pill: a rounded capsule with an optional status dot or glyph and a label.
pill :: proc(a: ^App, r: Rect, label: string, dot: Dot = .None, tooltip := "", glyph: Glyph = .None) {
	if tooltip != "" {tooltip_set(a, id_of("pill", int(r.x) * 65536 + int(r.y)), r, tooltip)}
	bg := a.colors.surface_raised if glass_is_opaque(a) else rail_alpha(a.colors.text, GLASS_CARD_ALPHA)
	fill(a, r, bg, ui.pill_radius(r))
	stroke(a, r, a.colors.border, ui.pill_radius(r), 1)
	x := r.x + BUTTON_PADDING * a.scale
	if dot != .None {
		size := PILL_DOT * a.scale
		mark := Rect{math.round(x), math.round(r.y + (r.height - size) / 2), size, size}
		fill(a, mark, dot_color(a, dot), ui.pill_radius(mark))
		x += size + BUTTON_GAP * a.scale
	}
	if glyph != .None {
		size := PILL_GLYPH * a.scale
		glyph_draw(a, glyph, {math.round(x), r.y, size, r.height}, a.colors.muted)
		x += size + BUTTON_GAP * a.scale
	}
	right := r.x + r.width - BUTTON_PADDING * a.scale
	text(a, {math.round(x), r.y, max(0, right - x), r.height}, label, .Small, a.colors.text)
}

// A checkbox with its label; true when the click changed `value`.
checkbox :: proc(a: ^App, id: Id, r: Rect, label: string, value: ^bool) -> bool {
	it := interact(a, id, r)
	box := ui.checkbox_rect(r.x, r.y, r.height, a.scale)
	if it.hovered {glow(a, box, a.theme.hover, ui.RADIUS_CONTROL * a.scale, dp(a, 2))}
	ui.checkbox_draw(&a.list, box, value^, a.theme, a.scale)
	x := box.x + box.width + ui.SPACE_2 * a.scale
	text(a, {x, r.y, max(0, r.x + r.width - x), r.height}, label, .Body, a.colors.text)
	if !it.clicked {return false}
	value^ = !value^
	return true
}

// A horizontal slider from `lo` to `hi` in steps of `step` (0 for continuous); true when a drag changed
// `value`. Pressing anywhere on it jumps the thumb there.
slider :: proc(a: ^App, id: Id, r: Rect, value: ^f64, lo, hi, step: f64) -> bool {
	it := interact(a, id, r, .Hand)
	thumb := ui.SLIDER_THUMB * a.scale
	left := r.x + thumb / 2
	span := max(1, r.width - thumb)
	changed := false
	if it.dragging && hi > lo {
		t := f64(clamp((it.pos.x - left) / span, 0, 1))
		next := lo + t * (hi - lo)
		if step > 0 {next = lo + math.round((next - lo) / step) * step}
		next = clamp(next, lo, hi)
		if next != value^ {
			value^ = next
			changed = true
		}
	}
	share := hi > lo ? f32(clamp((value^ - lo) / (hi - lo), 0, 1)) : 0
	groove_height := dp(a, 4)
	groove := Rect{left, math.round(r.y + (r.height - groove_height) / 2), span, groove_height}
	fill(a, groove, a.colors.border, ui.pill_radius(groove))
	done := Rect{groove.x, groove.y, span * share, groove.height}
	fill(a, done, a.colors.accent, ui.pill_radius(groove))
	centre := [2]f32{left + span * share, r.y + r.height / 2}
	knob := Rect{math.round(centre.x - thumb / 2), math.round(centre.y - thumb / 2), thumb, thumb}
	h, _ := ui_motion(a, id, it.hovered || it.dragging, it.dragging)
	if h > 0 {
		halo := a.colors.accent
		halo.a *= 0.3 * h
		glow(a, knob, halo, ui.pill_radius(knob), dp(a, 3))
	}
	fill(a, knob, a.colors.text, ui.pill_radius(knob))
	stroke(a, knob, a.colors.border, ui.pill_radius(knob), 1)
	return changed
}

// One line of editable text.
Field :: struct {
	edit: ui.Text_Field,
}

// Replaces the field's text; the caret goes to its end.
field_set :: proc(f: ^Field, s: string) {
	_ = ui.field_set(&f.edit, s)
}

// The field's text, borrowed until its next edit.
field_text :: proc(f: ^Field) -> string {
	return ui.field_string(&f.edit)
}

field_destroy :: proc(f: ^Field) {
	delete(f.edit.bytes)
	f^ = {}
}

// The mark that stands for each character of a password.
@(private = "file")
PASSWORD_MARK :: "•"

// A one-line text field. A click focuses it and places the caret (a double click selects a word, a triple
// click the whole text); typing and pasting edit it; Enter submits; Escape or a click elsewhere blurs it.
// `password` shows marks instead of the text; `digits_only` keeps only the digits of what is typed or pasted.
text_field :: proc(
	a: ^App,
	id: Id,
	r: Rect,
	f: ^Field,
	placeholder: string,
	password := false,
	digits_only := false,
) -> (
	changed, submitted: bool,
) {
	u := &a.ui
	it := interact(a, id, r, .Text)
	masked: ui.Text_Field
	box := ui.field_box_standard(&f.edit, &a.text, r, a.scale)
	if password {
		masked = field_masked(&f.edit)
		box.field = &masked
	}
	if it.pressed {
		u.focus = id
		press := u.press_at[.Left]
		at := field_hit(box, f, password, press.pos.x)
		_ = ui.field_press(&f.edit, at, press.pos.x, .Shift in press.modifiers, press.time_ns)
		host.blink_reset(&u.blink, u.now)
	} else if it.dragging && f.edit.dragging {
		_ = ui.field_pointer(&f.edit, field_hit(box, f, password, it.pos.x), false, true)
	}
	if it.released {_ = ui.field_release(&f.edit)}
	focused := u.focus == id
	if focused && !u.replay && !ui_blocked(a) {
		for b in u.buttons {
			if b.pressed && !rect_contains(r, b.pos) {
				u.focus = 0
				focused = false
				break
			}
		}
	}
	if focused && !u.replay && !ui_blocked(a) {
		changed, submitted = field_keys(a, f, password, digits_only)
		focused = u.focus == id
	}
	if focused {u.focus_seen = true}
	if password {
		masked = field_masked(&f.edit)
		box.field = &masked
	}
	ui.box_draw(&a.list, r, a.theme, focused, a.scale)
	t := a.theme
	if !host.blink_visible(u.blink) {t.caret.a = 0}
	_ = ui.field_box_draw(box, &a.list, t, ui.field_box_baseline(box), focused, placeholder)
	if password {f.edit.caret = masked.caret}
	return
}

// Applies the frame's keys and typing to the focused field.
@(private = "file")
field_keys :: proc(a: ^App, f: ^Field, password, digits_only: bool) -> (changed, submitted: bool) {
	u := &a.ui
	for &k in u.keys {
		if k.taken {continue}
		e := k.event
		e.text = string(u.key_text.buf[k.text[0]:k.text[1]])
		control := .Control in e.modifiers && .Alt not_in e.modifiers
		k.taken = true
		switch {
		case e.key == .Enter || e.key == .Numpad_Enter:
			submitted = true
		case e.key == .Escape:
			u.focus = 0
			return
		case e.key == .Tab:
			k.taken = false
		case control && (e.key == .C || e.key == .X):
			if password {break}
			selected := ui.field_selected_text(&f.edit)
			if selected == "" {break}
			_ = platform.clipboard_set_text(&a.desktop, selected)
			if e.key == .X && ui.field_text(&f.edit, "") == .Edited {changed = true}
		case control && e.key == .V:
			pasted, ok := platform.clipboard_get_text(&a.desktop, context.temp_allocator)
			if !ok {break}
			if ui.field_text(&f.edit, field_filter(pasted, digits_only)) == .Edited {changed = true}
		case:
			if ui.field_key(&f.edit, e) == .Edited {changed = true}
		}
	}
	typed := strings.to_string(u.typed)
	if typed != "" {
		if ui.field_text(&f.edit, field_filter(typed, digits_only)) == .Edited {changed = true}
		strings.builder_reset(&u.typed)
	}
	if changed {host.blink_reset(&u.blink, u.now)}
	return
}

// What of `s` a field takes: one line, and only digits when `digits_only`. Temporary.
@(private = "file")
field_filter :: proc(s: string, digits_only: bool) -> string {
	b := strings.builder_make(context.temp_allocator)
	for ch in s {
		if ch == '\r' || ch == '\n' {continue}
		if digits_only && (ch < '0' || ch > '9') {continue}
		strings.write_rune(&b, ch)
	}
	return strings.to_string(b)
}

// A temporary copy of `f` showing one mark per character, with the caret and selection where they are.
@(private = "file")
field_masked :: proc(f: ^ui.Text_Field) -> ui.Text_Field {
	value := ui.field_string(f)
	mark := len(PASSWORD_MARK)
	masked := f^
	masked.bytes = make([dynamic]u8, 0, utf8.rune_count(value) * mark, context.temp_allocator)
	for _ in value {append(&masked.bytes, PASSWORD_MARK)}
	masked.atoms = nil
	masked.cursor = utf8.rune_count(value[:f.cursor]) * mark
	masked.anchor = utf8.rune_count(value[:f.anchor]) * mark
	masked.word_from = utf8.rune_count(value[:f.word_from]) * mark
	masked.word_to = utf8.rune_count(value[:f.word_to]) * mark
	return masked
}

// The caret offset into the field's own text nearest to the pointer column `x`.
@(private = "file")
field_hit :: proc(box: ui.Field_Box, f: ^Field, password: bool, x: f32) -> int {
	at := ui.field_box_offset(box, x)
	if !password {return at}
	runes := at / len(PASSWORD_MARK)
	value := ui.field_string(&f.edit)
	for _, offset in value {
		if runes == 0 {return offset}
		runes -= 1
	}
	return len(value)
}

// Blurs the focused field.
focus_clear :: proc(a: ^App) {
	a.ui.focus = 0
}

// Whether a text field has the keyboard, so shortcuts stay out of its way.
text_focused :: proc(a: ^App) -> bool {
	return a.ui.focus != 0
}

// A scrolling list's position: `offset` pixels scrolled down a list `content` pixels tall. A list
// `pinned_bottom` follows its end as it grows until the user scrolls away from the end.
Scroll :: struct {
	offset, content: f32,
	pinned_bottom:   bool,
	drag:            ui.Scroll_Drag,
}

// Starts a scrolling list in `r`: what is drawn until scroll_end is clipped to `r`. Returns the y where the
// content starts.
scroll_begin :: proc(a: ^App, id: Id, s: ^Scroll, r: Rect) -> (origin_y: f32) {
	room := max(0, s.content - r.height)
	if s.pinned_bottom {s.offset = room}
	s.offset = clamp(s.offset, 0, room)
	layer_push(a, r)
	return math.round(r.y - s.offset)
}

// Ends the list scroll_begin started: the wheel over it scrolls it unless `wheel` is false (a popup over the
// list has it), and a thin scrollbar shows along its right edge while the content is taller than `r`.
scroll_end :: proc(a: ^App, id: Id, s: ^Scroll, r: Rect, content_height: f32, wheel := true) {
	layer_pop(a)
	s.content = content_height
	room := max(0, content_height - r.height)
	moved := false
	notches: f32
	if wheel {notches, _ = wheel_take(a, r)}
	if notches != 0 {
		s.offset -= notches * SCROLL_NOTCH_DIPS * a.scale
		moved = true
	}
	s.offset = clamp(s.offset, 0, room)
	if room > 0 {
		extent := ui.Scroll_Extent{int(content_height), int(r.height), int(s.offset)}
		bar, _ := ui.scrollbar_layout(r, extent, .Hovered, a.scale)
		it := interact(a, Id(u64(id) ~ 0x9e3779b97f4a7c15), bar.track)
		if it.pressed {
			s.offset = f32(ui.scrollbar_press(&s.drag, bar, it.press_pos.y))
			moved = true
		} else if it.dragging && s.drag.active {
			s.offset = f32(ui.scrollbar_drag(s.drag, bar, it.pos.y))
			moved = true
		}
		if !it.dragging {s.drag = {}}
		s.offset = clamp(s.offset, 0, room)
		state := ui.scrollbar_state(it.hovered, s.drag)
		extent.offset = int(s.offset)
		shown, visible := ui.scrollbar_layout(r, extent, state, a.scale)
		if visible {ui.scrollbar_draw(&a.list, a.theme, shown, state)}
	} else {
		s.drag = {}
	}
	if moved && s.pinned_bottom {s.pinned_bottom = s.offset >= room - 1}
}

// Takes a press of `key` with exactly `modifiers` held from this frame's keys. Keys belong to the focused
// text field while one has focus, and to the modal surfaces while one is open.
key_pressed :: proc(a: ^App, key: input.Key, modifiers: input.Modifiers = {}) -> bool {
	u := &a.ui
	if u.replay || ui_blocked(a) || text_focused(a) {return false}
	for &k in u.keys {
		if k.taken || k.event.key != key || k.event.modifiers & SHORTCUT_MODIFIERS != modifiers {continue}
		k.taken = true
		return true
	}
	return false
}

// Whether `key` is held down now, for shortcuts that act while held; false while a text field or a modal
// surface has the keys.
key_held :: proc(a: ^App, key: input.Key) -> bool {
	return a.ui.keys_down[key] && !ui_blocked(a) && !text_focused(a)
}

// Offers a tooltip for control `id` while the pointer rests on `r` and nothing registered later covers it.
// The text is copied.
tooltip_set :: proc(a: ^App, id: Id, r: Rect, label: string) {
	if label == "" || ui_blocked(a) {return}
	clip := ui_clip(a, r)
	append(&a.ui.regions, Ui_Region{id, clip})
	if !a.ui.pointer_inside || a.ui.active[.Left] != 0 || !ui_owns(a, id, clip, a.ui.pointer) {return}
	tooltip_offer(a, id, label)
}

@(private = "file")
tooltip_offer :: proc(a: ^App, id: Id, label: string) {
	tip := &a.ui.tooltip
	tip.offered = id
	tip.next_len = copy(tip.next[:], ui.tooltip_clip(label, TOOLTIP_BYTES))
}

// Settles which tooltip the next frame shows: a new control restarts the delay, the same one keeps it.
@(private = "file")
tooltip_commit :: proc(a: ^App) {
	tip := &a.ui.tooltip
	if tip.offered != tip.suppressed {tip.suppressed = 0}
	if tip.offered == 0 || tip.offered == tip.suppressed {
		tip.id, tip.length = 0, 0
		return
	}
	if tip.offered != tip.id {
		tip.id, tip.since = tip.offered, a.ui.now
	}
	tip.length = copy(tip.text[:], tip.next[:tip.next_len])
}

// Whether the tooltip has waited long enough to show.
tooltip_due :: proc(a: ^App) -> bool {
	tip := &a.ui.tooltip
	return tip.id != 0 && tip.length > 0 && time.tick_diff(tip.since, a.ui.now) >= TOOLTIP_DELAY
}

// The tooltip's text while it shows, borrowed from the widget layer.
tooltip_text :: proc(a: ^App) -> string {
	tip := &a.ui.tooltip
	return string(tip.text[:tip.length])
}
