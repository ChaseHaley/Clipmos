#+build windows
// The Clipmos settings: their defaults, the config.json they live in, and the limits every value is kept
// within. Loading never fails: a missing or broken file gives the defaults, as the prototype did.
package config

import "base:runtime"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "clipmos:fsx"

DEFAULT_OBS_HOST :: "127.0.0.1"
DEFAULT_OBS_PORT :: 4455
DEFAULT_OBS_EXE_PATH :: `C:\Program Files\obs-studio\bin\64bit\obs64.exe`
DEFAULT_ROLLING_MINUTES :: 120
DEFAULT_SEGMENT_SECONDS :: 60
DEFAULT_GSI_PORT :: 3073
DEFAULT_AUTO_STOP_DELAY_SECS :: 15
DEFAULT_MULTIKILL_WINDOW_SECS :: 12
DEFAULT_BUFFER_VOLUME :: 100
DEFAULT_EDITOR_VOLUME :: 100
// The owner's Discord upload limit (Nitro); 0 would mean no limit.
DEFAULT_COPY_LIMIT_MB :: 500
// Holding the previous/next frame key plays at this percent of normal speed, backward or forward.
DEFAULT_FRAME_HOLD_SPEED_PCT :: 25
// Windowed appearance style ("glassy" or "opaque") and frosted glass island levels, in percent.
STYLE_GLASSY :: "glassy"
STYLE_OPAQUE :: "opaque"
DEFAULT_APPEARANCE_STYLE :: STYLE_GLASSY
// The accent style of the Glassy appearance: "vibrancy", selections of saturated frosted glass tinted by the
// footage behind them, or "aurora", a pink-to-blue gradient. Opaque always draws Aurora.
GLASS_ACCENT_VIBRANCY :: "vibrancy"
GLASS_ACCENT_AURORA :: "aurora"
DEFAULT_GLASS_ACCENT :: GLASS_ACCENT_VIBRANCY
// The recording quality the Clipmos OBS profile is set up with: "high", "balanced" or "compact"
// (obs.Recording_Quality).
QUALITY_HIGH :: "high"
QUALITY_BALANCED :: "balanced"
QUALITY_COMPACT :: "compact"
DEFAULT_OBS_RECORDING_QUALITY :: QUALITY_HIGH
DEFAULT_AMBIENT_BRIGHTNESS :: 55
DEFAULT_AMBIENT_SOFTNESS :: 100
DEFAULT_GLASS_FROST :: 35
// How long the pointer rests over the Buffer view's video before it hides, in milliseconds; 0 never hides it.
DEFAULT_CURSOR_HIDE_MS :: 2000
// How long a pause, a volume change, a skip or Add to Editor brings a fullscreen panel out for, in ms.
DEFAULT_FULLSCREEN_FLASH_MS :: 3000
// The game watched when the list is left empty.
DEFAULT_WATCHED_GAME :: "cs2.exe"

// The ranges config_clamp keeps the numeric settings within: the ones the prototype's settings form used.
PORT_MIN :: 1
PORT_MAX :: 65535
ROLLING_MINUTES_MIN :: 1
ROLLING_MINUTES_MAX :: 600
SEGMENT_SECONDS_MIN :: 15
SEGMENT_SECONDS_MAX :: 600
AUTO_STOP_DELAY_SECS_MIN :: 0
AUTO_STOP_DELAY_SECS_MAX :: 300
MULTIKILL_WINDOW_SECS_MIN :: 3
MULTIKILL_WINDOW_SECS_MAX :: 60
BUFFER_VOLUME_MIN :: 0
BUFFER_VOLUME_MAX :: 100
EDITOR_VOLUME_MIN :: 0
EDITOR_VOLUME_MAX :: 100
COPY_LIMIT_MB_MIN :: 0
COPY_LIMIT_MB_MAX :: 10_000
// mpv plays no slower than 0.1x (mpv.player_set_speed clamps there).
FRAME_HOLD_SPEED_PCT_MIN :: 10
FRAME_HOLD_SPEED_PCT_MAX :: 100
AMBIENT_BRIGHTNESS_MIN :: 0
AMBIENT_BRIGHTNESS_MAX :: 100
AMBIENT_SOFTNESS_MIN :: 0
AMBIENT_SOFTNESS_MAX :: 100
GLASS_FROST_MIN :: 10
GLASS_FROST_MAX :: 100
CURSOR_HIDE_MS_MIN :: 0
CURSOR_HIDE_MS_MAX :: 2000
FULLSCREEN_FLASH_MS_MIN :: 1000
FULLSCREEN_FLASH_MS_MAX :: 10_000

