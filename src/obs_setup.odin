package main

import "core:fmt"
import "core:strings"
import "clipmos:config"
import "clipmos:obs"

/*
The one-click OBS setup (Settings' Set Up OBS button, and the setup checklist): it turns on OBS's WebSocket
server and, when asked, creates the dedicated Clipmos profile at a recording quality and its scene
collection, then saves the WebSocket port and password into Clipmos's settings. It writes OBS's files only
while OBS is closed. Each run has a worker of its own, since it scans the processes and asks DXGI and
Windows about the graphics adapter and the monitor; the worker goes once its one result is taken.
*/
Obs_Setup :: struct {
	worker: ^Obs_Setup_Worker,
}

Obs_Setup_Worker :: Worker(Obs_Setup_Request, Obs_Setup_Result)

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

// The toast when OBS runs, which rewrites its files when it exits.
@(private = "file")
OBS_SETUP_CLOSE_TEXT :: "Close OBS, then click Set Up OBS again."

/*
Starts the one-click OBS setup unless a run is still going: it enables OBS's WebSocket server and, with
`with_profile`, sets up the Clipmos profile at `quality` and its scene collection for the configured buffer
folder. The result is toasted, and the WebSocket port and password (and, after a profile setup, launching
OBS with the Clipmos profile and its quality) are saved into the settings, when it comes back.
*/
obs_setup_run :: proc(a: ^App, with_profile: bool, quality: obs.Recording_Quality) {
	setup := &a.obs_setup
	if setup.worker != nil {return}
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
	setup.worker = worker_create(
		Obs_Setup_Request,
		Obs_Setup_Result,
		obs_setup_work,
		obs_setup_request_destroy,
		obs_setup_result_destroy,
		.Fifo,
		a.services.waker,
	)
	if setup.worker == nil {
		obs_setup_request_destroy(&request)
		notify(a, .Error, "Could not start the OBS setup")
		return
	}
	worker_submit(setup.worker, request)
}

// Whether a setup run is still going, so a second click can be shown as unavailable.
obs_setup_running :: proc(a: ^App) -> bool {
	return a.obs_setup.worker != nil
}

// Applies and toasts a finished setup run, and lets its worker go.
obs_setup_poll :: proc(a: ^App) {
	setup := &a.obs_setup
	if setup.worker == nil {return}
	results := make([dynamic]Obs_Setup_Result, context.temp_allocator)
	if !worker_take(setup.worker, &results) {return}
	for &result in results {
		saved := !result.connect || obs_setup_save(a, result)
		if saved {notify(a, result.ok ? Notice_Kind.Success : Notice_Kind.Error, result.message)}
		obs_setup_result_destroy(&result)
	}
	worker_destroy(setup.worker)
	setup.worker = nil
	a.dirty = true
}

// Waits for a setup run still going and frees it, an untaken result included.
obs_setup_destroy :: proc(a: ^App) {
	worker_destroy(a.obs_setup.worker)
	a.obs_setup = {}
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

// The setup run, on its worker: enables the WebSocket server, then sets up the profile when asked or when OBS
// never ran (so a new user's first OBS start is already set up for Clipmos, wizard and all), and posts what
// happened.
@(private = "file")
obs_setup_work :: proc(w: ^Obs_Setup_Worker, setup: ^Obs_Setup_Request) {
	result: Obs_Setup_Result
	with_profile := setup.with_profile || !obs.has_run(setup.root)
	port, password, outcome, message := obs.enable_websocket(setup.root)
	switch outcome {
	case .Obs_Running:
		result.message = strings.clone(OBS_SETUP_CLOSE_TEXT)
	case .Failed:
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
			case .Obs_Running:
				result.ok = false
				result.message = strings.clone(OBS_SETUP_CLOSE_TEXT)
			case .Failed:
				result.ok = false
				result.message = strings.clone(profile_message)
			case .Changed, .Unchanged:
				result.profile = true
				result.quality = setup.quality
				result.message = strings.clone("OBS is set up with the Clipmos profile and scene")
			}
		}
	}
	worker_post(w, result)
}
