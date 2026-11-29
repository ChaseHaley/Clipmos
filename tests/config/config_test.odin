package config_test

import "core:os"
import "core:strings"
import "core:testing"
import "clipmos:config"
import "clipmos:events"
import "clipmos:obs"

// Every test works in a temporary folder of its own: its data folder and videos root sit inside it, so no
// test reads or writes the user's real %LOCALAPPDATA%\Clipmos or Videos folder.

@(private = "file")
Fixture :: struct {
	root:  string,
	paths: config.Paths,
}

@(private = "file")
fixture_make :: proc(t: ^testing.T) -> (f: Fixture, ok: bool) {
	root, err := os.make_directory_temp("", "clipmos_config_test_*", context.allocator)
	if !testing.expectf(t, err == nil, "could not make a temp folder: %v", err) {
		return {}, false
	}
	data_dir := strings.concatenate({root, `\data`})
	defer delete(data_dir)
	videos_root := strings.concatenate({root, `\videos\Clipmos`})
	defer delete(videos_root)
	return Fixture{root = root, paths = config.paths_at(data_dir, videos_root)}, true
}

@(private = "file")
fixture_destroy :: proc(f: ^Fixture) {
	_ = os.remove_all(f.root)
	delete(f.root)
	config.paths_destroy(&f.paths)
}

// Writes text as the fixture's config.json, creating the data folder first.
@(private = "file")
write_config_file :: proc(t: ^testing.T, f: Fixture, text: string) -> bool {
	_ = os.make_directory_all(f.paths.data_dir)
	err := os.write_entire_file(f.paths.config_file, text)
	return testing.expectf(t, err == nil, "could not write config.json: %v", err)
}

@(private = "file")
read_config_file :: proc(t: ^testing.T, f: Fixture) -> (text: string, ok: bool) {
	data, err := os.read_entire_file(f.paths.config_file, context.allocator)
	if !testing.expectf(t, err == nil, "could not read config.json: %v", err) {
		return "", false
	}
	return string(data), true
}

@(private = "file")
expect_same_config :: proc(t: ^testing.T, got, want: config.Config) {
	got, want := got, want
	for s in config.Setting {
		testing.expectf(t, config.setting_equal(&got, &want, s), "%s differs", config.SETTINGS[s].key)
	}
}

@(private = "file")
expect_games :: proc(t: ^testing.T, c: config.Config, want: []string) {
	if !testing.expectf(t, len(c.watched_games) == len(want), "watched_games %v, want %v", c.watched_games, want) {
		return
	}
	for name, i in want {
		testing.expect_value(t, c.watched_games[i], name)
	}
}

// Loads text as config.json and checks that the result is the whole default config.
@(private = "file")
expect_load_gives_defaults :: proc(t: ^testing.T, text: string) {
	f, ok := fixture_make(t)
	if !ok {
		return
	}
	defer fixture_destroy(&f)
	if !write_config_file(t, f, text) {
		return
	}
	got := config.config_load(f.paths)
	defer config.config_destroy(&got)
	want := config.config_default(f.paths)
	defer config.config_destroy(&want)
	testing.expectf(t, got.obs_host == want.obs_host, "%q gave obs_host %q", text, got.obs_host)
	expect_same_config(t, got, want)
}

