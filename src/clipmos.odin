// Clipmos clips games and cuts the clips into montages. This file starts the app, runs its loop, lays out
// the window and builds each frame from the views; the views live in their own files. Build it with
// `./build.ps1 build`.
package main

import "base:runtime"
import "core:math"
import "core:os"
import "core:log"
import "core:thread"
import "core:time"
import "clipmos:buffer"
import "clipmos:config"
import "clipmos:events"
import "clipmos:montage"
import "clipmos:mpv"
import "clipmos:process"
import "clipmos:startup"
import "clipmos:timeline"
import "cosmos:font"
import "cosmos:glyphs"
import "cosmos:host"
import "cosmos:platform"
import "cosmos:render"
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

main :: proc() {
	context.logger = log.create_console_logger(.Info)
	args, args_ok := startup.parse_args(os.args[1:])
	if !args_ok {
		log.error("--data-dir and --videos-dir must be given together")
		return
	}
	// Declared before the app, so it runs after app_destroy has let go of the single-instance mutex the new
	// Clipmos takes.
	restart := false
	defer if restart {app_relaunch(args)}
	a: App
	options := App_Options {
		services  = true,
		app_id    = APP_ID,
		minimized = args.minimized,
	}
	if args.data_dir != "" {options.paths = config.paths_at(args.data_dir, args.videos_dir)}
	started := app_init(&a, .Auto, options)
	defer app_destroy(&a)
	if !started {return}
	// The log file opened in app_init; this loop's own logging goes there too.
	context.logger = a.telemetry.logger
	for host.running(a.run) {
		app_wait(&a)
		app_tick(&a)
		free_all(context.temp_allocator)
	}
	restart = a.run == .Restart
}

/*
Starts this executable again as it was started, for Restart. An update moves the running executable aside,
but the path Windows reports for it stays the installed one, which now holds the new build.
*/
@(private = "file")
app_relaunch :: proc(args: startup.Args) {
	exe, err := os.get_executable_path(context.temp_allocator)
	if err != nil {
		log.errorf("restarting Clipmos failed: %v", err)
		return
	}
	argv := startup.restart_argv(exe, args, context.temp_allocator)
	if start_err := process.start_detached(argv, "", .Normal); start_err != .None {
		log.errorf("restarting Clipmos failed: %v", start_err)
	}
}

// The single-instance app id. The headless platform holds the same named mutex as a windowed run, so a
// headless test sharing the id would keep the owner's Clipmos from starting while it runs; tests take
// TEST_APP_ID.
APP_ID :: "Clipmos"
TEST_APP_ID :: "Clipmos.Headless"

