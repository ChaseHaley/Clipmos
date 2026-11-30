#+build windows
package setup_checklist_headless_test

import "core:strings"
import "core:testing"
import "clipmos:config"
import "cosmos:platform"
import "cosmos:ui"
import app "../../src"
import "../support/harness"

// The Buffer view's setup checklist: the pure evaluation of every combination that decides a row, and the
// empty viewer on the headless platform without services, whose disk checks a fake probe answers: the
// checklist shows on a fresh machine and fits the viewer at the minimum window size, its buttons open OBS's
// download page and Settings, an OBS that has run offers the separate Clipmos profile, ticked, and the
// "Armed & waiting" card returns once every check is ready.

// A fresh machine: nothing installed or set up, CS2 watched but its cfg never installed.
@(private = "file")
FRESH :: app.Setup_Inputs {
	cs2_watched = true,
}

// Everything set up: OBS installed and connected with a capture source, FFmpeg found, the CS2 cfg installed.
@(private = "file")
READY :: app.Setup_Inputs {
	obs_installed   = true,
	websocket_ready = true,
	obs_running     = true,
	obs_connected   = true,
	scene_check     = .Ok,
	ffmpeg_found    = true,
	cs2_watched     = true,
	gsi             = .Installed,
}

@(test)
fresh_machine_needs_everything :: proc(t: ^testing.T) {
	states := app.setup_checks_evaluate(FRESH)
	testing.expect_value(t, states[.Obs_Installed], app.Setup_State.Needed)
	testing.expect_value(t, states[.Obs_Connection], app.Setup_State.Needed)
	testing.expect_value(t, states[.Obs_Capture], app.Setup_State.Hidden)
	testing.expect_value(t, states[.Ffmpeg], app.Setup_State.Failed)
	testing.expect_value(t, states[.Cs2_Gsi], app.Setup_State.Needed)
	testing.expect(t, !app.setup_all_ready(states), "a fresh machine is ready")

	installed := app.setup_row(.Obs_Installed, states[.Obs_Installed], FRESH, "")
	testing.expect_value(t, installed.actions, [2]app.Setup_Action{.Download_Obs, .Locate_Obs})
	// Without OBS there is nothing to set up yet.
	connection := app.setup_row(.Obs_Connection, states[.Obs_Connection], FRESH, "")
	testing.expect_value(t, connection.actions, [2]app.Setup_Action{})
	gsi_row := app.setup_row(.Cs2_Gsi, states[.Cs2_Gsi], FRESH, "")
	testing.expect_value(t, gsi_row.actions[0], app.Setup_Action.Install_Gsi)
}

@(test)
connected_with_a_source_is_ready :: proc(t: ^testing.T) {
	states := app.setup_checks_evaluate(READY)
	for state, check in states {
		testing.expectf(t, state == .Ok, "%v is %v", check, state)
	}
	testing.expect(t, app.setup_all_ready(states), "a set-up machine is not ready")
	row := app.setup_row(.Obs_Connection, states[.Obs_Connection], READY, "")
	testing.expect_value(t, row.detail, "")
	testing.expect_value(t, row.actions, [2]app.Setup_Action{})
}

@(test)
empty_scene_needs_a_capture_source :: proc(t: ^testing.T) {
	inputs := READY
	inputs.scene_check = .Empty
	states := app.setup_checks_evaluate(inputs)
	testing.expect_value(t, states[.Obs_Capture], app.Setup_State.Needed)
	testing.expect(t, !app.setup_all_ready(states), "an empty scene is ready")
	row := app.setup_row(.Obs_Capture, states[.Obs_Capture], inputs, "Game")
	testing.expect(t, strings.contains(row.detail, "'Game'"), "the warning does not name the scene")
	testing.expect_value(t, row.actions, [2]app.Setup_Action{})
	// The scene is still being checked right after connecting: nothing to do yet.
	inputs.scene_check = .Unknown
	states = app.setup_checks_evaluate(inputs)
	testing.expect_value(t, states[.Obs_Capture], app.Setup_State.Pending)
	testing.expect(t, app.setup_all_ready(states), "a pending scene check keeps the checklist up")
}