// The settings. Field order is the key order of config.json. Every string and every list are allocated with
// the allocator watched_games carries, which config_destroy frees them with.
Config :: struct {
	obs_host:                string,
	obs_port:                int,
	obs_password:            string,
	obs_exe_path:            string,
	buffer_dir:              string,
	clips_dir:               string,
	rolling_minutes:         int,
	segment_seconds:         int,
	gsi_port:                int,
	auto_record:             bool,
	auto_launch_obs:         bool,
	// Whether Clipmos launches OBS with the dedicated Clipmos profile and scene collection, and the
	// recording quality (QUALITY_HIGH, QUALITY_BALANCED or QUALITY_COMPACT) Set Up OBS gives that profile.
	use_clipmos_obs_profile: bool,
	obs_recording_quality:   string,
	auto_stop_delay_secs:    int,
	watched_games:           [dynamic]string,
	multikill_window_secs:   int,
	// The Buffer view player's volume in percent and whether it is muted, kept between runs.
	buffer_volume:           int,
	buffer_muted:            bool,
	// The montage editor player's volume in percent and whether it is muted, kept between runs.
	editor_volume:           int,
	editor_muted:            bool,
	// The size in megabytes (10^6 bytes) a copy to the clipboard must fit, as a chat app's upload limit
	// asks; 0 means any size.
	copy_limit_mb:           int,
	// Whether closing the window hides Clipmos to the system tray, where it keeps recording, instead of
	// quitting.
	minimize_to_tray:        bool,
	// The speed, in percent, that holding the previous/next frame key plays at, backward or forward.
	frame_hold_speed_pct:    int,
	// Whether a Start clip with no range set also sets a default end. Off, only the user's Start/End and
	// handle drags set the clip range.
	auto_clip_bounds:        bool,
	// Whether the Buffer view's dock stays along the bottom in fullscreen instead of hiding until the
	// pointer comes to it.
	fullscreen_dock_pinned:  bool,
	// The event categories the timeline and the Events list hide, by events.CATEGORY_NAMES, kept between
	// runs. Names this build does not know are ignored.
	hidden_event_categories: [dynamic]string,
	// The event categories H and L pass over, by events.CATEGORY_NAMES, while one they jump to shows in the
	// event filter (events.jump_hidden). Names this build does not know are ignored.
	jump_skipped_event_categories: [dynamic]string,
	// Windowed appearance style ("glassy" or "opaque"), Glassy's accent style ("vibrancy" or "aurora") and
	// glass levels: brightness (0–100%), softness (0–100%) and frost (10–100%).
	appearance_style:        string,
	glass_accent:            string,
	ambient_brightness:      int,
	ambient_softness:        int,
	glass_frost:             int,
	// How long the pointer rests over the Buffer view's video, windowed or fullscreen, before it hides, in
	// milliseconds; 0 never hides it.
	cursor_hide_ms:          int,
	// How long a pause, a volume change, a skip or Add to Editor brings the fullscreen timeline (or, for Add to
	// Editor, the right rail) out for, in milliseconds.
	fullscreen_flash_ms:     int,
}

