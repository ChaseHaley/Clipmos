package main

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "cosmos:ui"
import "clipmos:montage"

// Layout of the Editor body, in DIPs.
EDITOR_PAD_X :: 10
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
// timeline, the audio library panel, the right-click menu and the text fields. `seen_revision` and
// `seen_epoch` are the montage revision and history epoch editor_sync last caught up with.
Editor :: struct {
	player:         Editor_Player,
	timeline:       Editor_Timeline,
	library:        Library_View,
	menu:           Editor_Menu,
	out_secs:       f64,
	selected:       u64,
	selected_index: int,
	label_field:    Bound_Field,
	title_field:    Bound_Field,
	speed_field:    Bound_Field,
	seen_revision:  u64,
	seen_epoch:     u64,
	// The master volume popup, open above the speaker button at master_anchor; master_seen says the
	// transport row drew that button this frame, so the popup closes when the button is gone.
	master_open:    bool,
	master_anchor:  Rect,
	master_seen:    bool,
}

editor_init :: proc(a: ^App) {
	library_init(a)
	editor_timeline_init(a)
	a.editor.selected_index = -1
}

editor_destroy :: proc(a: ^App) {
	e := &a.editor
	editor_player_destroy(a)
	library_destroy(a)
	editor_timeline_destroy(a)
	bound_field_destroy(&e.label_field)
	bound_field_destroy(&e.title_field)
	bound_field_destroy(&e.speed_field)
}

// Entering the Editor pauses the Buffer viewer (it must not resume on its own later) and reloads the audio
// library.
editor_enter :: proc(a: ^App) {
	viewer_suspend(a)
	library_refresh(a)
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
		e.selected_index = index
		return
	}
	if _, _, ok := montage.find_audio_clip(a.montage, e.selected); ok {return}
	n := len(a.montage.parts)
	if e.selected_index < 0 || n == 0 {
		e.selected, e.selected_index = 0, -1
		return
	}
	e.selected_index = clamp(e.selected_index, 0, n - 1)
	e.selected = a.montage.parts[e.selected_index].id
}

