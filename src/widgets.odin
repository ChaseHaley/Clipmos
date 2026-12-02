// The immediate-mode widget layer every view draws with. One frame calls the views' draw procs in order;
// each control draws itself and reports what the input gathered since the last frame did to it. Hit tests
// use this frame's rects, and which control is on top comes from the order the previous frame registered
// them in (the last registered is on top), so overlays drawn after content take the pointer from it.
package main

import "core:fmt"
import "core:math"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import "cosmos:font"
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
// The monospaced families timecodes prefer, in order.
@(private = "file")
MONO_FAMILIES :: [?]string{"Cascadia Mono", "Consolas", "Courier New"}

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

rect_inset :: proc(r: Rect, dx, dy: f32) -> Rect {
	return {r.x + dx, r.y + dy, max(0, r.width - 2 * dx), max(0, r.height - 2 * dy)}
}

cut_left :: proc(r: ^Rect, w: f32) -> Rect {
	cut := clamp(w, 0, r.width)
	taken := Rect{r.x, r.y, cut, r.height}
	r.x += cut
	r.width -= cut
	return taken
}

cut_right :: proc(r: ^Rect, w: f32) -> Rect {
	cut := clamp(w, 0, r.width)
	r.width -= cut
	return {r.x + r.width, r.y, cut, r.height}
}

cut_top :: proc(r: ^Rect, h: f32) -> Rect {
	cut := clamp(h, 0, r.height)
	taken := Rect{r.x, r.y, r.width, cut}
	r.y += cut
	r.height -= cut
	return taken
}

cut_bottom :: proc(r: ^Rect, h: f32) -> Rect {
	cut := clamp(h, 0, r.height)
	r.height -= cut
	return {r.x, r.y + r.height, r.width, cut}
}

// Half-open containment, as render.rect_contains.
rect_contains :: proc(r: Rect, p: [2]f32) -> bool {
	return render.rect_contains(r, p.x, p.y)
}

rect_clip :: proc(r, clip: Rect) -> (visible: Rect, ok: bool) {
	visible = render.rect_intersect(r, clip)
	return visible, visible.width > 0 && visible.height > 0
}

rect_square :: proc(r: Rect, size: f32) -> Rect {
	return {r.x + (r.width - size) / 2, r.y + (r.height - size) / 2, size, size}
}

color_alpha :: proc(c: [4]f32, k: f32) -> [4]f32 {
	return {c.r, c.g, c.b, c.a * k}
}

color_mix :: proc(x, y: [4]f32, t: f32) -> [4]f32 {
	return x + (y - x) * t
}

// A byte count as the prototype showed it: whole KB below 1 MB, one decimal in MB, two in GB.
format_bytes :: proc(bytes: i64, allocator := context.temp_allocator) -> string {
	kib :: 1024.0
	value := f64(bytes)
	switch {
	case value < kib * kib:
		return fmt.aprintf("%.0f KB", value / kib, allocator = allocator)
	case value < kib * kib * kib:
		return fmt.aprintf("%.1f MB", value / (kib * kib), allocator = allocator)
	}
	return fmt.aprintf("%.2f GB", value / (kib * kib * kib), allocator = allocator)
}

// The semantic colours the views draw with, taken from the family theme's roles and the accent style
// (accent_update). `card` is a card on a glass island and `glass_track` a groove sunk into one; with the
// Opaque style they are the theme's raised surface and window colour. `event_accent` is the theme's own
// accent, which some event colours mix in whatever the style.
Palette :: struct {
	window, surface, surface_raised, card, text, muted, faint, accent, accent_text, border, selection: [4]f32,
	success, warning, danger, info, scrim, video_bg, glass_track, event_accent:                        [4]f32,
}

palette :: proc(a: ^App) -> ^Palette {
	return &a.look.colors
}

// The groove sunk into a glass island; Palette.glass_track, which the Opaque style replaces.
@(private = "file")
GLASS_TRACK :: [4]f32{0, 0, 0, 0.28}

// Maps the theme's roles onto the palette: the rails sit on the pane colour, dialogs on the surface colour;
// video letterboxing is always black.
palette_from :: proc(t: ui.Theme, opaque: bool) -> Palette {
	return {
		window = t.window,
		surface = t.pane,
		surface_raised = t.surface,
		card = t.surface if opaque else color_alpha(t.text, GLASS_CARD_ALPHA),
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
		glass_track = t.window if opaque else GLASS_TRACK,
	}
}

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
	inner := render.rect_intersect(clip, u.clips[u.clip_depth])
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

