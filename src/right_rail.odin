package main

import "core:fmt"
import "core:math"
import "core:strings"
import "clipmos:events"
import "clipmos:montage"
import "clipmos:timeline"

// Right-rail metrics in DIPs (spec-buffer-ui 2.4 and 5): the montage section's share of the rail height
// (flex 1 against the events section's 1.15), montage cards, speed chips, tabs, filter chips and list rows.
RIGHT_RAIL_MONTAGE_SHARE :: 1.0 / 2.15
RIGHT_RAIL_ROW_GAP :: 5
RIGHT_RAIL_CARD_ROW :: 20
RIGHT_RAIL_CHIP_HEIGHT :: 20
RIGHT_RAIL_CHIP_GAP :: 3
RIGHT_RAIL_EMPTY_LINE :: 17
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

// The per-part speed chips, matching montage.SPEEDS.
RIGHT_RAIL_SPEED_LABELS :: [len(montage.SPEEDS)]string{"0.5x", "1x", "2x", "4x", "8x"}

// The filter chip count: "All", then one per event category (EVENT_CATEGORY_LABELS).
RIGHT_RAIL_CHIPS :: len(events.Category) + 1

// Draws the Buffer view's right rail: the Montage & Speed queue on top, then the Events / Clips lists with
// the Open Clips Folder footer.
right_rail_draw :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	fill(a, r, pal.surface)
	line_v(a, r.x, r.y, r.y + r.height, pal.border)
	area := r
	_ = cut_left(&area, 1)
	montage_r := cut_top(&area, math.round(area.height * RIGHT_RAIL_MONTAGE_SHARE))
	line_h(a, montage_r.x, montage_r.x + montage_r.width, montage_r.y + montage_r.height - 1, pal.border)
	_ = cut_bottom(&montage_r, 1)
	right_rail_montage(a, montage_r)
	right_rail_lists(a, area)
}

// A change to the montage queue requested by a control while the cards were drawn; applied after the loop
// so the parts array is never modified while it is iterated.
@(private = "file")
Right_Rail_Edit :: union {
	Right_Rail_Remove,
	Right_Rail_Move,
	Right_Rail_Speed,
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
@(private = "file")
Right_Rail_Speed :: struct {
	id:    u64,
	speed: f64,
}

// The Montage & Speed queue in `r`: its head with Clear, the cards and the title field.
right_rail_montage :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	area := r
	head := cut_top(&area, dp(a, RAIL_HEAD_HEIGHT))
	footer := cut_bottom(&area, 2 * dp(a, RAIL_FOOTER_PAD_Y) + dp(a, RAIL_FOOTER_CONTROL))
	right_rail_queue(a, area)

	// Head and footer register after the body so cards scrolled underneath them cannot be hit.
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
			montage_changed(a)
		}
	}
	text(a, inner, fmt.tprintf("Montage & Speed (%d)", count), .Caption, pal.muted)

	_ = interact(a, id_of("right_rail.montage_footer"), footer)
	line_h(a, footer.x, footer.x + footer.width, footer.y, pal.border)
	field_r := rect_inset(footer, dp(a, RAIL_FOOTER_PAD_X), dp(a, RAIL_FOOTER_PAD_Y))
	changed, _ := text_field(a, id_of("right_rail.title"), field_r, &a.rails.title, "Clip / montage name...")
	if changed {
		montage.set_title(&a.montage, field_text(&a.rails.title))
		montage_changed(a)
	} else if !text_focused(a) && field_text(&a.rails.title) != a.montage.title {
		// The title also changes from the Editor; mirror it while the user is not typing here.
		field_set(&a.rails.title, a.montage.title)
	}
}

