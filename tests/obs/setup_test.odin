package obs_test

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"
import "clipmos:obs"
import fake_obs "../support/fake_obs"

// Every test here writes into its own temporary folder standing in for %APPDATA%\obs-studio, and
// pretends OBS is closed (or running) through an injected check; nothing touches the user's real OBS
// settings or looks at the real process list.

@(private = "file")
never_running :: proc() -> bool {
	return false
}

@(private = "file")
always_running :: proc() -> bool {
	return true
}

@(private = "file")
temp_root :: proc(t: ^testing.T, loc := #caller_location) -> (root: string, ok: bool) {
	dir, err := os.make_directory_temp("", "clipmos_obs_setup_*", context.allocator)
	return dir, testing.expectf(t, err == nil, "could not create a temp dir: %v", err, loc = loc)
}

@(private = "file")
remove_root :: proc(root: string) {
	_ = os.remove_all(root)
	delete(root)
}

// Writes `text` to `path`, creating its folder first.
@(private = "file")
write_text :: proc(t: ^testing.T, path, text: string, loc := #caller_location) -> bool {
	_ = os.make_directory_all(os.dir(path))
	return testing.expect_value(t, os.write_entire_file(path, text), nil, loc = loc)
}

// The file's text, allocated with the temp allocator; "" when it cannot be read.
@(private = "file")
read_text :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return string(data) if err == nil else ""
}

@(private = "file")
is_alphanumeric :: proc(s: string) -> bool {
	for c in transmute([]u8)s {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') {
			return false
		}
	}
	return true
}

// The profile settings the profile tests set up, as detect_profile_settings would find them.
@(private = "file")
fixture := obs.Profile_Settings {
	buffer_dir = `D:\Videos\Clipmos\buffer`,
	encoder    = obs.ENCODER_NVENC,
	width      = 2560,
	height     = 1440,
	monitor_id = `\\?\DISPLAY#GSM5B7F#5&1234&0&UID4352#{e6f07b5f-ee97-4a90-b076-33f57bf4eaa7}`,
}

@(private = "file")
expect_string :: proc(t: ^testing.T, object: json.Object, key, want: string, loc := #caller_location) {
	value, is_string := object[key].(json.String)
	testing.expectf(t, is_string && value == want, "%s is %v, not %q", key, object[key], want, loc = loc)
}

@(private = "file")
expect_bool :: proc(t: ^testing.T, object: json.Object, key: string, want: bool, loc := #caller_location) {
	value, is_bool := object[key].(json.Boolean)
	testing.expectf(t, is_bool && value == want, "%s is %v, not %v", key, object[key], want, loc = loc)
}

@(test)
websocket_enable_creates_a_missing_config :: proc(t: ^testing.T) {
	root, ok := temp_root(t)
	if !ok {
		return
	}
	defer remove_root(root)

	port, password, outcome, message := obs.enable_websocket(root, never_running)
	defer delete(password)
	testing.expect_value(t, outcome, obs.Setup_Outcome.Changed)
	testing.expect_value(t, message, "")
	testing.expect_value(t, port, 4455)
	testing.expect_value(t, len(password), obs.PASSWORD_LENGTH)
	testing.expectf(t, is_alphanumeric(password), "password %q is not letters and digits", password)

	path := obs.websocket_config_file(root, context.temp_allocator)
	cfg, read := obs.read_websocket_config(path)
	defer obs.websocket_config_destroy(&cfg)
	testing.expect(t, read, "the written config.json does not read back")
	testing.expect(t, cfg.server_enabled)
	testing.expect(t, cfg.auth_required)
	testing.expect_value(t, cfg.port, 4455)
	testing.expect_value(t, cfg.password, password)
}

@(test)
websocket_enable_turns_on_a_disabled_server_and_keeps_other_keys :: proc(t: ^testing.T) {
	root, ok := temp_root(t)
	if !ok {
		return
	}
	defer remove_root(root)
	path := obs.websocket_config_file(root, context.temp_allocator)
	text := `{"alerts_enabled":true,"auth_required":false,"first_load":false,` +
		`"server_enabled":false,"server_password":"keep me","server_port":4460}`
	if !write_text(t, path, text) {
		return
	}

	port, password, outcome, _ := obs.enable_websocket(root, never_running)
	defer delete(password)
	testing.expect_value(t, outcome, obs.Setup_Outcome.Changed)
	testing.expect_value(t, port, 4460)
	testing.expect_value(t, password, "keep me")

	value, parse_err := json.parse_string(read_text(path), .JSON, true)
	defer json.destroy_value(value)
	testing.expect_value(t, parse_err, json.Error.None)
	fields, _ := value.(json.Object)
	expect_bool(t, fields, "server_enabled", true)
	expect_bool(t, fields, "auth_required", true)
	port_value, _ := fields["server_port"].(json.Integer)
	testing.expect_value(t, port_value, 4460)
	expect_string(t, fields, "server_password", "keep me")
	expect_bool(t, fields, "alerts_enabled", true)
	expect_bool(t, fields, "first_load", false)
	testing.expect_value(t, len(fields), 6)
}

