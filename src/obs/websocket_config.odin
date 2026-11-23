package obs

import "base:runtime"
import "core:encoding/json"
import "core:os"
import "core:strings"

// The obs-websocket v5 server settings OBS 28+ keeps in its config.json, as far as Clipmos needs them
// to connect. Fields missing from the file, or holding the wrong JSON type, keep their zero values.
Websocket_Config :: struct {
	server_enabled: bool,
	// 0 when absent, not an integer, or outside 1..65535.
	port:           int,
	auth_required:  bool,
	// Owned, allocated with the allocator passed to read_websocket_config; free with
	// websocket_config_destroy.
	password:       string,
}

// %APPDATA%\obs-studio\plugin_config\obs-websocket\config.json, allocated with `allocator`. False when
// APPDATA is unset or empty. Nothing is created or checked on disk.
websocket_config_path :: proc(allocator := context.allocator) -> (path: string, ok: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	app_data, found := os.lookup_env("APPDATA", context.temp_allocator)
	if !found || app_data == "" {
		return "", false
	}
	joined, join_err := os.join_path(
		{app_data, "obs-studio", "plugin_config", "obs-websocket", "config.json"},
		allocator,
	)
	if join_err != nil {
		return "", false
	}
	return joined, true
}

/*
Reads obs-websocket's config.json at `path`. The file is only read, never written, renamed or locked.
Parsing uses the temp allocator; only the password is allocated with `allocator`, and the caller frees
it with websocket_config_destroy. False when the file is missing, unreadable, or not a JSON object; a
key with the wrong type is skipped rather than failing the read.
*/
read_websocket_config :: proc(
	path: string,
	allocator := context.allocator,
) -> (
	cfg: Websocket_Config,
	ok: bool,
) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil {
		return {}, false
	}
	value, parse_err := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
	if parse_err != .None {
		return {}, false
	}
	fields, is_object := value.(json.Object)
	if !is_object {
		return {}, false
	}

	if enabled, is_bool := fields["server_enabled"].(json.Boolean); is_bool {
		cfg.server_enabled = enabled
	}
	if port, is_integer := fields["server_port"].(json.Integer); is_integer && port >= 1 && port <= 65535 {
		cfg.port = int(port)
	}
	if auth, is_bool := fields["auth_required"].(json.Boolean); is_bool {
		cfg.auth_required = auth
	}
	if password, is_string := fields["server_password"].(json.String); is_string {
		cfg.password = strings.clone(password, allocator)
	}
	return cfg, true
}

// Frees the password read_websocket_config allocated, with context.allocator, which must be the
// allocator that read it, and resets `cfg` to the zero value.
websocket_config_destroy :: proc(cfg: ^Websocket_Config) {
	delete(cfg.password)
	cfg^ = {}
}
