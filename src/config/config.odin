#+build windows
// The Clipmos settings: their defaults, the config.json they live in, and the limits every value is kept
// within. Loading never fails: a missing or broken file gives the defaults, as the prototype did.
package config

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "clipmos:events"
import "clipmos:fsx"
import "clipmos:games"
import "clipmos:obs"

// The game watched when the list is left empty.
DEFAULT_WATCHED_GAME :: "cs2.exe"

// Windowed appearance style: frosted glass over the ambient glow, or solid islands without the glow.
Appearance_Style :: enum {
	Glassy,
	Opaque,
}

// The accent style of the Glassy appearance: Vibrancy, selections of saturated frosted glass tinted by the
// footage behind them, or Aurora, a pink-to-blue gradient. Opaque always draws Aurora.
Glass_Accent :: enum {
	Vibrancy,
	Aurora,
}

// Choice settings are read and written through their member's ordinal as an int.
#assert(size_of(Appearance_Style) == size_of(int))
#assert(size_of(Glass_Accent) == size_of(int))
#assert(size_of(obs.Recording_Quality) == size_of(int))

// The settings. Every string and every list are allocated with `allocator`, which config_destroy frees
// them with. SETTINGS describes each field.
Config :: struct {
	obs_host:                      string,
	obs_port:                      int,
	obs_password:                  string,
	obs_exe_path:                  string,
	buffer_dir:                    string,
	clips_dir:                     string,
	rolling_minutes:               int,
	segment_seconds:               int,
	gsi_port:                      int,
	auto_record:                   bool,
	auto_launch_obs:               bool,
	// Whether Clipmos launches OBS with the dedicated Clipmos profile and scene collection, and the
	// recording quality Set Up OBS gives that profile.
	use_clipmos_obs_profile:       bool,
	obs_recording_quality:         obs.Recording_Quality,
	auto_stop_delay_secs:          int,
	watched_games:                 [dynamic]string,
	multikill_window_secs:         int,
	// The Buffer view player's volume in percent and whether it is muted, kept between runs.
	buffer_volume:                 int,
	buffer_muted:                  bool,
	// The montage editor player's volume in percent and whether it is muted, kept between runs.
	editor_volume:                 int,
	editor_muted:                  bool,
	// The size in megabytes (10^6 bytes) a copy to the clipboard must fit, as a chat app's upload limit
	// asks; 0 means any size.
	copy_limit_mb:                 int,
	// Whether closing the window hides Clipmos to the system tray, where it keeps recording, instead of
	// quitting.
	minimize_to_tray:              bool,
	// The speed, in percent, that holding the previous/next frame key plays at, backward or forward.
	frame_hold_speed_pct:          int,
	// Whether a Start clip with no range set also sets a default end. Off, only the user's Start/End and
	// handle drags set the clip range.
	auto_clip_bounds:              bool,
	// Whether the Buffer view's dock stays along the bottom in fullscreen instead of hiding until the
	// pointer comes to it.
	fullscreen_dock_pinned:        bool,
	// The event categories the timeline and the Events list hide, kept between runs.
	hidden_event_categories:       events.Hidden,
	// The event categories H and L pass over while one they jump to shows in the event filter
	// (events.jump_hidden).
	jump_skipped_event_categories: events.Hidden,
	appearance_style:              Appearance_Style,
	glass_accent:                  Glass_Accent,
	// The ambient glow's brightness and softness and the glass islands' frost, in percent.
	ambient_brightness:            int,
	ambient_softness:              int,
	glass_frost:                   int,
	// How long the pointer rests over the Buffer view's video, windowed or fullscreen, before it hides, in
	// milliseconds; 0 never hides it.
	cursor_hide_ms:                int,
	// How long a pause, a volume change, a skip or Add to Editor brings the fullscreen timeline (or, for Add to
	// Editor, the right rail) out for, in milliseconds.
	fullscreen_flash_ms:           int,
	allocator:                     runtime.Allocator,
}