// Starts a new layer on the current clip, over everything drawn so far: after a backdrop blur or a shaped
// clip of the render layer, what follows draws on the widget layer's clip again.
layer_resume :: proc(a: ^App) {
	_ = render.push_layer(&a.list, a.ui.clips[a.ui.clip_depth])
}

// What text looks like. Caption is the section-heading weight; Mono sets timecodes in the monospaced family
// so digits keep their columns.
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
	s[.Strong] = ui.text_styled(&a.text, .Strong)
	s[.Caption] = s[.Strong]
	s[.Title] = ui.text_styled(&a.text, .Title)
	s[.Mono] = ui.text_mono(&a.text, a.ui.mono_family)
}

// One line of `s` in `r`, centred vertically, aligned horizontally and elided where it does not fit.
text :: proc(a: ^App, r: Rect, s: string, kind: Text_Kind, color: [4]f32, align: Align = .Left) {
	if s == "" || r.width <= 0 {return}
	t := &a.ui.styles[kind]
	shown := ui.clip_bytes(s, ui.CLIP_BYTES)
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
	// Text that fits by text_width's measure; the extra pixel keeps a sub-pixel difference from eliding it.
	_ = ui.draw_text(t, &a.list, shown, math.round(x), baseline, color, r.width + 1)
}

text_width :: proc(a: ^App, s: string, kind: Text_Kind) -> f32 {
	t := &a.ui.styles[kind]
	shown := ui.clip_bytes(s, ui.CLIP_BYTES)
	return ui.text_width(t, shown)
}

text_wrap :: proc(a: ^App, r: Rect, s: string, kind: Text_Kind, color: [4]f32) -> f32 {
	return text_lines(a, r, s, kind, color, true)
}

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
	// The pointer in window pixels and when it last moved, the modifiers held, and the buttons held, pressed
	// and released since the last frame. Views may read these without consuming anything.
	pointer:        [2]f32,
	pointer_inside: bool,
	pointer_moved:  time.Tick,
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
	// The open modal surfaces, oldest first: only the newest takes input, and only while it builds between
	// modal_begin and modal_end (`modal_scope`).
	modals:         [4]Id,
	modal_count:    int,
	modal_scope:    Id,
	// The anchor of the one open popup (0 for none), the frame it opened in, whose presses opened it, and the
	// last frame that built it: a popup no frame builds any more is closed.
	popup:          Id,
	popup_opened:   u64,
	popup_built:    u64,
	// The modal scope that opened the popup, and whether its contents are being built now.
	popup_modal:    Id,
	popup_scope:    bool,
	// True on the second build of a frame after an atlas reset: the first build already acted on the input.
	replay:         bool,
	attempt:        int,
	clips:          [16]Rect,
	clip_scopes:    [16]render.Clip_Scope,
	clip_depth:     int,
	cursor:         platform.Cursor_Shape,
	styles:         [Text_Kind]ui.Text,
	// The family Mono text sets timecodes in: the body family when no monospaced font is installed.
	mono_family:    font.Family,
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
	u.mono_family = a.text.family
	for name in MONO_FAMILIES {
		if family, err := font.family_load(a.fonts, name); err == .None {
			u.mono_family = family
			break
		}
	}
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

