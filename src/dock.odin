package main

// The timeline dock under the viewer (spec-buffer-ui 2.3): a meta row with the playhead status and zoom
// controls, the timeline viewport, and the controls row with transport, clip range, speed and export. Its
// buttons run Buffer actions (buffer_actions.odin).

import "core:fmt"
import "core:math"
import "cosmos:ui"

// The dock's rows top to bottom, in DIPs: padding, meta row, gap, timeline viewport, gap, controls row,
// padding; the rows sit DOCK_PAD_X in from the sides.
@(private = "file")
DOCK_PAD_TOP :: 7
@(private = "file")
DOCK_META :: 17
@(private = "file")
DOCK_ROW_GAP :: 6
@(private = "file")
DOCK_VIEWPORT :: 56
@(private = "file")
DOCK_CONTROLS :: 26
@(private = "file")
DOCK_PAD_BOTTOM :: 10
@(private = "file")
DOCK_PAD_X :: 10

// dock_height is the dock's height in pixels: the sum of its rows.
dock_height :: proc(a: ^App) -> f32 {
	rows :: DOCK_PAD_TOP + DOCK_META + DOCK_ROW_GAP + DOCK_VIEWPORT + DOCK_ROW_GAP + DOCK_CONTROLS
	return dp(a, rows + DOCK_PAD_BOTTOM)
}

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
	_ = cut_top(&inner, dp(a, DOCK_PAD_TOP))
	_ = cut_bottom(&inner, dp(a, DOCK_PAD_BOTTOM))
	inner = rect_inset(inner, dp(a, DOCK_PAD_X), 0)
	meta := cut_top(&inner, dp(a, DOCK_META))
	_ = cut_top(&inner, dp(a, DOCK_ROW_GAP))
	viewport := cut_top(&inner, dp(a, DOCK_VIEWPORT))
	_ = cut_top(&inner, dp(a, DOCK_ROW_GAP))
	controls := cut_top(&inner, dp(a, DOCK_CONTROLS))
	dock_meta_row(a, meta)
	timeline_draw(a, viewport)
	dock_controls_row(a, controls)
}

// dock_icon_action draws `action` as an icon button in `r` and runs it when clicked.
@(private = "file")
dock_icon_action :: proc(
	a: ^App,
	id: string,
	r: Rect,
	action: Buffer_Action,
	kind: Button_Kind = .Ghost,
	selected := false,
) -> bool {
	info := buffer_action_info(a, action)
	enabled := buffer_action_enabled(a, action)
	clicked := icon_button(a, id_of(id), r, info.glyph, buffer_action_tip(a, action), enabled, kind, selected)
	if clicked {buffer_action_run(a, action)}
	return clicked
}

// dock_button_action draws `action` as a button labelled `label` (with its glyph unless `glyph` is false) in
// `r` and runs it when clicked.
@(private = "file")
dock_button_action :: proc(
	a: ^App,
	id: string,
	r: Rect,
	action: Buffer_Action,
	label: string,
	kind: Button_Kind = .Normal,
	glyph := true,
	selected := false,
) -> bool {
	info := buffer_action_info(a, action)
	enabled := buffer_action_enabled(a, action)
	g := info.glyph if glyph else .None
	clicked := button(a, id_of(id), r, label, kind, g, enabled, selected, buffer_action_tip(a, action))
	if clicked {buffer_action_run(a, action)}
	return clicked
}

