package main

import "core:fmt"
import "core:strings"
import "clipmos:config"
import "clipmos:obs"

/*
The one-click OBS setup (Settings' Set Up OBS button, and the setup checklist): it turns on OBS's WebSocket
server and, when asked, creates the dedicated Clipmos profile at a recording quality and its scene
collection, then saves the WebSocket port and password into Clipmos's settings. It writes OBS's files only
while OBS is closed. Each run is a task of its own, since it scans the processes and asks DXGI and Windows
about the graphics adapter and the monitor.
*/
Obs_Setup :: Task(Obs_Setup_Request, Obs_Setup_Result)

// One setup run: OBS's settings folder `root` and the buffer folder, both owned.
Obs_Setup_Request :: struct {
	root:         string,
	buffer_dir:   string,
	with_profile: bool,
	quality:      obs.Recording_Quality,
}

// What a setup run did. `message` is the toast text and `password` the WebSocket password, both owned;
// `connect` tells that `port` and `password` hold OBS's WebSocket settings, and `profile` that the
// Clipmos profile and scene collection are in place, recording at `quality`.
Obs_Setup_Result :: struct {
	message:  string,
	ok:       bool,
	connect:  bool,
	port:     int,
	password: string,
	profile:  bool,
	quality:  obs.Recording_Quality,
}

/*
Starts the one-click OBS setup unless a run is still going: it enables OBS's WebSocket server and, with
`with_profile`, sets up the Clipmos profile at `quality` and its scene collection for the configured buffer
folder. The result is toasted, and the WebSocket port and password (and, after a profile setup, launching
OBS with the Clipmos profile and its quality) are saved into the settings, when it comes back.
*/
obs_setup_run :: proc(a: ^App, with_profile: bool, quality: obs.Recording_Quality) {
	if task_running(&a.obs_setup) {return}
	root, found := obs.config_root()
	if !found {
		notify(a, .Error, "Could not find OBS's settings folder: APPDATA is not set")
		return
	}
	request := Obs_Setup_Request {
		root         = root,
		buffer_dir   = strings.clone(a.config.buffer_dir),
		with_profile = with_profile,
		quality      = quality,
	}
	started := task_start(
		&a.obs_setup,
		request,
		obs_setup_work,
		obs_setup_request_destroy,
		obs_setup_result_destroy,
		a.services.waker,
	)
	if !started {notify(a, .Error, "Could not start the OBS setup")}
}

// Whether a setup run is still going, so a second click can be shown as unavailable.
obs_setup_running :: proc(a: ^App) -> bool {
	return task_running(&a.obs_setup)
}

// Applies and toasts a finished setup run.
obs_setup_poll :: proc(a: ^App) {
	result, done := task_poll(&a.obs_setup)
	if !done {return}
	saved := !result.connect || obs_setup_save(a, result)
	if saved {notify(a, result.ok ? Toast_Kind.Success : Toast_Kind.Error, result.message)}
	obs_setup_result_destroy(&result)
	a.dirty = true
}

// Waits for a setup run still going and frees it, an untaken result included.
obs_setup_destroy :: proc(a: ^App) {
	task_destroy(&a.obs_setup)
}

/*
Saves the WebSocket port and password a setup run found, and after a profile setup that OBS is launched
with the Clipmos profile and the quality it was set up with, into the settings. False after a failed save,
which is toasted here.
*/
@(private = "file")
obs_setup_save :: proc(a: ^App, result: Obs_Setup_Result) -> bool {
	c := config.config_clone(a.config, context.temp_allocator)
	c.obs_port = result.port
	c.obs_password = result.password
	if result.profile {
		c.use_clipmos_obs_profile = true
		c.obs_recording_quality = result.quality
	}
	if message, ok := services_apply_config(a, c); !ok {
		notify(a, .Error, fmt.tprintf("OBS is set up, but saving its settings failed: %s", message))
		return false
	}
	return true
}

@(private = "file")
obs_setup_request_destroy :: proc(request: ^Obs_Setup_Request) {
	delete(request.root)
	delete(request.buffer_dir)
}

@(private = "file")
obs_setup_result_destroy :: proc(result: ^Obs_Setup_Result) {
	delete(result.message)
	delete(result.password)
}

// The setup run, on its thread: enables the WebSocket server, then sets up the profile when asked or when OBS
// never ran (so a new user's first OBS start is already set up for Clipmos, wizard and all).
@(private = "file")
obs_setup_work :: proc(setup: ^Obs_Setup_Request) -> Obs_Setup_Result {
	result: Obs_Setup_Result
	with_profile := setup.with_profile || !obs.has_run(setup.root)
	port, password, outcome, message := obs.enable_websocket(setup.root)
	switch outcome {
	case .Obs_Running, .Failed:
		result.message = strings.clone(message)
	case .Changed, .Unchanged:
		result.connect = true
		result.port = port
		result.password = password
		result.ok = true
		result.message = strings.clone("OBS WebSocket is enabled")
		if with_profile {
			settings := obs.detect_profile_settings(setup.buffer_dir, setup.quality)
			defer obs.profile_settings_destroy(&settings)
			profile_outcome, profile_message := obs.setup_clipmos_profile(setup.root, settings)
			delete(result.message)
			switch profile_outcome {
			case .Obs_Running, .Failed:
				result.ok = false
				result.message = strings.clone(profile_message)
			case .Changed, .Unchanged:
				result.profile = true
				result.quality = setup.quality
				result.message = strings.clone("OBS is set up with the Clipmos profile and scene")
			}
		}
	}
	return result
}
