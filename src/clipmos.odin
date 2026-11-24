// Clipmos clips games and cuts the clips into montages. This file starts the app, runs its loop, lays out
// the window and builds each frame from the views; the views live in their own files. Build it with
// `./build.ps1 build`.
package main

import "core:os"
import "core:strings"
import "core:log"
import "core:time"
import "clipmos:config"
import "clipmos:events"
import "clipmos:montage"
import "clipmos:timeline"
import "cosmos:font"
import "cosmos:glyphs"
import "cosmos:host"
import "cosmos:input"
import "cosmos:platform"
import "cosmos:render"
import "cosmos:theme"
import "cosmos:ui"

// The window's first size, in pixels.
@(private = "file")
WINDOW_WIDTH :: 1600
@(private = "file")
WINDOW_HEIGHT :: 900
// How often the window redraws with nothing else to show, so clocks and the live buffer keep moving.
@(private = "file")
HEARTBEAT :: time.Second
// The monospaced families timecodes prefer, in order.
@(private = "file")
MONO_FAMILIES :: [?]string{"Cascadia Mono", "Consolas", "Courier New"}

// The layout, in DIPs (spec-buffer-ui 2); fullscreen.odin lays its overlay panels out with the same sizes.
@(private = "file")
TOPBAR_HEIGHT :: 38
@(private)
LEFT_RAIL_WIDTH :: 204
@(private)
RIGHT_RAIL_WIDTH :: 276
@(private)
CENTER_PADDING_X :: 10
@(private)
CENTER_PADDING_Y :: 8
@(private = "file")
CENTER_GAP :: 8
@(private)
DOCK_HEIGHT :: 128

main :: proc() {
	context.logger = log.create_console_logger(.Info)
	a: App
	options := App_Options {
		services = true,
	}
	if !main_dev_paths(&options) {return}
	started := app_init(&a, .Auto, options)
	defer app_destroy(&a)
	if !started {return}
	for host.running(a.run) {
		app_wait(&a)
		app_tick(&a)
		free_all(context.temp_allocator)
	}
}

// Reads the development overrides `--data-dir=<dir>` and `--videos-dir=<dir>`, which point Clipmos at
// folders of its own so a test run never touches the user's data. They go together; false, after saying
// why, when only one is given.
@(private = "file")
main_dev_paths :: proc(options: ^App_Options) -> bool {
	data, videos: string
	for arg in os.args[1:] {
		switch {
		case strings.has_prefix(arg, "--data-dir="):
			data = arg[len("--data-dir="):]
		case strings.has_prefix(arg, "--videos-dir="):
			videos = arg[len("--videos-dir="):]
		}
	}
	if data == "" && videos == "" {return true}
	if data == "" || videos == "" {
		log.error("--data-dir and --videos-dir must be given together")
		return false
	}
	options.paths = config.paths_at(data, videos)
	return true
}