// dock_meta_row: status text on the left; with a current session Session, Fit, zoom out, zoom readout,
// zoom in, in fullscreen the timeline's pin, and fullscreen on the right (4.1).
@(private = "file")
dock_meta_row :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	row := r
	zoom := a.timeline.view.zoom
	icon := dp(a, 18)
	centre_y := row.y + (row.height - icon) / 2
	square :: proc(r: Rect, y, size: f32) -> Rect {return {r.x, y, size, size}}
	dock_icon_action(a, "dock.fullscreen", square(cut_right(&row, icon), centre_y, icon), .Fullscreen)
	_ = cut_right(&row, dp(a, 6))
	if app_fullscreen(a) {
		pin := square(cut_right(&row, icon), centre_y, icon)
		pinned := fullscreen_dock_pinned(a)
		tip := "Unpin timeline" if pinned else "Pin timeline"
		if icon_button(a, id_of("dock.pin"), pin, .Pin, tip, !modal_open(a), selected = pinned) {
			fullscreen_toggle_pin(a)
		}
		_ = cut_right(&row, dp(a, 6))
	}
	dock_icon_action(a, "dock.zoom_in", square(cut_right(&row, icon), centre_y, icon), .Zoom_In)
	readout := cut_right(&row, dp(a, 32))
	text(a, readout, fmt.tprintf("%.1fx", zoom), .Small, pal.muted, .Center)
	dock_icon_action(a, "dock.zoom_out", square(cut_right(&row, icon), centre_y, icon), .Zoom_Out)
	_ = cut_right(&row, dp(a, 6))
	if buffer_action_enabled(a, .Fit) {
		_ = cut_right(&row, dp(a, 4))
		label := BUFFER_ACTIONS[.Fit].label
		fit := cut_right(&row, button_width(a, label, .None, .Ghost))
		dock_button_action(a, "dock.fit", {fit.x, centre_y, fit.width, icon}, .Fit, label, .Ghost, false)
	}
	if sessions_current(a) >= 0 {
		_ = cut_right(&row, dp(a, 4))
		label := BUFFER_ACTIONS[.Fit_Session].label
		at := cut_right(&row, button_width(a, label, .None, .Ghost))
		at_r := Rect{at.x, centre_y, at.width, icon}
		dock_button_action(a, "dock.fit_session", at_r, .Fit_Session, label, .Ghost, false)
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
		clip := range_length_text(a)
		status = fmt.tprintf("%s · %s", status, clip) if status != "" else clip
	}
	return status
}

// The dock's transport buttons, left to right; DOCK_SKIPS are the ones Dock_Fold.No_Skips leaves out.
@(private = "file")
DOCK_TRANSPORT :: [?]Buffer_Action{.Play_Pause, .Back_5s, .Step_Back, .Step_Forward, .Forward_5s}
@(private = "file")
DOCK_SKIPS :: bit_set[Buffer_Action]{.Back_5s, .Forward_5s}

