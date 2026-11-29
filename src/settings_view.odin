package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "clipmos:config"
import "clipmos:events"
import "clipmos:obs"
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
SETTINGS_CHIP_H :: 24
SETTINGS_BUTTON_GAP :: 8
// The Hide Cursor slider's step in seconds.
SETTINGS_CURSOR_HIDE_STEP :: 0.25
// The fullscreen timeline duration slider's step in seconds.
SETTINGS_FULLSCREEN_FLASH_STEP :: 0.5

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
	obs_quality:      obs.Recording_Quality,
	// Start with Windows as the Run value showed it on open, and its draft; Save changes the value only when
	// they differ, so a value another Clipmos executable owns is left alone.
	with_windows:     bool,
	with_windows_was: bool,
	to_tray:            bool,
	auto_clip:          bool,
	style_opaque:       bool,
	style_slide:        ui.Motion,
	glass_accent:       Accent_Style,
	accent_slide:       ui.Motion,
	ambient_brightness: f64,
	ambient_softness:   f64,
	glass_frost:        f64,
	// Hide Cursor Over Video, in seconds.
	cursor_hide:        f64,
	// How long a key or button brings the fullscreen timeline out for, in seconds.
	fullscreen_flash:   f64,
	// The event categories H and L pass over (config.jump_skipped_event_categories).
	jump_skipped:       events.Hidden,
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
	s.obs_quality = recording_quality_from_name(c.obs_recording_quality)
	s.with_windows = settings_with_windows()
	s.with_windows_was = s.with_windows
	s.to_tray = c.minimize_to_tray
	s.auto_clip = c.auto_clip_bounds
	s.style_opaque = c.appearance_style == config.STYLE_OPAQUE
	s.style_slide = {}
	ui.motion_target(&s.style_slide, 1 if s.style_opaque else 0, 0, .Decelerate, false)
	s.glass_accent = accent_style_from_name(c.glass_accent)
	s.accent_slide = {}
	ui.motion_target(&s.accent_slide, 1 if s.glass_accent == .Aurora else 0, 0, .Decelerate, false)
	s.ambient_brightness = f64(c.ambient_brightness)
	s.ambient_softness = f64(c.ambient_softness)
	s.glass_frost = f64(c.glass_frost)
	s.cursor_hide = f64(c.cursor_hide_ms) / 1000
	s.fullscreen_flash = f64(c.fullscreen_flash_ms) / 1000
	s.jump_skipped = events.hidden_from_names(c.jump_skipped_event_categories[:])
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
	modal_enter(a, SETTINGS_MODAL)
	focus_clear(a)
	a.dirty = true
}

