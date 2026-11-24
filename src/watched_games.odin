package main

// The Settings panel's watched-games picker: the Add Running... button beside the Watched Game Executables
// field opens it under the button, listing the apps that had windows when it opened and the common games
// not watched yet. Choosing one appends its executable to the field's draft and closes the picker; a press
// outside it closes it, as does Escape (which settings_draw routes here before it closes the panel).

import "core:math"
import "clipmos:games"
import "clipmos:process"
import "cosmos:ui"

// The most running apps shown before the list scrolls.
@(private = "file")
GAMES_MENU_ROWS :: 7
@(private = "file")
GAMES_MENU_WIDTH :: 280

/*
The picker's state. `running` is the snapshot windowed_names took when it opened and `choices` the names of
it on offer, borrowed from it; both slices and every name are allocated with context.allocator and freed by
games_menu_close. `anchor` is where the settings row drew the button this frame.
*/
Games_Menu :: struct {
	open:    bool,
	anchor:  Rect,
	running: []string,
	choices: []string,
	scroll:  Scroll,
}

// Opens the picker on a fresh snapshot of the running apps; toasts and stays closed when they cannot be
// listed.
games_menu_open :: proc(a: ^App) {
	s := &a.settings
	games_menu_close(&s.games_menu)
	names, err := process.windowed_names(context.allocator)
	if err != .None {
		notify(a, .Error, "Could not list the running apps")
		return
	}
	m := &s.games_menu
	m.running = names
	m.choices = games.running_choices(names, field_text(&s.watched_games), context.allocator)
	m.open = true
	focus_clear(a)
	a.dirty = true
}

// Closes the picker and frees its snapshot; the anchor stays for the next opening.
games_menu_close :: proc(m: ^Games_Menu) {
	for name in m.running {delete(name)}
	delete(m.running)
	delete(m.choices)
	m^ = {
		anchor = m.anchor,
	}
}

/*
Draws the open picker over the settings panel, right-aligned under its button (above it when there is no
room below), and appends the chosen executable to the watched games draft. Drawn last in settings_draw so
it is on top: a full-window catcher under it takes presses outside it, so they close it without reaching
the panel or the scrim.
*/
games_menu_draw :: proc(a: ^App) {
	s := &a.settings
	m := &s.games_menu
	if !m.open {return}
	pal := palette(a)
	presets := games.preset_choices(field_text(&s.watched_games), context.temp_allocator)
	pad, row_h, header_h, gap := dp(a, 5), dp(a, 26), dp(a, 22), dp(a, 6)
	list_h := f32(clamp(len(m.choices), 1, GAMES_MENU_ROWS)) * row_h
	height := pad * 2 + header_h + list_h
	if len(presets) > 0 {height += gap + header_h + f32(len(presets)) * row_h}
	window := Rect{0, 0, f32(a.width), f32(a.height)}
	width := min(max(m.anchor.width, dp(a, GAMES_MENU_WIDTH)), window.width)
	x := clamp(m.anchor.x + m.anchor.width - width, 0, window.width - width)
	y := m.anchor.y + m.anchor.height + dp(a, 4)
	if y + height > window.height {y = max(0, m.anchor.y - dp(a, 4) - height)}
	panel := Rect{math.round(x), math.round(y), width, height}

	layer_push(a, window)
	defer layer_pop(a)
	outside := interact(a, id_of("settings.games_menu.outside"), window)
	if outside.pressed || outside.right_clicked {
		games_menu_close(m)
		a.dirty = true
		return
	}
	radius := ui.RADIUS_OVERLAY * a.scale
	glow(a, panel, pal.scrim, radius, dp(a, 12))
	fill(a, panel, pal.surface_raised, radius)
	stroke(a, panel, pal.border, radius, 1)
	_ = interact(a, id_of("settings.games_menu.panel"), panel)

	body := rect_inset(panel, pad, pad)
	text(a, rect_inset(cut_top(&body, header_h), dp(a, 8), 0), "Running Apps", .Caption, pal.muted)
	list := cut_top(&body, list_h)
	chosen := ""
	if len(m.choices) == 0 {
		text(a, rect_inset(list, dp(a, 8), 0), "No running apps found", .Small, pal.muted)
	} else {
		list_id := id_of("settings.games_menu.list")
		origin := scroll_begin(a, list_id, &m.scroll, list)
		for name, i in m.choices {
			row := Rect{list.x, origin + f32(i) * row_h, list.width, row_h}
			if games_menu_row(a, id_of("settings.games_menu.running", i), row, name, "") {chosen = name}
		}
		scroll_end(a, list_id, &m.scroll, list, f32(len(m.choices)) * row_h)
	}
	if len(presets) > 0 {
		line_h(a, panel.x + 1, panel.x + panel.width - 1, math.round(list.y + list.height + gap / 2), pal.border)
		_ = cut_top(&body, gap)
		text(a, rect_inset(cut_top(&body, header_h), dp(a, 8), 0), "Common Games", .Caption, pal.muted)
		for preset, i in presets {
			row := cut_top(&body, row_h)
			id := id_of("settings.games_menu.preset", i)
			if games_menu_row(a, id, row, preset.title, preset.exe) {chosen = preset.exe}
		}
	}
	if chosen == "" {return}
	appended := games.watched_append(field_text(&s.watched_games), chosen, context.temp_allocator)
	field_set(&s.watched_games, appended)
	games_menu_close(m)
	a.dirty = true
}

// One picker row: `label`, and `detail` muted at its right when given; true when it was clicked.
@(private = "file")
games_menu_row :: proc(a: ^App, id: Id, r: Rect, label, detail: string) -> bool {
	pal := palette(a)
	hit := interact(a, id, r, .Hand)
	if hit.hovered {fill(a, r, pal.selection, ui.RADIUS_CONTROL * a.scale)}
	content := rect_inset(r, dp(a, 8), 0)
	if detail != "" {
		detail_rect := cut_right(&content, min(text_width(a, detail, .Small), content.width / 2))
		text(a, detail_rect, detail, .Small, pal.muted, .Right)
		_ = cut_right(&content, dp(a, 8))
	}
	text(a, content, label, .Body, pal.text)
	return hit.clicked
}
