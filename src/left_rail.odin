package main

import "core:fmt"
import "core:math"
import "core:strings"
import "clipmos:events"
import "clipmos:timeline"
import "cosmos:ui"

// Shared rail metrics in DIPs (spec-buffer-ui 2.1): the fixed rail-head, the scrolling rail-body's padding
// and item gap, and the line heights the cards and rows lay their text out on.
RAIL_HEAD_HEIGHT :: 28
RAIL_HEAD_INSET :: 10
RAIL_PADDING :: 8
RAIL_GAP :: 6
RAIL_ICON :: 22
RAIL_LINE_BODY :: 16
RAIL_LINE_SMALL :: 15
RAIL_CARD_PAD_X :: 8
RAIL_CARD_PAD_Y :: 7
RAIL_FOOTER_PAD_X :: 8
RAIL_FOOTER_PAD_Y :: 7
RAIL_FOOTER_CONTROL :: 28

// Left-rail metrics in DIPs (spec-buffer-ui 3): session card title/sub gap, the compact trash button inside a
// session card, the rounds sub-header margins, round tiles and the continuous-mode note's padding.
LEFT_RAIL_TITLE_GAP :: 2
LEFT_RAIL_CARD_ICON :: 20
LEFT_RAIL_ROUNDS_MARGIN_TOP :: 6
LEFT_RAIL_ROUNDS_MARGIN_BOTTOM :: 2
LEFT_RAIL_TILE_PAD_X :: 6
LEFT_RAIL_TILE_PAD_Y :: 5
LEFT_RAIL_TILE_GAP :: 4
LEFT_RAIL_TILE_GLYPH :: 12
LEFT_RAIL_NOTE_PAD_X :: 4
LEFT_RAIL_NOTE_PAD_Y :: 6
LEFT_RAIL_MENU_ALPHA :: 0.65

// The confirmation text of the Clear Buffer button (spec-buffer-ui 3.4).
LEFT_RAIL_CLEAR_MESSAGE ::
	"Delete all completed segments and events in your rolling buffer? (Saved clips and kept sessions are " +
	"untouched.)"

// Scroll and text-field state of both rails. The scroll offsets survive across frames so each list keeps its
// position; the title field mirrors a.montage.title while the user is not typing in it.
Rails :: struct {
	left_scroll:      Scroll,
	montage_scroll:   Scroll,
	events_scroll:    Scroll,
	clips_scroll:     Scroll,
	title:            Field,
	// The session card Shift+click marks a range from: the last one clicked, -1 for none.
	session_anchor:   int,
	// The session the playhead was in last frame (-1 for none), so the list reveals it when it changes.
	playhead_session: int,
}

rails_init :: proc(a: ^App) {
	field_set(&a.rails.title, a.montage.title)
	a.rails.session_anchor = -1
	a.rails.playhead_session = -1
}

// Frees the rails' field, the selected session id and the session marks, which a.buf owns.
rails_destroy :: proc(a: ^App) {
	field_destroy(&a.rails.title)
	if len(a.buf.selected_session) > 0 {
		delete(a.buf.selected_session)
	}
	a.buf.selected_session = ""
	services_unmark_sessions(a)
	delete(a.buf.marked_sessions)
	a.buf.marked_sessions = nil
}

// Draws the Buffer view's left rail: the "Sessions" head with Clear Buffer and Refresh, then the scrolling
// list of the Full Rolling Buffer card, one card per session (oldest first) and, for a selected session,
// its rounds grid or the continuous-mode note.
left_rail_draw :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	fill(a, r, pal.surface)
	line_v(a, r.x + r.width - 1, r.y, r.y + r.height, pal.border)
	area := r
	_ = cut_right(&area, 1)
	left_rail_content(a, area)
}

