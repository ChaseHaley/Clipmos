package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "clipmos:config"
import "clipmos:startup"
import "cosmos:platform"
import "cosmos:ui"

// Settings panel metrics in DIPs (spec-buffer-ui 7). The panel keeps SETTINGS_MARGIN clear of the window's
// edges; its header and footer rows stay put while the form between them scrolls.
SETTINGS_WIDTH :: 600
SETTINGS_MAX_HEIGHT :: 760
SETTINGS_MARGIN :: 24
SETTINGS_PAD_X :: 24
SETTINGS_PAD_Y :: 20
SETTINGS_HEADER_H :: 56
SETTINGS_FOOTER_H :: 60
SETTINGS_SECTION_H :: 18
SETTINGS_SECTION_GAP :: 28
SETTINGS_GRID_GAP :: 12
SETTINGS_COLUMN_GAP :: 16
SETTINGS_LABEL_H :: 16
SETTINGS_LABEL_GAP :: 4
SETTINGS_CONTROL_H :: 28
SETTINGS_CHECK_H :: 22
SETTINGS_BUTTON_GAP :: 8
// The Hide Cursor slider's step in seconds.
SETTINGS_CURSOR_HIDE_STEP :: 0.25

// Which path field a running file dialog fills.
Settings_Pick_Target :: enum {
	Obs_Exe,
	Buffer_Dir,
	Clips_Dir,
}

/*
The settings panel's draft. Numbers are edited as text so they can be cleared and retyped (E15); the
draft is built from the config on open and discarded on Cancel. A file dialog runs on its own thread and
is polled each pass.
*/
Settings_View :: struct {
	open:             bool,
	auto_record:      bool,
	auto_launch_obs:  bool,
	obs_profile:      bool,
	// Start with Windows as the Run value showed it on open, and its draft; Save changes the value only when
	// they differ, so a value another Clipmos executable owns is left alone.
	with_windows:     bool,
	with_windows_was: bool,
	to_tray:            bool,
	auto_clip:          bool,
	style_opaque:       bool,
	style_menu_open:    bool,
	style_menu_anchor:  Rect,
	style_menu_seen:    bool,
	ambient_brightness: f64,
	ambient_softness:   f64,
	glass_frost:        f64,
	// Hide Cursor Over Video, in seconds.
	cursor_hide:        f64,
	watched_games:      Field,
	games_menu:       Games_Menu,
	auto_stop_delay:  Field,
	multikill_window: Field,
	rolling_minutes:  Field,
	segment_seconds:  Field,
	obs_host:         Field,
	obs_port:         Field,
	obs_password:     Field,
	copy_limit:       Field,
	frame_hold:       Field,
	obs_exe_path:     Field,
	buffer_dir:       Field,
	clips_dir:        Field,
	pick:             ^platform.File_Pick,
	pick_target:      Settings_Pick_Target,
	scroll:           Scroll,
}

settings_init :: proc(a: ^App) {
	a.settings = {}
}

settings_destroy :: proc(a: ^App) {
	s := &a.settings
	if s.pick != nil {platform.file_pick_destroy(s.pick)}
	games_menu_close(&s.games_menu)
	fields := settings_fields(s)
	for f in fields {field_destroy(f)}
	s^ = {}
}

