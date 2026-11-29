package main

// The event filter: the categories hidden in the config, shared by the timeline markers, the Editor's
// Clips track and the Events list, and the event queries that apply it. The right rail's chips and the
// topbar's Filter popup show and change the same set, which config.json keeps between runs.

import "base:runtime"
import "core:fmt"
import "clipmos:events"
import "clipmos:timeline"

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

// The categories the filter hides.
event_filter_hidden :: proc(a: ^App) -> events.Hidden {
	return a.config.hidden_event_categories
}

// event_filter_set hides exactly `hidden` and saves it in the config shortly after.
event_filter_set :: proc(a: ^App, hidden: events.Hidden) {
	if hidden == a.config.hidden_event_categories {
		return
	}
	a.config.hidden_event_categories = hidden
	services_config_changed(a)
}

event_filter_shows_all :: proc(a: ^App) -> bool {
	return event_filter_hidden(a) == {}
}

// event_filter_toggle_all hides every category when all show, and otherwise shows them all.
event_filter_toggle_all :: proc(a: ^App) {
	event_filter_set(a, events.HIDE_ALL if event_filter_shows_all(a) else {})
}

event_filter_toggle :: proc(a: ^App, c: events.Category) {
	event_filter_set(a, event_filter_hidden(a) ~ {c})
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
		tip = fmt.tprintf("Filter events (%d of %d types shown)", n - card(event_filter_hidden(a)), n)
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
		shown := c not_in event_filter_hidden(a)
		if menu_check_row(a, id_of("event_filter.item", int(c)), &rows, labels[c], shown, true) {
			event_filter_toggle(a, c)
		}
	}
}

/*
The events the Events list shows (spec-buffer-ui 5.2): visible against the buffer span (E11) and matching
the filter, oldest first, from every session wherever the playhead is. The slice is allocated with
`allocator`; its strings borrow from the store.
*/
scoped_events :: proc(a: ^App, allocator := context.temp_allocator) -> []events.Event {
	return events_between(a, event_filter_hidden(a), min(i64), max(i64), allocator)
}

// The scoped events in the categories `hidden` leaves showing that lie on the timeline's track, oldest
// first: the markers (with the filter) and the jump keys (jump_events).
track_events :: proc(a: ^App, hidden: events.Hidden, allocator := context.temp_allocator) -> []events.Event {
	first, last, ok := timeline.track_span(a.track)
	if !ok {return nil}
	return events_between(a, hidden, first, last, allocator)
}

// The scoped events (scoped_events) in the categories `hidden` leaves showing between `first_ms` and
// `last_ms`, oldest first. The Buffer timeline's and the Editor's markers both show these.
events_between :: proc(
	a: ^App,
	hidden: events.Hidden,
	first_ms, last_ms: i64,
	allocator: runtime.Allocator,
) -> []events.Event {
	span := buffer_span(a)
	all := a.event_store.events[:]
	// The store is sorted by time; start at the first event in range.
	first, past := 0, len(all)
	for first < past {
		mid := (first + past) / 2
		if all[mid].timestamp_ms < first_ms {first = mid + 1} else {past = mid}
	}
	scoped := make([dynamic]events.Event, allocator)
	for e in all[first:] {
		if e.timestamp_ms > last_ms {break}
		if !events.filter_match(e.kind, hidden) {continue}
		if !events.event_visible(e, span.oldest_ms, span.newest_ms, span.has_buffer) {continue}
		append(&scoped, e)
	}
	return scoped[:]
}