// The settings panel's modal surface.
@(private = "file")
SETTINGS_MODAL :: Id(0x7365_7474_696e_6773)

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
	modal_begin(a, SETTINGS_MODAL)
	defer modal_end(a)
	pal := palette(a)
	window := Rect{0, 0, f32(a.width), f32(a.height)}
	layer_push(a, window)
	defer layer_pop(a)

	fill(a, window, pal.scrim)
	if interact(a, id_of("settings.scrim"), window).clicked {
		settings_close(a)
		return
	}
	if s.games_menu.open && key_pressed(a, .Escape) {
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
	radius := dp(a, ISLAND_RADIUS)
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
	// In Opaque mode, draw a distinct raised footer band; in Glassy mode, let the uniform glass panel show.
	if glass_is_opaque(a) {
		fill(a, footer, pal.surface_raised, radius)
		fill(a, {footer.x, footer.y, footer.width, min(radius, footer.height)}, pal.surface_raised)
	}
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
	origin := scroll_begin(a, &s.scroll, r)
	pad_x := dp(a, SETTINGS_PAD_X)
	f := Settings_Form{r.x + pad_x, origin + pad_y, r.width - 2 * pad_x, dp(a, SETTINGS_GRID_GAP), 0}
	field_h := settings_field_h(a)

	settings_section(a, &f, "Recording")
	settings_check(a, &f, "settings.auto_record", "Auto-record watched games", &s.auto_record)
	settings_check(a, &f, "settings.auto_launch_obs", "Launch OBS minimized", &s.auto_launch_obs)
	settings_games_field(a, settings_row(&f, field_h), submit)
	left, right := settings_columns(a, settings_row(&f, field_h))
	settings_field(
		a, "settings.auto_stop", left, "Auto-stop delay (s)", &s.auto_stop_delay, "0–300", submit, true,
	)
	settings_field(
		a, "settings.multikill", right, "Multikill window (s)", &s.multikill_window, "3–60", submit, true,
	)
	left, right = settings_columns(a, settings_row(&f, field_h))
	settings_field(
		a, "settings.rolling", left, "Rolling buffer (min)", &s.rolling_minutes, "1–600", submit, true,
	)
	settings_field(
		a, "settings.segment", right, "Segment length (s)", &s.segment_seconds, "15–600", submit, true,
	)

	settings_section(a, &f, "Clips & Playback")
	settings_check(a, &f, "settings.auto_clip", "Auto-set clip end", &s.auto_clip)
	left, right = settings_columns(a, settings_row(&f, field_h))
	settings_field(
		a, "settings.copy_limit", left, "Clipboard limit (MB)", &s.copy_limit, "0–10000", submit, true,
	)
	settings_field(
		a, "settings.frame_hold", right, "Frame-hold speed (%)", &s.frame_hold, "10–100", submit, true,
	)
	hide := "Off" if s.cursor_hide <= 0 else fmt.tprintf("%.2f s", s.cursor_hide)
	settings_slider(
		a,
		"settings.cursor_hide",
		settings_row(&f, field_h),
		"Hide cursor after",
		&s.cursor_hide,
		f64(config.CURSOR_HIDE_MS_MIN) / 1000,
		f64(config.CURSOR_HIDE_MS_MAX) / 1000,
		SETTINGS_CURSOR_HIDE_STEP,
		hide,
	)
	settings_slider(
		a,
		"settings.fullscreen_flash",
		settings_row(&f, field_h),
		"Show fullscreen timeline for",
		&s.fullscreen_flash,
		f64(config.FULLSCREEN_FLASH_MS_MIN) / 1000,
		f64(config.FULLSCREEN_FLASH_MS_MAX) / 1000,
		SETTINGS_FULLSCREEN_FLASH_STEP,
		fmt.tprintf("%.1f s", s.fullscreen_flash),
	)
	settings_jump_field(a, &f)

	settings_section(a, &f, "OBS")
	settings_check(a, &f, "settings.obs_profile", "Use Clipmos OBS profile", &s.obs_profile)
	if s.obs_profile {
		settings_quality_field(a, settings_row(&f, field_h))
	}
	left, right = settings_columns(a, settings_row(&f, field_h))
	settings_field(a, "settings.obs_host", left, "WebSocket host", &s.obs_host, "127.0.0.1", submit)
	settings_field(a, "settings.obs_port", right, "WebSocket port", &s.obs_port, "1–65535", submit, true)
	left, right = settings_columns(a, settings_row(&f, field_h))
	secret := &s.obs_password
	settings_field(a, "settings.obs_password", left, "WebSocket password", secret, "", submit, password = true)
	text(a, cut_top(&right, dp(a, SETTINGS_LABEL_H)), "OBS setup", .Small, palette(a).muted)
	_ = cut_top(&right, dp(a, SETTINGS_LABEL_GAP))
	setup_rect := cut_left(&right, button_width(a, "Set Up OBS"))
	setup_tip := "Turns on OBS's WebSocket, and the Clipmos profile when ticked. Close OBS first."
	setup_id := id_of("settings.setup_obs")
	if button(a, setup_id, setup_rect, "Set Up OBS", enabled = !obs_setup_running(a), tooltip = setup_tip) {
		obs_setup_run(a, s.obs_profile, s.obs_quality)
	}
	row := settings_row(&f, field_h)
	settings_path_field(a, "settings.obs_exe_path", row, "OBS executable", .Obs_Exe, submit)

	settings_section(a, &f, "Appearance")
	settings_style_field(a, settings_row(&f, field_h))
	if !s.style_opaque {
		settings_accent_field(a, settings_row(&f, field_h))
		settings_slider(
			a,
			"settings.ambient_brightness",
			settings_row(&f, field_h),
			"Ambient glow brightness",
			&s.ambient_brightness,
			f64(config.AMBIENT_BRIGHTNESS_MIN),
			f64(config.AMBIENT_BRIGHTNESS_MAX),
		)
		settings_slider(
			a,
			"settings.ambient_softness",
			settings_row(&f, field_h),
			"Ambient glow softness",
			&s.ambient_softness,
			f64(config.AMBIENT_SOFTNESS_MIN),
			f64(config.AMBIENT_SOFTNESS_MAX),
		)
		settings_slider(
			a,
			"settings.glass_frost",
			settings_row(&f, field_h),
			"Glass frost",
			&s.glass_frost,
			f64(config.GLASS_FROST_MIN),
			f64(config.GLASS_FROST_MAX),
		)
		reset_row := settings_row(&f, dp(a, SETTINGS_CONTROL_H))
		reset_rect := cut_left(&reset_row, button_width(a, "Reset appearance"))
		if button(a, id_of("settings.appearance_reset"), reset_rect, "Reset appearance") {
			s.ambient_brightness = f64(config.DEFAULT_AMBIENT_BRIGHTNESS)
			s.ambient_softness = f64(config.DEFAULT_AMBIENT_SOFTNESS)
			s.glass_frost = f64(config.DEFAULT_GLASS_FROST)
			s.glass_accent = accent_style_from_name(config.DEFAULT_GLASS_ACCENT)
			a.dirty = true
		}
	}

	settings_section(a, &f, "Folders")
	row = settings_row(&f, field_h)
	settings_path_field(a, "settings.buffer_dir", row, "Rolling buffer", .Buffer_Dir, submit)
	row = settings_row(&f, field_h)
	settings_path_field(a, "settings.clips_dir", row, "Saved clips", .Clips_Dir, submit)

	settings_section(a, &f, "Windows")
	settings_check(a, &f, "settings.with_windows", "Start with Windows", &s.with_windows)
	settings_check(a, &f, "settings.to_tray", "Minimize to tray on close", &s.to_tray)

	// The picker open over the form has the wheel.
	scroll_end(a, scroll_id, &s.scroll, r, f.y - f.gap + pad_y - origin, wheel = !s.games_menu.open)
}

