package main

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "cosmos:ui"
import "clipmos:montage"

// Layout of the Editor body, in DIPs.
EDITOR_PAD_X :: 10
EDITOR_PAD_Y :: 8
EDITOR_GAP :: 8
EDITOR_INSPECTOR_W :: 312
EDITOR_TRANSPORT_H :: 36
EDITOR_TIMELINE_H :: 148
EDITOR_TITLE_FIELD_W :: 200
EDITOR_ROW_H :: 28
EDITOR_CHIP_H :: 24
EDITOR_CAPTION_H :: 18
// How far the playhead keys and the fine-trim buttons move, in seconds and milliseconds.
EDITOR_KEY_SEEK_SECS :: 1
EDITOR_TRIM_MS :: 1000
// The inspector's quick speed presets; the slider and the field reach any speed in [SPEED_MIN, SPEED_MAX].
EDITOR_SPEED_PRESETS :: [?]f64{0.1, 0.25, 0.5, 1, 2, 4, 8}
EDITOR_SPEED_FIELD_W :: 64
// The inline master volume slider's width, and the popup's when the transport row is too narrow for it.
EDITOR_MASTER_SLIDER_W :: 80
EDITOR_MASTER_POPUP_SLIDER_W :: 120

// The Editor's state: the playhead in output time, the selected part (by id, with the index it last had so a
// deleted part's neighbour can take over), the preview players, the audio library panel and the text fields.
Editor :: struct {
	player:      Editor_Player,
	library:     Library_View,
	out_secs:    f64,
	selected:    u64,
	sel_index:   int,
	// The label field edits the part with id label_for; another selection loads its label first.
	label_field: Field,
	label_for:   u64,
	title_field: Field,
	// The speed field edits the part with id speed_for and shows speed_shown while it is not being typed in;
	// speed_editing is whether it had the focus last frame, so leaving it applies what was typed.
	speed_field:   Field,
	speed_for:     u64,
	speed_shown:   f64,
	speed_editing: bool,
	// The master volume popup, open above the speaker button at master_anchor; master_seen says the
	// transport row drew that button this frame, so the popup closes when the button is gone.
	master_open:   bool,
	master_anchor: Rect,
	master_seen:   bool,
}

editor_init :: proc(a: ^App) {
	library_init(a)
	field_set(&a.editor.title_field, a.montage.title)
	editor_selection_fix(a)
}

editor_destroy :: proc(a: ^App) {
	e := &a.editor
	editor_player_destroy(a)
	library_destroy(a)
	field_destroy(&e.label_field)
	field_destroy(&e.title_field)
	field_destroy(&e.speed_field)
}

// Entering the Editor pauses the Buffer viewer (it must not resume on its own later), reloads the audio
// library and the title, which the Buffer view may have edited.
editor_enter :: proc(a: ^App) {
	viewer_suspend(a)
	library_refresh(a)
	field_set(&a.editor.title_field, a.montage.title)
	a.editor.label_for = 0
	editor_selection_fix(a)
}

// Leaving the Editor stops its playback and gives the viewer back its rendering.
editor_leave :: proc(a: ^App) {
	editor_set_playing(a, false)
	a.editor.player.scrubbing = false
	focus_clear(a)
	viewer_resume(a)
}

// Keeps the selection on an existing part: when the selected part is gone, the part that took its place
// (or the last part) is selected; with no parts nothing is.
editor_selection_fix :: proc(a: ^App) {
	e := &a.editor
	n := len(a.montage.parts)
	if n == 0 {
		e.selected, e.sel_index = 0, 0
		return
	}
	if index, ok := montage.find_part(a.montage, e.selected); ok {
		e.sel_index = index
		return
	}
	e.sel_index = clamp(e.sel_index, 0, n - 1)
	e.selected = a.montage.parts[e.sel_index].id
}

editor_draw :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	fill(a, r, pal.window)
	editor_selection_fix(a)
	if len(a.montage.parts) == 0 {
		editor_empty_draw(a, r)
		return
	}
	editor_keys(a)
	body := rect_inset(r, dp(a, EDITOR_PAD_X), dp(a, EDITOR_PAD_Y))
	timeline := cut_bottom(&body, dp(a, EDITOR_TIMELINE_H))
	_ = cut_bottom(&body, dp(a, EDITOR_GAP))
	transport := cut_bottom(&body, dp(a, EDITOR_TRANSPORT_H))
	_ = cut_bottom(&body, dp(a, EDITOR_GAP))
	inspector := cut_right(&body, dp(a, EDITOR_INSPECTOR_W))
	_ = cut_right(&body, dp(a, EDITOR_GAP))
	editor_preview_draw(a, body)
	editor_inspector_draw(a, inspector)
	editor_transport_draw(a, transport)
	editor_timeline_draw(a, timeline)
	editor_master_popup_draw(a)
}

