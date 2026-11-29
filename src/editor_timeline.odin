package main

import "core:fmt"
import "core:math"
import "core:strings"
import "cosmos:render"
import "cosmos:ui"
import "clipmos:events"
import "clipmos:montage"
import "clipmos:timeline"

// Layout of the Editor timeline, in DIPs.
// The track headers are wide enough for a mute toggle, a name, a volume slider of at least
// EDITOR_SLIDER_MIN_W, its % readout and a track's delete button.
EDITOR_TRACK_HEAD_W :: 236
EDITOR_SLIDER_MIN_W :: 56
EDITOR_RULER_H :: 20
EDITOR_LANE_VIDEO_H :: 72
// A part's block holds its label row, a status row for its muted or pruned mark, and its event markers
// below them.
EDITOR_PART_LABEL_H :: 18
EDITOR_PART_STATUS_H :: 16
EDITOR_LANE_AUDIO_H :: 44
EDITOR_LANE_GAP :: 4
EDITOR_ADD_ROW_H :: 26
EDITOR_SCROLLBAR_H :: 8
// How far inside a clip from its edge the pointer takes the edge, so neighbours never share one, and how
// big a fade handle is.
EDITOR_EDGE_GRAB :: 6
EDITOR_FADE_HANDLE :: 9
// How far the pointer travels before a press on a clip becomes a drag, and how near a dragged edge or gain
// line snaps.
EDITOR_DRAG_SLOP :: 4
EDITOR_SNAP :: 8
// Very short clips still get this much width to be clicked.
EDITOR_BLOCK_HIT_MIN_W :: 8
// The closest zoom, in pixels per second of output time: about 13 pixels a frame at 60 fps.
EDITOR_MAX_PX_PER_SEC :: 800
// Room after the montage and its audio, as a share of the visible span, so audio can be dropped there.
EDITOR_TAIL_SHARE :: 0.25
// While a drag holds the pointer this near the lanes' left or right edge, the view scrolls by this share of
// the visible span each frame.
EDITOR_EDGE_SCROLL_ZONE :: 24
EDITOR_EDGE_SCROLL :: 0.015
// How far one wheel notch scrolls the track rows, in DIPs.
EDITOR_ROWS_NOTCH :: 40
// How far apart labelled ruler ticks are at least, in DIPs, and the steps they are chosen from, in seconds.
EDITOR_TICK_MIN :: 72
EDITOR_TICK_STEPS :: [?]f64{0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600}
// The width of one waveform column in DIPs, and the most columns one clip draws.
EDITOR_WAVE_COLUMN :: 2
EDITOR_WAVE_MAX :: 4096
EDITOR_VOLUME_STEP :: 0.05
// A clip's volume line runs on a decibel scale from silence at the clip's bottom through EDITOR_GAIN_FLOOR_DB
// to EDITOR_GAIN_TOP_DB (a gain of 2) at its top, which puts full gain at 80% of the clip's height, out of
// the way of a press in its middle that moves it.
EDITOR_GAIN_FLOOR_DB :: -24.0
EDITOR_GAIN_TOP_DB :: 6.0206
// One frame of 60 fps footage: an end trim lands the playhead this far before the part's end.
EDITOR_FRAME_SECS :: 1.0 / 60

// What a held left button is doing on the timeline. A press on a clip waits as Part_Press or Audio_Press
// until the pointer travels EDITOR_DRAG_SLOP, so a click only selects.
Editor_Drag_Kind :: enum {
	None,
	Scrub,
	Thumb,
	Part_Press,
	Part_Move,
	Part_Trim,
	Part_Gain,
	Audio_Press,
	Audio_Move,
	Audio_Trim,
	Audio_Gain,
	Fade_In,
	Fade_Out,
	Library,
}

// The drag under way and what it started from.
Editor_Drag :: struct {
	kind:       Editor_Drag_Kind,
	// The part or audio clip dragged, and the edge a trim moves.
	id:         u64,
	edge:       montage.Edge,
	// Where the press was, in window pixels and in output time.
	press:      [2]f32,
	press_secs: f64,
	// A part's index, output start and length, and source range when pressed; a trim's pending edge, in
	// source milliseconds, applied on release so the players do not reload the part at every step.
	index:      int,
	out_start:  f64,
	out_len:    f64,
	start_ms:   i64,
	end_ms:     i64,
	pending_ms: i64,
	// An audio clip's track id, start and end when pressed.
	track:      u64,
	at, end:    f64,
	// The pointer's offset into the dragged clip, in seconds.
	grab:       f64,
	// A part move's drop slot and where its block is drawn.
	slot:       int,
	shown_at:   f64,
	// An audio move or a library drop aimed below the last track, which makes a new track; its start.
	new_track:  bool,
	drop_at:    f64,
	drop_row:   int,
	// A library drop's item, as an index into library_items.
	item:       int,
	// The lane a gain line was grabbed in, and the gain and fades of what was pressed.
	lane:       Rect,
	gain:       f64,
	fade_in:    f64,
	fade_out:   f64,
	// The playhead when the drag began, which edges snap to: a trim moves the playhead along with it.
	playhead:   f64,
	// The scrollbar thumb's grab offset, in pixels.
	thumb_grab: f32,
	// The last update snapped to snap_secs, which draws a line there.
	snapped:    bool,
	snap_secs:  f64,
}

// The timeline's view and pointer state. `px_per_sec` and `start_secs` place output time on the lanes;
// `fit` keeps the whole montage in view until the user zooms or scrolls, and the playback follow leaves a
// view the user moved (`detached`) alone until the playhead is back in it. `slots` hold where each part's
// block is drawn while a reorder eases (D-069).
Editor_Timeline :: struct {
	px_per_sec:   f64,
	start_secs:   f64,
	fit:          bool,
	detached:     bool,
	scroll_y:     f32,
	drag:         Editor_Drag,
	slots:        map[u64]ui.Motion,
	settling:     bool,
	// The track being renamed in its header, and the name field.
	rename:       u64,
	rename_field: Field,
	wave:         [EDITOR_WAVE_MAX]f32,
	// The lanes' rect as last laid out, which presses and zooms map against.
	lanes:        Rect,
}

// One row of the timeline: its header and lane, in window pixels.
Editor_Row_Kind :: enum {
	Clips,
	Clip_Audio,
	Track,
	Add,
}

Editor_Row :: struct {
	kind:       Editor_Row_Kind,
	// The audio track's index, for Track rows.
	track:      int,
	head, lane: Rect,
}

// Where a part's block is drawn, in output seconds.
@(private = "file")
Editor_Box :: struct {
	at, length: f64,
}

editor_timeline_init :: proc(a: ^App) {
	tl := &a.editor.timeline
	tl.fit = true
	tl.slots = make(map[u64]ui.Motion)
}

editor_timeline_destroy :: proc(a: ^App) {
	tl := &a.editor.timeline
	delete(tl.slots)
	field_destroy(&tl.rename_field)
}

// The height the timeline wants: its ruler, every row and the scrollbar.
editor_timeline_height :: proc(a: ^App) -> f32 {
	return dp(a, 16) + dp(a, EDITOR_RULER_H) + dp(a, 4) + editor_rows_height(a) + dp(a, 4) +
		dp(a, EDITOR_SCROLLBAR_H)
}

// The output time the timeline spans: the montage, and any audio past its end.
editor_content_secs :: proc(a: ^App) -> f64 {
	content := montage.total_out_secs(a.montage)
	for track in a.montage.tracks {
		for c in track.clips {content = max(content, montage.audio_clip_end(c))}
	}
	return content
}

// Gives audio clips whose file's length is not known yet that length once the waveform analysis has it,
// which shortens clips that ran past the file's end. This is not an edit of the user's, so it is saved but
// not an undo step.
@(private = "file")
editor_learn_file_secs :: proc(a: ^App) {
	for track in a.montage.tracks {
		for c in track.clips {
			if c.file_secs > 0 {continue}
			if secs, ok := waveform_file_secs(a, c.source.path); ok {
				montage.set_audio_file_secs(&a.montage, c.source.path, secs)
				montage_save_soon(a)
				return
			}
		}
	}
}

// Zooms by `factor` keeping output time `anchor` where it is, unless it is off screen; zooming out as far
// as the whole montage fits goes back to following its length.
editor_zoom :: proc(a: ^App, factor: f64, anchor: f64) {
	tl := &a.editor.timeline
	lanes := tl.lanes.width
	if lanes <= 0 {return}
	fit := editor_fit_px_per_sec(a, lanes)
	next := clamp(tl.px_per_sec * factor, fit, EDITOR_MAX_PX_PER_SEC)
	visible := f64(lanes) / tl.px_per_sec
	at := anchor
	if at < tl.start_secs || at > tl.start_secs + visible {at = tl.start_secs + visible / 2}
	tl.start_secs = at - (at - tl.start_secs) * tl.px_per_sec / next
	tl.px_per_sec = next
	tl.fit = next <= fit * 1.0001
	tl.detached = true
}

// Shows the whole montage again.
editor_zoom_fit :: proc(a: ^App) {
	tl := &a.editor.timeline
	tl.fit, tl.detached = true, false
}

// The montage changed under the timeline (undo, redo): drags and the rename stop.
editor_timeline_reset :: proc(a: ^App) {
	tl := &a.editor.timeline
	tl.drag = {}
	tl.rename = 0
	clear(&tl.slots)
	a.editor.player.scrubbing = false
}