// Starts Clipmos: the window, the graphics device, fonts and theme, the user's data, then every area. The app
// takes ownership of `options.paths`; their zero value resolves the real per-user folders. False when Clipmos
// cannot run, as when another instance holds the app or no device can be made; app_destroy still cleans up.
@(require_results)
app_init :: proc(a: ^App, driver: render.Driver, options: App_Options) -> bool {
	a.options = options
	a.paths = options.paths
	a.options.paths = {}
	if a.paths.data_dir == "" {a.paths = config.paths_resolve()}
	if platform.init(&a.desktop, "Clipmos") != .Primary {return false}
	window, window_error := platform.window_create(
		&a.desktop,
		{title = "Clipmos", width = WINDOW_WIDTH, height = WINDOW_HEIGHT, hidden = options.hidden},
	)
	if window_error != .None {return false}
	a.window, a.driver = window, driver
	a.width, a.height, _ = platform.window_client_size(&a.desktop, window)
	a.scale = f32(max(platform.window_dpi(&a.desktop, window), 96)) / 96
	window_min_install(a)
	// Windows runs its own loop while the frame is dragged; the app's tick runs inside it so the window
	// keeps drawing at its new size.
	platform.set_modal_loop_callback(&a.desktop, app_modal_tick, a)
	device_error: render.Error
	a.device, a.device_options, device_error = device_make(driver)
	if device_error != .None {return false}
	native := platform.window_native_handle(&a.desktop, window)
	if host.surface_make(&a.surface, a.device, native, a.width, a.height) != .None {return false}
	fonts_error: font.Error
	a.fonts, fonts_error = font.system_create()
	if fonts_error != .None {return false}
	render.set_text_gamma(a.device, font.text_gamma(a.fonts))
	glyphs.init(&a.cache, a.fonts, a.device)
	if !ui.text_init(&a.text, a.fonts, &a.cache, BODY_DIPS * a.scale) {return false}
	a.mono_family = a.text.family
	for name in MONO_FAMILIES {
		if family, err := font.family_load(a.fonts, name); err == .None {
			a.mono_family = family
			break
		}
	}
	a.theme = ui.theme_from(theme.default(), ui.HOVER_LIFT_DEFAULT, ui.HOVER_GLOSS_DEFAULT)
	a.colors = palette_from(a.theme)
	a.list = render.draw_list_init()
	ui_init(a)

	a.config = config.config_load(a.paths)
	config.ensure_dirs(a.config, a.paths)
	if a.options.services {onboarding_autodetect(a)}
	events.store_load(&a.event_store, a.paths.events_file)
	montage.montage_init(&a.montage)
	montage.montage_load(&a.montage, a.paths.montage_file)
	a.loaded = true
	a.buf.active_round = -1

	overlays_init(a)
	jobs_init(a)
	services_init(a)
	viewer_init(a)
	timeline_init(a)
	rails_init(a)
	topbar_init(a)
	settings_init(a)
	editor_init(a)
	a.started = true
	services_refresh_clips(a)
	a.heartbeat = time.tick_add(host.clock_now(&a.clock), HEARTBEAT)
	a.dirty = true
	return true
}

// Closes the window, stops every area, then frees the data, the graphics and the platform, whatever app_init
// got to. The window goes first because destroying an mpv player that played sound (libmpv's WASAPI output)
// releases one more COM reference on the UI thread than it took, which tears down the apartment OLE opened in
// platform.init: a drop target revoked afterwards fails with RPC_E_WRONG_THREAD (0x8001010e), while one
// revoked before the players go succeeds.
app_destroy :: proc(a: ^App) {
	host.surface_release(&a.surface)
	if a.window != 0 {
		window_min_remove(a)
		if platform.window_destroy(&a.desktop, a.window) != .None {log.error("closing the window failed")}
		a.window = 0
	}
	if a.started {
		services_destroy(a)
		jobs_destroy(a)
		editor_destroy(a)
		settings_destroy(a)
		topbar_destroy(a)
		rails_destroy(a)
		timeline_destroy(a)
		viewer_destroy(a)
		overlays_destroy(a)
		a.started = false
	}
	timeline.track_destroy(&a.track)
	if a.loaded {
		montage.montage_destroy(&a.montage)
		events.store_destroy(&a.event_store)
		config.config_destroy(&a.config)
		a.loaded = false
	}
	if a.paths.data_dir != "" {config.paths_destroy(&a.paths)}
	ui_destroy(a)
	render.draw_list_destroy(&a.list)
	if a.fonts != nil {
		glyphs.destroy(&a.cache)
		font.system_destroy(a.fonts)
		a.fonts = nil
	}
	if a.device != nil {
		render.device_destroy(a.device)
		a.device = nil
	}
	_ = platform.destroy(&a.desktop)
}

// Switches the workspace: entering the Editor pauses the buffer player first (spec E10), and coming back
// lets the Editor stop its players before the buffer player resumes where it was, paused.
app_set_mode :: proc(a: ^App, mode: View_Mode) {
	if a.mode == mode {return}
	if a.fullscreen.on {app_toggle_fullscreen(a)}
	timeline_menu_close(a)
	focus_clear(a)
	switch mode {
	case .Editor:
		viewer_suspend(a)
		a.mode = .Editor
		editor_enter(a)
	case .Buffer:
		editor_leave(a)
		a.mode = .Buffer
		viewer_resume(a)
	}
	a.dirty = true
}