// The default settings; the buffer and clips folders sit under paths.videos_root.
config_default :: proc(paths: Paths, allocator := context.allocator) -> Config {
	c := Config {
		obs_host = strings.clone(DEFAULT_OBS_HOST, allocator),
		obs_port = DEFAULT_OBS_PORT,
		obs_password = strings.clone("", allocator),
		obs_exe_path = strings.clone(DEFAULT_OBS_EXE_PATH, allocator),
		buffer_dir = join_path(paths.videos_root, "buffer", allocator),
		clips_dir = join_path(paths.videos_root, "clips", allocator),
		rolling_minutes = DEFAULT_ROLLING_MINUTES,
		segment_seconds = DEFAULT_SEGMENT_SECONDS,
		gsi_port = DEFAULT_GSI_PORT,
		auto_record = true,
		auto_launch_obs = true,
		use_clipmos_obs_profile = false,
		obs_recording_quality = strings.clone(DEFAULT_OBS_RECORDING_QUALITY, allocator),
		auto_stop_delay_secs = DEFAULT_AUTO_STOP_DELAY_SECS,
		watched_games = make([dynamic]string, allocator),
		multikill_window_secs = DEFAULT_MULTIKILL_WINDOW_SECS,
		buffer_volume = DEFAULT_BUFFER_VOLUME,
		buffer_muted = false,
		editor_volume = DEFAULT_EDITOR_VOLUME,
		editor_muted = false,
		copy_limit_mb = DEFAULT_COPY_LIMIT_MB,
		minimize_to_tray = true,
		frame_hold_speed_pct = DEFAULT_FRAME_HOLD_SPEED_PCT,
		auto_clip_bounds = true,
		fullscreen_dock_pinned = false,
		hidden_event_categories = make([dynamic]string, allocator),
		jump_skipped_event_categories = make([dynamic]string, allocator),
		appearance_style = strings.clone(DEFAULT_APPEARANCE_STYLE, allocator),
		glass_accent = strings.clone(DEFAULT_GLASS_ACCENT, allocator),
		ambient_brightness = DEFAULT_AMBIENT_BRIGHTNESS,
		ambient_softness = DEFAULT_AMBIENT_SOFTNESS,
		glass_frost = DEFAULT_GLASS_FROST,
		cursor_hide_ms = DEFAULT_CURSOR_HIDE_MS,
		fullscreen_flash_ms = DEFAULT_FULLSCREEN_FLASH_MS,
	}
	append(&c.watched_games, strings.clone(DEFAULT_WATCHED_GAME, allocator))
	return c
}

// Reads paths.config_file. A missing, unreadable or invalid file, or any present key with the wrong type or
// a value out of range for its type (a negative count, a port above 65535), gives the whole default config,
// and the file is left as it is until the next save. Missing keys take their own default and unknown keys
// are ignored. The result is clamped, and its buffer, clips and data folders are created (errors ignored).
config_load :: proc(paths: Paths, allocator := context.allocator) -> Config {
	c := config_default(paths, allocator)
	data, read_err := os.read_entire_file(paths.config_file, allocator)
	if read_err == nil {
		if !decode(string(data), &c, allocator) {
			config_destroy(&c)
			c = config_default(paths, allocator)
		}
		delete(data, allocator)
	}
	config_clamp(&c)
	ensure_dirs(c, paths)
	return c
}

// Writes c, clamped, to paths.config_file as 2-space pretty JSON in field order, with fsx.write_atomic,
// so a failed save leaves the old file intact. The buffer, clips and data folders are created first
// (errors ignored). On failure, message is a static sentence for the user.
@(require_results)
config_save :: proc(c: Config, paths: Paths) -> (message: string, ok: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	clamped := config_clone(c, context.temp_allocator)
	config_clamp(&clamped)
	ensure_dirs(clamped, paths)

	text := encode(clamped, context.temp_allocator)
	if saved, wrote := fsx.write_atomic(paths.config_file, transmute([]u8)text); !saved {
		return wrote ? "Could not replace the settings file." : "Could not write the settings file.", false
	}
	return "", true
}

