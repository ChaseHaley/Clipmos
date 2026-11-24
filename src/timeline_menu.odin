package main

// The timeline's right-click menu (spec-buffer-ui 4.8): a small overlay panel at the cursor, kept on screen,
// headed by the clicked time, with the clip range, montage and bookmark actions for that time. It is drawn
// with the widget layer in the Cosmos menu style (overlay radius, hovered row fill), above every view.

import "core:fmt"
import "core:math"
import "cosmos:ui"

// Timeline_Menu is the open menu's place and the absolute time it acts on, plus the dock's playback speed
// popup, which shares the menu's look, layer and closing rules.
Timeline_Menu :: struct {
	open:              bool,
	pos:               [2]f32,
	target_ms:         i64,
	// Set by timeline_menu_open: the press that opened the menu must not also close it this frame.
	just_opened:       bool,
	// The speed popup is open above `speed_anchor`, the dock's speed button, which the dock reports every
	// frame it draws it (`speed_anchor_seen`); a button no longer drawn closes the popup.
	speed_open:        bool,
	speed_anchor:      Rect,
	speed_anchor_seen: bool,
	// The volume popup works the same way above the dock's speaker button, when the row is too narrow for
	// the inline slider. `volume_slider` is wherever a volume slider was drawn last frame (inline or in the
	// popup; zero when none was), for tests.
	volume_open:        bool,
	volume_anchor:      Rect,
	volume_anchor_seen: bool,
	volume_slider:      Rect,
	// The event filter popup (event_filter.odin) works the same way above the dock's Filter button.
	filter_open:        bool,
	filter_anchor:      Rect,
	filter_anchor_seen: bool,
}

@(private = "file")
Timeline_Menu_Item :: enum {
	Start_Clip,
	End_Clip,
	Add_Selection,
	Add_Bookmark,
	Clear_Range,
}

// timeline_menu_open opens the menu at window position `pos` for absolute time `target_ms`.
timeline_menu_open :: proc(a: ^App, pos: [2]f32, target_ms: i64) {
	a.menu.speed_open, a.menu.volume_open, a.menu.filter_open = false, false, false
	a.menu.open, a.menu.pos, a.menu.target_ms, a.menu.just_opened = true, pos, target_ms, true
}

// timeline_menu_is_open reports the timeline menu, the speed popup or a marker group popover, so Escape
// closes those first.
timeline_menu_is_open :: proc(a: ^App) -> bool {
	return a.menu.open || a.menu.speed_open || a.menu.volume_open || a.menu.filter_open || timeline_group_open(a)
}

timeline_menu_close :: proc(a: ^App) {
	a.menu.open = false
	a.menu.just_opened = false
	a.menu.speed_open = false
	a.menu.volume_open = false
	a.menu.filter_open = false
	timeline_group_close(a)
}

// speed_menu_anchor records where the dock drew its speed button this frame.
speed_menu_anchor :: proc(a: ^App, anchor: Rect) {
	a.menu.speed_anchor, a.menu.speed_anchor_seen = anchor, true
}

// speed_menu_toggle opens the speed popup above the button at `anchor`, or closes it.
speed_menu_toggle :: proc(a: ^App, anchor: Rect) {
	open := !a.menu.speed_open
	timeline_menu_close(a)
	a.menu.speed_open, a.menu.speed_anchor = open, anchor
}

// volume_menu_anchor records where the dock drew its speaker button this frame.
volume_menu_anchor :: proc(a: ^App, anchor: Rect) {
	a.menu.volume_anchor, a.menu.volume_anchor_seen = anchor, true
}

// volume_menu_toggle opens the volume popup above the speaker button at `anchor`, or closes it.
volume_menu_toggle :: proc(a: ^App, anchor: Rect) {
	open := !a.menu.volume_open
	timeline_menu_close(a)
	a.menu.volume_open, a.menu.volume_anchor = open, anchor
}

