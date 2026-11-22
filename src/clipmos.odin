// The Milestone 1 skeleton of Clipmos, which clips games and cuts the clips into montages: one window with
// a 16:9 viewer that a stand-in renderer fills until libmpv renders into the same render.image_target
// texture, and a playhead marker over it, in the family's default theme. A right click opens a menu with a
// Playback speed submenu; Ctrl+O opens videos and Ctrl+S picks where to export, in the system dialogs; a
// worker probes the chosen videos and hands its results back through an inbox. A lost graphics device is
// made again. Build it with `./build.ps1 build`.
package main

import "core:log"
import "core:math"
import "core:strings"
import "cosmos:font"
import "cosmos:glyphs"
import "cosmos:host"
import "cosmos:input"
import "cosmos:platform"
import "cosmos:render"
import "cosmos:theme"
import "cosmos:ui"
import d3d "vendor:directx/d3d11"

VIEWER_KEY :: render.IMAGE_KEY_TARGET | 1
VIEWER_ASPECT :: f32(16.0 / 9.0)
// Room around the viewer, in DIPs.
MARGIN :: 24
// The menu's text, in DIPs.
TEXT_SIZE :: 14
VIDEO_FILTERS :: [?]platform.File_Filter{{"Videos", "*.mp4;*.mkv;*.mov;*.webm"}, {"All files", "*.*"}}
EXPORT_FILTERS :: [?]platform.File_Filter{{"MP4 video", "*.mp4"}}

App :: struct {
	desktop:        platform.Platform,
	window:         input.Window_Id,
	driver:         render.Driver,
	device:         ^render.Device,
	// The options the current device was made with: Video when mpv can decode on it.
	device_options: render.Device_Options,
	surface:        host.Surface,
	list:           render.Draw_List,
	width, height:  i32,
	scale:          f32,
	run:            host.Run,
	clock:          host.Clock,
	// The family's default theme as the widgets draw it.
	theme:          ui.Theme,
	fonts:          ^font.System,
	cache:          glyphs.Cache,
	text:           ui.Text,
	// The viewer's texture, which the stand-in renderer draws, and its size in pixels.
	viewer:         rawptr,
	viewer_size:    [2]int,
	// The stand-in renderer's playback position in frames, and how fast it plays.
	position:       f32,
	speed:          f32,
	pointer:        [2]f32,
	menu:           Context_Menu,
	// The file dialog while it is open, and what it chooses.
	pick:           ^platform.File_Pick,
	pick_mode:      platform.File_Pick_Mode,
	// The videos the open dialog chose, what the probe learned of them, and where the export goes.
	videos:         [dynamic]string,
	probed:         [dynamic]Probe_Result,
	export:         string,
	probe:          Probe,
}

main :: proc() {
	context.logger = log.create_console_logger(.Info)
	a: App
	if !app_init(&a, .Auto) {return}
	defer app_destroy(&a)
	for host.running(a.run) {
		// The viewer plays, so the window always wants a frame: the loop sleeps until its swap chain has
		// room, an OS message arrives or the probe wakes it.
		waits: host.Frame_Waits
		host.frame_waits_add(&waits, a.surface, drawable = true, wants = true, animating = true)
		if host.frame_wait(&a.desktop, &waits, host.frame_wait_ms(waits, {}, false, {})) != .None {
			log.error("waiting for events failed")
		}
		app_tick(&a)
		free_all(context.temp_allocator)
	}
}

@(require_results)
app_init :: proc(a: ^App, driver: render.Driver) -> bool {
	if platform.init(&a.desktop, "Clipmos") != .Primary {return false}
	window, window_error := platform.window_create(&a.desktop, {title = "Clipmos", width = 1600, height = 900})
	if window_error != .None {return false}
	a.window, a.driver, a.speed = window, driver, 1
	a.width, a.height, _ = platform.window_client_size(&a.desktop, window)
	a.scale = f32(max(platform.window_dpi(&a.desktop, window), 96)) / 96
	device_error: render.Error
	a.device, a.device_options, device_error = device_make(driver)
	if device_error != .None {return false}
	native := platform.window_native_handle(&a.desktop, window)
	if host.surface_make(&a.surface, a.device, native, a.width, a.height) != .None {return false}
	fonts_error: font.Error
	a.fonts, fonts_error = font.system_create()
	if fonts_error != .None {return false}
	glyphs.init(&a.cache, a.fonts, a.device)
	if !ui.text_init(&a.text, a.fonts, &a.cache, TEXT_SIZE * a.scale) {return false}
	a.theme = ui.theme_from(theme.default(), ui.HOVER_LIFT_DEFAULT, ui.HOVER_GLOSS_DEFAULT)
	a.list = render.draw_list_init()
	menu_init(&a.menu)
	return probe_start(&a.probe, host.waker_platform(&a.desktop))
}