// Every setting, in the key order of config.json.
Setting :: enum {
	Obs_Host,
	Obs_Port,
	Obs_Password,
	Obs_Exe_Path,
	Buffer_Dir,
	Clips_Dir,
	Rolling_Minutes,
	Segment_Seconds,
	Gsi_Port,
	Auto_Record,
	Auto_Launch_Obs,
	Use_Clipmos_Obs_Profile,
	Obs_Recording_Quality,
	Auto_Stop_Delay_Secs,
	Watched_Games,
	Multikill_Window_Secs,
	Buffer_Volume,
	Buffer_Muted,
	Editor_Volume,
	Editor_Muted,
	Copy_Limit_Mb,
	Minimize_To_Tray,
	Frame_Hold_Speed_Pct,
	Auto_Clip_Bounds,
	Fullscreen_Dock_Pinned,
	Hidden_Event_Categories,
	Jump_Skipped_Event_Categories,
	Appearance_Style,
	Glass_Accent,
	Ambient_Brightness,
	Ambient_Softness,
	Glass_Frost,
	Cursor_Hide_Ms,
	Fullscreen_Flash_Ms,
}

/*
What a setting holds, and so how config.json stores it:
- Text: a string; Path: a string the settings form trims.
- Port: an integer up to 65535 in the file (an unsigned 16-bit number in the prototype); Count: an integer up
  to what an int holds (an unsigned 64-bit number in the prototype). A negative or larger value in the file
  is the wrong type.
- Flag: a boolean.
- Names: a list of strings, which the settings form edits as comma-separated text (games.watched_format).
- Categories: an events.Hidden set, stored as the list of its events.CATEGORY_NAMES in category order;
  unknown names are ignored.
- Choice: an enum, stored by name; an unknown name gives the default.
*/
Setting_Kind :: enum {
	Text,
	Path,
	Port,
	Count,
	Flag,
	Names,
	Categories,
	Choice,
}

/*
One setting: its config.json key, where it sits in Config, its kind and default, and its limits.
- The default is `number` for a port, a count or a choice (the member's ordinal), `on` for a flag, and `text`
  for text, a path (a folder under Paths.videos_root when `in_videos`) and names (the one entry; none when
  empty). Categories default to none.
- `min` and `max` are a port's or a count's range, which config_clamp keeps it within.
- `names` are a choice's names in config.json, by member ordinal.
- `glassy` marks the settings of the Glassy appearance that the settings form's Reset appearance restores.
*/
Setting_Info :: struct {
	key:       string,
	offset:    uintptr,
	kind:      Setting_Kind,
	number:    int,
	on:        bool,
	text:      string,
	in_videos: bool,
	min, max:  int,
	names:     []string,
	glassy:    bool,
}

PORT_MIN :: 1
PORT_MAX :: 65535

