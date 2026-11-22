package main

import "core:fmt"
import "core:math"
import "cosmos:ui"
import "clipmos:montage"

// Layout of the Editor timeline, in DIPs.
// Wide enough for a lane name, a volume slider of at least EDITOR_SLIDER_MIN_W, its % readout and the
// music's remove button.
EDITOR_TRACK_HEAD_W :: 248
EDITOR_SLIDER_MIN_W :: 90
EDITOR_LANE_VIDEO_H :: 52
EDITOR_LANE_AUDIO_H :: 32
EDITOR_LANE_MUSIC_H :: 32
EDITOR_LANE_GAP :: 6
// Very short parts still get this much width to be clicked.
EDITOR_BLOCK_HIT_MIN_W :: 8
EDITOR_MUSIC_STEP_SECS :: 5
EDITOR_VOLUME_STEP :: 0.05

// The multi-track timeline: track headers (Video Clips, Clip Audio, Music) on the left, and lanes on the
// right where every part is a block placed by its output time, fitted to the width, with the playhead over
// all three lanes. Clicking or dragging anywhere in the lanes seeks; clicking a block also selects it.
editor_timeline_draw :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	fill(a, r, pal.surface, ui.RADIUS_CONTROL * a.scale)
	stroke(a, r, pal.border, ui.RADIUS_CONTROL * a.scale)
	inner := rect_inset(r, dp(a, 10), dp(a, 8))
	heads := cut_left(&inner, dp(a, EDITOR_TRACK_HEAD_W))
	_ = cut_left(&inner, dp(a, 10))
	lane_gap := dp(a, EDITOR_LANE_GAP)

	video_head := cut_top(&heads, dp(a, EDITOR_LANE_VIDEO_H))
	_ = cut_top(&heads, lane_gap)
	audio_head := cut_top(&heads, dp(a, EDITOR_LANE_AUDIO_H))
	_ = cut_top(&heads, lane_gap)
	music_head := cut_top(&heads, dp(a, EDITOR_LANE_MUSIC_H))
	editor_heads_draw(a, video_head, audio_head, music_head)

	lanes := inner
	lanes.height = video_head.height + audio_head.height + music_head.height + 2 * lane_gap
	video := cut_top(&inner, video_head.height)
	_ = cut_top(&inner, lane_gap)
	audio := cut_top(&inner, audio_head.height)
	_ = cut_top(&inner, lane_gap)
	music := cut_top(&inner, music_head.height)

	total := montage.total_out_secs(a.montage)
	// The lane background seeks; it is registered first, so blocks and buttons drawn later take their own
	// clicks.
	held := false
	background := interact(a, id_of("editor.lanes"), lanes)
	if editor_lane_seek(a, background, lanes, total) {held = true}

	fill(a, video, pal.window, ui.RADIUS_CONTROL * a.scale)
	fill(a, audio, pal.window, ui.RADIUS_CONTROL * a.scale)
	if editor_video_lane_draw(a, video, total) {held = true}
	editor_audio_lane_draw(a, audio, total)
	editor_music_lane_draw(a, music, total)
	if !held {a.editor.player.scrubbing = false}

	// The playhead draws in its own layer over the blocks' text.
	layer_push(a, rect_inset(lanes, -dp(a, 4), 0))
	x := lanes.x
	if total > 0 {x += f32(clamp(a.editor.out_secs / total, 0, 1)) * lanes.width}
	x = math.round(x)
	glow(a, {x - 1, lanes.y, 2, lanes.height}, pal.accent, 0, dp(a, 4))
	line_v(a, x, lanes.y, lanes.y + lanes.height, pal.accent, max(1, dp(a, 2)))
	handle := Rect{x - dp(a, 5), lanes.y - dp(a, 2), dp(a, 10), dp(a, 6)}
	fill(a, handle, pal.accent, ui.pill_radius(handle))
	layer_pop(a)
}

// Seeks from a lane interaction: presses and drags follow the pointer (keyframe seeks while dragging), the
// release lands exactly. Returns whether the pointer is held on it.
@(private = "file")
editor_lane_seek :: proc(a: ^App, it: Interaction, lanes: Rect, total: f64) -> bool {
	if total <= 0 || lanes.width <= 0 {return false}
	ratio := f64(clamp((it.pos.x - lanes.x) / lanes.width, 0, 1))
	if it.released {
		a.editor.player.scrubbing = false
		editor_seek(a, ratio * total, true)
		return false
	}
	if it.dragging {
		a.editor.player.scrubbing = true
		editor_seek(a, ratio * total, false)
		return true
	}
	if it.pressed {
		editor_seek(a, ratio * total, true)
		return true
	}
	return false
}

