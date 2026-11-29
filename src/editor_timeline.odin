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
// How far apart labelled ruler ticks are at least, and the minor ticks between them, in DIPs.
EDITOR_TICK_MIN :: 72
EDITOR_TICK_MINOR_MIN :: 10
// The width of one waveform column in DIPs, and the most columns one clip draws.
EDITOR_WAVE_COLUMN :: 2
EDITOR_WAVE_MAX :: 4096
EDITOR_VOLUME_STEP :: 0.05
// A clip's volume line runs on a decibel scale from silence at the clip's bottom through EDITOR_GAIN_FLOOR_DB
// to EDITOR_GAIN_TOP_DB (a gain of 2) at its top, which puts full gain at 80% of the clip's height, out of
// the way of a press in its middle that moves it.
EDITOR_GAIN_FLOOR_DB :: -24.0
EDITOR_GAIN_TOP_DB :: 6.0206
// One frame of 60 fps footage: the step of the frame keys near a part's end, and how far before the part's
// end an end trim lands the playhead.
EDITOR_FRAME_SECS :: 1.0 / 60
// The lanes' background, which the right-click menu anchors to.
EDITOR_LANES_ID :: "editor.lanes"
// What a part whose footage left the buffer shows; preview and export skip it.
FOOTAGE_PRUNED :: "Footage pruned"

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

// The timeline's view and pointer state. `view` places output time on the lanes, its zoom in pixels per
// second (editor_scale): it fits the whole montage until the user zooms or scrolls, and the playback follow
// leaves a view the user moved alone until the playhead is back in it. `slots` hold where each part's block
// is drawn while a reorder eases (D-069).
Editor_Timeline :: struct {
	view:         timeline.View,
	scroll_y:     f32,
	drag:         Editor_Drag,
	slots:        map[u64]ui.Motion,
	settling:     bool,
	// The track being renamed in its header, and the name field.
	rename:       u64,
	rename_field: Bound_Field,
	wave:         [EDITOR_WAVE_MAX]f32,
	// The serve name (owned) of the library item a Library drag carries: the library's list may be read
	// again while the drag is under way.
	library_item: string,
	// The lanes' rect and the view's scale as last laid out, which presses and zooms map against.
	lanes:        Rect,
	scale:        timeline.Scale,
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
	tl.view = {fit = true}
	tl.slots = make(map[u64]ui.Motion)
}