// The multi-track timeline: the ruler over the lanes; the Clips track, whose parts follow each other without
// gaps; the Clip Audio row with each part's own audio; any number of audio tracks; and a row to add one.
// Track headers sit on the left, the scrollbar at the bottom, and the playhead over the ruler and every row.
// Clicking or dragging the ruler or empty lane seeks; clips are selected by a click, moved by dragging their
// body, trimmed by dragging their edges, and their gain set by dragging their volume line.
editor_timeline_draw :: proc(a: ^App, r: Rect) {
	e := &a.editor
	tl := &e.timeline
	pal := palette(a)
	glass_island(a, r)
	inner := rect_inset(r, dp(a, 10), dp(a, 8))
	bar_row := cut_bottom(&inner, dp(a, EDITOR_SCROLLBAR_H))
	_ = cut_bottom(&inner, dp(a, 4))
	heads := cut_left(&inner, dp(a, EDITOR_TRACK_HEAD_W))
	_ = cut_left(&inner, dp(a, 10))
	corner := cut_top(&heads, dp(a, EDITOR_RULER_H))
	ruler := cut_top(&inner, dp(a, EDITOR_RULER_H))
	_ = cut_top(&heads, dp(a, 4))
	_ = cut_top(&inner, dp(a, 4))
	area := inner
	heads.height = area.height
	bar := Rect{area.x, bar_row.y, area.width, bar_row.height}

	tl.lanes = area
	editor_learn_file_secs(a)
	editor_view_update(a, area.width)
	room := max(0, editor_rows_height(a) - area.height)
	tl.scroll_y = clamp(tl.scroll_y, 0, room)
	rows := editor_rows(a, heads, area)
	total := montage.total_out_secs(a.montage)
	modal := modal_open(a)

	editor_drag_update(a, rows, area)
	view := Rect{area.x, ruler.y, area.width, area.y + area.height - ruler.y}
	if !modal {editor_timeline_wheel(a, heads, view, room)}

	// The ruler and the lanes' background seek; they register first, so the clips and controls drawn later
	// take their own presses.
	ruler_hit := interact(a, id_of("editor.ruler"), ruler, .Hand)
	background := interact(a, id_of("editor.lanes"), area)
	if ruler_hit.pressed || background.pressed {
		if background.pressed {editor_select(a, 0)}
		editor_scrub_start(a, editor_secs_at(tl, area, a.ui.pointer.x))
	}
	editor_zoom_buttons(a, corner)
	editor_ruler_draw(a, ruler)

	boxes := editor_part_layout(a)
	layer_push(a, area)
	for row in rows {
		if row.lane.y + row.lane.height < area.y || row.lane.y > area.y + area.height {continue}
		switch row.kind {
		case .Clips:
			editor_clips_lane(a, row.lane, boxes)
		case .Clip_Audio:
			editor_clip_audio_lane(a, row.lane, boxes)
		case .Track:
			editor_track_lane(a, row.lane, row.track)
		case .Add:
			editor_add_lane(a, row.lane)
		}
	}
	// What lies past the montage's end is not exported.
	end_x := editor_x(tl, area, total)
	if end_x < area.x + area.width {
		past := Rect{max(end_x, area.x), area.y, area.x + area.width - max(end_x, area.x), area.height}
		fill(a, past, {0, 0, 0, 0.22})
		line_v(a, math.round(end_x), area.y, area.y + area.height, color_alpha(pal.text, 0.25))
	}
	editor_drag_overlay(a, rows, area)
	layer_pop(a)

	layer_push(a, heads)
	for row in rows {
		if row.head.y + row.head.height < heads.y || row.head.y > heads.y + heads.height {continue}
		// A track added or deleted leaves the rows behind it out of date.
		if editor_head_draw(a, row) {break}
	}
	layer_pop(a)

	// The playhead draws over the ruler and every row.
	x := math.round(editor_x(tl, area, e.out_secs))
	if x >= area.x - 1 && x <= area.x + area.width + 1 {
		layer_push(a, Rect{area.x - dp(a, 4), ruler.y, area.width + dp(a, 8), view.height})
		playhead_draw(a, x, ruler.y, area.y + area.height)
		layer_pop(a)
	}
	editor_scrollbar(a, bar, modal)
}

// The scale at which the whole montage, and its audio, fits `width`.
@(private = "file")
editor_fit_px_per_sec :: proc(a: ^App, width: f32) -> f64 {
	return f64(width) / max(editor_content_secs(a) * 1.02, 1)
}

// Brings the view up to date: the fit scale while fitting (not while a drag edits, so what is dragged
// stays under the pointer), the zoom and scroll inside their limits, and the playhead followed during
// playback.
@(private = "file")
editor_view_update :: proc(a: ^App, width: f32) {
	e := &a.editor
	tl := &e.timeline
	if width <= 0 {return}
	fit := editor_fit_px_per_sec(a, width)
	editing := tl.drag.kind != .None && tl.drag.kind != .Scrub && tl.drag.kind != .Thumb
	if !editing {
		if tl.fit || tl.px_per_sec <= fit {
			tl.px_per_sec, tl.start_secs, tl.fit = fit, 0, true
		}
	}
	tl.px_per_sec = clamp(tl.px_per_sec, min(fit, EDITOR_MAX_PX_PER_SEC), EDITOR_MAX_PX_PER_SEC)
	editor_view_clamp(a, width)
	visible := f64(width) / tl.px_per_sec
	playhead := e.out_secs
	inside := playhead >= tl.start_secs && playhead <= tl.start_secs + visible
	if tl.detached && inside {tl.detached = false}
	if editor_playing(a) && !tl.detached && !inside && tl.drag.kind == .None {
		tl.start_secs = playhead - visible * 0.1
		editor_view_clamp(a, width)
	}
}

// Keeps the visible span inside the content and the tail after it.
@(private = "file")
editor_view_clamp :: proc(a: ^App, width: f32) {
	tl := &a.editor.timeline
	visible := f64(width) / tl.px_per_sec
	extent := editor_content_secs(a) + visible * EDITOR_TAIL_SHARE
	tl.start_secs = clamp(tl.start_secs, 0, max(0, extent - visible))
	if tl.fit {tl.start_secs = 0}
}

// The window x of output time `secs` on lanes starting at `lanes.x`.
editor_x :: proc(tl: ^Editor_Timeline, lanes: Rect, secs: f64) -> f32 {
	return lanes.x + f32((secs - tl.start_secs) * tl.px_per_sec)
}

// The output time at window x on lanes starting at `lanes.x`.
editor_secs_at :: proc(tl: ^Editor_Timeline, lanes: Rect, x: f32) -> f64 {
	return tl.start_secs + f64(x - lanes.x) / tl.px_per_sec
}

// The height of every row and the gaps between them.
@(private = "file")
editor_rows_height :: proc(a: ^App) -> f32 {
	gap := dp(a, EDITOR_LANE_GAP)
	h := dp(a, EDITOR_LANE_VIDEO_H) + gap + dp(a, EDITOR_LANE_AUDIO_H)
	h += f32(len(a.montage.tracks)) * (gap + dp(a, EDITOR_LANE_AUDIO_H))
	return h + gap + dp(a, EDITOR_ADD_ROW_H)
}

// The rows, top to bottom, scrolled by the timeline's vertical scroll; in the temp allocator.
@(private = "file")
editor_rows :: proc(a: ^App, heads, lanes: Rect) -> []Editor_Row {
	tl := &a.editor.timeline
	n := len(a.montage.tracks)
	rows := make([]Editor_Row, n + 3, context.temp_allocator)
	y := lanes.y - tl.scroll_y
	gap := dp(a, EDITOR_LANE_GAP)
	for &row, i in rows {
		switch {
		case i == 0:
			row.kind = .Clips
		case i == 1:
			row.kind = .Clip_Audio
		case i < n + 2:
			row.kind, row.track = .Track, i - 2
		case:
			row.kind = .Add
		}
		h := dp(a, EDITOR_LANE_AUDIO_H)
		if row.kind == .Clips {h = dp(a, EDITOR_LANE_VIDEO_H)}
		if row.kind == .Add {h = dp(a, EDITOR_ADD_ROW_H)}
		row.head = Rect{heads.x, y, heads.width, h}
		row.lane = Rect{lanes.x, y, lanes.width, h}
		y += h + gap
	}
	return rows
}

// The row under window y: the Add row for anything below the last row, -1 above the first.
@(private = "file")
editor_row_at :: proc(rows: []Editor_Row, y: f32) -> int {
	if len(rows) == 0 || y < rows[0].lane.y {return -1}
	for row, i in rows {
		if y < row.lane.y + row.lane.height + 2 {return i}
	}
	return len(rows) - 1
}

// The wheel over the headers scrolls the rows; over the ruler and lanes it pans, a tenth of the visible
// span per notch, and with Ctrl it zooms about the pointer.
@(private = "file")
editor_timeline_wheel :: proc(a: ^App, heads, view: Rect, room: f32) {
	tl := &a.editor.timeline
	if notches, _ := wheel_take(a, heads); notches != 0 && room > 0 {
		tl.scroll_y = clamp(tl.scroll_y - notches * dp(a, EDITOR_ROWS_NOTCH), 0, room)
	}
	notches_y, notches_x := wheel_take(a, view)
	if notches_y == 0 && notches_x == 0 {return}
	if .Control in a.ui.modifiers {
		if notches_y != 0 {
			anchor := editor_secs_at(tl, view, clamp(a.ui.wheel_pos.x, view.x, view.x + view.width))
			editor_zoom(a, math.pow(TIMELINE_WHEEL_ZOOM, f64(notches_y)), anchor)
		}
		return
	}
	visible := f64(view.width) / tl.px_per_sec
	tl.start_secs -= f64(notches_y + notches_x) * visible / 10
	tl.fit, tl.detached = false, true
	editor_view_clamp(a, view.width)
}