@(test)
gsi_applies_only_to_a_watched_installed_cs2 :: proc(t: ^testing.T) {
	inputs := READY
	inputs.cs2_watched = false
	inputs.gsi = .Failed
	testing.expect_value(t, app.setup_checks_evaluate(inputs)[.Cs2_Gsi], app.Setup_State.Hidden)
	inputs.cs2_watched = true
	testing.expect_value(t, app.setup_checks_evaluate(inputs)[.Cs2_Gsi], app.Setup_State.Failed)
	inputs.gsi = .No_Cs2
	testing.expect_value(t, app.setup_checks_evaluate(inputs)[.Cs2_Gsi], app.Setup_State.Hidden)
	inputs.gsi = .Running
	testing.expect_value(t, app.setup_checks_evaluate(inputs)[.Cs2_Gsi], app.Setup_State.Pending)
}

@(test)
obs_connection_offers_the_fitting_action :: proc(t: ^testing.T) {
	// Installed but closed and never set up: the one-click setup.
	inputs := app.Setup_Inputs {
		obs_installed = true,
		ffmpeg_found  = true,
	}
	states := app.setup_checks_evaluate(inputs)
	testing.expect_value(t, states[.Obs_Connection], app.Setup_State.Needed)
	row := app.setup_row(.Obs_Connection, states[.Obs_Connection], inputs, "")
	testing.expect_value(t, row.actions[0], app.Setup_Action.Set_Up_Obs)
	// A new OBS always gets the Clipmos profile, so only one that has run offers the choice.
	testing.expect(t, !row.profile_choice, "a new OBS offers the profile choice")
	inputs.obs_has_run = true
	row = app.setup_row(.Obs_Connection, app.setup_checks_evaluate(inputs)[.Obs_Connection], inputs, "")
	testing.expect(t, row.profile_choice, "an OBS that has run offers no profile choice")
	inputs.obs_has_run = false
	// Closed but set up: the recorder connects once a game starts.
	inputs.websocket_ready = true
	testing.expect_value(t, app.setup_checks_evaluate(inputs)[.Obs_Connection], app.Setup_State.Ok)
	// Running, not set up: connect.
	inputs.websocket_ready = false
	inputs.obs_running = true
	states = app.setup_checks_evaluate(inputs)
	row = app.setup_row(.Obs_Connection, states[.Obs_Connection], inputs, "")
	testing.expect_value(t, row.actions[0], app.Setup_Action.Connect_Obs)
	// Running and the connect failed: retry, with the hint to set OBS up.
	inputs.obs_error = true
	states = app.setup_checks_evaluate(inputs)
	testing.expect_value(t, states[.Obs_Connection], app.Setup_State.Failed)
	row = app.setup_row(.Obs_Connection, states[.Obs_Connection], inputs, "")
	testing.expect(t, strings.contains(row.detail, "Set Up OBS"), "the failure gives no hint")
	// The setup running.
	inputs.setup_running = true
	testing.expect_value(t, app.setup_checks_evaluate(inputs)[.Obs_Connection], app.Setup_State.Pending)
}

@(test)
empty_viewer_shows_the_checklist_until_ready :: proc(t: ^testing.T) {
	harness.run(t, run)
}