// The left rail's head and list in `r`, without the rail's background and edge, which fullscreen's glass
// island replaces.
left_rail_content :: proc(a: ^App, r: Rect) {
	area := r
	head := cut_top(&area, dp(a, RAIL_HEAD_HEIGHT))
	// The body registers its hit areas first so the head, registered afterwards, sits on top of any card
	// scrolled underneath it.
	left_rail_body(a, area)
	left_rail_head(a, head)
}

@(private = "file")
left_rail_head :: proc(a: ^App, head: Rect) {
	pal := palette(a)
	_ = interact(a, id_of("left_rail.head"), head)
	line_h(a, head.x, head.x + head.width, head.y + head.height - 1, pal.border)
	inner := rect_inset(head, dp(a, RAIL_HEAD_INSET), 0)
	icon := dp(a, RAIL_ICON)
	refresh := rail_square(cut_right(&inner, icon), icon)
	_ = cut_right(&inner, dp(a, 2))
	clear_r := rail_square(cut_right(&inner, icon), icon)
	caption := "Sessions"
	if n := len(a.buf.marked_sessions); n > 0 {caption = fmt.tprintf("Sessions · %d marked", n)}
	text(a, inner, caption, .Caption, pal.muted)

	can_clear := len(services_segments(a)) > 0 || len(a.event_store.events) > 0
	tip := "Clear entire rolling buffer (keeps saved clips)"
	if icon_button(a, id_of("left_rail.clear"), clear_r, .Trash, tip, can_clear) {
		confirm_open(a, LEFT_RAIL_CLEAR_MESSAGE, "Clear Buffer", Confirm_Clear_Buffer{})
	}
	if icon_button(a, id_of("left_rail.refresh"), refresh, .Refresh, "Refresh buffer") {
		services_refresh(a)
	}
}