// The zoom out, zoom in and fit buttons in the corner over the track headers.
@(private = "file")
editor_zoom_buttons :: proc(a: ^App, corner: Rect) {
	tl := &a.editor.timeline
	row := corner
	size := row.height
	playhead := a.editor.out_secs
	fit_label :: "Fit"
	fit_r := cut_right(&row, button_width(a, fit_label, .None, .Chip))
	fit_tip :: "Fit everything (0)"
	if button(a, id_of("editor.zoom_fit"), fit_r, fit_label, .Chip, selected = tl.fit, tooltip = fit_tip) {
		editor_zoom_fit(a)
	}
	_ = cut_right(&row, dp(a, 4))
	if icon_button(a, id_of("editor.zoom_in"), cut_right(&row, size), .Zoom_In, "Zoom in (+)",
		   tl.px_per_sec < EDITOR_MAX_PX_PER_SEC) {
		editor_zoom(a, TIMELINE_BUTTON_ZOOM, playhead)
	}
	if icon_button(a, id_of("editor.zoom_out"), cut_right(&row, size), .Zoom_Out, "Zoom out (-)", !tl.fit) {
		editor_zoom(a, 1 / TIMELINE_BUTTON_ZOOM, playhead)
	}
}

// The ruler: labelled major ticks at a round step at least EDITOR_TICK_MIN apart, and minor ticks between.
@(private = "file")
editor_ruler_draw :: proc(a: ^App, ruler: Rect) {
	tl := &a.editor.timeline
	pal := palette(a)
	steps := EDITOR_TICK_STEPS
	step := steps[len(steps) - 1]
	for s in steps {
		if s * tl.px_per_sec >= f64(dp(a, EDITOR_TICK_MIN)) {
			step = s
			break
		}
	}
	minor := step / 5 if step / 5 * tl.px_per_sec >= f64(dp(a, 10)) else step / 2
	visible := f64(ruler.width) / tl.px_per_sec
	layer_push(a, ruler)
	defer layer_pop(a)
	first := math.floor(tl.start_secs / minor)
	for k := first; k * minor <= tl.start_secs + visible; k += 1 {
		t := k * minor
		x := math.round(editor_x(tl, ruler, t))
		major := abs(t / step - math.round(t / step)) < 0.000_001
		h := dp(a, 6) if major else dp(a, 3)
		line_v(a, x, ruler.y + ruler.height - h, ruler.y + ruler.height, pal.faint)
		if !major {continue}
		label := editor_ruler_label(t, step)
		label_r := Rect{x + dp(a, 3), ruler.y, dp(a, EDITOR_TICK_MIN), ruler.height - dp(a, 4)}
		text(a, label_r, label, .Tiny, pal.muted)
	}
}

// A ruler label: m:ss, with tenths when the step is under a second.
@(private = "file")
editor_ruler_label :: proc(t: f64, step: f64) -> string {
	whole := int(math.floor(t + 0.000_001))
	if step >= 1 {return fmt.tprintf("%d:%02d", whole / 60, whole % 60)}
	tenths := int(math.round((t - f64(whole)) * 10)) % 10
	return fmt.tprintf("%d:%02d.%d", whole / 60, whole % 60, tenths)
}

// Where every part's block is drawn: laid end to end, with a dragged part following the pointer and the
// others opening a gap at its drop slot, and a part being trimmed at its pending length (its start trim
// keeps its end in place). Blocks move to new places with the reorder motion (D-069) while a reorder is
// dragged or settles, and at once otherwise. In the temp allocator.
@(private = "file")
editor_part_layout :: proc(a: ^App) -> []Editor_Box {
	m := &a.montage
	tl := &a.editor.timeline
	d := &tl.drag
	boxes := make([]Editor_Box, len(m.parts), context.temp_allocator)
	t: f64
	#partial switch d.kind {
	case .Part_Move:
		slot := 0
		for part, i in m.parts {
			if part.id == d.id {
				boxes[i] = {d.shown_at, d.out_len}
				continue
			}
			if slot == d.slot {t += d.out_len}
			boxes[i] = {t, montage.part_out_secs(part)}
			t += boxes[i].length
			slot += 1
		}
	case:
		for part, i in m.parts {
			at, length := t, montage.part_out_secs(part)
			if d.kind == .Part_Trim && part.id == d.id {
				speed := montage.part_speed(part)
				switch d.edge {
				case .Start:
					trimmed := f64(part.end_ms - d.pending_ms) / 1000 / speed
					at += length - trimmed
					length = trimmed
				case .End:
					length = f64(d.pending_ms - part.start_ms) / 1000 / speed
				}
			}
			boxes[i] = {at, length}
			t = at + length
		}
	}

	if len(tl.slots) > len(m.parts) {
		stale := make([dynamic]u64, context.temp_allocator)
		for id in tl.slots {
			if _, ok := montage.find_part(m^, id); !ok {append(&stale, id)}
		}
		for id in stale {delete_key(&tl.slots, id)}
	}
	animate := d.kind == .Part_Move || tl.settling
	moving := false
	for part, i in m.parts {
		target := f32(boxes[i].at)
		slot, found := &tl.slots[part.id]
		if !found || !animate || (d.kind == .Part_Move && part.id == d.id) {
			tl.slots[part.id] = {from = target, value = target, target = target}
			continue
		}
		ui.motion_target(slot, target, ui.REORDER_DURATION, .Decelerate, a.ui.animations)
		_ = ui.motion_update(slot, a.ui.frame)
		if ui.motion_active(slot^) {
			moving = true
			boxes[i].at = f64(slot.value)
		}
	}
	if moving {
		a.ui.animating = true
	} else if d.kind != .Part_Move {
		tl.settling = false
	}
	return boxes
}

// The rect of a block from output time `at` for `length` in `lane`, at least 2 pixels wide.
@(private = "file")
editor_block :: proc(a: ^App, lane: Rect, at, length: f64) -> Rect {
	tl := &a.editor.timeline
	x0 := math.round(editor_x(tl, lane, at))
	x1 := math.round(editor_x(tl, lane, at + length))
	return {x0, lane.y, max(x1 - x0, 2), lane.height}
}

// A block's hit rect: the block, widened to EDITOR_BLOCK_HIT_MIN_W when narrower.
@(private = "file")
editor_hit :: proc(a: ^App, block: Rect) -> Rect {
	hit := block
	min_w := dp(a, EDITOR_BLOCK_HIT_MIN_W)
	if hit.width < min_w {
		hit.x -= (min_w - hit.width) / 2
		hit.width = min_w
	}
	return hit
}

// Whether `block` reaches into the lane's visible span.
@(private = "file")
editor_visible :: proc(block, lane: Rect) -> bool {
	return block.x + block.width >= lane.x && block.x <= lane.x + lane.width
}

// The Clips lane: one block per part with its label, speed tag, muted mark, pruned flag and event markers.
// A press on a block selects it and may start a reorder; its edges trim it; a right click opens its menu and
// a double click brings the playhead to it. The selected block is outlined in the accent, a dragged one
// lifted above the rest.
@(private = "file")
editor_clips_lane :: proc(a: ^App, lane: Rect, boxes: []Editor_Box) {
	e := &a.editor
	tl := &e.timeline
	pal := palette(a)
	fill(a, lane, GLASS_TRACK, ui.RADIUS_CONTROL * a.scale)
	segments := services_segments(a)
	radius := ui.RADIUS_CONTROL * a.scale
	selected: Rect
	has_selected := false
	lifted := -1
	for part, i in a.montage.parts {
		block := editor_block(a, lane, boxes[i].at, boxes[i].length)
		if tl.drag.kind == .Part_Move && part.id == tl.drag.id {
			lifted = i
			continue
		}
		if !editor_visible(block, lane) {continue}
		editor_part_input(a, part, i, block, boxes[i])
		editor_part_block_draw(a, part, block, montage.part_covered(part, segments))
		editor_part_events(a, part, i, block, lane, boxes[i])
		if part.id == e.selected {selected, has_selected = block, true}
	}
	if lifted >= 0 {
		part := a.montage.parts[lifted]
		block := editor_block(a, lane, boxes[lifted].at, boxes[lifted].length)
		editor_part_input(a, part, lifted, block, boxes[lifted])
		glow(a, block, {0, 0, 0, 0.45}, radius, dp(a, 8))
		editor_part_block_draw(a, part, block, montage.part_covered(part, segments))
		editor_part_events(a, part, lifted, block, lane, boxes[lifted])
		if part.id == e.selected {selected, has_selected = block, true}
	}
	if has_selected {stroke(a, selected, pal.accent, radius, max(1, dp(a, 2)))}
}

// The presses on part `index`'s block or its clip audio bar: the body selects the part and may start a
// reorder, the edges start a trim, a right click opens the part's menu and a double click seeks to it.
@(private = "file")
editor_part_input :: proc(a: ^App, part: montage.Part, index: int, block: Rect, box: Editor_Box, row := 0) {
	tl := &a.editor.timeline
	hit := editor_hit(a, block)
	id := id_of("editor.block", int(part.id) * 2 + row)
	it := interact(a, id, hit)
	if tl.drag.kind == .None {
		tooltip_set(a, id, hit, fmt.tprintf("%s (%s · %s)", part.label, editor_speed_label(part.speed),
			editor_fmt_secs(montage.part_out_secs(part))))
	}
	if it.pressed {
		editor_select(a, part.id)
		tl.drag = editor_part_drag(a, .Part_Press, part, index, box)
	}
	if it.double_clicked {editor_seek(a, box.at, true)}
	if it.right_clicked {
		editor_select(a, part.id)
		editor_menu_open(a, it.pos, .Part, part.id)
	}
	if block.width < dp(a, 3 * EDITOR_EDGE_GRAB) {return}
	grab := dp(a, EDITOR_EDGE_GRAB)
	for edge in montage.Edge {
		x := block.x if edge == .Start else block.x + block.width - grab
		zone := Rect{x, block.y, grab, block.height}
		edge_it := interact(a, id_of("editor.part_edge", int(part.id) * 4 + row * 2 + int(edge)), zone,
			.Resize_Horizontal)
		if edge_it.pressed {
			editor_select(a, part.id)
			tl.drag = editor_part_drag(a, .Part_Trim, part, index, box)
			tl.drag.edge = edge
			tl.drag.pending_ms = part.start_ms if edge == .Start else part.end_ms
		}
	}
}