// The settings' descriptions; the ranges are the ones the prototype's settings form used.
@(rodata)
SETTINGS := [Setting]Setting_Info {
	.Obs_Host = {key = "obs_host", offset = offset_of(Config, obs_host), kind = .Text, text = "127.0.0.1"},
	.Obs_Port = {
		key = "obs_port",
		offset = offset_of(Config, obs_port),
		kind = .Port,
		number = obs.DEFAULT_WEBSOCKET_PORT,
		min = PORT_MIN,
		max = PORT_MAX,
	},
	.Obs_Password = {key = "obs_password", offset = offset_of(Config, obs_password), kind = .Text},
	.Obs_Exe_Path = {
		key = "obs_exe_path",
		offset = offset_of(Config, obs_exe_path),
		kind = .Path,
		text = obs.DEFAULT_EXE_PATH,
	},
	.Buffer_Dir = {
		key = "buffer_dir",
		offset = offset_of(Config, buffer_dir),
		kind = .Path,
		text = "buffer",
		in_videos = true,
	},
	.Clips_Dir = {
		key = "clips_dir",
		offset = offset_of(Config, clips_dir),
		kind = .Path,
		text = "clips",
		in_videos = true,
	},
	.Rolling_Minutes = {
		key = "rolling_minutes",
		offset = offset_of(Config, rolling_minutes),
		kind = .Count,
		number = 120,
		min = 1,
		max = 600,
	},
	.Segment_Seconds = {
		key = "segment_seconds",
		offset = offset_of(Config, segment_seconds),
		kind = .Count,
		number = 60,
		min = 15,
		max = 600,
	},
	.Gsi_Port = {
		key = "gsi_port",
		offset = offset_of(Config, gsi_port),
		kind = .Port,
		number = 3073,
		min = PORT_MIN,
		max = PORT_MAX,
	},
	.Auto_Record = {key = "auto_record", offset = offset_of(Config, auto_record), kind = .Flag, on = true},
	.Auto_Launch_Obs = {
		key = "auto_launch_obs",
		offset = offset_of(Config, auto_launch_obs),
		kind = .Flag,
		on = true,
	},
	.Use_Clipmos_Obs_Profile = {
		key = "use_clipmos_obs_profile",
		offset = offset_of(Config, use_clipmos_obs_profile),
		kind = .Flag,
	},
	.Obs_Recording_Quality = {
		key = "obs_recording_quality",
		offset = offset_of(Config, obs_recording_quality),
		kind = .Choice,
		number = int(obs.Recording_Quality.High),
		names = {"high", "balanced", "compact"},
	},
	.Auto_Stop_Delay_Secs = {
		key = "auto_stop_delay_secs",
		offset = offset_of(Config, auto_stop_delay_secs),
		kind = .Count,
		number = 15,
		min = 0,
		max = 300,
	},
	.Watched_Games = {
		key = "watched_games",
		offset = offset_of(Config, watched_games),
		kind = .Names,
		text = DEFAULT_WATCHED_GAME,
	},
	.Multikill_Window_Secs = {
		key = "multikill_window_secs",
		offset = offset_of(Config, multikill_window_secs),
		kind = .Count,
		number = 12,
		min = 3,
		max = 60,
	},
	.Buffer_Volume = {
		key = "buffer_volume",
		offset = offset_of(Config, buffer_volume),
		kind = .Count,
		number = 100,
		min = 0,
		max = 100,
	},
	.Buffer_Muted = {key = "buffer_muted", offset = offset_of(Config, buffer_muted), kind = .Flag},
	.Editor_Volume = {
		key = "editor_volume",
		offset = offset_of(Config, editor_volume),
		kind = .Count,
		number = 100,
		min = 0,
		max = 100,
	},
	.Editor_Muted = {key = "editor_muted", offset = offset_of(Config, editor_muted), kind = .Flag},
	// 500 MB is the owner's Discord upload limit (Nitro).
	.Copy_Limit_Mb = {
		key = "copy_limit_mb",
		offset = offset_of(Config, copy_limit_mb),
		kind = .Count,
		number = 500,
		min = 0,
		max = 10_000,
	},
	.Minimize_To_Tray = {
		key = "minimize_to_tray",
		offset = offset_of(Config, minimize_to_tray),
		kind = .Flag,
		on = true,
	},
	.Frame_Hold_Speed_Pct = {
		key = "frame_hold_speed_pct",
		offset = offset_of(Config, frame_hold_speed_pct),
		kind = .Count,
		number = 25,
		min = 10,
		max = 100,
	},
	.Auto_Clip_Bounds = {
		key = "auto_clip_bounds",
		offset = offset_of(Config, auto_clip_bounds),
		kind = .Flag,
		on = true,
	},
	.Fullscreen_Dock_Pinned = {
		key = "fullscreen_dock_pinned",
		offset = offset_of(Config, fullscreen_dock_pinned),
		kind = .Flag,
	},
	.Hidden_Event_Categories = {
		key = "hidden_event_categories",
		offset = offset_of(Config, hidden_event_categories),
		kind = .Categories,
	},
	.Jump_Skipped_Event_Categories = {
		key = "jump_skipped_event_categories",
		offset = offset_of(Config, jump_skipped_event_categories),
		kind = .Categories,
	},
	.Appearance_Style = {
		key = "appearance_style",
		offset = offset_of(Config, appearance_style),
		kind = .Choice,
		number = int(Appearance_Style.Glassy),
		names = {"glassy", "opaque"},
	},
	.Glass_Accent = {
		key = "glass_accent",
		offset = offset_of(Config, glass_accent),
		kind = .Choice,
		number = int(Glass_Accent.Vibrancy),
		names = {"vibrancy", "aurora"},
		glassy = true,
	},
	.Ambient_Brightness = {
		key = "ambient_brightness",
		offset = offset_of(Config, ambient_brightness),
		kind = .Count,
		number = 55,
		min = 0,
		max = 100,
		glassy = true,
	},
	.Ambient_Softness = {
		key = "ambient_softness",
		offset = offset_of(Config, ambient_softness),
		kind = .Count,
		number = 100,
		min = 0,
		max = 100,
		glassy = true,
	},
	.Glass_Frost = {
		key = "glass_frost",
		offset = offset_of(Config, glass_frost),
		kind = .Count,
		number = 35,
		min = 10,
		max = 100,
		glassy = true,
	},
	.Cursor_Hide_Ms = {
		key = "cursor_hide_ms",
		offset = offset_of(Config, cursor_hide_ms),
		kind = .Count,
		number = 2000,
		min = 0,
		max = 2000,
	},
	.Fullscreen_Flash_Ms = {
		key = "fullscreen_flash_ms",
		offset = offset_of(Config, fullscreen_flash_ms),
		kind = .Count,
		number = 3000,
		min = 1000,
		max = 10_000,
	},
}

