package main

import "core:fmt"
import "core:log"
import "core:math"
import "clipmos:appicon"
import "cosmos:host"
import "cosmos:platform"
import "cosmos:render"
import "cosmos:ui"

// Topbar metrics in DIPs (spec-buffer-ui 1).
TOPBAR_PAD :: 8
TOPBAR_GAP :: 7
TOPBAR_RIGHT_GAP :: 7
TOPBAR_PILL_GAP :: 10
TOPBAR_WIN_GAP :: 8
TOPBAR_WIN_PAD :: 5
TOPBAR_WIN_BTN_W :: 28
TOPBAR_WIN_BTN_GAP :: 2
TOPBAR_CONTROL :: 26
TOPBAR_BRAND_ICON :: 16
TOPBAR_BRAND_GAP :: 6
TOPBAR_BRAND_INSET :: 6
// The GSI pill shows ok only while packets keep arriving (spec-buffer-ui 10.6).
TOPBAR_GSI_FRESH_MS :: 30_000
// The app icon at every size tools/make_icon.ps1 renders, one PNG each.
@(private = "file")
TOPBAR_ICON_FILE :: #load("../assets/clipmos.ico")
// The texture keys of the app icon, one per size by its side in pixels; image_upload keys keep the top two
// bits clear.
@(private = "file")
TOPBAR_ICON_KEY :: u64(0x0042_5241_4e44_0000)

// Topbar caption-drag geometry recorded each frame for Win32 WM_NCHITTEST (native drag, Aero Snap,
// and double-click maximize/restore) and verified by tests.
Topbar_Hit :: struct {
	active:     bool,
	drag_zone:  Rect,
	pills:      [4]Rect,
	pill_count: int,
}

// `icon_failed` stops retrying an icon that would not decode. Everything else the topbar shows comes from the
// config, snapshot and GSI status.
Topbar :: struct {
	icon_failed: bool,
	mode_slide:  ui.Motion,
	hit:         Topbar_Hit,
}

// Whether client pixel `(x, y)` lies in the topbar's open caption-drag space (outside all pills and
// not occluded by fullscreen, a popup, or a modal). Contextless so Win32 WM_NCHITTEST can call it.
topbar_is_drag_point :: proc "contextless" (a: ^App, x, y: f32) -> bool {
	if a == nil || a.fullscreen.on || a.ui.popup != 0 || a.ui.modal_count > 0 {return false}
	h := a.topbar.hit
	if !h.active {return false}
	if x < h.drag_zone.x ||
	   y < h.drag_zone.y ||
	   x >= h.drag_zone.x + h.drag_zone.width ||
	   y >= h.drag_zone.y + h.drag_zone.height {
		return false
	}
	for r in h.pills[:h.pill_count] {
		if x >= r.x && y >= r.y && x < r.x + r.width && y < r.y + r.height {return false}
	}
	return true
}

@(private = "file")
Topbar_Menu_Item :: enum {
	Update,
	Restart,
	Quit,
}