app_destroy :: proc(a: ^App) {
	probe_stop(&a.probe)
	for &result in a.probed {probe_result_destroy(&result)}
	delete(a.probed)
	if a.pick != nil {platform.file_pick_destroy(a.pick)}
	for path in a.videos {delete(path)}
	delete(a.videos)
	delete(a.export)
	menu_destroy(&a.menu)
	render.draw_list_destroy(&a.list)
	if a.fonts != nil {
		glyphs.destroy(&a.cache)
		font.system_destroy(a.fonts)
	}
	host.surface_release(&a.surface)
	if a.device != nil {render.device_destroy(a.device)}
	_ = platform.destroy(&a.desktop)
}

// One turn of the loop: OS events, the dialog, the probe's results and the menu's timers, then a frame.
app_tick :: proc(a: ^App) {
	events, _ := platform.poll_events(&a.desktop)
	for event in events {app_event(a, event)}
	app_poll_dialog(a)
	app_collect_probes(a)
	menu_tick(a, host.clock_now(&a.clock))
	_, settle_error := host.surface_settle(&a.surface, a.device, platform.window_sizing(&a.desktop, a.window))
	if settle_error == .Device_Lost {app_recover(a)}
	if app_surface_ready(a) {app_frame(a)}
}

app_event :: proc(a: ^App, event: platform.Event) {
	#partial switch e in event {
	case platform.Close_Request_Event:
		app_quit(a)
	case platform.Resize_Event:
		a.width, a.height = e.width, e.height
		sizing := platform.window_sizing(&a.desktop, a.window)
		if host.surface_resize(&a.surface, a.device, max(a.width, 1), max(a.height, 1), sizing) == .Device_Lost {
			app_recover(a)
		}
	case input.Mouse_Move_Event:
		a.pointer = {f32(e.x), f32(e.y)}
		menu_hover(a, a.pointer, host.clock_now(&a.clock))
	case input.Mouse_Button_Event:
		a.pointer = {f32(e.x), f32(e.y)}
		if !e.pressed || menu_press(a, e) {return}
		if e.button == .Right {menu_open(a, a.pointer)}
	case input.Key_Event:
		if !e.pressed || menu_key(a, e) {return}
		switch {
		case e.key == .O && .Control in e.modifiers:
			app_open_videos(a)
		case e.key == .S && .Control in e.modifiers:
			app_export(a)
		case e.key == .Escape:
			app_quit(a)
		}
	}
}

app_quit :: proc(a: ^App) {
	host.quit(&a.run)
}

// Opens the system dialog for one or more videos, unless a dialog is open.
app_open_videos :: proc(a: ^App) {
	if a.pick != nil {return}
	filters := VIDEO_FILTERS
	a.pick = platform.file_pick_start(&a.desktop, a.window, {mode = .Open_Many, filters = filters[:]})
	a.pick_mode = .Open_Many
}

// Opens the system dialog for where an export goes, unless a dialog is open.
app_export :: proc(a: ^App) {
	if a.pick != nil {return}
	filters := EXPORT_FILTERS
	options := platform.File_Pick_Options {
		mode              = .Save,
		filters           = filters[:],
		file_name         = "clip.mp4",
		default_extension = "mp4",
	}
	a.pick = platform.file_pick_start(&a.desktop, a.window, options)
	a.pick_mode = .Save
}

// Takes what a dialog chose once it closes: chosen videos go to the probe; an export keeps its path.
app_poll_dialog :: proc(a: ^App) {
	if a.pick == nil {return}
	paths, finished := platform.file_pick_finished(a.pick)
	if !finished {return}
	#partial switch a.pick_mode {
	case .Open_Many:
		for path in paths {
			append(&a.videos, strings.clone(path))
			probe_post(&a.probe, path)
		}
	case .Save:
		if len(paths) > 0 {
			delete(a.export)
			a.export = strings.clone(paths[0])
			log.infof("the clip would export to %s", a.export)
		}
	}
	platform.file_pick_destroy(a.pick)
	a.pick = nil
}

// Keeps what the probe has learned since the last turn.
app_collect_probes :: proc(a: ^App) {
	if host.inbox_take(&a.probe.results, &a.probed) != nil {log.error("taking the probe's results failed")}
}