ui_event :: proc(a: ^App, event: platform.Event) {
	u := &a.ui
	#partial switch e in event {
	case input.Mouse_Move_Event:
		u.pointer, u.pointer_inside = {f32(e.x), f32(e.y)}, true
		u.modifiers, u.mouse_down = e.modifiers, e.buttons
		pointer_wake(a)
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
	// Input read before the build (fullscreen_update) is live and outside any modal surface.
	u.replay, u.modal_scope = false, 0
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
	u.modal_scope = 0
	u.popup_scope = false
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
	if u.popup != 0 && u.popup_built != u.build && u.popup_opened != u.build {popup_close(a)}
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

ui_deadline :: proc(a: ^App) -> (deadline: time.Tick, found: bool) {
	tip := &a.ui.tooltip
	if tip.id != 0 && tip.length > 0 && !tooltip_due(a) {
		deadline, found = host.earliest(deadline, found, time.tick_add(tip.since, TOOLTIP_DELAY))
	}
	if t, ok := host.blink_deadline(a.ui.blink); ok {deadline, found = host.earliest(deadline, found, t)}
	return
}

ui_tick :: proc(a: ^App, now: time.Tick) -> bool {
	u := &a.ui
	u.now = now
	changed := host.blink_tick(&u.blink, now)
	if tooltip_due(a) != u.tooltip.shown {changed = true}
	return changed
}

// Restarts the pointer's rest, as its moving does, so whatever hides while it rests shows again.
pointer_wake :: proc(a: ^App) {
	a.ui.pointer_moved = host.clock_now(&a.clock)
}

// Hides the pointer this frame over the control just registered; one registered later and hovered shows its
// own cursor again.
cursor_hide :: proc(a: ^App) {
	a.ui.cursor = .Hidden
}

// Opens modal surface `id` over everything open: from now on only it takes input, while it builds between
// modal_begin and modal_end, until modal_leave. A popup closes under it.
modal_enter :: proc(a: ^App, id: Id) {
	u := &a.ui
	modal_leave(a, id)
	if u.modal_count == len(u.modals) {return}
	u.modals[u.modal_count] = id
	u.modal_count += 1
}

// Closes modal surface `id`, with the popup it opened if any; the one under it, if any, takes the input
// again.
modal_leave :: proc(a: ^App, id: Id) {
	u := &a.ui
	kept := 0
	for m in u.modals[:u.modal_count] {
		if m == id {continue}
		u.modals[kept] = m
		kept += 1
	}
	u.modal_count = kept
	if u.popup != 0 && u.popup_modal == id {popup_close(a)}
}

modal_open :: proc(a: ^App) -> bool {
	return a.ui.modal_count > 0
}

// Builds modal surface `id` until modal_end: its controls take input while it is the newest one open.
modal_begin :: proc(a: ^App, id: Id) {
	a.ui.modal_scope = id
}

modal_end :: proc(a: ^App) {
	a.ui.modal_scope = 0
}

// Controls outside the newest open modal surface take no input.
@(private = "file")
ui_blocked :: proc(a: ^App) -> bool {
	u := &a.ui
	return u.modal_count > 0 && u.modal_scope != u.modals[u.modal_count - 1]
}

// Opens the popup anchored on control `anchor`, closing any other, in the modal scope open now if any.
popup_open :: proc(a: ^App, anchor: Id) {
	a.ui.popup, a.ui.popup_opened = anchor, a.ui.build
	a.ui.popup_modal = a.ui.modal_scope
	focus_clear(a)
	a.dirty = true
}

popup_close :: proc(a: ^App) {
	a.ui.popup = 0
	a.ui.popup_modal = 0
}

popup_toggle :: proc(a: ^App, anchor: Id) {
	if popup_is_open(a, anchor) {popup_close(a)} else {popup_open(a, anchor)}
}

popup_is_open :: proc(a: ^App, anchor: Id) -> bool {
	return anchor != 0 && a.ui.popup == anchor
}

// Whether any popup is open. An open popup has Escape and the arrow keys.
popup_any_open :: proc(a: ^App) -> bool {
	return a.ui.popup != 0
}

// Where the open popup's anchor was in the last frame; false when no popup is open or that frame did not draw
// its anchor.
popup_anchor_rect :: proc(a: ^App) -> (at: Rect, ok: bool) {
	if a.ui.popup == 0 {return}
	return ui_region_prev(a, a.ui.popup)
}

Popup_Side :: enum {
	Below,
	Above,
}

Popup_Align :: enum {
	Start,
	End,
}

// The gap between a popup and its anchor, in DIPs.
@(private = "file")
POPUP_GAP :: 4

/*
Starts the open popup of `anchor`: a `size` panel, at least as wide as the anchor's rect as the last frame
registered it, on `side` of that rect (on the other side when only that one has room), lined up with its
`align` edge and kept inside the window; `pill` rounds its ends. It is drawn on glass on a layer over
everything and takes the pointer from what is under it. One opened in a modal surface also takes the keys,
the wheel and every press outside it from that surface until popup_end. False when that popup is not open,
or closes now:
on a press outside it and its anchor (but those of the frame it opened in), Escape, a modal surface or its
anchor no longer drawn. Opened this frame by a shortcut before its anchor was ever drawn (under a hidden
panel), it shows from the next frame. A true return is closed by popup_end.
*/
popup_begin :: proc(
	a: ^App,
	anchor: Id,
	size: [2]f32,
	side := Popup_Side.Below,
	align := Popup_Align.Start,
	pill := false,
) -> (
	panel: Rect,
	ok: bool,
) {
	at := popup_live(a, anchor) or_return
	width, height := max(size.x, at.width), size.y
	gap := dp(a, POPUP_GAP)
	below := math.round(at.y + at.height + gap)
	above := math.round(at.y - gap - height)
	y := below if side == .Below else above
	if side == .Below && below + height > f32(a.height) && above >= 0 {y = above}
	if side == .Above && above < 0 && below + height <= f32(a.height) {y = below}
	x := at.x if align == .Start else at.x + at.width - width
	return popup_show(a, anchor, {x, y, width, height}, at, pill)
}

// Starts the open popup of `anchor` as popup_begin does, but at window position `pos`, as a menu opens at the
// pointer: any press outside the panel closes it, also one on its anchor.
popup_begin_at :: proc(a: ^App, anchor: Id, pos: [2]f32, size: [2]f32) -> (panel: Rect, ok: bool) {
	_ = popup_live(a, anchor) or_return
	return popup_show(a, anchor, {pos.x, pos.y, size.x, size.y}, {}, false)
}

// Starts the open popup of `anchor` as popup_begin does, at `panel`, which the caller placed: a press on the
// anchor keeps it open.
popup_begin_over :: proc(a: ^App, anchor: Id, panel: Rect) -> (shown: Rect, ok: bool) {
	at := popup_live(a, anchor) or_return
	return popup_show(a, anchor, panel, at, false)
}

popup_end :: proc(a: ^App) {
	a.ui.popup_scope = false
	layer_pop(a)
}

// The rect of open popup `anchor`'s anchor in the last frame, or false when the popup is not open or closes
// on Escape, a modal surface, its own modal's scope or its anchor gone.
@(private = "file")
popup_live :: proc(a: ^App, anchor: Id) -> (at: Rect, ok: bool) {
	u := &a.ui
	if !popup_is_open(a, anchor) {return}
	u.popup_built = u.build
	drawn: bool
	at, drawn = ui_region_prev(a, anchor)
	if ui_blocked(a) || u.popup_modal != u.modal_scope || key_pressed(a, .Escape) ||
	   (!drawn && u.popup_opened != u.build) {
		popup_close(a)
		return
	}
	return at, drawn
}

// Shows the popup of `anchor` at `panel`, moved inside the window, unless a press outside it and `keep`
// closes it.
@(private = "file")
popup_show :: proc(a: ^App, anchor: Id, panel: Rect, keep: Rect, pill: bool) -> (shown: Rect, ok: bool) {
	u := &a.ui
	shown = panel
	shown.x = math.round(clamp(panel.x, 0, max(0, f32(a.width) - panel.width)))
	shown.y = math.round(clamp(panel.y, 0, max(0, f32(a.height) - panel.height)))
	if !u.replay && u.popup_opened != u.build {
		for b in u.buttons {
			if b.pressed && !rect_contains(shown, b.pos) && !rect_contains(keep, b.pos) {
				popup_close(a)
				return
			}
		}
	}
	layer_push(a, {0, 0, f32(a.width), f32(a.height)})
	if u.popup_modal != 0 {
		// A popup in a modal surface dismisses on a press outside it, without activating the surface's
		// form or scrim underneath.
		catcher := interact(a, Id(u64(anchor) ~ 0x6a09e667f3bcc909), {0, 0, f32(a.width), f32(a.height)})
		if catcher.pressed || catcher.right_clicked {
			popup_close(a)
			layer_pop(a)
			return
		}
	}
	u.popup_scope = true
	glass_popup(a, shown, ui.pill_radius(shown) if pill else -1)
	_ = interact(a, Id(u64(anchor) ~ 0x7f4a7c159e3779b9), shown)
	return shown, true
}

// Where control `id` was registered in the last frame; not found when that frame did not draw it.
@(private = "file")
ui_region_prev :: proc(a: ^App, id: Id) -> (r: Rect, found: bool) {
	#reverse for region in a.ui.regions_prev {
		if region.id == id {return region.rect, true}
	}
	return
}