// The default settings; the buffer and clips folders sit under paths.videos_root.
config_default :: proc(paths: Paths, allocator := context.allocator) -> Config {
	c := Config {
		allocator = allocator,
	}
	for &info, s in SETTINGS {
		switch info.kind {
		case .Text, .Path:
			value := field(&c, s, string)
			if info.in_videos {
				value^ = join_path(paths.videos_root, info.text, allocator)
			} else {
				value^ = strings.clone(info.text, allocator)
			}
		case .Port, .Count, .Choice:
			field(&c, s, int)^ = info.number
		case .Flag:
			field(&c, s, bool)^ = info.on
		case .Names:
			list := field(&c, s, [dynamic]string)
			list^ = make([dynamic]string, allocator)
			if info.text != "" {append(list, strings.clone(info.text, allocator))}
		case .Categories:
			field(&c, s, events.Hidden)^ = {}
		}
	}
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
		if !decode(string(data), &c) {
			config_destroy(&c)
			c = config_default(paths, allocator)
		}
		delete(data, allocator)
	}
	config_clamp(&c)
	ensure_dirs(c, paths)
	return c
}

// Writes c, clamped, to paths.config_file as 2-space pretty JSON in SETTINGS order, with fsx.write_atomic,
// so a failed save leaves the old file intact. The buffer, clips and data folders are created first
// (errors ignored). On failure, message is a static sentence for the user.
@(require_results)
config_save :: proc(c: Config, paths: Paths) -> (message: string, ok: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	clamped := config_clone(c, context.temp_allocator)
	config_clamp(&clamped)
	ensure_dirs(clamped, paths)

	text := encode(&clamped, context.temp_allocator)
	if saved, wrote := fsx.write_atomic(paths.config_file, transmute([]u8)text); !saved {
		return wrote ? "Could not replace the settings file." : "Could not write the settings file.", false
	}
	return "", true
}

// Keeps every port and count within its range, and trims the names of every list, drops empty ones and
// falls back to the default (cs2.exe for the watched games) when none are left.
config_clamp :: proc(c: ^Config) {
	for &info, s in SETTINGS {
		#partial switch info.kind {
		case .Port, .Count:
			value := field(c, s, int)
			value^ = clamp(value^, info.min, info.max)
		case .Names:
			clamp_names(field(c, s, [dynamic]string), info.text, c.allocator)
		}
	}
}

@(private)
clamp_names :: proc(list: ^[dynamic]string, fallback: string, allocator: runtime.Allocator) {
	kept := 0
	for name in list {
		trimmed := strings.trim_space(name)
		if trimmed == "" {
			delete(name, allocator)
			continue
		}
		// The trimmed name is a slice of the old string, so it is copied before the old one is freed.
		if len(trimmed) != len(name) {
			copied := strings.clone(trimmed, allocator)
			delete(name, allocator)
			list[kept] = copied
		} else {
			list[kept] = name
		}
		kept += 1
	}
	resize(list, kept)
	if kept == 0 && fallback != "" {
		append(list, strings.clone(fallback, allocator))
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
	copied.allocator = allocator
	for &info, s in SETTINGS {
		#partial switch info.kind {
		case .Text, .Path:
			value := field(&copied, s, string)
			value^ = strings.clone(value^, allocator)
		case .Names:
			list := field(&copied, s, [dynamic]string)
			list^ = clone_names(list[:], allocator)
		}
	}
	return copied
}

