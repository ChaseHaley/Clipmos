package main

// The event filter: the categories hidden in a.buf.hidden_events, shared by the timeline markers and the
// Events list. The right rail's chips and the timeline's Filter popup show and change the same set, which
// config.json keeps between runs.

import "core:fmt"
import "core:math"
import "core:strings"
import "clipmos:events"
import "cosmos:ui"

// What each category is called on the chips and in the popup.
EVENT_CATEGORY_LABELS :: [events.Category]string {
	.Multikills = "2K–5K",
	.Kills      = "Kills",
	.Highlights = "Highlights",
	.Deaths     = "Deaths",
	.Rounds     = "Rounds",
	.Bomb       = "Bomb",
	.Bookmarks  = "Bookmarks",
}

// event_filter_load takes the hidden categories from the config, at start.
event_filter_load :: proc(a: ^App) {
	a.buf.hidden_events = events.hidden_from_names(a.config.hidden_event_categories[:])
}

// event_filter_set hides exactly `hidden` and saves it in the config shortly after.
event_filter_set :: proc(a: ^App, hidden: events.Hidden) {
	if hidden == a.buf.hidden_events {
		return
	}
	a.buf.hidden_events = hidden
	names := &a.config.hidden_event_categories
	allocator := a.config.watched_games.allocator
	for name in names {
		delete(name, allocator)
	}
	clear(names)
	category_names := events.CATEGORY_NAMES
	for c in hidden {
		append(names, strings.clone(category_names[c], allocator))
	}
	services_config_changed(a)
}

// event_filter_shows_all reports whether no category is hidden.
event_filter_shows_all :: proc(a: ^App) -> bool {
	return a.buf.hidden_events == {}
}

// event_filter_toggle_all hides every category when all show, and otherwise shows them all.
event_filter_toggle_all :: proc(a: ^App) {
	event_filter_set(a, events.HIDE_ALL if event_filter_shows_all(a) else {})
}

// event_filter_toggle shows or hides category c.
event_filter_toggle :: proc(a: ^App, c: events.Category) {
	event_filter_set(a, a.buf.hidden_events ~ {c})
}

// event_filter_chip_click is a category chip's click: with everything shown it shows only `c`, as the
// single-choice chips did; after that each click adds or removes a category.
event_filter_chip_click :: proc(a: ^App, c: events.Category) {
	if event_filter_shows_all(a) {
		event_filter_set(a, events.HIDE_ALL &~ {c})
		return
	}
	event_filter_toggle(a, c)
}

// event_filter_button draws the timeline's funnel button in `r`, lit while something is hidden (its tooltip
// says how many types show); a click opens or closes the popup above it.
event_filter_button :: proc(a: ^App, r: Rect) {
	m := &a.menu
	tip := "Filter events"
	if !event_filter_shows_all(a) {
		n := len(events.Category)
		tip = fmt.tprintf("Filter events (%d of %d types shown)", n - card(a.buf.hidden_events), n)
	}
	selected := m.filter_open || !event_filter_shows_all(a)
	if icon_button(a, id_of("dock.filter"), r, .Filter, tip, true, .Ghost, selected) {
		open := !m.filter_open
		timeline_menu_close(a)
		m.filter_open = open
	}
	m.filter_anchor, m.filter_anchor_seen = r, true
}

/*
Draws the Filter popup above the timeline's Filter button: "Show all", then every category with a checkbox.
"Show all" hides everything when everything shows and shows everything otherwise. A click toggles and keeps
the popup open; a press outside it (other than on the button, which toggles), Escape, a modal or the
button going away closes it.
*/
event_filter_popup_draw :: proc(a: ^App) {
	m := &a.menu
	seen := m.filter_anchor_seen
	m.filter_anchor_seen = false
	if !m.filter_open {return}
	if !seen || a.mode != .Buffer || modal_open(a) || key_pressed(a, .Escape) {
		m.filter_open = false
		return
	}
	pal := palette(a)
	labels := EVENT_CATEGORY_LABELS
	pad, row_h, box := dp(a, 5), dp(a, 24), dp(a, 14)
	name_w := text_width(a, "Show all", .Body)
	for c in events.Category {name_w = max(name_w, text_width(a, labels[c], .Body))}
	width := max(m.filter_anchor.width, pad * 2 + dp(a, 16) + box + dp(a, 8) + name_w)
	height := pad * 2 + f32(len(events.Category) + 1) * row_h
	x := clamp(m.filter_anchor.x + m.filter_anchor.width - width, 0, max(0, f32(a.width) - width))
	y := max(0, m.filter_anchor.y - dp(a, 4) - height)
	panel := Rect{math.round(x), math.round(y), width, height}

	layer_push(a, Rect{0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	radius := ui.RADIUS_OVERLAY * a.scale
	glow(a, panel, pal.scrim, radius, dp(a, 12))
	fill(a, panel, pal.surface_raised, radius)
	stroke(a, panel, pal.border, radius, 1)
	_ = interact(a, id_of("event_filter.panel"), panel)
	body := rect_inset(panel, pad, pad)
	for i in -1 ..< len(events.Category) {
		row := cut_top(&body, row_h)
		hit := interact(a, id_of("event_filter.item", i), row, .Hand)
		if hit.hovered {fill(a, row, pal.selection, ui.RADIUS_CONTROL * a.scale)}
		content := rect_inset(row, dp(a, 8), 0)
		mark := cut_left(&content, box)
		mark_r := Rect{mark.x, math.round(row.y + (row.height - box) / 2), box, box}
		_ = cut_left(&content, dp(a, 8))
		if i < 0 {
			all := event_filter_shows_all(a)
			stroke(a, mark_r, pal.accent if all else pal.border, dp(a, 3), 1)
			if all {glyph_draw(a, .Check, rect_inset(mark_r, dp(a, 2), dp(a, 2)), pal.accent)}
			text(a, content, "Show all", .Body, pal.text)
			if hit.clicked {event_filter_toggle_all(a)}
			continue
		}
		c := events.Category(i)
		shown := c not_in a.buf.hidden_events
		stroke(a, mark_r, pal.accent if shown else pal.border, dp(a, 3), 1)
		if shown {glyph_draw(a, .Check, rect_inset(mark_r, dp(a, 2), dp(a, 2)), pal.accent)}
		text(a, content, labels[c], .Body, pal.text if shown else pal.muted)
		if hit.clicked {event_filter_toggle(a, c)}
	}
	pressed := a.ui.mouse_pressed != {}
	if pressed && !rect_contains(panel, a.ui.pointer) && !rect_contains(m.filter_anchor, a.ui.pointer) {
		m.filter_open = false
	}
}