// A menu's padding around its rows, each row's height and its content's inset, the column of a row's glyph
// or check mark and the gap after it, a check mark's size, and the room before a shortcut, in DIPs.
@(private = "file")
MENU_PAD :: 5
@(private = "file")
MENU_ROW :: 26
@(private = "file")
MENU_INSET :: 10
@(private = "file")
MENU_MARK :: 16
@(private = "file")
MENU_MARK_GAP :: 8
@(private = "file")
MENU_CHECK :: 14
@(private = "file")
MENU_SHORTCUT_GAP :: 24

menu_panel_width :: proc(a: ^App, content: f32) -> f32 {
	return math.ceil(2 * dp(a, MENU_PAD) + 2 * dp(a, MENU_INSET) + content)
}

menu_width :: proc(a: ^App, label: string, mark := false, shortcut := "") -> f32 {
	content := text_width(a, label, .Body)
	if mark {content += dp(a, MENU_MARK) + dp(a, MENU_MARK_GAP)}
	if shortcut != "" {content += dp(a, MENU_SHORTCUT_GAP) + text_width(a, shortcut, .Small)}
	return menu_panel_width(a, content)
}

menu_height :: proc(a: ^App, rows: int) -> f32 {
	return 2 * dp(a, MENU_PAD) + f32(rows) * dp(a, MENU_ROW)
}

