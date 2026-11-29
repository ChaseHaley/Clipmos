package main

// The event filter: the categories hidden in a.buf.hidden_events, shared by the timeline markers, the
// Editor's Clips track and the Events list. The right rail's chips and the topbar's Filter popup show and
// change the same set, which config.json keeps between runs.

import "core:fmt"
import "core:strings"
import "clipmos:events"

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
	for name in names {
		delete(name, names.allocator)
	}
	clear(names)
	for name in events.hidden_to_names(hidden, context.temp_allocator) {
		append(names, strings.clone(name, names.allocator))
	}
	services_config_changed(a)
}

event_filter_shows_all :: proc(a: ^App) -> bool {
	return a.buf.hidden_events == {}
}

// event_filter_toggle_all hides every category when all show, and otherwise shows them all.
event_filter_toggle_all :: proc(a: ^App) {
	event_filter_set(a, events.HIDE_ALL if event_filter_shows_all(a) else {})
}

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

// event_filter_button draws the topbar's funnel button in `r`, lit while something is hidden (its tooltip
// says how many types show); a click opens or closes the popup under it.
event_filter_button :: proc(a: ^App, r: Rect) {
	tip := "Filter events"
	if !event_filter_shows_all(a) {
		n := len(events.Category)
		tip = fmt.tprintf("Filter events (%d of %d types shown)", n - card(a.buf.hidden_events), n)
	}
	id := id_of(EVENT_FILTER_BUTTON)
	selected := popup_is_open(a, id) || !event_filter_shows_all(a)
	if icon_button(a, id, r, .Filter, tip, true, .Ghost, selected) {popup_toggle(a, id)}
}

// The topbar's Filter button, which anchors the popup.
@(private = "file")
EVENT_FILTER_BUTTON :: "topbar.filter"

/*
Draws the Filter popup under the topbar's Filter button, its right edge on the button's: "Show all", then
every category with a checkbox. "Show all" hides everything when everything shows and shows everything
otherwise. A click toggles and keeps the popup open.
*/
event_filter_popup_draw :: proc(a: ^App) {
	labels := EVENT_CATEGORY_LABELS
	width := menu_width(a, "Show all", true)
	for c in events.Category {width = max(width, menu_width(a, labels[c], true))}
	size := [2]f32{width, menu_height(a, len(events.Category) + 1)}
	panel, open := popup_begin(a, id_of(EVENT_FILTER_BUTTON), size, align = .End)
	if !open {return}
	defer popup_end(a)
	rows := menu_rows(a, panel)
	if menu_check_row(a, id_of("event_filter.item", -1), &rows, "Show all", event_filter_shows_all(a), true) {
		event_filter_toggle_all(a)
	}
	for c in events.Category {
		shown := c not_in a.buf.hidden_events
		if menu_check_row(a, id_of("event_filter.item", int(c)), &rows, labels[c], shown, true) {
			event_filter_toggle(a, c)
		}
	}
}