// The output time as m:ss.t, floored; negative times read as 0.
editor_fmt_secs :: proc(secs: f64) -> string {
	s := max(secs, 0) if secs == secs else 0
	whole := int(math.floor(s))
	tenths := int(math.floor((s - f64(whole)) * 10))
	return fmt.tprintf("%d:%02d.%d", whole / 60, whole % 60, tenths)
}

// A speed as its chip shows it: "0.5x", "1x", "1.35x".
editor_speed_label :: proc(speed: f64) -> string {
	return fmt.tprintf("%sx", editor_speed_digits(speed))
}

// A speed with at most two decimals and no trailing zeros: "0.5", "1", "1.35"; in the temp allocator.
editor_speed_digits :: proc(speed: f64) -> string {
	digits := fmt.tprintf("%.2f", speed)
	digits = strings.trim_right(digits, "0")
	return strings.trim_suffix(digits, ".")
}

// The part under the selection, if any.
editor_selected_part :: proc(a: ^App) -> (part: ^montage.Part, ok: bool) {
	index, found := montage.find_part(a.montage, a.editor.selected)
	if !found {return nil, false}
	return &a.montage.parts[index], true
}

// Selects a part, so the label field loads its label.
editor_select :: proc(a: ^App, id: u64) {
	a.editor.selected = id
	if index, ok := montage.find_part(a.montage, id); ok {a.editor.sel_index = index}
}

// Splits the part under the playhead in two; the right half is selected.
editor_split :: proc(a: ^App) {
	e := &a.editor
	index, _ := montage.locate_out(a.montage, e.out_secs)
	if index < 0 || !montage.split_at(&a.montage, e.out_secs) {
		notify(a, .Info, "Move the playhead inside a part (off its edges) to split it")
		return
	}
	editor_select(a, a.montage.parts[index + 1].id)
	e.label_for = 0
	montage_changed(a)
	notify(a, .Success, "Split clip at playhead — you can now change each half's speed!")
}

// Removes the selected part; the part that takes its place is selected next.
editor_delete_selected :: proc(a: ^App) {
	if !montage.remove_part(&a.montage, a.editor.selected) {return}
	editor_selection_fix(a)
	a.editor.label_for = 0
	montage_changed(a)
}

editor_duplicate_selected :: proc(a: ^App) {
	id := montage.duplicate_part(&a.montage, a.editor.selected)
	if id == 0 {return}
	editor_select(a, id)
	montage_changed(a)
}

editor_move_selected :: proc(a: ^App, delta: int) {
	if !montage.move_part(&a.montage, a.editor.selected, delta) {return}
	editor_select(a, a.editor.selected)
	montage_changed(a)
}

// Moves one edge of the selected part by delta_ms, never past the footage the buffer holds.
editor_trim_selected :: proc(a: ^App, edge: montage.Edge, delta_ms: i64) {
	part, ok := editor_selected_part(a)
	if !ok {return}
	segments := services_segments(a)
	min_ms, max_ms := part.start_ms, part.end_ms
	if len(segments) > 0 {
		min_ms = min(min_ms, segments[0].start_ms)
		max_ms = max(max_ms, segments[len(segments) - 1].end_ms)
	}
	before_start, before_end := part.start_ms, part.end_ms
	montage.trim(&a.montage, part.id, edge, delta_ms, min_ms, max_ms)
	if part.start_ms != before_start || part.end_ms != before_end {montage_changed(a)}
}