// Opens the panel with a draft of the current config.
settings_open :: proc(a: ^App) {
	s := &a.settings
	c := a.config
	s.auto_record = c.auto_record
	s.auto_launch_obs = c.auto_launch_obs
	s.obs_profile = c.use_clipmos_obs_profile
	s.with_windows = settings_with_windows()
	s.with_windows_was = s.with_windows
	s.to_tray = c.minimize_to_tray
	s.auto_clip = c.auto_clip_bounds
	s.style_opaque = c.appearance_style == config.STYLE_OPAQUE
	s.style_menu_open = false
	s.ambient_brightness = f64(c.ambient_brightness)
	s.ambient_softness = f64(c.ambient_softness)
	s.glass_frost = f64(c.glass_frost)
	s.cursor_hide = f64(c.cursor_hide_ms) / 1000
	field_set(&s.watched_games, strings.join(c.watched_games[:], ", ", context.temp_allocator))
	field_set(&s.auto_stop_delay, fmt.tprintf("%d", c.auto_stop_delay_secs))
	field_set(&s.multikill_window, fmt.tprintf("%d", c.multikill_window_secs))
	field_set(&s.rolling_minutes, fmt.tprintf("%d", c.rolling_minutes))
	field_set(&s.segment_seconds, fmt.tprintf("%d", c.segment_seconds))
	field_set(&s.obs_host, c.obs_host)
	field_set(&s.obs_port, fmt.tprintf("%d", c.obs_port))
	field_set(&s.obs_password, c.obs_password)
	field_set(&s.copy_limit, fmt.tprintf("%d", c.copy_limit_mb))
	field_set(&s.frame_hold, fmt.tprintf("%d", c.frame_hold_speed_pct))
	field_set(&s.obs_exe_path, c.obs_exe_path)
	field_set(&s.buffer_dir, c.buffer_dir)
	field_set(&s.clips_dir, c.clips_dir)
	s.scroll = {}
	s.open = true
	focus_clear(a)
	a.dirty = true
}

settings_is_open :: proc(a: ^App) -> bool {
	return a.settings.open
}

// Puts the path a Browse dialog chose into its field once the dialog closes (none = cancelled).
settings_poll :: proc(a: ^App) {
	s := &a.settings
	if s.pick == nil {return}
	paths, finished := platform.file_pick_finished(s.pick)
	if !finished {return}
	if len(paths) > 0 {
		field_set(settings_pick_field(s, s.pick_target), paths[0])
	}
	platform.file_pick_destroy(s.pick)
	s.pick = nil
	a.dirty = true
}

/*
The modal panel over a scrim: a header row with the title, the form in sections, which scrolls when it is
taller than the room, and a footer row with Cancel / Save Settings. The header and footer always show and
cover the form scrolled under them. Escape or a scrim click cancels; Enter in a text field saves. A failed
save keeps the panel open with the draft.
*/
settings_draw :: proc(a: ^App) {
	s := &a.settings
	if !s.open {return}
	pal := palette(a)
	window := Rect{0, 0, f32(a.width), f32(a.height)}
	layer_push(a, window)
	defer layer_pop(a)

	fill(a, window, pal.scrim)
	if interact(a, id_of("settings.scrim"), window).clicked {
		settings_close(a)
		return
	}
	if s.style_menu_open && key_pressed(a, .Escape) {
		s.style_menu_open = false
	} else if s.games_menu.open && key_pressed(a, .Escape) {
		games_menu_close(&s.games_menu)
	} else if key_pressed(a, .Escape) {
		settings_close(a)
		return
	}

	margin := dp(a, SETTINGS_MARGIN)
	width := max(0, min(dp(a, SETTINGS_WIDTH), window.width - 2 * margin))
	height := max(0, min(dp(a, SETTINGS_MAX_HEIGHT), window.height - 2 * margin))
	x := math.round((window.width - width) / 2)
	panel := Rect{x, math.round((window.height - height) / 2), width, height}
	radius := ui.RADIUS_OVERLAY * a.scale
	glow(a, panel, pal.scrim, radius, dp(a, 20))
	glass_overlay(a, panel, radius)
	// The panel swallows clicks on its background so they never reach the scrim.
	_ = interact(a, id_of("settings.panel"), panel)

	body := panel
	header := cut_top(&body, dp(a, SETTINGS_HEADER_H))
	footer := cut_bottom(&body, dp(a, SETTINGS_FOOTER_H))
	submit := false
	settings_form(a, body, &submit)

	// Header and footer register after the form so fields scrolled under them cannot be hit.
	_ = interact(a, id_of("settings.header"), header)
	line_h(a, header.x, header.x + header.width, header.y + header.height - 1, pal.border)
	title := rect_inset(header, dp(a, SETTINGS_PAD_X), 0)
	control_h := dp(a, SETTINGS_CONTROL_H)
	close_rect := cut_right(&title, control_h)
	close_rect = {close_rect.x, header.y + math.round((header.height - control_h) / 2), control_h, control_h}
	text(a, title, "Clipmos Settings", .Title, pal.text)
	if icon_button(a, id_of("settings.close"), close_rect, .Close, "Close") {
		settings_close(a)
		return
	}

	_ = interact(a, id_of("settings.footer"), footer)
	// A solid frosted band with the panel's bottom corners so scrolled fields never bleed into the footer.
	footer_bg := rail_alpha(pal.surface_raised, 0.96)
	fill(a, footer, footer_bg, radius)
	fill(a, {footer.x, footer.y, footer.width, min(radius, footer.height)}, footer_bg)
	line_h(a, footer.x, footer.x + footer.width, footer.y, pal.border)
	actions := rect_inset(footer, dp(a, SETTINGS_PAD_X), math.round((footer.height - control_h) / 2))
	save_rect := cut_right(&actions, button_width(a, "Save Settings", .None, .Primary))
	_ = cut_right(&actions, dp(a, SETTINGS_BUTTON_GAP))
	cancel_rect := cut_right(&actions, button_width(a, "Cancel"))
	if button(a, id_of("settings.cancel"), cancel_rect, "Cancel") {
		settings_close(a)
		return
	}
	if button(a, id_of("settings.save"), save_rect, "Save Settings", .Primary) {submit = true}
	stroke(a, panel, pal.border, radius)
	games_menu_draw(a)
	settings_style_menu_draw(a)
	if submit {settings_save(a)}
}