// Starts Clipmos: the window, hidden until its first frame; the user's data and every area, while the
// graphics device and the system fonts are made on threads of their own (App_Preload); then the surface, the
// text and the theme. The app takes ownership of `options.paths`; their zero value resolves the real
// per-user folders. False when Clipmos cannot run, as when another instance holds the app or no device can be
// made; app_destroy still cleans up.
@(require_results)
app_init :: proc(a: ^App, driver: render.Driver, options: App_Options) -> bool {
	a.options = options
	a.paths = options.paths
	a.options.paths = {}
	if a.paths.data_dir == "" {a.paths = config.paths_resolve()}
	app_id := options.app_id if options.app_id != "" else TEST_APP_ID
	if platform.init(&a.desktop, app_id) != .Primary {return false}
	// Logging goes to the log file from here on, also on the threads started below, which inherit it.
	a.telemetry.logger = telemetry_logger(a.paths, true)
	context.logger = a.telemetry.logger
	preload := App_Preload {
		driver = driver,
	}
	app_preload_begin(&preload)
	// Every way out of app_init waits for the threads; app_destroy frees what they made.
	defer app_preload_end(a, &preload)
	window, window_error := platform.window_create(
		&a.desktop,
		{
			title            = "Clipmos",
			width            = WINDOW_WIDTH,
			height           = WINDOW_HEIGHT,
			hidden           = true,
			tabbed_title_bar = true,
			dark             = true,
		},
	)
	if window_error != .None {return false}
	a.window, a.driver = window, driver
	platform.window_title_bar(&a.desktop, window, 0, 0)
	a.width, a.height, _ = platform.window_client_size(&a.desktop, window)
	a.scale = f32(max(platform.window_dpi(&a.desktop, window), 96)) / 96
	window_min_install(a)
	// Windows runs its own loop while the frame is dragged; the app's tick runs inside it so the window
	// keeps drawing at its new size.
	platform.set_modal_loop_callback(&a.desktop, app_modal_tick, a)

	process.tools_init(&a.tools, a.paths.tools_dir)
	a.config = config.config_load(a.paths)
	a.kept = make([dynamic]buffer.Kept)
	buffer.kept_load(&a.kept, a.paths.kept_file)
	events.store_load(&a.event_store, a.paths.events_file, sessions_kept_spans(a))
	events.store_migrate_kills(&a.event_store, i64(a.config.multikill_window_secs) * 1000)
	montage.montage_init(&a.montage)
	montage.montage_load(&a.montage, a.paths.montage_file)
	history_init(a)
	a.loaded = true
	event_filter_load(a)

	// The areas start here, on their zero value, and app_destroy stops them in the reverse order, those that
	// need no start too.
	viewer_init(a)
	timeline_init(a)
	left_rail_init(a)
	editor_init(a)
	waveform_init(a)
	jobs_init(a)
	// The recorder scans the buffer at once, so the first frame usually shows it.
	services_init(a)
	a.started = true
	telemetry_start(a)
	services_refresh_clips(a)
	tray_sync(a, host.clock_now(&a.clock))
	// With `--minimized` the window stays hidden in the tray, or minimized, and never draws until opened.
	if a.options.minimized && !tray_hide(a) {app_show(a, minimized = true)}

	app_preload_end(a, &preload)
	if preload.device_error != .None || preload.fonts_error != .None {return false}
	native := platform.window_native_handle(&a.desktop, window)
	if host.surface_make(&a.surface, a.device, native, a.width, a.height) != .None {return false}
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
	accent_update(a)
	a.list = render.draw_list_init()
	ui_init(a)
	a.heartbeat = time.tick_add(host.clock_now(&a.clock), HEARTBEAT)
	a.dirty = true
	return true
}

/*
The slow parts of starting that need nothing from the rest, each on a thread of its own: the graphics
device, whose first creation loads the GPU driver (about 140 ms on the owner's machine), and the system
fonts, whose collection DirectWrite may build by reading every installed font (about 90 ms there), followed
by libmpv, which the viewer loads once the buffer shows.
*/
@(private = "file")
App_Preload :: struct {
	driver:         render.Driver,
	device_thread:  ^thread.Thread,
	device:         ^render.Device,
	device_options: render.Device_Options,
	device_error:   render.Error,
	fonts_thread:   ^thread.Thread,
	fonts:          ^font.System,
	fonts_error:    font.Error,
}

// Starts both threads; one that cannot start does its work here instead.
@(private = "file")
app_preload_begin :: proc(p: ^App_Preload) {
	p.device_thread = thread.create_and_start_with_poly_data(p, app_preload_device_thread, context)
	if p.device_thread == nil {app_preload_device(p)}
	p.fonts_thread = thread.create_and_start_with_poly_data(p, app_preload_fonts_thread, context)
	if p.fonts_thread == nil {app_preload_fonts(p)}
}

// Waits for both threads and gives the app what they made, once; later calls do nothing.
@(private = "file")
app_preload_end :: proc(a: ^App, p: ^App_Preload) {
	for t in ([]^^thread.Thread{&p.device_thread, &p.fonts_thread}) {
		if t^ == nil {continue}
		thread.join(t^)
		thread.destroy(t^)
		t^ = nil
	}
	if p.device != nil {a.device, a.device_options, p.device = p.device, p.device_options, nil}
	if p.fonts != nil {a.fonts, p.fonts = p.fonts, nil}
}

@(private = "file")
app_preload_device :: proc(p: ^App_Preload) {
	p.device, p.device_options, p.device_error = device_make(p.driver)
}

@(private = "file")
app_preload_fonts :: proc(p: ^App_Preload) {
	p.fonts, p.fonts_error = font.system_create()
	// A missing libmpv is reported when a player cannot start.
	_ = mpv.load()
}