// timeline_menu_draw draws the open menu (or the speed popup) over everything else and runs the chosen
// item. Any press outside the panel or Escape closes it (E16, E17); presses inside close it only by
// choosing an item.
timeline_menu_draw :: proc(a: ^App) {
	timeline_popover_draw(a)
	speed_menu_draw(a)
	volume_menu_draw(a)
	event_filter_popup_draw(a)
	m := &a.menu
	if !m.open {
		return
	}
	if a.mode != .Buffer || modal_open(a) || key_pressed(a, .Escape) {
		timeline_menu_close(a)
		return
	}
	pal := palette(a)
	items := make([dynamic]Timeline_Menu_Item, 0, len(Timeline_Menu_Item), context.temp_allocator)
	append(&items, Timeline_Menu_Item.Start_Clip, Timeline_Menu_Item.End_Clip)
	if range_valid(a) {
		append(&items, Timeline_Menu_Item.Add_Selection)
	}
	append(&items, Timeline_Menu_Item.Add_Bookmark)
	if a.buf.has_in || a.buf.has_out {
		append(&items, Timeline_Menu_Item.Clear_Range)
	}

	pad, gap, row_h, header_h := dp(a, 5), dp(a, 2), dp(a, 26), dp(a, 20)
	width := dp(a, 195)
	for item in items {
		label, _ := timeline_menu_item_text(item)
		width = max(width, pad * 2 + dp(a, 10) + dp(a, 16) + dp(a, 8) + text_width(a, label, .Body) + dp(a, 12))
	}
	height := pad * 2 + header_h + dp(a, 5) + f32(len(items)) * (row_h + gap) - gap
	x := max(0, min(m.pos.x, f32(a.width) - dp(a, 210)))
	y := max(0, min(m.pos.y, f32(a.height) - dp(a, 190)))
	panel := Rect{math.round(x), math.round(y), width, height}

	full := Rect{0, 0, f32(a.width), f32(a.height)}
	layer_push(a, full)
	defer layer_pop(a)
	radius := ui.RADIUS_OVERLAY * a.scale
	glow(a, panel, pal.scrim, radius, dp(a, 12))
	fill(a, panel, pal.surface_raised, radius)
	stroke(a, panel, pal.border, radius, 1)
	// The panel takes the pointer so the content under it does not react to presses inside it.
	_ = interact(a, id_of("timeline_menu.panel"), panel)

	body := rect_inset(panel, pad, pad)
	header := cut_top(&body, header_h)
	text(a, rect_inset(header, dp(a, 8), 0), timeline_clock_text(m.target_ms), .Tiny, pal.muted)
	line_h(a, panel.x + 1, panel.x + panel.width - 1, header.y + header.height + dp(a, 2), pal.border)
	_ = cut_top(&body, dp(a, 5))

	target := m.target_ms
	chosen := -1
	for item, i in items {
		row := cut_top(&body, row_h)
		if i < len(items) - 1 {
			_ = cut_top(&body, gap)
		}
		hit := interact(a, id_of("timeline_menu.item", int(item)), row, .Hand)
		if hit.hovered {
			fill(a, row, pal.selection, ui.RADIUS_CONTROL * a.scale)
		}
		label, glyph := timeline_menu_item_text(item)
		content := rect_inset(row, dp(a, 10), 0)
		icon := dp(a, 16)
		glyph_draw(a, glyph, {content.x, math.round(row.y + (row.height - icon) / 2), icon, icon}, pal.muted)
		_ = cut_left(&content, icon + dp(a, 8))
		text(a, content, label, .Body, pal.text)
		if hit.clicked {
			chosen = int(item)
		}
	}

	if chosen >= 0 {
		timeline_menu_close(a)
		timeline_menu_run(a, Timeline_Menu_Item(chosen), target)
		return
	}
	pressed_outside := a.ui.mouse_pressed != {} && !rect_contains(panel, a.ui.pointer)
	if pressed_outside && !m.just_opened {
		timeline_menu_close(a)
	}
	m.just_opened = false
}

@(private = "file")
timeline_menu_item_text :: proc(item: Timeline_Menu_Item) -> (label: string, glyph: Glyph) {
	switch item {
	case .Start_Clip:
		return "Start clip here", .Scissors
	case .End_Clip:
		return "End clip here", .Scissors
	case .Add_Selection:
		return "Add selection to Montage", .Plus
	case .Add_Bookmark:
		return "Add bookmark here", .Bookmark
	case .Clear_Range:
		return "Clear clip range", .Close
	}
	return "", .None
}

// timeline_menu_run performs a chosen item for absolute time `target_ms`; the menu is already closed.
@(private = "file")
timeline_menu_run :: proc(a: ^App, item: Timeline_Menu_Item, target_ms: i64) {
	switch item {
	case .Start_Clip:
		mark_in(a, target_ms)
		notify(a, .Info, fmt.tprintf("Start clip: %s", timeline_clock_text(target_ms)))
	case .End_Clip:
		mark_out(a, target_ms)
		notify(a, .Info, fmt.tprintf("End clip: %s", timeline_clock_text(target_ms)))
	case .Add_Selection:
		add_range_to_montage(a)
	case .Add_Bookmark:
		services_add_bookmark(a, target_ms)
	case .Clear_Range:
		clear_range(a)
	}
}