@(private = "file")
editor_keys :: proc(a: ^App) {
	if text_focused(a) || modal_open(a) {return}
	if key_pressed(a, .Space) {editor_toggle_play(a)}
	if key_pressed(a, .S) {editor_split(a)}
	if key_pressed(a, .Delete) {editor_delete_selected(a)}
	if key_pressed(a, .Arrow_Left) {editor_seek(a, a.editor.out_secs - EDITOR_KEY_SEEK_SECS, true)}
	if key_pressed(a, .Arrow_Right) {editor_seek(a, a.editor.out_secs + EDITOR_KEY_SEEK_SECS, true)}
	if key_pressed(a, .Arrow_Up) {editor_set_master_volume(a, editor_master_volume(a) + EDITOR_MASTER_STEP)}
	if key_pressed(a, .Arrow_Down) {editor_set_master_volume(a, editor_master_volume(a) - EDITOR_MASTER_STEP)}
	// "," and "." step a frame; with Shift they are "<" and ">", which step the same way.
	if key_pressed(a, .Comma) || key_pressed(a, .Comma, {.Shift}) {editor_step_frame(a, false)}
	if key_pressed(a, .Period) || key_pressed(a, .Period, {.Shift}) {editor_step_frame(a, true)}
}

@(private = "file")
editor_back :: proc(a: ^App) {
	editor_leave(a)
	a.mode = .Buffer
}

@(private = "file")
editor_empty_draw :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	w := min(dp(a, 420), r.width - dp(a, 2 * EDITOR_PAD_X))
	h := dp(a, 168)
	card := Rect{r.x + (r.width - w) / 2, r.y + (r.height - h) / 2, w, h}
	fill(a, card, pal.surface, ui.RADIUS_OVERLAY * a.scale)
	stroke(a, card, pal.border, ui.RADIUS_OVERLAY * a.scale)
	inner := rect_inset(card, dp(a, 20), dp(a, 18))
	text(a, cut_top(&inner, dp(a, 24)), "Montage Editor is empty", .Title, pal.text, .Center)
	_ = cut_top(&inner, dp(a, 8))
	help :: "Go to Buffer, mark Start clip and End clip (or right-click the timeline), then click Add to " +
		"Montage. Even one long clip works: split it and change each part's speed here."
	used := text_wrap(a, inner, help, .Body, pal.muted)
	_ = cut_top(&inner, used + dp(a, 14))
	label :: "Back to Buffer"
	bw := button_width(a, label, .Left, .Primary)
	row := cut_top(&inner, dp(a, EDITOR_ROW_H))
	back_rect := Rect{row.x + (row.width - bw) / 2, row.y, bw, row.height}
	if button(a, id_of("editor.empty.back"), back_rect, label, .Primary, .Left) {
		editor_back(a)
	}
}

