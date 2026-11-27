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

// add_range_to_montage appends the clip range to the Editor as a part labelled by its round or its start
// clock (spec-buffer-ui 5.1); the range stays set. In fullscreen the right rail comes out briefly to show it.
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
	fullscreen_flash(a, .Right)
	notify(a, .Success, "Added clip to Editor")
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

// dock_meta_row: status text on the left; hint, with a current session Session, Fit, zoom out, zoom readout,
// zoom in, in fullscreen the timeline's pin, and fullscreen on the right (4.1).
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
	_ = cut_right(&row, dp(a, 8))
	if status := dock_status_text(a); status != "" {
		text(a, row, status, .Small, pal.muted)
	}
}

// dock_status_text: "<clock>" when there is footage, plus the clip length when the range is valid.
@(private = "file")
dock_status_text :: proc(a: ^App) -> string {
	status := ""
	if ms, ok := viewer_current_ms(a); ok {
		status = timeline_clock_text(ms)
	}
	if range_valid(a) {
		clip := timeline_duration_text(f64(a.buf.out_ms - a.buf.in_ms) / 1000)
		status = fmt.tprintf("%s · %s", status, clip) if status != "" else clip
	}
	return status
}

// dock_controls_row (6.1): on the left play/pause, back 5 s, the frame steps, forward 5 s, the volume and the
// playback speed; in the middle Bookmark, Play clip, Start clip, End clip, Copy clip and Export clip, which
// act on the clip range alone (the Editor exports its own clips), Copy clip and Export clip through the
// quality popup; on the right Add to Editor. The middle group is centred on the row, moving aside only for
// the left group. When the row is too narrow (the 1120 DIP minimum window) it compacts step by step
// (Dock_Fold), and whatever still does not fit on the left is left out rather than drawn over the middle.
@(private = "file")
dock_controls_row :: proc(a: ^App, r: Rect) {
	row := r
	gap := dp(a, 5)
	h := row.height
	current_ms, has_current := viewer_current_ms(a)
	has_media := has_current || viewer_previewing(a)
	modal := modal_open(a)

	export_label, export_short := "Export clip", "Export"
	if a.jobs.busy && a.jobs.kind == .Export_Clip {
		verb := "Copying" if a.jobs.target == .Copy else "Exporting"
		export_label = fmt.tprintf("%s... %d%%", verb, int(math.round(a.jobs.fraction * 100)))
		if a.jobs.fraction <= 0 && a.jobs.stage != "" {
			export_label = a.jobs.stage
		}
		export_short = export_label
	}
	slider_w := dp(a, 5) + dp(a, DOCK_VOLUME_SLIDER)
	group_gap := dp(a, 12)

	// The least folded layout that fits.
	fold: Dock_Fold
	left_w, middle_w, right_w: f32
	for f in Dock_Fold {
		fold = f
		skips := f32(0 if f >= .No_Skips else 2)
		left_w = (3 + skips) * h + (3 + skips) * gap + h
		if f < .Volume_Popup {left_w += slider_w}
		if f < .No_Speed {left_w += gap + dock_speed_width(a)}
		middle_w = 5 * gap
		if f >= .Icons {
			middle_w += 3 * h + button_width(a, export_short, .Scissors, .Hero)
			right_w = h
		} else {
			middle_w += button_width(a, "Bookmark", .Bookmark) + button_width(a, "Play clip", .Play)
			middle_w += button_width(a, "Copy clip", .Copy) + button_width(a, export_label, .Scissors, .Hero)
			right_w = button_width(a, "Add to Editor", .Plus, .Primary)
		}
		start, end := dock_range_labels(f)
		middle_w += button_width(a, start) + button_width(a, end)
		if left_w + middle_w + right_w + 2 * group_gap <= row.width {break}
	}

	// Right: Add to Editor.
	add_tip := "Add the clip range to the Editor (M)"
	add_enabled := range_valid(a) && !modal
	add_r := cut_right(&row, right_w)
	clicked: bool
	if fold >= .Icons {
		clicked = icon_button(a, id_of("dock.add_to_editor"), add_r, .Plus, add_tip, add_enabled, .Primary)
	} else {
		clicked = button(a, id_of("dock.add_to_editor"), add_r, "Add to Editor", .Primary, .Plus, add_enabled,
			tooltip = add_tip)
	}
	if clicked {add_range_to_montage(a)}
	_ = cut_right(&row, group_gap)

	// Left: transport, volume and speed.
	left := cut_left(&row, min(left_w, row.width))
	_ = cut_left(&row, group_gap)
	dock_transport(a, &left, fold, has_media)

	// Middle, centred on the whole row where the left group leaves room.
	x := clamp(math.round(r.x + (r.width - middle_w) / 2), row.x, max(row.x, row.x + row.width - middle_w))
	middle := Rect{x, row.y, middle_w, row.height}
	mark_tip := "Bookmark at the playhead (B)"
	if fold >= .Icons {
		if icon_button(a, id_of("dock.bookmark"), cut_left(&middle, h), .Bookmark, mark_tip, true, .Normal) {
			services_add_bookmark(a, dock_bookmark_ms(a))
		}
	} else {
		mark_r := cut_left(&middle, button_width(a, "Bookmark", .Bookmark))
		if button(a, id_of("dock.bookmark"), mark_r, "Bookmark", .Normal, .Bookmark, tooltip = mark_tip) {
			services_add_bookmark(a, dock_bookmark_ms(a))
		}
	}
	_ = cut_left(&middle, gap)
	play_tip := "Play the clip range from its start"
	play_enabled := has_current && range_valid(a) && !modal
	if fold >= .Icons {
		if icon_button(a, id_of("dock.play_clip"), cut_left(&middle, h), .Play, play_tip, play_enabled, .Normal) {
			viewer_play_clip(a)
		}
	} else {
		play_r := cut_left(&middle, button_width(a, "Play clip", .Play))
		if button(a, id_of("dock.play_clip"), play_r, "Play clip", .Normal, .Play, play_enabled,
			   tooltip = play_tip) {
			viewer_play_clip(a)
		}
	}
	_ = cut_left(&middle, gap)
	start, end := dock_range_labels(fold)
	start_tip := "Start clip at the playhead (I)"
	if button(a, id_of("dock.start_clip"), cut_left(&middle, button_width(a, start)), start,
		   enabled = has_current, tooltip = start_tip) {
		mark_in(a, current_ms)
	}
	_ = cut_left(&middle, gap)
	end_tip := "End clip at the playhead (O)"
	if button(a, id_of("dock.end_clip"), cut_left(&middle, button_width(a, end)), end,
		   enabled = has_current, tooltip = end_tip) {
		mark_out(a, current_ms)
	}
	_ = cut_left(&middle, gap)
	export_enabled := !jobs_busy(a) && range_valid(a) && !modal
	copy_tip := "Copy the clip to the clipboard (Ctrl+C)"
	copy_open := export_quality_showing(a, .Clip, .Copy)
	copy_r: Rect
	if fold >= .Icons {
		copy_r = cut_left(&middle, h)
		clicked = icon_button(a, id_of("dock.copy"), copy_r, .Copy, copy_tip, export_enabled, .Normal, copy_open)
	} else {
		copy_r = cut_left(&middle, button_width(a, "Copy clip", .Copy))
		clicked = button(a, id_of("dock.copy"), copy_r, "Copy clip", .Normal, .Copy, export_enabled, copy_open,
			copy_tip)
	}
	if clicked {export_quality_toggle(a, .Clip, .Copy)}
	export_quality_anchor(a, .Clip, .Copy, copy_r)
	_ = cut_left(&middle, gap)
	label := export_short if fold >= .Icons else export_label
	export_r := cut_left(&middle, button_width(a, label, .Scissors, .Hero))
	export_tip := "Export the clip (Ctrl+S)"
	export_open := export_quality_showing(a, .Clip, .Save)
	if button(a, id_of("dock.export"), export_r, label, .Hero, .Scissors, export_enabled, export_open,
		   export_tip) {
		export_quality_toggle(a, .Clip, .Save)
	}
	export_quality_anchor(a, .Clip, .Save, export_r)
}