// Keeps every number within its range, and trims the watched game names, drops empty ones and falls back to
// cs2.exe when none are left.
config_clamp :: proc(c: ^Config) {
	c.obs_port = clamp(c.obs_port, PORT_MIN, PORT_MAX)
	c.gsi_port = clamp(c.gsi_port, PORT_MIN, PORT_MAX)
	c.rolling_minutes = clamp(c.rolling_minutes, ROLLING_MINUTES_MIN, ROLLING_MINUTES_MAX)
	c.segment_seconds = clamp(c.segment_seconds, SEGMENT_SECONDS_MIN, SEGMENT_SECONDS_MAX)
	c.auto_stop_delay_secs = clamp(c.auto_stop_delay_secs, AUTO_STOP_DELAY_SECS_MIN, AUTO_STOP_DELAY_SECS_MAX)
	c.multikill_window_secs = clamp(
		c.multikill_window_secs,
		MULTIKILL_WINDOW_SECS_MIN,
		MULTIKILL_WINDOW_SECS_MAX,
	)
	c.buffer_volume = clamp(c.buffer_volume, BUFFER_VOLUME_MIN, BUFFER_VOLUME_MAX)
	c.editor_volume = clamp(c.editor_volume, EDITOR_VOLUME_MIN, EDITOR_VOLUME_MAX)
	c.copy_limit_mb = clamp(c.copy_limit_mb, COPY_LIMIT_MB_MIN, COPY_LIMIT_MB_MAX)
	c.frame_hold_speed_pct = clamp(c.frame_hold_speed_pct, FRAME_HOLD_SPEED_PCT_MIN, FRAME_HOLD_SPEED_PCT_MAX)
	c.ambient_brightness = clamp(c.ambient_brightness, AMBIENT_BRIGHTNESS_MIN, AMBIENT_BRIGHTNESS_MAX)
	c.ambient_softness = clamp(c.ambient_softness, AMBIENT_SOFTNESS_MIN, AMBIENT_SOFTNESS_MAX)
	c.glass_frost = clamp(c.glass_frost, GLASS_FROST_MIN, GLASS_FROST_MAX)
	c.cursor_hide_ms = clamp(c.cursor_hide_ms, CURSOR_HIDE_MS_MIN, CURSOR_HIDE_MS_MAX)
	c.fullscreen_flash_ms = clamp(c.fullscreen_flash_ms, FULLSCREEN_FLASH_MS_MIN, FULLSCREEN_FLASH_MS_MAX)
	if c.appearance_style != STYLE_GLASSY && c.appearance_style != STYLE_OPAQUE {
		delete(c.appearance_style, c.watched_games.allocator)
		c.appearance_style = strings.clone(DEFAULT_APPEARANCE_STYLE, c.watched_games.allocator)
	}
	if c.glass_accent != GLASS_ACCENT_VIBRANCY && c.glass_accent != GLASS_ACCENT_AURORA {
		delete(c.glass_accent, c.watched_games.allocator)
		c.glass_accent = strings.clone(DEFAULT_GLASS_ACCENT, c.watched_games.allocator)
	}
	switch c.obs_recording_quality {
	case QUALITY_HIGH, QUALITY_BALANCED, QUALITY_COMPACT:
	case:
		delete(c.obs_recording_quality, c.watched_games.allocator)
		c.obs_recording_quality = strings.clone(DEFAULT_OBS_RECORDING_QUALITY, c.watched_games.allocator)
	}

	allocator := c.watched_games.allocator
	kept := 0
	for name in c.watched_games {
		trimmed := strings.trim_space(name)
		if trimmed == "" {
			delete(name, allocator)
			continue
		}
		// The trimmed name is a slice of the old string, so it is copied before the old one is freed.
		if len(trimmed) != len(name) {
			copied := strings.clone(trimmed, allocator)
			delete(name, allocator)
			c.watched_games[kept] = copied
		} else {
			c.watched_games[kept] = name
		}
		kept += 1
	}
	resize(&c.watched_games, kept)
	if kept == 0 {
		append(&c.watched_games, strings.clone(DEFAULT_WATCHED_GAME, allocator))
	}
}

