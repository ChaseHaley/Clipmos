#+build windows
package config

import "base:runtime"
import "core:os"
import "core:strings"
import w "core:sys/windows"

// The folder name Clipmos keeps its data and recordings under.
APP_FOLDER :: "Clipmos"

// Where Clipmos keeps its files. Every string is allocated with the allocator the Paths were made with,
// which paths_destroy frees them with.
Paths :: struct {
	data_dir:         string, // %LOCALAPPDATA%\Clipmos
	config_file:      string, // <data>\config.json
	events_file:      string, // <data>\events.json
	probe_cache_file: string, // <data>\probe_cache.json
	montage_file:     string, // <data>\montage.json
	kept_file:        string, // <data>\kept.json: the sessions kept out of the rolling buffer
	audio_cache_dir:  string, // <data>\audio_cache
	clipboard_dir:    string, // <data>\clipboard: copies put on the clipboard, deleted on the next start
	shader_cache_dir: string, // <data>\shader_cache: mpv's compiled shaders, so a player's first frame is quick
	logs_dir:         string, // <data>\logs
	tools_dir:        string, // <data>\bin: tools found before PATH, and where yt-dlp downloads go
	videos_root:      string, // Known Folder Videos (fallback %USERPROFILE%, then ".") + \Clipmos
	// The allocator every string above was allocated with, kept so paths_destroy can free them.
	allocator:        runtime.Allocator,
}

// The real locations: %LOCALAPPDATA%\Clipmos (".\Clipmos" when the variable is unset) for data, and the
// user's Videos Known Folder (else %USERPROFILE%, else ".") plus \Clipmos for recordings. Nothing is
// created here; ensure_dirs does that.
paths_resolve :: proc(allocator := context.allocator) -> Paths {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	local_app_data, local_found := os.lookup_env("LOCALAPPDATA", context.temp_allocator)
	data_dir := join_path(local_app_data, APP_FOLDER, context.temp_allocator)
	if !local_found || local_app_data == "" {
		data_dir = join_path(".", APP_FOLDER, context.temp_allocator)
	}
	videos_dir := videos_folder(context.temp_allocator)
	return paths_at(data_dir, join_path(videos_dir, APP_FOLDER, context.temp_allocator), allocator)
}

// Paths rooted at the given folders instead of the real ones, so tests never touch the user's data.
// data_dir and videos_root are copied.
paths_at :: proc(data_dir, videos_root: string, allocator := context.allocator) -> Paths {
	return Paths {
		data_dir = strings.clone(data_dir, allocator),
		config_file = join_path(data_dir, "config.json", allocator),
		events_file = join_path(data_dir, "events.json", allocator),
		probe_cache_file = join_path(data_dir, "probe_cache.json", allocator),
		montage_file = join_path(data_dir, "montage.json", allocator),
		kept_file = join_path(data_dir, "kept.json", allocator),
		audio_cache_dir = join_path(data_dir, "audio_cache", allocator),
		clipboard_dir = join_path(data_dir, "clipboard", allocator),
		shader_cache_dir = join_path(data_dir, "shader_cache", allocator),
		logs_dir = join_path(data_dir, "logs", allocator),
		tools_dir = join_path(data_dir, "bin", allocator),
		videos_root = strings.clone(videos_root, allocator),
		allocator = allocator,
	}
}

paths_destroy :: proc(p: ^Paths) {
	if p.allocator.procedure != nil {
		delete(p.data_dir, p.allocator)
		delete(p.config_file, p.allocator)
		delete(p.events_file, p.allocator)
		delete(p.probe_cache_file, p.allocator)
		delete(p.montage_file, p.allocator)
		delete(p.kept_file, p.allocator)
		delete(p.audio_cache_dir, p.allocator)
		delete(p.clipboard_dir, p.allocator)
		delete(p.shader_cache_dir, p.allocator)
		delete(p.logs_dir, p.allocator)
		delete(p.tools_dir, p.allocator)
		delete(p.videos_root, p.allocator)
	}
	p^ = {}
}

// The user's Videos folder from the Known Folder API, falling back to %USERPROFILE% and then ".", the
// same order the prototype used. The result is allocated with allocator.
@(private)
videos_folder :: proc(allocator: runtime.Allocator) -> string {
	folder_id := w.FOLDERID_Videos
	path_w: w.LPWSTR
	hr := w.SHGetKnownFolderPath(&folder_id, 0, nil, &path_w)
	// The API allocates the path even on some failures, so it is always freed.
	defer w.CoTaskMemFree(path_w)
	if hr == 0 && path_w != nil {
		videos, err := w.wstring_to_utf8(w.wstring(path_w), -1, allocator)
		if err == nil && videos != "" {
			return videos
		}
		delete(videos, allocator)
	}
	profile, profile_found := os.lookup_env("USERPROFILE", allocator)
	if profile_found && profile != "" {
		return profile
	}
	delete(profile, allocator)
	return strings.clone(".", allocator)
}

// dir and name joined by a single backslash, allocated with allocator.
@(private)
join_path :: proc(dir, name: string, allocator: runtime.Allocator) -> string {
	trimmed := strings.trim_right(dir, "\\/")
	if trimmed == "" && dir != "" {
		// A bare root such as "\" keeps its separator.
		trimmed = dir[:1]
		return strings.concatenate({trimmed, name}, allocator)
	}
	return strings.concatenate({trimmed, "\\", name}, allocator)
}