// How far the dock's controls row is folded to fit, least first; each step keeps the ones before it.
@(private = "file")
Dock_Fold :: enum {
	// Everything at full size.
	None,
	// The volume slider folds into the speaker button's popup.
	Volume_Popup,
	// Bookmark, Copy clip and Add to Editor become icons, and Export clip becomes Export.
	Icons,
	// Start clip and End clip become Start and End.
	Short_Range,
	// The 5 second skips leave the row; the arrow keys still skip.
	No_Skips,
	// The playback speed leaves the row; [ and ] still change it.
	No_Speed,
}

// The Start clip and End clip buttons' labels at `fold`.
@(private = "file")
dock_range_labels :: proc(fold: Dock_Fold) -> (start, end: string) {
	if fold >= .Short_Range {return "Start", "End"}
	return "Start clip", "End clip"
}

// The speed button's width: its widest label, so a change of speed never shifts the row.
@(private = "file")
dock_speed_width :: proc(a: ^App) -> f32 {
	w: f32
	for speed in VIEWER_SPEEDS {
		w = max(w, button_width(a, fmt.tprintf("%gx", speed), .Gauge))
	}
	return w
}

// The dock's left group in `row`: play/pause, back 5 s, previous frame, next frame, forward 5 s (unless
// folded away), the volume and, unless folded away, the playback speed button, which shows the speed and
// opens the list of them.
@(private = "file")
dock_transport :: proc(a: ^App, row: ^Rect, fold: Dock_Fold, has_media: bool) {
	gap := dp(a, 5)
	h := row.height
	Step :: struct {
		id:    string,
		glyph: Glyph,
		tip:   string,
		skip:  bool,
	}
	play_glyph: Glyph = .Pause if viewer_playing(a) else .Play
	play_tip := "Pause (Space)" if viewer_playing(a) else "Play (Space)"
	steps := [?]Step {
		{"dock.play", play_glyph, play_tip, false},
		{"dock.back_5s", .Rewind, "Back 5 seconds (Left)", true},
		{"dock.step_back", .Step_Back, "Previous frame (,)", false},
		{"dock.step_forward", .Step_Forward, "Next frame (.)", false},
		{"dock.forward_5s", .Fast_Forward, "Forward 5 seconds (Right)", true},
	}
	for step, i in steps {
		if step.skip && fold >= .No_Skips {continue}
		if h > row.width {return}
		if icon_button(a, id_of(step.id), cut_left(row, h), step.glyph, step.tip, has_media, .Normal) {
			switch i {
			case 0:
				viewer_toggle_play(a)
			case 1:
				shortcuts_seek_by(a, -SEEK_STEP_MS)
			case 2:
				viewer_step_frame(a, false)
			case 3:
				viewer_step_frame(a, true)
			case 4:
				shortcuts_seek_by(a, SEEK_STEP_MS)
			}
		}
		_ = cut_left(row, gap)
	}
	dock_volume(a, row, fold >= .Volume_Popup)
	speed_w := dock_speed_width(a)
	if fold >= .No_Speed || gap + speed_w > row.width {return}
	_ = cut_left(row, gap)
	speed_r := cut_left(row, speed_w)
	label := fmt.tprintf("%gx", viewer_speed(a))
	tip := "Playback speed ([ / ])"
	if button(a, id_of("dock.speed_menu"), speed_r, label, .Normal, .Gauge, selected = a.menu.speed_open,
		   tooltip = tip) {
		speed_menu_toggle(a, speed_r)
	}
	speed_menu_anchor(a, speed_r)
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