// Rejects a clips folder that is the buffer folder or inside it, and a buffer folder inside the clips
// folder: pruning and Clear Buffer delete files in the buffer folder, which would take saved clips with
// them. Folders are compared as absolute paths, ignoring case and trailing separators. On failure, message
// is a static sentence for the user.
config_check_dirs :: proc(c: Config) -> (message: string, ok: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	if strings.trim_space(c.buffer_dir) == "" {
		return "Choose a rolling buffer folder.", false
	}
	if strings.trim_space(c.clips_dir) == "" {
		return "Choose a saved clips folder.", false
	}
	buffer := comparable_path(c.buffer_dir, context.temp_allocator)
	clips := comparable_path(c.clips_dir, context.temp_allocator)
	if buffer == clips {
		return "The saved clips folder cannot be the rolling buffer folder.", false
	}
	if is_inside(clips, buffer) {
		return "The saved clips folder cannot be inside the rolling buffer folder.", false
	}
	if is_inside(buffer, clips) {
		return "The rolling buffer folder cannot be inside the saved clips folder.", false
	}
	return "", true
}

// A deep copy of c whose strings are allocated with allocator.
config_clone :: proc(c: Config, allocator := context.allocator) -> Config {
	copied := c
	copied.obs_host = strings.clone(c.obs_host, allocator)
	copied.obs_password = strings.clone(c.obs_password, allocator)
	copied.obs_exe_path = strings.clone(c.obs_exe_path, allocator)
	copied.buffer_dir = strings.clone(c.buffer_dir, allocator)
	copied.clips_dir = strings.clone(c.clips_dir, allocator)
	copied.appearance_style = strings.clone(c.appearance_style, allocator)
	copied.glass_accent = strings.clone(c.glass_accent, allocator)
	copied.obs_recording_quality = strings.clone(c.obs_recording_quality, allocator)
	copied.watched_games = make([dynamic]string, 0, len(c.watched_games), allocator)
	for name in c.watched_games {
		append(&copied.watched_games, strings.clone(name, allocator))
	}
	copied.hidden_event_categories = make([dynamic]string, 0, len(c.hidden_event_categories), allocator)
	for name in c.hidden_event_categories {
		append(&copied.hidden_event_categories, strings.clone(name, allocator))
	}
	jumps := make([dynamic]string, 0, len(c.jump_skipped_event_categories), allocator)
	for name in c.jump_skipped_event_categories {
		append(&jumps, strings.clone(name, allocator))
	}
	copied.jump_skipped_event_categories = jumps
	return copied
}

// Frees every string and list of c, with the allocator watched_games carries, and clears c.
config_destroy :: proc(c: ^Config) {
	allocator := c.watched_games.allocator
	if allocator.procedure != nil {
		delete(c.obs_host, allocator)
		delete(c.obs_password, allocator)
		delete(c.obs_exe_path, allocator)
		delete(c.buffer_dir, allocator)
		delete(c.clips_dir, allocator)
		delete(c.appearance_style, allocator)
		delete(c.glass_accent, allocator)
		delete(c.obs_recording_quality, allocator)
		for name in c.watched_games {
			delete(name, allocator)
		}
		delete(c.watched_games)
		for name in c.hidden_event_categories {
			delete(name, allocator)
		}
		delete(c.hidden_event_categories)
		for name in c.jump_skipped_event_categories {
			delete(name, allocator)
		}
		delete(c.jump_skipped_event_categories)
	}
	c^ = {}
}

// Creates the buffer, clips, data and audio cache folders, with their parents. Errors are ignored: a folder
// that cannot be made shows up later as a failed write with its own message.
ensure_dirs :: proc(c: Config, paths: Paths) {
	for dir in ([]string{c.buffer_dir, c.clips_dir, paths.data_dir, paths.audio_cache_dir}) {
		if dir != "" {
			_ = os.make_directory_all(dir)
		}
	}
}

