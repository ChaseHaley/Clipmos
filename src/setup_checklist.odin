package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "clipmos:obs"
import "clipmos:process"
import "cosmos:platform"
import "cosmos:ui"

/*
The setup checklist the Buffer view's empty viewer shows in place of the "Armed & waiting" card while
something Clipmos needs to record is not ready: OBS installed, OBS's WebSocket reachable, a capture source
in OBS's scene, FFmpeg, and the CS2 GSI cfg while cs2.exe is watched. Each row has a status dot and, where
Clipmos can fix it, the action that does; once no row needs anything the card collapses back on its own.
setup_checks_evaluate is pure; the checks that read the disk are cached in Setup_Checklist.
*/

// How often the checks that read the disk run again while the empty viewer shows, in ms.
SETUP_PROBE_EVERY_MS :: 1000

// OBS's download page, which Download opens in the default browser.
SETUP_OBS_DOWNLOAD_URL :: "https://obsproject.com/download"

// The checklist's rows, top to bottom.
Setup_Check :: enum {
	Obs_Installed,
	Obs_Connection,
	Obs_Capture,
	Ffmpeg,
	Cs2_Gsi,
}

// A row's state. Needed and Failed keep the checklist up: Needed has a fix in Clipmos or OBS, Failed means
// the last try failed or Clipmos itself is missing a part. Pending is being checked or fixed, and a Hidden
// row does not apply.
Setup_State :: enum {
	Ok,
	Needed,
	Failed,
	Pending,
	Hidden,
}

// What Clipmos knows of the CS2 GSI cfg from its installer's last run.
Setup_Gsi :: enum {
	// No run finished yet.
	Unknown,
	Running,
	// No CS2 cfg folder was found, so CS2 is taken as not installed.
	No_Cs2,
	Installed,
	Failed,
}

// Everything setup_checks_evaluate decides from, gathered from the app by setup_inputs.
Setup_Inputs :: struct {
	// The configured OBS executable exists.
	obs_installed:   bool,
	// OBS has run with its settings folder (obs.has_run), so it has a profile and scenes of the user's.
	obs_has_run:     bool,
	// OBS's WebSocket settings file has the server on, on the configured port with the configured password.
	websocket_ready: bool,
	// From the recorder's snapshot: an OBS process runs, Clipmos is connected to it, the last connect or
	// request failed, and whether OBS's program scene has a video source.
	obs_running:     bool,
	obs_connected:   bool,
	obs_error:       bool,
	scene_check:     obs.Scene_Check,
	// The one-click OBS setup is running.
	setup_running:   bool,
	// Both ffmpeg and ffprobe resolve to a program.
	ffmpeg_found:    bool,
	cs2_watched:     bool,
	gsi:             Setup_Gsi,
}

// What a row's button does.
Setup_Action :: enum {
	None,
	Download_Obs,
	Locate_Obs,
	Set_Up_Obs,
	Connect_Obs,
	Install_Gsi,
}

/*
The checklist's state in App: the disk checks as of `probe_at` (the next time they may run), whether the
last empty viewer showed the checklist, and where it laid each action's button (empty when not shown).
`own_profile` is the card's choice, for an OBS that has run, to keep recording with the user's own OBS
profile; unticked (false), the recommended default, Set Up OBS makes the separate Clipmos profile.
*/
Setup_Checklist :: struct {
	obs_installed:   bool,
	obs_has_run:     bool,
	websocket_ready: bool,
	ffmpeg_found:    bool,
	probe_at:        i64,
	shown:           bool,
	buttons:         [Setup_Action]Rect,
	own_profile:     bool,
}

// A row's text and buttons, and whether it offers the separate Clipmos profile under its detail. The
// strings are static or allocated with the temp allocator.
Setup_Row :: struct {
	title:          string,
	detail:         string,
	actions:        [2]Setup_Action,
	profile_choice: bool,
}

