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
// The timeline takes the height its rows need, between these shares of the Editor's height.
EDITOR_TIMELINE_MIN_SHARE :: 0.28
EDITOR_TIMELINE_MAX_SHARE :: 0.5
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

// The Editor's state: the playhead in output time, the selection (a part or an audio clip, by id; for a
// part also the index it last had, so a deleted part's neighbour can take over), the preview players, the
// timeline, the audio library panel, the right-click menu and the text fields.
Editor :: struct {
	player:      Editor_Player,
	timeline:    Editor_Timeline,
	library:     Library_View,
	menu:        Editor_Menu,
	out_secs:    f64,
	selected:    u64,
	// The selected part's index, or -1 when the selection is an audio clip or nothing.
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
	editor_timeline_init(a)
	history_init(a)
	field_set(&a.editor.title_field, a.montage.title)
	a.editor.sel_index = -1
}

editor_destroy :: proc(a: ^App) {
	e := &a.editor
	editor_player_destroy(a)
	library_destroy(a)
	editor_timeline_destroy(a)
	history_destroy(a)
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

// Leaving the Editor stops its playback, drops what its timeline was doing and gives the viewer back its
// rendering.
editor_leave :: proc(a: ^App) {
	editor_set_playing(a, false)
	editor_menu_close(a)
	editor_timeline_reset(a)
	focus_clear(a)
	viewer_resume(a)
}

// Keeps the selection on an existing part or audio clip: when a selected part is gone, the part that took
// its place (or the last part) is selected; when a selected audio clip is gone, nothing is.
editor_selection_fix :: proc(a: ^App) {
	e := &a.editor
	if e.selected == 0 {return}
	if index, ok := montage.find_part(a.montage, e.selected); ok {
		e.sel_index = index
		return
	}
	if _, _, ok := montage.find_audio_clip(a.montage, e.selected); ok {
		e.sel_index = -1
		return
	}
	n := len(a.montage.parts)
	if e.sel_index < 0 || n == 0 {
		e.selected, e.sel_index = 0, -1
		return
	}
	e.sel_index = clamp(e.sel_index, 0, n - 1)
	e.selected = a.montage.parts[e.sel_index].id
}

// Undo or redo put another montage in place: the selection, the fields and the timeline catch up.
editor_montage_replaced :: proc(a: ^App) {
	e := &a.editor
	editor_selection_fix(a)
	e.label_for, e.speed_for = 0, 0
	field_set(&e.title_field, a.montage.title)
	editor_menu_close(a)
	editor_timeline_reset(a)
	editor_seek(a, e.out_secs, true)
}

// How tall the timeline is in an Editor `height` pixels tall: as its rows need, within its shares.
editor_timeline_h :: proc(a: ^App, height: f32) -> f32 {
	wanted := editor_timeline_height(a)
	return math.round(clamp(wanted, height * EDITOR_TIMELINE_MIN_SHARE, height * EDITOR_TIMELINE_MAX_SHARE))
}

// Draws the Editor in `r` and returns where a toast covers no controls: the preview, or the whole of `r`
// while the Editor is empty.
editor_draw :: proc(a: ^App, r: Rect) -> (toast_area: Rect) {
	editor_selection_fix(a)
	if len(a.montage.parts) == 0 {
		editor_empty_draw(a, r)
		return r
	}
	editor_keys(a)
	body := r
	gap := dp(a, ISLAND_GAP)
	timeline := cut_bottom(&body, editor_timeline_h(a, r.height))
	_ = cut_bottom(&body, gap)
	transport := cut_bottom(&body, dp(a, EDITOR_TRANSPORT_H))
	_ = cut_bottom(&body, gap)
	inspector := cut_right(&body, dp(a, EDITOR_INSPECTOR_W))
	_ = cut_right(&body, gap)
	editor_preview_draw(a, body)
	editor_inspector_draw(a, inspector)
	editor_transport_draw(a, transport)
	editor_timeline_draw(a, timeline)
	editor_master_popup_draw(a)
	editor_menu_draw(a)
	return body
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

// The audio clip under the selection and its track, if any.
editor_selected_audio :: proc(a: ^App) -> (c: ^montage.Audio_Clip, track: ^montage.Audio_Track, ok: bool) {
	ti, ci, found := montage.find_audio_clip(a.montage, a.editor.selected)
	if !found {return nil, nil, false}
	return &a.montage.tracks[ti].clips[ci], &a.montage.tracks[ti], true
}

// Selects a part or an audio clip by id, or nothing with 0; a part's label field loads its label.
editor_select :: proc(a: ^App, id: u64) {
	e := &a.editor
	e.selected, e.sel_index = id, -1
	if index, ok := montage.find_part(a.montage, id); ok {e.sel_index = index}
	if id == 0 {e.label_for = 0}
}

// Splits at the playhead: the selected audio clip when the playhead is inside it, else the part under the
// playhead. The right half is selected.
editor_split :: proc(a: ^App) {
	t := a.editor.out_secs
	if c, _, ok := editor_selected_audio(a); ok && c.at_secs < t && t < montage.audio_clip_end(c^) {
		editor_split_clip(a, c.id)
		return
	}
	index, _ := montage.locate_out(a.montage, t)
	if index < 0 {return}
	editor_split_clip(a, a.montage.parts[index].id)
}

// Splits the part or audio clip with id `id` at the playhead and selects the right half; a notice says what
// to do when the playhead is not inside it, off its edges.
editor_split_clip :: proc(a: ^App, id: u64) {
	e := &a.editor
	t := e.out_secs
	if _, _, audio := montage.find_audio_clip(a.montage, id); audio {
		right := montage.split_audio_clip(&a.montage, id, t)
		if right == 0 {
			notify(a, .Info, "Move the playhead inside the clip (off its edges) to split it")
			return
		}
		editor_select(a, right)
		montage_changed(a)
		return
	}
	index, found := montage.find_part(a.montage, id)
	under, _ := montage.locate_out(a.montage, t)
	if !found || under != index || !montage.split_at(&a.montage, t) {
		notify(a, .Info, "Move the playhead inside the clip (off its edges) to split it")
		return
	}
	editor_select(a, a.montage.parts[index + 1].id)
	e.label_for = 0
	montage_changed(a)
}

// Removes the selected part, whose track closes up and whose neighbour is selected next, or the selected
// audio clip.
editor_delete_selected :: proc(a: ^App) {
	id := a.editor.selected
	if !montage.remove_part(&a.montage, id) && !montage.remove_audio_clip(&a.montage, id) {return}
	editor_selection_fix(a)
	a.editor.label_for = 0
	montage_changed(a)
}

// Copies the selected part to just after it, or the selected audio clip to the nearest free place after
// it, and selects the copy.
editor_duplicate_selected :: proc(a: ^App) {
	id := a.editor.selected
	copy := montage.duplicate_part(&a.montage, id)
	if copy == 0 {copy = montage.duplicate_audio_clip(&a.montage, id)}
	if copy == 0 {return}
	editor_select(a, copy)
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
	min_ms, max_ms := editor_footage_limits(a, part^)
	before_start, before_end := part.start_ms, part.end_ms
	montage.trim(&a.montage, part.id, edge, delta_ms, min_ms, max_ms)
	if part.start_ms != before_start || part.end_ms != before_end {montage_changed(a)}
}

// Trims the start (or end) of the clip under the playhead to the playhead: the selected audio clip's when
// the playhead is inside it, else the part's, whose track closes up behind it so the playhead then shows
// the frame after the cut.
editor_trim_to_playhead :: proc(a: ^App, edge: montage.Edge) {
	e := &a.editor
	t := e.out_secs
	if c, _, ok := editor_selected_audio(a); ok && c.at_secs < t && t < montage.audio_clip_end(c^) {
		before := c^
		montage.trim_audio_clip(&a.montage, c.id, edge, t)
		if c^ != before {montage_changed(a)}
		return
	}
	index, at_ms := montage.locate_out(a.montage, t)
	if index < 0 {return}
	part := a.montage.parts[index]
	lo_ms, hi_ms := editor_footage_limits(a, part)
	delta := at_ms - (part.start_ms if edge == .Start else part.end_ms)
	montage.trim(&a.montage, part.id, edge, delta, lo_ms, hi_ms)
	after := a.montage.parts[index]
	if after.start_ms == part.start_ms && after.end_ms == part.end_ms {return}
	editor_select(a, part.id)
	montage_changed(a)
	editor_seek(a, montage.out_of_part(a.montage, index) if edge == .Start else t, true)
}

// Moves the playhead to the previous (`dir` -1) or next (1) edit point: the start or end of the montage, a
// part boundary, or an audio clip's edge.
editor_jump_edit :: proc(a: ^App, dir: int) {
	t := a.editor.out_secs
	best := 0.0 if dir < 0 else montage.total_out_secs(a.montage)
	consider :: proc(best: ^f64, t, point: f64, dir: int) {
		if dir < 0 && point < t - 0.001 && point > best^ {best^ = point}
		if dir > 0 && point > t + 0.001 && point < best^ {best^ = point}
	}
	at: f64
	for part in a.montage.parts {
		consider(&best, t, at, dir)
		at += montage.part_out_secs(part)
	}
	for track in a.montage.tracks {
		for c in track.clips {
			consider(&best, t, c.at_secs, dir)
			consider(&best, t, montage.audio_clip_end(c), dir)
		}
	}
	editor_seek(a, best, true)
}

// The Editor's keys. Space plays; S or B splits; Q and E trim to the playhead; Delete, Backspace or X
// deletes; Ctrl+D duplicates; Ctrl+Z undoes and Ctrl+Y or Ctrl+Shift+Z redoes; the arrows seek a second
// and, with Ctrl, jump between edit points; Home and End go to either end; "," and "." step a frame; Up and
// Down set the master volume; + - and 0 zoom; Escape clears the selection. Up, Down and Escape are the
// quality popup's while it is open.
@(private = "file")
editor_keys :: proc(a: ^App) {
	if text_focused(a) || modal_open(a) {return}
	e := &a.editor
	if key_pressed(a, .Space) {editor_toggle_play(a)}
	if key_pressed(a, .S) || key_pressed(a, .B) {editor_split(a)}
	if key_pressed(a, .Q) {editor_trim_to_playhead(a, .Start)}
	if key_pressed(a, .E) {editor_trim_to_playhead(a, .End)}
	if key_pressed(a, .Delete) || key_pressed(a, .Backspace) || key_pressed(a, .X) {editor_delete_selected(a)}
	if key_pressed(a, .D, {.Control}) {editor_duplicate_selected(a)}
	if key_pressed(a, .Z, {.Control}) {
		if !history_undo(a) {notify(a, .Info, "Nothing to undo")}
	}
	if key_pressed(a, .Y, {.Control}) || key_pressed(a, .Z, {.Control, .Shift}) {
		if !history_redo(a) {notify(a, .Info, "Nothing to redo")}
	}
	if key_pressed(a, .Arrow_Left) {editor_seek(a, e.out_secs - EDITOR_KEY_SEEK_SECS, true)}
	if key_pressed(a, .Arrow_Right) {editor_seek(a, e.out_secs + EDITOR_KEY_SEEK_SECS, true)}
	if key_pressed(a, .Arrow_Left, {.Control}) {editor_jump_edit(a, -1)}
	if key_pressed(a, .Arrow_Right, {.Control}) {editor_jump_edit(a, 1)}
	if key_pressed(a, .Home) {editor_seek(a, 0, true)}
	if key_pressed(a, .End) {editor_seek(a, montage.total_out_secs(a.montage), true)}
	if !a.export_quality.open {
		volume := editor_master_volume(a)
		if key_pressed(a, .Arrow_Up) {editor_set_master_volume(a, volume + EDITOR_MASTER_STEP)}
		if key_pressed(a, .Arrow_Down) {editor_set_master_volume(a, volume - EDITOR_MASTER_STEP)}
	}
	// "," and "." step a frame; with Shift they are "<" and ">", which step the same way.
	if key_pressed(a, .Comma) || key_pressed(a, .Comma, {.Shift}) {editor_step_frame(a, false)}
	if key_pressed(a, .Period) || key_pressed(a, .Period, {.Shift}) {editor_step_frame(a, true)}
	if key_pressed(a, .Equal) || key_pressed(a, .Equal, {.Shift}) || key_pressed(a, .Numpad_Add) {
		editor_zoom(a, TIMELINE_BUTTON_ZOOM, e.out_secs)
	}
	if key_pressed(a, .Minus) || key_pressed(a, .Numpad_Subtract) {
		editor_zoom(a, 1 / TIMELINE_BUTTON_ZOOM, e.out_secs)
	}
	if key_pressed(a, .Digit_0) || key_pressed(a, .Numpad_0) {editor_zoom_fit(a)}
	popup := e.menu.open || e.master_open || a.export_quality.open
	if !popup && key_pressed(a, .Escape) {editor_select(a, 0)}
}

@(private = "file")
editor_back :: proc(a: ^App) {
	editor_leave(a)
	a.mode = .Buffer
}

@(private = "file")
editor_empty_draw :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	w := min(dp(a, 320), r.width - dp(a, 2 * EDITOR_PAD_X))
	h := dp(a, 128)
	card := Rect{r.x + (r.width - w) / 2, r.y + (r.height - h) / 2, w, h}
	glass_island(a, card)
	inner := rect_inset(card, dp(a, 20), dp(a, 18))
	text(a, cut_top(&inner, dp(a, 24)), "No clips yet", .Title, pal.text, .Center)
	_ = cut_top(&inner, dp(a, 6))
	text(a, cut_top(&inner, dp(a, 20)), "Add clips from Buffer.", .Body, pal.muted, .Center)
	_ = cut_top(&inner, dp(a, 14))
	label :: "Back to Buffer"
	bw := button_width(a, label, .Left, .Primary)
	row := cut_top(&inner, dp(a, EDITOR_ROW_H))
	back_rect := Rect{row.x + (row.width - bw) / 2, row.y, bw, row.height}
	if button(a, id_of("editor.empty.back"), back_rect, label, .Primary, .Left) {
		editor_back(a)
	}
}

// The transport row: back, play/pause, split and the time on the left; the title, Copy and Export on the
// right, which open the quality popup.
@(private = "file")
editor_transport_draw :: proc(a: ^App, r: Rect) {
	e := &a.editor
	pal := palette(a)
	glass_island(a, r)
	row := rect_inset(r, dp(a, 10), 0)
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
	play_label := "Pause" if playing else "Play"
	play_glyph: Glyph = .Pause if playing else .Play
	pw := max(button_width(a, "Play", .Play, .Primary), button_width(a, "Pause", .Pause, .Primary))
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
	export_label := "Copying..." if a.jobs.target == .Copy else "Rendering..."
	if !exporting {
		export_label = fmt.tprintf("Export (%s)", editor_fmt_secs(editor_exported_secs(a)))
	}
	export_w := button_width(a, export_label, .Download, .Primary)
	rest := gap * 6 + split_w + clock_w + export_w + icon + dp(a, 60)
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
	export_open := export_quality_showing(a, .Editor, .Save)
	if button(a, id_of("editor.export"), export_rect, export_label, .Primary, .Download, !busy, export_open) {
		export_quality_toggle(a, .Editor, .Save)
	}
	export_quality_anchor(a, .Editor, .Save, export_rect)
	_ = cut_right(&row, gap)
	copy_rect := cut_right(&row, icon)
	copy_open := export_quality_showing(a, .Editor, .Copy)
	if icon_button(a, id_of("editor.copy"), copy_rect, .Copy, "Copy to clipboard", !busy, selected = copy_open) {
		export_quality_toggle(a, .Editor, .Copy)
	}
	export_quality_anchor(a, .Editor, .Copy, copy_rect)
	if exporting {
		bar := Rect{export_rect.x, export_rect.y + export_rect.height - dp(a, 3), export_rect.width, dp(a, 3)}
		layer_push(a, export_rect)
		fill(a, bar, pal.surface)
		bar.width *= f32(clamp(a.jobs.fraction, 0, 1))
		accent_bar(a, bar, pal.accent)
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

// The inspector: the selected part's label, speed, volume, fine trim and actions, or the selected audio
// clip's volume, fades and actions; then the audio library.
@(private = "file")
editor_inspector_draw :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	glass_island(a, r)
	inner := rect_inset(r, dp(a, 12), dp(a, 10))
	selection := true
	if part, ok := editor_selected_part(a); ok {
		editor_part_inspector_draw(a, &inner, part^)
	} else if c, track, found := editor_selected_audio(a); found {
		editor_audio_inspector_draw(a, &inner, c^, track^)
	} else {
		selection = false
	}
	if selection {
		_ = cut_top(&inner, dp(a, 14))
		line_h(a, inner.x, inner.x + inner.width, inner.y, pal.border)
		_ = cut_top(&inner, dp(a, 10))
	}
	library_draw(a, inner)
}

// The selected part's label, speed, volume, fine trim and actions, from the top of `area`.
@(private = "file")
editor_part_inspector_draw :: proc(a: ^App, area: ^Rect, part: montage.Part) {
	e := &a.editor
	pal := palette(a)
	gap := dp(a, EDITOR_GAP)
	small_gap := dp(a, 4)
	head := cut_top(area, dp(a, EDITOR_ROW_H))
	text(a, head, "Selected Clip", .Title, pal.text)
	text(a, head, editor_speed_label(part.speed), .Mono, pal.muted, .Right)
	_ = cut_top(area, small_gap)

	if e.label_for != part.id {
		field_set(&e.label_field, part.label)
		e.label_for = part.id
	}
	label_rect := cut_top(area, dp(a, EDITOR_ROW_H))
	changed, _ := text_field(a, id_of("editor.label"), label_rect, &e.label_field, "Clip label")
	if changed {
		montage.set_label(&a.montage, part.id, field_text(&e.label_field))
		montage_changed(a)
	}
	_ = cut_top(area, gap)

	text(a, cut_top(area, dp(a, EDITOR_CAPTION_H)), "Speed", .Caption, pal.muted)
	editor_speed_chips_draw(a, area, part.id, part.speed)
	_ = cut_top(area, small_gap)
	editor_speed_fine_draw(a, cut_top(area, dp(a, EDITOR_ROW_H)), part.id)
	_ = cut_top(area, gap)

	volume := part.volume
	volume_row := cut_top(area, dp(a, EDITOR_ROW_H))
	if editor_level_row(a, volume_row, id_of("editor.part_volume"), "Volume", &volume, montage.PART_VOLUME_MAX,
		   editor_percent(volume)) {
		montage.set_part_volume(&a.montage, part.id, volume)
		montage_changed(a)
	}
	_ = cut_top(area, gap)

	trims := cut_top(area, dp(a, EDITOR_ROW_H))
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
	_ = cut_top(area, gap)

	actions := cut_top(area, dp(a, EDITOR_ROW_H))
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
	delete_r := cut_right(&actions, icon)
	if icon_button(a, id_of("editor.delete"), delete_r, .Trash, "Delete (Del)", kind = .Danger) {
		editor_delete_selected(a)
	}
	_ = cut_right(&actions, small_gap)
	if icon_button(a, id_of("editor.duplicate"), cut_right(&actions, icon), .Copy, "Duplicate (Ctrl+D)") {
		editor_duplicate_selected(a)
	}
	_ = cut_right(&actions, small_gap)
	if icon_button(a, id_of("editor.right"), cut_right(&actions, icon), .Right, "Move Right",
		   enabled = index < count - 1) {
		editor_move_selected(a, 1)
	}
	_ = cut_right(&actions, small_gap)
	if icon_button(a, id_of("editor.left"), cut_right(&actions, icon), .Left, "Move Left", enabled = index > 0) {
		editor_move_selected(a, -1)
	}
}

// The selected audio clip's file, volume, fades and actions, from the top of `area`.
@(private = "file")
editor_audio_inspector_draw :: proc(a: ^App, area: ^Rect, c: montage.Audio_Clip, track: montage.Audio_Track) {
	pal := palette(a)
	gap := dp(a, EDITOR_GAP)
	small_gap := dp(a, 4)
	head := cut_top(area, dp(a, EDITOR_ROW_H))
	text(a, head, "Selected Audio", .Title, pal.text)
	text(a, head, editor_fmt_secs(c.length_secs), .Mono, pal.muted, .Right)
	_ = cut_top(area, small_gap)
	text(a, cut_top(area, dp(a, 18)), c.source.filename, .Small, pal.muted)
	_ = cut_top(area, gap)

	volume := c.volume
	row := cut_top(area, dp(a, EDITOR_ROW_H))
	if editor_level_row(a, row, id_of("editor.audio_volume"), "Volume", &volume, montage.AUDIO_VOLUME_MAX,
		   editor_percent(volume)) {
		montage.set_audio_clip_volume(&a.montage, c.id, volume)
		montage_changed(a)
	}
	_ = cut_top(area, small_gap)
	longest := min(c.length_secs, 10)
	fade_in, fade_out := c.fade_in_secs, c.fade_out_secs
	row = cut_top(area, dp(a, EDITOR_ROW_H))
	if editor_level_row(a, row, id_of("editor.fade_in"), "Fade in", &fade_in, longest,
		   fmt.tprintf("%.1fs", fade_in)) {
		montage.set_audio_fades(&a.montage, c.id, fade_in, fade_out)
		montage_changed(a)
	}
	_ = cut_top(area, small_gap)
	row = cut_top(area, dp(a, EDITOR_ROW_H))
	if editor_level_row(a, row, id_of("editor.fade_out"), "Fade out", &fade_out, longest,
		   fmt.tprintf("%.1fs", fade_out)) {
		montage.set_audio_fades(&a.montage, c.id, fade_in, fade_out)
		montage_changed(a)
	}
	_ = cut_top(area, gap)

	actions := cut_top(area, dp(a, EDITOR_ROW_H))
	text(a, actions, track.name, .Small, pal.faint)
	icon := dp(a, EDITOR_ROW_H)
	if icon_button(a, id_of("editor.audio_delete"), cut_right(&actions, icon), .Trash, "Delete (Del)",
		   kind = .Danger) {
		editor_delete_selected(a)
	}
	_ = cut_right(&actions, small_gap)
	if icon_button(a, id_of("editor.audio_duplicate"), cut_right(&actions, icon), .Copy, "Duplicate (Ctrl+D)") {
		editor_duplicate_selected(a)
	}
	_ = cut_right(&actions, small_gap)
	if icon_button(a, id_of("editor.audio_split"), cut_right(&actions, icon), .Split, "Split at playhead (S)") {
		editor_split(a)
	}
}

// A labelled slider from 0 to `hi` with `readout` after it; true when a drag changed `value`.
@(private = "file")
editor_level_row :: proc(
	a: ^App,
	r: Rect,
	id: Id,
	label: string,
	value: ^f64,
	hi: f64,
	readout: string,
) -> bool {
	pal := palette(a)
	row := r
	text(a, cut_left(&row, dp(a, 64)), label, .Small, pal.muted)
	text(a, cut_right(&row, text_width(a, "200%", .Mono) + dp(a, 2)), readout, .Mono, pal.muted, .Right)
	_ = cut_right(&row, dp(a, EDITOR_GAP))
	return slider(a, id, row, value, 0, hi, 0.01)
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
	glass_popup(a, panel, ui.pill_radius(panel))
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