@(test)
test_defaults_when_file_missing :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {
		return
	}
	defer fixture_destroy(&f)

	c := config.config_load(f.paths)
	defer config.config_destroy(&c)

	testing.expect_value(t, c.obs_host, "127.0.0.1")
	testing.expect_value(t, c.obs_port, 4455)
	testing.expect_value(t, c.obs_password, "")
	testing.expect_value(t, c.obs_exe_path, `C:\Program Files\obs-studio\bin\64bit\obs64.exe`)
	buffer_dir := strings.concatenate({f.root, `\videos\Clipmos\buffer`})
	defer delete(buffer_dir)
	clips_dir := strings.concatenate({f.root, `\videos\Clipmos\clips`})
	defer delete(clips_dir)
	testing.expect_value(t, c.buffer_dir, buffer_dir)
	testing.expect_value(t, c.clips_dir, clips_dir)
	testing.expect_value(t, c.rolling_minutes, 120)
	testing.expect_value(t, c.segment_seconds, 60)
	testing.expect_value(t, c.gsi_port, 3073)
	testing.expect_value(t, c.auto_record, true)
	testing.expect_value(t, c.auto_launch_obs, true)
	testing.expect_value(t, c.use_clipmos_obs_profile, false)
	testing.expect_value(t, c.obs_recording_quality, obs.Recording_Quality.High)
	testing.expect_value(t, c.auto_stop_delay_secs, 15)
	expect_games(t, c, {"cs2.exe"})
	testing.expect_value(t, c.multikill_window_secs, 12)
	testing.expect_value(t, c.buffer_volume, 100)
	testing.expect_value(t, c.buffer_muted, false)
	testing.expect_value(t, c.editor_volume, 100)
	testing.expect_value(t, c.editor_muted, false)
	testing.expect_value(t, c.copy_limit_mb, 500)
	testing.expect_value(t, c.minimize_to_tray, true)

	// Loading creates the folders but never writes the file.
	testing.expect(t, os.is_directory(buffer_dir), "buffer folder not created")
	testing.expect(t, os.is_directory(clips_dir), "clips folder not created")
	testing.expect(t, os.is_directory(f.paths.audio_cache_dir), "audio cache folder not created")
	testing.expect(t, !os.exists(f.paths.config_file), "loading wrote config.json")
}

@(test)
test_paths_at_layout :: proc(t: ^testing.T) {
	p := config.paths_at(`C:\data\Clipmos`, `C:\videos\Clipmos`)
	defer config.paths_destroy(&p)
	testing.expect_value(t, p.data_dir, `C:\data\Clipmos`)
	testing.expect_value(t, p.config_file, `C:\data\Clipmos\config.json`)
	testing.expect_value(t, p.events_file, `C:\data\Clipmos\events.json`)
	testing.expect_value(t, p.probe_cache_file, `C:\data\Clipmos\probe_cache.json`)
	testing.expect_value(t, p.montage_file, `C:\data\Clipmos\montage.json`)
	testing.expect_value(t, p.audio_cache_dir, `C:\data\Clipmos\audio_cache`)
	testing.expect_value(t, p.clipboard_dir, `C:\data\Clipmos\clipboard`)
	testing.expect_value(t, p.videos_root, `C:\videos\Clipmos`)
}

@(test)
test_paths_resolve_ends_in_clipmos :: proc(t: ^testing.T) {
	p := config.paths_resolve()
	defer config.paths_destroy(&p)
	testing.expectf(t, strings.has_suffix(p.data_dir, `\Clipmos`), "data_dir %q", p.data_dir)
	testing.expectf(t, strings.has_suffix(p.videos_root, `\Clipmos`), "videos_root %q", p.videos_root)
}