// Frees every string and list of c, with c.allocator, and clears c.
config_destroy :: proc(c: ^Config) {
	if c.allocator.procedure != nil {
		for &info, s in SETTINGS {
			#partial switch info.kind {
			case .Text, .Path:
				delete(field(c, s, string)^, c.allocator)
			case .Names:
				list := field(c, s, [dynamic]string)
				for name in list {delete(name, c.allocator)}
				delete(list^)
			}
		}
	}
	c^ = {}
}

// Whether a and b hold the same value for setting s.
setting_equal :: proc(a, b: ^Config, s: Setting) -> bool {
	switch SETTINGS[s].kind {
	case .Text, .Path:
		return field(a, s, string)^ == field(b, s, string)^
	case .Port, .Count, .Choice:
		return field(a, s, int)^ == field(b, s, int)^
	case .Flag:
		return field(a, s, bool)^ == field(b, s, bool)^
	case .Names:
		x, y := field(a, s, [dynamic]string), field(b, s, [dynamic]string)
		if len(x) != len(y) {return false}
		for name, i in x {
			if name != y[i] {return false}
		}
		return true
	case .Categories:
		return field(a, s, events.Hidden)^ == field(b, s, events.Hidden)^
	}
	return false
}

// Gives dst src's value for setting s, copying strings with dst.allocator.
setting_copy :: proc(dst, src: ^Config, s: Setting) {
	switch SETTINGS[s].kind {
	case .Text, .Path:
		value := field(dst, s, string)
		delete(value^, dst.allocator)
		value^ = strings.clone(field(src, s, string)^, dst.allocator)
	case .Port, .Count, .Choice:
		field(dst, s, int)^ = field(src, s, int)^
	case .Flag:
		field(dst, s, bool)^ = field(src, s, bool)^
	case .Names:
		set_names(dst, s, field(src, s, [dynamic]string)[:])
	case .Categories:
		field(dst, s, events.Hidden)^ = field(src, s, events.Hidden)^
	}
}

// Replaces the list setting s with copies of names, allocated with c.allocator.
@(private)
set_names :: proc(c: ^Config, s: Setting, names: []string) {
	list := field(c, s, [dynamic]string)
	for name in list {delete(name, c.allocator)}
	clear(list)
	for name in names {append(list, strings.clone(name, c.allocator))}
}

// The port or count setting s, for editing in place.
number :: proc(c: ^Config, s: Setting) -> ^int {
	assert(SETTINGS[s].kind == .Port || SETTINGS[s].kind == .Count)
	return field(c, s, int)
}

// The category-set setting s, for editing in place.
categories :: proc(c: ^Config, s: Setting) -> ^events.Hidden {
	assert(SETTINGS[s].kind == .Categories)
	return field(c, s, events.Hidden)
}

// The flag setting s, for editing in place.
flag :: proc(c: ^Config, s: Setting) -> ^bool {
	assert(SETTINGS[s].kind == .Flag)
	return field(c, s, bool)
}

// The text, path, port, count or names setting s as the settings form shows it, allocated with allocator.
setting_text :: proc(c: ^Config, s: Setting, allocator := context.allocator) -> string {
	#partial switch SETTINGS[s].kind {
	case .Text, .Path:
		return strings.clone(field(c, s, string)^, allocator)
	case .Port, .Count:
		return fmt.aprintf("%d", field(c, s, int)^, allocator = allocator)
	case .Names:
		return games.watched_format(field(c, s, [dynamic]string)[:], allocator)
	}
	panic("setting_text: not a text setting")
}

