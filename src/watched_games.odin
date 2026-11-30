package main

// The Settings panel's watched-games picker: the Add Running... button beside the Watched Game Executables
// field opens it under the button, listing the apps that had windows when it opened and the common games
// not watched yet. Choosing one appends its executable to the field's draft and closes the picker; a press
// outside it closes it, as does Escape, before either reaches the Settings panel.

import "core:math"
import "clipmos:games"
import "clipmos:obs"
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
games_menu_close. The shared popup owns whether it is open and where it is anchored.
*/
Games_Menu :: struct {
	running: []string,
	choices: []string,
	scroll:  Scroll,
}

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
	obs_names := obs.OBS_PROCESS_NAMES
	watched := field_text(&s.text[.Watched_Games])
	m.choices = games.running_choices(names, watched, obs_names[:], context.allocator)
	popup_open(a, games_menu_anchor())
	a.dirty = true
}

// The same control id opens and anchors the shared popup.
games_menu_anchor :: proc() -> Id {
	return id_of("settings.watched_games", 1)
}

games_menu_close :: proc(m: ^Games_Menu) {
	for name in m.running {delete(name)}
	delete(m.running)
	delete(m.choices)
	m^ = {}
}

/*
Draws the open picker over the settings panel, right-aligned under its button (above it when there is no
room below), and appends the chosen executable to the watched games draft. Drawn last in the Settings modal
scope so the shared popup owns outside presses, Escape and the wheel before the panel.
*/
games_menu_draw :: proc(a: ^App) {
	s := &a.settings
	m := &s.games_menu
	anchor := games_menu_anchor()
	if !popup_is_open(a, anchor) {
		games_menu_close(m)
		return
	}
	pal := palette(a)
	presets := games.preset_choices(field_text(&s.text[.Watched_Games]), context.temp_allocator)
	pad, row_h, header_h, gap := dp(a, 5), dp(a, 26), dp(a, 22), dp(a, 6)
	list_h := f32(clamp(len(m.choices), 1, GAMES_MENU_ROWS)) * row_h
	height := pad * 2 + header_h + list_h
	if len(presets) > 0 {height += gap + header_h + f32(len(presets)) * row_h}
	panel, open := popup_begin(a, anchor, {dp(a, GAMES_MENU_WIDTH), height}, .Below, .End)
	if !open {
		if !popup_is_open(a, anchor) {games_menu_close(m)}
		return
	}
	defer popup_end(a)

	body := rect_inset(panel, pad, pad)
	text(a, rect_inset(cut_top(&body, header_h), dp(a, 8), 0), "Running Apps", .Caption, pal.muted)
	list := cut_top(&body, list_h)
	chosen := ""
	if len(m.choices) == 0 {
		text(a, rect_inset(list, dp(a, 8), 0), "No running apps found", .Small, pal.muted)
	} else {
		list_id := id_of("settings.games_menu.list")
		origin := scroll_begin(a, &m.scroll, list)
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
	field := &s.text[.Watched_Games]
	field_set(field, games.watched_append(field_text(field), chosen, context.temp_allocator))
	settings_edit_text(a, .Watched_Games)
	popup_close(a)
	games_menu_close(m)
	a.dirty = true
}

@(private = "file")
games_menu_row :: proc(a: ^App, id: Id, r: Rect, label, detail: string) -> bool {
	pal := palette(a)
	hit := interact(a, id, r, .Hand)
	if hit.hovered {fill(a, r, pal.selection, ui.pill_radius(r))}
	content := rect_inset(r, dp(a, 8), 0)
	if detail != "" {
		detail_rect := cut_right(&content, min(text_width(a, detail, .Small), content.width / 2))
		text(a, detail_rect, detail, .Small, pal.muted, .Right)
		_ = cut_right(&content, dp(a, 8))
	}
	text(a, content, label, .Body, pal.text)
	return hit.clicked
}