// The height of a labelled field: label, gap, control.
@(private = "file")
settings_field_h :: proc(a: ^App) -> f32 {
	return dp(a, SETTINGS_LABEL_H) + dp(a, SETTINGS_LABEL_GAP) + dp(a, SETTINGS_CONTROL_H)
}

// The recording quality choices' labels and tooltips.
@(private = "file")
SETTINGS_QUALITY_LABELS := [obs.Recording_Quality]string {
	.High     = "High",
	.Balanced = "Balanced",
	.Compact  = "Compact",
}
@(private = "file")
SETTINGS_QUALITY_TIPS := [obs.Recording_Quality]string {
	.High     = "Near-lossless detail for editing; the largest files.",
	.Balanced = "Good detail with much smaller files.",
	.Compact  = "The smallest files; fast motion looks softer.",
}

/*
The event categories H and L jump to, as chips under their label, each lit unless the jump skips it. A
skipped category is passed over while a lit one shows in the event filter; with none showing, H and L go
to every event the filter shows (events.jump_hidden). The chips wrap when the form is too narrow.
*/
@(private = "file")
settings_jump_field :: proc(a: ^App, f: ^Settings_Form) {
	s := &a.settings
	pal := palette(a)
	labels := EVENT_CATEGORY_LABELS
	gap, chip_h := dp(a, SETTINGS_BUTTON_GAP), dp(a, SETTINGS_CHIP_H)
	// Laid out first, relative to the chips' top left, so the row is taken at its height.
	chips: [events.Category]Rect
	x, y: f32
	for c in events.Category {
		w := button_width(a, labels[c], .None, .Chip)
		if x > 0 && x + w > f.width {x, y = 0, y + chip_h + gap}
		chips[c] = {x, y, w, chip_h}
		x += w + gap
	}
	label_h := dp(a, SETTINGS_LABEL_H)
	r := settings_row(f, label_h + dp(a, SETTINGS_LABEL_GAP) + y + chip_h)
	label_rect := Rect{r.x, r.y, r.width, label_h}
	text(a, label_rect, "H and L jump to", .Small, pal.muted)
	text(a, label_rect, "Else any shown event", .Small, pal.muted, .Right)
	top := r.y + label_h + dp(a, SETTINGS_LABEL_GAP)
	for c in events.Category {
		chip := chips[c]
		chip.x += r.x
		chip.y += top
		if button(a, id_of("settings.jump", int(c)), chip, labels[c], .Chip, selected = c not_in s.jump_skipped) {
			s.jump_skipped ~= {c}
			a.dirty = true
		}
	}
}

