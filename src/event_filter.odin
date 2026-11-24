package main

// The event filter: the categories hidden in a.buf.hidden_events, shared by the timeline markers and the
// Events list. The right rail's chips and the timeline's Filter popup show and change the same set.

import "core:fmt"
import "core:math"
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

// event_filter_shows_all reports whether no category is hidden.
event_filter_shows_all :: proc(a: ^App) -> bool {
	return a.buf.hidden_events == {}
}

// event_filter_show_all shows every category again.
event_filter_show_all :: proc(a: ^App) {
	a.buf.hidden_events = {}
}

// event_filter_toggle shows or hides category c; hiding the last shown one shows everything again, so the
// filter never hides every event.
event_filter_toggle :: proc(a: ^App, c: events.Category) {
	h := &a.buf.hidden_events
	h^ = h^ ~ {c}
	if h^ == events.HIDE_ALL {h^ = {}}
}

// event_filter_chip_click is a category chip's click: with everything shown it shows only `c`, as the
// single-choice chips did; after that each click adds or removes a category.
event_filter_chip_click :: proc(a: ^App, c: events.Category) {
	if event_filter_shows_all(a) {
		a.buf.hidden_events = events.HIDE_ALL &~ {c}
		return
	}
	event_filter_toggle(a, c)
}

// event_filter_button draws the timeline's Filter button in `r` (lit while something is hidden, with the
// shown count); a click opens or closes the popup above it.
event_filter_button :: proc(a: ^App, r: Rect) {
	m := &a.menu
	label := "Filter"
	if !event_filter_shows_all(a) {
		label = fmt.tprintf("Filter %d/%d", len(events.Category) - card(a.buf.hidden_events), len(events.Category))
	}
	selected := m.filter_open || !event_filter_shows_all(a)
	tip := "Show or hide event types"
	if button(a, id_of("dock.filter"), r, label, .Ghost, selected = selected, tooltip = tip) {
		open := !m.filter_open
		timeline_menu_close(a)
		m.filter_open = open
	}
	m.filter_anchor, m.filter_anchor_seen = r, true
}

// event_filter_button_width is the Filter button's widest label, so the row does not shift as it changes.
event_filter_button_width :: proc(a: ^App) -> f32 {
	n := len(events.Category)
	return button_width(a, fmt.tprintf("Filter %d/%d", n, n), .None, .Ghost)
}

/*
Draws the Filter popup above the timeline's Filter button: "Show all", then every category with a checkbox.
A click on a category toggles it and keeps the popup open; a press outside it (other than on the button,
which toggles), Escape, a modal or the button going away closes it.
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
			// "Show all" is checked while nothing is hidden.
			if event_filter_shows_all(a) {glyph_draw(a, .Check, mark_r, pal.accent)}
			text(a, content, "Show all", .Body, pal.text)
			if hit.clicked {event_filter_show_all(a)}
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