// Where the form places its next row: rows stack down from `y`, `gap` apart, `width` wide from `x`.
@(private = "file")
Settings_Form :: struct {
	x, y, width, gap: f32,
	sections:         int,
}

// Takes the form's next row, `h` tall.
@(private = "file")
settings_row :: proc(f: ^Settings_Form, h: f32) -> Rect {
	r := Rect{f.x, f.y, f.width, h}
	f.y += h + f.gap
	return r
}

// Splits a row into two equal columns.
@(private = "file")
settings_columns :: proc(a: ^App, r: Rect) -> (left, right: Rect) {
	r := r
	half := math.round((r.width - dp(a, SETTINGS_COLUMN_GAP)) / 2)
	left = cut_left(&r, half)
	right = cut_right(&r, half)
	return
}

// Starts a section: a hairline across the form after the first, then its caption.
@(private = "file")
settings_section :: proc(a: ^App, f: ^Settings_Form, title: string) {
	pal := palette(a)
	if f.sections > 0 {
		section_gap := dp(a, SETTINGS_SECTION_GAP)
		f.y += section_gap - f.gap
		line_h(a, f.x, f.x + f.width, math.round(f.y - section_gap / 2), pal.border)
	}
	f.sections += 1
	text(a, settings_row(f, dp(a, SETTINGS_SECTION_H)), title, .Caption, pal.muted)
}

// A checkbox row.
@(private = "file")
settings_check :: proc(a: ^App, f: ^Settings_Form, key, label: string, value: ^bool) {
	_ = checkbox(a, id_of(key), settings_row(f, dp(a, SETTINGS_CHECK_H)), label, value)
}