@(private = "file")
left_rail_body :: proc(a: ^App, body: Rect) {
	pal := palette(a)
	scroll := &a.rails.left_scroll
	scroll_id := id_of("left_rail.scroll")
	pad := dp(a, RAIL_PADDING)
	gap := dp(a, RAIL_GAP)
	origin := scroll_begin(a, scroll_id, scroll, body)
	x := body.x + pad
	w := body.width - 2 * pad
	card_h := left_rail_card_height(a)
	y := origin + pad

	// The Full Rolling Buffer entry: selecting it never seeks. Kept sessions are not part of its total.
	rolling_secs, _, kept_secs := services_rolling_totals(a)
	duration_buf, kept_buf: [32]u8
	rolling := timeline.format_duration(rolling_secs, duration_buf[:])
	sub := fmt.tprintf("%d segs · %s", len(services_segments(a)), rolling)
	if kept_secs > 0 {sub = fmt.tprintf("%s · %s kept", sub, timeline.format_duration(kept_secs, kept_buf[:]))}
	full := Rect{x, y, w, card_h}
	full_card := Left_Rail_Card {
		title       = "Full Rolling Buffer",
		sub         = sub,
		title_color = pal.accent,
		selected    = a.buf.selected_session == "",
	}
	if left_rail_card(a, id_of("left_rail.full"), full, body, full_card) {
		left_rail_select(a, "")
		services_unmark_sessions(a)
		a.buf.active_round = -1
		timeline_fit(a)
	}
	y += card_h

	// The session the playhead is in is marked like an outline's current section; when that changes the
	// list scrolls it into view.
	playhead := services_playhead_session(a)
	reveal := playhead != a.rails.playhead_session
	a.rails.playhead_session = playhead
	for &session, i in a.sessions {
		y += gap
		card := Rect{x, y, w, card_h}
		y += card_h
		if reveal && i == playhead && (card.y < body.y || card.y + card.height > body.y + body.height) {
			scroll.offset += card.y - (body.y + (body.height - card.height) / 2)
			a.dirty = true
		}
		if _, visible := rail_clip(card, body); !visible {
			continue
		}
		icon := dp(a, LEFT_RAIL_CARD_ICON)
		inset := (dp(a, RAIL_CARD_PAD_Y) * 2 + dp(a, RAIL_LINE_BODY) - icon) / 2
		trash := Rect{card.x + card.width - inset - icon, card.y + inset, icon, icon}
		keep := Rect{trash.x - icon - dp(a, 2), trash.y, icon, icon}
		kept := services_session_kept(a, session.id)

		secs := max(1, f64(session.end_ms - session.start_ms) / 1000)
		session_buf: [32]u8
		start_buf, end_buf: [16]u8
		start_clock := timeline.format_clock(session.start_ms, start_buf[:])
		end_clock := timeline.format_clock(session.end_ms, end_buf[:])
		info := Left_Rail_Card {
			title         = session.title,
			sub           = fmt.tprintf(
				"%s · %s%s",
				session.subtitle,
				timeline.format_duration(secs, session_buf[:]),
				" · Kept" if kept else "",
			),
			title_color   = pal.text,
			selected      = a.buf.selected_session == session.id || services_session_marked(a, session.id),
			de_emphasised = session.is_menu,
			current       = i == playhead,
			title_inset   = trash.x + trash.width - keep.x + inset,
			exclude       = Rect{keep.x, keep.y, trash.x + trash.width - keep.x, icon},
			tooltip       = fmt.tprintf(
				"%s–%s · Ctrl+click or Shift+click to mark several",
				start_clock[:5],
				end_clock[:5],
			),
		}
		if left_rail_card(a, id_of("left_rail.session", i), card, body, info) {
			left_rail_session_click(a, i)
		}
		keep_tip := "Keep this session: never pruned or cleared and not counted in the rolling buffer"
		if kept {keep_tip = "Kept: click to return this session to the rolling buffer"}
		if icon_button(a, id_of("left_rail.session_keep", i), keep, .Shield_Check, keep_tip, true, .Ghost, kept) {
			services_keep_session(a, session.id, !kept)
		}
		// The trash of a marked card deletes every marked session; any other deletes just its own.
		ids := []string{session.id}
		delete_tip := fmt.tprintf(`Delete session "%s"`, session.title)
		if services_session_marked(a, session.id) && len(a.buf.marked_sessions) > 1 {
			ids = a.buf.marked_sessions[:]
			delete_tip = fmt.tprintf("Delete the %d marked sessions", len(ids))
		}
		if icon_button(a, id_of("left_rail.session_delete", i), trash, .Trash, delete_tip) {
			owned := make([]string, len(ids))
			for id, k in ids {owned[k] = strings.clone(id)}
			label := "Delete Session" if len(ids) == 1 else "Delete Sessions"
			confirm_open(a, services_delete_sessions_prompt(a, ids), label, Confirm_Delete_Sessions{owned})
		}
	}

	if active := services_active_session(a); active != nil {
		if len(active.rounds) > 0 {
			y += dp(a, LEFT_RAIL_ROUNDS_MARGIN_TOP)
			header := Rect{body.x, y, body.width, dp(a, RAIL_HEAD_HEIGHT)}
			line_h(a, header.x, header.x + header.width, header.y, pal.border)
			caption := fmt.tprintf("Rounds (%d)", len(active.rounds))
			text(a, rect_inset(header, dp(a, RAIL_HEAD_INSET), 0), caption, .Caption, pal.muted)
			y += header.height + dp(a, LEFT_RAIL_ROUNDS_MARGIN_BOTTOM)
			y = left_rail_rounds(a, active, Rect{x, y, w, 0}, body)
		} else {
			note := fmt.tprintf("Continuous mode (%s) — scrub & zoom freely on the timeline.", active.subtitle)
			pad_x := dp(a, LEFT_RAIL_NOTE_PAD_X)
			pad_y := dp(a, LEFT_RAIL_NOTE_PAD_Y)
			area := Rect{x + pad_x, y + pad_y, w - 2 * pad_x, body.height}
			y += text_wrap(a, area, note, .Small, pal.muted) + 2 * pad_y
		}
	}
	scroll_end(a, scroll_id, scroll, body, y + pad - origin)
}