// The threads were given the starting context, whose scratch arena Odin made their own; they free it.
@(private = "file")
app_preload_device_thread :: proc(p: ^App_Preload) {
	defer app_thread_temp_destroy()
	app_preload_device(p)
}

@(private = "file")
app_preload_fonts_thread :: proc(p: ^App_Preload) {
	defer app_thread_temp_destroy()
	app_preload_fonts(p)
}

@(private = "file")
app_thread_temp_destroy :: proc() {
	if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(cast(^runtime.Default_Temp_Allocator)context.temp_allocator.data)
	}
}

// Closes the window, stops every area, then frees the data, the graphics and the platform, whatever app_init
// got to. The window goes first because destroying an mpv player that played sound (libmpv's WASAPI output)
// releases one more COM reference on the UI thread than it took, which tears down the apartment OLE opened in
// platform.init: a drop target revoked afterwards fails with RPC_E_WRONG_THREAD (0x8001010e), while one
// revoked before the players go succeeds.
app_destroy :: proc(a: ^App) {
	telemetry_stop(a)
	host.surface_release(&a.surface)
	if a.window != 0 {
		window_min_remove(a)
		if platform.window_destroy(&a.desktop, a.window) != .None {log.error("closing the window failed")}
		a.window = 0
	}
	if a.started {
		services_destroy(a)
		jobs_destroy(a)
		update_destroy(a)
		waveform_destroy(a)
		editor_destroy(a)
		settings_destroy(a)
		left_rail_destroy(a)
		timeline_destroy(a)
		thumbnail_destroy(a)
		viewer_destroy(a)
		overlays_destroy(a)
		a.started = false
	}
	timeline.track_destroy(&a.track)
	if a.loaded {
		history_destroy(a)
		montage.montage_destroy(&a.montage)
		events.store_destroy(&a.event_store)
		buffer.kept_destroy(&a.kept)
		config.config_destroy(&a.config)
		a.loaded = false
	}
	process.tools_destroy(&a.tools)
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
	telemetry_close()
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
	return viewer_wants_frames(a) || thumbnail_wants_frames(a) || editor_wants_frames(a) || a.ui.animating ||
		jobs_busy(a)
}

// The next moment something changes without input: the tooltip, the caret, the toast, the resting cursor's
// hide over the video, a fullscreen flash's end, the tray icon's retry and the heartbeat.
@(private = "file")
app_deadline :: proc(a: ^App) -> (deadline: time.Tick) {
	timers := [?]proc(a: ^App) -> (time.Tick, bool) {
		ui_deadline,
		overlays_deadline,
		viewer_cursor_deadline,
		fullscreen_flash_deadline,
		tray_deadline,
	}
	deadline = a.heartbeat
	for timer in timers {
		if t, ok := timer(a); ok && time.tick_diff(t, deadline) < 0 {deadline = t}
	}
	return
}

// Sleeps until an OS event, a worker's wake, the swap chain's room for a wanted frame or the next timer.
app_wait :: proc(a: ^App) {
	waits: host.Frame_Waits
	drawable := a.width > 0 && a.height > 0 && tray_drawable(a)
	host.frame_waits_add(&waits, a.surface, drawable, a.dirty, app_animating(a))
	timeout := host.frame_wait_ms(waits, app_deadline(a), true, host.clock_now(&a.clock))
	if host.frame_wait(&a.desktop, &waits, timeout) != .None {log.error("waiting for events failed")}
}

// How long a tick inside Windows' size/move loop waits for the swap chain's room, in milliseconds: that loop
// has no wait of its own on the swap chain.
@(private = "file")
MODAL_FRAME_WAIT_MS :: 20