// The transport row: back, play/pause, split and the time on the left; the title, Copy, the export quality
// picker and Export on the right.
@(private = "file")
editor_transport_draw :: proc(a: ^App, r: Rect) {
	e := &a.editor
	pal := palette(a)
	row := r
	row.y += (r.height - dp(a, EDITOR_ROW_H)) / 2
	row.height = dp(a, EDITOR_ROW_H)
	gap := dp(a, EDITOR_GAP)

	back :: "Back to Buffer"
	back_rect := cut_left(&row, button_width(a, back, .Left, .Ghost))
	if button(a, id_of("editor.back"), back_rect, back, .Ghost, .Left) {
		editor_back(a)
	}
	_ = cut_left(&row, gap)
	playing := editor_playing(a)
	icon := dp(a, EDITOR_ROW_H)
	if icon_button(a, id_of("editor.step_back"), cut_left(&row, icon), .Step_Back, "Previous frame (,)") {
		editor_step_frame(a, false)
	}
	_ = cut_left(&row, dp(a, 4))
	play_label := "Pause" if playing else "Play Montage"
	play_glyph: Glyph = .Pause if playing else .Play
	pw := max(button_width(a, "Play Montage", .Play, .Primary), button_width(a, "Pause", .Pause, .Primary))
	if button(a, id_of("editor.play"), cut_left(&row, pw), play_label, .Primary, play_glyph, tooltip = "Space") {
		editor_toggle_play(a)
	}
	_ = cut_left(&row, dp(a, 4))
	if icon_button(a, id_of("editor.step_forward"), cut_left(&row, icon), .Step_Forward, "Next frame (.)") {
		editor_step_frame(a, true)
	}

	// The master volume folds into a popup when the rest of the row would not fit beside its slider.
	split :: "Split at Playhead"
	split_w := button_width(a, split, .Split)
	total := montage.total_out_secs(a.montage)
	clock := fmt.tprintf("%s / %s", editor_fmt_secs(e.out_secs), editor_fmt_secs(total))
	clock_w := text_width(a, clock, .Mono) + gap
	exporting := jobs_busy(a) && !e.library.yt_running
	export_label := "Copying Montage..." if a.jobs.target == .Copy else "Rendering Montage..."
	if !exporting {
		export_label = fmt.tprintf("Export Montage (%s)", editor_fmt_secs(editor_exported_secs(a)))
	}
	export_w := button_width(a, export_label, .Download, .Primary)
	quality_w := export_quality_width(a, false)
	rest := gap * 7 + split_w + clock_w + export_w + quality_w + icon + dp(a, 60)
	if exporting {rest += icon + gap}
	folded := row.width - rest < icon + dp(a, 5) + dp(a, EDITOR_MASTER_SLIDER_W) + dp(a, 4)
	_ = cut_left(&row, dp(a, 4))
	editor_master_draw(a, &row, folded)
	_ = cut_left(&row, gap)
	if button(a, id_of("editor.split"), cut_left(&row, split_w), split, .Normal, .Split, tooltip = "S") {
		editor_split(a)
	}
	_ = cut_left(&row, gap * 2)
	text(a, cut_left(&row, clock_w), clock, .Mono, pal.text)

	if exporting {
		cancel := cut_right(&row, dp(a, EDITOR_ROW_H))
		if icon_button(a, id_of("editor.export.cancel"), cancel, .Close, "Cancel export") {jobs_cancel(a)}
		_ = cut_right(&row, gap)
	}
	export_rect := cut_right(&row, export_w)
	busy := jobs_busy(a)
	if button(a, id_of("editor.export"), export_rect, export_label, .Primary, .Download, enabled = !busy) {
		jobs_export_current(a, .Save)
	}
	_ = cut_right(&row, gap)
	export_quality_button(a, id_of("editor.quality"), cut_right(&row, quality_w), false, true)
	_ = cut_right(&row, gap)
	copy_rect := cut_right(&row, icon)
	if icon_button(a, id_of("editor.copy"), copy_rect, .Copy, "Copy montage to clipboard", !busy) {
		jobs_export_current(a, .Copy)
	}
	if exporting {
		bar := Rect{export_rect.x, export_rect.y + export_rect.height - dp(a, 3), export_rect.width, dp(a, 3)}
		layer_push(a, export_rect)
		fill(a, bar, pal.surface)
		bar.width *= f32(clamp(a.jobs.fraction, 0, 1))
		fill(a, bar, pal.accent)
		layer_pop(a)
		if a.jobs.stage != "" {
			stage_w := min(text_width(a, a.jobs.stage, .Small), dp(a, 220))
			_ = cut_right(&row, gap)
			text(a, cut_right(&row, stage_w), a.jobs.stage, .Small, pal.muted, .Right)
		}
	}
	_ = cut_right(&row, gap)
	title_w := min(dp(a, EDITOR_TITLE_FIELD_W), row.width)
	if title_w > dp(a, 60) {
		title_rect := cut_right(&row, title_w)
		changed, _ := text_field(a, id_of("editor.title"), title_rect, &e.title_field, "Export filename...")
		if changed {
			montage.set_title(&a.montage, field_text(&e.title_field))
			montage_changed(a)
		}
	}
}

// The output length of the parts that still have footage, which is what the export renders.
@(private = "file")
editor_exported_secs :: proc(a: ^App) -> f64 {
	segments := services_segments(a)
	total: f64
	for part in a.montage.parts {
		if montage.part_covered(part, segments) {total += montage.part_out_secs(part)}
	}
	return total
}