// Whether anything on screen moves without input, so the loop keeps drawing at the display's pace.
app_animating :: proc(a: ^App) -> bool {
	return viewer_wants_frames(a) || editor_wants_frames(a) || ui_animating(a) || jobs_busy(a)
}

// Sleeps until an OS event, a worker's wake, the swap chain's room for a wanted frame or the next timer:
// the tooltip, the caret, the toast, a fullscreen panel's hide and the heartbeat.
app_wait :: proc(a: ^App) {
	waits: host.Frame_Waits
	drawable := a.width > 0 && a.height > 0
	host.frame_waits_add(&waits, a.surface, drawable, a.dirty, app_animating(a))
	deadline, found := ui_deadline(a)
	if t, ok := overlays_deadline(a); ok {deadline, found = host.earliest(deadline, found, t)}
	if t, ok := fullscreen_deadline(a); ok {deadline, found = host.earliest(deadline, found, t)}
	deadline, found = host.earliest(deadline, found, a.heartbeat)
	timeout := host.frame_wait_ms(waits, deadline, found, host.clock_now(&a.clock))
	if host.frame_wait(&a.desktop, &waits, timeout) != .None {log.error("waiting for events failed")}
}

// How long a tick inside Windows' size/move loop waits for the swap chain's room, in milliseconds: that loop
// has no wait of its own on the swap chain.
@(private = "file")
MODAL_FRAME_WAIT_MS :: 20

// One turn of the loop: OS events, timers, the services' and players' news, then a frame when something
// changed or moves. `wait_frames` waits for the swap chain's room, as a tick inside Windows' size/move loop
// must; the main loop already waited in app_wait.
app_tick :: proc(a: ^App, wait_frames := false) {
	polled, _ := platform.poll_events(&a.desktop)
	for event in polled {app_event(a, event)}
	now := host.clock_now(&a.clock)
	if ui_tick(a, now) {a.dirty = true}
	if overlays_tick(a, now) {a.dirty = true}
	if t, ok := fullscreen_deadline(a); ok && time.tick_diff(t, now) >= 0 {a.dirty = true}
	if time.tick_diff(a.heartbeat, now) >= 0 {
		a.dirty = true
		a.heartbeat = time.tick_add(now, HEARTBEAT)
	}
	services_poll(a)
	jobs_poll(a)
	viewer_poll(a)
	editor_poll(a)
	_, settle_error := host.surface_settle(&a.surface, a.device, platform.window_sizing(&a.desktop, a.window))
	if settle_error == .Device_Lost {app_recover(a)}
	if (a.dirty || app_animating(a)) && app_surface_ready(a) {app_frame(a, wait_frames)}
}

// The tick Windows' size/move loop runs while the user drags the window frame. It runs inside the main
// loop's poll_events, before that tick has used anything, so a whole tick here is safe; its scratch memory
// is freed here because the main loop frees only once the drag ends.
@(private = "file")
app_modal_tick :: proc(user: rawptr) {
	a := (^App)(user)
	app_tick(a, wait_frames = true)
	free_all(context.temp_allocator)
}

// Handles one platform event: the window's own events here, input in the widget layer. Every event asks for
// a frame, since anything may have changed.
app_event :: proc(a: ^App, event: platform.Event) {
	a.dirty = true
	#partial switch e in event {
	case platform.Close_Request_Event:
		host.quit(&a.run)
	case platform.Activate_Request_Event:
		_ = platform.window_focus(&a.desktop, a.window)
	case platform.Resize_Event:
		a.width, a.height = e.width, e.height
		if a.width <= 0 || a.height <= 0 {break}
		sizing := platform.window_sizing(&a.desktop, a.window)
		if host.surface_resize(&a.surface, a.device, a.width, a.height, sizing) == .Device_Lost {
			app_recover(a)
		}
	case platform.Dpi_Event:
		a.scale = f32(max(e.dpi, 96)) / 96
		if !ui.text_init(&a.text, a.fonts, &a.cache, BODY_DIPS * a.scale) {
			log.error("loading the interface font at the new DPI failed")
		}
		ui_styles_rebuild(a)
	case input.Mouse_Move_Event:
		fullscreen_pointer_moved(a)
		ui_event(a, event)
	case:
		ui_event(a, event)
	}
}