@(test)
test_save_load_round_trip :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {
		return
	}
	defer fixture_destroy(&f)

	c := config.config_default(f.paths)
	defer config.config_destroy(&c)
	delete(c.obs_host, c.allocator)
	c.obs_host = strings.clone("192.168.1.20")
	delete(c.obs_password, c.allocator)
	// Quotes, backslashes, control characters and non-ASCII text must all survive the file.
	c.obs_password = strings.clone("p\"a\\ss\n\t\x01é")
	delete(c.obs_exe_path, c.allocator)
	c.obs_exe_path = strings.clone(`D:\OBS\bin\64bit\obs64.exe`)
	delete(c.buffer_dir, c.allocator)
	c.buffer_dir = strings.concatenate({f.root, `\rec\buffer`})
	delete(c.clips_dir, c.allocator)
	c.clips_dir = strings.concatenate({f.root, `\rec\clips`})
	c.obs_port = 4460
	c.rolling_minutes = 30
	c.segment_seconds = 45
	c.gsi_port = 3080
	c.auto_record = false
	c.auto_launch_obs = false
	c.use_clipmos_obs_profile = true
	c.obs_recording_quality = .Compact
	c.auto_stop_delay_secs = 0
	append(&c.watched_games, strings.clone("valorant.exe"))
	c.multikill_window_secs = 20
	c.buffer_volume = 35
	c.buffer_muted = true
	c.editor_volume = 60
	c.editor_muted = true
	c.copy_limit_mb = 20
	c.minimize_to_tray = false
	c.frame_hold_speed_pct = 50
	c.auto_clip_bounds = false
	c.fullscreen_dock_pinned = true
	c.hidden_event_categories = {.Deaths, .Rounds}
	c.jump_skipped_event_categories = {.Deaths, .Bomb}
	c.appearance_style = .Opaque
	c.glass_accent = .Aurora
	c.ambient_brightness = 10
	c.ambient_softness = 20
	c.glass_frost = 90
	c.cursor_hide_ms = 500
	c.fullscreen_flash_ms = 9000
	// Every setting differs from its default, so a decode or encode mistake for any of them shows.
	defaults := config.config_default(f.paths)
	defer config.config_destroy(&defaults)
	for s in config.Setting {
		testing.expectf(t, !config.setting_equal(&c, &defaults, s), "%s is its default", config.SETTINGS[s].key)
	}

	message, saved := config.config_save(c, f.paths)
	if !testing.expectf(t, saved, "save failed: %s", message) {
		return
	}
	loaded := config.config_load(f.paths)
	defer config.config_destroy(&loaded)
	expect_same_config(t, loaded, c)
}

@(test)
test_save_clamps_and_replaces_file :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {
		return
	}
	defer fixture_destroy(&f)
	if !write_config_file(t, f, `{"segment_seconds": 300}`) {
		return
	}

	c := config.config_default(f.paths)
	defer config.config_destroy(&c)
	c.segment_seconds = 0
	message, saved := config.config_save(c, f.paths)
	if !testing.expectf(t, saved, "save failed: %s", message) {
		return
	}
	// The caller's config is not changed; the file holds the clamped value.
	testing.expect_value(t, c.segment_seconds, 0)
	loaded := config.config_load(f.paths)
	defer config.config_destroy(&loaded)
	testing.expect_value(t, loaded.segment_seconds, 15)

	temp_file := strings.concatenate({f.paths.config_file, ".tmp"})
	defer delete(temp_file)
	testing.expect(t, !os.exists(temp_file), "temporary file left behind")
}

@(test)
test_invalid_json_gives_defaults_and_keeps_file :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {
		return
	}
	defer fixture_destroy(&f)
	bad := `{"obs_host": "10.0.0.2", "obs_port": `
	if !write_config_file(t, f, bad) {
		return
	}

	c := config.config_load(f.paths)
	defer config.config_destroy(&c)
	testing.expect_value(t, c.obs_host, "127.0.0.1")
	testing.expect_value(t, c.obs_port, 4455)

	text, read_ok := read_config_file(t, f)
	if !read_ok {
		return
	}
	defer delete(text)
	testing.expect_value(t, text, bad)
}

