package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "clipmos:config"
import "clipmos:events"
import "clipmos:games"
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

/*
The settings panel's draft: a copy of the config the form edits, built on open and discarded on Cancel.
Save applies only the settings the form changed (`edited`), so a setting changed elsewhere meanwhile keeps
its new value. Text, paths and numbers are edited as text so they can be cleared and retyped (E15); `text`
holds that text for each of them. A file dialog runs on its own thread and is polled each pass.
*/
Settings_View :: struct {
	open:             bool,
	draft:            config.Config,
	edited:           bit_set[config.Setting],
	text:             [config.Setting]Field,
	// Start with Windows as the Run value showed it on open, and its draft; Save changes the value only when
	// they differ, so a value another Clipmos executable owns is left alone.
	with_windows:     bool,
	with_windows_was: bool,
	style_slide:      ui.Motion,
	accent_slide:     ui.Motion,
	games_menu:       Games_Menu,
	pick:             ^platform.File_Pick,
	// The path setting a running file dialog fills.
	pick_target:      config.Setting,
	scroll:           Scroll,
}

settings_destroy :: proc(a: ^App) {
	s := &a.settings
	if s.pick != nil {platform.file_pick_destroy(s.pick)}
	games_menu_close(&s.games_menu)
	for &f in s.text {field_destroy(&f)}
	config.config_destroy(&s.draft)
	s^ = {}
}

// Opens the panel with a draft of the current config.
settings_open :: proc(a: ^App) {
	s := &a.settings
	config.config_destroy(&s.draft)
	s.draft = config.config_clone(a.config)
	s.edited = {}
	for setting in config.Setting {settings_show(s, setting)}
	s.with_windows = settings_with_windows()
	s.with_windows_was = s.with_windows
	s.style_slide = {}
	ui.motion_target(&s.style_slide, 1 if s.draft.appearance_style == .Opaque else 0, 0, .Decelerate, false)
	s.accent_slide = {}
	ui.motion_target(&s.accent_slide, 1 if s.draft.glass_accent == .Aurora else 0, 0, .Decelerate, false)
	s.scroll = {}
	s.open = true
	modal_enter(a, SETTINGS_MODAL)
	focus_clear(a)
	a.dirty = true
}

// The settings the window shows: the draft while the panel is open, so appearance edits preview at once,
// else the config.
settings_shown :: proc(a: ^App) -> ^config.Config {
	return &a.settings.draft if a.settings.open else &a.config
}