// The form in `r`, scrolling when it is taller: Recording, Clips & Playback, OBS, Folders and Windows.
@(private = "file")
settings_form :: proc(a: ^App, r: Rect, submit: ^bool) {
	s := &a.settings
	scroll_id := id_of("settings.scroll")
	pad_y := dp(a, SETTINGS_PAD_Y)
	origin := scroll_begin(a, scroll_id, &s.scroll, r)
	pad_x := dp(a, SETTINGS_PAD_X)
	f := Settings_Form{r.x + pad_x, origin + pad_y, r.width - 2 * pad_x, dp(a, SETTINGS_GRID_GAP), 0}
	field_h := settings_field_h(a)

	settings_section(a, &f, "Recording")
	label_auto := "Auto-record rolling buffer whenever a watched game is running"
	settings_check(a, &f, "settings.auto_record", label_auto, &s.auto_record)
	label_launch := "Auto-launch OBS minimized if not running"
	settings_check(a, &f, "settings.auto_launch_obs", label_launch, &s.auto_launch_obs)
	settings_games_field(a, settings_row(&f, field_h), submit)
	left, right := settings_columns(a, settings_row(&f, field_h))
	label_delay := "Auto-Stop Delay After Game Exits (secs)"
	settings_field(a, "settings.auto_stop", left, label_delay, &s.auto_stop_delay, "0–300", submit, true)
	label_window := "Multikill Window (secs)"
	settings_field(a, "settings.multikill", right, label_window, &s.multikill_window, "3–60", submit, true)
	left, right = settings_columns(a, settings_row(&f, field_h))
	label_rolling := "Rolling Buffer Length (minutes)"
	settings_field(a, "settings.rolling", left, label_rolling, &s.rolling_minutes, "1–600", submit, true)
	label_segment := "Segment Split Interval (seconds)"
	settings_field(a, "settings.segment", right, label_segment, &s.segment_seconds, "15–600", submit, true)

	settings_section(a, &f, "Clips & Playback")
	label_clip := "Set the clip range for me (clicked rounds, a default end after Start clip)"
	settings_check(a, &f, "settings.auto_clip", label_clip, &s.auto_clip)
	left, right = settings_columns(a, settings_row(&f, field_h))
	label_limit := "Clipboard Copy Limit (MB, 0 = none)"
	settings_field(a, "settings.copy_limit", left, label_limit, &s.copy_limit, "0–10000", submit, true)
	label_hold := "Hold , / . Playback Speed (%)"
	settings_field(a, "settings.frame_hold", right, label_hold, &s.frame_hold, "10–100", submit, true)
	hide := "Off" if s.cursor_hide <= 0 else fmt.tprintf("%.2f s", s.cursor_hide)
	settings_slider(
		a,
		"settings.cursor_hide",
		settings_row(&f, field_h),
		"Hide Cursor Over Video After",
		&s.cursor_hide,
		f64(config.CURSOR_HIDE_MS_MIN) / 1000,
		f64(config.CURSOR_HIDE_MS_MAX) / 1000,
		SETTINGS_CURSOR_HIDE_STEP,
		hide,
	)

	settings_section(a, &f, "OBS")
	settings_check(a, &f, "settings.obs_profile", "Use a dedicated Clipmos OBS profile", &s.obs_profile)
	left, right = settings_columns(a, settings_row(&f, field_h))
	settings_field(a, "settings.obs_host", left, "WebSocket Host", &s.obs_host, "127.0.0.1", submit)
	settings_field(a, "settings.obs_port", right, "WebSocket Port", &s.obs_port, "1–65535", submit, true)
	left, right = settings_columns(a, settings_row(&f, field_h))
	secret := &s.obs_password
	settings_field(a, "settings.obs_password", left, "WebSocket Password", secret, "", submit, password = true)
	text(a, cut_top(&right, dp(a, SETTINGS_LABEL_H)), "OBS Setup", .Small, palette(a).muted)
	_ = cut_top(&right, dp(a, SETTINGS_LABEL_GAP))
	setup_rect := cut_left(&right, button_width(a, "Set Up OBS"))
	setup_tip := "Turns on OBS's WebSocket, and the Clipmos profile when ticked. Close OBS first."
	setup_id := id_of("settings.setup_obs")
	if button(a, setup_id, setup_rect, "Set Up OBS", enabled = !obs_setup_running(a), tooltip = setup_tip) {
		obs_setup_run(a, s.obs_profile)
	}
	row := settings_row(&f, field_h)
	settings_path_field(a, "settings.obs_exe_path", row, "OBS Executable", .Obs_Exe, submit)

	settings_section(a, &f, "Appearance")
	settings_style_field(a, settings_row(&f, field_h))
	if !s.style_opaque {
		settings_slider(
			a,
			"settings.ambient_brightness",
			settings_row(&f, field_h),
			"Ambient Glow Brightness",
			&s.ambient_brightness,
			f64(config.AMBIENT_BRIGHTNESS_MIN),
			f64(config.AMBIENT_BRIGHTNESS_MAX),
		)
		settings_slider(
			a,
			"settings.ambient_softness",
			settings_row(&f, field_h),
			"Ambient Glow Softness",
			&s.ambient_softness,
			f64(config.AMBIENT_SOFTNESS_MIN),
			f64(config.AMBIENT_SOFTNESS_MAX),
		)
		settings_slider(
			a,
			"settings.glass_frost",
			settings_row(&f, field_h),
			"Glass Island Frost",
			&s.glass_frost,
			f64(config.GLASS_FROST_MIN),
			f64(config.GLASS_FROST_MAX),
		)
		reset_row := settings_row(&f, dp(a, SETTINGS_CONTROL_H))
		reset_rect := cut_left(&reset_row, button_width(a, "Reset Appearance"))
		if button(a, id_of("settings.appearance_reset"), reset_rect, "Reset Appearance") {
			s.ambient_brightness = f64(config.DEFAULT_AMBIENT_BRIGHTNESS)
			s.ambient_softness = f64(config.DEFAULT_AMBIENT_SOFTNESS)
			s.glass_frost = f64(config.DEFAULT_GLASS_FROST)
			a.dirty = true
		}
	}

	settings_section(a, &f, "Folders")
	row = settings_row(&f, field_h)
	settings_path_field(a, "settings.buffer_dir", row, "Rolling Buffer", .Buffer_Dir, submit)
	row = settings_row(&f, field_h)
	settings_path_field(a, "settings.clips_dir", row, "Saved Clips", .Clips_Dir, submit)

	settings_section(a, &f, "Windows")
	settings_check(a, &f, "settings.with_windows", "Start Clipmos with Windows", &s.with_windows)
	settings_check(a, &f, "settings.to_tray", "Minimize to system tray when closed", &s.to_tray)

	// Any popup open over the form has the wheel.
	wheel := !s.games_menu.open && !s.style_menu_open
	scroll_end(a, scroll_id, &s.scroll, r, f.y - f.gap + pad_y - origin, wheel = wheel)
}