@(test)
test_invalid_files_give_whole_defaults :: proc(t: ^testing.T) {
	cases := []string {
		``,
		`not json`,
		`[1, 2]`,
		`"text"`,
		`{"obs_host": "10.0.0.2"} trailing`,
		// JSON5 additions are not JSON.
		`{obs_host: "10.0.0.2"}`,
		// Wrong types.
		`{"obs_host": "10.0.0.2", "obs_port": "4455"}`,
		`{"obs_host": "10.0.0.2", "buffer_muted": "true"}`,
		`{"obs_host": "10.0.0.2", "buffer_volume": -1}`,
		`{"obs_host": "10.0.0.2", "editor_muted": 0}`,
		`{"obs_host": "10.0.0.2", "editor_volume": 50.5}`,
		`{"obs_host": "10.0.0.2", "obs_password": null}`,
		`{"obs_host": "10.0.0.2", "auto_record": 1}`,
		`{"obs_host": "10.0.0.2", "minimize_to_tray": "false"}`,
		`{"obs_host": "10.0.0.2", "rolling_minutes": 30.5}`,
		`{"obs_host": "10.0.0.2", "rolling_minutes": 30.0}`,
		`{"obs_host": "10.0.0.2", "watched_games": "cs2.exe"}`,
		`{"obs_host": "10.0.0.2", "watched_games": ["cs2.exe", 1]}`,
		`{"obs_host": "10.0.0.2", "glass_accent": 1}`,
		`{"obs_host": 7}`,
		// Out of range for the field's type.
		`{"obs_host": "10.0.0.2", "obs_port": 65536}`,
		`{"obs_host": "10.0.0.2", "gsi_port": -1}`,
		`{"obs_host": "10.0.0.2", "segment_seconds": -5}`,
		// Duplicate keys.
		`{"obs_host": "10.0.0.2", "obs_host": "10.0.0.3"}`,
	}
	for text in cases {
		expect_load_gives_defaults(t, text)
	}
}

@(test)
test_missing_keys_default_and_unknown_keys_ignored :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {
		return
	}
	defer fixture_destroy(&f)
	text := `{"obs_host": "10.0.0.2", "auto_record": false, "minimize_to_tray": false, ` +
		`"unknown": {"nested": [1, 2.5, null]}}`
	if !write_config_file(t, f, text) {
		return
	}

	got := config.config_load(f.paths)
	defer config.config_destroy(&got)
	want := config.config_default(f.paths)
	defer config.config_destroy(&want)
	delete(want.obs_host, want.allocator)
	want.obs_host = strings.clone("10.0.0.2")
	want.auto_record = false
	want.minimize_to_tray = false
	expect_same_config(t, got, want)
}

@(test)
test_load_clamps_values :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {
		return
	}
	defer fixture_destroy(&f)
	text := `{
  "obs_port": 0,
  "gsi_port": 0,
  "rolling_minutes": 1000,
  "segment_seconds": 0,
  "auto_stop_delay_secs": 9999,
  "multikill_window_secs": 1,
  "buffer_volume": 250,
  "editor_volume": 101,
  "glass_accent": "neon"
}`
	if !write_config_file(t, f, text) {
		return
	}

	c := config.config_load(f.paths)
	defer config.config_destroy(&c)
	testing.expect_value(t, c.obs_port, 1)
	testing.expect_value(t, c.gsi_port, 1)
	testing.expect_value(t, c.rolling_minutes, 600)
	testing.expect_value(t, c.segment_seconds, 15)
	testing.expect_value(t, c.auto_stop_delay_secs, 300)
	testing.expect_value(t, c.multikill_window_secs, 3)
	testing.expect_value(t, c.buffer_volume, 100)
	testing.expect_value(t, c.editor_volume, 100)
	// An unknown name gives the default.
	testing.expect_value(t, c.glass_accent, config.Glass_Accent.Vibrancy)
}