// Draws the scrolling queue of montage parts, or the empty-state text.
@(private = "file")
right_rail_queue :: proc(a: ^App, body: Rect) {
	pal := palette(a)
	scroll := &a.rails.montage_scroll
	scroll_id := id_of("right_rail.montage_scroll")
	pad := dp(a, RAIL_PADDING)
	gap := dp(a, RAIL_GAP)
	origin := scroll_begin(a, scroll_id, scroll, body)
	x := body.x + pad
	w := body.width - 2 * pad
	y := origin + pad

	if len(a.montage.parts) == 0 {
		y += right_rail_empty_text(a, Rect{x, y, w, 0})
		scroll_end(a, scroll_id, scroll, body, y + pad - origin)
		return
	}

	segments := services_segments(a)
	pad_x := dp(a, RAIL_CARD_PAD_X)
	pad_y := dp(a, RAIL_CARD_PAD_Y)
	row_h := dp(a, RIGHT_RAIL_CARD_ROW)
	row_gap := dp(a, RIGHT_RAIL_ROW_GAP)
	chip_h := dp(a, RIGHT_RAIL_CHIP_HEIGHT)
	radius := dp(a, CARD_RADIUS)
	edit: Right_Rail_Edit

	for part, i in a.montage.parts {
		if i > 0 {
			y += gap
		}
		covered := montage.part_covered(part, segments)
		card_h := 2 * pad_y + row_h + row_gap + chip_h
		if !covered {
			card_h += row_gap + row_h
		}
		card := Rect{x, y, w, card_h}
		y += card_h
		if _, visible := rail_clip(card, body); !visible {
			continue
		}
		fill(a, card, pal.surface_raised, radius)
		stroke(a, card, pal.border, radius)

		// Row 1: "<i>. <label>", the output length, move up/down and remove.
		row := Rect{card.x + pad_x, card.y + pad_y, card.width - 2 * pad_x, row_h}
		trash := cut_right(&row, row_h)
		down := cut_right(&row, row_h)
		up := cut_right(&row, row_h)
		_ = cut_right(&row, dp(a, 4))
		out_secs := max(0.1, f64(part.end_ms - part.start_ms) / 1000) / montage.part_speed(part)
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
		if icon_button(a, id_of("right_rail.part_remove", int(part.id)), trash, .Trash, "Remove from montage") {
			edit = Right_Rail_Remove{part.id}
		}

		// Row 2: the speed chips. A custom speed (set in the Editor) highlights none and shows its value.
		chip_x := card.x + pad_x
		chip_y := card.y + pad_y + row_h + row_gap
		labels := RIGHT_RAIL_SPEED_LABELS
		speeds := montage.SPEEDS
		custom := true
		for speed, k in speeds {
			chip_w := button_width(a, labels[k], .None, .Chip)
			chip := Rect{chip_x, chip_y, chip_w, chip_h}
			chip_x += chip_w + dp(a, RIGHT_RAIL_CHIP_GAP)
			selected := abs(montage.part_speed(part) - speed) < 0.000_000_001
			if selected {custom = false}
			chip_id := id_of(labels[k], int(part.id))
			if button(a, chip_id, chip, labels[k], .Chip, selected = selected) && !selected {
				edit = Right_Rail_Speed{part.id, speed}
			}
		}
		if custom {
			value_r := Rect{chip_x, chip_y, max(0, card.x + card.width - pad_x - chip_x), chip_h}
			text(a, value_r, editor_speed_label(montage.part_speed(part)), .Small, pal.accent)
		}

		// Row 3, only for parts whose footage left the buffer: preview and export skip them.
		if !covered {
			warning := "Footage pruned"
			warning_y := chip_y + chip_h + row_gap
			warning_r := Rect{card.x + pad_x, warning_y, pill_width(a, warning, .Warning), row_h}
			pill(a, warning_r, warning, .Warning, "This part's footage is no longer in the buffer")
		}
	}
	scroll_end(a, scroll_id, scroll, body, y + pad - origin)

	switch change in edit {
	case Right_Rail_Remove:
		_ = montage.remove_part(&a.montage, change.id)
		montage_changed(a)
	case Right_Rail_Move:
		_ = montage.move_part(&a.montage, change.id, change.delta)
		montage_changed(a)
	case Right_Rail_Speed:
		montage.set_speed(&a.montage, change.id, change.speed)
		montage_changed(a)
	}
}

// One word of the empty-queue text; glued words follow the previous one without a space.
@(private = "file")
Right_Rail_Word :: struct {
	text:     string,
	emphasis: bool,
	glued:    bool,
}

