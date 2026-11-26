package main

// The timeline dock under the viewer (spec-buffer-ui 2.3): a meta row with the playhead status and zoom
// controls, the timeline viewport, and the controls row with transport, clip range, speed and export. The
// clip range actions shared with the timeline menu and the shortcuts live here too.

import "core:fmt"
import "core:math"
import "cosmos:ui"
import "clipmos:events"
import "clipmos:montage"
import "clipmos:timeline"

// dock_draw draws the dock panel in `r`: meta row 17, timeline viewport 56 and controls row 26 DIP, 6 DIP
// apart, inside 7/10/8 DIP padding.
dock_draw :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	radius := ui.RADIUS_OVERLAY * a.scale
	fill(a, r, pal.surface, radius)
	stroke(a, r, pal.border, radius, 1)
	dock_content(a, r)
}

// dock_content draws the dock's rows in `r` without its card, which fullscreen's glass island replaces.
dock_content :: proc(a: ^App, r: Rect) {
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

// mark_in sets the clip start; a start at or past the end clears the end (4.8, E5). Starting a clip with no
// range at all also ends it DOCK_DEFAULT_CLIP_MS later (at most at the buffer's end), unless that leaves less
// than the minimum clip length or the user turned automatic clip bounds off.
mark_in :: proc(a: ^App, ms: i64) {
	b := &a.buf
	fresh := !b.has_in && !b.has_out
	b.active_round = -1
	b.in_ms, b.has_in = ms, true
	if b.has_out && b.out_ms <= ms {
		b.has_out = false
	}
	if fresh && a.config.auto_clip_bounds && len(a.track.items) > 0 {
		buffer_end := a.track.items[len(a.track.items) - 1].end_ms
		out := min(ms + DOCK_DEFAULT_CLIP_MS, buffer_end)
		if out - ms >= timeline.MIN_CLIP_MS {
			b.out_ms, b.has_out = out, true
		}
	}
}

// clip_round sets the clip range to `round` and highlights its tile, unless the user turned automatic clip
// bounds off; reports whether it did.
clip_round :: proc(a: ^App, round: events.Round_Block) -> bool {
	if !a.config.auto_clip_bounds {return false}
	b := &a.buf
	b.active_round = round.round_num
	b.in_ms, b.out_ms = round.start_ms, round.end_ms
	b.has_in, b.has_out = true, true
	return true
}

// clip_round_at sets the clip range to the round of any session that `ms` falls in (see clip_round).
clip_round_at :: proc(a: ^App, ms: i64) {
	for session in a.sessions {
		if ms < session.start_ms || ms >= session.end_ms {continue}
		for round in session.rounds {
			if round.start_ms <= ms && ms < round.end_ms {
				_ = clip_round(a, round)
				return
			}
		}
	}
}

// DOCK_DEFAULT_CLIP_MS is the length of the range a lone Start clip opens.
DOCK_DEFAULT_CLIP_MS :: 30_000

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

// dock_meta_row: status text on the left; hint, with a current session Session, Fit, the event filter, zoom
// out, zoom readout, zoom in, in fullscreen the timeline's pin, and fullscreen on the right (4.1).
@(private = "file")
dock_meta_row :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	row := r
	zoom := a.timeline.view.zoom
	icon := dp(a, 18)
	centre_y := row.y + (row.height - icon) / 2
	modal := modal_open(a)
	fullscreen := app_fullscreen(a)
	fs_glyph: Glyph = .Exit_Fullscreen if fullscreen else .Fullscreen
	fs_tip := "Exit fullscreen (F)" if fullscreen else "Fullscreen (F)"
	fs := cut_right(&row, icon)
	if icon_button(a, id_of("dock.fullscreen"), {fs.x, centre_y, icon, icon}, fs_glyph, fs_tip, !modal) {
		app_toggle_fullscreen(a)
	}
	_ = cut_right(&row, dp(a, 6))
	if fullscreen {
		pin := cut_right(&row, icon)
		pinned := fullscreen_dock_pinned(a)
		tip := "Unpin timeline" if pinned else "Pin timeline"
		pin_r := Rect{pin.x, centre_y, icon, icon}
		if icon_button(a, id_of("dock.pin"), pin_r, .Pin, tip, !modal, selected = pinned) {
			fullscreen_toggle_pin(a)
		}
		_ = cut_right(&row, dp(a, 6))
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
	_ = cut_right(&row, dp(a, 6))
	filter := cut_right(&row, icon)
	event_filter_button(a, {filter.x, centre_y, icon, icon})
	if zoom > timeline.MIN_ZOOM {
		_ = cut_right(&row, dp(a, 4))
		fit_w := button_width(a, "Fit", .None, .Ghost)
		fit := cut_right(&row, fit_w)
		if button(a, id_of("dock.fit"), {fit.x, centre_y, fit.width, icon}, "Fit", .Ghost, tooltip = "Fit (0)") {
			timeline_fit(a)
		}
	}
	if i := services_current_session(a); i >= 0 {
		session := a.sessions[i]
		_ = cut_right(&row, dp(a, 4))
		label := "Session"
		session_w := button_width(a, label, .None, .Ghost)
		at := cut_right(&row, session_w)
		tip := fmt.tprintf(`Zoom to fit "%s" (Shift+0)`, session.title)
		if button(a, id_of("dock.fit_session"), {at.x, centre_y, at.width, icon}, label, .Ghost, tooltip = tip) {
			timeline_fit_session(a)
		}
	}
	// The hint gives way first when the status text needs the room (narrow windows, fullscreen overlay).
	_ = cut_right(&row, dp(a, 8))
	status := dock_status_text(a)
	hint := "Right-click to Start/End clip · Ctrl+Scroll to zoom"
	hint_w := text_width(a, hint, .Small)
	if text_width(a, status, .Small) + dp(a, 8) + hint_w <= row.width {
		text(a, cut_right(&row, hint_w), hint, .Small, pal.muted, .Right)
		_ = cut_right(&row, dp(a, 8))
	}
	text(a, row, status, .Small, pal.muted)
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

// dock_controls_row: play/pause, frame steps, Start clip, End clip, Add to Montage, Bookmark and the speed
// chips on the left; Open Editor, Copy to clipboard, the export quality picker and the hero Save Clip /
// Export Montage button on the right (6.1). When the row is too narrow (the 1120 DIP minimum window),
// it compacts step by step: the speed chips fold into one chip that cycles, Bookmark and Add to Montage
// become icons, then the right labels shorten; the quality picker keeps its "Quality: " prefix only when
// everything else fits at full size.
@(private = "file")
dock_controls_row :: proc(a: ^App, r: Rect) {
	row := r
	gap := dp(a, 5)
	h := row.height
	current_ms, has_current := viewer_current_ms(a)
	has_media := has_current || viewer_previewing(a)
	modal := modal_open(a)

	parts := len(a.montage.parts)
	hero_label, hero_short := "Save Clip", "Save Clip"
	if a.jobs.busy && (a.jobs.kind == .Export_Clip || a.jobs.kind == .Export_Montage) {
		verb := "Copying" if a.jobs.target == .Copy else "Exporting"
		hero_label = fmt.tprintf("%s... %d%%", verb, int(math.round(a.jobs.fraction * 100)))
		if a.jobs.fraction <= 0 && a.jobs.stage != "" {
			hero_label = a.jobs.stage
		}
		hero_short = hero_label
	} else if parts > 0 {
		total := montage.total_out_secs(a.montage)
		hero_label = fmt.tprintf("Export Montage (%.1fs)", total)
		hero_short = fmt.tprintf("Export (%.1fs)", total)
	}
	editor_label := fmt.tprintf("Open Editor (%d)", parts)
	editor_short := fmt.tprintf("Editor (%d)", parts)
	add_label := "Add to Montage"
	speeds := VIEWER_SPEEDS

	// Pick the least compact layout that fits.
	speeds_w, fold_w: f32
	for speed in speeds {
		label := fmt.tprintf("%gx", speed)
		speeds_w += button_width(a, label, .None, .Segment) + dp(a, 2)
		fold_w = max(fold_w, button_width(a, label, .Down))
	}
	// Play, two frame steps and the speaker button, with the gaps after them, and the Copy button with its
	// own.
	fixed := 4 * h + button_width(a, "Start clip") + button_width(a, "End clip") + 9 * gap + (h + gap)
	// The quality picker beside the hero button, with its gap. It shows just the compression's name unless
	// the row fits with its "Quality: " prefix too.
	quality_w := export_quality_width(a, true)
	fixed += quality_w + gap
	slider_w := dp(a, DOCK_VOLUME_SLIDER) + gap
	add_w := button_width(a, add_label, .Plus, .Primary)
	mark_w := button_width(a, "Bookmark", .Bookmark)
	editor_w: f32
	if parts > 0 {
		editor_w = gap + button_width(a, editor_label)
	}
	hero_w := button_width(a, hero_label, .Scissors, .Hero)
	hero_short_w := button_width(a, hero_short, .Scissors, .Hero)
	room := row.width - dp(a, 8)
	rest := add_w + mark_w + editor_w + hero_w
	fold_speeds := fixed + speeds_w + slider_w + rest > room
	speed_w := fold_w if fold_speeds else speeds_w
	fold_volume := fixed + speed_w + slider_w + rest > room
	volume_w := 0 if fold_volume else slider_w
	icon_mark := fixed + speed_w + volume_w + rest > room
	mark_used := h if icon_mark else mark_w
	icon_add := fixed + speed_w + volume_w + add_w + mark_used + editor_w + hero_w > room
	add_used := h if icon_add else add_w
	used := fixed + speed_w + volume_w + add_used + mark_used + editor_w + hero_w
	if used > room {
		hero_label, hero_w, editor_label = hero_short, hero_short_w, editor_short
	}
	quality_long_w := export_quality_width(a, false)
	quality_short := used + quality_long_w - quality_w > room
	if !quality_short {quality_w = quality_long_w}

	// Right group, from the right edge.
	hero_enabled := !jobs_busy(a) && (parts > 0 || range_valid(a)) && !modal
	hero := cut_right(&row, hero_w)
	if button(a, id_of("dock.export"), hero, hero_label, .Hero, .Scissors, hero_enabled, tooltip = "Ctrl+S") {
		jobs_export_current(a, .Save)
	}
	_ = cut_right(&row, gap)
	export_quality_button(a, id_of("dock.quality"), cut_right(&row, quality_w), quality_short, !modal)
	_ = cut_right(&row, gap)
	copy_tip := "Copy montage to clipboard (Ctrl+C)" if parts > 0 else "Copy clip to clipboard (Ctrl+C)"
	if icon_button(a, id_of("dock.copy"), cut_right(&row, h), .Copy, copy_tip, hero_enabled) {
		jobs_export_current(a, .Copy)
	}
	if parts > 0 {
		_ = cut_right(&row, gap)
		editor_r := cut_right(&row, button_width(a, editor_label))
		if button(a, id_of("dock.open_editor"), editor_r, editor_label, enabled = !modal) {
			app_set_mode(a, .Editor)
		}
	}
	_ = cut_right(&row, dp(a, 8))

	// Left group; anything that no longer fits is left out rather than drawn over the right group.
	play_glyph: Glyph = .Pause if viewer_playing(a) else .Play
	play_tip := "Pause (Space)" if viewer_playing(a) else "Play (Space)"
	if icon_button(a, id_of("dock.play"), cut_left(&row, h), play_glyph, play_tip, has_media, .Normal) {
		viewer_toggle_play(a)
	}
	_ = cut_left(&row, gap)
	back_tip := "Previous frame (,)"
	if icon_button(a, id_of("dock.step_back"), cut_left(&row, h), .Step_Back, back_tip, has_media, .Normal) {
		viewer_step_frame(a, false)
	}
	_ = cut_left(&row, gap)
	next_tip := "Next frame (.)"
	next_r := cut_left(&row, h)
	if icon_button(a, id_of("dock.step_forward"), next_r, .Step_Forward, next_tip, has_media, .Normal) {
		viewer_step_frame(a, true)
	}
	_ = cut_left(&row, gap)
	dock_volume(a, &row, fold_volume)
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
	add_tip := "Add the clip range to the montage (M)"
	add_enabled := range_valid(a)
	if add_used <= row.width {
		add_r := cut_left(&row, add_used)
		add_id := id_of("dock.add_montage")
		clicked: bool
		if icon_add {
			clicked = icon_button(a, add_id, add_r, .Plus, add_tip, add_enabled, .Primary)
		} else {
			clicked = button(a, add_id, add_r, add_label, .Primary, .Plus, add_enabled, tooltip = add_tip)
		}
		if clicked {
			add_range_to_montage(a)
		}
		_ = cut_left(&row, gap)
	}
	mark_tip := "Bookmark at the playhead (B)"
	if mark_used <= row.width {
		mark_r := cut_left(&row, mark_used)
		mark_id := id_of("dock.bookmark")
		clicked: bool
		if icon_mark {
			clicked = icon_button(a, mark_id, mark_r, .Bookmark, mark_tip, true, .Normal)
		} else {
			clicked = button(a, mark_id, mark_r, "Bookmark", .Normal, .Bookmark, tooltip = mark_tip)
		}
		if clicked {
			services_add_bookmark(a, dock_bookmark_ms(a))
		}
		_ = cut_left(&row, gap * 2)
	}
	speed_tip := "Playback speed ([ / ])"
	if fold_speeds {
		// Too narrow for the chips: one button shows the current speed and opens the list of all of them.
		if fold_w <= row.width {
			speed_r := cut_left(&row, fold_w)
			label := fmt.tprintf("%gx", viewer_speed(a))
			id := id_of("dock.speed_menu")
			if button(a, id, speed_r, label, .Normal, .Down, selected = a.menu.speed_open, tooltip = speed_tip) {
				speed_menu_toggle(a, speed_r)
			}
			speed_menu_anchor(a, speed_r)
		}
		return
	}
	for speed, i in speeds {
		label := fmt.tprintf("%gx", speed)
		w := button_width(a, label, .None, .Segment)
		if w > row.width {
			break
		}
		chip := cut_left(&row, w)
		selected := viewer_speed(a) == speed
		if button(a, id_of("dock.speed", i), chip, label, .Segment, selected = selected, tooltip = speed_tip) {
			viewer_set_speed(a, speed)
		}
		_ = cut_left(&row, dp(a, 2))
	}
}

// DOCK_VOLUME_SLIDER is the inline volume slider's width in DIPs; VOLUME_WHEEL_STEP how many percent one
// wheel notch (or Arrow Up/Down) moves the volume.
DOCK_VOLUME_SLIDER :: 80
VOLUME_WHEEL_STEP :: 5

// volume_glyph is the speaker icon for the current level: muted or silent shows the muted speaker.
volume_glyph :: proc(a: ^App) -> Glyph {
	return .Mute if viewer_muted(a) || viewer_volume(a) == 0 else .Volume
}

// volume_slider_draw draws a 0-100 volume slider in `r` with the level in its tooltip; a click or drag sets
// the volume and the wheel over it moves it by VOLUME_WHEEL_STEP a notch. It records `r` for tests.
volume_slider_draw :: proc(a: ^App, id: Id, r: Rect) {
	value := f64(viewer_volume(a))
	if slider(a, id, r, &value, 0, 100, 1) {
		viewer_set_volume(a, int(math.round(value)))
	}
	tooltip_set(a, id, r, fmt.tprintf("Volume %d%%", viewer_volume(a)))
	if notches, _ := wheel_take(a, r); notches != 0 {
		viewer_set_volume(a, viewer_volume(a) + int(math.round(notches)) * VOLUME_WHEEL_STEP)
	}
	a.menu.volume_slider = r
}

// dock_volume draws the speaker button and, unless `folded`, the inline slider after it. The button mutes
// and unmutes; folded, it opens the volume popup instead. The wheel over the button moves the volume too.
@(private = "file")
dock_volume :: proc(a: ^App, row: ^Rect, folded: bool) {
	h := row.height
	a.menu.volume_slider = {}
	if h > row.width {
		return
	}
	icon_r := cut_left(row, h)
	tip := "Volume (Up / Down)" if folded else ("Unmute" if viewer_muted(a) else "Mute")
	selected := folded && a.menu.volume_open
	if icon_button(a, id_of("dock.volume"), icon_r, volume_glyph(a), tip, true, .Normal, selected) {
		if folded {
			volume_menu_toggle(a, icon_r)
		} else {
			viewer_toggle_mute(a)
		}
	}
	volume_menu_anchor(a, icon_r)
	if notches, _ := wheel_take(a, icon_r); notches != 0 {
		viewer_set_volume(a, viewer_volume(a) + int(math.round(notches)) * VOLUME_WHEEL_STEP)
	}
	slider_w := dp(a, DOCK_VOLUME_SLIDER)
	if folded || slider_w + dp(a, 5) > row.width {
		return
	}
	_ = cut_left(row, dp(a, 5))
	volume_slider_draw(a, id_of("dock.volume_slider"), cut_left(row, slider_w))
}
