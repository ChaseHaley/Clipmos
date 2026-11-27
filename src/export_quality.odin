package main

// The quality popup the Copy and Export buttons of the dock and the Editor open: the export package's
// compressions, each with what it does and the size the export is expected to come out at; choosing one
// starts the export at it. The last choice is highlighted when the popup next opens; every launch starts at
// Original (lossless).

import "core:fmt"
import "core:math"
import "clipmos:export"
import "cosmos:ui"

/*
The popup: open for an export of `source` to `target`, above `anchor`, the button it opened from, which
reports itself every frame it draws (`seen`); a button no longer drawn closes the popup, except on the
frame it opened (`fresh`), when a shortcut may open it before a hidden fullscreen dock draws its button.
`highlight` is the row the pointer or the arrow keys are on, `sizes` the estimates taken when it opened,
and `compression` the quality last exported at.
*/
Export_Quality :: struct {
	compression: export.Compression,
	open:        bool,
	source:      Export_Source,
	target:      Export_Target,
	highlight:   export.Compression,
	sizes:       [export.Compression]i64,
	anchor:      Rect,
	seen:        bool,
	fresh:       bool,
}

// Opens the popup for an export of `source` to `target`, or closes it when it is already open for that one.
export_quality_toggle :: proc(a: ^App, source: Export_Source, target: Export_Target) {
	q := &a.export_quality
	if export_quality_showing(a, source, target) {
		q.open = false
		return
	}
	timeline_menu_close(a)
	a.topbar.menu_open = false
	q.open, q.source, q.target = true, source, target
	q.highlight = q.compression
	q.sizes = jobs_export_sizes(a, source, target)
	q.fresh = true
	a.dirty = true
}

// Whether the popup is open for an export of `source` to `target`.
export_quality_showing :: proc(a: ^App, source: Export_Source, target: Export_Target) -> bool {
	q := a.export_quality
	return q.open && q.source == source && q.target == target
}

// Reports the button `r` that opens the popup for `source` and `target`, every frame it is drawn.
export_quality_anchor :: proc(a: ^App, source: Export_Source, target: Export_Target, r: Rect) {
	q := &a.export_quality
	if export_quality_showing(a, source, target) {q.anchor, q.seen = r, true}
}

/*
Draws the open popup over everything, above its button (below it when there is no room above): every
compression with what it does and the expected size. A click or Enter exports at the highlighted one and
closes; Up and Down move the highlight. A press outside it (other than on the button, which toggles),
Escape, a modal or the button going away closes it.
*/
export_quality_popup_draw :: proc(a: ^App) {
	q := &a.export_quality
	seen, fresh := q.seen, q.fresh
	q.seen, q.fresh = false, false
	if !q.open {return}
	if (!seen && !fresh) || modal_open(a) || key_pressed(a, .Escape) {
		q.open = false
		return
	}
	// Opened by a shortcut before its button drew: it shows from the next frame, at the button.
	if !seen {
		a.dirty = true
		return
	}
	if key_pressed(a, .Arrow_Up) {q.highlight = export.Compression(max(int(q.highlight) - 1, 0))}
	if key_pressed(a, .Arrow_Down) {
		q.highlight = export.Compression(min(int(q.highlight) + 1, len(export.Compression) - 1))
	}
	if key_pressed(a, .Enter) || key_pressed(a, .Numpad_Enter) {
		export_quality_choose(a, q.highlight)
		return
	}
	pal := palette(a)
	pad, row_h, inset, gap := dp(a, 5), dp(a, 24), dp(a, 8), dp(a, 12)
	name_w, hint_w, size_w: f32
	for c in export.Compression {
		name_w = max(name_w, text_width(a, export_quality_label(c), .Body))
		hint_w = max(hint_w, text_width(a, export_quality_hint(c), .Small))
		size_w = max(size_w, text_width(a, export_quality_size(q.sizes[c]), .Small))
	}
	width := max(q.anchor.width, pad * 2 + inset * 2 + name_w + gap + hint_w + gap + size_w)
	height := pad * 2 + f32(len(export.Compression)) * row_h
	x := clamp(q.anchor.x + q.anchor.width - width, 0, max(0, f32(a.width) - width))
	y := q.anchor.y - dp(a, 4) - height
	if y < 0 {y = min(q.anchor.y + q.anchor.height + dp(a, 4), max(0, f32(a.height) - height))}
	panel := Rect{math.round(x), math.round(y), width, height}

	layer_push(a, Rect{0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	glass_popup(a, panel)
	_ = interact(a, id_of("export_quality.panel"), panel)
	body := rect_inset(panel, pad, pad)
	for c in export.Compression {
		row := cut_top(&body, row_h)
		hit := interact(a, id_of("export_quality.item", int(c)), row, .Hand)
		if hit.hovered {q.highlight = c}
		if c == q.highlight {
			fill(a, row, pal.selection, ui.pill_radius(row))
		}
		content := rect_inset(row, inset, 0)
		text(a, cut_left(&content, name_w + gap), export_quality_label(c), .Body, pal.text)
		text(a, cut_right(&content, size_w), export_quality_size(q.sizes[c]), .Small, pal.text, .Right)
		text(a, content, export_quality_hint(c), .Small, pal.muted)
		if hit.clicked {
			export_quality_choose(a, c)
			return
		}
	}
	pressed := a.ui.mouse_pressed != {}
	if pressed && !rect_contains(panel, a.ui.pointer) && !rect_contains(q.anchor, a.ui.pointer) {
		q.open = false
	}
}

// Closes the popup and starts its export at `c`, which the next popup highlights first.
@(private = "file")
export_quality_choose :: proc(a: ^App, c: export.Compression) {
	q := &a.export_quality
	q.compression, q.open = c, false
	switch q.source {
	case .Clip:
		jobs_export_clip(a, q.target, c)
	case .Editor:
		jobs_export_editor(a, q.target, c)
	}
}

// The compression's name.
@(private = "file")
export_quality_label :: proc(c: export.Compression) -> string {
	switch c {
	case .Original:
		return "Original"
	case .Smaller:
		return "Smaller"
	case .Compact:
		return "Compact"
	}
	return ""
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

// An expected size as the popup shows it, valid for this frame: "" when there is nothing to export.
@(private = "file")
export_quality_size :: proc(bytes: i64) -> string {
	if bytes <= 0 {return ""}
	return fmt.tprintf("~%s", rail_format_bytes(bytes))
}