// A drag of part `index` as it was at the press.
@(private = "file")
editor_part_drag :: proc(
	a: ^App,
	kind: Editor_Drag_Kind,
	part: montage.Part,
	index: int,
	box: Editor_Box,
) -> Editor_Drag {
	tl := &a.editor.timeline
	press_secs := editor_secs_at(tl, tl.lanes, a.ui.pointer.x)
	return Editor_Drag {
		kind = kind,
		id = part.id,
		press = a.ui.pointer,
		press_secs = press_secs,
		index = index,
		out_start = montage.out_of_part(a.montage, index),
		out_len = montage.part_out_secs(part),
		start_ms = part.start_ms,
		end_ms = part.end_ms,
		shown_at = box.at,
		slot = index,
		playhead = a.editor.out_secs,
	}
}

// Draws a part's block: its body, a strip along the top in the accent for fast parts and in the info
// colour for slow ones, its label and speed tag, and its muted or pruned mark.
@(private = "file")
editor_part_block_draw :: proc(a: ^App, part: montage.Part, block: Rect, covered: bool) {
	pal := palette(a)
	radius := ui.RADIUS_CONTROL * a.scale
	body := block
	body.width = max(body.width - max(1, dp(a, 1)), 1)
	fill(a, body, pal.surface_raised if covered else pal.surface, radius)
	if !covered {stroke(a, body, pal.warning, radius)}
	strip := body
	strip.height = dp(a, 3)
	if part.speed > 1 {fill(a, strip, pal.accent)} else if part.speed < 1 {fill(a, strip, pal.info)}

	layer_push(a, body)
	defer layer_pop(a)
	content := rect_inset(body, dp(a, 6), dp(a, 5))
	top := cut_top(&content, dp(a, EDITOR_PART_LABEL_H))
	speed := editor_speed_label(part.speed)
	tag_w := text_width(a, speed, .Mono) + dp(a, 4)
	if content.width > tag_w + dp(a, 16) {
		text(a, cut_right(&top, tag_w), speed, .Mono, pal.accent if part.speed != 1 else pal.muted, .Right)
	}
	text(a, top, part.label, .Small, pal.text)
	bottom := cut_top(&content, dp(a, EDITOR_PART_STATUS_H))
	if !covered {
		text(a, bottom, "Footage pruned", .Tiny, pal.warning)
	} else if part.muted {
		glyph := cut_left(&bottom, min(bottom.height, dp(a, 14)))
		glyph_draw(a, .Mute, glyph, pal.muted)
		_ = cut_left(&bottom, dp(a, 4))
		text(a, bottom, "Muted", .Tiny, pal.muted)
	}
}

// A part's event markers along the bottom of its block (WORK-678): every event in the part's footage that
// the event filter shows, at its time on the timeline, as on the Buffer timeline, with a tick on the block's
// bottom edge for each kill. Markers whose pills would overlap merge into one showing the strongest with a
// `+N` count; all stay clear of the block's trim edges. Hovering a marker names its events; pressing it acts
// as pressing the block, and a click that did not drag puts the playhead on its first event.
@(private = "file")
editor_part_events :: proc(a: ^App, part: montage.Part, index: int, block, lane: Rect, box: Editor_Box) {
	tl := &a.editor.timeline
	shown := render.rect_intersect(block, lane)
	if shown.width <= 0 {return}
	start_ms, end_ms := part.start_ms, part.end_ms
	if tl.drag.kind == .Part_Trim && tl.drag.id == part.id {
		if tl.drag.edge == .Start {start_ms = tl.drag.pending_ms} else {end_ms = tl.drag.pending_ms}
	}
	// The store is sorted by time; start at the part's first event.
	all := a.event_store.events[:]
	first, past := 0, len(all)
	for first < past {
		mid := (first + past) / 2
		if all[mid].timestamp_ms < start_ms {first = mid + 1} else {past = mid}
	}
	speed := montage.part_speed(part)
	found := make([dynamic]int, 0, 16, context.temp_allocator)
	xs := make([dynamic]f32, 0, 16, context.temp_allocator)
	widths := make([dynamic]f32, 0, 16, context.temp_allocator)
	widest := dp(a, 19)
	for i in first ..< len(all) {
		e := all[i]
		if e.timestamp_ms > end_ms {break}
		if !events.filter_match(e.kind, a.buf.hidden_events) {continue}
		// Kept inside the block, whose edges are rounded to whole pixels; events off screen are left out.
		x := block.x + f32(f64(e.timestamp_ms - start_ms) / 1000 / speed * tl.px_per_sec)
		x = min(x, block.x + block.width)
		if x < lane.x || x > lane.x + lane.width {continue}
		width := timeline_marker_rect(a, x, 0, events.kind_tier(e.kind), events.kind_tag(e.kind)).width
		widest = max(widest, width)
		append(&found, i)
		append(&xs, x)
		append(&widths, width)
	}
	if len(found) == 0 {return}

	badge_w := timeline_badge_width(a)
	gap := dp(a, 2)
	pill := widest + badge_w + gap
	grab := dp(a, EDITOR_EDGE_GRAB)
	lo := max(block.x + grab, shown.x) + pill / 2
	hi := min(block.x + block.width - grab, shown.x + shown.width) - pill / 2
	span := TIMELINE_GROUP_SPAN * pill
	clusters := timeline.cluster_markers(xs[:], widths[:], gap, badge_w, span, lo, hi, context.temp_allocator)

	layer_push(a, block)
	defer layer_pop(a)
	bottom := block.y + block.height
	for i, k in found {
		kind := all[i].kind
		if kind not_in events.KILL_KINDS {continue}
		line_v(a, math.round(xs[k]), bottom - dp(a, 6), bottom, event_color(a, kind))
	}
	strip := rect_inset(block, 0, dp(a, 5))
	_ = cut_top(&strip, dp(a, EDITOR_PART_LABEL_H + EDITOR_PART_STATUS_H))
	centre_y := strip.y + strip.height / 2
	markers := make([]Timeline_Marker, len(clusters), context.temp_allocator)
	hovered := -1
	for c, k in clusters {
		members := found[c.first:][:c.count]
		lead := members[0]
		for i in members {
			if events.kind_tier(all[i].kind) > events.kind_tier(all[lead].kind) {lead = i}
		}
		kind := all[lead].kind
		marker := Timeline_Marker {
			kind = kind,
			tier = events.kind_tier(kind),
			tag  = events.kind_tag(kind),
			more = c.count - 1,
		}
		marker.rect = timeline_marker_rect(a, c.x, centre_y, marker.tier, marker.tag)
		if c.count > 1 {
			marker.rect.width += badge_w
			marker.rect.x = math.round(c.x - marker.rect.width / 2)
		}
		earliest := all[members[0]]
		id := id_of(fmt.tprintf("editor.event.%s", earliest.id), int(part.id))
		hit := interact(a, id, marker.rect, .Hand)
		if tl.drag.kind == .None {tooltip_set(a, id, marker.rect, editor_events_tip(all, members))}
		if hit.pressed {
			editor_select(a, part.id)
			tl.drag = editor_part_drag(a, .Part_Press, part, index, box)
		}
		moved := abs(hit.pos.x - hit.press_pos.x) + abs(hit.pos.y - hit.press_pos.y)
		if hit.clicked && moved < dp(a, EDITOR_DRAG_SLOP) {
			editor_seek(a, box.at + f64(earliest.timestamp_ms - start_ms) / 1000 / speed, true)
		}
		if hit.right_clicked {
			editor_select(a, part.id)
			editor_menu_open(a, hit.pos, .Part, part.id)
		}
		if hit.hovered {
			marker.hovered = true
			// A hovered single marker grows, and draws last, over its neighbours.
			if c.count == 1 {marker.rect = timeline_scale_rect(marker.rect, 1.25)}
			hovered = k
		}
		markers[k] = marker
	}
	for marker, k in markers {
		if k != hovered {timeline_draw_marker(a, marker)}
	}
	if hovered >= 0 {timeline_draw_marker(a, markers[hovered])}
}

// The tooltip of a marker for the events `members` (indices into `all`, oldest first): their labels and the
// clock time of the first. Frame scratch.
@(private = "file")
editor_events_tip :: proc(all: []events.Event, members: []int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i, k in members {
		if k > 0 {strings.write_string(&b, " · ")}
		strings.write_string(&b, all[i].label)
	}
	fmt.sbprintf(&b, " (%s)", timeline_clock_text(all[members[0]].timestamp_ms))
	return strings.to_string(b)
}