// Draws the Clipmos profile's recording quality as segment buttons under their label, which notes that Set
// Up OBS applies the choice.
@(private = "file")
settings_quality_field :: proc(a: ^App, r: Rect) {
	s := &a.settings
	pal := palette(a)
	r := r
	label_rect := cut_top(&r, dp(a, SETTINGS_LABEL_H))
	text(a, label_rect, "Recording Quality", .Small, pal.muted)
	text(a, label_rect, "Applied by Set Up OBS", .Small, pal.muted, .Right)
	_ = cut_top(&r, dp(a, SETTINGS_LABEL_GAP))
	for quality in obs.Recording_Quality {
		label := SETTINGS_QUALITY_LABELS[quality]
		chip := cut_left(&r, button_width(a, label, .None, .Segment))
		id := id_of("settings.obs_quality", int(quality))
		tip := SETTINGS_QUALITY_TIPS[quality]
		if button(a, id, chip, label, .Segment, selected = s.obs_quality == quality, tooltip = tip) {
			s.obs_quality = quality
			a.dirty = true
		}
		_ = cut_left(&r, dp(a, 2))
	}
}

// Draws the Style choice, Glassy | Opaque, as a segmented pair whose accent pill slides between them.
@(private = "file")
settings_style_field :: proc(a: ^App, r: Rect) {
	s := &a.settings
	ids := [2]Id{id_of("settings.style.glassy"), id_of("settings.style.opaque")}
	options := [2]string{"Glassy", "Opaque"}
	pick_glassy, pick_opaque := settings_pair_field(a, r, "Style", options, ids, &s.style_slide, s.style_opaque)
	if pick_glassy && s.style_opaque {
		s.style_opaque = false
		a.dirty = true
	}
	if pick_opaque && !s.style_opaque {
		s.style_opaque = true
		a.dirty = true
	}
}

// Draws Glassy's accent style choice, Vibrancy | Aurora; Opaque always draws Aurora.
@(private = "file")
settings_accent_field :: proc(a: ^App, r: Rect) {
	s := &a.settings
	ids := [2]Id{id_of("settings.accent.vibrancy"), id_of("settings.accent.aurora")}
	aurora := s.glass_accent == .Aurora
	options := [2]string{"Vibrancy", "Aurora"}
	pick_vibrancy, pick_aurora := settings_pair_field(a, r, "Accent", options, ids, &s.accent_slide, aurora)
	if pick_vibrancy && aurora {
		s.glass_accent = .Vibrancy
		a.dirty = true
	}
	if pick_aurora && !aurora {
		s.glass_accent = .Aurora
		a.dirty = true
	}
}

// A labelled two-option segmented pair; true for the option clicked.
@(private = "file")
settings_pair_field :: proc(
	a: ^App,
	r: Rect,
	label: string,
	options: [2]string,
	ids: [2]Id,
	slide: ^ui.Motion,
	right_selected: bool,
) -> (
	pick_left, pick_right: bool,
) {
	r := r
	text(a, cut_top(&r, dp(a, SETTINGS_LABEL_H)), label, .Small, palette(a).muted)
	_ = cut_top(&r, dp(a, SETTINGS_LABEL_GAP))
	pad := dp(a, TOPBAR_SEGMENT_PAD)
	left_w := max(button_width(a, options[0], .None, .Segment), dp(a, 78))
	right_w := max(button_width(a, options[1], .None, .Segment), dp(a, 78))
	group := Rect{r.x, r.y, left_w + right_w + pad * 3, r.height}
	left_r := Rect{group.x + pad, group.y + pad, left_w, group.height - pad * 2}
	right_r := Rect{left_r.x + left_w + pad, group.y + pad, right_w, group.height - pad * 2}
	return segment_pair(
		a,
		group,
		left_r,
		right_r,
		slide,
		right_selected,
		ids[0],
		ids[1],
		options[0],
		options[1],
		bordered = true,
	)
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
	label := "Watched games"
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
	modal_leave(a, SETTINGS_MODAL)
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
	c.obs_recording_quality = RECORDING_QUALITY_NAMES[s.obs_quality]
	c.minimize_to_tray = s.to_tray
	c.auto_clip_bounds = s.auto_clip
	c.appearance_style = config.STYLE_OPAQUE if s.style_opaque else config.STYLE_GLASSY
	c.glass_accent = ACCENT_STYLE_NAMES[s.glass_accent]
	c.ambient_brightness = int(math.round(s.ambient_brightness))
	c.ambient_softness = int(math.round(s.ambient_softness))
	c.glass_frost = int(math.round(s.glass_frost))
	c.cursor_hide_ms = int(math.round(s.cursor_hide * 1000))
	c.fullscreen_flash_ms = int(math.round(s.fullscreen_flash * 1000))
	c.jump_skipped_event_categories = make([dynamic]string, context.temp_allocator)
	category_names := events.CATEGORY_NAMES
	for category in s.jump_skipped {
		append(&c.jump_skipped_event_categories, category_names[category])
	}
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