// The inspector: the selected part's label, speed, fine trim and actions, then the audio library.
@(private = "file")
editor_inspector_draw :: proc(a: ^App, r: Rect) {
	e := &a.editor
	pal := palette(a)
	fill(a, r, pal.surface, ui.RADIUS_CONTROL * a.scale)
	stroke(a, r, pal.border, ui.RADIUS_CONTROL * a.scale)
	inner := rect_inset(r, dp(a, 12), dp(a, 10))
	gap := dp(a, EDITOR_GAP)
	small_gap := dp(a, 4)

	head := cut_top(&inner, dp(a, EDITOR_ROW_H))
	text(a, head, "Selected Clip", .Title, pal.text)
	part, ok := editor_selected_part(a)
	if ok {
		text(a, head, editor_speed_label(part.speed), .Mono, pal.muted, .Right)
		_ = cut_top(&inner, small_gap)

		text(a, cut_top(&inner, dp(a, EDITOR_CAPTION_H)), "Clip Label", .Caption, pal.muted)
		if e.label_for != part.id {
			field_set(&e.label_field, part.label)
			e.label_for = part.id
		}
		label_rect := cut_top(&inner, dp(a, EDITOR_ROW_H))
		changed, _ := text_field(a, id_of("editor.label"), label_rect, &e.label_field, "Clip label")
		if changed {
			montage.set_label(&a.montage, part.id, field_text(&e.label_field))
			montage_changed(a)
		}
		_ = cut_top(&inner, gap)

		text(a, cut_top(&inner, dp(a, EDITOR_CAPTION_H)), "Speed", .Caption, pal.muted)
		editor_speed_chips_draw(a, &inner, part.id, part.speed)
		_ = cut_top(&inner, small_gap)
		editor_speed_fine_draw(a, cut_top(&inner, dp(a, EDITOR_ROW_H)), part.id)
		_ = cut_top(&inner, gap)

		text(a, cut_top(&inner, dp(a, EDITOR_CAPTION_H)), "Fine Trim", .Caption, pal.muted)
		trims := cut_top(&inner, dp(a, EDITOR_ROW_H))
		trim_w := (trims.width - small_gap * 3) / 4
		Trim :: struct {
			label: string,
			edge:  montage.Edge,
			delta: i64,
		}
		trim_buttons := [4]Trim {
			{"Start -1s", .Start, -EDITOR_TRIM_MS},
			{"Start +1s", .Start, EDITOR_TRIM_MS},
			{"End -1s", .End, -EDITOR_TRIM_MS},
			{"End +1s", .End, EDITOR_TRIM_MS},
		}
		for t, i in trim_buttons {
			cell := cut_left(&trims, trim_w)
			_ = cut_left(&trims, small_gap)
			if button(a, id_of("editor.trim", i), cell, t.label, .Normal) {
				editor_trim_selected(a, t.edge, t.delta)
			}
		}
		_ = cut_top(&inner, gap)

		text(a, cut_top(&inner, dp(a, EDITOR_CAPTION_H)), "Clip Actions", .Caption, pal.muted)
		actions := cut_top(&inner, dp(a, EDITOR_ROW_H))
		mute_label := "Unmute" if part.muted else "Mute"
		mute_glyph: Glyph = .Volume if part.muted else .Mute
		mute_w := max(button_width(a, "Unmute", .Volume), button_width(a, "Mute", .Mute))
		if button(a, id_of("editor.mute"), cut_left(&actions, mute_w), mute_label, .Normal, mute_glyph) {
			montage.set_muted(&a.montage, part.id, !part.muted)
			montage_changed(a)
		}
		icon := dp(a, EDITOR_ROW_H)
		index := e.sel_index
		count := len(a.montage.parts)
		if icon_button(a, id_of("editor.delete"), cut_right(&actions, icon), .Trash, "Delete (Del)",
			   kind = .Danger) {
			editor_delete_selected(a)
		}
		_ = cut_right(&actions, small_gap)
		if icon_button(a, id_of("editor.duplicate"), cut_right(&actions, icon), .Copy, "Duplicate") {
			editor_duplicate_selected(a)
		}
		_ = cut_right(&actions, small_gap)
		if icon_button(a, id_of("editor.right"), cut_right(&actions, icon), .Right, "Move Right",
			   enabled = index < count - 1) {
			editor_move_selected(a, 1)
		}
		_ = cut_right(&actions, small_gap)
		if icon_button(a, id_of("editor.left"), cut_right(&actions, icon), .Left, "Move Left",
			   enabled = index > 0) {
			editor_move_selected(a, -1)
		}
	}
	_ = cut_top(&inner, dp(a, 14))
	line_h(a, inner.x, inner.x + inner.width, inner.y, pal.border)
	_ = cut_top(&inner, dp(a, 10))
	library_draw(a, inner)
}