// Applies the keys of the JSON object in text to c, replacing c's strings with ones allocated with
// allocator. Returns false when text is not one JSON object or any known key has the wrong type or a value
// out of range for its type; c then holds a mix of old and new values and must be discarded.
@(private)
decode :: proc(text: string, c: ^Config, allocator: runtime.Allocator) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	context.allocator = context.temp_allocator

	// Integers are parsed as integers so that 4455.0 is rejected for a port, as the prototype's parser did.
	parser := json.make_parser_from_string(text, .JSON, true, context.temp_allocator)
	value, parse_err := json.parse_value(&parser)
	if parse_err != nil || parser.curr_token.kind != .EOF {
		return false
	}
	object, is_object := value.(json.Object)
	if !is_object {
		return false
	}

	read_string(object, "obs_host", &c.obs_host, allocator) or_return
	read_int(object, "obs_port", &c.obs_port, PORT_FIELD_MAX) or_return
	read_string(object, "obs_password", &c.obs_password, allocator) or_return
	read_string(object, "obs_exe_path", &c.obs_exe_path, allocator) or_return
	read_string(object, "buffer_dir", &c.buffer_dir, allocator) or_return
	read_string(object, "clips_dir", &c.clips_dir, allocator) or_return
	read_int(object, "rolling_minutes", &c.rolling_minutes, COUNT_FIELD_MAX) or_return
	read_int(object, "segment_seconds", &c.segment_seconds, COUNT_FIELD_MAX) or_return
	read_int(object, "gsi_port", &c.gsi_port, PORT_FIELD_MAX) or_return
	read_bool(object, "auto_record", &c.auto_record) or_return
	read_bool(object, "auto_launch_obs", &c.auto_launch_obs) or_return
	read_bool(object, "use_clipmos_obs_profile", &c.use_clipmos_obs_profile) or_return
	read_string(object, "obs_recording_quality", &c.obs_recording_quality, allocator) or_return
	read_int(object, "auto_stop_delay_secs", &c.auto_stop_delay_secs, COUNT_FIELD_MAX) or_return
	read_string_list(object, "watched_games", &c.watched_games, allocator) or_return
	read_int(object, "multikill_window_secs", &c.multikill_window_secs, COUNT_FIELD_MAX) or_return
	read_int(object, "buffer_volume", &c.buffer_volume, COUNT_FIELD_MAX) or_return
	read_bool(object, "buffer_muted", &c.buffer_muted) or_return
	read_int(object, "editor_volume", &c.editor_volume, COUNT_FIELD_MAX) or_return
	read_bool(object, "editor_muted", &c.editor_muted) or_return
	read_int(object, "copy_limit_mb", &c.copy_limit_mb, COUNT_FIELD_MAX) or_return
	read_bool(object, "minimize_to_tray", &c.minimize_to_tray) or_return
	read_int(object, "frame_hold_speed_pct", &c.frame_hold_speed_pct, COUNT_FIELD_MAX) or_return
	read_bool(object, "auto_clip_bounds", &c.auto_clip_bounds) or_return
	read_bool(object, "fullscreen_dock_pinned", &c.fullscreen_dock_pinned) or_return
	read_string_list(object, "hidden_event_categories", &c.hidden_event_categories, allocator) or_return
	jumps := &c.jump_skipped_event_categories
	read_string_list(object, "jump_skipped_event_categories", jumps, allocator) or_return
	read_string(object, "appearance_style", &c.appearance_style, allocator) or_return
	read_string(object, "glass_accent", &c.glass_accent, allocator) or_return
	read_int(object, "ambient_brightness", &c.ambient_brightness, COUNT_FIELD_MAX) or_return
	read_int(object, "ambient_softness", &c.ambient_softness, COUNT_FIELD_MAX) or_return
	read_int(object, "glass_frost", &c.glass_frost, COUNT_FIELD_MAX) or_return
	read_int(object, "cursor_hide_ms", &c.cursor_hide_ms, COUNT_FIELD_MAX) or_return
	read_int(object, "fullscreen_flash_ms", &c.fullscreen_flash_ms, COUNT_FIELD_MAX) or_return
	return true
}

// The largest value a port key (an unsigned 16-bit number in the prototype) may hold in the file.
@(private)
PORT_FIELD_MAX :: 65535
// The largest value a count key (an unsigned 64-bit number in the prototype) may hold in the file; Config
// keeps them in an int, so the file is held to what an int can store.
@(private)
COUNT_FIELD_MAX :: max(int)