@(private = "file")
run :: proc(t: ^testing.T, h: ^harness.Rig) {
	if !harness.start(h) {return}
	a := h.app
	platform.opened_clear()
	defer platform.opened_clear()
	// The smallest window: every button of the fresh machine's checklist stays inside the viewer.
	min_w, min_h := i32(f32(app.WINDOW_MIN_WIDTH) * a.scale), i32(f32(app.WINDOW_MIN_HEIGHT) * a.scale)
	app.app_event(a, platform.Resize_Event{window = a.window, width = min_w, height = min_h})
	harness.pump(h, 3)
	if !testing.expect(t, action_drawn(h, .Download_Obs), "a fresh machine shows no checklist") {return}
	box := app.viewer_box(a)
	inside :: proc(r, box: app.Rect) -> bool {
		return r.x >= box.x && r.y >= box.y && r.x + r.width <= box.x + box.width &&
			r.y + r.height <= box.y + box.height
	}
	for action in app.Setup_Action {
		r, drawn := harness.control(h, "setup.action", int(action))
		if drawn {testing.expectf(t, inside(r, box), "%v's button %v lies outside the viewer %v", action, r, box)}
	}
	for action in ([?]app.Setup_Action{.Download_Obs, .Locate_Obs, .Install_Gsi}) {
		testing.expectf(t, action_drawn(h, action), "no %v button", action)
	}

	if !harness.click_control(h, "setup.action", int(app.Setup_Action.Download_Obs)) {return}
	urls := platform.opened_urls()
	testing.expect(t, len(urls) == 1 && urls[0] == app.SETUP_OBS_DOWNLOAD_URL, "Download opened no page")

	// OBS installed and used before: Set Up OBS with the separate Clipmos profile ticked, inside the viewer.
	h.probe = {obs_installed = true, obs_has_run = true}
	if !testing.expect(t, harness.wait_drawn(h, "setup.profile_choice"), "no profile choice") {return}
	choice, _ := harness.control(h, "setup.profile_choice")
	testing.expect(t, action_drawn(h, .Set_Up_Obs), "no Set Up OBS button")
	testing.expectf(t, inside(choice, box), "the profile choice %v lies outside the viewer %v", choice, box)
	harness.move(h, {2, 2})
	before := profile_pixels(h, choice)
	harness.click(h, harness.centre(choice))
	harness.move(h, {2, 2})
	after := profile_pixels(h, choice)
	testing.expect(t, after != before, "clicking the profile choice did not change its visible checkbox")
	harness.click(h, harness.centre(choice))
	harness.move(h, {2, 2})
	testing.expect(t, profile_pixels(h, choice) == before, "a second click did not restore the checkbox")

	// Everything ready, and CS2 no longer watched, so its cfg does not apply: the "Armed & waiting" card.
	h.probe = {true, true, true, true}
	c := config.config_clone(a.config, context.temp_allocator)
	c.watched_games = make([dynamic]string, context.temp_allocator)
	append(&c.watched_games, "valorant.exe")
	_, applied := app.services_apply_config(a, c)
	if !testing.expect(t, applied, "the settings were not applied") {return}
	gone := harness.wait_drawn(h, "setup.profile_choice", drawn = false)
	testing.expect(t, gone && !any_action_drawn(h), "the checklist stays once everything is ready")

	// OBS gone missing: Browse… opens Settings, where the OBS Executable is set.
	h.probe = {false, true, true, true}
	locate := int(app.Setup_Action.Locate_Obs)
	if !testing.expect(t, harness.wait_drawn(h, "setup.action", locate), "no Browse… button") {return}
	if !harness.click_control(h, "setup.action", locate) {return}
	testing.expect(t, app.modal_open(a), "Browse… did not open Settings")
}

@(private = "file")
action_drawn :: proc(h: ^harness.Rig, action: app.Setup_Action) -> bool {
	_, drawn := harness.control(h, "setup.action", int(action))
	return drawn
}

@(private = "file")
any_action_drawn :: proc(h: ^harness.Rig) -> bool {
	for action in app.Setup_Action {
		if action_drawn(h, action) {return true}
	}
	return false
}

// Compare the opaque interior, excluding the rounded corners and their changing backdrop. The pointer
// rests elsewhere for each sample so a hover glow cannot stand in for a changed check.
@(private = "file")
profile_pixels :: proc(h: ^harness.Rig, row: app.Rect) -> u64 {
	bgra, ok := harness.frame_pixels(h)
	if !ok {return 0}
	box := ui.checkbox_rect(row.x, row.y, row.height, h.app.scale)
	hash := u64(14695981039346656037)
	for y in int(box.y + box.height / 4) ..< int(box.y + box.height * 3 / 4) {
		for x in int(box.x + box.width / 4) ..< int(box.x + box.width * 3 / 4) {
			i := (y * int(h.app.width) + x) * 4
			for channel in 0 ..< 3 {
				hash = (hash ~ u64(bgra[i + channel])) * 1099511628211
			}
		}
	}
	return hash
}
