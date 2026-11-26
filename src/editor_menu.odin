package main

import "core:math"
import "cosmos:ui"
import "clipmos:montage"

// How long a fade the menu adds is, at most half the clip.
EDITOR_FADE_SECS :: 1.0

// What the Editor's right-click menu acts on.
Editor_Menu_Kind :: enum {
	Part,
	Audio,
	Track,
}

// The Editor's right-click menu: open at `pos` for the part, audio clip or track with id `id`.
// `just_opened` keeps the press that opened it from closing it the same frame.
Editor_Menu :: struct {
	open:        bool,
	kind:        Editor_Menu_Kind,
	id:          u64,
	pos:         [2]f32,
	just_opened: bool,
}

@(private = "file")
Editor_Menu_Item :: enum {
	Split,
	Duplicate,
	Mute,
	Unmute,
	Fade_In,
	Fade_Out,
	Remove_Fade_In,
	Remove_Fade_Out,
	Reset_Speed,
	Reset_Volume,
	Move_Up,
	Move_Down,
	Delete,
	Delete_Track,
}

editor_menu_open :: proc(a: ^App, pos: [2]f32, kind: Editor_Menu_Kind, id: u64) {
	a.editor.menu = {open = true, kind = kind, id = id, pos = pos, just_opened = true}
}

editor_menu_close :: proc(a: ^App) {
	a.editor.menu = {}
}