/*
Called after a.config was replaced; `old` is the config before. An open panel's draft takes every setting
that changed, so a change saved elsewhere while it is open (Set Up OBS's port and password) shows there and
is not undone by the panel's Save.
*/
settings_config_changed :: proc(a: ^App, old: ^config.Config) {
	s := &a.settings
	if !s.open {return}
	for setting in config.Setting {
		if config.setting_equal(old, &a.config, setting) {continue}
		config.setting_copy(&s.draft, &a.config, setting)
		settings_show(s, setting)
	}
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
		field_set(&s.text[s.pick_target], paths[0])
		settings_edit_text(a, s.pick_target)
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
	if appearance(a).opaque {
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

@(private = "file")
settings_check_row :: proc(a: ^App, f: ^Settings_Form, key, label: string, value: ^bool) -> bool {
	return checkbox(a, id_of(key), settings_row(f, dp(a, SETTINGS_CHECK_H)), label, value)
}

@(private = "file")
settings_check :: proc(a: ^App, f: ^Settings_Form, key, label: string, setting: config.Setting) {
	s := &a.settings
	if settings_check_row(a, f, key, label, config.flag(&s.draft, setting)) {s.edited += {setting}}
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
	settings_check(a, &f, "settings.auto_record", "Auto-record watched games", .Auto_Record)
	settings_check(a, &f, "settings.auto_launch_obs", "Launch OBS minimized", .Auto_Launch_Obs)
	settings_games_field(a, settings_row(&f, field_h), submit)
	left, right := settings_columns(a, settings_row(&f, field_h))
	settings_field(a, "settings.auto_stop", left, "Auto-stop delay (s)", .Auto_Stop_Delay_Secs, submit)
	settings_field(a, "settings.multikill", right, "Multikill window (s)", .Multikill_Window_Secs, submit)
	left, right = settings_columns(a, settings_row(&f, field_h))
	settings_field(a, "settings.rolling", left, "Rolling buffer (min)", .Rolling_Minutes, submit)
	settings_field(a, "settings.segment", right, "Segment length (s)", .Segment_Seconds, submit)

	settings_section(a, &f, "Clips & Playback")
	settings_check(a, &f, "settings.auto_clip", "Auto-set clip end", .Auto_Clip_Bounds)
	left, right = settings_columns(a, settings_row(&f, field_h))
	settings_field(a, "settings.copy_limit", left, "Clipboard limit (MB)", .Copy_Limit_Mb, submit)
	settings_field(a, "settings.frame_hold", right, "Frame-hold speed (%)", .Frame_Hold_Speed_Pct, submit)
	hide_secs := f64(s.draft.cursor_hide_ms) / 1000
	hide := "Off" if hide_secs <= 0 else fmt.tprintf("%.2f s", hide_secs)
	row := settings_row(&f, field_h)
	step := SETTINGS_CURSOR_HIDE_STEP
	settings_slider(a, "settings.cursor_hide", row, "Hide cursor after", .Cursor_Hide_Ms, 1000, step, hide)
	flash := fmt.tprintf("%.1f s", f64(s.draft.fullscreen_flash_ms) / 1000)
	row = settings_row(&f, field_h)
	label := "Show fullscreen timeline for"
	step = SETTINGS_FULLSCREEN_FLASH_STEP
	settings_slider(a, "settings.fullscreen_flash", row, label, .Fullscreen_Flash_Ms, 1000, step, flash)
	settings_jump_field(a, &f)

	settings_section(a, &f, "OBS")
	settings_check(a, &f, "settings.obs_profile", "Use Clipmos OBS profile", .Use_Clipmos_Obs_Profile)
	if s.draft.use_clipmos_obs_profile {
		settings_quality_field(a, settings_row(&f, field_h))
	}
	left, right = settings_columns(a, settings_row(&f, field_h))
	settings_field(a, "settings.obs_host", left, "WebSocket host", .Obs_Host, submit)
	settings_field(a, "settings.obs_port", right, "WebSocket port", .Obs_Port, submit)
	left, right = settings_columns(a, settings_row(&f, field_h))
	label = "WebSocket password"
	settings_field(a, "settings.obs_password", left, label, .Obs_Password, submit, password = true)
	text(a, cut_top(&right, dp(a, SETTINGS_LABEL_H)), "OBS setup", .Small, palette(a).muted)
	_ = cut_top(&right, dp(a, SETTINGS_LABEL_GAP))
	setup_rect := cut_left(&right, button_width(a, "Set Up OBS"))
	setup_tip := "Turns on OBS's WebSocket, and the Clipmos profile when ticked. Close OBS first."
	setup_id := id_of("settings.setup_obs")
	if button(a, setup_id, setup_rect, "Set Up OBS", enabled = !obs_setup_running(a), tooltip = setup_tip) {
		obs_setup_run(a, s.draft.use_clipmos_obs_profile, s.draft.obs_recording_quality)
	}
	row = settings_row(&f, field_h)
	settings_path_field(a, "settings.obs_exe_path", row, "OBS executable", .Obs_Exe_Path, submit)

	settings_section(a, &f, "Appearance")
	settings_style_field(a, settings_row(&f, field_h))
	if s.draft.appearance_style == .Glassy {
		settings_accent_field(a, settings_row(&f, field_h))
		row = settings_row(&f, field_h)
		settings_slider(a, "settings.ambient_brightness", row, "Ambient glow brightness", .Ambient_Brightness)
		row = settings_row(&f, field_h)
		settings_slider(a, "settings.ambient_softness", row, "Ambient glow softness", .Ambient_Softness)
		row = settings_row(&f, field_h)
		settings_slider(a, "settings.glass_frost", row, "Glass frost", .Glass_Frost)
		reset_row := settings_row(&f, dp(a, SETTINGS_CONTROL_H))
		reset_rect := cut_left(&reset_row, button_width(a, "Reset appearance"))
		if button(a, id_of("settings.appearance_reset"), reset_rect, "Reset appearance") {
			defaults := config.config_default(a.paths, context.temp_allocator)
			for setting in ([?]config.Setting{.Ambient_Brightness, .Ambient_Softness, .Glass_Frost, .Glass_Accent}) {
				config.setting_copy(&s.draft, &defaults, setting)
				s.edited += {setting}
			}
			a.dirty = true
		}
	}

	settings_section(a, &f, "Folders")
	row = settings_row(&f, field_h)
	settings_path_field(a, "settings.buffer_dir", row, "Rolling buffer", .Buffer_Dir, submit)
	row = settings_row(&f, field_h)
	settings_path_field(a, "settings.clips_dir", row, "Saved clips", .Clips_Dir, submit)

	settings_section(a, &f, "Windows")
	_ = settings_check_row(a, &f, "settings.with_windows", "Start with Windows", &s.with_windows)
	settings_check(a, &f, "settings.to_tray", "Minimize to tray on close", .Minimize_To_Tray)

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
	skipped := events.hidden_from_names(s.draft.jump_skipped_event_categories[:])
	for c in events.Category {
		chip := chips[c]
		chip.x += r.x
		chip.y += top
		if button(a, id_of("settings.jump", int(c)), chip, labels[c], .Chip, selected = c not_in skipped) {
			skipped ~= {c}
			names := make([dynamic]string, context.temp_allocator)
			category_names := events.CATEGORY_NAMES
			for category in skipped {append(&names, category_names[category])}
			config.set_names(&s.draft, .Jump_Skipped_Event_Categories, names[:])
			s.edited += {.Jump_Skipped_Event_Categories}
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
		selected := s.draft.obs_recording_quality == quality
		if button(a, id, chip, label, .Segment, selected = selected, tooltip = tip) {
			s.draft.obs_recording_quality = quality
			s.edited += {.Obs_Recording_Quality}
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
	opaque := s.draft.appearance_style == .Opaque
	pick_glassy, pick_opaque := settings_pair_field(a, r, "Style", options, ids, &s.style_slide, opaque)
	if pick_glassy || pick_opaque {
		s.draft.appearance_style = .Opaque if pick_opaque else .Glassy
		s.edited += {.Appearance_Style}
		a.dirty = true
	}
}

// Draws Glassy's accent style choice, Vibrancy | Aurora; Opaque always draws Aurora.
@(private = "file")
settings_accent_field :: proc(a: ^App, r: Rect) {
	s := &a.settings
	ids := [2]Id{id_of("settings.accent.vibrancy"), id_of("settings.accent.aurora")}
	aurora := s.draft.glass_accent == .Aurora
	options := [2]string{"Vibrancy", "Aurora"}
	pick_vibrancy, pick_aurora := settings_pair_field(a, r, "Accent", options, ids, &s.accent_slide, aurora)
	if pick_vibrancy || pick_aurora {
		s.draft.glass_accent = .Aurora if pick_aurora else .Vibrancy
		s.edited += {.Glass_Accent}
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
	pick_left, pick_right = segment_pair(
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
	)
	stroke(a, group, palette(a).border, ui.pill_radius(group), 1)
	return
}

// Draws a label with its live readout (a percentage unless `readout` is given) above a slider over the
// count `setting` divided by `scale`, moving in `step`s; changes preview immediately.
@(private = "file")
settings_slider :: proc(
	a: ^App,
	key: string,
	r: Rect,
	label: string,
	setting: config.Setting,
	scale: f64 = 1,
	step: f64 = 1,
	readout := "",
) {
	s := &a.settings
	pal := palette(a)
	info := &config.SETTINGS[setting]
	number := config.number(&s.draft, setting)
	value := f64(number^) / scale
	r := r
	label_rect := cut_top(&r, dp(a, SETTINGS_LABEL_H))
	text(a, label_rect, label, .Small, pal.muted)
	shown := readout if len(readout) > 0 else fmt.tprintf("%.0f%%", value)
	text(a, label_rect, shown, .Mono, pal.text, .Right)
	_ = cut_top(&r, dp(a, SETTINGS_LABEL_GAP))
	if slider(a, id_of(key), r, &value, f64(info.min) / scale, f64(info.max) / scale, step) {
		number^ = int(math.round(value * scale))
		s.edited += {setting}
		a.dirty = true
	}
}

// Draws a label above the text field of the text, path, port or count `setting`, with its range as the
// placeholder of a number; Enter in it sets `submit`.
@(private = "file")
settings_field :: proc(
	a: ^App,
	key: string,
	r: Rect,
	label: string,
	setting: config.Setting,
	submit: ^bool,
	password := false,
) {
	info := &config.SETTINGS[setting]
	r := r
	label_rect := cut_top(&r, dp(a, SETTINGS_LABEL_H))
	text(a, label_rect, label, .Small, palette(a).muted)
	_ = cut_top(&r, dp(a, SETTINGS_LABEL_GAP))
	digits := info.kind == .Port || info.kind == .Count
	placeholder := fmt.tprintf("%d–%d", info.min, info.max) if digits else info.text
	f := &a.settings.text[setting]
	changed, submitted := text_field(a, id_of(key), r, f, placeholder, password, digits)
	if changed {settings_edit_text(a, setting)}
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
	f := &s.text[.Watched_Games]
	changed, submitted := text_field(a, id_of("settings.watched_games"), r, f, config.DEFAULT_WATCHED_GAME)
	if changed {settings_edit_text(a, .Watched_Games)}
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
	setting: config.Setting,
	submit: ^bool,
) {
	s := &a.settings
	f := &s.text[setting]
	r := r
	label_rect := cut_top(&r, dp(a, SETTINGS_LABEL_H))
	text(a, label_rect, label, .Small, palette(a).muted)
	_ = cut_top(&r, dp(a, SETTINGS_LABEL_GAP))
	browse_rect := cut_right(&r, button_width(a, "Browse", .Folder))
	_ = cut_right(&r, dp(a, SETTINGS_BUTTON_GAP))
	changed, submitted := text_field(a, id_of(key), r, f, "")
	if changed {settings_edit_text(a, setting)}
	if submitted {submit^ = true}
	if button(a, id_of(key, 1), browse_rect, "Browse", .Normal, .Folder, enabled = s.pick == nil) {
		options := platform.File_Pick_Options{mode = .Folder, directory = field_text(f)}
		filters := [?]platform.File_Filter{{"Programs", "*.exe"}}
		failure := "Could not open the folder dialog"
		if setting == .Obs_Exe_Path {
			path := strings.trim_space(field_text(f))
			slash := strings.last_index_any(path, `\/`)
			options = {mode = .Open, filters = filters[:], directory = path[:max(slash, 0)]}
			failure = "Could not open the file dialog"
		}
		s.pick = platform.file_pick_start(&a.desktop, a.window, options)
		s.pick_target = setting
		if s.pick == nil {notify(a, .Error, failure)}
	}
}

// Takes the text of `setting`'s field into the draft.
settings_edit_text :: proc(a: ^App, setting: config.Setting) {
	s := &a.settings
	text := field_text(&s.text[setting])
	if setting == .Watched_Games {
		config.set_names(&s.draft, setting, games.watched_parse(text, context.temp_allocator))
	} else {
		config.setting_parse(&s.draft, setting, text, &a.config)
	}
	s.edited += {setting}
}

// Shows the draft's `setting` in its text field, when the form edits it as text.
@(private = "file")
settings_show :: proc(s: ^Settings_View, setting: config.Setting) {
	#partial switch config.SETTINGS[setting].kind {
	case .Text, .Path, .Port, .Count:
		field_set(&s.text[setting], config.setting_text(&s.draft, setting, context.temp_allocator))
	case .Names:
		if setting == .Watched_Games {
			field_set(&s.text[setting], games.watched_format(s.draft.watched_games[:], context.temp_allocator))
		}
	}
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
	config.config_destroy(&s.draft)
	modal_leave(a, SETTINGS_MODAL)
	games_menu_close(&s.games_menu)
	focus_clear(a)
	a.dirty = true
}

/*
Saves the config with the settings the form changed (an empty game list becomes cs2.exe in config_clamp),
then changes Start with Windows when its box changed. On success the panel closes; on failure the toast says
why and the draft stays.
*/
@(private = "file")
settings_save :: proc(a: ^App) {
	s := &a.settings
	c := config.config_clone(a.config, context.temp_allocator)
	for setting in s.edited {config.setting_copy(&c, &s.draft, setting)}
	if message, ok := services_apply_config(a, c); !ok {
		notify(a, .Error, fmt.tprintf("Failed to save settings: %s", message))
		return
	}
	notify(a, .Success, "Settings saved")
	if s.with_windows != s.with_windows_was {
		if !settings_apply_with_windows(s.with_windows) {
			notify(a, .Error, "Could not change Start Clipmos with Windows.")
			return
		}
		s.with_windows_was = s.with_windows
	}
	settings_close(a)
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