@(test)
test_clamp_limits :: proc(t: ^testing.T) {
	p := config.paths_at(`C:\data`, `C:\videos`)
	defer config.paths_destroy(&p)
	c := config.config_default(p)
	defer config.config_destroy(&c)

	c.obs_port = 70000
	c.gsi_port = 70000
	c.rolling_minutes = 0
	c.segment_seconds = 601
	c.auto_stop_delay_secs = -1
	c.multikill_window_secs = 61
	c.buffer_volume = 101
	c.editor_volume = 500
	c.copy_limit_mb = -1
	config.config_clamp(&c)
	testing.expect_value(t, c.obs_port, 65535)
	testing.expect_value(t, c.gsi_port, 65535)
	testing.expect_value(t, c.rolling_minutes, 1)
	testing.expect_value(t, c.segment_seconds, 600)
	testing.expect_value(t, c.auto_stop_delay_secs, 0)
	testing.expect_value(t, c.multikill_window_secs, 60)
	testing.expect_value(t, c.buffer_volume, 100)
	testing.expect_value(t, c.editor_volume, 100)
	testing.expect_value(t, c.copy_limit_mb, 0)
	c.copy_limit_mb = 20_000
	config.config_clamp(&c)
	testing.expect_value(t, c.copy_limit_mb, 10_000)
	// The fullscreen timeline shows for 1 to 10 seconds.
	c.fullscreen_flash_ms = 0
	config.config_clamp(&c)
	testing.expect_value(t, c.fullscreen_flash_ms, 1000)
	c.fullscreen_flash_ms = 60_000
	config.config_clamp(&c)
	testing.expect_value(t, c.fullscreen_flash_ms, 10_000)

	// Values inside the ranges are kept.
	c.rolling_minutes = 120
	c.segment_seconds = 15
	c.auto_stop_delay_secs = 300
	c.multikill_window_secs = 3
	c.buffer_volume = 0
	c.editor_volume = 0
	config.config_clamp(&c)
	testing.expect_value(t, c.rolling_minutes, 120)
	testing.expect_value(t, c.segment_seconds, 15)
	testing.expect_value(t, c.auto_stop_delay_secs, 300)
	testing.expect_value(t, c.multikill_window_secs, 3)
	testing.expect_value(t, c.buffer_volume, 0)
	testing.expect_value(t, c.editor_volume, 0)
}

@(test)
test_watched_games_trimmed_and_fallback :: proc(t: ^testing.T) {
	Case :: struct {
		text: string,
		want: []string,
	}
	cases := []Case {
		{`{"watched_games": ["  cs2.exe ", "", "   ", "\tvalorant.exe"]}`, {"cs2.exe", "valorant.exe"}},
		{`{"watched_games": []}`, {"cs2.exe"}},
		{`{"watched_games": ["", " "]}`, {"cs2.exe"}},
		{`{"watched_games": ["dota2.exe"]}`, {"dota2.exe"}},
	}
	for test_case in cases {
		f, ok := fixture_make(t)
		if !ok {
			return
		}
		if write_config_file(t, f, test_case.text) {
			c := config.config_load(f.paths)
			expect_games(t, c, test_case.want)
			config.config_destroy(&c)
		}
		fixture_destroy(&f)
	}
}

// Category names are trimmed and unknown ones ignored; a name that is not a string rejects the file.
@(test)
test_event_categories_load :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {
		return
	}
	defer fixture_destroy(&f)
	text := `{"hidden_event_categories": [" bomb ", "nonsense", "kills"], "jump_skipped_event_categories": [1]}`
	if !write_config_file(t, f, text) {
		return
	}
	c := config.config_load(f.paths)
	defer config.config_destroy(&c)
	testing.expect_value(t, c.hidden_event_categories, events.Hidden{})
	if !write_config_file(t, f, `{"hidden_event_categories": [" bomb ", "nonsense", "kills"]}`) {
		return
	}
	loaded := config.config_load(f.paths)
	defer config.config_destroy(&loaded)
	testing.expect_value(t, loaded.hidden_event_categories, events.Hidden{.Kills, .Bomb})
}

@(test)
test_clamp_watched_games_in_memory :: proc(t: ^testing.T) {
	p := config.paths_at(`C:\data`, `C:\videos`)
	defer config.paths_destroy(&p)
	c := config.config_default(p)
	defer config.config_destroy(&c)

	append(&c.watched_games, strings.clone("  apex.exe  "), strings.clone(""))
	config.config_clamp(&c)
	expect_games(t, c, {"cs2.exe", "apex.exe"})

	for name in c.watched_games {
		delete(name)
	}
	clear(&c.watched_games)
	config.config_clamp(&c)
	expect_games(t, c, {"cs2.exe"})
}