@(test)
websocket_enable_generates_a_password_when_the_old_one_is_empty :: proc(t: ^testing.T) {
	root, ok := temp_root(t)
	if !ok {
		return
	}
	defer remove_root(root)
	path := obs.websocket_config_file(root, context.temp_allocator)
	if !write_text(t, path, `{"server_enabled":false,"server_password":""}`) {
		return
	}

	port, password, outcome, _ := obs.enable_websocket(root, never_running)
	defer delete(password)
	testing.expect_value(t, outcome, obs.Setup_Outcome.Changed)
	testing.expect_value(t, port, 4455)
	testing.expect_value(t, len(password), obs.PASSWORD_LENGTH)
	cfg, _ := obs.read_websocket_config(path)
	defer obs.websocket_config_destroy(&cfg)
	testing.expect_value(t, cfg.password, password)
}

@(test)
websocket_enable_leaves_an_enabled_server_alone :: proc(t: ^testing.T) {
	root, ok := temp_root(t)
	if !ok {
		return
	}
	defer remove_root(root)
	path := obs.websocket_config_file(root, context.temp_allocator)
	text := `{"auth_required":true,"server_enabled":true,"server_password":"abc","server_port":4470}`
	if !write_text(t, path, text) {
		return
	}

	port, password, outcome, _ := obs.enable_websocket(root, never_running)
	defer delete(password)
	testing.expect_value(t, outcome, obs.Setup_Outcome.Unchanged)
	testing.expect_value(t, port, 4470)
	testing.expect_value(t, password, "abc")
	testing.expect_value(t, read_text(path), text)
}

@(test)
websocket_enable_refuses_while_obs_runs :: proc(t: ^testing.T) {
	root, ok := temp_root(t)
	if !ok {
		return
	}
	defer remove_root(root)
	path := obs.websocket_config_file(root, context.temp_allocator)
	text := `{"server_enabled":false}`
	if !write_text(t, path, text) {
		return
	}

	_, password, outcome, message := obs.enable_websocket(root, always_running)
	defer delete(password)
	testing.expect_value(t, outcome, obs.Setup_Outcome.Obs_Running)
	testing.expect_value(t, message, obs.OBS_RUNNING_TEXT)
	testing.expect_value(t, read_text(path), text)

	// Without a config.json nothing is created either.
	empty, made := temp_root(t)
	if !made {
		return
	}
	defer remove_root(empty)
	_, second, second_outcome, _ := obs.enable_websocket(empty, always_running)
	defer delete(second)
	testing.expect_value(t, second_outcome, obs.Setup_Outcome.Obs_Running)
	testing.expect(t, !os.exists(obs.websocket_config_file(empty, context.temp_allocator)))
}

@(test)
websocket_enable_keeps_a_broken_config :: proc(t: ^testing.T) {
	root, ok := temp_root(t)
	if !ok {
		return
	}
	defer remove_root(root)
	path := obs.websocket_config_file(root, context.temp_allocator)
	if !write_text(t, path, "{not json") {
		return
	}
	_, password, outcome, message := obs.enable_websocket(root, never_running)
	defer delete(password)
	testing.expect_value(t, outcome, obs.Setup_Outcome.Failed)
	testing.expect(t, message != "", "a failure must say why")
	testing.expect_value(t, read_text(path), "{not json")
}

@(test)
ini_merge_updates_adds_and_keeps_lines :: proc(t: ^testing.T) {
	text := "[General]\nName=Old\n\n[Video]\nBaseCX=1280\nScaleType=bicubic\n\n[SimpleOutput]\nVBitrate=6000\n"
	entries := []obs.Ini_Entry {
		{"General", "Name", "Clipmos"},
		{"Video", "BaseCX", "2560"},
		{"Video", "BaseCY", "1440"},
		{"AdvOut", "RecFormat2", "hybrid_mp4"},
	}
	merged := obs.ini_merge(text, entries, context.temp_allocator)
	want :=
		"[General]\nName=Clipmos\n\n[Video]\nBaseCX=2560\nScaleType=bicubic\nBaseCY=1440\n\n" +
		"[SimpleOutput]\nVBitrate=6000\n\n[AdvOut]\nRecFormat2=hybrid_mp4\n"
	testing.expect_value(t, merged, want)
	// Merging again changes nothing.
	testing.expect_value(t, obs.ini_merge(merged, entries, context.temp_allocator), merged)
}