@(private = "file")
editor_heads_draw :: proc(a: ^App, video, audio, music: Rect) {
	pal := palette(a)
	gap := dp(a, EDITOR_GAP)
	// One label column for both audio rows, as wide as the longer name, so the sliders line up and take all
	// the width left between the name and the % readout.
	label_w := max(text_width(a, "Clip Audio", .Small), text_width(a, "Music", .Small)) + gap
	pct_w := text_width(a, "150%", .Mono) + dp(a, 2)

	count := fmt.tprintf("%d", len(a.montage.parts))
	text(a, video, "Video Clips", .Strong, pal.text)
	text(a, video, count, .Mono, pal.muted, .Right)

	row := audio
	text(a, cut_left(&row, label_w), "Clip Audio", .Small, pal.text)
	clip_volume := a.montage.clip_volume
	text(a, cut_right(&row, pct_w), editor_percent(clip_volume), .Mono, pal.muted, .Right)
	_ = cut_right(&row, gap)
	row.width = max(row.width, dp(a, EDITOR_SLIDER_MIN_W))
	clip_max := montage.CLIP_VOLUME_MAX
	if slider(a, id_of("editor.clip_volume"), row, &clip_volume, 0, clip_max, EDITOR_VOLUME_STEP) {
		montage.set_clip_volume(&a.montage, clip_volume)
		montage_changed(a)
	}

	row = music
	text(a, cut_left(&row, label_w), "Music", .Small, pal.text)
	if !montage.has_music(a.montage) {
		text(a, row, "None", .Small, pal.faint)
		return
	}
	if icon_button(a, id_of("editor.music.remove"), cut_right(&row, row.height), .Close, "Remove music") {
		montage.clear_music(&a.montage)
		montage_changed(a)
		return
	}
	music_volume := a.montage.music_volume
	text(a, cut_right(&row, pct_w), editor_percent(music_volume), .Mono, pal.muted, .Right)
	_ = cut_right(&row, gap)
	row.width = max(row.width, dp(a, EDITOR_SLIDER_MIN_W))
	music_max := montage.MUSIC_VOLUME_MAX
	if slider(a, id_of("editor.music_volume"), row, &music_volume, 0, music_max, EDITOR_VOLUME_STEP) {
		montage.set_music_volume(&a.montage, music_volume)
		montage_changed(a)
	}
}

@(private = "file")
editor_percent :: proc(volume: f64) -> string {
	return fmt.tprintf("%d%%", int(math.round(volume * 100)))
}

// Where part `index` sits in a lane: x from its output start, width from its output length.
@(private = "file")
editor_block_rect :: proc(a: ^App, lane: Rect, total: f64, index: int) -> Rect {
	if total <= 0 {return {lane.x, lane.y, 0, lane.height}}
	start := montage.out_of_part(a.montage, index)
	length := montage.part_out_secs(a.montage.parts[index])
	x0 := lane.x + f32(start / total) * lane.width
	x1 := lane.x + f32((start + length) / total) * lane.width
	return {math.round(x0), lane.y, max(math.round(x1) - math.round(x0), 2), lane.height}
}

// The video lane: one block per part with its label, speed tag, muted mark and pruned flag; the selected
// block is outlined in the accent. Returns whether a block is held.
@(private = "file")
editor_video_lane_draw :: proc(a: ^App, lane: Rect, total: f64) -> bool {
	pal := palette(a)
	segments := services_segments(a)
	held := false
	gap := max(1, dp(a, 1))
	selected_rect: Rect
	has_selected := false
	for part, i in a.montage.parts {
		block := editor_block_rect(a, lane, total, i)
		hit := block
		min_w := dp(a, EDITOR_BLOCK_HIT_MIN_W)
		if hit.width < min_w {
			hit.x -= (min_w - hit.width) / 2
			hit.width = min_w
		}
		id := id_of("editor.block", int(part.id))
		it := interact(a, id, hit)
		if it.pressed {editor_select(a, part.id)}
		if editor_lane_seek(a, it, lane, total) {held = true}
		speed := editor_speed_label(part.speed)
		tooltip_set(a, id, hit, fmt.tprintf("%s (%s · %s)", part.label, speed,
			editor_fmt_secs(montage.part_out_secs(part))))

		covered := montage.part_covered(part, segments)
		body := block
		body.width = max(body.width - gap, 1)
		radius := ui.RADIUS_CONTROL * a.scale
		fill(a, body, pal.surface_raised if covered else pal.surface, radius)
		if !covered {stroke(a, body, pal.warning, radius)}
		// The speed class shows as a strip along the top: accent for fast parts, info for slow ones.
		strip := body
		strip.height = dp(a, 3)
		if part.speed > 1 {fill(a, strip, pal.accent)} else if part.speed < 1 {fill(a, strip, pal.info)}
		if it.hovered {stroke(a, body, pal.border, radius)}
		if part.id == a.editor.selected {
			selected_rect, has_selected = body, true
		}

		layer_push(a, body)
		content := rect_inset(body, dp(a, 6), dp(a, 5))
		top := cut_top(&content, dp(a, 18))
		tag_w := text_width(a, speed, .Mono) + dp(a, 4)
		if content.width > tag_w + dp(a, 16) {
			text(a, cut_right(&top, tag_w), speed, .Mono, pal.accent if part.speed != 1 else pal.muted, .Right)
		}
		text(a, top, part.label, .Small, pal.text)
		bottom := content
		if !covered {
			text(a, bottom, "Footage pruned", .Tiny, pal.warning)
		} else if part.muted {
			glyph := cut_left(&bottom, min(bottom.height, dp(a, 14)))
			glyph_draw(a, .Mute, glyph, pal.muted)
			_ = cut_left(&bottom, dp(a, 4))
			text(a, bottom, "Muted", .Tiny, pal.muted)
		}
		layer_pop(a)
	}
	if has_selected {
		stroke(a, selected_rect, pal.accent, ui.RADIUS_CONTROL * a.scale, max(1, dp(a, 2)))
	}
	return held
}