// Whether the window can draw, making a missing surface first; a lost device is made again.
app_surface_ready :: proc(a: ^App) -> bool {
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

// Makes the graphics device and everything on it again after the GPU was reset or removed. Without a
// device nothing can draw, so Clipmos stops.
app_recover :: proc(a: ^App) {
	log.warn("the graphics device was lost; recreating it")
	host.surface_release(&a.surface)
	// The viewer's texture belonged to the old device.
	a.viewer, a.viewer_size = nil, {}
	device, options, err := device_make(a.driver)
	if err != .None {
		log.errorf("recreating the graphics device failed: %v", err)
		host.device_failed(&a.run)
		return
	}
	render.device_destroy(a.device)
	a.device, a.device_options = device, options
	glyphs.reset_device(&a.cache, device)
	native := platform.window_native_handle(&a.desktop, a.window)
	_ = host.surface_make(&a.surface, a.device, native, a.width, a.height)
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

// Where the viewer sits in a window of this size.
viewer_rect :: proc(width, height: i32, scale: f32) -> render.Rect {
	margin := math.round(MARGIN * scale)
	area := render.Rect{margin, margin, f32(width) - 2 * margin, f32(height) - 2 * margin}
	return render.rect_fit(area, VIEWER_ASPECT)
}

// The marker over the viewer: a playhead line at a third of its width.
marker_rect :: proc(viewer: render.Rect, scale: f32) -> render.Rect {
	return {math.round(viewer.x + viewer.width / 3), viewer.y, max(1, math.round(3 * scale)), viewer.height}
}

// The stand-in renderer's colour on frame `frame`: a slow cycle through warm and cool tones.
pattern_color :: proc(frame: int) -> [4]f32 {
	phase := f32(frame % 240) / 240 * 2 * math.PI
	return {0.35 + 0.25 * math.sin(phase), 0.25, 0.45 + 0.25 * math.cos(phase), 1}
}

// Draws the next frame: the stand-in renderer fills the viewer's texture on the device's immediate
// context, then the window draws the viewer, the marker over it and the menu over everything.
app_frame :: proc(a: ^App) {
	surface := host.surface_get(a.surface)
	if surface == nil {return}
	frame, ready := host.frame_begin(surface, host.clock_now(&a.clock), 0)
	if !ready {return}
	viewer := viewer_rect(a.width, a.height, a.scale)
	size := [2]int{int(viewer.width), int(viewer.height)}
	if size.x < 1 || size.y < 1 {return}
	if a.viewer == nil || a.viewer_size != size {
		texture, err := render.image_target(a.device, VIEWER_KEY, size.x, size.y)
		if err != .None {
			log.errorf("making the viewer texture failed: %v", err)
			return
		}
		a.viewer, a.viewer_size = texture, size
	}
	stand_in_render(a.device, a.viewer, pattern_color(int(a.position)))
	a.position += a.speed
	if !host.frame_build(&a.list, a.device, App_Build{a, viewer}, app_build) {return}
	#partial switch err := render.frame_render(a.device, surface, &a.list, a.theme.window); err {
	case .None:
		// The viewer moves every frame.
		host.frame_end(surface, frame, presented = true, moved = true)
	case .Device_Lost:
		app_recover(a)
	case:
		log.errorf("rendering a frame failed: %v", err)
	}
}

@(private = "file")
App_Build :: struct {
	a:      ^App,
	viewer: render.Rect,
}

// The draw list of one frame; an atlas reset stops it, and host.frame_build builds it again.
@(private = "file")
app_build :: proc(b: App_Build) {
	a, viewer := b.a, b.viewer
	full := render.Rect{0, 0, f32(a.width), f32(a.height)}
	if render.push_layer(&a.list, full) != .None {return}
	if render.push_image(&a.list, {rect = viewer, uv = {0, 0, 1, 1}, key = VIEWER_KEY}) != .None {return}
	// A later layer draws over the video, as timelines, markers and menus would.
	if render.push_layer(&a.list, viewer) != .None {return}
	if render.push_rect(&a.list, {rect = marker_rect(viewer, a.scale), color = a.theme.accent}) != .None {return}
	if render.push_layer(&a.list, full) != .None {return}
	_ = menu_draw(a)
}

// What a video player does with the texture: it renders into it on the device's immediate context.
stand_in_render :: proc(device: ^render.Device, texture: rawptr, color: [4]f32) {
	native, _ := render.device_native_handles(device)
	d3d_device := (^d3d.IDevice)(native)
	ctx: ^d3d.IDeviceContext
	d3d_device->GetImmediateContext(&ctx)
	defer ctx->Release()
	view: ^d3d.IRenderTargetView
	if d3d_device->CreateRenderTargetView((^d3d.IResource)(texture), nil, &view) < 0 {return}
	defer view->Release()
	color := color
	ctx->ClearRenderTargetView(view, &color)
}
