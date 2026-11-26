package main

import "core:fmt"
import "core:log"
import "core:math"
import "clipmos:appicon"
import "clipmos:timeline"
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
TOPBAR_SEGMENT_PAD :: 2
TOPBAR_BRAND_ICON :: 16
TOPBAR_BRAND_GAP :: 6
// The brand button's padding around the icon and name.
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

// The brand menu: open under `anchor`, the brand button, which the topbar reports every frame it draws it
// (`seen`); a topbar no longer drawn, as in fullscreen, closes it. `icon_failed` stops retrying an icon that
// would not decode. Everything else the topbar shows comes from the config, snapshot and GSI status.
Topbar :: struct {
	menu_open:   bool,
	menu_anchor: Rect,
	menu_seen:   bool,
	icon_failed: bool,
	mode_slide:  ui.Motion,
}

@(private = "file")
Topbar_Menu_Item :: enum {
	Restart,
	Quit,
}

topbar_init :: proc(a: ^App) {}

topbar_destroy :: proc(a: ^App) {}

/*
The floating merged topbar & titlebar: three frosted-glass capsules for app controls plus a compact 4th
capsule on the far right for Minimize / Maximize / Close. Any open ambient space between or above the
capsules drags the window (and double-clicks to maximize/restore). Narrow windows fold the app controls
into one capsule while keeping the window controls capsule separate on the right.
*/
topbar_draw :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	live := !modal_open(a)
	h := dp(a, TOPBAR_CONTROL)
	y := r.y + math.round((r.height - h) / 2)
	pad_x := dp(a, TOPBAR_PAD)
	gap := dp(a, TOPBAR_GAP)
	right_gap := dp(a, TOPBAR_RIGHT_GAP)
	pill_gap := dp(a, TOPBAR_PILL_GAP)
	win_gap := dp(a, TOPBAR_WIN_GAP)

	// Register the open drag zone behind the capsules first so clicks on any capsule win.
	drag_zone := Rect{0, 0, f32(a.width), r.y + r.height}
	if live {
		drag := interact(a, id_of("topbar.drag"), drag_zone)
		if drag.double_clicked {
			platform.window_caption_action(&a.desktop, a.window, .Maximize)
		} else if drag.pressed {
			window_begin_drag(a)
		}
	}

	// Measure the 4th capsule: Minimize / Maximize / Close.
	win_pad := dp(a, TOPBAR_WIN_PAD)
	win_btn_w := dp(a, TOPBAR_WIN_BTN_W)
	win_btn_gap := dp(a, TOPBAR_WIN_BTN_GAP)
	win_w := win_pad * 2 + win_btn_w * 3 + win_btn_gap * 2
	win_pill := Rect{r.x + r.width - win_w, r.y, win_w, r.height}
	app_r := Rect{r.x, r.y, max(0, r.width - win_w - win_gap), r.height}

	// Measure the left pill: Brand + Buffer | Editor (N).
	tb := &a.topbar
	icon := dp(a, TOPBAR_BRAND_ICON)
	icon_gap, inset := dp(a, TOPBAR_BRAND_GAP), dp(a, TOPBAR_BRAND_INSET)
	brand_w := text_width(a, "Clipmos", .Strong)
	brand_btn_w := inset + icon + icon_gap + brand_w + inset
	seg_pad := dp(a, TOPBAR_SEGMENT_PAD)
	editor_label := fmt.tprintf("Editor (%d)", len(a.montage.parts))
	buffer_w := button_width(a, "Buffer", .None, .Segment)
	editor_w := button_width(a, editor_label, .None, .Segment)
	seg_w := buffer_w + editor_w + seg_pad * 3
	left_w := pad_x + brand_btn_w + gap + seg_w + pad_x

	// Measure the centre pill: Auto-Record + OBS status + Connect/Disconnect + Record/Stop.
	auto_label := "Auto: Off"
	if a.config.auto_record {
		game := a.has_snapshot ? a.snapshot.detected_game : ""
		auto_label = game != "" ? fmt.tprintf("Auto: %s", game) : "Auto: Armed"
	}
	auto_w := button_width(a, auto_label, .Gamepad)
	connected := a.has_snapshot && a.snapshot.obs.connected
	recording := connected && a.snapshot.obs.recording
	obs_label, obs_dot := "OBS Offline", Dot.Muted
	if recording {
		obs_label, obs_dot = fmt.tprintf("REC %s", a.snapshot.obs.record_timecode), .Danger
	} else if connected {
		obs_label, obs_dot = "OBS Ready", .Ok
	}
	obs_w := pill_width(a, obs_label, obs_dot)
	connect_label, connect_glyph := "Connect OBS", Glyph.Unplug
	if connected {connect_label, connect_glyph = "Disconnect", .Plug}
	connect_w := button_width(a, connect_label, connect_glyph)
	record_label, record_glyph, record_kind := "Record", Glyph.Record, Button_Kind.Primary
	if recording {record_label, record_glyph, record_kind = "Stop", .Stop, .Danger}
	record_w := button_width(a, record_label, record_glyph, record_kind)
	center_w := pad_x + auto_w + gap + obs_w + gap + connect_w + gap + record_w + pad_x

	// Measure the right pill: Buffer stats + CS2 GSI status + CS2 GSI installer + Settings gear.
	duration_buf: [16]u8
	total_secs, total_size, _ := services_rolling_totals(a)
	stats := fmt.tprintf(
		"%s / %dm · %s",
		timeline.format_duration(total_secs, duration_buf[:]),
		a.config.rolling_minutes,
		topbar_format_bytes(total_size),
	)
	stats_w := pill_width(a, stats, .None, .Film)
	status := a.gsi_status
	gsi_dot := Dot.Muted
	if status.last_packet_ms > 0 && a.now_ms - status.last_packet_ms < TOPBAR_GSI_FRESH_MS {
		gsi_dot = .Ok
	} else if status.listening {
		gsi_dot = .Warning
	}
	gsi_label: string
	if status.current_map != "" {
		gsi_label = fmt.tprintf("CS2: %s", status.current_map)
	} else {
		gsi_label = fmt.tprintf("GSI :%d", status.port != 0 ? status.port : a.config.gsi_port)
	}
	gsi_pill_w := pill_width(a, gsi_label, gsi_dot)
	gsi_w := button_width(a, "CS2 GSI", .Wrench)
	right_w := pad_x + stats_w + right_gap + gsi_pill_w + right_gap + gsi_w + right_gap + h + pad_x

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
		left_x = left_pill.x + pad_x
		center_x = center_pill.x + pad_x
		right_x = right_pill.x + pad_x
	} else {
		glass_island(a, app_r, ui.pill_radius(app_r))
		_ = interact(a, id_of("topbar.pill.unified"), app_r)
		left_x = app_r.x + pad_x
		center_x = left_x + brand_btn_w + gap + seg_w + gap
		right_x = app_r.x + app_r.width - right_w + pad_x
	}

	// Draw the 4th floating capsule: Minimize, Maximize/Restore, Close.
	topbar_window_controls(a, win_pill, y, h, win_pad, win_btn_w, win_btn_gap)

	// Left pill controls: Brand, Buffer | Editor (N).
	x := left_x
	brand := Rect{x, y, brand_btn_w, h}
	brand_clicked, face, _ := button_face(a, id_of("topbar.brand"), brand, .Ghost, selected = tb.menu_open)
	if brand_clicked && live {
		open := !tb.menu_open
		timeline_menu_close(a)
		a.export_quality.open = false
		tb.menu_open = open
	}
	tb.menu_anchor, tb.menu_seen = brand, true
	topbar_icon_draw(a, {face.x + inset, math.round(face.y + (face.height - icon) / 2), icon, icon})
	text(a, {face.x + inset + icon + icon_gap, face.y, brand_w, face.height}, "Clipmos", .Strong, pal.text)
	x += brand_btn_w + gap

	seg_rect := Rect{x, y, seg_w, h}
	buf_r := Rect{x + seg_pad, y + seg_pad, buffer_w, h - seg_pad * 2}
	ed_r := Rect{buf_r.x + buffer_w + seg_pad, y + seg_pad, editor_w, h - seg_pad * 2}
	pick_buf, pick_ed := segment_pair(
		a,
		seg_rect,
		buf_r,
		ed_r,
		&tb.mode_slide,
		a.mode == .Editor,
		id_of("topbar.mode.buffer"),
		id_of("topbar.mode.editor"),
		"Buffer",
		editor_label,
		live = live,
	)
	if pick_buf && a.mode != .Buffer {app_set_mode(a, .Buffer)}
	if pick_ed && a.mode != .Editor {app_set_mode(a, .Editor)}

	// Centre pill controls: Auto-Record, OBS status, Connect/Disconnect, Record/Stop.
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
	if auto_clicked && live {
		services_set_auto(a, !a.config.auto_record)
	}
	x += auto_w + gap

	obs_tip := a.has_snapshot ? a.snapshot.obs.last_error : ""
	pill(a, {x, y, obs_w, h}, obs_label, obs_dot, obs_tip)
	x += obs_w + gap

	if button(a, id_of("topbar.connect"), {x, y, connect_w, h}, connect_label, .Normal, connect_glyph,
		   enabled = a.recorder_running) && live {
		services_connect_toggle(a)
	}
	x += connect_w + gap

	if button(a, id_of("topbar.record"), {x, y, record_w, h}, record_label, record_kind, record_glyph,
		   enabled = connected) && live {
		services_record_toggle(a)
	}

	// Right pill controls: Buffer stats, CS2 GSI status, CS2 GSI install, Settings gear.
	x = right_x
	pill(a, {x, y, stats_w, h}, stats, .None, "", .Film)
	x += stats_w + right_gap

	pill(a, {x, y, gsi_pill_w, h}, gsi_label, gsi_dot, status.bind_error)
	x += gsi_pill_w + right_gap

	if button(a, id_of("topbar.gsi.install"), {x, y, gsi_w, h}, "CS2 GSI", .Normal, .Wrench,
		   tooltip = "Write CS2 GSI .cfg file") && live {
		services_install_gsi(a)
	}
	x += gsi_w + right_gap

	if icon_button(a, id_of("topbar.settings"), {x, y, h, h}, .Gear, "Settings") && live {
		settings_open(a)
	}
}