// The profile choice's label, shown ticked for the separate Clipmos profile, and its line's height in DIPs.
@(private = "file")
SETUP_PROFILE_LABEL :: "Record in a separate Clipmos OBS profile"
@(private = "file")
SETUP_CHOICE_H :: 24

@(private = "file")
SETUP_TITLES := [Setup_Check]string {
	.Obs_Installed  = "OBS Studio",
	.Obs_Connection = "OBS WebSocket",
	.Obs_Capture    = "Capture source",
	.Ffmpeg         = "FFmpeg",
	.Cs2_Gsi        = "CS2 events",
}

@(private = "file")
SETUP_LABELS := [Setup_Action]string {
	.None         = "",
	.Download_Obs = "Download",
	.Locate_Obs   = "Browse…",
	.Set_Up_Obs   = "Set Up OBS",
	.Connect_Obs  = "Connect OBS",
	.Install_Gsi  = "Install",
}

// The card's layout, in DIPs.
@(private = "file")
SETUP_CARD_WIDTH :: 480
@(private = "file")
SETUP_MARGIN :: 16
@(private = "file")
SETUP_PAD :: 16
@(private = "file")
SETUP_HEADING_H :: 24
@(private = "file")
SETUP_GAP :: 8
@(private = "file")
SETUP_ROW_PAD :: 6
@(private = "file")
SETUP_TITLE_H :: 20
@(private = "file")
SETUP_DETAIL_H :: 16
@(private = "file")
SETUP_BUTTON_H :: 26
@(private = "file")
SETUP_DOT :: 8
@(private = "file")
SETUP_DOT_GAP :: 10

/*
The state of every row for `inputs`. OBS's connection is fine when connected, or when its WebSocket is set
up as Clipmos connects to it (the recorder connects once a watched game starts); a failed connect to a
running OBS is Failed. The capture source applies only while connected, and the CS2 GSI cfg only while
cs2.exe is watched and CS2 was found. A missing FFmpeg is Failed, since only reinstalling Clipmos brings
it back.
*/
setup_checks_evaluate :: proc(inputs: Setup_Inputs) -> (states: [Setup_Check]Setup_State) {
	states[.Obs_Installed] = .Ok
	if !inputs.obs_installed {states[.Obs_Installed] = .Needed}

	switch {
	case inputs.obs_connected:
		states[.Obs_Connection] = .Ok
	case inputs.setup_running:
		states[.Obs_Connection] = .Pending
	case !inputs.obs_installed:
		states[.Obs_Connection] = .Needed
	case inputs.obs_running && inputs.obs_error:
		states[.Obs_Connection] = .Failed
	case inputs.websocket_ready:
		states[.Obs_Connection] = .Ok
	case:
		states[.Obs_Connection] = .Needed
	}

	states[.Obs_Capture] = .Hidden
	if inputs.obs_connected {
		switch inputs.scene_check {
		case .Unknown:
			states[.Obs_Capture] = .Pending
		case .Ok:
			states[.Obs_Capture] = .Ok
		case .Empty:
			states[.Obs_Capture] = .Needed
		}
	}

	states[.Ffmpeg] = .Ok
	if !inputs.ffmpeg_found {states[.Ffmpeg] = .Failed}

	states[.Cs2_Gsi] = .Hidden
	if inputs.cs2_watched {
		switch inputs.gsi {
		case .Unknown:
			states[.Cs2_Gsi] = .Needed
		case .Running:
			states[.Cs2_Gsi] = .Pending
		case .No_Cs2:
			states[.Cs2_Gsi] = .Hidden
		case .Installed:
			states[.Cs2_Gsi] = .Ok
		case .Failed:
			states[.Cs2_Gsi] = .Failed
		}
	}
	return
}

// Whether no row needs anything, so the empty viewer shows the "Armed & waiting" card.
setup_all_ready :: proc(states: [Setup_Check]Setup_State) -> bool {
	for state in states {
		if state == .Needed || state == .Failed {return false}
	}
	return true
}