// The Clip Audio lane: each part's own audio as a bar under its block, with its waveform, its volume line
// and a mute toggle where the bar is wide enough. The bar acts for the part, as the block does.
@(private = "file")
editor_clip_audio_lane :: proc(a: ^App, lane: Rect, boxes: []Editor_Box) {
	e := &a.editor
	tl := &e.timeline
	pal := palette(a)
	m := &a.montage
	radius := ui.RADIUS_CONTROL * a.scale
	fill(a, lane, GLASS_TRACK, radius)
	for part, i in m.parts {
		bar := editor_block(a, lane, boxes[i].at, boxes[i].length)
		if !editor_visible(bar, lane) {continue}
		bar.width = max(bar.width - max(1, dp(a, 1)), 1)
		silent := part.muted || m.clip_muted
		lifted := tl.drag.kind == .Part_Move && part.id == tl.drag.id
		if lifted {glow(a, bar, {0, 0, 0, 0.45}, radius, dp(a, 8))}
		fill(a, bar, color_alpha(pal.text, 0.06 if silent else 0.1), radius)
		if part.id == e.selected {stroke(a, bar, color_alpha(pal.accent, 0.8), radius)}
		editor_part_input(a, part, i, bar, boxes[i], 1)

		// The waveform, scaled by the part's gain and the Clip Audio volume.
		gain := m.clip_volume * part.volume
		speed := montage.part_speed(part)
		shown := render.rect_intersect(bar, lane)
		from := boxes[i].at + f64(shown.x - bar.x) / tl.px_per_sec
		to := boxes[i].at + f64(shown.x + shown.width - bar.x) / tl.px_per_sec
		columns := editor_wave_columns(a, shown.width)
		if columns > 0 {
			// A start being trimmed shows the footage from where the pending edge is.
			start := f64(part.start_ms)
			if tl.drag.kind == .Part_Trim && tl.drag.id == part.id && tl.drag.edge == .Start {
				start = f64(tl.drag.pending_ms)
			}
			src0 := start + (from - boxes[i].at) * speed * 1000
			src1 := start + (to - boxes[i].at) * speed * 1000
			waveform_footage_columns(a, src0, src1, tl.wave[:columns])
			for &v in tl.wave[:columns] {if v > 0 {v *= f32(gain)}}
			color := color_alpha(pal.text, 0.25) if silent else color_alpha(pal.accent, 0.75)
			editor_wave_draw(a, rect_inset(shown, 0, dp(a, 3)), tl.wave[:columns], color)
		}
		editor_gain_line(a, bar, part.id, part.volume, 0, 0, .Part_Gain)

		button_size := min(bar.height - dp(a, 8), dp(a, 22))
		if bar.width < button_size + dp(a, 8) {continue}
		// At the bottom, clear of the volume line near the top.
		toggle := Rect{bar.x + dp(a, 3), bar.y + bar.height - dp(a, 3) - button_size, button_size, button_size}
		glyph: Glyph = .Mute if part.muted else .Volume
		tip := "Unmute" if part.muted else "Mute"
		if icon_button(a, id_of("editor.part_mute", int(part.id)), toggle, glyph, tip, selected = part.muted) {
			montage.set_muted(m, part.id, !part.muted)
			montage_changed(a)
		}
	}
}

// An audio track's lane: its clips, each with its name, waveform, fades and volume line. A press on a clip
// selects it and may start a move (to another track too); its edges trim it, the handles at its top corners
// set its fades, and a right click opens its menu.
@(private = "file")
editor_track_lane :: proc(a: ^App, lane: Rect, index: int) {
	e := &a.editor
	tl := &e.timeline
	pal := palette(a)
	track := a.montage.tracks[index]
	radius := ui.RADIUS_CONTROL * a.scale
	fill(a, lane, GLASS_TRACK, radius)
	tint := pal.info
	for c in track.clips {
		block := editor_block(a, lane, c.at_secs, c.length_secs)
		if !editor_visible(block, lane) {continue}
		block.width = max(block.width - max(1, dp(a, 1)), 1)
		hit := editor_hit(a, block)
		id := id_of("editor.audio", int(c.id))
		it := interact(a, id, hit)
		if tl.drag.kind == .None {
			tooltip_set(a, id, hit, fmt.tprintf("%s (%s)", c.source.filename, editor_fmt_secs(c.length_secs)))
		}
		if it.pressed {
			editor_select(a, c.id)
			tl.drag = editor_audio_drag(a, .Audio_Press, track.id, c)
		}
		if it.double_clicked {editor_seek(a, c.at_secs, true)}
		if it.right_clicked {
			editor_select(a, c.id)
			editor_menu_open(a, it.pos, .Audio, c.id)
		}
		selected := c.id == e.selected
		quiet := track.muted
		fill(a, block, color_alpha(tint, 0.12 if quiet else (0.3 if selected else 0.22)), radius)
		stroke(a, block, color_alpha(tint, 0.45), radius)

		// The waveform under the fade envelope, scaled by the clip's gain and the track's volume.
		shown := render.rect_intersect(block, lane)
		columns := editor_wave_columns(a, shown.width)
		if columns > 0 {
			from := c.at_secs + f64(shown.x - block.x) / tl.px_per_sec
			to := c.at_secs + f64(shown.x + shown.width - block.x) / tl.px_per_sec
			waveform_file_columns(a, c.source.path, c.in_secs + (from - c.at_secs), c.in_secs + (to - c.at_secs),
				tl.wave[:columns])
			step := (to - from) / f64(columns)
			for &v, k in tl.wave[:columns] {
				if v <= 0 {continue}
				t := from + (f64(k) + 0.5) * step
				v *= f32(c.volume * track.volume * montage.audio_fade_gain(c, t))
			}
			color := color_alpha(pal.text, 0.3) if quiet else color_alpha(tint, 0.9)
			editor_wave_draw(a, rect_inset(shown, 0, dp(a, 3)), tl.wave[:columns], color)
		}

		fade_in := f32(c.fade_in_secs * tl.px_per_sec)
		fade_out := f32(c.fade_out_secs * tl.px_per_sec)
		editor_gain_line(a, block, c.id, c.volume, fade_in, fade_out, .Audio_Gain)
		layer_push(a, block)
		name := rect_inset(block, dp(a, 6), dp(a, 3))
		name.height = dp(a, 16)
		text(a, name, c.source.filename, .Tiny, pal.text)
		layer_pop(a)
		if selected {stroke(a, block, pal.accent, radius, max(1, dp(a, 2)))}

		if block.width >= dp(a, 3 * EDITOR_EDGE_GRAB) {
			grab := dp(a, EDITOR_EDGE_GRAB)
			for edge in montage.Edge {
				x := block.x if edge == .Start else block.x + block.width - grab
				zone := Rect{x, block.y, grab, block.height}
				edge_it := interact(a, id_of("editor.audio_edge", int(c.id) * 2 + int(edge)), zone,
					.Resize_Horizontal)
				if edge_it.pressed {
					editor_select(a, c.id)
					tl.drag = editor_audio_drag(a, .Audio_Trim, track.id, c)
					tl.drag.edge = edge
				}
			}
		}
		editor_fade_handles(a, block, c, track.id, it.hovered || selected)
	}
}

// The fade handles at the top corners of an audio clip, inset by its fades: drawn while the clip is hovered
// or selected, or a fade is set, and dragged to set the fade.
@(private = "file")
editor_fade_handles :: proc(a: ^App, block: Rect, c: montage.Audio_Clip, track: u64, shown: bool) {
	tl := &a.editor.timeline
	pal := palette(a)
	size := dp(a, EDITOR_FADE_HANDLE)
	kinds := [2]Editor_Drag_Kind{.Fade_In, .Fade_Out}
	secs := [2]f64{c.fade_in_secs, c.fade_out_secs}
	for kind, i in kinds {
		x := block.x + f32(secs[i] * tl.px_per_sec)
		if kind == .Fade_Out {x = block.x + block.width - f32(secs[i] * tl.px_per_sec)}
		handle := Rect{math.round(x - size / 2), block.y + dp(a, 1), size, size}
		hit := rect_inset(handle, -dp(a, 2), -dp(a, 2))
		it := interact(a, id_of("editor.fade", int(c.id) * 2 + i), hit, .Resize_Horizontal)
		if it.pressed {
			editor_select(a, c.id)
			tl.drag = editor_audio_drag(a, kind, track, c)
		}
		active := tl.drag.kind == kind && tl.drag.id == c.id
		if !(shown || it.hovered || active) {continue}
		tip := "Fade in" if kind == .Fade_In else "Fade out"
		if tl.drag.kind == .None {tooltip_set(a, id_of("editor.fade", int(c.id) * 2 + i), hit, tip)}
		fill(a, handle, pal.text if it.hovered || active else color_alpha(pal.text, 0.8), ui.pill_radius(handle))
		stroke(a, handle, {0, 0, 0, 0.5}, ui.pill_radius(handle))
	}
}

// A drag of audio clip `c` on track `track` as it was at the press.
@(private = "file")
editor_audio_drag :: proc(a: ^App, kind: Editor_Drag_Kind, track: u64, c: montage.Audio_Clip) -> Editor_Drag {
	tl := &a.editor.timeline
	press_secs := editor_secs_at(tl, tl.lanes, a.ui.pointer.x)
	return Editor_Drag {
		kind = kind,
		id = c.id,
		press = a.ui.pointer,
		press_secs = press_secs,
		track = track,
		at = c.at_secs,
		end = montage.audio_clip_end(c),
		grab = press_secs - c.at_secs,
		fade_in = c.fade_in_secs,
		fade_out = c.fade_out_secs,
		playhead = a.editor.out_secs,
	}
}

// A clip's volume line across `block`, at the height editor_gain_share gives its gain; with fades it falls to
// the block's bottom corners over `fade_in` and `fade_out` pixels. Dragging the line up or down sets the
// gain, snapping to full gain.
@(private = "file")
editor_gain_line :: proc(
	a: ^App,
	block: Rect,
	id: u64,
	gain: f64,
	fade_in, fade_out: f32,
	kind: Editor_Drag_Kind,
) {
	tl := &a.editor.timeline
	pal := palette(a)
	if block.width < dp(a, 6) {return}
	y := math.round(block.y + block.height - f32(editor_gain_share(gain)) * block.height)
	y = clamp(y, block.y + 1, block.y + block.height - 1)
	x0 := block.x + min(fade_in, block.width)
	x1 := block.x + block.width - min(fade_out, block.width)
	reach := dp(a, 3)
	zone := Rect{x0 + reach, y - reach, max(0, x1 - x0 - 2 * reach), 2 * reach}
	line_id := id_of("editor.gain", int(id) * 2 + int(kind == .Audio_Gain))
	it := interact(a, line_id, zone, .Resize_Vertical)
	if it.pressed {
		editor_select(a, id)
		tl.drag = {kind = kind, id = id, press = a.ui.pointer, lane = block, gain = gain}
	}
	active := tl.drag.kind == kind && tl.drag.id == id
	if tl.drag.kind == .None {
		tooltip_set(a, line_id, zone, fmt.tprintf("Volume %d%%", int(math.round(gain * 100))))
	}
	color := pal.text if it.hovered || active else color_alpha(pal.text, 0.55)
	width := max(1, dp(a, 2) if it.hovered || active else dp(a, 1))
	bottom := block.y + block.height - 1
	if fade_in > 0 {_ = render.push_segment(&a.list, {block.x, bottom}, {x0, y}, width, color)}
	if x1 > x0 {_ = render.push_segment(&a.list, {x0, y}, {x1, y}, width, color)}
	if fade_out > 0 {_ = render.push_segment(&a.list, {x1, y}, {block.x + block.width, bottom}, width, color)}
}