// The clip audio lane: a bar per part at the block's geometry, dimmed when the part is muted, with a mute
// toggle where the bar is wide enough.
@(private = "file")
editor_audio_lane_draw :: proc(a: ^App, lane: Rect, total: f64) {
	pal := palette(a)
	gap := max(1, dp(a, 1))
	radius := ui.RADIUS_CONTROL * a.scale
	for part, i in a.montage.parts {
		bar := editor_block_rect(a, lane, total, i)
		bar.width = max(bar.width - gap, 1)
		color := pal.selection
		if part.muted {color = pal.surface}
		fill(a, bar, color, radius)
		if part.muted {stroke(a, bar, pal.border, radius)}
		button_size := min(bar.height - dp(a, 6), dp(a, 24))
		if bar.width < button_size + dp(a, 6) {continue}
		toggle := Rect{bar.x + dp(a, 3), bar.y + (bar.height - button_size) / 2, button_size, button_size}
		glyph: Glyph = .Mute if part.muted else .Volume
		tip := "Unmute" if part.muted else "Mute"
		if icon_button(a, id_of("editor.part_mute", int(part.id)), toggle, glyph, tip, selected = part.muted) {
			montage.set_muted(&a.montage, part.id, !part.muted)
			montage_changed(a)
		}
	}
}

// The music lane: with music, a bar with its name, offset and volume, marks where the track loops, and the
// offset buttons; without music, a placeholder that opens the file picker. Neither button seeks.
@(private = "file")
editor_music_lane_draw :: proc(a: ^App, lane: Rect, total: f64) {
	pal := palette(a)
	radius := ui.RADIUS_CONTROL * a.scale
	if !montage.has_music(a.montage) {
		placeholder := "+ Click to add background music (.mp3 / .wav / .m4a)"
		if button(a, id_of("editor.music.add"), lane, placeholder, .Ghost) {library_pick_file(a)}
		stroke(a, lane, pal.border, radius)
		return
	}
	fill(a, lane, pal.selection, radius)
	m := &a.montage
	ep := &a.editor.player
	// Loop marks: the output times at which the music wraps back to its start.
	if ep.music_ok && ep.music.state.duration >= 1 && total > 0 {
		duration := ep.music.state.duration
		first := duration - math.mod(m.music_offset_secs, duration)
		layer_push(a, lane)
		for t := first; t < total; t += duration {
			x := math.round(lane.x + f32(t / total) * lane.width)
			line_v(a, x, lane.y, lane.y + lane.height, pal.faint)
		}
		layer_pop(a)
	}
	row := rect_inset(lane, dp(a, 4), dp(a, 4))
	step_w := dp(a, 44)
	plus := cut_right(&row, step_w)
	_ = cut_right(&row, dp(a, 4))
	minus := cut_right(&row, step_w)
	if button(a, id_of("editor.music.later"), plus, "+5s", .Chip, tooltip = "Start the music 5 s later") {
		montage.set_music_offset(m, m.music_offset_secs + EDITOR_MUSIC_STEP_SECS)
		montage_changed(a)
	}
	if button(a, id_of("editor.music.earlier"), minus, "-5s", .Chip, enabled = m.music_offset_secs > 0,
		   tooltip = "Start the music 5 s earlier") {
		montage.set_music_offset(m, max(0, m.music_offset_secs - EDITOR_MUSIC_STEP_SECS))
		montage_changed(a)
	}
	_ = cut_right(&row, dp(a, 6))
	glyph_rect := cut_left(&row, row.height)
	glyph_draw(a, .Music, rect_inset(glyph_rect, dp(a, 3), dp(a, 3)), pal.text)
	_ = cut_left(&row, dp(a, 4))
	label := fmt.tprintf("%s (offset %ds · %s)", m.music.filename, int(math.round(m.music_offset_secs)),
		editor_percent(m.music_volume))
	text(a, row, label, .Small, pal.text)
}
