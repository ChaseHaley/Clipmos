package main

// The timeline dock under the viewer (spec-buffer-ui 2.3): a meta row with the playhead status and zoom
// controls, the timeline viewport, and the controls row with transport, clip range, speed and export. The
// clip range actions shared with the timeline menu and the shortcuts live here too.

import "core:fmt"
import "core:math"
import "cosmos:ui"
import "clipmos:montage"
import "clipmos:timeline"

// dock_draw draws the dock panel in `r`: meta row 17, timeline viewport 56 and controls row 26 DIP, 6 DIP
// apart, inside 7/10/8 DIP padding.
dock_draw :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	radius := ui.RADIUS_OVERLAY * a.scale
	fill(a, r, pal.surface, radius)
	stroke(a, r, pal.border, radius, 1)
	inner := r
	_ = cut_top(&inner, dp(a, 7))
	_ = cut_bottom(&inner, dp(a, 8))
	inner = rect_inset(inner, dp(a, 10), 0)
	meta := cut_top(&inner, dp(a, 17))
	_ = cut_top(&inner, dp(a, 6))
	viewport := cut_top(&inner, dp(a, 56))
	_ = cut_top(&inner, dp(a, 6))
	controls := cut_top(&inner, dp(a, 26))
	dock_meta_row(a, meta)
	timeline_draw(a, viewport)
	dock_controls_row(a, controls)
}

// mark_in sets the clip start; a start at or past the end clears the end (4.8, E5).
mark_in :: proc(a: ^App, ms: i64) {
	b := &a.buf
	b.active_round = -1
	b.in_ms, b.has_in = ms, true
	if b.has_out && b.out_ms <= ms {
		b.has_out = false
	}
}

// mark_out sets the clip end; an end at or before the start clears the start (4.8, E5).
mark_out :: proc(a: ^App, ms: i64) {
	b := &a.buf
	b.active_round = -1
	b.out_ms, b.has_out = ms, true
	if b.has_in && b.in_ms >= ms {
		b.has_in = false
	}
}

clear_range :: proc(a: ^App) {
	b := &a.buf
	b.active_round = -1
	b.has_in, b.has_out = false, false
}

range_valid :: proc(a: ^App) -> bool {
	b := a.buf
	return b.has_in && b.has_out && b.out_ms > b.in_ms
}

// add_range_to_montage appends the clip range as a montage part labelled by its round or its start clock
// (spec-buffer-ui 5.1); the range stays set.
add_range_to_montage :: proc(a: ^App) {
	if !range_valid(a) {
		notify(a, .Info, "Set Start clip and End clip first")
		return
	}
	b := a.buf
	duration := timeline_duration_text(f64(b.out_ms - b.in_ms) / 1000)
	label: string
	if b.active_round >= 0 {
		label = fmt.tprintf("R%d (%s)", b.active_round, duration)
	} else {
		label = fmt.tprintf("%s (%s)", timeline_clock_text(b.in_ms), duration)
	}
	if montage.add_part(&a.montage, b.in_ms, b.out_ms, label) == 0 {
		return
	}
	montage_changed(a)
	notify(a, .Success, "Added clip part to Montage")
}

// dock_bookmark_ms is when the Bookmark button marks: the playhead, else the buffer's newest time, else now
// (E20).
dock_bookmark_ms :: proc(a: ^App) -> i64 {
	if ms, ok := viewer_current_ms(a); ok {
		return ms
	}
	if a.has_snapshot && len(a.snapshot.buffer.segments) > 0 {
		return a.snapshot.buffer.newest_ms
	}
	return a.now_ms
}

// dock_meta_row: status text on the left; hint, zoom out, zoom readout, zoom in and Fit on the right (4.1).
@(private = "file")
dock_meta_row :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	row := r
	zoom := a.timeline.view.zoom
	icon := dp(a, 18)
	centre_y := row.y + (row.height - icon) / 2
	if zoom > timeline.MIN_ZOOM {
		fit_w := button_width(a, "Fit", .None, .Ghost)
		fit := cut_right(&row, fit_w)
		if button(a, id_of("dock.fit"), {fit.x, centre_y, fit.width, icon}, "Fit", .Ghost, tooltip = "Fit (0)") {
			timeline_fit(a)
		}
		_ = cut_right(&row, dp(a, 4))
	}
	zoom_in := cut_right(&row, icon)
	in_enabled := zoom < timeline.MAX_ZOOM
	in_r := Rect{zoom_in.x, centre_y, icon, icon}
	if icon_button(a, id_of("dock.zoom_in"), in_r, .Zoom_In, "Zoom in (+)", in_enabled) {
		timeline_zoom(a, TIMELINE_BUTTON_ZOOM, timeline_centre_secs(a))
	}
	readout := cut_right(&row, dp(a, 32))
	text(a, readout, fmt.tprintf("%.1fx", zoom), .Small, pal.muted, .Center)
	zoom_out := cut_right(&row, icon)
	out_enabled := zoom > timeline.MIN_ZOOM
	out_r := Rect{zoom_out.x, centre_y, icon, icon}
	if icon_button(a, id_of("dock.zoom_out"), out_r, .Zoom_Out, "Zoom out (-)", out_enabled) {
		timeline_zoom(a, 1 / TIMELINE_BUTTON_ZOOM, timeline_centre_secs(a))
	}
	_ = cut_right(&row, dp(a, 8))
	hint := "Right-click to Start/End clip · Scroll to zoom"
	hint_w := min(text_width(a, hint, .Small), row.width / 2)
	text(a, cut_right(&row, hint_w), hint, .Small, pal.muted, .Right)
	_ = cut_right(&row, dp(a, 8))
	text(a, row, dock_status_text(a), .Small, pal.muted)
}