// dock_controls_row (6.1): on the left the transport, the volume and the playback speed; in the middle
// Bookmark, Play clip, Start clip, End clip, Copy clip and Export clip, which act on the clip range alone
// (the Editor exports its own clips), Copy clip and Export clip through the quality popup; on the right Add
// to Editor. The middle group is centred on the row, moving aside only for the left group. When the row is
// too narrow (the 1120 DIP minimum window) it compacts step by step (Dock_Fold), and whatever still does not
// fit on the left is left out rather than drawn over the middle.
@(private = "file")
dock_controls_row :: proc(a: ^App, r: Rect) {
	row := r
	gap := dp(a, 5)
	h := row.height
	actions := &BUFFER_ACTIONS

	export_label, export_short := actions[.Export_Clip].label, "Export"
	if job := jobs_status(a); job.kind == .Export_Clip {
		verb := "Copying" if job.target == .Copy else "Exporting"
		export_label = fmt.tprintf("%s... %d%%", verb, int(math.round(job.fraction * 100)))
		if job.fraction <= 0 && job.stage != "" {
			export_label = job.stage
		}
		export_short = export_label
	}
	slider_w := volume_slider_room(a)
	group_gap := dp(a, 12)
	middle_icons := [?]Buffer_Action{.Bookmark, .Play_Clip, .Copy_Clip}

	// The least folded layout that fits.
	fold: Dock_Fold
	left_w, middle_w, right_w: f32
	for f in Dock_Fold {
		fold = f
		buttons := len(DOCK_TRANSPORT) - (card(DOCK_SKIPS) if f >= .No_Skips else 0)
		left_w = f32(buttons) * (h + gap) + h
		if f < .Volume_Popup {left_w += slider_w}
		if f < .No_Speed {left_w += gap + dock_speed_width(a)}
		middle_w = f32(len(middle_icons) + 2) * gap
		if f >= .Icons {
			middle_w += f32(len(middle_icons)) * h + button_width(a, export_short, .Scissors, .Hero)
			right_w = h
		} else {
			for action in middle_icons {
				middle_w += button_width(a, actions[action].label, actions[action].glyph)
			}
			middle_w += button_width(a, export_label, .Scissors, .Hero)
			right_w = button_width(a, actions[.Add_To_Editor].label, .Plus, .Primary)
		}
		start, end := dock_range_labels(f)
		middle_w += button_width(a, start) + button_width(a, end)
		if left_w + middle_w + right_w + 2 * group_gap <= row.width {break}
	}

	add_r := cut_right(&row, right_w)
	if fold >= .Icons {
		dock_icon_action(a, "dock.add_to_editor", add_r, .Add_To_Editor, .Primary)
	} else {
		dock_button_action(a, "dock.add_to_editor", add_r, .Add_To_Editor, actions[.Add_To_Editor].label, .Primary)
	}
	_ = cut_right(&row, group_gap)

	left := cut_left(&row, min(left_w, row.width))
	_ = cut_left(&row, group_gap)
	dock_transport(a, &left, fold)

	// Middle, centred on the whole row where the left group leaves room.
	x := clamp(math.round(r.x + (r.width - middle_w) / 2), row.x, max(row.x, row.x + row.width - middle_w))
	middle := Rect{x, row.y, middle_w, row.height}
	if fold >= .Icons {
		dock_icon_action(a, "dock.bookmark", cut_left(&middle, h), .Bookmark, .Normal)
		_ = cut_left(&middle, gap)
		dock_icon_action(a, "dock.play_clip", cut_left(&middle, h), .Play_Clip, .Normal)
	} else {
		label := actions[.Bookmark].label
		mark_r := cut_left(&middle, button_width(a, label, .Bookmark))
		dock_button_action(a, "dock.bookmark", mark_r, .Bookmark, label)
		_ = cut_left(&middle, gap)
		label = actions[.Play_Clip].label
		dock_button_action(a, "dock.play_clip", cut_left(&middle, button_width(a, label, .Play)), .Play_Clip, label)
	}
	_ = cut_left(&middle, gap)
	start, end := dock_range_labels(fold)
	start_r := cut_left(&middle, button_width(a, start))
	dock_button_action(a, "dock.start_clip", start_r, .Start_Clip, start, glyph = false)
	_ = cut_left(&middle, gap)
	end_r := cut_left(&middle, button_width(a, end))
	dock_button_action(a, "dock.end_clip", end_r, .End_Clip, end, glyph = false)
	_ = cut_left(&middle, gap)
	copy_open := export_quality_showing(a, .Clip, .Copy)
	copy_r: Rect
	if fold >= .Icons {
		copy_r = cut_left(&middle, h)
		dock_icon_action(a, export_quality_anchor(.Clip, .Copy), copy_r, .Copy_Clip, .Normal, copy_open)
	} else {
		label := actions[.Copy_Clip].label
		copy_r = cut_left(&middle, button_width(a, label, .Copy))
		copy_id := export_quality_anchor(.Clip, .Copy)
		dock_button_action(a, copy_id, copy_r, .Copy_Clip, label, selected = copy_open)
	}
	_ = cut_left(&middle, gap)
	label := export_short if fold >= .Icons else export_label
	export_r := cut_left(&middle, button_width(a, label, .Scissors, .Hero))
	export_open := export_quality_showing(a, .Clip, .Save)
	export_id := export_quality_anchor(.Clip, .Save)
	dock_button_action(a, export_id, export_r, .Export_Clip, label, .Hero, selected = export_open)
}