@(private)
read_string :: proc(object: json.Object, key: string, field: ^string, allocator: runtime.Allocator) -> bool {
	value, present := object[key]
	if !present {
		return true
	}
	text, is_string := value.(json.String)
	if !is_string {
		return false
	}
	delete(field^, allocator)
	field^ = strings.clone(text, allocator)
	return true
}

@(private)
read_int :: proc(object: json.Object, key: string, field: ^int, maximum: int) -> bool {
	value, present := object[key]
	if !present {
		return true
	}
	number, is_integer := value.(json.Integer)
	if !is_integer || number < 0 || number > i64(maximum) {
		return false
	}
	field^ = int(number)
	return true
}

@(private)
read_bool :: proc(object: json.Object, key: string, field: ^bool) -> bool {
	value, present := object[key]
	if !present {
		return true
	}
	flag, is_bool := value.(json.Boolean)
	if !is_bool {
		return false
	}
	field^ = flag
	return true
}

@(private)
read_string_list :: proc(
	object: json.Object,
	key: string,
	field: ^[dynamic]string,
	allocator: runtime.Allocator,
) -> bool {
	value, present := object[key]
	if !present {
		return true
	}
	array, is_array := value.(json.Array)
	if !is_array {
		return false
	}
	for element in array {
		if _, is_string := element.(json.String); !is_string {
			return false
		}
	}
	for name in field^ {
		delete(name, allocator)
	}
	clear(field)
	for element in array {
		append(field, strings.clone(element.(json.String), allocator))
	}
	return true
}

// c as pretty JSON: 2-space indent, ": " after keys, keys in field order and no trailing newline, which is
// how the prototype wrote the file. Allocated with allocator.
@(private)
encode :: proc(c: Config, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "{\n")
	write_key(&b, "obs_host")
	write_json_string(&b, c.obs_host)
	write_key(&b, "obs_port", first = false)
	strings.write_int(&b, c.obs_port)
	write_key(&b, "obs_password", first = false)
	write_json_string(&b, c.obs_password)
	write_key(&b, "obs_exe_path", first = false)
	write_json_string(&b, c.obs_exe_path)
	write_key(&b, "buffer_dir", first = false)
	write_json_string(&b, c.buffer_dir)
	write_key(&b, "clips_dir", first = false)
	write_json_string(&b, c.clips_dir)
	write_key(&b, "rolling_minutes", first = false)
	strings.write_int(&b, c.rolling_minutes)
	write_key(&b, "segment_seconds", first = false)
	strings.write_int(&b, c.segment_seconds)
	write_key(&b, "gsi_port", first = false)
	strings.write_int(&b, c.gsi_port)
	write_key(&b, "auto_record", first = false)
	strings.write_string(&b, "true" if c.auto_record else "false")
	write_key(&b, "auto_launch_obs", first = false)
	strings.write_string(&b, "true" if c.auto_launch_obs else "false")
	write_key(&b, "use_clipmos_obs_profile", first = false)
	strings.write_string(&b, "true" if c.use_clipmos_obs_profile else "false")
	write_key(&b, "obs_recording_quality", first = false)
	write_json_string(&b, c.obs_recording_quality)
	write_key(&b, "auto_stop_delay_secs", first = false)
	strings.write_int(&b, c.auto_stop_delay_secs)
	write_key(&b, "watched_games", first = false)
	write_string_list(&b, c.watched_games[:])
	write_key(&b, "multikill_window_secs", first = false)
	strings.write_int(&b, c.multikill_window_secs)
	write_key(&b, "buffer_volume", first = false)
	strings.write_int(&b, c.buffer_volume)
	write_key(&b, "buffer_muted", first = false)
	strings.write_string(&b, "true" if c.buffer_muted else "false")
	write_key(&b, "editor_volume", first = false)
	strings.write_int(&b, c.editor_volume)
	write_key(&b, "editor_muted", first = false)
	strings.write_string(&b, "true" if c.editor_muted else "false")
	write_key(&b, "copy_limit_mb", first = false)
	strings.write_int(&b, c.copy_limit_mb)
	write_key(&b, "minimize_to_tray", first = false)
	strings.write_string(&b, "true" if c.minimize_to_tray else "false")
	write_key(&b, "frame_hold_speed_pct", first = false)
	strings.write_int(&b, c.frame_hold_speed_pct)
	write_key(&b, "auto_clip_bounds", first = false)
	strings.write_string(&b, "true" if c.auto_clip_bounds else "false")
	write_key(&b, "fullscreen_dock_pinned", first = false)
	strings.write_string(&b, "true" if c.fullscreen_dock_pinned else "false")
	write_key(&b, "hidden_event_categories", first = false)
	write_string_list(&b, c.hidden_event_categories[:])
	write_key(&b, "jump_skipped_event_categories", first = false)
	write_string_list(&b, c.jump_skipped_event_categories[:])
	write_key(&b, "appearance_style", first = false)
	write_json_string(&b, c.appearance_style)
	write_key(&b, "glass_accent", first = false)
	write_json_string(&b, c.glass_accent)
	write_key(&b, "ambient_brightness", first = false)
	strings.write_int(&b, c.ambient_brightness)
	write_key(&b, "ambient_softness", first = false)
	strings.write_int(&b, c.ambient_softness)
	write_key(&b, "glass_frost", first = false)
	strings.write_int(&b, c.glass_frost)
	write_key(&b, "cursor_hide_ms", first = false)
	strings.write_int(&b, c.cursor_hide_ms)
	write_key(&b, "fullscreen_flash_ms", first = false)
	strings.write_int(&b, c.fullscreen_flash_ms)
	strings.write_string(&b, "\n}")
	return strings.to_string(b)
}

