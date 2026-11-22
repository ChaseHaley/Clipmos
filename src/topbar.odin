package main

import "core:fmt"
import "clipmos:timeline"
import "cosmos:ui"

// Topbar metrics in DIPs (spec-buffer-ui 1).
TOPBAR_PAD :: 12
TOPBAR_GAP :: 8
TOPBAR_RIGHT_GAP :: 7
TOPBAR_CONTROL :: 26
TOPBAR_SEGMENT_PAD :: 2
TOPBAR_BRAND_ICON :: 16
TOPBAR_BRAND_GAP :: 6
// The GSI pill shows ok only while packets keep arriving (spec-buffer-ui 10.6).
TOPBAR_GSI_FRESH_MS :: 30_000

// The topbar keeps no state of its own: everything it shows comes from the config, snapshot and GSI status.
Topbar :: struct {}

topbar_init :: proc(a: ^App) {}

topbar_destroy :: proc(a: ^App) {}

/*
The window chrome row: brand, Buffer/Editor switch, Auto-Record toggle, OBS status, Connect and Record
on the left; buffer stats, CS2 GSI status, the GSI installer and the settings gear on the right. While a
modal is open its controls still draw but do not act.
*/
topbar_draw :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	fill(a, r, pal.surface)
	line_h(a, r.x, r.x + r.width, r.y + r.height - 1, pal.border)
	live := !modal_open(a)
	h := dp(a, TOPBAR_CONTROL)
	y := r.y + dp(a, (38 - TOPBAR_CONTROL) / 2)
	gap := dp(a, TOPBAR_GAP)
	x := r.x + dp(a, TOPBAR_PAD)

	// Brand.
	icon := dp(a, TOPBAR_BRAND_ICON)
	glyph_draw(a, .Scissors, {x, r.y + (r.height - icon) / 2, icon, icon}, pal.accent)
	x += icon + dp(a, TOPBAR_BRAND_GAP)
	brand_w := text_width(a, "Clipmos", .Strong)
	text(a, {x, r.y, brand_w, r.height}, "Clipmos", .Strong, pal.text)
	x += brand_w + gap

	// Buffer | Editor (N).
	pad := dp(a, TOPBAR_SEGMENT_PAD)
	editor_label := fmt.tprintf("Editor (%d)", len(a.montage.parts))
	buffer_w := button_width(a, "Buffer", .None, .Segment)
	editor_w := button_width(a, editor_label, .None, .Segment)
	fill(a, {x, y, buffer_w + editor_w + pad * 3, h}, pal.window, ui.RADIUS_CONTROL * a.scale)
	inner := Rect{x + pad, y + pad, buffer_w, h - pad * 2}
	if button(a, id_of("topbar.mode.buffer"), inner, "Buffer", .Segment, selected = a.mode == .Buffer) {
		if live && a.mode != .Buffer {app_set_mode(a, .Buffer)}
	}
	inner.x += buffer_w + pad
	inner.width = editor_w
	if button(a, id_of("topbar.mode.editor"), inner, editor_label, .Segment, selected = a.mode == .Editor) {
		if live && a.mode != .Editor {app_set_mode(a, .Editor)}
	}
	x += buffer_w + editor_w + pad * 3 + gap

	// Auto-Record: the state comes from the config, which each toggle updates at once (E14).
	auto_label := "Auto: Off"
	if a.config.auto_record {
		game := a.has_snapshot ? a.snapshot.detected_game : ""
		auto_label = game != "" ? fmt.tprintf("Auto: %s", game) : "Auto: Armed"
	}
	auto_w := button_width(a, auto_label, .Gamepad)
	auto_tip := "Auto-record rolling buffer whenever a watched game runs"
	auto_rect := Rect{x, y, auto_w, h}
	if button(a, id_of("topbar.auto"), auto_rect, auto_label, .Normal, .Gamepad, selected = a.config.auto_record,
		   tooltip = auto_tip) && live {
		services_set_auto(a, !a.config.auto_record)
	}
	x += auto_w + gap

	// OBS status.
	connected := a.has_snapshot && a.snapshot.obs.connected
	recording := connected && a.snapshot.obs.recording
	obs_label, obs_dot := "OBS Offline", Dot.Muted
	if recording {
		obs_label, obs_dot = fmt.tprintf("REC %s", a.snapshot.obs.record_timecode), .Danger
	} else if connected {
		obs_label, obs_dot = "OBS Ready", .Ok
	}
	obs_tip := a.has_snapshot ? a.snapshot.obs.last_error : ""
	obs_w := pill_width(a, obs_label, obs_dot)
	pill(a, {x, y, obs_w, h}, obs_label, obs_dot, obs_tip)
	x += obs_w + gap

	// Connect / Disconnect.
	connect_label, connect_glyph := "Connect OBS", Glyph.Unplug
	if connected {connect_label, connect_glyph = "Disconnect", .Plug}
	connect_w := button_width(a, connect_label, connect_glyph)
	connect_rect := Rect{x, y, connect_w, h}
	if button(a, id_of("topbar.connect"), connect_rect, connect_label, .Normal, connect_glyph,
		   enabled = a.recorder_running) && live {
		services_connect_toggle(a)
	}
	x += connect_w + gap

	// Record / Stop, only while OBS is connected (E28).
	record_label, record_glyph, record_kind := "Record", Glyph.Record, Button_Kind.Primary
	if recording {record_label, record_glyph, record_kind = "Stop", .Stop, .Danger}
	record_w := button_width(a, record_label, record_glyph, record_kind)
	record_rect := Rect{x, y, record_w, h}
	if button(a, id_of("topbar.record"), record_rect, record_label, record_kind, record_glyph,
		   enabled = connected) && live {
		services_record_toggle(a)
	}

	// Right group, laid out from the right edge.
	right_gap := dp(a, TOPBAR_RIGHT_GAP)
	rx := r.x + r.width - dp(a, TOPBAR_PAD) - h
	if icon_button(a, id_of("topbar.settings"), {rx, y, h, h}, .Gear, "Settings") && live {
		settings_open(a)
	}

	gsi_w := button_width(a, "CS2 GSI", .Wrench)
	rx -= right_gap + gsi_w
	if button(a, id_of("topbar.gsi.install"), {rx, y, gsi_w, h}, "CS2 GSI", .Normal, .Wrench,
		   tooltip = "Write CS2 GSI .cfg file") && live {
		services_install_gsi(a)
	}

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
	rx -= right_gap + gsi_pill_w
	pill(a, {rx, y, gsi_pill_w, h}, gsi_label, gsi_dot, status.bind_error)

	duration_buf: [16]u8
	total_secs: f64
	total_size: i64
	if a.has_snapshot {
		total_secs, total_size = a.snapshot.buffer.total_duration_secs, a.snapshot.buffer.total_size
	}
	stats := fmt.tprintf(
		"%s / %dm · %s",
		timeline.format_duration(total_secs, duration_buf[:]),
		a.config.rolling_minutes,
		topbar_format_bytes(total_size),
	)
	stats_w := pill_width(a, stats, .None, .Film)
	rx -= right_gap + stats_w
	pill(a, {rx, y, stats_w, h}, stats, .None, "", .Film)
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
