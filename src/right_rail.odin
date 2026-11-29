package main

import "core:fmt"
import "cosmos:platform"
import "cosmos:ui"
import "clipmos:events"
import "clipmos:montage"

// Right-rail metrics in DIPs (spec-buffer-ui 5): its cards, tabs, filter chips and list rows.
RIGHT_RAIL_ROW_GAP :: 5
RIGHT_RAIL_CARD_ROW :: 20
RIGHT_RAIL_CHIP_HEIGHT :: 20
RIGHT_RAIL_CHIP_GAP :: 3
RIGHT_RAIL_TAB_HEIGHT :: 30
RIGHT_RAIL_TAB_UNDERLINE :: 2
RIGHT_RAIL_FILTER_TOP :: 6
RIGHT_RAIL_FILTER_SIDE :: 8
RIGHT_RAIL_FILTER_BOTTOM :: 2
RIGHT_RAIL_FILTER_GAP :: 4
RIGHT_RAIL_LIST_PAD_X :: 8
RIGHT_RAIL_LIST_PAD_Y :: 6
RIGHT_RAIL_LIST_GAP :: 7
RIGHT_RAIL_BADGE :: 23
RIGHT_RAIL_BADGE_GLYPH :: 14
RIGHT_RAIL_FOOTER_PAD_X :: 8
RIGHT_RAIL_FOOTER_PAD_Y :: 7
RIGHT_RAIL_FOOTER_CONTROL :: 28

// The filter chip count: "All", then one per event category (EVENT_CATEGORY_LABELS).
RIGHT_RAIL_CHIPS :: len(events.Category) + 1

// Which list the lower half of the right rail shows.
Right_Rail_Tab :: enum {
	Events,
	Clips,
}

// The right rail's state across frames: the lower half's tab, each list's scroll and the tab underline's
// slide (0 = Events, 1 = Clips).
Right_Rail :: struct {
	tab:            Right_Rail_Tab,
	montage_scroll: Scroll,
	events_scroll:  Scroll,
	clips_scroll:   Scroll,
	tab_slide:      ui.Motion,
}

// Shows the saved clips in the lower half, as after an export.
right_rail_show_clips :: proc(a: ^App) {
	a.right_rail.tab = .Clips
}

// The Editor Clips island's height for its content as of its last draw: the head over the queue; false
// before the queue was first drawn.
right_rail_montage_height :: proc(a: ^App) -> (height: f32, known: bool) {
	content := a.right_rail.montage_scroll.content
	return dp(a, RAIL_HEAD_HEIGHT) + content, content > 0
}

// A change to the Editor Clips queue requested by a control while the cards were drawn; applied after the
// loop so the parts array is never modified while it is iterated.
@(private = "file")
Right_Rail_Edit :: union {
	Right_Rail_Remove,
	Right_Rail_Move,
}
@(private = "file")
Right_Rail_Remove :: struct {
	id: u64,
}
@(private = "file")
Right_Rail_Move :: struct {
	id:    u64,
	delta: int,
}

// The Editor Clips queue in `r`: its head with Clear, then the cards.
right_rail_montage :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	area := r
	head := cut_top(&area, dp(a, RAIL_HEAD_HEIGHT))
	right_rail_queue(a, area)

	// The head registers after the body so cards scrolled underneath it cannot be hit.
	_ = interact(a, id_of("right_rail.montage_head"), head)
	line_h(a, head.x, head.x + head.width, head.y + head.height - 1, pal.border)
	inner := rect_inset(head, dp(a, RAIL_HEAD_INSET), 0)
	count := len(a.montage.parts)
	if count > 0 {
		clear_w := button_width(a, "Clear", .None, .Ghost)
		clear_r := cut_right(&inner, clear_w)
		clear_r = Rect{clear_r.x, head.y + (head.height - dp(a, RAIL_ICON)) / 2, clear_w, dp(a, RAIL_ICON)}
		_ = cut_right(&inner, dp(a, RAIL_GAP))
		if button(a, id_of("right_rail.montage_clear"), clear_r, "Clear", .Ghost) {
			montage.clear_parts(&a.montage)
		}
	}
	text(a, inner, fmt.tprintf("Editor Clips (%d)", count), .Caption, pal.muted)
}

