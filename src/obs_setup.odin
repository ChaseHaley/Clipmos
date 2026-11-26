package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:thread"
import "clipmos:config"
import "clipmos:obs"
import "clipmos:recorder"
import "cosmos:host"

/*
The one-click OBS setup (Settings' Set Up OBS button, and the setup checklist): it turns on OBS's WebSocket
server and, when asked, creates the dedicated Clipmos profile at a recording quality and its scene
collection, then saves the WebSocket port and password into Clipmos's settings. It writes OBS's files only
while OBS is closed. The work runs on a short thread of its own, since it scans the processes and asks DXGI
and Windows about the graphics adapter and the monitor, and its one result comes back through `results`.
`root` and `buffer_dir` are owned and only read by the thread while it runs.
*/
Obs_Setup :: struct {
	thread:       ^thread.Thread,
	root:         string,
	buffer_dir:   string,
	with_profile: bool,
	quality:      obs.Recording_Quality,
	results:      host.Inbox(Obs_Setup_Result),
	// Whether `results` was initialised (on the first run).
	inbox_ready:  bool,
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

// config.Config.obs_recording_quality's name for each recording quality.
RECORDING_QUALITY_NAMES := [obs.Recording_Quality]string {
	.High     = config.QUALITY_HIGH,
	.Balanced = config.QUALITY_BALANCED,
	.Compact  = config.QUALITY_COMPACT,
}

// The recording quality a config.Config.obs_recording_quality name stands for; High for any other name.
recording_quality_from_name :: proc(name: string) -> obs.Recording_Quality {
	for quality_name, quality in RECORDING_QUALITY_NAMES {
		if name == quality_name {return quality}
	}
	return .High
}

/*
Starts the one-click OBS setup unless a run is still going: it enables OBS's WebSocket server and, with
`with_profile`, sets up the Clipmos profile at `quality` and its scene collection for the configured buffer
folder. The result is toasted, and the WebSocket port and password (and, after a profile setup, launching
OBS with the Clipmos profile and its quality) are saved into the settings, when it comes back.
*/
obs_setup_run :: proc(a: ^App, with_profile: bool, quality: obs.Recording_Quality) {
	setup := &a.obs_setup
	if setup.thread != nil {return}
	root, found := obs.config_root()
	if !found {
		notify(a, .Error, "Could not find OBS's settings folder: APPDATA is not set")
		return
	}
	if !setup.inbox_ready {
		host.inbox_init(&setup.results, a.services.waker)
		setup.inbox_ready = true
	}
	delete(setup.root)
	delete(setup.buffer_dir)
	setup.root = root
	setup.buffer_dir = strings.clone(a.config.buffer_dir)
	setup.with_profile = with_profile
	setup.quality = quality
	setup.thread = thread.create(obs_setup_thread)
	if setup.thread == nil {
		notify(a, .Error, "Could not start the OBS setup")
		return
	}
	setup.thread.data = setup
	setup.thread.init_context = context
	thread.start(setup.thread)
}

// Whether a setup run is still going, so a second click can be shown as unavailable.
obs_setup_running :: proc(a: ^App) -> bool {
	return a.obs_setup.thread != nil
}

// Applies and toasts a finished setup run, and joins its thread, which has finished once it posted.
obs_setup_poll :: proc(a: ^App) {
	setup := &a.obs_setup
	if !setup.inbox_ready || !host.inbox_pending(&setup.results) {return}
	results := make([dynamic]Obs_Setup_Result, context.temp_allocator)
	_ = host.inbox_take(&setup.results, &results)
	for &result in results {
		saved := !result.connect || obs_setup_save(a, result)
		if saved {notify(a, result.ok ? Notice_Kind.Success : Notice_Kind.Error, result.message)}
		obs_setup_result_destroy(&result)
	}
	if setup.thread != nil {
		thread.join(setup.thread)
		thread.destroy(setup.thread)
		setup.thread = nil
	}
	a.dirty = true
}

// Waits for a setup run still going and frees what the setup owns, including an untaken result.
obs_setup_destroy :: proc(a: ^App) {
	setup := &a.obs_setup
	if setup.thread != nil {
		thread.join(setup.thread)
		thread.destroy(setup.thread)
	}
	if setup.inbox_ready {host.inbox_destroy(&setup.results, obs_setup_result_destroy)}
	delete(setup.root)
	delete(setup.buffer_dir)
	setup^ = {}
}

/*
Saves the WebSocket port and password a setup run found, and after a profile setup that OBS is launched
with the Clipmos profile and the quality it was set up with, into the settings; the recorder gets the new
settings, and an open settings panel's draft shows them all. False after a failed save, which is toasted
here.
*/
@(private = "file")
obs_setup_save :: proc(a: ^App, result: Obs_Setup_Result) -> bool {
	c := config.config_clone(a.config, context.temp_allocator)
	c.obs_port = result.port
	c.obs_password = result.password
	if result.profile {
		c.use_clipmos_obs_profile = true
		c.obs_recording_quality = RECORDING_QUALITY_NAMES[result.quality]
	}
	if message, ok := config.config_save(c, a.paths); !ok {
		notify(a, .Error, fmt.tprintf("OBS is set up, but saving its settings failed: %s", message))
		return false
	}
	config.config_destroy(&a.config)
	a.config = config.config_clone(c)
	if a.recorder_running {
		recorder.service_post(&a.recorder_service, recorder.Cmd_Config{config = a.config})
	}
	if a.settings.open {
		field_set(&a.settings.obs_port, fmt.tprintf("%d", result.port))
		field_set(&a.settings.obs_password, result.password)
		if result.profile {
			a.settings.obs_profile = true
			a.settings.obs_quality = result.quality
		}
	}
	return true
}

@(private = "file")
obs_setup_result_destroy :: proc(result: ^Obs_Setup_Result) {
	delete(result.message)
	delete(result.password)
}

// The setup thread: enables the WebSocket server, then sets up the profile when asked or when OBS never ran
// (so a new user's first OBS start is already set up for Clipmos, wizard and all), and posts what happened.
// Its strings are allocated with the starting thread's allocator.
@(private = "file")
obs_setup_thread :: proc(t: ^thread.Thread) {
	setup := (^Obs_Setup)(t.data)
	// The thread gets its own scratch arena so it never shares the UI thread's temp allocator.
	temp: runtime.Default_Temp_Allocator
	runtime.default_temp_allocator_init(&temp, 64 * runtime.Kilobyte, runtime.heap_allocator())
	defer runtime.default_temp_allocator_destroy(&temp)
	context.temp_allocator = runtime.default_temp_allocator(&temp)

	result: Obs_Setup_Result
	with_profile := setup.with_profile || !obs.has_run(setup.root)
	port, password, outcome, message := obs.enable_websocket(setup.root)
	switch outcome {
	case .Obs_Running:
		result.message = strings.clone("Close OBS, then click Set Up OBS again.")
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
				result.message = strings.clone("Close OBS, then click Set Up OBS again.")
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
	if host.inbox_push(&setup.results, result) != nil {obs_setup_result_destroy(&result)}
}