// Where gain `gain` sits on a clip's height, 0 at the bottom to 1 at the top: silence at the bottom, then
// decibels from EDITOR_GAIN_FLOOR_DB to EDITOR_GAIN_TOP_DB.
@(private = "file")
editor_gain_share :: proc(gain: f64) -> f64 {
	if !(gain > 0) {return 0}
	db := 20 * math.log10(gain)
	return clamp((db - EDITOR_GAIN_FLOOR_DB) / (EDITOR_GAIN_TOP_DB - EDITOR_GAIN_FLOOR_DB), 0, 1)
}

// The gain at `share` of a clip's height; the inverse of editor_gain_share, silence at the bottom.
@(private = "file")
editor_gain_at :: proc(share: f64) -> f64 {
	if share <= 0 {return 0}
	db := EDITOR_GAIN_FLOOR_DB + clamp(share, 0, 1) * (EDITOR_GAIN_TOP_DB - EDITOR_GAIN_FLOOR_DB)
	return math.pow(10, db / 20)
}

// The Add row's lane: empty, it is where a clip or a library item dragged below the last track lands on a
// new track.
@(private = "file")
editor_add_lane :: proc(a: ^App, lane: Rect) {
	pal := palette(a)
	stroke(a, lane, color_alpha(pal.text, 0.08), ui.RADIUS_CONTROL * a.scale)
}

// How many waveform columns `width` pixels hold.
@(private = "file")
editor_wave_columns :: proc(a: ^App, width: f32) -> int {
	if width <= 0 {return 0}
	column := max(1, dp(a, EDITOR_WAVE_COLUMN))
	return clamp(int(math.ceil(width / column)), 0, EDITOR_WAVE_MAX)
}

// Draws column peaks (0..1, negative = not analysed yet) as bars centred in `r`, each as tall as the square
// root of its peak so quiet audio stays visible, at most the full height.
@(private = "file")
editor_wave_draw :: proc(a: ^App, r: Rect, peaks: []f32, color: [4]f32) {
	if len(peaks) == 0 {return}
	column := r.width / f32(len(peaks))
	middle := r.y + r.height / 2
	for v, i in peaks {
		if v <= 0 {continue}
		h := max(1, min(1, math.sqrt(v)) * r.height)
		x := math.round(r.x + f32(i) * column)
		w := max(1, math.round(r.x + f32(i + 1) * column) - x)
		fill(a, {x, math.round(middle - h / 2), w, max(1, math.round(h))}, color)
	}
}

// A track's header: the Clips track's name and part count; the Clip Audio row's and each audio track's
// mute toggle, name, volume slider and level; a track's delete button while the header is hovered, its menu
// on a right click and its rename on a double click on the name; the Add row's button. True when a track
// was added or deleted.
@(private = "file")
editor_head_draw :: proc(a: ^App, row: Editor_Row) -> bool {
	tl := &a.editor.timeline
	pal := palette(a)
	m := &a.montage
	gap := dp(a, 6)
	if row.kind == .Clips {
		text(a, row.head, "Clips", .Strong, pal.text)
		text(a, row.head, fmt.tprintf("%d", len(m.parts)), .Mono, pal.muted, .Right)
		return false
	}
	if row.kind == .Add {
		label :: "Audio Track"
		r := row.head
		r.width = button_width(a, label, .Plus, .Ghost)
		if button(a, id_of("editor.track_add"), r, label, .Ghost, .Plus, tooltip = "Add an audio track") {
			montage.add_track(m)
			montage_changed(a)
			return true
		}
		return false
	}

	head := row.head
	head_it := interact(a, id_of("editor.head", int(row.kind) * 1000 + row.track), head)
	control := dp(a, 24)
	inner := head
	inner.y += (head.height - control) / 2
	inner.height = control
	muted := m.clip_muted
	name := "Clip Audio"
	volume, max_volume := m.clip_volume, montage.CLIP_VOLUME_MAX
	track_id: u64
	if row.kind == .Track {
		track := m.tracks[row.track]
		muted, name, volume, max_volume, track_id = track.muted, track.name, track.volume, montage.TRACK_VOLUME_MAX,
			track.id
		if head_it.right_clicked {editor_menu_open(a, head_it.pos, .Track, track.id)}
	}

	glyph: Glyph = .Mute if muted else .Volume
	tip := "Unmute track" if muted else "Mute track"
	mute_id := id_of("editor.track_mute", int(row.kind) * 1000 + row.track)
	if icon_button(a, mute_id, cut_left(&inner, control), glyph, tip, selected = muted) {
		if row.kind == .Track {
			montage.set_track_muted(m, track_id, !muted)
		} else {
			montage.set_clip_muted(m, !muted)
		}
		montage_changed(a)
	}
	_ = cut_left(&inner, dp(a, 4))
	if row.kind == .Track && a.ui.pointer_inside && rect_contains(head, a.ui.pointer) {
		if icon_button(a, id_of("editor.track_remove", int(track_id)), cut_right(&inner, control), .Close,
			   "Delete track") {
			editor_track_delete(a, track_id)
			return true
		}
	} else {
		_ = cut_right(&inner, control)
	}
	pct_w := text_width(a, "150%", .Mono) + dp(a, 2)
	text(a, cut_right(&inner, pct_w), editor_percent(volume), .Mono, pal.muted, .Right)
	_ = cut_right(&inner, gap)
	name_w := min(text_width(a, "Clip Audio", .Small) + gap, inner.width - dp(a, EDITOR_SLIDER_MIN_W))
	name_r := cut_left(&inner, max(name_w, 0))
	if row.kind == .Track && tl.rename == track_id {
		field_r := Rect{name_r.x, name_r.y, name_r.width + inner.width, name_r.height}
		field_id := id_of("editor.track_name")
		_, submitted := text_field(a, field_id, field_r, &tl.rename_field, "Track name")
		if submitted || a.ui.focus != field_id {
			typed := strings.trim_space(field_text(&tl.rename_field))
			if typed != "" && typed != m.tracks[row.track].name {
				montage.set_track_name(m, track_id, typed)
				montage_changed(a)
			}
			tl.rename = 0
			if a.ui.focus == field_id {focus_clear(a)}
		}
		return false
	}
	name_id := id_of("editor.track_label", int(row.kind) * 1000 + row.track)
	name_it := interact(a, name_id, name_r)
	text(a, name_r, name, .Small, pal.muted if muted else pal.text)
	if row.kind == .Track {
		if name_it.right_clicked {editor_menu_open(a, name_it.pos, .Track, track_id)}
		tooltip_set(a, name_id, name_r, "Double-click to rename")
		if name_it.double_clicked {
			tl.rename = track_id
			field_set(&tl.rename_field, name)
			a.ui.focus = id_of("editor.track_name")
		}
	}
	slider_r := inner
	slider_r.width = max(slider_r.width, dp(a, EDITOR_SLIDER_MIN_W))
	slider_id := id_of("editor.track_volume", int(row.kind) * 1000 + row.track)
	if slider(a, slider_id, slider_r, &volume, 0, max_volume, EDITOR_VOLUME_STEP) {
		if row.kind == .Track {
			montage.set_track_volume(m, track_id, volume)
		} else {
			montage.set_clip_volume(m, volume)
		}
		montage_changed(a)
	}
	return false
}

// Deletes an audio track and its clips.
editor_track_delete :: proc(a: ^App, id: u64) {
	if !montage.remove_track(&a.montage, id) {return}
	editor_selection_fix(a)
	montage_changed(a)
}

// A gain as a whole percentage: "85%".
editor_percent :: proc(volume: f64) -> string {
	return fmt.tprintf("%d%%", int(math.round(volume * 100)))
}

// Starts moving the playhead with the pointer from output time `t`.
@(private = "file")
editor_scrub_start :: proc(a: ^App, t: f64) {
	tl := &a.editor.timeline
	tl.drag = {kind = .Scrub, press = a.ui.pointer}
	editor_seek(a, clamp(t, 0, montage.total_out_secs(a.montage)), true)
}

// The horizontal scrollbar under the lanes: a thumb as wide as the visible share of the content, dragged
// or jumped to by a press on the bar, with the playhead's place marked.
@(private = "file")
editor_scrollbar :: proc(a: ^App, bar: Rect, modal: bool) {
	tl := &a.editor.timeline
	pal := palette(a)
	visible := f64(bar.width) / tl.px_per_sec
	extent := editor_content_secs(a) + visible * EDITOR_TAIL_SHARE
	if tl.fit || visible >= extent {return}
	thumb_w := max(bar.width * f32(visible / extent), dp(a, 16))
	room := bar.width - thumb_w
	thumb_x := bar.x + room * f32(tl.start_secs / max(extent - visible, 0.000_001))
	thumb := Rect{thumb_x, bar.y + dp(a, 1), thumb_w, bar.height - dp(a, 2)}
	bar_hit := interact(a, id_of("editor.scrollbar"), bar)
	thumb_hit := interact(a, id_of("editor.thumb"), thumb)
	if !modal && tl.drag.kind == .None {
		if thumb_hit.pressed {
			tl.drag = {kind = .Thumb, thumb_grab = thumb_hit.pos.x - thumb.x}
		} else if bar_hit.pressed {
			tl.drag = {kind = .Thumb, thumb_grab = thumb_w / 2}
		}
	}
	if tl.drag.kind == .Thumb && room > 0 {
		frac := clamp((a.ui.pointer.x - tl.drag.thumb_grab - bar.x) / room, 0, 1)
		tl.start_secs = f64(frac) * (extent - visible)
		tl.detached = true
		thumb.x = bar.x + room * frac
	}
	color := pal.muted if tl.drag.kind == .Thumb || thumb_hit.hovered else pal.faint
	fill(a, thumb, color, ui.pill_radius(thumb))
	x := math.round(bar.x + f32(clamp(a.editor.out_secs / extent, 0, 1)) * (bar.width - dp(a, 2)))
	accent_bar(a, {x, bar.y, dp(a, 2), bar.height}, pal.accent, dp(a, 1))
}