// Whether the window can draw, making a missing surface first; a lost device is made again.
@(private = "file")
app_surface_ready :: proc(a: ^App) -> bool {
	if a.width <= 0 || a.height <= 0 {return false}
	switch _ in a.surface {
	case ^render.Surface:
		return true
	case host.Surface_Failed:
		return false
	case nil:
	}
	native := platform.window_native_handle(&a.desktop, a.window)
	if host.surface_make(&a.surface, a.device, native, a.width, a.height) == .Device_Lost {app_recover(a)}
	return host.surface_get(a.surface) != nil
}

// Makes the graphics device and everything on it again after the GPU was reset or removed. The players let
// go of the old device first and remake their targets lazily. Without a device nothing can draw, so Clipmos
// stops.
app_recover :: proc(a: ^App) {
	log.warn("the graphics device was lost; recreating it")
	viewer_device_lost(a)
	editor_device_lost(a)
	host.surface_release(&a.surface)
	device, options, err := device_make(a.driver)
	if err != .None {
		log.errorf("recreating the graphics device failed: %v", err)
		host.device_failed(&a.run)
		return
	}
	render.device_destroy(a.device)
	a.device, a.device_options = device, options
	render.set_text_gamma(a.device, font.text_gamma(a.fonts))
	glyphs.reset_device(&a.cache, device)
	native := platform.window_native_handle(&a.desktop, a.window)
	_ = host.surface_make(&a.surface, a.device, native, a.width, a.height)
	a.dirty = true
}

// Makes a graphics device on `driver` that mpv can decode video on with d3d11va: one with Video first,
// unless the driver is WARP, which cannot make one; then, if that fails, one that only draws, so video
// decodes in software.
@(require_results)
device_make :: proc(
	driver: render.Driver,
) -> (
	device: ^render.Device,
	options: render.Device_Options,
	err: render.Error,
) {
	if driver != .Warp {
		options = {.Video}
		device, err = render.device_create(driver, options)
		if err != .None {
			log.warnf("making a video device failed (%v); hardware video decoding is unavailable", err)
			options = {}
		}
	}
	if device == nil {
		device, err = render.device_create(driver, options)
		if err != .None {return nil, {}, err}
	}
	log.infof("hardware video decoding: %v", .Video in options)
	return device, options, .None
}

// Draws the next frame. The players draw into their textures first, on the device's immediate context;
// the keyboard shortcuts act before the views draw, so the frame shows their effect, and the fullscreen
// panels settle which of them show. `wait` waits for the swap chain's room (see app_tick).
app_frame :: proc(a: ^App, wait := false) {
	surface := host.surface_get(a.surface)
	if surface == nil {return}
	now := host.clock_now(&a.clock)
	frame, ready := host.frame_begin(surface, now, wait ? MODAL_FRAME_WAIT_MS : 0)
	if !ready {return}
	a.now_ms = time.time_to_unix_nano(host.clock_wall(&a.clock)) / i64(time.Millisecond)
	timeline.track_destroy(&a.track)
	a.track = timeline.track_build(services_segments(a), a.now_ms)
	viewer_render(a)
	editor_render(a)
	a.dirty = false
	ui_frame_begin(a, frame, now)
	shortcuts_frame(a)
	fullscreen_update(a)
	built := host.frame_build(&a.list, a.device, a, app_build)
	if fullscreen_cursor_hidden(a) {a.ui.cursor = .Hidden}
	ui_frame_end(a)
	if !built {
		a.dirty = true
		return
	}
	#partial switch err := render.frame_render(a.device, surface, &a.list, a.theme.window); err {
	case .None:
		host.frame_end(surface, frame, presented = true, moved = app_animating(a))
	case .Device_Lost:
		app_recover(a)
	case:
		log.errorf("rendering a frame failed: %v", err)
	}
}