// speed_menu_draw draws the playback speed popup opening upward from the dock's speed button: every speed,
// the current one checked. A click selects and closes; a press outside it (other than on the button, which
// toggles) or Escape closes it.
@(private = "file")
speed_menu_draw :: proc(a: ^App) {
	m := &a.menu
	seen := m.speed_anchor_seen
	m.speed_anchor_seen = false
	if !m.speed_open {
		return
	}
	if !seen || a.mode != .Buffer || modal_open(a) || key_pressed(a, .Escape) {
		m.speed_open = false
		return
	}
	pal := palette(a)
	speeds := VIEWER_SPEEDS
	pad, row_h, check := dp(a, 5), dp(a, 24), dp(a, 14)
	width := max(m.speed_anchor.width, dp(a, 96))
	height := pad * 2 + f32(len(speeds)) * row_h
	x := clamp(m.speed_anchor.x, 0, max(0, f32(a.width) - width))
	y := max(0, m.speed_anchor.y - dp(a, 4) - height)
	panel := Rect{math.round(x), math.round(y), width, height}

	layer_push(a, Rect{0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	radius := ui.RADIUS_OVERLAY * a.scale
	glow(a, panel, pal.scrim, radius, dp(a, 12))
	fill(a, panel, pal.surface_raised, radius)
	stroke(a, panel, pal.border, radius, 1)
	_ = interact(a, id_of("speed_menu.panel"), panel)
	body := rect_inset(panel, pad, pad)
	current := viewer_speed(a)
	chosen := -1
	// Fastest at the top, as the list opens upward from the button.
	for i := len(speeds) - 1; i >= 0; i -= 1 {
		row := cut_top(&body, row_h)
		hit := interact(a, id_of("speed_menu.item", i), row, .Hand)
		if hit.hovered {
			fill(a, row, pal.selection, ui.RADIUS_CONTROL * a.scale)
		}
		content := rect_inset(row, dp(a, 8), 0)
		mark := cut_left(&content, check)
		if speeds[i] == current {
			mark_r := Rect{mark.x, math.round(row.y + (row.height - check) / 2), check, check}
			glyph_draw(a, .Check, mark_r, pal.accent)
		}
		_ = cut_left(&content, dp(a, 6))
		text(a, content, fmt.tprintf("%gx", speeds[i]), .Body, pal.text)
		if hit.clicked {
			chosen = i
		}
	}
	if chosen >= 0 {
		m.speed_open = false
		viewer_set_speed(a, speeds[chosen])
		return
	}
	pressed := a.ui.mouse_pressed != {}
	if pressed && !rect_contains(panel, a.ui.pointer) && !rect_contains(m.speed_anchor, a.ui.pointer) {
		m.speed_open = false
	}
}

// volume_menu_draw draws the volume popup above the dock's speaker button: a mute toggle, the volume slider
// and the level. A press outside it (other than on the button, which toggles) or Escape closes it.
@(private = "file")
volume_menu_draw :: proc(a: ^App) {
	m := &a.menu
	seen := m.volume_anchor_seen
	m.volume_anchor_seen = false
	if !m.volume_open {
		return
	}
	if !seen || a.mode != .Buffer || modal_open(a) || key_pressed(a, .Escape) {
		m.volume_open = false
		return
	}
	pal := palette(a)
	pad, h := dp(a, 6), dp(a, 24)
	level := fmt.tprintf("%d%%", viewer_volume(a))
	level_w := text_width(a, "100%", .Small)
	width := pad * 2 + h + dp(a, 6) + dp(a, 120) + dp(a, 8) + level_w
	height := pad * 2 + h
	x := clamp(m.volume_anchor.x, 0, max(0, f32(a.width) - width))
	y := max(0, m.volume_anchor.y - dp(a, 4) - height)
	panel := Rect{math.round(x), math.round(y), width, height}

	layer_push(a, Rect{0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	radius := ui.RADIUS_OVERLAY * a.scale
	glow(a, panel, pal.scrim, radius, dp(a, 12))
	fill(a, panel, pal.surface_raised, radius)
	stroke(a, panel, pal.border, radius, 1)
	_ = interact(a, id_of("volume_menu.panel"), panel)
	row := rect_inset(panel, pad, pad)
	mute_r := cut_left(&row, h)
	glyph := volume_glyph(a)
	tip := "Unmute" if viewer_muted(a) else "Mute"
	if icon_button(a, id_of("volume_menu.mute"), mute_r, glyph, tip) {
		viewer_toggle_mute(a)
	}
	_ = cut_left(&row, dp(a, 6))
	text(a, cut_right(&row, level_w), level, .Small, pal.muted, .Right)
	_ = cut_right(&row, dp(a, 8))
	volume_slider_draw(a, id_of("volume_menu.slider"), row)
	if notches, _ := wheel_take(a, panel); notches != 0 {
		viewer_set_volume(a, viewer_volume(a) + int(math.round(notches)) * VOLUME_WHEEL_STEP)
	}
	pressed := a.ui.mouse_pressed != {}
	if pressed && !rect_contains(panel, a.ui.pointer) && !rect_contains(m.volume_anchor, a.ui.pointer) {
		m.volume_open = false
	}
}