// Writes `names` as a JSON array, one indented string per line, or `[]` when empty.
@(private)
write_string_list :: proc(b: ^strings.Builder, names: []string) {
	if len(names) == 0 {
		strings.write_string(b, "[]")
		return
	}
	strings.write_string(b, "[\n")
	for name, i in names {
		if i > 0 {
			strings.write_string(b, ",\n")
		}
		strings.write_string(b, "    ")
		write_json_string(b, name)
	}
	strings.write_string(b, "\n  ]")
}

// Ends the previous member unless this is the first, then writes the indented key and its separator.
@(private)
write_key :: proc(b: ^strings.Builder, key: string, first := true) {
	if !first {
		strings.write_string(b, ",\n")
	}
	strings.write_string(b, "  ")
	write_json_string(b, key)
	strings.write_string(b, ": ")
}

// s as a quoted JSON string, escaped as serde_json does: quote, backslash and the short control escapes,
// other control bytes as \u00XX, and everything else (including non-ASCII UTF-8) as is.
@(private)
write_json_string :: proc(b: ^strings.Builder, s: string) {
	hex := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':
			strings.write_string(b, `\"`)
		case '\\':
			strings.write_string(b, `\\`)
		case '\n':
			strings.write_string(b, `\n`)
		case '\r':
			strings.write_string(b, `\r`)
		case '\t':
			strings.write_string(b, `\t`)
		case 0x08:
			strings.write_string(b, `\b`)
		case 0x0C:
			strings.write_string(b, `\f`)
		case:
			if ch < 0x20 {
				strings.write_string(b, `\u00`)
				strings.write_byte(b, hex[ch >> 4])
				strings.write_byte(b, hex[ch & 0xF])
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}

// path made absolute, with forward slashes as backslashes, no trailing separator and in lower case, so that
// two spellings of one folder compare equal. Allocated with allocator.
@(private)
comparable_path :: proc(path: string, allocator: runtime.Allocator) -> string {
	trimmed := strings.trim_space(path)
	absolute, err := os.get_absolute_path(trimmed, allocator)
	if err != nil {
		absolute = trimmed
	}
	slashes, _ := strings.replace_all(absolute, "/", "\\", allocator)
	return strings.to_lower(strings.trim_right(slashes, "\\"), allocator)
}

// Whether the comparable path inner is strictly inside the comparable path outer.
@(private)
is_inside :: proc(inner, outer: string) -> bool {
	return len(inner) > len(outer) + 1 && strings.has_prefix(inner, outer) && inner[len(outer)] == '\\'
}