/*
Sets the text, path, port, count or names setting s from what the settings form shows, `text`. A path is
trimmed. A port or count is rounded and clamped to its range; an empty or invalid number (not a finite
number) takes `current`'s value instead (E15). Names are the comma-separated ones, trimmed, empty ones
dropped.
*/
setting_parse :: proc(c: ^Config, s: Setting, text: string, current: ^Config) {
	info := &SETTINGS[s]
	#partial switch info.kind {
	case .Text, .Path:
		value := field(c, s, string)
		delete(value^, c.allocator)
		value^ = strings.clone(strings.trim_space(text) if info.kind == .Path else text, c.allocator)
	case .Names:
		set_names(c, s, games.watched_parse(text, context.temp_allocator))
	case .Port, .Count:
		value := field(c, s, int)
		parsed, ok := strconv.parse_f64(strings.trim_space(text))
		if !ok || math.is_nan(parsed) || math.is_inf(parsed) {
			value^ = field(current, s, int)^
		} else {
			value^ = int(clamp(math.round(parsed), f64(info.min), f64(info.max)))
		}
	case:
		panic("setting_parse: not a text setting")
	}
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
// c.allocator. Returns false when text is not one JSON object or any known key has the wrong type or a value
// out of range for its type; c then holds a mix of old and new values and must be discarded.
@(private)
decode :: proc(text: string, c: ^Config) -> bool {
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
	for &info, s in SETTINGS {
		entry, present := object[info.key]
		if !present {continue}
		switch info.kind {
		case .Text, .Path:
			read := entry.(json.String) or_return
			value := field(c, s, string)
			delete(value^, c.allocator)
			value^ = strings.clone(read, c.allocator)
		case .Port, .Count:
			number := entry.(json.Integer) or_return
			if number < 0 || number > (PORT_MAX if info.kind == .Port else i64(max(int))) {return false}
			field(c, s, int)^ = int(number)
		case .Flag:
			field(c, s, bool)^ = entry.(json.Boolean) or_return
		case .Names:
			array := entry.(json.Array) or_return
			for element in array {
				_ = element.(json.String) or_return
			}
			list := field(c, s, [dynamic]string)
			for name in list {delete(name, c.allocator)}
			clear(list)
			for element in array {append(list, strings.clone(element.(json.String), c.allocator))}
		case .Categories:
			array := entry.(json.Array) or_return
			names := make([]string, len(array))
			for element, i in array {
				names[i] = strings.trim_space(element.(json.String) or_return)
			}
			field(c, s, events.Hidden)^ = events.hidden_from_names(names)
		case .Choice:
			name := entry.(json.String) or_return
			ordinal := info.number
			for known, i in info.names {
				if known == name {ordinal = i}
			}
			field(c, s, int)^ = ordinal
		}
	}
	return true
}

// c as pretty JSON: 2-space indent, ": " after keys, keys in SETTINGS order and no trailing newline, which is
// how the prototype wrote the file. Allocated with allocator.
@(private)
encode :: proc(c: ^Config, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "{\n")
	for &info, s in SETTINGS {
		if s != min(Setting) {strings.write_string(&b, ",\n")}
		strings.write_string(&b, "  ")
		write_json_string(&b, info.key)
		strings.write_string(&b, ": ")
		switch info.kind {
		case .Text, .Path:
			write_json_string(&b, field(c, s, string)^)
		case .Port, .Count:
			strings.write_int(&b, field(c, s, int)^)
		case .Flag:
			strings.write_string(&b, "true" if field(c, s, bool)^ else "false")
		case .Names:
			write_string_list(&b, field(c, s, [dynamic]string)[:])
		case .Categories:
			names := events.hidden_to_names(field(c, s, events.Hidden)^, context.temp_allocator)
			write_string_list(&b, names[:])
		case .Choice:
			write_json_string(&b, info.names[field(c, s, int)^])
		}
	}
	strings.write_string(&b, "\n}")
	return strings.to_string(b)
}

// The field of c that setting s describes, as a T.
@(private)
field :: proc(c: ^Config, s: Setting, $T: typeid) -> ^T {
	return (^T)(uintptr(c) + SETTINGS[s].offset)
}

@(private)
clone_names :: proc(names: []string, allocator: runtime.Allocator) -> [dynamic]string {
	copied := make([dynamic]string, 0, len(names), allocator)
	for name in names {append(&copied, strings.clone(name, allocator))}
	return copied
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