// The fine speed control of part `id`: a logarithmic slider over [SPEED_MIN, SPEED_MAX] and a field holding
// the exact factor. Typed values apply on Enter or when the field loses the focus; anything that is not a
// positive number reverts to the current speed. Every value is rounded to two decimals.
@(private = "file")
editor_speed_fine_draw :: proc(a: ^App, r: Rect, id: u64) {
	e := &a.editor
	pal := palette(a)
	index, found := montage.find_part(a.montage, id)
	if !found {return}
	row := r
	unit := cut_right(&row, text_width(a, "x", .Body) + dp(a, 2))
	field_rect := cut_right(&row, dp(a, EDITOR_SPEED_FIELD_W))
	_ = cut_right(&row, dp(a, EDITOR_GAP))

	// The slider moves through log(speed), so 0.1x-1x gets as much room as 1x-10x.
	speed := a.montage.parts[index].speed
	position := math.ln(clamp(speed, montage.SPEED_MIN, montage.SPEED_MAX))
	lo, hi := math.ln_f64(montage.SPEED_MIN), math.ln_f64(montage.SPEED_MAX)
	if slider(a, id_of("editor.speed_slider"), row, &position, lo, hi, 0) {
		montage.set_speed(&a.montage, id, editor_speed_round(math.exp(position)))
		montage_changed(a)
	}

	field_id := id_of("editor.speed_value")
	_, submitted := text_field(a, field_id, field_rect, &e.speed_field, "1")
	focused := a.ui.focus == field_id
	if submitted || (e.speed_editing && !focused) {
		typed_text := strings.trim_space(strings.trim_suffix(strings.trim_space(field_text(&e.speed_field)), "x"))
		if typed, ok := strconv.parse_f64(typed_text); ok && typed > 0 {
			montage.set_speed(&a.montage, id, editor_speed_round(typed))
			montage_changed(a)
		}
		// Valid or not, the field shows the speed the part now has.
		e.speed_for = 0
	}
	e.speed_editing = focused
	current := a.montage.parts[index].speed
	if e.speed_for != id || (!focused && e.speed_shown != current) {
		field_set(&e.speed_field, editor_speed_digits(current))
		e.speed_for, e.speed_shown = id, current
	}
	text(a, unit, "x", .Body, pal.muted)
}

// A speed rounded to two decimals inside [SPEED_MIN, SPEED_MAX]; infinity becomes SPEED_MAX.
@(private = "file")
editor_speed_round :: proc(speed: f64) -> f64 {
	return clamp(math.round(speed * 100) / 100, montage.SPEED_MIN, montage.SPEED_MAX)
}

// The speaker for the master volume: muted or silent shows the muted speaker.
@(private = "file")
editor_master_glyph :: proc(a: ^App) -> Glyph {
	return .Mute if editor_master_muted(a) || editor_master_volume(a) == 0 else .Volume
}

// The speaker button and, unless `folded`, the inline master volume slider after it. The button mutes and
// unmutes; folded, it opens the master volume popup instead. The wheel over the button moves the level too.
@(private = "file")
editor_master_draw :: proc(a: ^App, row: ^Rect, folded: bool) {
	e := &a.editor
	h := row.height
	if h > row.width {return}
	icon_r := cut_left(row, h)
	tip := "Master volume (Up / Down)" if folded else ("Unmute" if editor_master_muted(a) else "Mute")
	selected := folded && e.master_open
	if icon_button(a, id_of("editor.master"), icon_r, editor_master_glyph(a), tip, true, .Normal, selected) {
		if folded {
			e.master_open = !e.master_open
		} else {
			editor_toggle_master_mute(a)
		}
	}
	e.master_anchor, e.master_seen = icon_r, true
	if notches, _ := wheel_take(a, icon_r); notches != 0 {
		editor_set_master_volume(a, editor_master_volume(a) + int(math.round(notches)) * EDITOR_MASTER_STEP)
	}
	if folded {return}
	e.master_open = false
	_ = cut_left(row, dp(a, 5))
	editor_master_slider(a, id_of("editor.master_slider"), cut_left(row, dp(a, EDITOR_MASTER_SLIDER_W)))
}

// A 0-100 master volume slider with the level in its tooltip; the wheel over it moves the level.
@(private = "file")
editor_master_slider :: proc(a: ^App, id: Id, r: Rect) {
	value := f64(editor_master_volume(a))
	if slider(a, id, r, &value, 0, 100, 1) {editor_set_master_volume(a, int(math.round(value)))}
	tooltip_set(a, id, r, fmt.tprintf("Master volume %d%%", editor_master_volume(a)))
	if notches, _ := wheel_take(a, r); notches != 0 {
		editor_set_master_volume(a, editor_master_volume(a) + int(math.round(notches)) * EDITOR_MASTER_STEP)
	}
}