// The height of a labelled field: label, gap, control.
@(private = "file")
settings_field_h :: proc(a: ^App) -> f32 {
	return dp(a, SETTINGS_LABEL_H) + dp(a, SETTINGS_LABEL_GAP) + dp(a, SETTINGS_CONTROL_H)
}

// Draws the Style picker button (Glassy or Opaque) under its label; a click toggles the popup menu.
@(private = "file")
settings_style_field :: proc(a: ^App, r: Rect) {
	s := &a.settings
	r := r
	text(a, cut_top(&r, dp(a, SETTINGS_LABEL_H)), "Style", .Small, palette(a).muted)
	_ = cut_top(&r, dp(a, SETTINGS_LABEL_GAP))
	w := max(button_width(a, "Glassy", .Down), button_width(a, "Opaque", .Down), dp(a, 140))
	btn := cut_left(&r, min(w, r.width))
	label := "Opaque" if s.style_opaque else "Glassy"
	if button(a, id_of("settings.style"), btn, label, .Normal, .Down, selected = s.style_menu_open) {
		s.style_menu_open = !s.style_menu_open
		games_menu_close(&s.games_menu)
	}
	s.style_menu_anchor, s.style_menu_seen = btn, true
}

// Draws the open Style dropdown above the Settings panel: Glassy and Opaque with descriptions.
@(private = "file")
settings_style_menu_draw :: proc(a: ^App) {
	s := &a.settings
	seen := s.style_menu_seen
	s.style_menu_seen = false
	if !s.style_menu_open {return}
	if !seen {
		s.style_menu_open = false
		return
	}
	pal := palette(a)
	Option :: struct {
		opaque: bool,
		name:   string,
		hint:   string,
	}
	options := [2]Option {
		{false, "Glassy", "Ambient glow and frosted islands"},
		{true, "Opaque", "Solid surfaces without ambient glow"},
	}
	pad, row_h, check, gap := dp(a, 5), dp(a, 26), dp(a, 14), dp(a, 12)
	name_w, hint_w: f32
	for opt in options {
		name_w = max(name_w, text_width(a, opt.name, .Body))
		hint_w = max(hint_w, text_width(a, opt.hint, .Small))
	}
	width := max(s.style_menu_anchor.width, pad * 2 + dp(a, 16) + check + dp(a, 6) + name_w + gap + hint_w)
	height := pad * 2 + f32(len(options)) * row_h
	x := clamp(s.style_menu_anchor.x, 0, max(0, f32(a.width) - width))
	y := s.style_menu_anchor.y + s.style_menu_anchor.height + dp(a, 4)
	if y + height > f32(a.height) {y = max(0, s.style_menu_anchor.y - dp(a, 4) - height)}
	panel := Rect{math.round(x), math.round(y), width, height}

	layer_push(a, Rect{0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	radius := ui.RADIUS_OVERLAY * a.scale
	glow(a, panel, pal.scrim, radius, dp(a, 12))
	fill(a, panel, pal.surface_raised, radius)
	stroke(a, panel, pal.border, radius, 1)
	_ = interact(a, id_of("settings.style_menu.panel"), panel)
	body := rect_inset(panel, pad, pad)
	for opt, i in options {
		row := cut_top(&body, row_h)
		hit := interact(a, id_of("settings.style_menu.item", i), row, .Hand)
		if hit.hovered {
			fill(a, row, pal.selection, ui.RADIUS_CONTROL * a.scale)
		}
		content := rect_inset(row, dp(a, 8), 0)
		mark := cut_left(&content, check)
		if opt.opaque == s.style_opaque {
			mark_r := Rect{mark.x, math.round(row.y + (row.height - check) / 2), check, check}
			glyph_draw(a, .Check, mark_r, pal.accent)
		}
		_ = cut_left(&content, dp(a, 6))
		text(a, cut_left(&content, name_w + gap), opt.name, .Body, pal.text)
		text(a, content, opt.hint, .Small, pal.muted)
		if hit.clicked {
			s.style_opaque = opt.opaque
			s.style_menu_open = false
			a.dirty = true
		}
	}
	pressed := a.ui.mouse_pressed != {}
	if pressed && !rect_contains(panel, a.ui.pointer) && !rect_contains(s.style_menu_anchor, a.ui.pointer) {
		s.style_menu_open = false
	}
}

// Draws a label with its live readout (a percentage unless `readout` is given) above a slider moving in
// `step`s; changes preview immediately.
@(private = "file")
settings_slider :: proc(
	a: ^App,
	key: string,
	r: Rect,
	label: string,
	value: ^f64,
	lo, hi: f64,
	step: f64 = 1,
	readout := "",
) {
	pal := palette(a)
	r := r
	label_rect := cut_top(&r, dp(a, SETTINGS_LABEL_H))
	text(a, label_rect, label, .Small, pal.muted)
	shown := readout if len(readout) > 0 else fmt.tprintf("%.0f%%", value^)
	text(a, label_rect, shown, .Mono, pal.text, .Right)
	_ = cut_top(&r, dp(a, SETTINGS_LABEL_GAP))
	if slider(a, id_of(key), r, value, lo, hi, step) {
		a.dirty = true
	}
}

// Draws a label above a text field; Enter in it sets `submit`.
@(private = "file")
settings_field :: proc(
	a: ^App,
	key: string,
	r: Rect,
	label: string,
	f: ^Field,
	placeholder: string,
	submit: ^bool,
	digits := false,
	password := false,
) {
	r := r
	label_rect := cut_top(&r, dp(a, SETTINGS_LABEL_H))
	text(a, label_rect, label, .Small, palette(a).muted)
	_ = cut_top(&r, dp(a, SETTINGS_LABEL_GAP))
	_, submitted := text_field(a, id_of(key), r, f, placeholder, password, digits)
	if submitted {submit^ = true}
}

// The watched games field with its Add Running... button, which opens the picker (watched_games.odin) under
// it. Enter in the field sets `submit`.
@(private = "file")
settings_games_field :: proc(a: ^App, r: Rect, submit: ^bool) {
	s := &a.settings
	r := r
	label := "Watched Game Executables (comma-separated)"
	text(a, cut_top(&r, dp(a, SETTINGS_LABEL_H)), label, .Small, palette(a).muted)
	_ = cut_top(&r, dp(a, SETTINGS_LABEL_GAP))
	add_rect := cut_right(&r, button_width(a, "Add Running...", .Plus))
	_ = cut_right(&r, dp(a, SETTINGS_BUTTON_GAP))
	_, submitted := text_field(a, id_of("settings.watched_games"), r, &s.watched_games, "cs2.exe")
	if submitted {submit^ = true}
	s.games_menu.anchor = add_rect
	if button(a, id_of("settings.watched_games", 1), add_rect, "Add Running...", .Normal, .Plus) {
		games_menu_open(a)
	}
}

/*
A path field with a Browse button: the OBS executable's opens a dialog for one program (starting in the
folder of the typed path), the folders' a folder dialog. Enter sets `submit`.
*/
@(private = "file")
settings_path_field :: proc(
	a: ^App,
	key: string,
	r: Rect,
	label: string,
	target: Settings_Pick_Target,
	submit: ^bool,
) {
	s := &a.settings
	f := settings_pick_field(s, target)
	r := r
	label_rect := cut_top(&r, dp(a, SETTINGS_LABEL_H))
	text(a, label_rect, label, .Small, palette(a).muted)
	_ = cut_top(&r, dp(a, SETTINGS_LABEL_GAP))
	browse_rect := cut_right(&r, button_width(a, "Browse", .Folder))
	_ = cut_right(&r, dp(a, SETTINGS_BUTTON_GAP))
	_, submitted := text_field(a, id_of(key), r, f, "")
	if submitted {submit^ = true}
	if button(a, id_of(key, 1), browse_rect, "Browse", .Normal, .Folder, enabled = s.pick == nil) {
		options := platform.File_Pick_Options{mode = .Folder, directory = field_text(f)}
		filters := [?]platform.File_Filter{{"Programs", "*.exe"}}
		failure := "Could not open the folder dialog"
		if target == .Obs_Exe {
			path := strings.trim_space(field_text(f))
			slash := strings.last_index_any(path, `\/`)
			options = {mode = .Open, filters = filters[:], directory = path[:max(slash, 0)]}
			failure = "Could not open the file dialog"
		}
		s.pick = platform.file_pick_start(&a.desktop, a.window, options)
		s.pick_target = target
		if s.pick == nil {notify(a, .Error, failure)}
	}
}

// The draft field a Browse dialog for `target` fills.
@(private = "file")
settings_pick_field :: proc(s: ^Settings_View, target: Settings_Pick_Target) -> ^Field {
	switch target {
	case .Obs_Exe:
		return &s.obs_exe_path
	case .Buffer_Dir:
		return &s.buffer_dir
	case .Clips_Dir:
		return &s.clips_dir
	}
	return nil
}

// Closes the panel and drops the draft; a file dialog still open is closed with it.
@(private = "file")
settings_close :: proc(a: ^App) {
	s := &a.settings
	if s.pick != nil {
		platform.file_pick_destroy(s.pick)
		s.pick = nil
	}
	s.open = false
	s.style_menu_open = false
	games_menu_close(&s.games_menu)
	focus_clear(a)
	a.dirty = true
}

/*
Builds a config from the draft (E15: an empty or invalid number keeps the current value, otherwise it is
rounded and clamped; an empty game list becomes cs2.exe in config_clamp) and saves it. On success the
panel closes; on failure services_save_config has toasted why and the draft stays.
*/
@(private = "file")
settings_save :: proc(a: ^App) {
	s := &a.settings
	if s.with_windows != s.with_windows_was {
		if !settings_apply_with_windows(s.with_windows) {
			notify(a, .Error, "Could not change Start Clipmos with Windows.")
			return
		}
		s.with_windows_was = s.with_windows
	}
	c := config.config_clone(a.config, context.temp_allocator)
	c.auto_record = s.auto_record
	c.auto_launch_obs = s.auto_launch_obs
	c.use_clipmos_obs_profile = s.obs_profile
	c.minimize_to_tray = s.to_tray
	c.auto_clip_bounds = s.auto_clip
	c.appearance_style = config.STYLE_OPAQUE if s.style_opaque else config.STYLE_GLASSY
	c.ambient_brightness = int(math.round(s.ambient_brightness))
	c.ambient_softness = int(math.round(s.ambient_softness))
	c.glass_frost = int(math.round(s.glass_frost))
	c.cursor_hide_ms = int(math.round(s.cursor_hide * 1000))
	c.watched_games = make([dynamic]string, context.temp_allocator)
	for name in strings.split(field_text(&s.watched_games), ",", context.temp_allocator) {
		trimmed := strings.trim_space(name)
		if trimmed != "" {append(&c.watched_games, trimmed)}
	}
	c.auto_stop_delay_secs = settings_parse_int(
		field_text(&s.auto_stop_delay),
		c.auto_stop_delay_secs,
		config.AUTO_STOP_DELAY_SECS_MIN,
		config.AUTO_STOP_DELAY_SECS_MAX,
	)
	c.multikill_window_secs = settings_parse_int(
		field_text(&s.multikill_window),
		c.multikill_window_secs,
		config.MULTIKILL_WINDOW_SECS_MIN,
		config.MULTIKILL_WINDOW_SECS_MAX,
	)
	c.rolling_minutes = settings_parse_int(
		field_text(&s.rolling_minutes),
		c.rolling_minutes,
		config.ROLLING_MINUTES_MIN,
		config.ROLLING_MINUTES_MAX,
	)
	c.segment_seconds = settings_parse_int(
		field_text(&s.segment_seconds),
		c.segment_seconds,
		config.SEGMENT_SECONDS_MIN,
		config.SEGMENT_SECONDS_MAX,
	)
	c.obs_port = settings_parse_int(field_text(&s.obs_port), c.obs_port, config.PORT_MIN, config.PORT_MAX)
	c.copy_limit_mb = settings_parse_int(
		field_text(&s.copy_limit),
		c.copy_limit_mb,
		config.COPY_LIMIT_MB_MIN,
		config.COPY_LIMIT_MB_MAX,
	)
	c.frame_hold_speed_pct = settings_parse_int(
		field_text(&s.frame_hold),
		c.frame_hold_speed_pct,
		config.FRAME_HOLD_SPEED_PCT_MIN,
		config.FRAME_HOLD_SPEED_PCT_MAX,
	)
	c.obs_host = field_text(&s.obs_host)
	c.obs_password = field_text(&s.obs_password)
	c.obs_exe_path = strings.trim_space(field_text(&s.obs_exe_path))
	c.buffer_dir = strings.trim_space(field_text(&s.buffer_dir))
	c.clips_dir = strings.trim_space(field_text(&s.clips_dir))
	if services_save_config(a, c) {settings_close(a)}
}

// Whether the Run value starts this executable, which is what the Start with Windows box shows.
@(private = "file")
settings_with_windows :: proc() -> bool {
	exe, err := os.get_executable_path(context.temp_allocator)
	return err == nil && startup.is_enabled(startup.RUN_KEY, exe)
}

// Points the Run value at this executable, started minimized, or deletes it. False when that failed.
@(private = "file")
settings_apply_with_windows :: proc(on: bool) -> bool {
	if !on {return startup.disable(startup.RUN_KEY)}
	exe, err := os.get_executable_path(context.temp_allocator)
	return err == nil && startup.enable(startup.RUN_KEY, exe)
}

// The draft number: `current` when empty or not a finite number, else rounded and clamped (E15).
@(private = "file")
settings_parse_int :: proc(text: string, current, lo, hi: int) -> int {
	trimmed := strings.trim_space(text)
	if trimmed == "" {return current}
	value, ok := strconv.parse_f64(trimmed)
	if !ok || math.is_nan(value) || math.is_inf(value) {return current}
	return int(clamp(math.round(value), f64(lo), f64(hi)))
}

// Every text field of the draft, for teardown.
@(private = "file")
settings_fields :: proc(s: ^Settings_View) -> [13]^Field {
	return {
		&s.watched_games,
		&s.auto_stop_delay,
		&s.multikill_window,
		&s.rolling_minutes,
		&s.segment_seconds,
		&s.obs_host,
		&s.obs_port,
		&s.obs_password,
		&s.copy_limit,
		&s.frame_hold,
		&s.obs_exe_path,
		&s.buffer_dir,
		&s.clips_dir,
	}
}
