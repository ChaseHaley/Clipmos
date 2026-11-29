package obs

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "clipmos:fsx"

// The port obs-websocket listens on unless its settings name another.
DEFAULT_WEBSOCKET_PORT :: 4455
// The length of the password enable_websocket sets when OBS has none.
PASSWORD_LENGTH :: 24

// The obs-websocket v5 server settings OBS 28+ keeps in its config.json, as far as Clipmos needs them
// to connect. Fields missing from the file, or holding the wrong JSON type, keep their zero values.
Websocket_Config :: struct {
	server_enabled: bool,
	// DEFAULT_WEBSOCKET_PORT when absent, not an integer, or outside 1..65535, as OBS does.
	port:           int,
	auth_required:  bool,
	// Owned, allocated with the allocator passed to read_websocket_config; free with
	// websocket_config_destroy.
	password:       string,
}

// What OBS's settings folder (config_root) holds, as far as Clipmos checks it: whether OBS has run, and
// its WebSocket settings when the file could be read.
Probe :: struct {
	has_run:         bool,
	websocket_found: bool,
	websocket:       Websocket_Config,
}

// Reads OBS's settings folder, only reading. The WebSocket password is allocated with `allocator`.
probe :: proc(allocator := context.allocator) -> (p: Probe) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	root, found := config_root(context.temp_allocator)
	if !found {return}
	p.has_run = has_run(root)
	path := websocket_config_file(root, context.temp_allocator)
	p.websocket, p.websocket_found = read_websocket_config(path, allocator)
	return
}

// `<root>\plugin_config\obs-websocket\config.json` under OBS's settings folder `root`, allocated with
// `allocator`.
websocket_config_file :: proc(root: string, allocator := context.allocator) -> string {
	path, _ := os.join_path({root, "plugin_config", "obs-websocket", "config.json"}, allocator)
	return path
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
	cfg.port = websocket_port(fields)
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

// Whether OBS's WebSocket settings file, which is only read, has the server on. False when the file is
// missing, as before OBS first ran, or unreadable.
websocket_enabled :: proc() -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return probe(context.temp_allocator).websocket.server_enabled
}

// The server_port of obs-websocket's settings, or DEFAULT_WEBSOCKET_PORT when it holds no port.
@(private = "file")
websocket_port :: proc(fields: json.Object) -> int {
	port, is_integer := fields["server_port"].(json.Integer)
	return int(port) if is_integer && port >= 1 && port <= 65535 else DEFAULT_WEBSOCKET_PORT
}

/*
Turns on obs-websocket's server in its config.json under OBS's settings folder `root` (config_root in
production, a temporary folder in tests). Refuses with .Obs_Running when `is_running` reports OBS, which
rewrites the file when it exits. A missing file is created. When the server is off it is turned on with
authentication, keeping server_port (4455 when absent or invalid) and a non-empty server_password, or
else setting a new random one; every other key is kept, and the file is replaced atomically. A server
already on is left alone (.Unchanged). `port` and `password` are what Clipmos connects with (the password
is "" when authentication is off) and the password is allocated with `allocator`; `message` is a static
sentence, set for .Obs_Running and .Failed.
*/
@(require_results)
enable_websocket :: proc(
	root: string,
	is_running: Running_Check = obs_running,
	allocator := context.allocator,
) -> (
	port: int,
	password: string,
	outcome: Setup_Outcome,
	message: string,
) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	if is_running() {
		return 0, "", .Obs_Running, OBS_RUNNING_TEXT
	}
	path := websocket_config_file(root, context.temp_allocator)
	fields: json.Object
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err == nil {
		value, parse_err := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
		object, is_object := value.(json.Object)
		if parse_err != .None || !is_object {
			return 0, "", .Failed, "OBS's WebSocket settings file is not valid JSON."
		}
		fields = object
	} else if os.exists(path) {
		return 0, "", .Failed, "Could not read OBS's WebSocket settings."
	} else {
		fields = make(json.Object, context.temp_allocator)
	}

	port = websocket_port(fields)
	existing_password, _ := fields["server_password"].(json.String)
	if enabled, _ := fields["server_enabled"].(json.Boolean); enabled {
		auth, _ := fields["auth_required"].(json.Boolean)
		return port, strings.clone(existing_password if auth else "", allocator), .Unchanged, ""
	}

	secret := existing_password
	if secret == "" {
		secret = generate_password(context.temp_allocator)
	}
	fields["server_enabled"] = json.Boolean(true)
	fields["auth_required"] = json.Boolean(true)
	fields["server_port"] = json.Integer(port)
	fields["server_password"] = json.String(secret)
	options := json.Marshal_Options {
		pretty           = true,
		use_spaces       = true,
		spaces           = 4,
		sort_maps_by_key = true,
	}
	text, marshal_err := json.marshal(fields, options, context.temp_allocator)
	if marshal_err != nil {
		return 0, "", .Failed, "Could not build OBS's WebSocket settings."
	}
	if written, _ := fsx.write_atomic(path, text); !written {
		return 0, "", .Failed, "Could not write OBS's WebSocket settings."
	}
	return port, strings.clone(secret, allocator), .Changed, ""
}

// A random password of PASSWORD_LENGTH letters and digits from the system's cryptographic generator,
// allocated with `allocator`.
@(private = "file")
generate_password :: proc(allocator: runtime.Allocator) -> string {
	ALPHABET :: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
	// Bytes from here up are skipped so that every character is equally likely.
	LIMIT :: 256 - 256 % len(ALPHABET)
	alphabet := ALPHABET
	out := make([]u8, PASSWORD_LENGTH, allocator)
	filled := 0
	for filled < PASSWORD_LENGTH {
		random: [64]u8
		crypto.rand_bytes(random[:])
		for b in random {
			if int(b) >= LIMIT {
				continue
			}
			out[filled] = alphabet[int(b) % len(alphabet)]
			filled += 1
			if filled == PASSWORD_LENGTH {
				break
			}
		}
	}
	return string(out)
}