// Draws the open menu over the Editor in the timeline menu's style, with each item's shortcut, and runs
// the chosen item. A press outside it, Escape, or its part, clip or track going away closes it.
editor_menu_draw :: proc(a: ^App) {
	menu := &a.editor.menu
	if !menu.open {return}
	if modal_open(a) || key_pressed(a, .Escape) {
		editor_menu_close(a)
		return
	}
	items, ok := editor_menu_items(a)
	if !ok {
		editor_menu_close(a)
		return
	}
	pal := palette(a)
	pad, gap, row_h := dp(a, 5), dp(a, 2), dp(a, 26)
	icon := dp(a, 16)
	width := dp(a, 180)
	for item in items {
		label, _, keys := editor_menu_item_text(item)
		w := pad * 2 + dp(a, 10) + icon + dp(a, 8) + text_width(a, label, .Body) + dp(a, 24) +
			text_width(a, keys, .Small) + dp(a, 10)
		width = max(width, w)
	}
	height := pad * 2 + f32(len(items)) * (row_h + gap) - gap
	x := clamp(menu.pos.x, 0, max(0, f32(a.width) - width))
	y := clamp(menu.pos.y, 0, max(0, f32(a.height) - height))
	panel := Rect{math.round(x), math.round(y), width, height}

	layer_push(a, Rect{0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	glass_popup(a, panel)
	_ = interact(a, id_of("editor_menu.panel"), panel)
	body := rect_inset(panel, pad, pad)
	chosen := -1
	for item, i in items {
		row := cut_top(&body, row_h)
		if i < len(items) - 1 {_ = cut_top(&body, gap)}
		hit := interact(a, id_of("editor_menu.item", int(item)), row, .Hand)
		if hit.hovered {fill(a, row, pal.selection, ui.pill_radius(row))}
		label, glyph, keys := editor_menu_item_text(item)
		content := rect_inset(row, dp(a, 10), 0)
		color := pal.danger if item == .Delete || item == .Delete_Track else pal.muted
		glyph_draw(a, glyph, {content.x, math.round(row.y + (row.height - icon) / 2), icon, icon}, color)
		_ = cut_left(&content, icon + dp(a, 8))
		if keys != "" {text(a, cut_right(&content, text_width(a, keys, .Small)), keys, .Small, pal.faint, .Right)}
		text(a, content, label, .Body, pal.text)
		if hit.clicked {chosen = int(item)}
	}
	if chosen >= 0 {
		target, kind := menu.id, menu.kind
		editor_menu_close(a)
		editor_menu_run(a, Editor_Menu_Item(chosen), kind, target)
		return
	}
	outside := a.ui.mouse_pressed != {} && !rect_contains(panel, a.ui.pointer)
	if outside && !menu.just_opened {editor_menu_close(a)}
	menu.just_opened = false
}

// The items for the menu's target, in the temp allocator; false when the target is gone.
@(private = "file")
editor_menu_items :: proc(a: ^App) -> (items: []Editor_Menu_Item, ok: bool) {
	menu := &a.editor.menu
	m := &a.montage
	list := make([dynamic]Editor_Menu_Item, 0, len(Editor_Menu_Item), context.temp_allocator)
	switch menu.kind {
	case .Part:
		index := montage.find_part(m^, menu.id) or_return
		part := m.parts[index]
		append(&list, Editor_Menu_Item.Split, Editor_Menu_Item.Duplicate)
		append(&list, Editor_Menu_Item.Unmute if part.muted else Editor_Menu_Item.Mute)
		if part.speed != 1 {append(&list, Editor_Menu_Item.Reset_Speed)}
		if part.volume != 1 {append(&list, Editor_Menu_Item.Reset_Volume)}
		append(&list, Editor_Menu_Item.Delete)
	case .Audio:
		ti, ci := montage.find_audio_clip(m^, menu.id) or_return
		c := m.tracks[ti].clips[ci]
		append(&list, Editor_Menu_Item.Split, Editor_Menu_Item.Duplicate)
		append(&list, Editor_Menu_Item.Remove_Fade_In if c.fade_in_secs > 0 else Editor_Menu_Item.Fade_In)
		append(&list, Editor_Menu_Item.Remove_Fade_Out if c.fade_out_secs > 0 else Editor_Menu_Item.Fade_Out)
		if c.volume != 1 {append(&list, Editor_Menu_Item.Reset_Volume)}
		append(&list, Editor_Menu_Item.Delete)
	case .Track:
		index := montage.find_track(m^, menu.id) or_return
		if index > 0 {append(&list, Editor_Menu_Item.Move_Up)}
		if index < len(m.tracks) - 1 {append(&list, Editor_Menu_Item.Move_Down)}
		append(&list, Editor_Menu_Item.Unmute if m.tracks[index].muted else Editor_Menu_Item.Mute)
		append(&list, Editor_Menu_Item.Delete_Track)
	}
	return list[:], true
}

@(private = "file")
editor_menu_item_text :: proc(item: Editor_Menu_Item) -> (label: string, glyph: Glyph, keys: string) {
	switch item {
	case .Split:
		return "Split at playhead", .Split, "S"
	case .Duplicate:
		return "Duplicate", .Copy, "Ctrl+D"
	case .Mute:
		return "Mute", .Mute, ""
	case .Unmute:
		return "Unmute", .Volume, ""
	case .Fade_In:
		return "Fade in", .Up, ""
	case .Fade_Out:
		return "Fade out", .Down, ""
	case .Remove_Fade_In:
		return "Remove fade in", .Close, ""
	case .Remove_Fade_Out:
		return "Remove fade out", .Close, ""
	case .Reset_Speed:
		return "Reset speed", .Refresh, ""
	case .Reset_Volume:
		return "Reset volume", .Refresh, ""
	case .Move_Up:
		return "Move up", .Up, ""
	case .Move_Down:
		return "Move down", .Down, ""
	case .Delete:
		return "Delete", .Trash, "Del"
	case .Delete_Track:
		return "Delete track", .Trash, ""
	}
	return "", .None, ""
}

// Runs a chosen item on the part, audio clip or track with id `id`; the menu is already closed.
@(private = "file")
editor_menu_run :: proc(a: ^App, item: Editor_Menu_Item, kind: Editor_Menu_Kind, id: u64) {
	m := &a.montage
	switch item {
	case .Split:
		editor_split_clip(a, id)
	case .Duplicate:
		editor_select(a, id)
		editor_duplicate_selected(a)
	case .Mute, .Unmute:
		muted := item == .Mute
		if kind == .Track {montage.set_track_muted(m, id, muted)} else {montage.set_muted(m, id, muted)}
		montage_changed(a)
	case .Fade_In, .Fade_Out, .Remove_Fade_In, .Remove_Fade_Out:
		ti, ci, ok := montage.find_audio_clip(m^, id)
		if !ok {return}
		c := m.tracks[ti].clips[ci]
		fade_in, fade_out := c.fade_in_secs, c.fade_out_secs
		#partial switch item {
		case .Fade_In:
			fade_in = min(EDITOR_FADE_SECS, c.length_secs / 2)
		case .Fade_Out:
			fade_out = min(EDITOR_FADE_SECS, c.length_secs / 2)
		case .Remove_Fade_In:
			fade_in = 0
		case .Remove_Fade_Out:
			fade_out = 0
		}
		montage.set_audio_fades(m, id, fade_in, fade_out)
		montage_changed(a)
	case .Reset_Speed:
		montage.set_speed(m, id, 1)
		montage_changed(a)
	case .Reset_Volume:
		if kind == .Part {montage.set_part_volume(m, id, 1)} else {montage.set_audio_clip_volume(m, id, 1)}
		montage_changed(a)
	case .Move_Up, .Move_Down:
		if montage.move_track(m, id, -1 if item == .Move_Up else 1) {montage_changed(a)}
	case .Delete:
		editor_select(a, id)
		editor_delete_selected(a)
	case .Delete_Track:
		editor_track_delete(a, id)
	}
}
