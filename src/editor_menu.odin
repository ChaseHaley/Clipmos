package main

import "clipmos:montage"

// What the Editor's right-click menu acts on.
Editor_Menu_Kind :: enum {
	Part,
	Audio,
	Track,
}

// The Editor's right-click menu: open at `pos` for the part, audio clip or track with id `id`.
Editor_Menu :: struct {
	kind: Editor_Menu_Kind,
	id:   u64,
	pos:  [2]f32,
}

// The menu's narrowest width, in DIPs.
@(private = "file")
EDITOR_MENU_MIN_WIDTH :: 180

// The menu's anchor: the timeline's lanes, whose going away closes it.
@(private = "file")
editor_menu_anchor :: proc() -> Id {
	return id_of("editor.lanes")
}

editor_menu_open :: proc(a: ^App, pos: [2]f32, kind: Editor_Menu_Kind, id: u64) {
	a.editor.menu = {kind, id, pos}
	popup_open(a, editor_menu_anchor())
}

editor_menu_close :: proc(a: ^App) {
	if popup_is_open(a, editor_menu_anchor()) {popup_close(a)}
}

// Draws the open menu over the Editor, with each item's shortcut, and runs the chosen item. It closes as
// every popup does (popup_begin_at), and when its part, clip or track goes away.
editor_menu_draw :: proc(a: ^App) {
	menu := &a.editor.menu
	anchor := editor_menu_anchor()
	if !popup_is_open(a, anchor) {return}
	items, ok := editor_menu_items(a)
	if !ok {
		popup_close(a)
		return
	}
	width := dp(a, EDITOR_MENU_MIN_WIDTH)
	for action in items {
		info := editor_actions[action]
		width = max(width, menu_width(a, info.label, true, info.shortcut))
	}
	panel, open := popup_begin_at(a, anchor, menu.pos, {width, menu_height(a, len(items))})
	if !open {return}
	defer popup_end(a)
	rows := menu_rows(a, panel)
	for action in items {
		info := editor_actions[action]
		danger := action == .Delete || action == .Delete_Track
		id := id_of("editor_menu.item", int(action))
		if !menu_row(a, id, &rows, info.label, info.glyph, info.shortcut, danger) {continue}
		popup_close(a)
		editor_act(a, action, menu.id)
		return
	}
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