@(test)
test_check_dirs :: proc(t: ^testing.T) {
	Case :: struct {
		buffer_dir: string,
		clips_dir:  string,
		ok:         bool,
	}
	cases := []Case {
		{`C:\Rec\buffer`, `C:\Rec\clips`, true},
		// A shared name prefix is not nesting.
		{`C:\Rec\buffer`, `C:\Rec\buffer2`, true},
		{`C:\Rec\buffer2`, `C:\Rec\buffer`, true},
		// Equal, also with other case, slashes and trailing separators.
		{`C:\Rec\buffer`, `C:\Rec\buffer`, false},
		{`C:\Rec\buffer`, `c:/rec/BUFFER/`, false},
		{`C:\Rec\buffer`, `C:\Rec\other\..\buffer`, false},
		// Clips inside the buffer, and the buffer inside clips.
		{`C:\Rec\buffer`, `C:\Rec\buffer\clips`, false},
		{`C:\Rec\buffer`, `C:\Rec\Buffer\a\b`, false},
		{`C:\Rec\clips\buffer`, `C:\Rec\clips`, false},
		// Empty folders.
		{``, `C:\Rec\clips`, false},
		{`C:\Rec\buffer`, `  `, false},
	}
	for test_case in cases {
		c := config.Config {
			buffer_dir = test_case.buffer_dir,
			clips_dir = test_case.clips_dir,
		}
		message, ok := config.config_check_dirs(c)
		testing.expectf(
			t,
			ok == test_case.ok,
			"buffer %q clips %q: ok %v, want %v (%s)",
			test_case.buffer_dir,
			test_case.clips_dir,
			ok,
			test_case.ok,
			message,
		)
		testing.expectf(t, ok == (message == ""), "message %q with ok %v", message, ok)
	}
}

@(test)
test_clone_is_deep :: proc(t: ^testing.T) {
	p := config.paths_at(`C:\data`, `C:\videos`)
	defer config.paths_destroy(&p)
	c := config.config_default(p)
	defer config.config_destroy(&c)
	copied := config.config_clone(c)
	defer config.config_destroy(&copied)

	expect_same_config(t, copied, c)
	testing.expect(t, raw_data(copied.obs_host) != raw_data(c.obs_host), "obs_host is shared")
	testing.expect(t, raw_data(copied.buffer_dir) != raw_data(c.buffer_dir), "buffer_dir is shared")
	testing.expect(t, raw_data(copied.watched_games) != raw_data(c.watched_games), "watched_games is shared")
	testing.expect(t, raw_data(copied.watched_games[0]) != raw_data(c.watched_games[0]), "a game is shared")
}

// A typed number is rounded and clamped, an empty or invalid one keeps the current value (E15), a path is
// trimmed, and names are edited as comma-separated text.
@(test)
test_setting_parse :: proc(t: ^testing.T) {
	p := config.paths_at(`C:\data`, `C:\videos`)
	defer config.paths_destroy(&p)
	current := config.config_default(p)
	defer config.config_destroy(&current)
	c := config.config_clone(current)
	defer config.config_destroy(&c)

	config.setting_parse(&c, .Segment_Seconds, " 42.6 ", &current)
	testing.expect_value(t, c.segment_seconds, 43)
	config.setting_parse(&c, .Segment_Seconds, "3", &current)
	testing.expect_value(t, c.segment_seconds, 15)
	config.setting_parse(&c, .Segment_Seconds, "1e9", &current)
	testing.expect_value(t, c.segment_seconds, 600)
	text := config.setting_text(&c, .Segment_Seconds)
	defer delete(text)
	testing.expect_value(t, text, "600")
	for typed in ([]string{"", "  ", "abc", "nan", "inf"}) {
		c.segment_seconds = 600
		config.setting_parse(&c, .Segment_Seconds, typed, &current)
		testing.expectf(t, c.segment_seconds == current.segment_seconds, "%q gave %d", typed, c.segment_seconds)
	}
	config.setting_parse(&c, .Buffer_Dir, `  D:\rec  `, &current)
	testing.expect_value(t, c.buffer_dir, `D:\rec`)
	config.setting_parse(&c, .Obs_Password, " secret ", &current)
	testing.expect_value(t, c.obs_password, " secret ")
	config.setting_parse(&c, .Watched_Games, " cs2.exe,, valorant.exe ,", &current)
	games := config.setting_text(&c, .Watched_Games)
	defer delete(games)
	testing.expect_value(t, games, "cs2.exe, valorant.exe")
}