// A click on session card `i`: plain selects it, seeks to it and drops the marks; Ctrl toggles its mark,
// first marking the selected session; Shift marks the range from the last clicked card.
@(private = "file")
left_rail_session_click :: proc(a: ^App, i: int) {
	session := a.sessions[i]
	anchor := a.rails.session_anchor
	switch {
	case .Shift in a.ui.modifiers && 0 <= anchor && anchor < len(a.sessions):
		for k in min(anchor, i) ..= max(anchor, i) {
			services_mark_session(a, a.sessions[k].id, true)
		}
	case .Control in a.ui.modifiers:
		if len(a.buf.marked_sessions) == 0 && a.buf.selected_session != "" {
			services_mark_session(a, a.buf.selected_session, true)
		}
		services_mark_session(a, session.id, !services_session_marked(a, session.id))
		a.rails.session_anchor = i
	case:
		services_unmark_sessions(a)
		left_rail_select(a, session.id)
		a.buf.active_round = -1
		viewer_seek_ms(a, session.start_ms)
		timeline_fit_span(a, session.start_ms, session.end_ms)
		a.rails.session_anchor = i
	}
}

// What a session card shows. exclude is a control inside the card (the trash button) whose clicks must not
// select the card; title_inset keeps the title clear of it; current marks the session the playhead is in.
@(private = "file")
Left_Rail_Card :: struct {
	title, sub:    string,
	title_color:   [4]f32,
	selected:      bool,
	de_emphasised: bool,
	current:       bool,
	title_inset:   f32,
	exclude:       Rect,
	tooltip:       string,
}

@(private = "file")
left_rail_card_height :: proc(a: ^App) -> f32 {
	pad_y := dp(a, RAIL_CARD_PAD_Y)
	return 2 * pad_y + dp(a, RAIL_LINE_BODY) + dp(a, LEFT_RAIL_TITLE_GAP) + dp(a, RAIL_LINE_SMALL)
}

// Draws one session card and reports whether it was clicked outside its excluded control. Menu sessions are
// de-emphasised unless selected; hover and selection outline the card in the accent.
@(private = "file")
left_rail_card :: proc(a: ^App, id: Id, r: Rect, clip: Rect, card: Left_Rail_Card) -> (clicked: bool) {
	pal := palette(a)
	interaction: Interaction
	if visible, ok := rail_clip(r, clip); ok {
		interaction = interact(a, id, visible)
		if len(card.tooltip) > 0 {
			tooltip_set(a, id, visible, card.tooltip)
		}
	}
	excluded := card.exclude.width > 0 && rect_contains(card.exclude, interaction.pos)
	clicked = interaction.clicked && !excluded

	emphasis: f32 = 1
	if card.de_emphasised && !card.selected {
		emphasis = LEFT_RAIL_MENU_ALPHA
	}
	radius := ui.RADIUS_CONTROL * a.scale
	outline := pal.faint if card.de_emphasised else pal.border
	if card.selected || (interaction.hovered && !excluded) {
		outline = pal.accent
	}
	fill(a, r, pal.selection if card.selected else rail_alpha(pal.surface_raised, emphasis), radius)
	stroke(a, r, rail_alpha(outline, emphasis), radius)
	if card.current {
		// An accent bar down the left edge, inside the outline, as an outline marks its current section.
		inset := dp(a, 3)
		fill(a, {r.x + inset, r.y + inset * 2, dp(a, 3), r.height - inset * 4}, pal.accent, dp(a, 1.5))
	}

	pad_x := dp(a, RAIL_CARD_PAD_X)
	pad_y := dp(a, RAIL_CARD_PAD_Y)
	title_r := Rect{r.x + pad_x, r.y + pad_y, r.width - 2 * pad_x - card.title_inset, dp(a, RAIL_LINE_BODY)}
	text(a, title_r, card.title, .Strong, rail_alpha(card.title_color, emphasis))
	sub_y := title_r.y + title_r.height + dp(a, LEFT_RAIL_TITLE_GAP)
	sub_r := Rect{r.x + pad_x, sub_y, r.width - 2 * pad_x, dp(a, RAIL_LINE_SMALL)}
	text(a, sub_r, card.sub, .Small, rail_alpha(pal.muted, emphasis))
	return
}