/*
The title, detail and buttons of `check` in `state`; an Ok row has no detail and no buttons. `scene_name`
names OBS's program scene in the capture warning. Set Up OBS offers the separate Clipmos profile only for
an OBS that has run, since setting up a new OBS always makes it. The detail may be allocated with the temp
allocator.
*/
setup_row :: proc(
	check: Setup_Check,
	state: Setup_State,
	inputs: Setup_Inputs,
	scene_name: string,
) -> Setup_Row {
	row := Setup_Row {
		title = SETUP_TITLES[check],
	}
	if state == .Ok || state == .Hidden {return row}
	switch check {
	case .Obs_Installed:
		row.detail = "Not found. Download it, or browse to obs64.exe in Settings."
		row.actions = {.Download_Obs, .Locate_Obs}
	case .Obs_Connection:
		switch {
		case state == .Pending:
			row.detail = "Setting up OBS…"
			row.actions[0] = .Set_Up_Obs
		case state == .Failed:
			row.detail = "Close OBS and click Set Up OBS to enable its WebSocket."
			row.actions[0] = .Connect_Obs
		case !inputs.obs_installed:
			row.detail = "Install OBS Studio first."
		case inputs.obs_running:
			row.detail = "OBS is running but not connected."
			row.actions[0] = .Connect_Obs
		case:
			row.detail = "Turn on OBS's WebSocket so Clipmos can record."
			row.actions[0] = .Set_Up_Obs
			row.profile_choice = inputs.obs_has_run
		}
	case .Obs_Capture:
		if state == .Pending {
			row.detail = "Checking OBS's scene…"
		} else {
			row.detail = fmt.tprintf(
				"OBS scene '%s' has no capture source. Add a Display Capture in OBS.",
				scene_name,
			)
		}
	case .Ffmpeg:
		row.detail = "FFmpeg not found; reinstall Clipmos."
	case .Cs2_Gsi:
		row.actions[0] = .Install_Gsi
		switch state {
		case .Pending:
			row.detail = "Installing the CS2 config…"
		case .Failed:
			row.detail = "Installing failed. Check that CS2 is installed, then try again."
		case .Ok, .Needed, .Hidden:
			row.detail = "Not installed yet."
		}
	}
	return row
}

/*
Draws the checklist card centred in the viewer's `box` while a row needs something, and reports whether it
did (true also when the box is too small to show it); false when every row is ready, so the caller draws
the "Armed & waiting" card. The disk checks run again at most once a second. Details go first when the box
is too short for every row's.
*/
setup_checklist_draw :: proc(a: ^App, box: Rect) -> bool {
	s := &a.setup
	s.buttons = {}
	setup_probe(a)
	inputs := setup_inputs(a)
	states := setup_checks_evaluate(inputs)
	s.shown = !setup_all_ready(states)
	if !s.shown {return false}

	scene_name := a.snapshot.scene_name if a.has_snapshot else ""
	rows: [Setup_Check]Setup_Row
	for state, check in states {rows[check] = setup_row(check, state, inputs, scene_name)}
	pad := dp(a, SETUP_PAD)
	card_w := min(dp(a, SETUP_CARD_WIDTH), box.width - 2 * dp(a, SETUP_MARGIN))
	if card_w <= 2 * pad {return true}
	details := true
	height := setup_card_height(a, states, rows, details)
	if height > box.height - 2 * dp(a, SETUP_MARGIN) {
		details = false
		height = setup_card_height(a, states, rows, details)
	}
	if height > box.height {return true}

	pal := palette(a)
	card := Rect {
		math.round(box.x + (box.width - card_w) / 2),
		math.round(box.y + (box.height - height) / 2),
		card_w,
		height,
	}
	fill(a, card, pal.surface_raised, ui.RADIUS_OVERLAY * a.scale)
	stroke(a, card, pal.border, ui.RADIUS_OVERLAY * a.scale, 1)
	inner := rect_inset(card, pad, pad)
	heading := cut_top(&inner, dp(a, SETUP_HEADING_H))
	text(a, heading, "Finish setting up Clipmos", .Title, pal.text)
	_ = cut_top(&inner, dp(a, SETUP_GAP))
	for state, check in states {
		if state == .Hidden {continue}
		row := rows[check]
		show_detail := details && row.detail != ""
		r := cut_top(&inner, setup_row_height(a, show_detail, row.profile_choice))
		setup_row_draw(a, rect_inset(r, 0, dp(a, SETUP_ROW_PAD)), state, row, show_detail)
	}
	return true
}