editor_timeline_destroy :: proc(a: ^App) {
	tl := &a.editor.timeline
	delete(tl.slots)
	bound_field_destroy(&tl.rename_field)
	delete(tl.library_item)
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

// Zooms by `factor` about output time `anchor` (timeline.view_zoom); zooming out as far as the whole montage
// fits goes back to following its length.
editor_zoom :: proc(a: ^App, factor: f64, anchor: f64) {
	tl := &a.editor.timeline
	if tl.lanes.width <= 0 {return}
	timeline.view_zoom(&tl.view, editor_scale(a, tl.lanes.width), factor, anchor)
	tl.view.detached = true
}

// Shows the whole montage again.
editor_zoom_fit :: proc(a: ^App) {
	v := &a.editor.timeline.view
	v.fit, v.detached = true, false
}

// The montage changed under the timeline (undo, redo): drags and the rename stop.
editor_timeline_reset :: proc(a: ^App) {
	tl := &a.editor.timeline
	tl.drag = {}
	tl.rename = 0
	clear(&tl.slots)
	editor_set_scrubbing(a, false)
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
	background := interact(a, id_of(EDITOR_LANES_ID), area)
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

// The scale of the timeline on lanes `width` wide: its zoom in pixels per second of output time, from where
// the whole montage and its audio fit up to EDITOR_MAX_PX_PER_SEC, with EDITOR_TAIL_SHARE of room after
// them.
@(private = "file")
editor_scale :: proc(a: ^App, width: f32) -> timeline.Scale {
	content := editor_content_secs(a)
	return {
		unit_secs = f64(width),
		min_zoom = f64(width) / max(content * 1.02, 1),
		max_zoom = EDITOR_MAX_PX_PER_SEC,
		content_secs = content,
		tail = EDITOR_TAIL_SHARE,
	}
}

// Brings the view up to date: the fit scale while fitting (not while a drag edits, so what is dragged
// stays under the pointer), the zoom and scroll inside their limits, and the playhead followed during
// playback.
@(private = "file")
editor_view_update :: proc(a: ^App, width: f32) {
	tl := &a.editor.timeline
	if width <= 0 {return}
	tl.scale = editor_scale(a, width)
	editing := tl.drag.kind != .None && tl.drag.kind != .Scrub && tl.drag.kind != .Thumb
	timeline.view_clamp(&tl.view, tl.scale, hold_zoom = editing)
	following := editor_playing(a) && tl.drag.kind == .None
	timeline.view_follow(&tl.view, tl.scale, a.editor.out_secs, following)
}

// The window x of output time `secs` on lanes starting at `lanes.x`.
editor_x :: proc(tl: ^Editor_Timeline, lanes: Rect, secs: f64) -> f32 {
	return lanes.x + timeline.view_x(tl.view, tl.scale, lanes.width, secs)
}

// The output time at window x on lanes starting at `lanes.x`.
editor_secs_at :: proc(tl: ^Editor_Timeline, lanes: Rect, x: f32) -> f64 {
	return timeline.view_sec(tl.view, tl.scale, lanes.width, x - lanes.x)
}

// How many pixels a second of output time takes on the lanes.
editor_px_per_sec :: proc(tl: ^Editor_Timeline) -> f64 {
	return timeline.view_px_per_sec(tl.view, tl.scale, tl.lanes.width)
}

// The height of every row and the gaps between them.
@(private = "file")
editor_rows_height :: proc(a: ^App) -> f32 {
	gap := dp(a, EDITOR_LANE_GAP)
	h := dp(a, EDITOR_LANE_VIDEO_H) + gap + dp(a, EDITOR_LANE_AUDIO_H)
	h += f32(len(a.montage.tracks)) * (gap + dp(a, EDITOR_LANE_AUDIO_H))
	return h + gap + dp(a, EDITOR_ADD_ROW_H)
}

// The rows, top to bottom: Clips, Clip Audio, one per audio track and the Add row, scrolled by the
// timeline's vertical scroll; in the temp allocator.
@(private = "file")
editor_rows :: proc(a: ^App, heads, lanes: Rect) -> []Editor_Row {
	tl := &a.editor.timeline
	rows := make([dynamic]Editor_Row, context.temp_allocator)
	append(&rows, Editor_Row{kind = .Clips}, Editor_Row{kind = .Clip_Audio})
	for _, i in a.montage.tracks {append(&rows, Editor_Row{kind = .Track, track = i})}
	append(&rows, Editor_Row{kind = .Add})
	y := lanes.y - tl.scroll_y
	gap := dp(a, EDITOR_LANE_GAP)
	for &row in rows {
		h := dp(a, EDITOR_LANE_AUDIO_H)
		if row.kind == .Clips {h = dp(a, EDITOR_LANE_VIDEO_H)}
		if row.kind == .Add {h = dp(a, EDITOR_ADD_ROW_H)}
		row.head = Rect{heads.x, y, heads.width, h}
		row.lane = Rect{lanes.x, y, lanes.width, h}
		y += h + gap
	}
	return rows[:]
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

// The wheel over the headers scrolls the rows; over the ruler and lanes it pans or zooms (timeline_wheel).
@(private = "file")
editor_timeline_wheel :: proc(a: ^App, heads, view: Rect, room: f32) {
	tl := &a.editor.timeline
	if notches, _ := wheel_take(a, heads); notches != 0 && room > 0 {
		tl.scroll_y = clamp(tl.scroll_y - notches * dp(a, EDITOR_ROWS_NOTCH), 0, room)
	}
	timeline_wheel(a, view, view, &tl.view, tl.scale)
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
	if button(a, id_of("editor.zoom_fit"), fit_r, fit_label, .Chip, selected = tl.view.fit, tooltip = fit_tip) {
		editor_zoom_fit(a)
	}
	_ = cut_right(&row, dp(a, 4))
	if icon_button(a, id_of("editor.zoom_in"), cut_right(&row, size), .Zoom_In, "Zoom in (+)",
		   timeline.view_can_zoom(tl.view, tl.scale, true)) {
		editor_zoom(a, timeline.BUTTON_ZOOM, playhead)
	}
	if icon_button(a, id_of("editor.zoom_out"), cut_right(&row, size), .Zoom_Out, "Zoom out (-)",
		   timeline.view_can_zoom(tl.view, tl.scale, false)) {
		editor_zoom(a, 1 / timeline.BUTTON_ZOOM, playhead)
	}
}

// The ruler: labelled ticks at least EDITOR_TICK_MIN apart, and minor ticks between them.
@(private = "file")
editor_ruler_draw :: proc(a: ^App, ruler: Rect) {
	tl := &a.editor.timeline
	pal := palette(a)
	spacing := timeline.Tick_Spacing {
		label_gap = dp(a, EDITOR_TICK_MIN),
		minor_gap = dp(a, EDITOR_TICK_MINOR_MIN),
	}
	layer_push(a, ruler)
	defer layer_pop(a)
	for tick in timeline.ticks(tl.view, tl.scale, ruler.width, spacing, context.temp_allocator) {
		x := math.round(editor_x(tl, ruler, tick.sec))
		major := tick.label != ""
		h := dp(a, 6) if major else dp(a, 3)
		line_v(a, x, ruler.y + ruler.height - h, ruler.y + ruler.height, pal.faint)
		if !major {continue}
		label_r := Rect{x + dp(a, 3), ruler.y, dp(a, EDITOR_TICK_MIN), ruler.height - dp(a, 4)}
		text(a, label_r, tick.label, .Tiny, pal.muted)
	}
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
			shown := editor_shown_part(tl, part)
			length := montage.part_out_secs(shown)
			// A start being trimmed keeps the part's end in place.
			at := t + montage.part_out_secs(part) - length if shown.start_ms != part.start_ms else t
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

// A part as a trim under way shows it: with the trim's pending edge.
@(private = "file")
editor_shown_part :: proc(tl: ^Editor_Timeline, part: montage.Part) -> montage.Part {
	shown := part
	if d := tl.drag; d.kind == .Part_Trim && d.id == part.id {
		if d.edge == .Start {shown.start_ms = d.pending_ms} else {shown.end_ms = d.pending_ms}
	}
	return shown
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
	fill(a, lane, pal.glass_track, ui.RADIUS_CONTROL * a.scale)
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
			timeline_duration_text(montage.part_out_secs(part), tenths = true)))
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
		text(a, bottom, FOOTAGE_PRUNED, .Tiny, pal.warning)
	} else if part.muted {
		glyph := cut_left(&bottom, min(bottom.height, dp(a, 14)))
		glyph_draw(a, .Mute, glyph, pal.muted)
		_ = cut_left(&bottom, dp(a, 4))
		text(a, bottom, "Muted", .Tiny, pal.muted)
	}
}

// A part's event markers along the bottom of its block (WORK-678): every event in the part's footage that
// the Buffer timeline would show (services_events_between), at its time on the timeline, laid out as there
// (timeline_marker_layout) and kept clear of the block's trim edges, with a tick on the block's bottom edge
// for each kill. Hovering a marker names its events; pressing it acts as pressing the block, and a click that
// did not drag puts the playhead on its first event.
@(private = "file")
editor_part_events :: proc(a: ^App, part: montage.Part, index: int, block, lane: Rect, box: Editor_Box) {
	tl := &a.editor.timeline
	shown := render.rect_intersect(block, lane)
	if shown.width <= 0 {return}
	footage := editor_shown_part(tl, part)
	scoped := services_events_between(a, a.buf.hidden_events, footage.start_ms, footage.end_ms,
		context.temp_allocator)
	px := editor_px_per_sec(tl)
	found := make([dynamic]events.Event, 0, len(scoped), context.temp_allocator)
	xs := make([dynamic]f32, 0, len(scoped), context.temp_allocator)
	kinds := make([dynamic]events.Kind, 0, len(scoped), context.temp_allocator)
	for e in scoped {
		// Kept inside the block, whose edges are rounded to whole pixels; events off screen are left out.
		x := block.x + f32(montage.part_offset_at(footage, f64(e.timestamp_ms)) * px)
		x = min(x, block.x + block.width)
		if x < lane.x || x > lane.x + lane.width {continue}
		append(&found, e)
		append(&xs, x)
		append(&kinds, e.kind)
	}
	if len(found) == 0 {return}

	grab := dp(a, EDITOR_EDGE_GRAB)
	lo := max(block.x + grab, shown.x)
	hi := min(block.x + block.width - grab, shown.x + shown.width)
	strip := rect_inset(block, 0, dp(a, 5))
	_ = cut_top(&strip, dp(a, EDITOR_PART_LABEL_H + EDITOR_PART_STATUS_H))
	clusters, markers := timeline_marker_layout(a, xs[:], kinds[:], lo, hi, strip.y + strip.height / 2)

	layer_push(a, block)
	defer layer_pop(a)
	for c, k in clusters {
		members := found[c.first:][:c.count]
		marker := &markers[k]
		earliest := members[0]
		id := id_of(fmt.tprintf("editor.event.%s", earliest.id), int(part.id))
		hit := interact(a, id, marker.rect, .Hand)
		if tl.drag.kind == .None {tooltip_set(a, id, marker.rect, editor_events_tip(members))}
		if hit.pressed {
			editor_select(a, part.id)
			tl.drag = editor_part_drag(a, .Part_Press, part, index, box)
		}
		moved := abs(hit.pos.x - hit.press_pos.x) + abs(hit.pos.y - hit.press_pos.y)
		if hit.clicked && moved < dp(a, EDITOR_DRAG_SLOP) {
			editor_seek(a, box.at + montage.part_offset_at(footage, f64(earliest.timestamp_ms)), true)
		}
		if hit.right_clicked {
			editor_select(a, part.id)
			editor_menu_open(a, hit.pos, .Part, part.id)
		}
		if hit.hovered {timeline_marker_hover(marker)}
	}
	timeline_marker_ticks(a, xs[:], kinds[:], clusters, block.y + block.height)
	timeline_markers_draw(a, markers)
}

// The tooltip of a marker for the events `members`, oldest first: their labels and the clock time of the
// first. Frame scratch.
@(private = "file")
editor_events_tip :: proc(members: []events.Event) -> string {
	b := strings.builder_make(context.temp_allocator)
	for e, k in members {
		if k > 0 {strings.write_string(&b, " · ")}
		strings.write_string(&b, e.label)
	}
	fmt.sbprintf(&b, " (%s)", timeline_clock_text(members[0].timestamp_ms))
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
	fill(a, lane, pal.glass_track, radius)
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

		gain := montage.part_gain(m^, part)
		px := editor_px_per_sec(tl)
		shown := render.rect_intersect(bar, lane)
		from := boxes[i].at + f64(shown.x - bar.x) / px
		to := boxes[i].at + f64(shown.x + shown.width - bar.x) / px
		columns := editor_wave_columns(a, shown.width)
		if columns > 0 {
			// A start being trimmed shows the footage from where the pending edge is.
			footage := editor_shown_part(tl, part)
			src0 := montage.part_source_at(footage, from - boxes[i].at)
			src1 := montage.part_source_at(footage, to - boxes[i].at)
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
		action: Editor_Action = .Unmute if part.muted else .Mute
		tip := editor_actions[action].label
		if icon_button(a, id_of("editor.part_mute", int(part.id)), toggle, glyph, tip, selected = part.muted) {
			editor_act_on(a, action, part.id)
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
	fill(a, lane, pal.glass_track, radius)
	tint := pal.info
	for c in track.clips {
		block := editor_block(a, lane, c.at_secs, c.length_secs)
		if !editor_visible(block, lane) {continue}
		block.width = max(block.width - max(1, dp(a, 1)), 1)
		hit := editor_hit(a, block)
		id := id_of("editor.audio", int(c.id))
		it := interact(a, id, hit)
		if tl.drag.kind == .None {
			tooltip_set(a, id, hit, fmt.tprintf("%s (%s)", c.source.filename,
				timeline_duration_text(c.length_secs, tenths = true)))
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
		px := editor_px_per_sec(tl)
		if columns > 0 {
			from := c.at_secs + f64(shown.x - block.x) / px
			to := c.at_secs + f64(shown.x + shown.width - block.x) / px
			waveform_file_columns(a, c.source.path, c.in_secs + (from - c.at_secs), c.in_secs + (to - c.at_secs),
				tl.wave[:columns])
			step := (to - from) / f64(columns)
			for &v, k in tl.wave[:columns] {
				if v <= 0 {continue}
				t := from + (f64(k) + 0.5) * step
				v *= f32(montage.audio_clip_gain(track, c) * montage.audio_fade_gain(c, t))
			}
			color := color_alpha(pal.text, 0.3) if quiet else color_alpha(tint, 0.9)
			editor_wave_draw(a, rect_inset(shown, 0, dp(a, 3)), tl.wave[:columns], color)
		}

		fade_in := f32(c.fade_in_secs * px)
		fade_out := f32(c.fade_out_secs * px)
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
	px := editor_px_per_sec(tl)
	kinds := [2]Editor_Drag_Kind{.Fade_In, .Fade_Out}
	secs := [2]f64{c.fade_in_secs, c.fade_out_secs}
	for kind, i in kinds {
		x := block.x + f32(secs[i] * px)
		if kind == .Fade_Out {x = block.x + block.width - f32(secs[i] * px)}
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
			_ = montage.add_track(m)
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
	target: u64 = montage.CLIP_AUDIO_ID
	if row.kind == .Track {
		track := m.tracks[row.track]
		muted, name, volume, max_volume, target = track.muted, track.name, track.volume, montage.TRACK_VOLUME_MAX,
			track.id
		if head_it.right_clicked {editor_menu_open(a, head_it.pos, .Track, track.id)}
	}

	glyph: Glyph = .Mute if muted else .Volume
	mute: Editor_Action = .Unmute if muted else .Mute
	tip := editor_actions[mute].label
	mute_id := id_of("editor.track_mute", int(row.kind) * 1000 + row.track)
	if icon_button(a, mute_id, cut_left(&inner, control), glyph, tip, selected = muted) {
		editor_act_on(a, mute, target)
	}
	_ = cut_left(&inner, dp(a, 4))
	if row.kind == .Track && a.ui.pointer_inside && rect_contains(head, a.ui.pointer) {
		remove := editor_actions[.Delete_Track]
		if icon_button(a, id_of("editor.track_remove", int(target)), cut_right(&inner, control), remove.glyph,
			   remove.label) {
			editor_act_on(a, .Delete_Track, target)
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
	if row.kind == .Track && tl.rename == target {
		field_r := Rect{name_r.x, name_r.y, name_r.width + inner.width, name_r.height}
		field_id := id_of("editor.track_name")
		typed, to, commit := bound_field(a, field_id, field_r, &tl.rename_field, target, name, "Track name")
		if commit {montage.set_track_name(m, to, typed)}
		if commit || a.ui.focus != field_id {
			tl.rename = 0
			if a.ui.focus == field_id {focus_clear(a)}
		}
		return false
	}
	name_id := id_of("editor.track_label", int(row.kind) * 1000 + row.track)
	name_it := interact(a, name_id, name_r)
	text(a, name_r, name, .Small, pal.muted if muted else pal.text)
	if row.kind == .Track {
		if name_it.right_clicked {editor_menu_open(a, name_it.pos, .Track, target)}
		tooltip_set(a, name_id, name_r, "Double-click to rename")
		if name_it.double_clicked {
			tl.rename = target
			focus_set(a, id_of("editor.track_name"))
		}
	}
	slider_r := inner
	slider_r.width = max(slider_r.width, dp(a, EDITOR_SLIDER_MIN_W))
	slider_id := id_of("editor.track_volume", int(row.kind) * 1000 + row.track)
	if slider(a, slider_id, slider_r, &volume, 0, max_volume, EDITOR_VOLUME_STEP) {
		montage.set_volume(m, target, volume)
	}
	return false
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

// The horizontal scrollbar under the lanes, with the playhead's place marked (timeline_scrollbar).
@(private = "file")
editor_scrollbar :: proc(a: ^App, bar: Rect, modal: bool) {
	tl := &a.editor.timeline
	free, held := !modal && tl.drag.kind == .None, tl.drag.kind == .Thumb
	grab := &tl.drag.thumb_grab
	if timeline_scrollbar(a, bar, "editor.scrollbar", &tl.view, tl.scale, free, held, grab, a.editor.out_secs) {
		tl.drag.kind = .Thumb
	}
}

// Snaps output time `t` to the nearest snap point within EDITOR_SNAP pixels, unless Alt is held: the
// montage's edit points that stay put while the part or audio clip `exclude` is edited (montage.edit_points)
// and the playhead.
@(private = "file")
editor_snap :: proc(a: ^App, t: f64, exclude: u64) -> (snapped: f64, ok: bool) {
	tl := &a.editor.timeline
	px := editor_px_per_sec(tl)
	if .Alt in a.ui.modifiers || px <= 0 {return t, false}
	reach := f64(dp(a, EDITOR_SNAP)) / px
	points := montage.edit_points(a.montage, exclude, context.temp_allocator)
	// While a drag is under way, the playhead as it began: a trim moves the playhead along with its edge.
	append(&points, tl.drag.playhead if tl.drag.kind != .None else a.editor.out_secs)
	best, best_d := t, reach
	for point in points {
		if d := abs(point - t); d < best_d {best, best_d = point, d}
	}
	return best, best != t || best_d < reach
}

// Snaps a span `length` long starting at `at` by whichever of its ends lies nearer a snap point.
@(private = "file")
editor_snap_span :: proc(a: ^App, at, length: f64, exclude: u64) -> (start: f64, snap_at: f64, ok: bool) {
	s0, ok0 := editor_snap(a, at, exclude)
	s1, ok1 := editor_snap(a, at + length, exclude)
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
			editor_set_scrubbing(a, false)
			editor_seek(a, at, true)
			d^ = {}
			return
		}
		if travelled > 0 {
			editor_set_scrubbing(a, true)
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
		_ = montage.move_part_to(m, d.id, d.slot)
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
		montage.set_volume(m, d.id, gain)
		if !held {d^ = {}}
	case .Audio_Move:
		editor_audio_move_update(a, rows, t, held)
	case .Audio_Trim:
		edge_at := d.at if d.edge == .Start else d.end
		want := edge_at + (t - d.press_secs)
		if s, ok := editor_snap(a, want, d.id); ok {
			want, d.snapped, d.snap_secs = s, true, s
		}
		montage.trim_audio_clip(m, d.id, d.edge, want)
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
			fade_in = t - c.at_secs
		} else {
			fade_out = montage.audio_clip_end(c) - t
		}
		montage.set_audio_fades(m, d.id, fade_in, fade_out)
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
	if !held || tl.view.fit {return}
	zone := dp(a, EDITOR_EDGE_SCROLL_ZONE)
	x := a.ui.pointer.x
	dir: f64
	if x < area.x + zone {dir = -1} else if x > area.x + area.width - zone {dir = 1}
	if dir == 0 {return}
	before := tl.view.start_secs
	timeline.view_pan(&tl.view, tl.scale, dir * timeline.view_span(tl.view, tl.scale) * EDITOR_EDGE_SCROLL)
	if tl.view.start_secs != before {a.ui.animating = true}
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
		editor_set_scrubbing(a, false)
		d^ = {}
		return
	}
	part := m.parts[index]
	// The part as pressed, which the pointer's travel maps against.
	pressed := part
	pressed.start_ms, pressed.end_ms = d.start_ms, d.end_ms
	lo_ms, hi_ms := editor_footage_limits(a, part)
	edge_ms := d.start_ms if d.edge == .Start else d.end_ms
	want := montage.part_source_at(pressed, montage.part_offset_at(pressed, f64(edge_ms)) + t - d.press_secs)
	visual := d.out_start + montage.part_offset_at(pressed, want)
	if s, snapped := editor_snap(a, visual, d.id); snapped {
		want = montage.part_source_at(pressed, s - d.out_start)
		d.snapped, d.snap_secs = true, s
	}
	switch d.edge {
	case .Start:
		d.pending_ms = clamp(i64(math.round(want)), lo_ms, d.end_ms - montage.MIN_PART_MS)
	case .End:
		d.pending_ms = clamp(i64(math.round(want)), d.start_ms + montage.MIN_PART_MS, hi_ms)
	}
	if held {
		shown := montage.part_offset_at(pressed, f64(d.pending_ms))
		shown = clamp(shown, 0, max(d.out_len - EDITOR_FRAME_SECS, 0))
		editor_set_scrubbing(a, true)
		editor_seek(a, d.out_start + shown, false)
		return
	}
	current := part.start_ms if d.edge == .Start else part.end_ms
	_ = editor_trim_part(a, d.id, d.edge, d.pending_ms - current)
	editor_set_scrubbing(a, false)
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
		_ = montage.move_audio_clip(m, d.id, d.track, d.at)
	} else {
		_ = montage.move_audio_clip(m, d.id, m.tracks[target].id, want)
	}
	if held {return}
	if d.new_track {_ = montage.move_audio_clip(m, d.id, montage.add_track(m), d.drop_at)}
	d^ = {}
}

// Starts dragging the audio library item with serve name `serve_name` toward the timeline.
editor_library_drag_start :: proc(a: ^App, serve_name: string) {
	tl := &a.editor.timeline
	if tl.drag.kind != .None {return}
	delete(tl.library_item)
	tl.library_item = strings.clone(serve_name)
	tl.drag = {kind = .Library, press = a.ui.pointer, drop_row = -1}
	tl.drag.playhead = a.editor.out_secs
}

// Whether an audio library item is being dragged toward the timeline.
editor_library_dragging :: proc(a: ^App) -> bool {
	return a.editor.timeline.drag.kind == .Library
}

// A library drag aims at the row and time under the pointer, its start snapped; released over the lanes,
// the item becomes a clip there: on the audio track under the pointer, on a new track below the last one,
// or on the first track with room when dropped on the Clips rows.
@(private = "file")
editor_library_drop_update :: proc(a: ^App, rows: []Editor_Row, area: Rect, t: f64, held: bool) {
	d := &a.editor.timeline.drag
	item, found := library_item(a, a.editor.timeline.library_item)
	if !found {
		d^ = {}
		return
	}
	over := rect_contains(Rect{area.x, rows[0].lane.y, area.width, area.y + area.height - rows[0].lane.y},
		a.ui.pointer)
	d.drop_row = editor_row_at(rows, a.ui.pointer.y) if over else -1
	at := max(t, 0)
	if s, ok := editor_snap(a, at, 0); ok {
		at, d.snapped, d.snap_secs = s, true, s
	}
	d.drop_at = at
	if held {return}
	row := d.drop_row
	d^ = {}
	if row < 0 {return}
	track: u64
	#partial switch rows[row].kind {
	case .Track:
		track = a.montage.tracks[rows[row].track].id
	case .Add:
		track = montage.add_track(&a.montage)
	}
	library_add_clip(a, item, at, track)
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
	case d.kind == .Library && d.drop_row >= 0:
		item, listed := library_item(a, tl.library_item)
		if !listed {break}
		file_secs, _ := waveform_file_secs(a, item.path)
		row := rows[d.drop_row]
		lane := row.lane
		length := editor_audio_length(a, d.drop_at, file_secs)
		if row.kind == .Clips || row.kind == .Clip_Audio {
			// Dropped there, it goes where montage.place_audio_clip puts it: on the first track with room, or
			// a new one.
			lane = rows[len(rows) - 1].lane
			if index, found := montage.track_with_room(a.montage, d.drop_at, length); found {
				for r in rows {
					if r.kind == .Track && r.track == index {lane = r.lane}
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