// Draws the selected session's rounds as a two-column grid of tiles starting at area's top-left and returns
// the y below the grid. Tiles are keyed by start_ms because round numbers can repeat.
@(private = "file")
left_rail_rounds :: proc(a: ^App, session: ^events.Session_Block, area: Rect, clip: Rect) -> f32 {
	pal := palette(a)
	gap := dp(a, LEFT_RAIL_TILE_GAP)
	pad_x := dp(a, LEFT_RAIL_TILE_PAD_X)
	pad_y := dp(a, LEFT_RAIL_TILE_PAD_Y)
	tile_h := 2 * pad_y + dp(a, RAIL_LINE_SMALL)
	column_w := (area.width - gap) / 2
	radius := ui.RADIUS_CONTROL * a.scale
	// The round the playhead is in gets the session card's accent bar, as an outline marks its section.
	playhead, has_playhead := viewer_current_ms(a)
	if viewer_previewing(a) {has_playhead = false}

	for round, i in session.rounds {
		column := f32(i % 2)
		row := f32(i / 2)
		tile := Rect{area.x + column * (column_w + gap), area.y + row * (tile_h + gap), column_w, tile_h}
		visible, ok := rail_clip(tile, clip)
		if !ok {
			continue
		}
		interaction := interact(a, id_of("left_rail.round", int(round.start_ms)), visible)
		active := a.buf.active_round == round.round_num && a.buf.has_in && a.buf.in_ms == round.start_ms
		if interaction.clicked {
			viewer_seek_ms(a, round.start_ms)
			if clip_round(a, round) {
				notify(a, .Info, fmt.tprintf("Selected Round %d", round.round_num))
				active = true
			}
		}

		// The 3K, 4K and ACE tiers take the colour of the matching multikill event, increasingly strong; the
		// ACE tile also glows.
		tag := ""
		tag_glyph := Glyph.None
		tag_color := pal.text
		tier := 0
		#partial switch round.best {
		case .K5:
			tag, tag_glyph, tier = "5K", .Crown, 3
			tag_color = event_color(a, .Multikill_5k)
		case .K4:
			tag, tier = "4K", 2
			tag_color = event_color(a, .Multikill_4k)
		case .K3:
			tag, tier = "3K", 1
			tag_color = event_color(a, .Multikill_3k)
		case .K2:
			tag = "2K"
		case .Defuse:
			tag_glyph = .Shield_Check
			tag_color = event_color(a, .Bomb_Defused)
		case .Plant:
			tag_glyph = .Bomb
			tag_color = event_color(a, .Bomb_Planted)
		}
		fill_alpha := [4]f32{0, 0.12, 0.22, 0.32}
		edge_alpha := [4]f32{0, 0.45, 0.7, 1}
		// The ACE glow lies under an opaque base, so it only rims the tile even where the raised surface is
		// translucent (on fullscreen's glass).
		if tier == 3 {
			glow(a, tile, tag_color, radius, dp(a, 8))
			fill(a, tile, pal.surface, radius)
		}
		fill(a, tile, pal.surface_raised, radius)
		// Won rounds are tinted green and lost ones red; a multikill tier's colour lies over that.
		outcome_color := pal.border
		switch round.outcome {
		case .Won:
			outcome_color = pal.success
		case .Lost:
			outcome_color = pal.danger
		case .Unknown:
		}
		if round.outcome != .Unknown {
			fill(a, tile, rail_alpha(outcome_color, 0.16), radius)
			outcome_color = rail_alpha(outcome_color, 0.6)
		}
		if tier > 0 {
			fill(a, tile, rail_alpha(tag_color, fill_alpha[tier]), radius)
		}
		outline := rail_alpha(tag_color, edge_alpha[tier]) if tier > 0 else outcome_color
		if active {
			fill(a, tile, rail_alpha(pal.selection, 0.6), radius)
			stroke(a, tile, pal.accent, radius, dp(a, 2))
		} else {
			stroke(a, tile, pal.accent if interaction.hovered else outline, radius)
		}
		if has_playhead && round.start_ms <= playhead && playhead < round.end_ms {
			bar := dp(a, 2)
			fill(a, {tile.x + bar, tile.y + bar * 2, bar, tile.height - bar * 4}, pal.accent, bar / 2)
		}

		inner := rect_inset(tile, pad_x, pad_y)
		number := fmt.tprintf("R%d", round.round_num)
		text(a, inner, number, .Strong, pal.text)
		// A round with kills but no multikill gets a small accent dot after its number.
		if round.kills > 0 && round.best < .K2 {
			dot := dp(a, 5)
			x := inner.x + text_width(a, number, .Strong) + dp(a, 4)
			fill(a, {x, math.round(inner.y + (inner.height - dot) / 2), dot, dot}, pal.accent, dot / 2)
		}
		glyph_size := dp(a, LEFT_RAIL_TILE_GLYPH)
		if len(tag) > 0 {
			tag_w := text_width(a, tag, .Strong)
			text(a, cut_right(&inner, tag_w), tag, .Strong, tag_color, .Right)
			_ = cut_right(&inner, dp(a, 3))
		}
		if tag_glyph != .None {
			glyph_draw(a, tag_glyph, rail_square(cut_right(&inner, glyph_size), glyph_size), tag_color)
		}
	}
	rows := (len(session.rounds) + 1) / 2
	if rows == 0 {
		return area.y
	}
	return area.y + f32(rows) * tile_h + f32(rows - 1) * gap
}