// The checklist's inputs: the cached disk checks, the recorder's latest snapshot, the OBS setup, the
// watched games and the CS2 GSI installer.
setup_inputs :: proc(a: ^App) -> Setup_Inputs {
	s := &a.setup
	inputs := Setup_Inputs {
		obs_installed   = s.obs_installed,
		obs_has_run     = s.obs_has_run,
		websocket_ready = s.websocket_ready,
		ffmpeg_found    = s.ffmpeg_found,
		setup_running   = obs_setup_running(a),
	}
	if a.has_snapshot {
		inputs.obs_running = a.snapshot.obs_process_running
		inputs.obs_connected = a.snapshot.obs.connected
		inputs.obs_error = a.snapshot.obs.last_error != ""
		inputs.scene_check = a.snapshot.scene_check
	}
	for game in a.config.watched_games {
		if strings.equal_fold(strings.trim_space(game), "cs2.exe") {
			inputs.cs2_watched = true
			break
		}
	}
	install := &a.services.install
	switch {
	case install.thread != nil:
		inputs.gsi = .Running
	case !install.checked:
		inputs.gsi = .Unknown
	case:
		switch install.outcome {
		case .No_Cs2:
			inputs.gsi = .No_Cs2
		case .Up_To_Date, .Installed:
			inputs.gsi = .Installed
		case .Failed:
			inputs.gsi = .Failed
		}
	}
	return inputs
}

/*
Runs the checks that read the disk again once `probe_at` has passed: the configured OBS executable, whether
OBS has run, OBS's WebSocket settings file, and ffmpeg and ffprobe as process.tool_path resolves them.
Without services (headless tests) nothing is read, and the cached values are whatever the test set.
*/
@(private = "file")
setup_probe :: proc(a: ^App) {
	s := &a.setup
	if !a.options.services || a.now_ms < s.probe_at {return}
	s.probe_at = a.now_ms + SETUP_PROBE_EVERY_MS
	s.obs_installed = os.is_file(a.config.obs_exe_path)
	root, found := obs.config_root(context.temp_allocator)
	s.obs_has_run = found && obs.has_run(root)
	s.websocket_ready = setup_websocket_ready(a)
	_, ffmpeg := process.find_on_path(process.tool_path(.Ffmpeg), context.temp_allocator)
	_, ffprobe := process.find_on_path(process.tool_path(.Ffprobe), context.temp_allocator)
	s.ffmpeg_found = ffmpeg && ffprobe
}

// Whether OBS's WebSocket settings file, which is only read, has the server on, on the configured port
// (4455 when the file names none) and with the configured password when authentication is on.
@(private = "file")
setup_websocket_ready :: proc(a: ^App) -> bool {
	path, found := obs.websocket_config_path(context.temp_allocator)
	if !found {return false}
	ws, read := obs.read_websocket_config(path, context.temp_allocator)
	if !read || !ws.server_enabled {return false}
	port := ws.port if ws.port != 0 else obs.DEFAULT_WEBSOCKET_PORT
	if port != a.config.obs_port {return false}
	return !ws.auth_required || ws.password == a.config.obs_password
}