/*
The floating merged topbar & titlebar: three frosted-glass capsules for app controls plus a compact 4th
capsule on the far right for Minimize / Maximize / Close. Any open ambient space between or above the
capsules drags the window (and double-clicks to maximize/restore). Narrow windows fold the app controls
into one capsule while keeping the window controls capsule separate on the right.
*/
topbar_draw :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	h := dp(a, TOPBAR_CONTROL)
	y := r.y + math.round((r.height - h) / 2)
	pad_x := dp(a, TOPBAR_PAD)
	gap := dp(a, TOPBAR_GAP)
	right_gap := dp(a, TOPBAR_RIGHT_GAP)
	pill_gap := dp(a, TOPBAR_PILL_GAP)
	win_gap := dp(a, TOPBAR_WIN_GAP)

	// Register the open drag zone behind the capsules first so clicks on any capsule win. On Windows,
	// WM_NCHITTEST returns HTCAPTION here for native dragging, Aero Snap, and double-click maximize /
	// restore; this fallback keeps double-click working on the headless platform as well.
	drag_zone := Rect{0, 0, f32(a.width), r.y + r.height + dp(a, ISLAND_GAP)}
	drag := interact(a, id_of("topbar.drag"), drag_zone)
	if drag.double_clicked {
		platform.window_caption_action(&a.desktop, a.window, .Maximize)
	}

	win_pad := dp(a, TOPBAR_WIN_PAD)
	win_btn_w := dp(a, TOPBAR_WIN_BTN_W)
	win_btn_gap := dp(a, TOPBAR_WIN_BTN_GAP)
	win_w := win_pad * 2 + win_btn_w * 3 + win_btn_gap * 2
	win_pill := Rect{r.x + r.width - win_w, r.y, win_w, r.height}
	app_r := Rect{r.x, r.y, max(0, r.width - win_w - win_gap), r.height}

	tb := &a.topbar
	icon := dp(a, TOPBAR_BRAND_ICON)
	icon_gap, inset := dp(a, TOPBAR_BRAND_GAP), dp(a, TOPBAR_BRAND_INSET)
	brand_w := text_width(a, "Clipmos", .Strong)
	brand_btn_w := inset + icon + icon_gap + brand_w + inset
	editor_label := fmt.tprintf("Editor (%d)", len(a.montage.parts))
	buffer_w := button_width(a, "Buffer", .None, .Segment)
	seg_w := segment_pair_width(a, buffer_w, button_width(a, editor_label, .None, .Segment))
	left_w := pad_x + brand_btn_w + gap + seg_w + pad_x

	snapshot := services_snapshot(a)
	auto_label := "Auto"
	if a.config.auto_record && snapshot != nil && snapshot.detected_game != "" {
		auto_label = fmt.tprintf("Auto: %s", snapshot.detected_game)
	}
	auto_w := button_width(a, auto_label, .Gamepad)
	connected := snapshot != nil && snapshot.obs.connected
	recording := connected && snapshot.obs.recording
	obs_dot := Dot.Ok if connected else Dot.Muted
	if recording {obs_dot = .Danger}
	obs_label := "OBS"
	obs_w := pill_width(a, obs_label)
	record_label, record_glyph, record_kind := "Record", Glyph.Record, Button_Kind.Primary
	if recording {
		record_label = fmt.tprintf("Stop %s", snapshot.obs.record_timecode)
		record_glyph, record_kind = .Stop, .Danger
	}
	record_w := button_width(a, record_label, record_glyph, record_kind)
	center_w := pad_x + auto_w + gap + obs_w + gap + record_w + pad_x

	status := services_gsi_status(a)
	gsi_fresh := status.last_packet_ms > 0 && a.now_ms - status.last_packet_ms < TOPBAR_GSI_FRESH_MS
	gsi_dot := Dot.Muted
	gsi_label := ""
	switch {
	case status.bind_error != "":
		gsi_label, gsi_dot = "CS2 error", .Danger
	case status.current_map != "":
		gsi_label = status.current_map
		gsi_dot = .Ok if gsi_fresh else .Warning
	case gsi_fresh:
		gsi_label, gsi_dot = "CS2", .Ok
	}
	gsi_pad := dp(a, 4)
	gsi_w: f32
	right_w := pad_x + h + right_gap + h + pad_x
	if gsi_label != "" {
		gsi_w = gsi_pad + dot_label_width(a, gsi_label) + gsi_pad
		right_w += gsi_w + right_gap
	}

	split := left_w + pill_gap + center_w + pill_gap + right_w <= app_r.width
	left_x, center_x, right_x: f32
	if split {
		left_pill := Rect{app_r.x, app_r.y, left_w, app_r.height}
		right_pill := Rect{app_r.x + app_r.width - right_w, app_r.y, right_w, app_r.height}
		ideal_center := r.x + math.round((r.width - center_w) / 2)
		min_center := left_pill.x + left_pill.width + pill_gap
		max_center := right_pill.x - pill_gap - center_w
		center_pill := Rect{clamp(ideal_center, min_center, max_center), app_r.y, center_w, app_r.height}
		glass_island(a, left_pill, ui.pill_radius(left_pill))
		glass_island(a, center_pill, ui.pill_radius(center_pill))
		glass_island(a, right_pill, ui.pill_radius(right_pill))
		_ = interact(a, id_of("topbar.pill.left"), left_pill)
		_ = interact(a, id_of("topbar.pill.center"), center_pill)
		_ = interact(a, id_of("topbar.pill.right"), right_pill)
		tb.hit = {
			active     = true,
			drag_zone  = drag_zone,
			pills      = {left_pill, center_pill, right_pill, win_pill},
			pill_count = 4,
		}
		left_x = left_pill.x + pad_x
		center_x = center_pill.x + pad_x
		right_x = right_pill.x + pad_x
	} else {
		glass_island(a, app_r, ui.pill_radius(app_r))
		_ = interact(a, id_of("topbar.pill.unified"), app_r)
		tb.hit = {
			active     = true,
			drag_zone  = drag_zone,
			pills      = {app_r, win_pill, {}, {}},
			pill_count = 2,
		}
		left_x = app_r.x + pad_x
		center_x = left_x + brand_btn_w + gap + seg_w + gap
		right_x = app_r.x + app_r.width - right_w + pad_x
	}

	topbar_window_controls(a, win_pill, y, h, win_pad, win_btn_w, win_btn_gap)

	x := left_x
	brand := Rect{x, y, brand_btn_w, h}
	brand_id := id_of("topbar.brand")
	brand_clicked, face, _ := button_face(a, brand_id, brand, .Ghost, selected = popup_is_open(a, brand_id))
	if brand_clicked {popup_toggle(a, brand_id)}
	topbar_icon_draw(a, {face.x + inset, math.round(face.y + (face.height - icon) / 2), icon, icon})
	text(a, {face.x + inset + icon + icon_gap, face.y, brand_w, face.height}, "Clipmos", .Strong, pal.text)
	x += brand_btn_w + gap

	pick_buf, pick_ed := segment_pair(
		a,
		{x, y, seg_w, h},
		buffer_w,
		&tb.mode_slide,
		a.mode == .Editor,
		id_of("topbar.mode.buffer"),
		id_of("topbar.mode.editor"),
		"Buffer",
		editor_label,
	)
	if pick_buf && a.mode != .Buffer {app_set_mode(a, .Buffer)}
	if pick_ed && a.mode != .Editor {app_set_mode(a, .Editor)}

	x = center_x
	auto_tip := "Auto-record rolling buffer whenever a watched game runs"
	auto_clicked := button(
		a,
		id_of("topbar.auto"),
		{x, y, auto_w, h},
		auto_label,
		.Normal,
		.Gamepad,
		selected = a.config.auto_record,
		tooltip = auto_tip,
	)
	if auto_clicked {
		services_set_auto(a, !a.config.auto_record)
	}
	x += auto_w + gap

	obs_tip := "Disconnect OBS" if connected else "Connect OBS"
	if snapshot != nil && snapshot.obs.last_error != "" {obs_tip = snapshot.obs.last_error}
	obs_r := Rect{x, y, obs_w, h}
	obs_clicked, obs_face, obs_ink := button_face(
		a,
		id_of("topbar.connect"),
		obs_r,
		.Normal,
		enabled = services_recorder_running(a),
		tooltip = obs_tip,
	)
	dot_label(a, obs_face, obs_label, obs_dot, obs_ink)
	if obs_clicked {
		services_connect_toggle(a)
	}
	x += obs_w + gap

	if button(a, id_of("topbar.record"), {x, y, record_w, h}, record_label, record_kind, record_glyph,
		   enabled = connected) {
		services_record_toggle(a)
	}

	x = right_x
	if gsi_label != "" {
		gsi_r := Rect{x, y, gsi_w, h}
		if status.bind_error != "" {tooltip_set(a, id_of("topbar.gsi"), gsi_r, status.bind_error)}
		dot_label(a, rect_inset(gsi_r, gsi_pad, 0), gsi_label, gsi_dot, pal.muted)
		x += gsi_w + right_gap
	}

	event_filter_button(a, {x, y, h, h})
	x += h + right_gap

	if icon_button(a, id_of("topbar.settings"), {x, y, h, h}, .Gear, "Settings") {
		settings_open(a)
	}
}