@(test)
ini_merge_keeps_bom_crlf_and_comments :: proc(t: ^testing.T) {
	text := "\xef\xbb\xbf[BasicWindow]\r\nSysTrayEnabled=false\r\n; a note\r\nGeometry=abc\r\n"
	entries := []obs.Ini_Entry{{"BasicWindow", "SysTrayEnabled", "true"}}
	merged := obs.ini_merge(text, entries, context.temp_allocator)
	want := "\xef\xbb\xbf[BasicWindow]\r\nSysTrayEnabled=true\r\n; a note\r\nGeometry=abc\r\n"
	testing.expect_value(t, merged, want)
	// A key that only appears in another section is added to the right one.
	other := obs.ini_merge("[Other]\nSysTrayEnabled=false\n", entries, context.temp_allocator)
	testing.expect_value(t, other, "[Other]\nSysTrayEnabled=false\n\n[BasicWindow]\nSysTrayEnabled=true\n")
}

@(test)
profile_setup_writes_profile_collection_and_tray :: proc(t: ^testing.T) {
	root, ok := temp_root(t)
	if !ok {
		return
	}
	defer remove_root(root)
	user_ini, _ := os.join_path({root, "user.ini"}, context.temp_allocator)
	if !write_text(t, user_ini, "[BasicWindow]\nSysTrayEnabled=false\nGeometry=abc\n") {
		return
	}

	outcome, message := obs.setup_clipmos_profile(root, fixture, never_running)
	testing.expect_value(t, outcome, obs.Setup_Outcome.Changed)
	testing.expect_value(t, message, "")

	profile := read_text(obs.profile_ini_path(root, context.temp_allocator))
	want_profile := strings.concatenate(
		{
			"[General]\nName=Clipmos\n\n",
			"[Output]\nMode=Advanced\n\n",
			"[AdvOut]\nRecType=Standard\nRecFilePath=", `D:\\Videos\\Clipmos\\buffer`, "\nRecFormat2=hybrid_mp4\n",
			"RecEncoder=obs_nvenc_h264_tex\nRecSplitFile=true\nRecSplitFileType=Manual\n\n",
			"[Video]\nBaseCX=2560\nBaseCY=1440\nOutputCX=2560\nOutputCY=1440\nFPSType=0\nFPSCommon=60\n",
		},
		context.temp_allocator,
	)
	testing.expect_value(t, profile, want_profile)
	want_user_ini := "[BasicWindow]\nSysTrayEnabled=true\nGeometry=abc\n\n[General]\nFirstRun=true\n"
	testing.expect_value(t, read_text(user_ini), want_user_ini)
	want_encoder := `{"rate_control":"CQP","cqp":16,"preset":"p6","keyint_sec":1}`
	testing.expect_value(t, read_text(obs.record_encoder_path(root, context.temp_allocator)), want_encoder)
	global_ini, _ := os.join_path({root, "global.ini"}, context.temp_allocator)
	testing.expect(t, !os.exists(global_ini), "global.ini was created")

	collection_text := read_text(obs.collection_json_path(root, context.temp_allocator))
	value, parse_err := json.parse_string(collection_text, .JSON, true)
	defer json.destroy_value(value)
	testing.expect_value(t, parse_err, json.Error.None)
	collection, _ := value.(json.Object)
	expect_string(t, collection, "name", "Clipmos")
	expect_string(t, collection, "current_scene", "Clipmos")
	expect_string(t, collection, "current_program_scene", "Clipmos")
	order, _ := collection["scene_order"].(json.Array)
	if testing.expect_value(t, len(order), 1) {
		first, _ := order[0].(json.Object)
		expect_string(t, first, "name", "Clipmos")
	}
	sources, _ := collection["sources"].(json.Array)
	scene_found, capture_found := false, false
	for source in sources {
		fields, _ := source.(json.Object)
		id, _ := fields["id"].(json.String)
		settings, _ := fields["settings"].(json.Object)
		switch id {
		case "scene":
			scene_found = true
			items, _ := settings["items"].(json.Array)
			if testing.expect_value(t, len(items), 1) {
				item, _ := items[0].(json.Object)
				expect_string(t, item, "name", "Display Capture")
				expect_bool(t, item, "visible", true)
			}
		case "monitor_capture":
			capture_found = true
			expect_string(t, fields, "name", "Display Capture")
			expect_string(t, settings, "monitor_id", fixture.monitor_id)
		case:
			testing.expectf(t, false, "unexpected source kind %q", id)
		}
	}
	testing.expect(t, scene_found, "the collection has no scene")
	testing.expect(t, capture_found, "the collection has no Display Capture")
	desktop, _ := collection["DesktopAudioDevice1"].(json.Object)
	expect_string(t, desktop, "id", "wasapi_output_capture")
	mic, _ := collection["AuxAudioDevice1"].(json.Object)
	expect_string(t, mic, "id", "wasapi_input_capture")

	// A second run finds everything in place.
	again, _ := obs.setup_clipmos_profile(root, fixture, never_running)
	testing.expect_value(t, again, obs.Setup_Outcome.Unchanged)
}