// The master volume popup above the speaker button, when the transport row folded the slider: a mute toggle,
// the slider and the level. A press outside it (other than on the button, which toggles it), Escape or the
// button going away closes it. Drawn after the rest of the Editor, so it lies over it.
@(private = "file")
editor_master_popup_draw :: proc(a: ^App) {
	e := &a.editor
	seen := e.master_seen
	e.master_seen = false
	if !e.master_open {return}
	if !seen || modal_open(a) || key_pressed(a, .Escape) {
		e.master_open = false
		return
	}
	pal := palette(a)
	pad, h := dp(a, 6), dp(a, 24)
	level_w := text_width(a, "100%", .Small)
	width := pad * 2 + h + dp(a, 6) + dp(a, EDITOR_MASTER_POPUP_SLIDER_W) + dp(a, 8) + level_w
	height := pad * 2 + h
	x := clamp(e.master_anchor.x, 0, max(0, f32(a.width) - width))
	y := max(0, e.master_anchor.y - dp(a, 4) - height)
	panel := Rect{math.round(x), math.round(y), width, height}

	layer_push(a, Rect{0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	radius := ui.RADIUS_OVERLAY * a.scale
	glow(a, panel, pal.scrim, radius, dp(a, 12))
	fill(a, panel, pal.surface_raised, radius)
	stroke(a, panel, pal.border, radius, 1)
	_ = interact(a, id_of("editor.master_popup"), panel)
	row := rect_inset(panel, pad, pad)
	tip := "Unmute" if editor_master_muted(a) else "Mute"
	if icon_button(a, id_of("editor.master_popup.mute"), cut_left(&row, h), editor_master_glyph(a), tip) {
		editor_toggle_master_mute(a)
	}
	_ = cut_left(&row, dp(a, 6))
	text(a, cut_right(&row, level_w), fmt.tprintf("%d%%", editor_master_volume(a)), .Small, pal.muted, .Right)
	_ = cut_right(&row, dp(a, 8))
	editor_master_slider(a, id_of("editor.master_popup.slider"), row)
	if notches, _ := wheel_take(a, panel); notches != 0 {
		editor_set_master_volume(a, editor_master_volume(a) + int(math.round(notches)) * EDITOR_MASTER_STEP)
	}
	pressed := a.ui.mouse_pressed != {}
	if pressed && !rect_contains(panel, a.ui.pointer) && !rect_contains(e.master_anchor, a.ui.pointer) {
		e.master_open = false
	}
}

// The speed preset chips, each as wide as its label so none is ever cut short. When the seven do not fit the
// inspector, they drop the trailing "x" (the speed field beside the slider shows it); when they still do not
// fit, they wrap onto a second row. A custom speed highlights no preset.
@(private = "file")
editor_speed_chips_draw :: proc(a: ^App, area: ^Rect, id: u64, current: f64) {
	speeds := EDITOR_SPEED_PRESETS
	labels: [len(speeds)]string
	widths: [len(speeds)]f32
	small_gap := dp(a, 4)
	fits := false
	for with_unit in ([2]bool{true, false}) {
		total := small_gap * f32(len(speeds) - 1)
		for speed, i in speeds {
			labels[i] = editor_speed_label(speed) if with_unit else editor_speed_digits(speed)
			widths[i] = button_width(a, labels[i], .None, .Chip)
			total += widths[i]
		}
		if total <= area.width {
			fits = true
			break
		}
	}
	row := cut_top(area, dp(a, EDITOR_CHIP_H))
	if fits {
		// The spare width goes to the chips evenly, so the row still spans the inspector.
		spare := row.width - small_gap * f32(len(speeds) - 1)
		for w in widths {spare -= w}
		for &w in widths {w += spare / f32(len(speeds))}
	}
	x := row.x
	for speed, i in speeds {
		if x > row.x && x + widths[i] > row.x + row.width {
			_ = cut_top(area, small_gap)
			row = cut_top(area, dp(a, EDITOR_CHIP_H))
			x = row.x
		}
		chip := Rect{x, row.y, min(widths[i], row.width), row.height}
		x += widths[i] + small_gap
		if button(a, id_of("editor.speed", i), chip, labels[i], .Chip, selected = current == speed) {
			montage.set_speed(&a.montage, id, speed)
			montage_changed(a)
		}
	}
}