@(private = "file")
topbar_window_controls :: proc(a: ^App, pill: Rect, y, h, pad, btn_w, btn_gap: f32) {
	pal := palette(a)
	glass_island(a, pill, ui.pill_radius(pill))
	_ = interact(a, id_of("topbar.pill.window"), pill)
	maximized := platform.window_maximized(&a.desktop, a.window)
	x := pill.x + pad
	buttons := [3]struct {
		id:     string,
		action: platform.Caption_Button,
		tip:    string,
	} {
		{"topbar.win.min", .Minimize, "Minimize"},
		{"topbar.win.max", .Maximize, "Restore" if maximized else "Maximize"},
		{"topbar.win.close", .Close, "Close"},
	}
	for b in buttons {
		r := Rect{x, y, btn_w, h}
		x += btn_w + btn_gap
		hit := interact(a, id_of(b.id), r, .Hand)
		if hit.hovered {
			tooltip_set(a, id_of(b.id), r, b.tip)
			if b.action == .Close {
				fill(a, r, pal.danger, ui.pill_radius(r))
			} else {
				fill(a, r, color_alpha(pal.text, HOVER_FILL_ALPHA), ui.pill_radius(r))
			}
		}
		ink := pal.accent_text if (b.action == .Close && hit.hovered) else (pal.text if hit.hovered else pal.muted)
		topbar_caption_glyph(a, b.action, maximized, r, ink)
		if hit.clicked {
			platform.window_caption_action(&a.desktop, a.window, b.action)
		}
	}
}