@(test)
profile_setup_skips_the_wizard_of_an_obs_that_never_ran :: proc(t: ^testing.T) {
	root, ok := temp_root(t)
	if !ok {
		return
	}
	defer remove_root(root)
	outcome, _ := obs.setup_clipmos_profile(root, fixture, never_running)
	testing.expect_value(t, outcome, obs.Setup_Outcome.Changed)
	user_ini, _ := os.join_path({root, "user.ini"}, context.temp_allocator)
	testing.expect_value(t, read_text(user_ini), "[General]\nFirstRun=true\n\n[BasicWindow]\nSysTrayEnabled=true\n")
	global_ini, _ := os.join_path({root, "global.ini"}, context.temp_allocator)
	testing.expect(t, !os.exists(global_ini), "global.ini was created")
}

@(test)
profile_setup_rewrites_the_encoder_settings_for_a_new_quality :: proc(t: ^testing.T) {
	root, ok := temp_root(t)
	if !ok {
		return
	}
	defer remove_root(root)
	encoder_path := obs.record_encoder_path(root, context.temp_allocator)
	if !write_text(t, encoder_path, `{"rate_control":"CBR","bitrate":6000}`) {
		return
	}
	settings := fixture
	settings.quality = .Compact
	outcome, _ := obs.setup_clipmos_profile(root, settings, never_running)
	testing.expect_value(t, outcome, obs.Setup_Outcome.Changed)
	testing.expect_value(t, read_text(encoder_path), `{"rate_control":"CQP","cqp":26,"preset":"p5","keyint_sec":1}`)
	again, _ := obs.setup_clipmos_profile(root, settings, never_running)
	testing.expect_value(t, again, obs.Setup_Outcome.Unchanged)
}

@(test)
encoder_settings_follow_the_encoder_and_quality :: proc(t: ^testing.T) {
	cases := []struct {
		encoder: string,
		quality: obs.Recording_Quality,
		want:    string,
	} {
		{obs.ENCODER_NVENC, .Balanced, `{"rate_control":"CQP","cqp":23,"preset":"p5","keyint_sec":1}`},
		{obs.ENCODER_AMF, .High, `{"rate_control":"CQP","cqp":16,"keyint_sec":1}`},
		{obs.ENCODER_QSV, .Compact, `{"rate_control":"CQP","cqp":26,"keyint_sec":1}`},
		{obs.ENCODER_X264, .High, `{"rate_control":"CRF","crf":16,"keyint_sec":1}`},
	}
	for c in cases {
		testing.expect_value(t, obs.record_encoder_json(c.encoder, c.quality, context.temp_allocator), c.want)
	}
}

@(test)
profile_setup_merges_an_existing_profile_and_keeps_the_collection :: proc(t: ^testing.T) {
	root, ok := temp_root(t)
	if !ok {
		return
	}
	defer remove_root(root)
	profile_path := obs.profile_ini_path(root, context.temp_allocator)
	collection_path := obs.collection_json_path(root, context.temp_allocator)
	if !write_text(t, profile_path, "[General]\nName=Clipmos\n\n[SimpleOutput]\nVBitrate=6000\n") {
		return
	}
	edited := `{"name":"Clipmos","sources":[]}`
	if !write_text(t, collection_path, edited) {
		return
	}
	other_profile, _ := os.join_path({root, "basic", "profiles", "Streaming", "basic.ini"}, context.temp_allocator)
	if !write_text(t, other_profile, "[General]\nName=Streaming\n") {
		return
	}

	outcome, _ := obs.setup_clipmos_profile(root, fixture, never_running)
	testing.expect_value(t, outcome, obs.Setup_Outcome.Changed)
	profile := read_text(profile_path)
	testing.expect(t, strings.contains(profile, "[SimpleOutput]\nVBitrate=6000\n"), "an unrelated key was lost")
	testing.expect(t, strings.contains(profile, "RecFormat2=hybrid_mp4\n"), "the recording format was not set")
	testing.expect_value(t, read_text(collection_path), edited)
	testing.expect_value(t, read_text(other_profile), "[General]\nName=Streaming\n")
}