// Where the window's parts go this frame, in pixels.
@(private = "file")
App_Layout :: struct {
	topbar, body:            Rect,
	left, right, video, dock: Rect,
	dividers:                [3]Rect,
}

// Splits the window: the topbar over the body; in the Buffer view the body holds the left rail, the
// centre column (the video slot over the timeline dock) and the right rail, with hairlines between them.
@(private = "file")
app_layout :: proc(a: ^App) -> (l: App_Layout) {
	rest := Rect{0, 0, f32(a.width), f32(a.height)}
	hairline := max(1, dp(a, 1))
	l.topbar = cut_top(&rest, dp(a, TOPBAR_HEIGHT) - hairline)
	l.dividers[0] = cut_top(&rest, hairline)
	l.body = rest
	l.left = cut_left(&rest, dp(a, LEFT_RAIL_WIDTH))
	l.dividers[1] = cut_left(&rest, hairline)
	l.right = cut_right(&rest, dp(a, RIGHT_RAIL_WIDTH))
	l.dividers[2] = cut_right(&rest, hairline)
	center := rect_inset(rest, dp(a, CENTER_PADDING_X), dp(a, CENTER_PADDING_Y))
	l.dock = cut_bottom(&center, dp(a, DOCK_HEIGHT))
	_ = cut_bottom(&center, dp(a, CENTER_GAP))
	l.video = center
	return
}

// The draw list of one frame, built in drawing order: the topbar, the mode's view, then the floating
// surfaces over everything. An atlas reset builds it again; the widget layer then redraws without acting
// on the input twice. Fullscreen Buffer has no topbar: the video fills the window under its panels.
@(private = "file")
app_build :: proc(a: ^App) {
	ui_build_begin(a)
	toast_area_set(a, {})
	full := Rect{0, 0, f32(a.width), f32(a.height)}
	if render.push_layer(&a.list, full) != .None {return}
	if a.mode == .Buffer && a.fullscreen.on {
		fullscreen_draw(a, full)
	} else {
		app_build_windowed(a)
	}
	layer_push(a, full)
	timeline_menu_draw(a)
	export_quality_popup_draw(a)
	layer_pop(a)
	a.ui.in_modal = true
	settings_draw(a)
	overlays_draw(a)
}

// The windowed views: the topbar over the mode's body, with the Buffer view's rails and dividers.
@(private = "file")
app_build_windowed :: proc(a: ^App) {
	l := app_layout(a)
	p := palette(a)
	fill(a, l.topbar, p.surface)
	fill(a, l.dividers[0], p.border)
	switch a.mode {
	case .Buffer:
		fill(a, l.left, p.surface)
		fill(a, l.right, p.surface)
		fill(a, l.dividers[1], p.border)
		fill(a, l.dividers[2], p.border)
	case .Editor:
	}
	topbar_draw(a, l.topbar)
	switch a.mode {
	case .Buffer:
		left_rail_draw(a, l.left)
		viewer_draw(a, l.video)
		toast_area_set(a, l.video)
		dock_draw(a, l.dock)
		right_rail_draw(a, l.right)
	case .Editor:
		editor_draw(a, l.body)
		toast_area_set(a, app_editor_toast_area(a, l.body))
	}
}

// The Editor's preview column above its transport row, laid out as editor_draw lays out its body; the
// empty Editor (no parts) has no controls at its bottom, so the whole body.
@(private = "file")
app_editor_toast_area :: proc(a: ^App, body: Rect) -> Rect {
	if len(a.montage.parts) == 0 {return body}
	inner := rect_inset(body, dp(a, EDITOR_PAD_X), dp(a, EDITOR_PAD_Y))
	_ = cut_bottom(&inner, dp(a, EDITOR_TIMELINE_H) + dp(a, EDITOR_GAP) + dp(a, EDITOR_TRANSPORT_H))
	_ = cut_right(&inner, dp(a, EDITOR_INSPECTOR_W) + dp(a, EDITOR_GAP))
	return inner
}
