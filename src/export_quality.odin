package main

// The quality popup the Copy and Export buttons of the dock and the Editor open: the export package's
// compressions, each with what it does and the size the export is expected to come out at (export.plan);
// choosing one starts the export at it. A quality whose export cannot be made within its size (for a copy,
// the clipboard limit) is disabled. The last choice is highlighted when the popup next opens; every launch
// starts at Original (lossless).

import "core:fmt"
import "clipmos:export"

/*
The popup: open for an export of `source` to `target`, above the button it opened from. `highlight` is the
row the pointer or the arrow keys are on, `plans` what each quality's export was expected to come to when it
opened, and `compression` the quality last exported at.
*/
Export_Quality :: struct {
	compression: export.Compression,
	source:      Export_Source,
	target:      Export_Target,
	highlight:   export.Compression,
	plans:       [export.Compression]export.Plan,
}

// The buttons that open the popup for each export, which anchor it.
@(private = "file")
EXPORT_QUALITY_BUTTONS :: [Export_Source][Export_Target]string {
	.Clip = {.Save = "dock.export", .Copy = "dock.copy"},
	.Editor = {.Save = "editor.export", .Copy = "editor.copy"},
}

@(private = "file")
export_quality_anchor :: proc(source: Export_Source, target: Export_Target) -> Id {
	buttons := EXPORT_QUALITY_BUTTONS
	return id_of(buttons[source][target])
}

// Opens the popup for an export of `source` to `target`, or closes it when it is already open for that one.
export_quality_toggle :: proc(a: ^App, source: Export_Source, target: Export_Target) {
	q := &a.export_quality
	anchor := export_quality_anchor(source, target)
	if popup_is_open(a, anchor) {
		popup_close(a)
		return
	}
	popup_open(a, anchor)
	q.source, q.target = source, target
	q.plans = jobs_export_plans(a, source, target)
	q.highlight = q.compression
	if !export_quality_allowed(q^, q.highlight) {export_quality_step(q, 1)}
}

// Whether the popup is open for an export of `source` to `target`.
export_quality_showing :: proc(a: ^App, source: Export_Source, target: Export_Target) -> bool {
	return popup_is_open(a, export_quality_anchor(source, target))
}

/*
Draws the open popup over everything, above its button (below it when there is no room above), its right
edge on the button's: every compression with what it does and the expected size. A click or Enter exports
at the highlighted one and closes; Up and Down move the highlight over the allowed ones. A quality too large
to copy is greyed out, and its tooltip says so.
*/
export_quality_popup_draw :: proc(a: ^App) {
	q := &a.export_quality
	gap := dp(a, 12)
	name_w, hint_w, size_w: f32
	for c in export.Compression {
		name_w = max(name_w, text_width(a, export.compression_preset(c).label, .Body))
		hint_w = max(hint_w, text_width(a, export_quality_hint(c), .Small))
		size_w = max(size_w, text_width(a, export_quality_size(q.plans[c].expected_bytes), .Small))
	}
	width := menu_panel_width(a, name_w + gap + hint_w + gap + size_w)
	size := [2]f32{width, menu_height(a, len(export.Compression))}
	panel, open := popup_begin(a, export_quality_anchor(q.source, q.target), size, .Above, .End)
	if !open {return}
	defer popup_end(a)
	if key_pressed(a, .Arrow_Up) {export_quality_step(q, -1)}
	if key_pressed(a, .Arrow_Down) {export_quality_step(q, 1)}
	if key_pressed(a, .Enter) || key_pressed(a, .Numpad_Enter) {
		if export_quality_allowed(q^, q.highlight) {export_quality_choose(a, q.highlight)}
		return
	}
	pal := palette(a)
	rows := menu_rows(a, panel)
	for c in export.Compression {
		allowed := export_quality_allowed(q^, c)
		id := id_of("export_quality.item", int(c))
		content, hit := menu_row_take(a, id, &rows, allowed, c == q.highlight && allowed)
		// The highlight follows the pointer onto an allowed row, lit from the next frame.
		if hit.hovered && allowed && c != q.highlight {
			q.highlight = c
			a.dirty = true
		}
		if hit.hovered && !allowed {
			megabytes := q.plans[c].limit_bytes / 1_000_000
			tooltip_set(a, id, content, fmt.tprintf("Too long to fit in %d MB at a watchable quality", megabytes))
		}
		ink := pal.text if allowed else pal.muted
		hint_ink := pal.muted if allowed else color_alpha(pal.muted, 0.6)
		text(a, cut_left(&content, name_w + gap), export.compression_preset(c).label, .Body, ink)
		size := export_quality_size(q.plans[c].expected_bytes)
		text(a, cut_right(&content, size_w), size, .Small, ink, .Right)
		text(a, content, export_quality_hint(c), .Small, hint_ink)
		if hit.clicked && allowed {
			export_quality_choose(a, c)
			return
		}
	}
}

// Closes the popup and starts its export at `c`, which the next popup highlights first.
@(private = "file")
export_quality_choose :: proc(a: ^App, c: export.Compression) {
	q := &a.export_quality
	q.compression = c
	popup_close(a)
	switch q.source {
	case .Clip:
		jobs_export_clip(a, q.target, c)
	case .Editor:
		jobs_export_editor(a, q.target, c)
	}
}

// Whether the popup offers `c`: a quality whose export can be made within its size.
@(private = "file")
export_quality_allowed :: proc(q: Export_Quality, c: export.Compression) -> bool {
	return q.plans[c].fits
}

// Moves the highlight `dir` rows (-1 up, 1 down) to the next allowed quality; it stays when there is none.
@(private = "file")
export_quality_step :: proc(q: ^Export_Quality, dir: int) {
	for i := int(q.highlight) + dir; i >= 0 && i < len(export.Compression); i += dir {
		c := export.Compression(i)
		if export_quality_allowed(q^, c) {
			q.highlight = c
			return
		}
	}
}

// What the compression does, beside its name in the popup, from what it re-encodes at.
@(private = "file")
export_quality_hint :: proc(c: export.Compression) -> string {
	preset := export.compression_preset(c)
	switch {
	case preset.limit_bytes > 0:
		return fmt.tprintf("Best quality under %d MB", preset.limit_bytes / 1_000_000)
	case preset.max_height > 0:
		return fmt.tprintf("Up to %dp", preset.max_height)
	}
	return "Lossless, fastest"
}

// An expected size as the popup shows it, valid for this frame: "" when there is nothing to export.
@(private = "file")
export_quality_size :: proc(bytes: i64) -> string {
	if bytes <= 0 {return ""}
	return fmt.tprintf("~%s", format_bytes(bytes))
}