// Catches the Editor up with montage edits made anywhere: the selection moves off what is gone, and after
// an undo or a redo, which put another montage in place, the menu and the timeline's drags start over and
// the preview reloads at the playhead.
editor_sync :: proc(a: ^App) {
	e := &a.editor
	if e.seen_revision == a.montage.revision {return}
	e.seen_revision = a.montage.revision
	editor_selection_fix(a)
	if e.seen_epoch == a.history.epoch {return}
	e.seen_epoch = a.history.epoch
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

// Selects a part or an audio clip by id, or nothing with 0.
editor_select :: proc(a: ^App, id: u64) {
	e := &a.editor
	e.selected, e.selected_index = id, -1
	if index, ok := montage.find_part(a.montage, id); ok {e.selected_index = index}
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

// The Editor's keys: those of the Editor actions (editor_actions), and Space to play; the arrows seek a
// second and, with Ctrl, jump between edit points; Home and End go to either end; "," and "." step a frame;
// Up and Down set the master volume; + - and 0 zoom; Escape clears the selection. Up, Down and Escape are
// the quality popup's while it is open.
@(private = "file")
editor_keys :: proc(a: ^App) {
	if text_focused(a) || modal_open(a) {return}
	e := &a.editor
	if key_pressed(a, .Space) {editor_toggle_play(a)}
	editor_action_keys(a)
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
	split := editor_actions[.Split]
	split_w := button_width(a, split.label, split.glyph)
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
	split_r := cut_left(&row, split_w)
	if button(a, id_of("editor.split"), split_r, split.label, .Normal, split.glyph, tooltip = split.shortcut) {
		editor_act(a, .Split, editor_playhead_target(a))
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
		typed, _, commit := bound_field(a, id_of("editor.title"), title_rect, &e.title_field, 0, a.montage.title,
			"Export filename...", live = true)
		if commit {montage.set_title(&a.montage, typed)}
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

	label_rect := cut_top(area, dp(a, EDITOR_ROW_H))
	label, to, commit := bound_field(a, id_of("editor.label"), label_rect, &e.label_field, part.id, part.label,
		"Clip label", live = true)
	if commit {montage.set_label(&a.montage, to, label)}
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
		editor_set_volume(a, part.id, volume)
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
			_ = editor_trim_part(a, part.id, t.edge, t.delta)
		}
	}
	_ = cut_top(area, gap)

	actions := cut_top(area, dp(a, EDITOR_ROW_H))
	mute: Editor_Action = .Unmute if part.muted else .Mute
	mute_info := editor_actions[mute]
	mute_w := max(button_width(a, "Unmute", .Volume), button_width(a, "Mute", .Mute))
	if button(a, id_of("editor.mute"), cut_left(&actions, mute_w), mute_info.label, .Normal, mute_info.glyph) {
		editor_act(a, mute, part.id)
	}
	icon := dp(a, EDITOR_ROW_H)
	index, _ := montage.find_part(a.montage, part.id)
	Action_Button :: struct {
		action:  Editor_Action,
		enabled: bool,
	}
	buttons := [?]Action_Button {
		{.Delete, true},
		{.Duplicate, true},
		{.Move_Right, index < len(a.montage.parts) - 1},
		{.Move_Left, index > 0},
	}
	for b, i in buttons {
		if i > 0 {_ = cut_right(&actions, small_gap)}
		r := cut_right(&actions, icon)
		kind: Button_Kind = .Danger if b.action == .Delete else .Ghost
		glyph, tip := editor_actions[b.action].glyph, editor_action_tip(b.action)
		if icon_button(a, id_of("editor.part_action", int(b.action)), r, glyph, tip, b.enabled, kind) {
			editor_act(a, b.action, part.id)
		}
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
		editor_set_volume(a, c.id, volume)
	}
	_ = cut_top(area, small_gap)
	fade_in, fade_out := c.fade_in_secs, c.fade_out_secs
	row = cut_top(area, dp(a, EDITOR_ROW_H))
	if editor_level_row(a, row, id_of("editor.fade_in"), "Fade in", &fade_in, c.length_secs,
		   fmt.tprintf("%.1fs", fade_in)) {
		montage.set_audio_fades(&a.montage, c.id, fade_in, fade_out)
	}
	_ = cut_top(area, small_gap)
	row = cut_top(area, dp(a, EDITOR_ROW_H))
	if editor_level_row(a, row, id_of("editor.fade_out"), "Fade out", &fade_out, c.length_secs,
		   fmt.tprintf("%.1fs", fade_out)) {
		montage.set_audio_fades(&a.montage, c.id, fade_in, fade_out)
	}
	_ = cut_top(area, gap)

	actions := cut_top(area, dp(a, EDITOR_ROW_H))
	text(a, actions, track.name, .Small, pal.faint)
	icon := dp(a, EDITOR_ROW_H)
	for action, i in ([?]Editor_Action{.Delete, .Duplicate, .Split}) {
		if i > 0 {_ = cut_right(&actions, small_gap)}
		r := cut_right(&actions, icon)
		kind: Button_Kind = .Danger if action == .Delete else .Ghost
		glyph, tip := editor_actions[action].glyph, editor_action_tip(action)
		if icon_button(a, id_of("editor.audio_action", int(action)), r, glyph, tip, kind = kind) {
			editor_act(a, action, editor_playhead_target(a) if action == .Split else c.id)
		}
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
		editor_set_speed(a, id, math.exp(position))
	}

	shown := editor_speed_digits(a.montage.parts[index].speed)
	field_id := id_of("editor.speed_value")
	text_in, to, commit := bound_field(a, field_id, field_rect, &e.speed_field, id, shown, "1")
	if commit {
		typed_text := strings.trim_space(strings.trim_suffix(strings.trim_space(text_in), "x"))
		if typed, ok := strconv.parse_f64(typed_text); ok && typed > 0 {editor_set_speed(a, to, typed)}
	}
	text(a, unit, "x", .Body, pal.muted)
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
			editor_set_speed(a, id, speed)
		}
	}
}