// Draws the empty-queue text, wrapped to area's width with "0.5x – 8x" emphasised, and returns its height.
@(private = "file")
right_rail_empty_text :: proc(a: ^App, area: Rect) -> f32 {
	pal := palette(a)
	runs := [?]struct {
		text:     string,
		emphasis: bool,
	} {
		{"Queue multiple clips here to stitch them together or speed up rotations (", false},
		{"0.5x – 8x", true},
		{"). Or leave empty to export a single clip directly.", false},
	}
	words := make([dynamic]Right_Rail_Word, 0, 32, context.temp_allocator)
	for run, run_index in runs {
		rest := run.text
		first := true
		for piece in strings.split_iterator(&rest, " ") {
			if len(piece) > 0 {
				glued := first && run_index > 0 && !strings.has_suffix(runs[run_index - 1].text, " ")
				append(&words, Right_Rail_Word{piece, run.emphasis, glued})
			}
			first = false
		}
	}

	line_height := dp(a, RIGHT_RAIL_EMPTY_LINE)
	space := text_width(a, " ", .Body)
	x := area.x
	y := area.y
	for i := 0; i < len(words); {
		// Measure the glued group starting at i so it wraps as one unit.
		end := i + 1
		group_w := right_rail_word_width(a, words[i])
		for end < len(words) && words[end].glued {
			group_w += right_rail_word_width(a, words[end])
			end += 1
		}
		if i > 0 {
			if x + space + group_w > area.x + area.width && x > area.x {
				x = area.x
				y += line_height
			} else {
				x += space
			}
		}
		for word in words[i:end] {
			word_w := right_rail_word_width(a, word)
			kind := Text_Kind.Strong if word.emphasis else Text_Kind.Body
			color := pal.text if word.emphasis else pal.muted
			text(a, Rect{x, y, word_w + 1, line_height}, word.text, kind, color)
			x += word_w
		}
		i = end
	}
	return y + line_height - area.y
}

@(private = "file")
right_rail_word_width :: proc(a: ^App, word: Right_Rail_Word) -> f32 {
	return text_width(a, word.text, Text_Kind.Strong if word.emphasis else Text_Kind.Body)
}