// Draws the scrolling queue of Editor clips, or the empty-state text.
@(private = "file")
right_rail_queue :: proc(a: ^App, body: Rect) {
	pal := palette(a)
	scroll := &a.right_rail.montage_scroll
	scroll_id := id_of("right_rail.montage_scroll")
	pad := dp(a, RAIL_PADDING)
	gap := dp(a, RAIL_GAP)
	origin := scroll_begin(a, scroll, body)
	x := body.x + pad
	w := body.width - 2 * pad
	y := origin + pad

	if len(a.montage.parts) == 0 {
		line_h := dp(a, RAIL_LINE_SMALL)
		text(a, Rect{x, y, w, line_h}, "No clips queued.", .Small, pal.muted)
		scroll_end(a, scroll_id, scroll, body, y + line_h + pad - origin)
		return
	}

	segments := services_segments(a)
	pad_x := dp(a, RAIL_CARD_PAD_X)
	pad_y := dp(a, RAIL_CARD_PAD_Y)
	row_h := dp(a, RIGHT_RAIL_CARD_ROW)
	row_gap := dp(a, RIGHT_RAIL_ROW_GAP)
	radius := dp(a, CARD_RADIUS)
	edit: Right_Rail_Edit

	for part, i in a.montage.parts {
		if i > 0 {
			y += gap
		}
		covered := montage.part_covered(part, segments)
		card_h := 2 * pad_y + row_h
		if !covered {
			card_h += row_gap + row_h
		}
		card := Rect{x, y, w, card_h}
		y += card_h
		if _, visible := rect_clip(card, body); !visible {
			continue
		}
		fill(a, card, pal.card, radius)
		stroke(a, card, pal.border, radius)

		// Row 1: "<i>. <label>", the output length, move up/down and remove.
		row := Rect{card.x + pad_x, card.y + pad_y, card.width - 2 * pad_x, row_h}
		trash := cut_right(&row, row_h)
		down := cut_right(&row, row_h)
		up := cut_right(&row, row_h)
		_ = cut_right(&row, dp(a, 4))
		out_secs := montage.part_out_secs(part)
		secs := fmt.tprintf("%.1fs", out_secs)
		secs_r := cut_right(&row, text_width(a, secs, .Small))
		_ = cut_right(&row, dp(a, RAIL_GAP))
		text(a, row, fmt.tprintf("%d. %s", i + 1, part.label), .Strong, pal.text)
		text(a, secs_r, secs, .Small, pal.muted, .Right)
		last := len(a.montage.parts) - 1
		if icon_button(a, id_of("right_rail.part_up", int(part.id)), up, .Up, "Move up", i > 0) {
			edit = Right_Rail_Move{part.id, -1}
		}
		if icon_button(a, id_of("right_rail.part_down", int(part.id)), down, .Down, "Move down", i < last) {
			edit = Right_Rail_Move{part.id, 1}
		}
		if icon_button(a, id_of("right_rail.part_remove", int(part.id)), trash, .Trash, "Remove from Editor") {
			edit = Right_Rail_Remove{part.id}
		}

		// Row 2, only for parts whose footage left the buffer: preview and export skip them.
		if !covered {
			warning := "Footage pruned"
			warning_y := card.y + pad_y + row_h + row_gap
			warning_r := Rect{card.x + pad_x, warning_y, pill_width(a, warning), row_h}
			pruned_tip := "This part's footage is no longer in the buffer"
			pill(a, id_of("right_rail.part_pruned", int(part.id)), warning_r, warning, .Warning, pruned_tip)
		}
	}
	scroll_end(a, scroll_id, scroll, body, y + pad - origin)

	switch change in edit {
	case Right_Rail_Remove:
		_ = montage.remove_part(&a.montage, change.id)
	case Right_Rail_Move:
		_ = montage.move_part(&a.montage, change.id, change.delta)
	}
}