// Selects the session with the given id ("" = Full Rolling Buffer). a.buf.selected_session owns its text.
@(private = "file")
left_rail_select :: proc(a: ^App, id: string) {
	if a.buf.selected_session == id {
		return
	}
	if len(a.buf.selected_session) > 0 {
		delete(a.buf.selected_session)
	}
	a.buf.selected_session = strings.clone(id) if len(id) > 0 else ""
}

// Returns c with its alpha scaled by k.
@(private)
rail_alpha :: proc(c: [4]f32, k: f32) -> [4]f32 {
	return {c[0], c[1], c[2], c[3] * k}
}

// Intersects r with clip; ok is false when nothing of r is inside clip.
@(private)
rail_clip :: proc(r, clip: Rect) -> (visible: Rect, ok: bool) {
	x0 := max(r.x, clip.x)
	y0 := max(r.y, clip.y)
	x1 := min(r.x + r.width, clip.x + clip.width)
	y1 := min(r.y + r.height, clip.y + clip.height)
	if x1 <= x0 || y1 <= y0 {
		return {}, false
	}
	return {x0, y0, x1 - x0, y1 - y0}, true
}

// A size x size square centred in r.
@(private)
rail_square :: proc(r: Rect, size: f32) -> Rect {
	return {r.x + (r.width - size) / 2, r.y + (r.height - size) / 2, size, size}
}

// Formats a byte count like the prototype: whole KB below 1 MB, one decimal in MB, two in GB.
@(private)
rail_format_bytes :: proc(bytes: i64, allocator := context.temp_allocator) -> string {
	kib :: 1024.0
	value := f64(bytes)
	switch {
	case value < kib * kib:
		return fmt.aprintf("%.0f KB", value / kib, allocator = allocator)
	case value < kib * kib * kib:
		return fmt.aprintf("%.1f MB", value / (kib * kib), allocator = allocator)
	}
	return fmt.aprintf("%.2f GB", value / (kib * kib * kib), allocator = allocator)
}