// The card's height for the rows that show, with or without their details.
@(private = "file")
setup_card_height :: proc(
	a: ^App,
	states: [Setup_Check]Setup_State,
	rows: [Setup_Check]Setup_Row,
	details: bool,
) -> f32 {
	height := 2 * dp(a, SETUP_PAD) + dp(a, SETUP_HEADING_H) + dp(a, SETUP_GAP)
	for state, check in states {
		if state == .Hidden {continue}
		height += setup_row_height(a, details && rows[check].detail != "", rows[check].profile_choice)
	}
	return height
}

// A row's height: its title, then its detail and its profile choice when shown.
@(private = "file")
setup_row_height :: proc(a: ^App, detail, choice: bool) -> f32 {
	height := 2 * dp(a, SETUP_ROW_PAD) + dp(a, SETUP_TITLE_H)
	if detail {height += dp(a, SETUP_DETAIL_H)}
	if choice {height += dp(a, SETUP_CHOICE_H)}
	return height
}

// One row in `r`: the status dot, the title over the one-line detail and the profile choice, and the buttons
// on the right, which a Pending row shows unavailable.
@(private = "file")
setup_row_draw :: proc(a: ^App, r: Rect, state: Setup_State, row: Setup_Row, show_detail: bool) {
	pal := palette(a)
	content := r
	#reverse for action in row.actions {
		if action == .None {continue}
		label := SETUP_LABELS[action]
		slot := cut_right(&content, button_width(a, label))
		_ = cut_right(&content, dp(a, SETUP_GAP))
		h := dp(a, SETUP_BUTTON_H)
		face := Rect{slot.x, math.round(slot.y + (slot.height - h) / 2), slot.width, h}
		a.setup.buttons[action] = face
		if button(a, id_of("setup.action", int(action)), face, label, enabled = state != .Pending) {
			setup_action_run(a, action)
		}
	}
	title_h := dp(a, SETUP_TITLE_H)
	size := dp(a, SETUP_DOT)
	mark := Rect{content.x, math.round(content.y + (title_h - size) / 2), size, size}
	fill(a, mark, setup_state_color(pal, state), ui.pill_radius(mark))
	_ = cut_left(&content, size + dp(a, SETUP_DOT_GAP))
	text(a, cut_top(&content, title_h), row.title, .Body, pal.text)
	if show_detail {text(a, cut_top(&content, dp(a, SETUP_DETAIL_H)), row.detail, .Small, pal.muted)}
	if row.profile_choice {
		separate := !a.setup.own_profile
		choice := cut_top(&content, dp(a, SETUP_CHOICE_H))
		if checkbox(a, id_of("setup.profile_choice"), choice, SETUP_PROFILE_LABEL, &separate) {
			a.setup.own_profile = !separate
			a.dirty = true
		}
	}
}

@(private = "file")
setup_state_color :: proc(pal: ^Palette, state: Setup_State) -> [4]f32 {
	switch state {
	case .Ok:
		return pal.success
	case .Needed:
		return pal.warning
	case .Failed:
		return pal.danger
	case .Pending, .Hidden:
	}
	return pal.faint
}

// What a row's button does: opens OBS's download page or Settings (for the OBS Executable), runs the
// one-click OBS setup, asks the recorder to connect, or installs the CS2 GSI cfg.
@(private = "file")
setup_action_run :: proc(a: ^App, action: Setup_Action) {
	switch action {
	case .None:
	case .Download_Obs:
		if !platform.open_url(SETUP_OBS_DOWNLOAD_URL) {
			notify(a, .Error, "Could not open the OBS download page")
		}
	case .Locate_Obs:
		settings_open(a)
	case .Set_Up_Obs:
		// A new OBS gets the Clipmos profile whatever the choice (obs_setup_run), and its row offers none.
		quality := recording_quality_from_name(a.config.obs_recording_quality)
		obs_setup_run(a, !a.setup.own_profile, quality)
	case .Connect_Obs:
		// The button shows only while OBS is not connected, so the toggle connects.
		services_connect_toggle(a)
	case .Install_Gsi:
		services_install_gsi(a)
	}
}