@(test)
test_saved_json_layout :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {
		return
	}
	defer fixture_destroy(&f)

	c := config.config_default(f.paths)
	defer config.config_destroy(&c)
	append(&c.watched_games, strings.clone("valorant.exe"))
	c.hidden_event_categories = {.Rounds, .Kills}
	message, saved := config.config_save(c, f.paths)
	if !testing.expectf(t, saved, "save failed: %s", message) {
		return
	}

	text, read_ok := read_config_file(t, f)
	if !read_ok {
		return
	}
	defer delete(text)

	escaped_root, _ := strings.replace_all(f.root, `\`, `\\`)
	defer delete(escaped_root)
	want := strings.concatenate(
		{
			"{\n",
			`  "obs_host": "127.0.0.1",`, "\n",
			`  "obs_port": 4455,`, "\n",
			`  "obs_password": "",`, "\n",
			`  "obs_exe_path": "C:\\Program Files\\obs-studio\\bin\\64bit\\obs64.exe",`, "\n",
			`  "buffer_dir": "`, escaped_root, `\\videos\\Clipmos\\buffer",`, "\n",
			`  "clips_dir": "`, escaped_root, `\\videos\\Clipmos\\clips",`, "\n",
			`  "rolling_minutes": 120,`, "\n",
			`  "segment_seconds": 60,`, "\n",
			`  "gsi_port": 3073,`, "\n",
			`  "auto_record": true,`, "\n",
			`  "auto_launch_obs": true,`, "\n",
			`  "use_clipmos_obs_profile": false,`, "\n",
			`  "obs_recording_quality": "high",`, "\n",
			`  "auto_stop_delay_secs": 15,`, "\n",
			`  "watched_games": [`, "\n",
			`    "cs2.exe",`, "\n",
			`    "valorant.exe"`, "\n",
			`  ],`, "\n",
			`  "multikill_window_secs": 12,`, "\n",
			`  "buffer_volume": 100,`, "\n",
			`  "buffer_muted": false,`, "\n",
			`  "editor_volume": 100,`, "\n",
			`  "editor_muted": false,`, "\n",
			`  "copy_limit_mb": 500,`, "\n",
			`  "minimize_to_tray": true,`, "\n",
			`  "frame_hold_speed_pct": 25,`, "\n",
			`  "auto_clip_bounds": true,`, "\n",
			`  "fullscreen_dock_pinned": false,`, "\n",
			`  "hidden_event_categories": [`, "\n",
			`    "kills",`, "\n",
			`    "rounds"`, "\n",
			`  ],`, "\n",
			`  "jump_skipped_event_categories": [],`, "\n",
			`  "appearance_style": "glassy",`, "\n",
			`  "glass_accent": "vibrancy",`, "\n",
			`  "ambient_brightness": 55,`, "\n",
			`  "ambient_softness": 100,`, "\n",
			`  "glass_frost": 35,`, "\n",
			`  "cursor_hide_ms": 2000,`, "\n",
			`  "fullscreen_flash_ms": 3000`, "\n",
			"}",
		},
	)
	defer delete(want)
	testing.expect_value(t, text, want)
}