// Draws the Events / Clips half: tabs, the filter chips (Events only), the list and the shared footer.
right_rail_lists :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	area := r
	tabs := cut_top(&area, dp(a, RIGHT_RAIL_TAB_HEIGHT))
	filter_rects: [RIGHT_RAIL_CHIPS]Rect
	filter: Rect
	if a.right_rail.tab == .Events {
		height := right_rail_filter_layout(a, area, &filter_rects)
		filter = cut_top(&area, height)
	}
	footer := cut_bottom(&area, 2 * dp(a, RIGHT_RAIL_FOOTER_PAD_Y) + dp(a, RIGHT_RAIL_FOOTER_CONTROL))

	scoped := services_scoped_events(a)
	switch a.right_rail.tab {
	case .Events:
		right_rail_events(a, area, scoped)
	case .Clips:
		right_rail_clips(a, area)
	}

	// Tabs, filter bar and footer register after the list so rows scrolled underneath cannot be hit.
	_ = interact(a, id_of("right_rail.tabs"), tabs)
	line_h(a, tabs.x, tabs.x + tabs.width, tabs.y + tabs.height - 1, pal.border)
	half := tabs.width / 2
	labels := [Right_Rail_Tab]string {
		.Events = fmt.tprintf("Events (%d)", len(scoped)),
		.Clips  = fmt.tprintf("Clips (%d)", len(a.clips)),
	}
	for tab in Right_Rail_Tab {
		tab_r := Rect{tabs.x + f32(int(tab)) * half, tabs.y, half, tabs.height - 1}
		interaction := interact(a, id_of("right_rail.tab", int(tab)), tab_r)
		if interaction.clicked {
			a.right_rail.tab = tab
		}
		selected := a.right_rail.tab == tab
		color := pal.text if selected || interaction.hovered else pal.muted
		text(a, tab_r, labels[tab], Text_Kind.Strong if selected else Text_Kind.Body, color, .Center)
	}
	tab_t := slide_step(a, &a.right_rail.tab_slide, 1 if a.right_rail.tab == .Clips else 0)
	underline := dp(a, RIGHT_RAIL_TAB_UNDERLINE)
	bar := Rect{tabs.x + tab_t * half, tabs.y + tabs.height - 1 - underline, half, underline}
	accent_bar(a, bar, pal.accent, underline / 2)

	if a.right_rail.tab == .Events {
		_ = interact(a, id_of("right_rail.filter"), filter)
		// All toggles every type on or off, like the topbar filter popup's "Show all".
		if button(a, id_of("right_rail.filter_chip", 0), filter_rects[0], "All", .Chip,
			selected = event_filter_shows_all(a)) {
			event_filter_toggle_all(a)
		}
		labels := EVENT_CATEGORY_LABELS
		for c in events.Category {
			// With everything shown only All is lit; after that the shown categories are.
			selected := !event_filter_shows_all(a) && c not_in a.buf.hidden_events
			chip := filter_rects[int(c) + 1]
			if button(a, id_of("right_rail.filter_chip", int(c) + 1), chip, labels[c], .Chip, selected = selected) {
				event_filter_chip_click(a, c)
			}
		}
	}

	_ = interact(a, id_of("right_rail.lists_footer"), footer)
	line_h(a, footer.x, footer.x + footer.width, footer.y, pal.border)
	button_r := rect_inset(footer, dp(a, RIGHT_RAIL_FOOTER_PAD_X), dp(a, RIGHT_RAIL_FOOTER_PAD_Y))
	if button(a, id_of("right_rail.open_clips"), button_r, "Open Clips Folder", .Normal, .Folder) {
		if !platform.open_path(a.config.clips_dir) {
			notify(a, .Error, fmt.tprintf("Could not open %s", a.config.clips_dir))
		}
	}
}

// Lays the filter chips (All, then each category) out left to right inside the bar at the top of area,
// wrapping to a new line when a chip does not fit, and returns the bar's height.
@(private = "file")
right_rail_filter_layout :: proc(a: ^App, area: Rect, rects: ^[RIGHT_RAIL_CHIPS]Rect) -> f32 {
	side := dp(a, RIGHT_RAIL_FILTER_SIDE)
	gap := dp(a, RIGHT_RAIL_FILTER_GAP)
	chip_h := dp(a, RIGHT_RAIL_CHIP_HEIGHT)
	left := area.x + side
	right := area.x + area.width - side
	x := left
	y := area.y + dp(a, RIGHT_RAIL_FILTER_TOP)
	labels := EVENT_CATEGORY_LABELS
	for i in 0 ..< RIGHT_RAIL_CHIPS {
		label := "All" if i == 0 else labels[events.Category(i - 1)]
		w := button_width(a, label, .None, .Chip)
		if x > left && x + w > right {
			x = left
			y += chip_h + gap
		}
		rects[i] = Rect{x, y, w, chip_h}
		x += w + gap
	}
	return y + chip_h + dp(a, RIGHT_RAIL_FILTER_BOTTOM) - area.y
}

// The height of one Events / Clips row: a title line over a sub line, at least the badge tall.
@(private = "file")
right_rail_row_height :: proc(a: ^App) -> f32 {
	lines := dp(a, RAIL_LINE_BODY) + dp(a, RAIL_LINE_SMALL)
	return 2 * dp(a, RIGHT_RAIL_LIST_PAD_Y) + max(lines, dp(a, RIGHT_RAIL_BADGE))
}

