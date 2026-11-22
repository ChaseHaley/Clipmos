package main

// The timeline's right-click menu (spec-buffer-ui 4.8): a small overlay panel at the cursor, kept on screen,
// headed by the clicked time, with the clip range, montage and bookmark actions for that time. It is drawn
// with the widget layer in the Cosmos menu style (overlay radius, hovered row fill), above every view.

import "core:fmt"
import "core:math"
import "cosmos:ui"

// Timeline_Menu is the open menu's place and the absolute time it acts on.
Timeline_Menu :: struct {
	open:        bool,
	pos:         [2]f32,
	target_ms:   i64,
	// Set by timeline_menu_open: the press that opened the menu must not also close it this frame.
	just_opened: bool,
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
	a.menu = {
		open        = true,
		pos         = pos,
		target_ms   = target_ms,
		just_opened = true,
	}
}

timeline_menu_is_open :: proc(a: ^App) -> bool {
	return a.menu.open
}

timeline_menu_close :: proc(a: ^App) {
	a.menu.open = false
	a.menu.just_opened = false
}

// timeline_menu_draw draws the open menu over everything else and runs the chosen item. Any press outside the
// panel or Escape closes it (E16, E17); presses inside close it only by choosing an item.
timeline_menu_draw :: proc(a: ^App) {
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