// dock_status_text: "Seg <n>/<count> · <clock>" or "Timeline idle", plus the clip length when the range is
// valid (4.1).
@(private = "file")
dock_status_text :: proc(a: ^App) -> string {
	status := "Timeline idle"
	if ms, ok := viewer_current_ms(a); ok {
		item, _ := timeline.locate_abs(a.track, ms)
		count := len(a.track.items)
		status = fmt.tprintf("Seg %d/%d · %s", a.track.items[item].segment + 1, count, timeline_clock_text(ms))
	}
	if range_valid(a) {
		clip := timeline_duration_text(f64(a.buf.out_ms - a.buf.in_ms) / 1000)
		status = fmt.tprintf("%s · Clip: %s", status, clip)
	}
	return status
}

// dock_controls_row: play/pause, Start clip, End clip, Add to Montage, Bookmark and the speed chips on the
// left; Open Editor and the hero Save Clip / Export Montage button on the right (6.1).
@(private = "file")
dock_controls_row :: proc(a: ^App, r: Rect) {
	row := r
	gap := dp(a, 5)
	h := row.height
	current_ms, has_current := viewer_current_ms(a)
	has_media := has_current || viewer_previewing(a)
	modal := modal_open(a)

	// Right group first, so the left group knows how much room is left.
	parts := len(a.montage.parts)
	hero_label := "Save Clip"
	if a.jobs.busy && (a.jobs.kind == .Export_Clip || a.jobs.kind == .Export_Montage) {
		hero_label = fmt.tprintf("Exporting... %d%%", int(math.round(a.jobs.fraction * 100)))
		if a.jobs.fraction <= 0 && a.jobs.stage != "" {
			hero_label = a.jobs.stage
		}
	} else if parts > 0 {
		hero_label = fmt.tprintf("Export Montage (%.1fs)", montage.total_out_secs(a.montage))
	}
	hero_enabled := !jobs_busy(a) && (parts > 0 || range_valid(a)) && !modal
	hero := cut_right(&row, button_width(a, hero_label, .Scissors, .Hero))
	if button(a, id_of("dock.export"), hero, hero_label, .Hero, .Scissors, hero_enabled, tooltip = "Ctrl+S") {
		jobs_export_current(a)
	}
	if parts > 0 {
		_ = cut_right(&row, gap)
		editor_label := fmt.tprintf("Open Editor (%d)", parts)
		editor_r := cut_right(&row, button_width(a, editor_label))
		if button(a, id_of("dock.open_editor"), editor_r, editor_label, enabled = !modal) {
			app_set_mode(a, .Editor)
		}
	}

	play_glyph: Glyph = .Pause if viewer_playing(a) else .Play
	play_tip := "Pause (Space)" if viewer_playing(a) else "Play (Space)"
	if icon_button(a, id_of("dock.play"), cut_left(&row, h), play_glyph, play_tip, has_media, .Normal) {
		viewer_toggle_play(a)
	}
	_ = cut_left(&row, gap)
	start_r := cut_left(&row, button_width(a, "Start clip"))
	start_tip := "Start clip at the playhead (I)"
	if button(a, id_of("dock.start_clip"), start_r, "Start clip", enabled = has_current, tooltip = start_tip) {
		mark_in(a, current_ms)
	}
	_ = cut_left(&row, gap)
	end_r := cut_left(&row, button_width(a, "End clip"))
	end_tip := "End clip at the playhead (O)"
	if button(a, id_of("dock.end_clip"), end_r, "End clip", enabled = has_current, tooltip = end_tip) {
		mark_out(a, current_ms)
	}
	_ = cut_left(&row, gap)
	add_label := "Add to Montage"
	add_r := cut_left(&row, button_width(a, add_label, .Plus, .Primary))
	add_tip := "Add the clip range to the montage (M)"
	add_enabled := range_valid(a)
	if button(a, id_of("dock.add_montage"), add_r, add_label, .Primary, .Plus, add_enabled, tooltip = add_tip) {
		add_range_to_montage(a)
	}
	_ = cut_left(&row, gap)
	mark_r := cut_left(&row, button_width(a, "Bookmark", .Bookmark))
	mark_tip := "Bookmark at the playhead (B)"
	if button(a, id_of("dock.bookmark"), mark_r, "Bookmark", .Normal, .Bookmark, tooltip = mark_tip) {
		services_add_bookmark(a, dock_bookmark_ms(a))
	}
	_ = cut_left(&row, gap * 2)
	speeds := VIEWER_SPEEDS
	for speed, i in speeds {
		label := fmt.tprintf("%gx", speed)
		w := button_width(a, label, .None, .Segment)
		if w > row.width {
			break
		}
		chip := cut_left(&row, w)
		selected := viewer_speed(a) == speed
		speed_tip := "Playback speed ([ / ])"
		if button(a, id_of("dock.speed", i), chip, label, .Segment, selected = selected, tooltip = speed_tip) {
			viewer_set_speed(a, speed)
		}
		_ = cut_left(&row, dp(a, 2))
	}
}