// One turn of the loop: OS events, timers, every area's news, then a frame when something changed or moves.
// `wait_frames` waits for the swap chain's room, as a tick inside Windows' size/move loop must; the main
// loop already waited in app_wait.
app_tick :: proc(a: ^App, wait_frames := false) {
	polled, _ := platform.poll_events(&a.desktop)
	for event in polled {app_event(a, event)}
	now := host.clock_now(&a.clock)
	if time.tick_diff(app_deadline(a), now) >= 0 {a.dirty = true}
	if time.tick_diff(a.heartbeat, now) >= 0 {a.heartbeat = time.tick_add(now, HEARTBEAT)}
	if ui_tick(a, now) {a.dirty = true}
	if overlays_tick(a, now) {a.dirty = true}
	services_poll(a)
	obs_setup_poll(a)
	settings_poll(a)
	jobs_poll(a)
	update_poll(a)
	for learned in waveform_poll(a) {montage_learn_file_secs(a, learned.path, learned.secs)}
	viewer_poll(a)
	thumbnail_poll(a)
	library_poll(a)
	editor_sync(a)
	editor_poll(a)
	history_poll(a)
	tray_sync(a, now)
	_, settle_error := host.surface_settle(&a.surface, a.device, platform.window_sizing(&a.desktop, a.window))
	if settle_error == .Device_Lost {
		log.warn("graphics device lost; recovering")
		app_recover(a)
	}
	if (a.dirty || app_animating(a)) && app_surface_ready(a) {
		frame_start := time.tick_now()
		app_frame(a, wait_frames)
		telemetry_frame(a, time.tick_since(frame_start))
	}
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
		if !tray_close_request(a) {host.quit(&a.run)}
	case platform.Activate_Request_Event:
		tray_show(a)
	case platform.Tray_Event:
		tray_show(a)
	case platform.Tray_Menu_Event:
		tray_menu_command(a, e.id)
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
	case:
		ui_event(a, event)
	}
}

// Whether the window can draw, making a missing surface first; a lost device is made again.
@(private = "file")
app_surface_ready :: proc(a: ^App) -> bool {
	if a.width <= 0 || a.height <= 0 || !tray_drawable(a) {return false}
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
// go of the old device first and remake their targets lazily; the thumbnail's player has no device, and its
// picture is uploaded again once the new device lacks it. Without a device nothing can draw, so Clipmos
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
	// The thumbnail's picture becomes an image before the players draw: mpv leaves its target bound, and an
	// upload's mip generation after the viewer had drawn blanked the viewer's picture.
	thumbnail_render(a)
	viewer_render(a)
	editor_render(a)
	a.dirty = false
	ui_frame_begin(a, frame, now)
	shortcuts_frame(a)
	fullscreen_update(a)
	built := host.frame_build(&a.list, a.device, a, app_build)
	// Over the bare video the resting cursor hides, whatever the widget layer chose.
	if viewer_cursor_hidden(a) {a.ui.cursor = .Hidden}
	ui_frame_end(a)
	if !built {
		a.dirty = true
		return
	}
	#partial switch err := render.frame_render(a.device, surface, &a.list, a.theme.window); err {
	case .None:
		host.frame_end(surface, frame, presented = true, moved = app_animating(a))
		if !a.shown {app_show(a)}
	case .Device_Lost:
		app_recover(a)
	case:
		log.errorf("rendering a frame failed: %v", err)
		// A window that cannot draw still shows, so the app does not seem never to have started.
		if !a.shown {app_show(a)}
	}
}

// Shows the window once its first frame is on it, so it never appears blank, and brings it to the front as
// a newly started app may. One more frame follows, presented while the window is visible. Started
// `minimized` with no tray icon, the window goes to the taskbar instead, before any frame.
app_show :: proc(a: ^App, minimized := false) {
	a.shown = true
	if minimized {
		platform.window_caption_action(&a.desktop, a.window, .Minimize)
		return
	}
	if platform.window_show_inactive(&a.desktop, a.window) != .None {return}
	_ = platform.window_focus(&a.desktop, a.window)
	a.dirty = true
}

// The window's islands, in DIPs (spec-buffer-ui 2): the gap around and between them, the topbar's height,
// the rails' widths, the dock's height and the share of the right rail that its Editor Clips island takes.
// Fullscreen lays its panels out with the same sizes.
ISLAND_GAP :: 10
@(private = "file")
TOPBAR_HEIGHT :: 38
LEFT_RAIL_WIDTH :: 204
RIGHT_RAIL_WIDTH :: 276
DOCK_HEIGHT :: 128
RIGHT_RAIL_MONTAGE_SHARE :: 1.0 / 3
// The smallest centre column and video the Buffer view lays out without overlap, and the smallest client
// area that leaves them, in DIPs (spec-buffer-ui 2.5).
@(private = "file")
CENTER_MIN_WIDTH :: 600
@(private = "file")
VIDEO_MIN_HEIGHT :: 434
WINDOW_MIN_WIDTH :: 4 * ISLAND_GAP + LEFT_RAIL_WIDTH + CENTER_MIN_WIDTH + RIGHT_RAIL_WIDTH
WINDOW_MIN_HEIGHT :: 4 * ISLAND_GAP + TOPBAR_HEIGHT + VIDEO_MIN_HEIGHT + DOCK_HEIGHT