@(test)
profile_setup_refuses_while_obs_runs :: proc(t: ^testing.T) {
	root, ok := temp_root(t)
	if !ok {
		return
	}
	defer remove_root(root)
	outcome, message := obs.setup_clipmos_profile(root, fixture, always_running)
	testing.expect_value(t, outcome, obs.Setup_Outcome.Obs_Running)
	testing.expect_value(t, message, obs.OBS_RUNNING_TEXT)
	testing.expect(t, !os.exists(obs.profile_ini_path(root, context.temp_allocator)))
	testing.expect(t, !os.exists(obs.collection_json_path(root, context.temp_allocator)))
	testing.expect(t, !os.exists(obs.record_encoder_path(root, context.temp_allocator)))
}

@(test)
encoder_follows_the_gpu_vendor :: proc(t: ^testing.T) {
	testing.expect_value(t, obs.encoder_for_vendor(0x10DE), "obs_nvenc_h264_tex")
	testing.expect_value(t, obs.encoder_for_vendor(0x1002), "h264_texture_amf")
	testing.expect_value(t, obs.encoder_for_vendor(0x8086), "obs_qsv11_v2")
	testing.expect_value(t, obs.encoder_for_vendor(0x1414), "obs_x264")
}

@(test)
launch_argv_adds_the_profile_only_when_asked :: proc(t: ^testing.T) {
	exe := `C:\Program Files\obs-studio\bin\64bit\obs64.exe`
	plain := obs.launch_argv(exe, 4455, false, context.temp_allocator)
	want_plain := []string{exe, "--minimize-to-tray", "--disable-shutdown-check", "--websocket_port", "4455"}
	joined_plain := strings.join(plain, "|", context.temp_allocator)
	testing.expect_value(t, joined_plain, strings.join(want_plain, "|", context.temp_allocator))

	profiled := obs.launch_argv(exe, 4460, true, context.temp_allocator)
	want_profiled := []string {
		exe,
		"--minimize-to-tray",
		"--disable-shutdown-check",
		"--websocket_port",
		"4460",
		"--profile",
		"Clipmos",
		"--collection",
		"Clipmos",
	}
	joined := strings.join(profiled, "|", context.temp_allocator)
	testing.expect_value(t, joined, strings.join(want_profiled, "|", context.temp_allocator))
}

// Connects a client to a fake OBS whose program scene is `name` holding `items`, and checks the scene.
@(private = "file")
check_scene :: proc(
	t: ^testing.T,
	name: string,
	items: []fake_obs.Scene_Item,
	want: obs.Scene_Check,
	loc := #caller_location,
) {
	server: fake_obs.Server
	client: obs.Client
	defer {
		obs.client_destroy(&client)
		fake_obs.stop(&server)
	}
	port, started := fake_obs.start(&server, "")
	if !testing.expect(t, started, "the fake OBS did not start", loc = loc) {
		return
	}
	fake_obs.set_scene(&server, name, items)
	if !testing.expect_value(t, obs.client_connect(&client, "127.0.0.1", port, ""), obs.Error.None, loc = loc) {
		return
	}
	scene, check, err := obs.check_program_scene(&client)
	defer delete(scene)
	testing.expect_value(t, err, obs.Error.None, loc = loc)
	testing.expect_value(t, check, want, loc = loc)
	testing.expect_value(t, scene, name, loc = loc)
}

@(test)
scene_check_finds_a_capture_source :: proc(t: ^testing.T) {
	check_scene(t, "Gameplay", {{name = "Display Capture", kind = "monitor_capture", enabled = true}}, .Ok)
	// A nested scene has no input kind and counts as video.
	check_scene(t, "Nested", {{name = "Overlay Scene", kind = "", enabled = true}}, .Ok)
}

@(test)
scene_check_reports_an_empty_scene :: proc(t: ^testing.T) {
	check_scene(t, "Blank", {}, .Empty)
	audio_only := []fake_obs.Scene_Item {
		{name = "Mic", kind = "wasapi_input_capture", enabled = true},
		{name = "Desktop", kind = "wasapi_output_capture", enabled = true},
		{name = "Hidden Capture", kind = "monitor_capture", enabled = false},
	}
	check_scene(t, "Audio Only", audio_only, .Empty)
}