// Where a menu's rows go in its popup `panel`; menu_row takes them from the top.
menu_rows :: proc(a: ^App, panel: Rect) -> Rect {
	return rect_inset(panel, dp(a, MENU_PAD), dp(a, MENU_PAD))
}

// Takes the next row of a menu off the top of `rows`, for a caller that draws its content: it lies on the
// selection while `lit`, or, when `lit` is not given, while hovered and `enabled`. Returns where the content
// goes and what the input did to the row.
menu_row_take :: proc(
	a: ^App,
	id: Id,
	rows: ^Rect,
	enabled := true,
	lit: Maybe(bool) = nil,
) -> (
	content: Rect,
	hit: Interaction,
) {
	row := cut_top(rows, dp(a, MENU_ROW))
	hit = interact(a, id, row, .Hand if enabled else .Arrow)
	on, given := lit.?
	if !given {on = hit.hovered && enabled}
	if on {fill(a, row, palette(a).selection, ui.pill_radius(row))}
	return rect_inset(row, dp(a, MENU_INSET), 0), hit
}

// Draws the next row of a menu, taken off the top of `rows`: `glyph` (red for a `danger`ous action; none
// leaves no room for it), `label` and `shortcut` at its end, over the selection while hovered. True when it
// was clicked.
menu_row :: proc(
	a: ^App,
	id: Id,
	rows: ^Rect,
	label: string,
	glyph := Glyph.None,
	shortcut := "",
	danger := false,
) -> bool {
	pal := palette(a)
	content, hit := menu_row_take(a, id, rows)
	if glyph != .None {
		glyph_draw(a, glyph, menu_mark(a, &content, MENU_MARK), pal.danger if danger else pal.muted)
	}
	if shortcut != "" {
		text(a, cut_right(&content, text_width(a, shortcut, .Small)), shortcut, .Small, pal.faint, .Right)
	}
	text(a, content, label, .Body, pal.text)
	return hit.clicked
}

// Draws the next row of a menu with a check mark before `label` while `checked`. A `box` row is a checkbox:
// the mark sits in a box and the label dims while unchecked. True when it was clicked.
menu_check_row :: proc(a: ^App, id: Id, rows: ^Rect, label: string, checked: bool, box := false) -> bool {
	pal := palette(a)
	content, hit := menu_row_take(a, id, rows)
	mark := menu_mark(a, &content, MENU_CHECK)
	if box {
		stroke(a, mark, pal.accent if checked else pal.border, dp(a, 3), 1)
		mark = rect_inset(mark, dp(a, 2), dp(a, 2))
	}
	if checked {glyph_draw(a, .Check, mark, pal.accent)}
	text(a, content, label, .Body, pal.muted if box && !checked else pal.text)
	return hit.clicked
}

// Takes a row's mark column off the left of its `content` and returns a `size` DIPs square in it, centred
// on the row.
@(private = "file")
menu_mark :: proc(a: ^App, content: ^Rect, size: f32) -> Rect {
	column := cut_left(content, dp(a, MENU_MARK))
	_ = cut_left(content, dp(a, MENU_MARK_GAP))
	side := dp(a, size)
	return {column.x, math.round(column.y + (column.height - side) / 2), side, side}
}