// Draws the compact 4th floating capsule holding Minimize, Maximize/Restore, and Close.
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
				fill(a, r, rail_alpha(pal.text, GLASS_CARD_ALPHA * 1.8), ui.pill_radius(r))
			}
		}
		ink := pal.accent_text if (b.action == .Close && hit.hovered) else (pal.text if hit.hovered else pal.muted)
		topbar_caption_glyph(a, b.action, maximized, r, ink)
		if hit.clicked {
			platform.window_caption_action(&a.desktop, a.window, b.action)
		}
	}
}

// Draws crisp vector window-control glyphs (Minimize, Maximize/Restore, Close) centred in `r`.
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
			stroke(a, back, rail_alpha(ink, 0.7), dp(a, 1.5), t)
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

// Draws the app icon in `r`, from the size that fits its pixel width, uploaded the first time it shows.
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
Draws the open app menu under the brand button: Restart, which quits and starts the installed Clipmos
again, and Quit. A click chooses and closes; a press outside it (other than on the button, which toggles),
Escape, a modal or the topbar going away closes it.
*/
topbar_menu_draw :: proc(a: ^App) {
	tb := &a.topbar
	seen := tb.menu_seen
	tb.menu_seen = false
	if !tb.menu_open {return}
	if !seen || modal_open(a) || key_pressed(a, .Escape) {
		tb.menu_open = false
		return
	}
	pal := palette(a)
	labels := [Topbar_Menu_Item]string {
		.Restart = "Restart",
		.Quit    = "Quit",
	}
	pad, row_h, inset := dp(a, 5), dp(a, 26), dp(a, 10)
	width := max(tb.menu_anchor.width, dp(a, 120))
	for label in labels {width = max(width, pad * 2 + inset * 2 + text_width(a, label, .Body))}
	height := pad * 2 + f32(len(labels)) * row_h
	anchor := tb.menu_anchor
	panel := Rect{anchor.x, math.round(anchor.y + anchor.height + dp(a, 4)), width, height}

	layer_push(a, Rect{0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	glass_popup(a, panel)
	_ = interact(a, id_of("topbar.menu.panel"), panel)
	body := rect_inset(panel, pad, pad)
	for label, item in labels {
		row := cut_top(&body, row_h)
		hit := interact(a, id_of("topbar.menu.item", int(item)), row, .Hand)
		if hit.hovered {
			fill(a, row, pal.selection, ui.pill_radius(row))
		}
		text(a, rect_inset(row, inset, 0), label, .Body, pal.text)
		if hit.clicked {
			tb.menu_open = false
			switch item {
			case .Restart:
				host.restart(&a.run)
			case .Quit:
				host.quit(&a.run)
			}
			return
		}
	}
	pressed := a.ui.mouse_pressed != {}
	if pressed && !rect_contains(panel, a.ui.pointer) && !rect_contains(anchor, a.ui.pointer) {
		tb.menu_open = false
	}
}

// Bytes as the prototype showed them: whole KB below 1 MB, one decimal MB below 1 GB, else two decimal GB.
@(private = "file")
topbar_format_bytes :: proc(bytes: i64) -> string {
	b := f64(bytes)
	switch {
	case b < 1024 * 1024:
		return fmt.tprintf("%.0f KB", b / 1024)
	case b < 1024 * 1024 * 1024:
		return fmt.tprintf("%.1f MB", b / (1024 * 1024))
	}
	return fmt.tprintf("%.2f GB", b / (1024 * 1024 * 1024))
}
