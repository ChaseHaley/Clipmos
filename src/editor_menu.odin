package main

import "core:math"
import "cosmos:ui"
import "clipmos:montage"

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
	for action in items {
		info := editor_actions[action]
		w := pad * 2 + dp(a, 10) + icon + dp(a, 8) + text_width(a, info.label, .Body) + dp(a, 24) +
			text_width(a, info.shortcut, .Small) + dp(a, 10)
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
	for action, i in items {
		row := cut_top(&body, row_h)
		if i < len(items) - 1 {_ = cut_top(&body, gap)}
		hit := interact(a, id_of("editor_menu.item", int(action)), row, .Hand)
		if hit.hovered {fill(a, row, pal.selection, ui.pill_radius(row))}
		info := editor_actions[action]
		content := rect_inset(row, dp(a, 10), 0)
		color := pal.danger if action == .Delete || action == .Delete_Track else pal.muted
		glyph_draw(a, info.glyph, {content.x, math.round(row.y + (row.height - icon) / 2), icon, icon}, color)
		_ = cut_left(&content, icon + dp(a, 8))
		keys := info.shortcut
		if keys != "" {text(a, cut_right(&content, text_width(a, keys, .Small)), keys, .Small, pal.faint, .Right)}
		text(a, content, info.label, .Body, pal.text)
		if hit.clicked {chosen = int(action)}
	}
	if chosen >= 0 {
		target := menu.id
		editor_menu_close(a)
		editor_act(a, Editor_Action(chosen), target)
		return
	}
	outside := a.ui.mouse_pressed != {} && !rect_contains(panel, a.ui.pointer)
	if outside && !menu.just_opened {editor_menu_close(a)}
	menu.just_opened = false
}

// The actions for the menu's target, in the temp allocator; false when the target is gone.
@(private = "file")
editor_menu_items :: proc(a: ^App) -> (items: []Editor_Action, ok: bool) {
	menu := &a.editor.menu
	m := &a.montage
	list := make([dynamic]Editor_Action, 0, len(Editor_Action), context.temp_allocator)
	switch menu.kind {
	case .Part:
		index := montage.find_part(m^, menu.id) or_return
		part := m.parts[index]
		append(&list, Editor_Action.Split, Editor_Action.Duplicate)
		append(&list, Editor_Action.Unmute if part.muted else Editor_Action.Mute)
		if part.speed != 1 {append(&list, Editor_Action.Reset_Speed)}
		if part.volume != 1 {append(&list, Editor_Action.Reset_Volume)}
		append(&list, Editor_Action.Delete)
	case .Audio:
		ti, ci := montage.find_audio_clip(m^, menu.id) or_return
		c := m.tracks[ti].clips[ci]
		append(&list, Editor_Action.Split, Editor_Action.Duplicate)
		append(&list, Editor_Action.Remove_Fade_In if c.fade_in_secs > 0 else Editor_Action.Fade_In)
		append(&list, Editor_Action.Remove_Fade_Out if c.fade_out_secs > 0 else Editor_Action.Fade_Out)
		if c.volume != 1 {append(&list, Editor_Action.Reset_Volume)}
		append(&list, Editor_Action.Delete)
	case .Track:
		index := montage.find_track(m^, menu.id) or_return
		if index > 0 {append(&list, Editor_Action.Move_Up)}
		if index < len(m.tracks) - 1 {append(&list, Editor_Action.Move_Down)}
		append(&list, Editor_Action.Unmute if m.tracks[index].muted else Editor_Action.Mute)
		append(&list, Editor_Action.Delete_Track)
	}
	return list[:], true
}