@(private = "file")
ui_clip :: proc(a: ^App, r: Rect) -> Rect {
	return render.rect_intersect(r, a.ui.clips[a.ui.clip_depth])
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
// from the user); a modal surface's open popup has the wheel until it is drawn. Shift turns a vertical wheel
// into a horizontal one. Only the first taker gets it.
wheel_take :: proc(a: ^App, r: Rect) -> (notches_y, notches_x: f32) {
	u := &a.ui
	if u.replay || u.wheel_taken || (u.wheel.x == 0 && u.wheel.y == 0) || ui_blocked(a) {return}
	if u.popup != 0 && u.popup_modal != 0 && !u.popup_scope {return}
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

// The gap around and between a segment_pair's halves, in DIPs.
@(private = "file")
SEGMENT_PAD :: 2

segment_pair_width :: proc(a: ^App, left_w, right_w: f32) -> f32 {
	return left_w + right_w + 3 * dp(a, SEGMENT_PAD)
}

segment_pair :: proc(
	a: ^App,
	group: Rect,
	left_w: f32,
	slide: ^ui.Motion,
	selected_right: bool,
	left_id, right_id: Id,
	left_label, right_label: string,
) -> (
	clicked_left, clicked_right: bool,
) {
	pal := palette(a)
	fill(a, group, pal.glass_track, ui.pill_radius(group))
	pad := dp(a, SEGMENT_PAD)
	left_r := Rect{group.x + pad, group.y + pad, left_w, group.height - 2 * pad}
	right_r := Rect{left_r.x + left_w + pad, left_r.y, group.width - left_w - 3 * pad, left_r.height}

	hit_l := interact(a, left_id, left_r, .Hand)
	hit_r := interact(a, right_id, right_r, .Hand)
	clicked_left, clicked_right = hit_l.clicked, hit_r.clicked

	t := slide_step(a, slide, 1 if selected_right else 0)
	indicator := Rect {
		math.lerp(left_r.x, right_r.x, t),
		left_r.y,
		math.lerp(left_r.width, right_r.width, t),
		left_r.height,
	}
	if hit_l.hovered && selected_right {
		fill(a, left_r, color_alpha(pal.text, HOVER_FILL_ALPHA), ui.pill_radius(left_r))
	}
	if hit_r.hovered && !selected_right {
		fill(a, right_r, color_alpha(pal.text, HOVER_FILL_ALPHA), ui.pill_radius(right_r))
	}
	ink_on := accent_surface(a, indicator, ui.pill_radius(indicator), pal.accent, 0, 0)

	ink_l := ink_on if !selected_right else (pal.text if hit_l.hovered else pal.muted)
	ink_r := ink_on if selected_right else (pal.text if hit_r.hovered else pal.muted)
	text(a, left_r, left_label, .Strong if !selected_right else .Body, ink_l, .Center)
	text(a, right_r, right_label, .Strong if selected_right else .Body, ink_r, .Center)
	return
}

segment_group_width :: proc(a: ^App, widths: []f32) -> f32 {
	pad := dp(a, SEGMENT_PAD)
	total := pad * f32(len(widths) + 1)
	for w in widths {total += w}
	return total
}

// A multi-option pill-shaped segmented control with a sliding accent indicator; returns the clicked
// option index, or -1 when none was clicked. `tooltips` may be empty.
segment_group :: proc(
	a: ^App,
	group: Rect,
	widths: []f32,
	slide: ^ui.Motion,
	selected: int,
	ids: []Id,
	labels: []string,
	tooltips: []string = nil,
) -> int {
	n := len(labels)
	if n == 0 {return -1}
	pal := palette(a)
	fill(a, group, pal.glass_track, ui.pill_radius(group))
	pad := dp(a, SEGMENT_PAD)
	rects := make([]Rect, n, context.temp_allocator)
	hovered := make([]bool, n, context.temp_allocator)
	x := group.x + pad
	clicked := -1
	for i in 0 ..< n {
		rects[i] = {x, group.y + pad, widths[i], group.height - 2 * pad}
		x += widths[i] + pad
		hit := interact(a, ids[i], rects[i], .Hand)
		hovered[i] = hit.hovered
		if hit.clicked {clicked = i}
		if i < len(tooltips) && tooltips[i] != "" && hit.hovered {
			tooltip_offer(a, ids[i], tooltips[i])
		}
	}

	sel := clamp(selected, 0, n - 1)
	t := clamp(slide_step(a, slide, f32(sel)), 0, f32(n - 1))
	lo := clamp(int(math.floor(t)), 0, n - 1)
	hi := clamp(lo + 1, 0, n - 1)
	frac := clamp(t - f32(lo), 0, 1)
	indicator := Rect {
		math.lerp(rects[lo].x, rects[hi].x, frac),
		rects[lo].y,
		math.lerp(rects[lo].width, rects[hi].width, frac),
		rects[lo].height,
	}
	for i in 0 ..< n {
		if hovered[i] && i != sel {
			fill(a, rects[i], color_alpha(pal.text, HOVER_FILL_ALPHA), ui.pill_radius(rects[i]))
		}
	}
	ink_on := accent_surface(a, indicator, ui.pill_radius(indicator), pal.accent, 0, 0)
	for i in 0 ..< n {
		active := i == sel
		ink := ink_on if active else (pal.text if hovered[i] else pal.muted)
		text(a, rects[i], labels[i], .Strong if active else .Body, ink, .Center)
	}
	return clicked
}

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

// Takes the next chip in a wrapping row, relative to its top left; `next` starts at zero.
chip_wrap :: proc(a: ^App, label: string, width, height, gap: f32, next: ^[2]f32) -> Rect {
	w := button_width(a, label, .None, .Chip)
	if next.x > 0 && next.x + w > width {next.x, next.y = 0, next.y + height + gap}
	r := Rect{next.x, next.y, w, height}
	next.x += w + gap
	return r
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
	t := a.look.theme
	// Every button hovers as the window controls do: a flat wash of ink, without lift, seat or rim light.
	t.hover = color_alpha(t.text, HOVER_FILL_ALPHA)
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
		face = r
		ink = accent_surface(a, r, ui.pill_radius(r), color, h, p, kind == .Hero, enabled)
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
		accent_outline(a, face, selected ? t.accent : t.border, ui.pill_radius(face), 1)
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
			accent_bar(a, {r.x, r.y + r.height - thickness, r.width, thickness}, t.accent)
		}
	case .Segment:
		pill_r := ui.pill_radius(r)
		if selected {
			face = r
			ink = accent_surface(a, r, pill_r, t.accent, h, p, enabled = enabled)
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

// The status a dot shows beside its label.
Dot :: enum {
	Ok,
	Warning,
	Danger,
	Muted,
}

// A status dot's size and its gap to the label, in DIPs.
@(private = "file")
DOT_SIZE :: 6
@(private = "file")
DOT_GAP :: 6

dot_color :: proc(a: ^App, dot: Dot) -> [4]f32 {
	pal := palette(a)
	switch dot {
	case .Ok:
		return pal.success
	case .Warning:
		return pal.warning
	case .Danger:
		return pal.danger
	case .Muted:
		return pal.faint
	}
	return {}
}

// The width a status dot and its label take side by side, in whole pixels.
dot_label_width :: proc(a: ^App, label: string) -> f32 {
	return dp(a, DOT_SIZE) + dp(a, DOT_GAP) + math.ceil(text_width(a, label, .Small))
}

// A status dot and its label in `ink`, centred in `r`; from its left edge, the label elided, when `r` is too
// narrow.
dot_label :: proc(a: ^App, r: Rect, label: string, dot: Dot, ink: [4]f32) {
	size := dp(a, DOT_SIZE)
	x := math.round(r.x + max(0, (r.width - dot_label_width(a, label)) / 2))
	mark := Rect{x, math.round(r.y + (r.height - size) / 2), size, size}
	fill(a, mark, dot_color(a, dot), ui.pill_radius(mark))
	text_x := x + size + dp(a, DOT_GAP)
	text(a, {text_x, r.y, max(0, r.x + r.width - text_x), r.height}, label, .Small, ink)
}

pill_width :: proc(a: ^App, label: string) -> f32 {
	return 2 * dp(a, BUTTON_PADDING) + dot_label_width(a, label)
}

// An inert status pill: a rounded capsule with a status dot and a label, and the tooltip of control `id`.
pill :: proc(a: ^App, id: Id, r: Rect, label: string, dot: Dot, tooltip: string) {
	pal := palette(a)
	tooltip_set(a, id, r, tooltip)
	fill(a, r, pal.card, ui.pill_radius(r))
	stroke(a, r, pal.border, ui.pill_radius(r), 1)
	dot_label(a, rect_inset(r, dp(a, BUTTON_PADDING), 0), label, dot, pal.text)
}

checkbox :: proc(a: ^App, id: Id, r: Rect, label: string, value: ^bool) -> bool {
	it := interact(a, id, r)
	box := ui.checkbox_rect(r.x, r.y, r.height, a.scale)
	if it.hovered {glow(a, box, a.look.theme.hover, ui.RADIUS_CONTROL * a.scale, dp(a, 2))}
	ui.checkbox_draw(&a.list, box, value^, a.look.theme, a.scale)
	x := box.x + box.width + ui.SPACE_2 * a.scale
	text(a, {x, r.y, max(0, r.x + r.width - x), r.height}, label, .Body, palette(a).text)
	if !it.clicked {return false}
	value^ = !value^
	return true
}

// A horizontal slider from `lo` to `hi` in steps of `step` (0 for continuous); true when a drag changed
// `value`. Pressing anywhere on it jumps the thumb there.
slider :: proc(a: ^App, id: Id, r: Rect, value: ^f64, lo, hi, step: f64) -> bool {
	pal := palette(a)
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
	fill(a, groove, pal.border, ui.pill_radius(groove))
	done := Rect{groove.x, groove.y, span * share, groove.height}
	accent_bar(a, done, pal.accent, ui.pill_radius(groove))
	centre := [2]f32{left + span * share, r.y + r.height / 2}
	knob := Rect{math.round(centre.x - thumb / 2), math.round(centre.y - thumb / 2), thumb, thumb}
	h, _ := ui_motion(a, id, it.hovered || it.dragging, it.dragging)
	if h > 0 {
		halo := pal.accent
		halo.a *= 0.3 * h
		glow(a, knob, halo, ui.pill_radius(knob), dp(a, 3))
	}
	fill(a, knob, pal.text, ui.pill_radius(knob))
	stroke(a, knob, pal.border, ui.pill_radius(knob), 1)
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
	ui.box_draw(&a.list, r, a.look.theme, focused, a.scale)
	t := a.look.theme
	if !host.blink_visible(u.blink) {t.caret.a = 0}
	_ = ui.field_box_draw(box, &a.list, t, ui.field_box_baseline(box), focused, placeholder)
	if password {f.edit.caret = masked.caret}
	return
}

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

// Gives text field `id` the keys, as a click on it would.
focus_set :: proc(a: ^App, id: Id) {
	a.ui.focus = id
}

focus_clear :: proc(a: ^App) {
	a.ui.focus = 0
}

// Whether a text field has the keyboard, so shortcuts stay out of its way.
text_focused :: proc(a: ^App) -> bool {
	return a.ui.focus != 0
}

// A scrolling list's position: `offset` pixels scrolled down a list `content` pixels tall.
Scroll :: struct {
	offset, content: f32,
	drag:            ui.Scroll_Drag,
}

// Starts a scrolling list in `r`: what is drawn until scroll_end is clipped to `r`. Returns the y where the
// content starts.
scroll_begin :: proc(a: ^App, s: ^Scroll, r: Rect) -> (origin_y: f32) {
	s.offset = clamp(s.offset, 0, max(0, s.content - r.height))
	layer_push(a, r)
	return math.round(r.y - s.offset)
}

// Starts a scrolling list as scroll_begin does, one that follows its end: a list left at its end (as of last
// frame, and on its first frame) moves to the end of this frame's `content` height, so it shows the newest
// rows at once as it grows; scrolled away from its end it stays put.
scroll_begin_following :: proc(a: ^App, s: ^Scroll, r: Rect, content: f32) -> (origin_y: f32) {
	at_end := s.offset >= max(0, s.content - r.height) - 1
	s.content = content
	if at_end {s.offset = max(0, content - r.height)}
	return scroll_begin(a, s, r)
}

// Ends the list scroll_begin started: the wheel over it scrolls it unless `wheel` is false (a popup over the
// list has it), and a thin scrollbar shows along its right edge while the content is taller than `r`.
scroll_end :: proc(a: ^App, id: Id, s: ^Scroll, r: Rect, content_height: f32, wheel := true) {
	layer_pop(a)
	s.content = content_height
	room := max(0, content_height - r.height)
	notches: f32
	if wheel {notches, _ = wheel_take(a, r)}
	s.offset -= notches * SCROLL_NOTCH_DIPS * a.scale
	s.offset = clamp(s.offset, 0, room)
	if room > 0 {
		extent := ui.Scroll_Extent{int(content_height), int(r.height), int(s.offset)}
		bar, _ := ui.scrollbar_layout(r, extent, .Hovered, a.scale)
		it := interact(a, Id(u64(id) ~ 0x9e3779b97f4a7c15), bar.track)
		if it.pressed {
			s.offset = f32(ui.scrollbar_press(&s.drag, bar, it.press_pos.y))
		} else if it.dragging && s.drag.active {
			s.offset = f32(ui.scrollbar_drag(s.drag, bar, it.pos.y))
		}
		if !it.dragging {s.drag = {}}
		s.offset = clamp(s.offset, 0, room)
		state := ui.scrollbar_state(it.hovered, s.drag)
		extent.offset = int(s.offset)
		shown, visible := ui.scrollbar_layout(r, extent, state, a.scale)
		if visible {ui.scrollbar_draw(&a.list, a.look.theme, shown, state)}
	} else {
		s.drag = {}
	}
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

tooltip_due :: proc(a: ^App) -> bool {
	tip := &a.ui.tooltip
	return tip.id != 0 && tip.length > 0 && time.tick_diff(tip.since, a.ui.now) >= TOOLTIP_DELAY
}

// The tooltip's text while it shows, borrowed from the widget layer.
tooltip_text :: proc(a: ^App) -> string {
	tip := &a.ui.tooltip
	return string(tip.text[:tip.length])
}