// Snaps output time `t` to the nearest snap point within EDITOR_SNAP pixels, unless Alt is held: the
// montage's start and end, the playhead, the first `part_bounds` boundaries of the Clips track and the
// edges of every audio clip but `exclude`.
@(private = "file")
editor_snap :: proc(a: ^App, t: f64, exclude: u64, part_bounds: int) -> (snapped: f64, ok: bool) {
	tl := &a.editor.timeline
	if .Alt in a.ui.modifiers || tl.px_per_sec <= 0 {return t, false}
	reach := f64(dp(a, EDITOR_SNAP)) / tl.px_per_sec
	best, best_d := t, reach
	try :: proc(best: ^f64, best_d: ^f64, t, point: f64) {
		if d := abs(point - t); d < best_d^ {best^, best_d^ = point, d}
	}
	try(&best, &best_d, t, 0)
	try(&best, &best_d, t, montage.total_out_secs(a.montage))
	// While a drag is under way, the playhead as it began: a trim moves the playhead along with its edge.
	playhead := tl.drag.playhead if tl.drag.kind != .None else a.editor.out_secs
	try(&best, &best_d, t, playhead)
	at: f64
	for part, i in a.montage.parts {
		if i >= part_bounds {break}
		try(&best, &best_d, t, at)
		at += montage.part_out_secs(part)
	}
	if part_bounds > len(a.montage.parts) {try(&best, &best_d, t, at)}
	for track in a.montage.tracks {
		for c in track.clips {
			if c.id == exclude {continue}
			try(&best, &best_d, t, c.at_secs)
			try(&best, &best_d, t, montage.audio_clip_end(c))
		}
	}
	return best, best != t || best_d < reach
}

// Snaps a span `length` long starting at `at` by whichever of its ends lies nearer a snap point.
@(private = "file")
editor_snap_span :: proc(a: ^App, at, length: f64, exclude: u64) -> (start: f64, snap_at: f64, ok: bool) {
	bounds := len(a.montage.parts) + 1
	s0, ok0 := editor_snap(a, at, exclude, bounds)
	s1, ok1 := editor_snap(a, at + length, exclude, bounds)
	switch {
	case ok0 && (!ok1 || abs(s0 - at) <= abs(s1 - at - length)):
		return s0, s0, true
	case ok1:
		return s1 - length, s1, true
	}
	return at, 0, false
}

// Advances the drag under way with the pointer, and finishes it when the left button is up: a part move
// drops into its slot, a part trim applies its pending edge, a new track is made for a clip dropped below
// the last one, and a library item becomes a clip where it is dropped.
@(private = "file")
editor_drag_update :: proc(a: ^App, rows: []Editor_Row, area: Rect) {
	e := &a.editor
	tl := &e.timeline
	d := &tl.drag
	if d.kind == .None {return}
	m := &a.montage
	pointer := a.ui.pointer
	held := .Left in a.ui.mouse_down
	d.snapped = false
	editor_edge_scroll(a, area, held)
	t := editor_secs_at(tl, area, pointer.x)
	travelled := abs(pointer.x - d.press.x) + abs(pointer.y - d.press.y)

	switch d.kind {
	case .None:
	case .Thumb:
		if !held {d^ = {}}
	case .Scrub:
		at := clamp(t, 0, montage.total_out_secs(m^))
		if !held {
			e.player.scrubbing = false
			editor_seek(a, at, true)
			d^ = {}
			return
		}
		if travelled > 0 {
			e.player.scrubbing = true
			editor_seek(a, at, false)
		}
	case .Part_Press, .Audio_Press:
		if !held {
			d^ = {}
			return
		}
		if travelled < dp(a, EDITOR_DRAG_SLOP) {return}
		if d.kind == .Part_Press {
			d.kind = .Part_Move
			d.grab = d.press_secs - d.out_start
		} else {
			d.kind = .Audio_Move
		}
		editor_drag_update(a, rows, area)
	case .Part_Move:
		d.shown_at = t - d.grab
		middle := d.shown_at + d.out_len / 2
		slot, at := 0, 0.0
		for part in m.parts {
			if part.id == d.id {continue}
			length := montage.part_out_secs(part)
			if at + length / 2 < middle {slot += 1}
			at += length
		}
		d.slot = slot
		if held {return}
		if slot_motion, ok := &tl.slots[d.id]; ok {
			shown := f32(d.shown_at)
			slot_motion^ = {from = shown, value = shown, target = shown}
		}
		tl.settling = true
		if montage.move_part_to(m, d.id, d.slot) {
			editor_select(a, d.id)
			montage_changed(a)
		}
		d^ = {}
	case .Part_Trim:
		editor_part_trim_update(a, t, held)
	case .Part_Gain, .Audio_Gain:
		// The line moves with the pointer from where it was grabbed, so a click leaves the gain as it is.
		if travelled == 0 {
			if !held {d^ = {}}
			return
		}
		lane := d.lane
		grabbed := lane.y + lane.height - f32(editor_gain_share(d.gain)) * lane.height
		y := grabbed + (pointer.y - d.press.y)
		gain := editor_gain_at(f64((lane.y + lane.height - y) / lane.height))
		full := lane.y + lane.height - f32(editor_gain_share(1)) * lane.height
		if abs(y - full) < dp(a, EDITOR_SNAP) / 2 && .Alt not_in a.ui.modifiers {gain = 1}
		gain = math.round(gain * 100) / 100
		if d.kind == .Part_Gain {
			if index, ok := montage.find_part(m^, d.id); ok && m.parts[index].volume != gain {
				montage.set_part_volume(m, d.id, gain)
				montage_changed(a)
			}
		} else if ti, ci, ok := montage.find_audio_clip(m^, d.id); ok && m.tracks[ti].clips[ci].volume != gain {
			montage.set_audio_clip_volume(m, d.id, gain)
			montage_changed(a)
		}
		if !held {d^ = {}}
	case .Audio_Move:
		editor_audio_move_update(a, rows, t, held)
	case .Audio_Trim:
		edge_at := d.at if d.edge == .Start else d.end
		want := edge_at + (t - d.press_secs)
		if s, ok := editor_snap(a, want, d.id, len(m.parts) + 1); ok {
			want, d.snapped, d.snap_secs = s, true, s
		}
		editor_audio_edit(a, d.id, proc(m: ^montage.Montage, id: u64, edge: montage.Edge, value: f64) {
			montage.trim_audio_clip(m, id, edge, value)
		}, d.edge, want)
		if !held {d^ = {}}
	case .Fade_In, .Fade_Out:
		ti, ci, ok := montage.find_audio_clip(m^, d.id)
		if !ok {
			d^ = {}
			return
		}
		c := m.tracks[ti].clips[ci]
		// The other fade stays as it was pressed, however far this one goes on the way.
		fade_in, fade_out := d.fade_in, d.fade_out
		if d.kind == .Fade_In {
			fade_in = clamp(t - c.at_secs, 0, c.length_secs)
		} else {
			fade_out = clamp(montage.audio_clip_end(c) - t, 0, c.length_secs)
		}
		if fade_in != c.fade_in_secs || fade_out != c.fade_out_secs {
			montage.set_audio_fades(m, d.id, fade_in, fade_out)
			montage_changed(a)
		}
		if !held {d^ = {}}
	case .Library:
		editor_library_drop_update(a, rows, area, t, held)
	}
}

// Scrolls the view while a drag that edits holds the pointer near the lanes' left or right edge.
@(private = "file")
editor_edge_scroll :: proc(a: ^App, area: Rect, held: bool) {
	tl := &a.editor.timeline
	#partial switch tl.drag.kind {
	case .None, .Thumb, .Part_Press, .Audio_Press, .Part_Gain, .Audio_Gain:
		return
	}
	if !held || tl.fit {return}
	zone := dp(a, EDITOR_EDGE_SCROLL_ZONE)
	x := a.ui.pointer.x
	dir: f64
	if x < area.x + zone {dir = -1} else if x > area.x + area.width - zone {dir = 1}
	if dir == 0 {return}
	visible := f64(area.width) / tl.px_per_sec
	before := tl.start_secs
	tl.start_secs += dir * visible * EDITOR_EDGE_SCROLL
	tl.fit, tl.detached = false, true
	editor_view_clamp(a, area.width)
	if tl.start_secs != before {a.ui.animating = true}
}

