#+build windows
package setup_checklist_headless_test

import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import "clipmos:config"
import "cosmos:input"
import "cosmos:platform"
import app "../../src"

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
	root, temp_error := os.make_directory_temp("", "clipmos-setup-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(root)
	defer {_ = os.remove_all(root)}
	// The app runs on a thread of its own, as in tests/app_headless (render setup may raise C++ exceptions).
	worker := thread.create_and_start_with_poly_data2(t, root, run, context)
	thread.join(worker)
	thread.destroy(worker)
}

@(private = "file")
run :: proc(t: ^testing.T, root: string) {
	data, _ := os.join_path({root, "data"}, context.temp_allocator)
	videos, _ := os.join_path({root, "videos"}, context.temp_allocator)
	a := new(app.App)
	defer free(a)
	options := app.App_Options {
		paths    = config.paths_at(data, videos),
		services = false,
		silent   = true,
		app_id   = app.TEST_APP_ID,
	}
	started := app.app_init(a, .Warp, options)
	defer app.app_destroy(a)
	if !testing.expect(t, started, "Clipmos did not start") {return}
	platform.opened_clear()
	defer platform.opened_clear()
	a.setup.probe = proc(_: ^app.App) -> app.Setup_Probe {return {}}
	// The smallest window: every button of the fresh machine's checklist stays inside the viewer.
	min_w, min_h := i32(f32(app.WINDOW_MIN_WIDTH) * a.scale), i32(f32(app.WINDOW_MIN_HEIGHT) * a.scale)
	app.app_event(a, platform.Resize_Event{window = a.window, width = min_w, height = min_h})
	pump(a, 3)
	if !testing.expect(t, a.setup.shown, "a fresh machine shows no checklist") {return}
	box := app.viewer_box(a)
	for r, action in a.setup.buttons {
		if r.width == 0 {continue}
		inside :=
			r.x >= box.x &&
			r.y >= box.y &&
			r.x + r.width <= box.x + box.width &&
			r.y + r.height <= box.y + box.height
		testing.expectf(t, inside, "%v's button %v lies outside the viewer %v", action, r, box)
	}
	for action in ([?]app.Setup_Action{.Download_Obs, .Locate_Obs, .Install_Gsi}) {
		testing.expectf(t, a.setup.buttons[action].width > 0, "no %v button", action)
	}

	click(a, a.setup.buttons[.Download_Obs])
	urls := platform.opened_urls()
	testing.expect(t, len(urls) == 1 && urls[0] == app.SETUP_OBS_DOWNLOAD_URL, "Download opened no page")

	// OBS installed and used before: Set Up OBS with the separate Clipmos profile ticked, inside the viewer.
	next_probe(a, proc(_: ^app.App) -> app.Setup_Probe {return {obs_installed = true, obs_has_run = true}})
	pump(a, 2)
	choice, drawn := region(a, "setup.profile_choice")
	if !testing.expect(t, drawn, "no profile choice") {return}
	testing.expect(t, a.setup.buttons[.Set_Up_Obs].width > 0, "no Set Up OBS button")
	inside := choice.y >= box.y && choice.y + choice.height <= box.y + box.height
	testing.expectf(t, inside, "the profile choice %v lies outside the viewer %v", choice, box)
	testing.expect(t, !a.setup.own_profile, "the separate profile is not the default")
	click(a, choice)
	testing.expect(t, a.setup.own_profile, "unticking kept the separate profile")

	// Everything ready, and CS2 no longer watched, so its cfg does not apply: the "Armed & waiting" card.
	next_probe(a, proc(_: ^app.App) -> app.Setup_Probe {return {true, true, true, true}})
	c := config.config_clone(a.config, context.temp_allocator)
	c.watched_games = make([dynamic]string, context.temp_allocator)
	append(&c.watched_games, "valorant.exe")
	_, applied := app.services_apply_config(a, c)
	if !testing.expect(t, applied, "the settings were not applied") {return}
	pump(a, 2)
	testing.expect(t, !a.setup.shown, "the checklist stays once everything is ready")

	// OBS gone missing: Browse… opens Settings, where the OBS Executable is set.
	next_probe(a, proc(_: ^app.App) -> app.Setup_Probe {return {false, true, true, true}})
	pump(a, 2)
	if !testing.expect(t, a.setup.buttons[.Locate_Obs].width > 0, "no Browse… button") {return}
	click(a, a.setup.buttons[.Locate_Obs])
	testing.expect(t, a.settings.open, "Browse… did not open Settings")
}

// Answers the disk checks with `probe` from now on, and moves the app's clock to their next run.
@(private = "file")
next_probe :: proc(a: ^app.App, probe: proc(a: ^app.App) -> app.Setup_Probe) {
	a.setup.probe = probe
	if !a.clock.stepped {a.clock = {stepped = true, now = time.tick_now(), wall = time.now()}}
	step := app.SETUP_PROBE_EVERY_MS * time.Millisecond
	a.clock.now = time.tick_add(a.clock.now, step)
	a.clock.wall = time.time_add(a.clock.wall, step)
}

// Gives the app `frames` turns of its loop, a frame each.
@(private = "file")
pump :: proc(a: ^app.App, frames: int) {
	for _ in 0 ..< frames {
		a.dirty = true
		app.app_tick(a)
		free_all(context.temp_allocator)
		time.sleep(10 * time.Millisecond)
	}
}

// Where the control `key` was laid out in the last frame.
@(private = "file")
region :: proc(a: ^app.App, key: string) -> (r: app.Rect, found: bool) {
	for g in a.ui.regions {
		if g.id == app.id_of(key) {return g.rect, true}
	}
	return
}

// Moves the pointer to the centre of `r` and clicks there with the left button.
@(private = "file")
click :: proc(a: ^app.App, r: app.Rect) {
	at := [2]f32{r.x + r.width / 2, r.y + r.height / 2}
	app.app_event(a, input.Mouse_Move_Event{window = a.window, x = i32(at.x), y = i32(at.y)})
	pump(a, 1)
	for pressed in ([?]bool{true, false}) {
		e := input.Mouse_Button_Event {
			window  = a.window,
			button  = .Left,
			pressed = pressed,
			x       = i32(at.x),
			y       = i32(at.y),
		}
		app.app_event(a, e)
		pump(a, 1)
	}
}