// Draws the scoped events oldest first. A list scrolled to its bottom stays there as events arrive.
@(private = "file")
right_rail_events :: proc(a: ^App, body: Rect, scoped: []events.Event) {
	pal := palette(a)
	scroll := &a.right_rail.events_scroll
	scroll_id := id_of("right_rail.events_scroll")
	pad := dp(a, RAIL_PADDING)
	gap := dp(a, RAIL_GAP)
	row_h := right_rail_row_height(a)
	count := len(scoped)
	content := 2 * pad + f32(count) * row_h + f32(max(count - 1, 0)) * gap
	if count == 0 {
		content = 2 * pad + dp(a, RAIL_LINE_SMALL)
	}
	origin := scroll_begin_following(a, scroll, body, content)
	x := body.x + pad
	w := body.width - 2 * pad
	if count == 0 {
		text(a, Rect{x, origin + pad, w, dp(a, RAIL_LINE_SMALL)}, "No events in this scope yet.", .Small, pal.muted)
	}

	step := row_h + gap
	first := max(0, int((body.y - origin - pad) / step))
	for i in first ..< count {
		row := Rect{x, origin + pad + f32(i) * step, w, row_h}
		if row.y >= body.y + body.height {
			break
		}
		e := scoped[i]
		color := event_color(a, e.kind)
		clock := timeline_clock_text(e.timestamp_ms)
		sub := fmt.tprintf("%s · %s", e.map_name, clock) if len(e.map_name) > 0 else clock
		glows := events.kind_tier(e.kind) == .Ace
		if right_rail_row(a, id_of(e.id), row, body, event_glyph(e.kind), color, true, glows, e.label, sub) {
			viewer_seek_event(a, e.timestamp_ms)
		}
	}
	scroll_end(a, scroll_id, scroll, body, content)
}

// Draws the saved clips in the order services keep them (newest first); a click previews the clip.
@(private = "file")
right_rail_clips :: proc(a: ^App, body: Rect) {
	pal := palette(a)
	scroll := &a.right_rail.clips_scroll
	scroll_id := id_of("right_rail.clips_scroll")
	pad := dp(a, RAIL_PADDING)
	gap := dp(a, RAIL_GAP)
	row_h := right_rail_row_height(a)
	count := len(a.clips)
	content := 2 * pad + f32(count) * row_h + f32(max(count - 1, 0)) * gap
	if count == 0 {
		content = 2 * pad + dp(a, RAIL_LINE_SMALL)
	}
	origin := scroll_begin(a, scroll, body)
	x := body.x + pad
	w := body.width - 2 * pad
	if count == 0 {
		text(a, Rect{x, origin + pad, w, dp(a, RAIL_LINE_SMALL)}, "No saved clips yet.", .Small, pal.muted)
	}

	step := row_h + gap
	first := max(0, int((body.y - origin - pad) / step))
	for i in first ..< count {
		row := Rect{x, origin + pad + f32(i) * step, w, row_h}
		if row.y >= body.y + body.height {
			break
		}
		clip := a.clips[i]
		clock := timeline_clock_text(clip.created_ms)
		sub := fmt.tprintf("%s · %s", format_bytes(clip.size), clock)
		if right_rail_row(a, id_of(clip.path), row, body, .Film, pal.accent, false, false, clip.filename, sub) {
			viewer_preview_clip(a, clip)
		}
	}
	scroll_end(a, scroll_id, scroll, body, content)
}

// Draws one list row: a 23 DIP glyph badge (tinted when badge is set, glowing when glows), the title and the
// muted sub line. Returns whether the row was clicked.
@(private = "file")
right_rail_row :: proc(
	a: ^App,
	id: Id,
	row: Rect,
	clip: Rect,
	glyph: Glyph,
	color: [4]f32,
	badge, glows: bool,
	title, sub: string,
) -> bool {
	pal := palette(a)
	radius := dp(a, CARD_RADIUS)
	interaction: Interaction
	if visible, ok := rect_clip(row, clip); ok {
		interaction = interact(a, id, visible)
	}
	if interaction.hovered {
		fill(a, row, pal.card, radius)
	}
	pad_x := dp(a, RIGHT_RAIL_LIST_PAD_X)
	size := dp(a, RIGHT_RAIL_BADGE)
	badge_r := Rect{row.x + pad_x, row.y + (row.height - size) / 2, size, size}
	// The ace glyph goes on a layer above the badge so nothing drawn for the badge can cover it; its glow,
	// drawn first, is kept tight and faint.
	if glows {
		rail_ace_glow(a, badge_r, color_alpha(color, 0.35), radius, dp(a, 3))
	}
	if badge {
		fill(a, badge_r, pal.card, radius)
		fill(a, badge_r, color_alpha(color, 0.18), radius)
	}
	if glows {
		stroke(a, badge_r, color_alpha(color, 0.85), radius)
		layer_push(a, clip)
	}
	glyph_draw(a, glyph, rect_square(badge_r, dp(a, RIGHT_RAIL_BADGE_GLYPH)), color)
	if glows {
		layer_pop(a)
	}

	text_x := badge_r.x + size + dp(a, RIGHT_RAIL_LIST_GAP)
	text_w := row.x + row.width - pad_x - text_x
	title_h := dp(a, RAIL_LINE_BODY)
	sub_h := dp(a, RAIL_LINE_SMALL)
	text_y := row.y + (row.height - title_h - sub_h) / 2
	text(a, Rect{text_x, text_y, text_w, title_h}, title, .Body, pal.text)
	text(a, Rect{text_x, text_y + title_h, text_w, sub_h}, sub, .Small, pal.muted)
	return interaction.clicked
}