// A part trim follows the pointer with its pending edge, snapped and kept inside the footage and
// MIN_PART_MS; the preview shows the frame at the edge, within what the part's player holds. On release the
// trim applies and the playhead lands on the new edge.
@(private = "file")
editor_part_trim_update :: proc(a: ^App, t: f64, held: bool) {
	e := &a.editor
	d := &e.timeline.drag
	m := &a.montage
	index, ok := montage.find_part(m^, d.id)
	if !ok {
		e.player.scrubbing = false
		d^ = {}
		return
	}
	part := m.parts[index]
	speed := montage.part_speed(part)
	lo_ms, hi_ms := editor_footage_limits(a, part)
	edge_ms := d.start_ms if d.edge == .Start else d.end_ms
	want := f64(edge_ms) + (t - d.press_secs) * speed * 1000
	visual := d.out_start + (want - f64(d.start_ms)) / speed / 1000
	if s, snapped := editor_snap(a, visual, d.id, index + 1); snapped {
		want = f64(d.start_ms) + (s - d.out_start) * speed * 1000
		d.snapped, d.snap_secs = true, s
	}
	switch d.edge {
	case .Start:
		d.pending_ms = clamp(i64(math.round(want)), lo_ms, d.end_ms - montage.MIN_PART_MS)
	case .End:
		d.pending_ms = clamp(i64(math.round(want)), d.start_ms + montage.MIN_PART_MS, hi_ms)
	}
	if held {
		shown := clamp(f64(d.pending_ms - d.start_ms) / 1000 / speed, 0, max(d.out_len - EDITOR_FRAME_SECS, 0))
		e.player.scrubbing = true
		editor_seek(a, d.out_start + shown, false)
		return
	}
	current := part.start_ms if d.edge == .Start else part.end_ms
	montage.trim(m, d.id, d.edge, d.pending_ms - current, lo_ms, hi_ms)
	if m.parts[index].start_ms != part.start_ms || m.parts[index].end_ms != part.end_ms {montage_changed(a)}
	e.player.scrubbing = false
	start := montage.out_of_part(m^, index)
	land := start
	if d.edge == .End {land = max(start, start + montage.part_out_secs(m.parts[index]) - EDITOR_FRAME_SECS)}
	editor_seek(a, land, true)
	d^ = {}
}

// The footage a part may be trimmed across: from the buffer's first segment to its last, and never less
// than the part already covers.
editor_footage_limits :: proc(a: ^App, part: montage.Part) -> (lo_ms, hi_ms: i64) {
	segments := services_segments(a)
	lo_ms, hi_ms = part.start_ms, part.end_ms
	if len(segments) > 0 {
		lo_ms = min(lo_ms, segments[0].start_ms)
		hi_ms = max(hi_ms, segments[len(segments) - 1].end_ms)
	}
	return
}

// Calls `edit` on the audio clip with id `id` and reports the montage changed when the clip did.
@(private = "file")
editor_audio_edit :: proc(
	a: ^App,
	id: u64,
	edit: proc(m: ^montage.Montage, id: u64, edge: montage.Edge, value: f64),
	edge: montage.Edge,
	value: f64,
) {
	ti, ci, ok := montage.find_audio_clip(a.montage, id)
	if !ok {return}
	before := a.montage.tracks[ti].clips[ci]
	edit(&a.montage, id, edge, value)
	ti, ci, ok = montage.find_audio_clip(a.montage, id)
	if ok && a.montage.tracks[ti].clips[ci] != before {montage_changed(a)}
}

// An audio clip move follows the pointer, snapped by either end: onto the track under the pointer (the
// clip finds the nearest free place there), or, below the last track, back to where it started while a
// ghost shows where a new track would take it. On release over the Add row a new track takes it.
@(private = "file")
editor_audio_move_update :: proc(a: ^App, rows: []Editor_Row, t: f64, held: bool) {
	e := &a.editor
	d := &e.timeline.drag
	m := &a.montage
	ti, ci, ok := montage.find_audio_clip(m^, d.id)
	if !ok {
		d^ = {}
		return
	}
	c := m.tracks[ti].clips[ci]
	want := t - d.grab
	if start, line, snapped := editor_snap_span(a, want, c.length_secs, d.id); snapped {
		want, d.snapped, d.snap_secs = start, true, line
	}
	want = max(want, 0)
	target := ti
	d.new_track = false
	if row := editor_row_at(rows, a.ui.pointer.y); row >= 0 {
		#partial switch rows[row].kind {
		case .Track:
			target = rows[row].track
		case .Add:
			d.new_track = true
		}
	}
	if d.new_track {
		d.drop_at = want
		if m.tracks[ti].id != d.track || c.at_secs != d.at {
			if orig, found := montage.find_track(m^, d.track); found {
				if montage.move_audio_clip(m, d.id, m.tracks[orig].id, d.at) {montage_changed(a)}
			}
		}
	} else if montage.move_audio_clip(m, d.id, m.tracks[target].id, want) {
		montage_changed(a)
	}
	if held {return}
	if d.new_track {
		track := montage.add_track(m)
		_ = montage.move_audio_clip(m, d.id, track, d.drop_at)
		montage_changed(a)
	}
	d^ = {}
}

// Starts dragging audio library item `item` toward the timeline.
editor_library_drag_start :: proc(a: ^App, item: int) {
	tl := &a.editor.timeline
	if tl.drag.kind != .None {return}
	tl.drag = {kind = .Library, item = item, press = a.ui.pointer, drop_row = -1}
	tl.drag.playhead = a.editor.out_secs
}

// A library drag aims at the row and time under the pointer, its start snapped; released over the lanes,
// the item becomes a clip there: on the audio track under the pointer, on a new track below the last one,
// or on the first track with room when dropped on the Clips rows.
@(private = "file")
editor_library_drop_update :: proc(a: ^App, rows: []Editor_Row, area: Rect, t: f64, held: bool) {
	d := &a.editor.timeline.drag
	if d.item < 0 || d.item >= len(library_items(a)) {
		d^ = {}
		return
	}
	item := library_items(a)[d.item]
	over := rect_contains(Rect{area.x, rows[0].lane.y, area.width, area.y + area.height - rows[0].lane.y},
		a.ui.pointer)
	d.drop_row = editor_row_at(rows, a.ui.pointer.y) if over else -1
	at := max(t, 0)
	if s, ok := editor_snap(a, at, 0, len(a.montage.parts) + 1); ok {
		at, d.snapped, d.snap_secs = s, true, s
	}
	d.drop_at = at
	if held {return}
	row := d.drop_row
	d^ = {}
	if row < 0 {return}
	source := montage.Audio_Source{path = item.path, filename = item.filename, serve_name = item.serve_name}
	file_secs, _ := waveform_file_secs(a, item.path)
	length := editor_audio_length(a, at, file_secs)
	id: u64
	#partial switch rows[row].kind {
	case .Track:
		track := a.montage.tracks[rows[row].track].id
		id = montage.add_audio_clip(&a.montage, track, source, at, 0, length, file_secs)
	case .Add:
		track := montage.add_track(&a.montage)
		id = montage.add_audio_clip(&a.montage, track, source, at, 0, length, file_secs)
	case:
		id = montage.place_audio_clip(&a.montage, source, at, length, file_secs)
	}
	if id == 0 {return}
	editor_select(a, id)
	montage_changed(a)
}

// How long a new clip of an audio file starting at `at` plays: to the montage's end (or 10 s past it),
// never longer than the file when its length is known.
editor_audio_length :: proc(a: ^App, at: f64, file_secs: f64) -> f64 {
	rest := montage.total_out_secs(a.montage) - at
	length := rest if rest >= 1 else 10
	if file_secs > 0 {length = min(length, file_secs)}
	return length
}

// What a drag draws over the lanes: the snap line, a ghost where a library item or a clip bound for a new
// track would land, and a gain drag's level.
@(private = "file")
editor_drag_overlay :: proc(a: ^App, rows: []Editor_Row, area: Rect) {
	tl := &a.editor.timeline
	d := &tl.drag
	pal := palette(a)
	radius := ui.RADIUS_CONTROL * a.scale
	ghost: Rect
	ghost_label: string
	switch {
	case d.kind == .Audio_Move && d.new_track:
		if ti, ci, ok := montage.find_audio_clip(a.montage, d.id); ok {
			c := a.montage.tracks[ti].clips[ci]
			ghost = editor_block(a, rows[len(rows) - 1].lane, d.drop_at, c.length_secs)
			ghost_label = c.source.filename
		}
	case d.kind == .Library && d.drop_row >= 0 && d.item < len(library_items(a)):
		item := library_items(a)[d.item]
		file_secs, _ := waveform_file_secs(a, item.path)
		row := rows[d.drop_row]
		lane := row.lane
		length := editor_audio_length(a, d.drop_at, file_secs)
		if row.kind == .Clips || row.kind == .Clip_Audio {
			// Dropped there, it goes on the first track with room, or a new one.
			lane = rows[len(rows) - 1].lane
			for track, i in a.montage.tracks {
				if montage.audio_fits(track, 0, d.drop_at, length) {
					lane = rows[i + 2].lane
					break
				}
			}
		}
		ghost = editor_block(a, lane, d.drop_at, length)
		ghost_label = item.filename
	}
	if ghost.width > 0 {
		fill(a, ghost, color_alpha(pal.info, 0.25), radius)
		stroke(a, ghost, pal.info, radius)
		layer_push(a, ghost)
		text(a, rect_inset(ghost, dp(a, 6), 0), ghost_label, .Tiny, pal.text)
		layer_pop(a)
	}
	if d.snapped {
		x := math.round(editor_x(tl, area, d.snap_secs))
		line_v(a, x, area.y, area.y + area.height, pal.accent, max(1, dp(a, 1)))
	}
	if d.kind == .Part_Gain || d.kind == .Audio_Gain {
		gain := 1.0
		if index, ok := montage.find_part(a.montage, d.id); ok && d.kind == .Part_Gain {
			gain = a.montage.parts[index].volume
		} else if ti, ci, found := montage.find_audio_clip(a.montage, d.id); found {
			gain = a.montage.tracks[ti].clips[ci].volume
		}
		label := editor_percent(gain)
		w := text_width(a, label, .Mono) + dp(a, 12)
		tag := Rect{a.ui.pointer.x + dp(a, 10), a.ui.pointer.y - dp(a, 22), w, dp(a, 18)}
		fill(a, tag, {0, 0, 0, 0.7}, ui.pill_radius(tag))
		text(a, tag, label, .Mono, pal.text, .Center)
	}
}
