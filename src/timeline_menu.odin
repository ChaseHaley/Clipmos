package main

// The timeline's right-click menu (spec-buffer-ui 4.8): a popup at the cursor, kept on screen, headed by the
// clicked time, with the clip range, montage and bookmark actions for that time.

// Where the open menu is and the absolute time it acts on.
Timeline_Menu :: struct {
	pos:       [2]f32,
	target_ms: i64,
}

// The actions the menu offers for the clicked time, those enabled there, in this order.
@(private = "file")
TIMELINE_MENU_ACTIONS :: [?]Buffer_Action{.Start_Clip, .End_Clip, .Add_To_Editor, .Bookmark, .Clear_Range}

// The menu's narrowest width, in DIPs.
@(private = "file")
TIMELINE_MENU_MIN_WIDTH :: 195

// The menu's anchor: the timeline's track, whose going away closes it.
@(private = "file")
timeline_menu_anchor :: proc() -> Id {
	return id_of("timeline.track")
}

// timeline_menu_open opens the menu at window position `pos` for absolute time `target_ms`.
timeline_menu_open :: proc(a: ^App, pos: [2]f32, target_ms: i64) {
	a.menu = {pos, target_ms}
	popup_open(a, timeline_menu_anchor())
}

timeline_menu_is_open :: proc(a: ^App) -> bool {
	return popup_is_open(a, timeline_menu_anchor())
}

/*
Draws the open menu over everything and runs the chosen item, which closes it; it closes as every popup
does (popup_begin_at, E16, E17).
*/
timeline_menu_draw :: proc(a: ^App) {
	m := &a.menu
	items := make([dynamic]Buffer_Action, 0, len(TIMELINE_MENU_ACTIONS), context.temp_allocator)
	for action in TIMELINE_MENU_ACTIONS {
		if buffer_action_enabled(a, action, m.target_ms) {append(&items, action)}
	}
	actions := &BUFFER_ACTIONS
	header_h, header_gap := dp(a, 20), dp(a, 5)
	width := dp(a, TIMELINE_MENU_MIN_WIDTH)
	for item in items {width = max(width, menu_width(a, actions[item].menu, true))}
	size := [2]f32{width, menu_height(a, len(items)) + header_h + header_gap}
	panel, open := popup_begin_at(a, timeline_menu_anchor(), m.pos, size)
	if !open {return}
	defer popup_end(a)
	pal := palette(a)
	rows := menu_rows(a, panel)
	header := cut_top(&rows, header_h)
	text(a, rect_inset(header, dp(a, 8), 0), timeline_clock_text(m.target_ms), .Tiny, pal.muted)
	line_h(a, panel.x + 1, panel.x + panel.width - 1, header.y + header.height + dp(a, 2), pal.border)
	_ = cut_top(&rows, header_gap)
	for item in items {
		info := actions[item]
		if !menu_row(a, id_of("timeline_menu.item", int(item)), &rows, info.menu, info.glyph) {continue}
		popup_close(a)
		buffer_action_run(a, item, m.target_ms)
		return
	}
}
