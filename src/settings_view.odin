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

// Settings panel metrics in DIPs (spec-buffer-ui 7).
SETTINGS_WIDTH :: 520
SETTINGS_MAX_FRACTION :: 0.92
SETTINGS_PAD_X :: 20
SETTINGS_PAD_Y :: 18
SETTINGS_GAP :: 12
SETTINGS_GRID_GAP :: 10
SETTINGS_LABEL_H :: 16
SETTINGS_LABEL_GAP :: 4
SETTINGS_CONTROL_H :: 28
SETTINGS_CHECK_H :: 22
SETTINGS_HEADER_H :: 28
SETTINGS_FOOTER_MARGIN :: 6
SETTINGS_FOOTER_GAP :: 8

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
	to_tray:          bool,
	auto_clip:        bool,
	watched_games:    Field,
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
The modal panel over a scrim: two-column form, Cancel / Save Settings. Escape or a scrim click cancels;
Enter in a text field saves. A failed save keeps the panel open with the draft.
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
	if s.games_menu.open && key_pressed(a, .Escape) {
		games_menu_close(&s.games_menu)
	} else if key_pressed(a, .Escape) {
		settings_close(a)
		return
	}

	width := min(dp(a, SETTINGS_WIDTH), math.round(f32(a.width) * SETTINGS_MAX_FRACTION))
	body_h := 5 * dp(a, SETTINGS_CHECK_H) + 8 * settings_field_h(a) + 13 * dp(a, SETTINGS_GRID_GAP)
	body_h += dp(a, SETTINGS_CONTROL_H)
	height := 2 * dp(a, SETTINGS_PAD_Y) + dp(a, SETTINGS_HEADER_H) + 2 * dp(a, SETTINGS_GAP) + body_h
	height += dp(a, SETTINGS_FOOTER_MARGIN) + dp(a, SETTINGS_CONTROL_H)
	panel := Rect {
		math.round((window.width - width) / 2),
		math.round(max(0, (window.height - height) / 2)),
		width,
		height,
	}
	fill(a, panel, pal.surface, ui.RADIUS_OVERLAY * a.scale)
	stroke(a, panel, pal.border, ui.RADIUS_OVERLAY * a.scale)
	// The panel swallows clicks on its background so they never reach the scrim.
	_ = interact(a, id_of("settings.panel"), panel)

	content := rect_inset(panel, dp(a, SETTINGS_PAD_X), dp(a, SETTINGS_PAD_Y))
	header := cut_top(&content, dp(a, SETTINGS_HEADER_H))
	close_rect := cut_right(&header, dp(a, SETTINGS_HEADER_H))
	text(a, header, "Clipmos Settings", .Title, pal.text)
	if icon_button(a, id_of("settings.close"), close_rect, .Close, "Close") {
		settings_close(a)
		return
	}
	_ = cut_top(&content, dp(a, SETTINGS_GAP))

	submit := false
	grid_gap := dp(a, SETTINGS_GRID_GAP)
	half := (content.width - grid_gap) / 2
	check_h := dp(a, SETTINGS_CHECK_H)
	field_h := settings_field_h(a)

	row := cut_top(&content, check_h)
	label_auto := "Auto-record rolling buffer whenever a watched game is running"
	_ = checkbox(a, id_of("settings.auto_record"), row, label_auto, &s.auto_record)
	_ = cut_top(&content, grid_gap)
	row = cut_top(&content, check_h)
	label_launch := "Auto-launch OBS minimized if not running"
	_ = checkbox(a, id_of("settings.auto_launch_obs"), row, label_launch, &s.auto_launch_obs)
	_ = cut_top(&content, grid_gap)
	row = cut_top(&content, check_h)
	label_profile := "Use a dedicated Clipmos OBS profile"
	_ = checkbox(a, id_of("settings.obs_profile"), row, label_profile, &s.obs_profile)
	_ = cut_top(&content, grid_gap)
	row = cut_top(&content, check_h)
	_ = checkbox(a, id_of("settings.with_windows"), row, "Start Clipmos with Windows", &s.with_windows)
	_ = cut_top(&content, grid_gap)
	row = cut_top(&content, check_h)
	label_tray := "Minimize to system tray when closed"
	_ = checkbox(a, id_of("settings.to_tray"), row, label_tray, &s.to_tray)
	_ = cut_top(&content, grid_gap)
	row = cut_top(&content, check_h)
	label_clip := "Set the clip range for me (clicked rounds, a default end after Start clip)"
	_ = checkbox(a, id_of("settings.auto_clip"), row, label_clip, &s.auto_clip)
	_ = cut_top(&content, grid_gap)

	row = cut_top(&content, field_h)
	settings_games_field(a, row, &submit)
	_ = cut_top(&content, grid_gap)

	row = cut_top(&content, field_h)
	left := cut_left(&row, half)
	label_delay := "Auto-Stop Delay After Game Exits (secs)"
	settings_field(a, "settings.auto_stop", left, label_delay, &s.auto_stop_delay, "0–300", &submit, true)
	right := cut_right(&row, half)
	label_window := "Rapid Multikill Window (secs)"
	settings_field(a, "settings.multikill", right, label_window, &s.multikill_window, "3–60", &submit, true)
	_ = cut_top(&content, grid_gap)

	row = cut_top(&content, field_h)
	left = cut_left(&row, half)
	label_rolling := "Rolling Buffer Length (minutes)"
	settings_field(a, "settings.rolling", left, label_rolling, &s.rolling_minutes, "1–600", &submit, true)
	right = cut_right(&row, half)
	label_segment := "Segment Split Interval (seconds)"
	settings_field(a, "settings.segment", right, label_segment, &s.segment_seconds, "15–600", &submit, true)
	_ = cut_top(&content, grid_gap)

	row = cut_top(&content, field_h)
	left = cut_left(&row, half)
	settings_field(a, "settings.obs_host", left, "OBS WebSocket Host", &s.obs_host, "127.0.0.1", &submit)
	right = cut_right(&row, half)
	settings_field(a, "settings.obs_port", right, "OBS WebSocket Port", &s.obs_port, "1–65535", &submit, true)
	_ = cut_top(&content, grid_gap)

	row = cut_top(&content, field_h)
	left = cut_left(&row, half)
	label_password := "OBS WebSocket Password"
	secret := &s.obs_password
	settings_field(a, "settings.obs_password", left, label_password, secret, "", &submit, password = true)
	right = cut_right(&row, half)
	label_limit := "Clipboard Copy Limit (MB, 0 = none)"
	settings_field(a, "settings.copy_limit", right, label_limit, &s.copy_limit, "0–10000", &submit, true)
	_ = cut_top(&content, grid_gap)

	row = cut_top(&content, field_h)
	left = cut_left(&row, half)
	label_hold := "Hold , / . Playback Speed (%)"
	settings_field(a, "settings.frame_hold", left, label_hold, &s.frame_hold, "10–100", &submit, true)
	_ = cut_top(&content, grid_gap)

	row = cut_top(&content, dp(a, SETTINGS_CONTROL_H))
	setup_rect := cut_left(&row, button_width(a, "Set Up OBS"))
	setup_tip := "Turns on OBS's WebSocket, and the Clipmos profile when ticked. Close OBS first."
	setup_id := id_of("settings.setup_obs")
	if button(a, setup_id, setup_rect, "Set Up OBS", enabled = !obs_setup_running(a), tooltip = setup_tip) {
		obs_setup_run(a, s.obs_profile)
	}
	_ = cut_top(&content, grid_gap)

	row = cut_top(&content, field_h)
	settings_path_field(a, "settings.obs_exe_path", row, "OBS Executable", .Obs_Exe, &submit)
	_ = cut_top(&content, grid_gap)

	row = cut_top(&content, field_h)
	settings_path_field(a, "settings.buffer_dir", row, "Rolling Buffer Folder", .Buffer_Dir, &submit)
	_ = cut_top(&content, grid_gap)

	row = cut_top(&content, field_h)
	settings_path_field(a, "settings.clips_dir", row, "Saved Clips Folder", .Clips_Dir, &submit)

	footer := Rect {
		panel.x + dp(a, SETTINGS_PAD_X),
		panel.y + panel.height - dp(a, SETTINGS_PAD_Y) - dp(a, SETTINGS_CONTROL_H),
		panel.width - 2 * dp(a, SETTINGS_PAD_X),
		dp(a, SETTINGS_CONTROL_H),
	}
	save_w := button_width(a, "Save Settings", .None, .Primary)
	save_rect := cut_right(&footer, save_w)
	_ = cut_right(&footer, dp(a, SETTINGS_FOOTER_GAP))
	cancel_rect := cut_right(&footer, button_width(a, "Cancel"))
	if button(a, id_of("settings.cancel"), cancel_rect, "Cancel") {
		settings_close(a)
		return
	}
	if button(a, id_of("settings.save"), save_rect, "Save Settings", .Primary) {submit = true}
	games_menu_draw(a)
	if submit {settings_save(a)}
}

// The height of a labelled field: label, gap, control.
@(private = "file")
settings_field_h :: proc(a: ^App) -> f32 {
	return dp(a, SETTINGS_LABEL_H) + dp(a, SETTINGS_LABEL_GAP) + dp(a, SETTINGS_CONTROL_H)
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
	_ = cut_right(&r, dp(a, SETTINGS_FOOTER_GAP))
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
	_ = cut_right(&r, dp(a, SETTINGS_FOOTER_GAP))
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