// Where the window's floating islands go this frame, in pixels.
@(private = "file")
App_Layout :: struct {
	topbar, body:                  Rect,
	left, right_montage, right_lists: Rect,
	video, dock:                   Rect,
}

// Splits the window into inset floating islands: the topbar pills over the body; in the Buffer view the body
// holds the left Sessions island, the centre column (unobstructed video over the timeline dock island) and
// the right rail's two stacked islands (Editor Clips over Events / Clips).
@(private = "file")
app_layout :: proc(a: ^App) -> (l: App_Layout) {
	gap := dp(a, ISLAND_GAP)
	rest := rect_inset(Rect{0, 0, f32(a.width), f32(a.height)}, gap, gap)
	l.topbar = cut_top(&rest, dp(a, TOPBAR_HEIGHT))
	_ = cut_top(&rest, gap)
	l.body = rest
	l.left = cut_left(&rest, dp(a, LEFT_RAIL_WIDTH))
	_ = cut_left(&rest, gap)
	right := cut_right(&rest, dp(a, RIGHT_RAIL_WIDTH))
	_ = cut_right(&rest, gap)
	l.right_montage, l.right_lists = right_rail_split(right, gap)
	l.dock = cut_bottom(&rest, dock_height(a))
	_ = cut_bottom(&rest, gap)
	l.video = rest
	return
}

// Splits the right rail `r` into the Editor Clips island over the Events / Clips island, `gap` apart: the
// first takes RIGHT_RAIL_MONTAGE_SHARE of the room, or `montage_max` when that is less.
right_rail_split :: proc(r: Rect, gap: f32, montage_max: f32 = math.F32_MAX) -> (montage, lists: Rect) {
	lists = r
	montage = cut_top(&lists, min(math.round((r.height - gap) * RIGHT_RAIL_MONTAGE_SHARE), montage_max))
	_ = cut_top(&lists, gap)
	return
}

// The draw list of one frame, built in drawing order: the topbar, the mode's view, then the floating
// surfaces over everything, the modal ones last. An atlas reset builds it again; the widget layer then
// redraws without acting on the input twice. Fullscreen Buffer has no topbar: the video fills the window
// under its panels.
@(private = "file")
app_build :: proc(a: ^App) {
	accent_update(a)
	ui_build_begin(a)
	full := Rect{0, 0, f32(a.width), f32(a.height)}
	if render.push_layer(&a.list, full) != .None {return}
	toast_area: Rect
	if a.mode == .Buffer && a.fullscreen.on {
		toast_area = fullscreen_draw(a, full)
	} else {
		toast_area = app_build_windowed(a, full)
	}
	layer_push(a, full)
	thumbnail_draw(a)
	timeline_menu_draw(a)
	export_quality_popup_draw(a)
	topbar_menu_draw(a)
	layer_pop(a)
	settings_draw(a)
	overlays_draw(a, toast_area)
}

// The windowed views: the ambient video glow behind the window, then the floating glass topbar pills and
// workspace islands. Returns where a toast covers no controls.
@(private = "file")
app_build_windowed :: proc(a: ^App, full: Rect) -> (toast_area: Rect) {
	l := app_layout(a)
	glass_backdrop(a, full)
	topbar_draw(a, l.topbar)
	switch a.mode {
	case .Buffer:
		glass_island(a, l.left)
		left_rail_content(a, l.left)
		viewer_draw(a, l.video)
		glass_island(a, l.dock)
		dock_content(a, l.dock)
		glass_island(a, l.right_montage)
		glass_island(a, l.right_lists)
		right_rail_montage(a, l.right_montage)
		right_rail_lists(a, l.right_lists)
		box := viewer_box(a)
		event_ribbon_draw(a, box, box.y + box.height)
		return event_ribbon_toast_area(a, l.video)
	case .Editor:
		return editor_draw(a, l.body)
	}
	return full
}
