package obs_test

import "core:os"
import "core:testing"
import "clipmos:obs"

// Every test reads a config.json written into its own temporary directory; nothing here reads the
// user's real OBS settings.

// Writes `text` as config.json in a fresh temporary directory, reads it back through
// read_websocket_config, checks the file bytes are unchanged, and removes the directory. The returned
// password is allocated with context.allocator; free with obs.websocket_config_destroy.
@(private = "file")
read_text :: proc(
	t: ^testing.T,
	text: string,
	loc := #caller_location,
) -> (
	cfg: obs.Websocket_Config,
	ok: bool,
) {
	dir, dir_err := os.make_directory_temp("", "clipmos_obs_ws_*", context.allocator)
	if !testing.expect_value(t, dir_err, nil, loc = loc) {
		return
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	path, _ := os.join_path({dir, "config.json"}, context.temp_allocator)
	testing.expect_value(t, os.write_entire_file(path, text), nil, loc = loc)

	cfg, ok = obs.read_websocket_config(path)

	after, read_err := os.read_entire_file(path, context.temp_allocator)
	testing.expect_value(t, read_err, nil, loc = loc)
	testing.expect(t, string(after) == text, "reading changed the config file", loc = loc)
	return
}

@(test)
websocket_config_reads_full_file :: proc(t: ^testing.T) {
	cfg, ok := read_text(
		t,
		`{"alerts_enabled":false,"auth_required":true,"first_load":false,"server_enabled":true,"server_password":"hunter2 with spaces","server_port":4455}`,
	)
	defer obs.websocket_config_destroy(&cfg)
	testing.expect(t, ok)
	testing.expect(t, cfg.server_enabled)
	testing.expect_value(t, cfg.port, 4455)
	testing.expect(t, cfg.auth_required)
	testing.expect_value(t, cfg.password, "hunter2 with spaces")
}

@(test)
websocket_config_reads_auth_off :: proc(t: ^testing.T) {
	cfg, ok := read_text(t, `{"auth_required":false,"server_enabled":true,"server_password":"","server_port":4460}`)
	defer obs.websocket_config_destroy(&cfg)
	testing.expect(t, ok)
	testing.expect(t, cfg.server_enabled)
	testing.expect_value(t, cfg.port, 4460)
	testing.expect(t, !cfg.auth_required)
	testing.expect_value(t, cfg.password, "")
}

@(test)
websocket_config_missing_keys_keep_defaults :: proc(t: ^testing.T) {
	cfg, ok := read_text(t, `{"first_load":true}`)
	defer obs.websocket_config_destroy(&cfg)
	testing.expect(t, ok)
	testing.expect(t, !cfg.server_enabled)
	testing.expect_value(t, cfg.port, obs.DEFAULT_WEBSOCKET_PORT)
	testing.expect(t, !cfg.auth_required)
	testing.expect_value(t, cfg.password, "")
}

@(test)
websocket_config_skips_wrong_typed_keys :: proc(t: ^testing.T) {
	cfg, ok := read_text(
		t,
		`{"auth_required":"yes","server_enabled":true,"server_password":12,"server_port":"4455"}`,
	)
	defer obs.websocket_config_destroy(&cfg)
	testing.expect(t, ok)
	testing.expect(t, cfg.server_enabled)
	testing.expect_value(t, cfg.port, obs.DEFAULT_WEBSOCKET_PORT)
	testing.expect(t, !cfg.auth_required)
	testing.expect_value(t, cfg.password, "")
}

@(test)
websocket_config_takes_the_default_for_an_out_of_range_port :: proc(t: ^testing.T) {
	for text in ([]string{`{"server_port":0}`, `{"server_port":65536}`, `{"server_port":-1}`, `{"server_port":4455.5}`}) {
		cfg, ok := read_text(t, text)
		testing.expect(t, ok)
		testing.expectf(t, cfg.port == obs.DEFAULT_WEBSOCKET_PORT, "%s gave port %d", text, cfg.port)
		obs.websocket_config_destroy(&cfg)
	}
	cfg, ok := read_text(t, `{"server_port":65535}`)
	defer obs.websocket_config_destroy(&cfg)
	testing.expect(t, ok)
	testing.expect_value(t, cfg.port, 65535)
}

@(test)
websocket_config_rejects_invalid_json :: proc(t: ^testing.T) {
	for text in ([]string{"{not json", "", `[1,2,3]`, `"server_port"`, "4455"}) {
		cfg, ok := read_text(t, text)
		testing.expectf(t, !ok, "%q was accepted", text)
		obs.websocket_config_destroy(&cfg)
	}
}

@(test)
websocket_config_missing_file_fails :: proc(t: ^testing.T) {
	dir, dir_err := os.make_directory_temp("", "clipmos_obs_ws_*", context.allocator)
	if !testing.expect_value(t, dir_err, nil) {
		return
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	path, _ := os.join_path({dir, "config.json"}, context.temp_allocator)
	cfg, ok := obs.read_websocket_config(path)
	defer obs.websocket_config_destroy(&cfg)
	testing.expect(t, !ok)
	testing.expect(t, !os.exists(path), "reading created the config file")
}
