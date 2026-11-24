package main

// The compression picker beside the Save Clip / Export Montage buttons of the dock and the Editor: a button
// showing the session's choice that opens a small popup of the export package's compressions. The choice
// lasts until Clipmos quits; every launch starts at Original (lossless). Copies to the clipboard ignore it.

import "core:fmt"
import "core:math"
import "clipmos:export"
import "cosmos:ui"

// The compression Save uses, and the popup: open above `anchor`, the picker button, which the view reports
// every frame it draws it (`seen`); a button no longer drawn closes the popup.
Export_Quality :: struct {
	compression: export.Compression,
	open:        bool,
	anchor:      Rect,
	seen:        bool,
}

@(private = "file")
EXPORT_QUALITY_TIP ::
	"Quality of saved clips and montages. Original keeps the recording untouched; Smaller and Compact " +
	"re-encode it into a much smaller file for sharing, losing some detail and taking longer."

// The picker's widest button over every compression, so choosing one never shifts the row; `short` drops
// the "Quality: " prefix for a narrow row.
export_quality_width :: proc(a: ^App, short: bool) -> f32 {
	w: f32
	for c in export.Compression {
		w = max(w, button_width(a, export_quality_label(c, short), .Down))
	}
	return w
}

// Draws the picker button in `r`; a click opens or closes the popup.
export_quality_button :: proc(a: ^App, id: Id, r: Rect, short: bool, enabled: bool) {
	q := &a.export_quality
	label := export_quality_label(q.compression, short)
	if button(a, id, r, label, .Normal, .Down, enabled, q.open, EXPORT_QUALITY_TIP) {
		open := !q.open
		timeline_menu_close(a)
		q.open = open
	}
	q.anchor, q.seen = r, true
}

/*
Draws the open popup over everything, above the picker button (below it when there is no room above):
every compression with what it does, the chosen one checked. A click chooses and closes; a press outside it
(other than on the button, which toggles), Escape, a modal or the button going away closes it.
*/
export_quality_popup_draw :: proc(a: ^App) {
	q := &a.export_quality
	seen := q.seen
	q.seen = false
	if !q.open {return}
	if !seen || modal_open(a) || key_pressed(a, .Escape) {
		q.open = false
		return
	}
	pal := palette(a)
	pad, row_h, check, gap := dp(a, 5), dp(a, 24), dp(a, 14), dp(a, 12)
	name_w, hint_w: f32
	for c in export.Compression {
		name_w = max(name_w, text_width(a, export_quality_label(c, true), .Body))
		hint_w = max(hint_w, text_width(a, export_quality_hint(c), .Small))
	}
	width := max(q.anchor.width, pad * 2 + dp(a, 16) + check + dp(a, 6) + name_w + gap + hint_w)
	height := pad * 2 + f32(len(export.Compression)) * row_h
	x := clamp(q.anchor.x + q.anchor.width - width, 0, max(0, f32(a.width) - width))
	y := q.anchor.y - dp(a, 4) - height
	if y < 0 {y = min(q.anchor.y + q.anchor.height + dp(a, 4), max(0, f32(a.height) - height))}
	panel := Rect{math.round(x), math.round(y), width, height}

	layer_push(a, Rect{0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	radius := ui.RADIUS_OVERLAY * a.scale
	glow(a, panel, pal.scrim, radius, dp(a, 12))
	fill(a, panel, pal.surface_raised, radius)
	stroke(a, panel, pal.border, radius, 1)
	_ = interact(a, id_of("export_quality.panel"), panel)
	body := rect_inset(panel, pad, pad)
	for c in export.Compression {
		row := cut_top(&body, row_h)
		hit := interact(a, id_of("export_quality.item", int(c)), row, .Hand)
		if hit.hovered {
			fill(a, row, pal.selection, ui.RADIUS_CONTROL * a.scale)
		}
		content := rect_inset(row, dp(a, 8), 0)
		mark := cut_left(&content, check)
		if c == q.compression {
			mark_r := Rect{mark.x, math.round(row.y + (row.height - check) / 2), check, check}
			glyph_draw(a, .Check, mark_r, pal.accent)
		}
		_ = cut_left(&content, dp(a, 6))
		text(a, cut_left(&content, name_w + gap), export_quality_label(c, true), .Body, pal.text)
		text(a, content, export_quality_hint(c), .Small, pal.muted)
		if hit.clicked {
			q.compression = c
			q.open = false
			return
		}
	}
	pressed := a.ui.mouse_pressed != {}
	if pressed && !rect_contains(panel, a.ui.pointer) && !rect_contains(q.anchor, a.ui.pointer) {
		q.open = false
	}
}

// The compression's name, after "Quality: " unless `short`; a constant or temp-allocated.
@(private = "file")
export_quality_label :: proc(c: export.Compression, short: bool) -> string {
	name: string
	switch c {
	case .Original:
		name = "Original"
	case .Smaller:
		name = "Smaller"
	case .Compact:
		name = "Compact"
	}
	return name if short else fmt.tprintf("Quality: %s", name)
}

// What the compression does, beside its name in the popup.
@(private = "file")
export_quality_hint :: proc(c: export.Compression) -> string {
	switch c {
	case .Original:
		return "Lossless, fastest"
	case .Smaller:
		return "Up to 1080p"
	case .Compact:
		return "720p, smallest"
	}
	return ""
}