// How far the dock's controls row is folded to fit, least first; each step keeps the ones before it.
@(private = "file")
Dock_Fold :: enum {
	// Everything at full size.
	None,
	// The volume slider folds into the speaker button's popup.
	Volume_Popup,
	// Bookmark, Play clip, Copy clip and Add to Editor become icons, and Export clip becomes Export.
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
	return BUFFER_ACTIONS[.Start_Clip].label, BUFFER_ACTIONS[.End_Clip].label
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

// The dock's left group in `row`: the transport (the skips unless folded away), the volume and, unless
// folded away, the playback speed button, which shows the speed and opens the list of them.
@(private = "file")
dock_transport :: proc(a: ^App, row: ^Rect, fold: Dock_Fold) {
	gap := dp(a, 5)
	h := row.height
	ids := #partial [Buffer_Action]string {
		.Play_Pause   = "dock.play",
		.Back_5s      = "dock.back_5s",
		.Step_Back    = "dock.step_back",
		.Step_Forward = "dock.step_forward",
		.Forward_5s   = "dock.forward_5s",
	}
	for action in DOCK_TRANSPORT {
		if action in DOCK_SKIPS && fold >= .No_Skips {continue}
		if h > row.width {return}
		dock_icon_action(a, ids[action], cut_left(row, h), action, .Normal)
		_ = cut_left(row, gap)
	}
	volume_control_draw(a, .Viewer, row, fold >= .Volume_Popup)
	speed_w := dock_speed_width(a)
	if fold >= .No_Speed || gap + speed_w > row.width {return}
	_ = cut_left(row, gap)
	speed_r := cut_left(row, speed_w)
	label := fmt.tprintf("%gx", viewer_speed(a))
	actions := &BUFFER_ACTIONS
	tip := fmt.tprintf("Playback speed (%s / %s)", actions[.Slower].hint, actions[.Faster].hint)
	speed_id := id_of(DOCK_SPEED)
	open := popup_is_open(a, speed_id)
	if button(a, speed_id, speed_r, label, .Normal, .Gauge, selected = open, tooltip = tip) {
		popup_toggle(a, speed_id)
	}
}

// The speed button's control, which anchors the speed popup.
@(private = "file")
DOCK_SPEED :: "dock.speed_menu"
// The speed popup's narrowest width, in DIPs.
@(private = "file")
DOCK_SPEED_MENU_MIN_WIDTH :: 96

// Whether a popup of the dock's is open (the speed, volume and quality popups, the timeline's menu or a
// group popover), which keeps the fullscreen dock out.
dock_popup_open :: proc(a: ^App) -> bool {
	controls := popup_is_open(a, id_of(DOCK_SPEED)) || volume_popup_open(a, .Viewer)
	quality := export_quality_showing(a, .Clip, .Copy) || export_quality_showing(a, .Clip, .Save)
	return controls || quality || timeline_menu_is_open(a) || timeline_group_open(a)
}

// Draws the dock's open popup over everything: the volume popup or the speed popup.
dock_popups_draw :: proc(a: ^App) {
	volume_popup_draw(a, .Viewer)
	dock_speed_menu_draw(a)
}

// The playback speed popup above the speed button: every speed, fastest at the top as the list opens upward,
// the current one checked. A click selects and closes.
@(private = "file")
dock_speed_menu_draw :: proc(a: ^App) {
	speeds := VIEWER_SPEEDS
	width := dp(a, DOCK_SPEED_MENU_MIN_WIDTH)
	for speed in speeds {width = max(width, menu_width(a, fmt.tprintf("%gx", speed), true))}
	panel, open := popup_begin(a, id_of(DOCK_SPEED), {width, menu_height(a, len(speeds))}, .Above)
	if !open {return}
	defer popup_end(a)
	rows := menu_rows(a, panel)
	current := viewer_speed(a)
	#reverse for speed, i in speeds {
		label := fmt.tprintf("%gx", speed)
		if !menu_check_row(a, id_of("speed_menu.item", i), &rows, label, speed == current) {continue}
		popup_close(a)
		viewer_set_speed(a, speed)
		return
	}
}