// Draws the Events / Clips half: tabs, the filter chips (Events only), the list and the shared footer.
right_rail_lists :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	area := r
	tabs := cut_top(&area, dp(a, RIGHT_RAIL_TAB_HEIGHT))
	filter_rects: [RIGHT_RAIL_CHIPS]Rect
	filter: Rect
	if a.buf.sidebar_tab == .Events {
		height := right_rail_filter_layout(a, area, &filter_rects)
		filter = cut_top(&area, height)
	}
	footer := cut_bottom(&area, 2 * dp(a, RAIL_FOOTER_PAD_Y) + dp(a, RAIL_FOOTER_CONTROL))

	scoped := services_scoped_events(a)
	switch a.buf.sidebar_tab {
	case .Events:
		right_rail_events(a, area, scoped)
	case .Clips:
		right_rail_clips(a, area)
	}

	// Tabs, filter bar and footer register after the list so rows scrolled underneath cannot be hit.
	_ = interact(a, id_of("right_rail.tabs"), tabs)
	line_h(a, tabs.x, tabs.x + tabs.width, tabs.y + tabs.height - 1, pal.border)
	half := tabs.width / 2
	labels := [Sidebar_Tab]string {
		.Events = fmt.tprintf("Events (%d)", len(scoped)),
		.Clips  = fmt.tprintf("Clips (%d)", len(a.clips)),
	}
	for tab in Sidebar_Tab {
		tab_r := Rect{tabs.x + f32(int(tab)) * half, tabs.y, half, tabs.height - 1}
		interaction := interact(a, id_of("right_rail.tab", int(tab)), tab_r)
		if interaction.clicked {
			a.buf.sidebar_tab = tab
		}
		selected := a.buf.sidebar_tab == tab
		color := pal.text if selected || interaction.hovered else pal.muted
		text(a, tab_r, labels[tab], Text_Kind.Strong if selected else Text_Kind.Body, color, .Center)
	}
	tab_t := slide_step(a, &a.rails.tab_slide, 1 if a.buf.sidebar_tab == .Clips else 0)
	underline := dp(a, RIGHT_RAIL_TAB_UNDERLINE)
	bar := Rect{tabs.x + tab_t * half, tabs.y + tabs.height - 1 - underline, half, underline}
	fill(a, bar, pal.accent, underline / 2)

	if a.buf.sidebar_tab == .Events {
		_ = interact(a, id_of("right_rail.filter"), filter)
		// All toggles every type on or off, like the timeline popup's "Show all".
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
	button_r := rect_inset(footer, dp(a, RAIL_FOOTER_PAD_X), dp(a, RAIL_FOOTER_PAD_Y))
	if button(a, id_of("right_rail.open_clips"), button_r, "Open Clips Folder", .Normal, .Folder) {
		services_open_folder(a, a.config.clips_dir)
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

// Draws the scoped events oldest first. A list scrolled to its bottom stays pinned there as events arrive.
@(private = "file")
right_rail_events :: proc(a: ^App, body: Rect, scoped: []events.Event) {
	pal := palette(a)
	scroll := &a.rails.events_scroll
	scroll_id := id_of("right_rail.events_scroll")
	pad := dp(a, RAIL_PADDING)
	gap := dp(a, RAIL_GAP)
	row_h := right_rail_row_height(a)
	count := len(scoped)
	content := 2 * pad + f32(count) * row_h + f32(max(count - 1, 0)) * gap
	if count == 0 {
		content = 2 * pad + dp(a, RAIL_LINE_SMALL)
	}
	// The widget unpins the list when the user scrolls away from its end; re-pin it once they scroll back to
	// the end (and on the first frame), judged against last frame's height, then hand scroll_begin this
	// frame's height so a pinned list lands on the newest row at once.
	if scroll.offset >= max(0, scroll.content - body.height) - 1 {
		scroll.pinned_bottom = true
	}
	scroll.content = content
	origin := scroll_begin(a, scroll_id, scroll, body)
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
		clock_buf: [16]u8
		clock := timeline.format_clock(e.timestamp_ms, clock_buf[:])
		sub := fmt.tprintf("%s · %s", e.map_name, clock) if len(e.map_name) > 0 else fmt.tprintf("%s", clock)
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
	scroll := &a.rails.clips_scroll
	scroll_id := id_of("right_rail.clips_scroll")
	pad := dp(a, RAIL_PADDING)
	gap := dp(a, RAIL_GAP)
	row_h := right_rail_row_height(a)
	count := len(a.clips)
	content := 2 * pad + f32(count) * row_h + f32(max(count - 1, 0)) * gap
	if count == 0 {
		content = 2 * pad + dp(a, RAIL_LINE_SMALL)
	}
	origin := scroll_begin(a, scroll_id, scroll, body)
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
		clock_buf: [16]u8
		clock := timeline.format_clock(clip.created_ms, clock_buf[:])
		sub := fmt.tprintf("%s · %s", rail_format_bytes(clip.size), clock)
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
	if visible, ok := rail_clip(row, clip); ok {
		interaction = interact(a, id, visible)
	}
	if interaction.hovered {
		fill(a, row, pal.surface_raised, radius)
	}
	pad_x := dp(a, RIGHT_RAIL_LIST_PAD_X)
	size := dp(a, RIGHT_RAIL_BADGE)
	badge_r := Rect{row.x + pad_x, row.y + (row.height - size) / 2, size, size}
	// The badge sits on an opaque base so the ace glow, drawn first and kept tight and faint, only rims it,
	// even where the raised surface is translucent (on fullscreen's glass); the ace glyph goes on a layer
	// above so nothing drawn for the badge can cover it.
	if glows {
		glow(a, badge_r, rail_alpha(color, 0.35), radius, dp(a, 3))
		fill(a, badge_r, pal.surface, radius)
	}
	if badge {
		fill(a, badge_r, pal.surface_raised, radius)
		fill(a, badge_r, rail_alpha(color, 0.18), radius)
	}
	if glows {
		stroke(a, badge_r, rail_alpha(color, 0.85), radius)
		layer_push(a, clip)
	}
	glyph_draw(a, glyph, rail_square(badge_r, dp(a, RIGHT_RAIL_BADGE_GLYPH)), color)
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