@(private = "file")
topbar_caption_glyph :: proc(
	a: ^App,
	action: platform.Caption_Button,
	maximized: bool,
	r: Rect,
	ink: [4]f32,
) {
	cx := math.round(r.x + r.width / 2)
	cy := math.round(r.y + r.height / 2)
	t := max(1, dp(a, 1.25))
	switch action {
	case .Minimize:
		s := dp(a, 9)
		line_h(a, cx - s / 2, cx + s / 2, cy, ink, t)
	case .Maximize:
		if maximized {
			s := dp(a, 7.5)
			back := Rect{cx - s / 2 + dp(a, 1.5), cy - s / 2 - dp(a, 1.5), s, s}
			front := Rect{cx - s / 2 - dp(a, 1), cy - s / 2 + dp(a, 1), s, s}
			stroke(a, back, color_alpha(ink, 0.7), dp(a, 1.5), t)
			stroke(a, front, ink, dp(a, 1.5), t)
		} else {
			s := dp(a, 8.5)
			box := Rect{cx - s / 2, cy - s / 2, s, s}
			stroke(a, box, ink, dp(a, 1.5), t)
		}
	case .Close:
		s := dp(a, 12)
		glyph_draw(a, .Close, {cx - s / 2, cy - s / 2, s, s}, ink)
	}
}

// Uploaded the first time it shows.
@(private = "file")
topbar_icon_draw :: proc(a: ^App, r: Rect) {
	tb := &a.topbar
	if tb.icon_failed {return}
	entry, ok := appicon.pick(TOPBAR_ICON_FILE, int(r.width))
	key := TOPBAR_ICON_KEY | u64(entry.side)
	if ok && !render.image_known(a.device, key) {
		pixels: []u8
		pixels, ok = appicon.decode(entry, context.temp_allocator)
		if ok {render.image_upload(a.device, key, entry.side, entry.side, pixels)}
	}
	if !ok {
		log.error("the app icon in assets/clipmos.ico does not decode")
		tb.icon_failed = true
		return
	}
	_ = render.push_image(&a.list, {rect = r, uv = {0, 0, 1, 1}, key = key})
}

/*
Draws the open app menu under the brand button: Update, which installs the latest release while Clipmos runs
(update.odin) and reads Updating… until it finishes; Restart, which quits and starts the installed Clipmos
again; and Quit. A click chooses and closes; the popup closes as every popup does (popup_begin).
*/
topbar_menu_draw :: proc(a: ^App) {
	labels := [Topbar_Menu_Item]string {
		.Update  = update_running(a) ? "Updating…" : "Update",
		.Restart = "Restart",
		.Quit    = "Quit",
	}
	width := dp(a, TOPBAR_MENU_MIN_WIDTH)
	for label in labels {width = max(width, menu_width(a, label))}
	panel, open := popup_begin(a, id_of("topbar.brand"), {width, menu_height(a, len(labels))})
	if !open {return}
	defer popup_end(a)
	rows := menu_rows(a, panel)
	for label, item in labels {
		if !menu_row(a, id_of("topbar.menu.item", int(item)), &rows, label) {continue}
		popup_close(a)
		switch item {
		case .Update:
			update_start(a)
		case .Restart:
			host.restart(&a.run)
		case .Quit:
			host.quit(&a.run)
		}
		return
	}
}

// In DIPs.
@(private = "file")
TOPBAR_MENU_MIN_WIDTH :: 120
