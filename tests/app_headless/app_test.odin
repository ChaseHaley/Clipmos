package app_headless_test

import "core:math"
import "core:os"
import "core:path/filepath"
import "core:testing"
import "core:time"
import "cosmos:host"
import "cosmos:input"
import "cosmos:platform"
import "cosmos:render"
import "cosmos:ui"
import app "../../src"

// The headless platform and WARP: nothing opens on the desktop and the pixels are the same everywhere.
@(private = "file")
open :: proc(t: ^testing.T, a: ^app.App) -> bool {
	return testing.expect(t, app.app_init(a, .Warp), "Clipmos did not start")
}

@(private = "file")
expect_color :: proc(t: ^testing.T, pixels: []u8, width: i32, x, y: f32, color: [4]f32, what: string) {
	index := (int(y) * int(width) + int(x)) * 4
	if !testing.expect(t, index + 4 <= len(pixels), what) {return}
	// The surface is BGRA.
	expected := [4]f32{color.b, color.g, color.r, color.a}
	for channel in 0 ..< 4 {
		actual := int(pixels[index + channel])
		wanted := int(math.round(expected[channel] * 255))
		testing.expectf(t, abs(actual - wanted) <= 2, "%s channel %d: got %d, expected %d", what, channel, actual, wanted)
	}
}

@(private = "file")
read_frame :: proc(t: ^testing.T, a: ^app.App) -> ([]u8, bool) {
	app.app_frame(a)
	pixels, err := render.surface_read_pixels(a.device, a.surface.(^render.Surface), context.allocator)
	return pixels, testing.expect_value(t, err, render.Error.None)
}

@(private = "file")
key :: proc(a: ^app.App, k: input.Key, modifiers: input.Modifiers = {}) {
	app.app_event(a, input.Key_Event{window = a.window, key = k, modifiers = modifiers, pressed = true})
}

@(private = "file")
press :: proc(a: ^app.App, button: input.Mouse_Button, point: [2]f32) {
	app.app_event(a, input.Mouse_Button_Event{window = a.window, button = button, pressed = true, x = i32(point.x), y = i32(point.y)})
}

@(private = "file")
move :: proc(a: ^app.App, point: [2]f32) {
	app.app_event(a, input.Mouse_Move_Event{window = a.window, x = i32(point.x), y = i32(point.y)})
}

@(private = "file")
row_center :: proc(a: ^app.App, m: ^ui.Menu, row: int) -> [2]f32 {
	r := ui.menu_row_rect(m, row, f32(a.width), f32(a.height), a.scale)
	return {r.x + r.width / 2, r.y + r.height / 2}
}

// The family theme's window colour fills the background and its accent draws the playhead over the
// renderer's viewer.
@(test)
frame_shows_the_renderers_viewer_under_its_marker :: proc(t: ^testing.T) {
	a: app.App
	if !open(t, &a) {return}
	defer app.app_destroy(&a)
	pixels, ok := read_frame(t, &a)
	if !ok {return}
	defer delete(pixels)
	viewer := app.viewer_rect(a.width, a.height, a.scale)
	// Whole-pixel edges keep the ratio within a pixel of 16:9.
	testing.expect(t, abs(viewer.width - viewer.height * app.VIEWER_ASPECT) <= 1, "viewer is not 16:9")
	middle := viewer.y + viewer.height / 2
	expect_color(t, pixels, a.width, viewer.x + viewer.width * 0.75, middle, app.pattern_color(0), "viewer")
	expect_color(t, pixels, a.width, app.marker_rect(viewer, a.scale).x + 1, middle, a.theme.accent, "marker")
	expect_color(t, pixels, a.width, 4, 4, a.theme.window, "background")
}

// Ctrl+O opens a dialog for many videos; the probe reads each chosen one on its worker and hands its size
// back. Ctrl+S picks where to export.
@(test)
dialogs_choose_videos_the_probe_reads_and_an_export :: proc(t: ^testing.T) {
	a: app.App
	if !open(t, &a) {return}
	defer app.app_destroy(&a)
	directory := os.get_working_directory(context.temp_allocator) or_else "."
	video, _ := filepath.join({directory, "clipmos-probe.mp4"}, context.temp_allocator)
	if !testing.expect_value(t, os.write_entire_file(video, transmute([]u8)string("not really a video")), nil) {return}
	defer os.remove(video)
	missing, _ := filepath.join({directory, "clipmos-missing.mp4"}, context.temp_allocator)
	testing.expect_value(t, platform.file_pick_script(&a.desktop, video, missing), platform.Error.None)
	key(&a, .O, {.Control})
	if !testing.expect(t, a.pick != nil, "Ctrl+O opened no dialog") {return}
	app.app_poll_dialog(&a)
	testing.expect(t, a.pick == nil, "the finished dialog stayed open")
	testing.expect_value(t, len(a.videos), 2)
	deadline := time.tick_add(time.tick_now(), 5 * time.Second)
	for len(a.probed) < 2 && time.tick_diff(time.tick_now(), deadline) > 0 {
		time.sleep(time.Millisecond)
		app.app_collect_probes(&a)
	}
	if !testing.expect_value(t, len(a.probed), 2) {return}
	for result in a.probed {
		if result.path == video {
			testing.expect(t, result.ok && result.size == len("not really a video"), "the probe read the video")
		} else {
			testing.expect(t, !result.ok, "a missing video probes as unreadable")
		}
	}
	records := a.desktop.record.file_picks[:]
	testing.expect_value(t, records[0].options.mode, platform.File_Pick_Mode.Open_Many)
	testing.expect_value(t, len(records[0].options.filters), 2)

	testing.expect_value(t, platform.file_pick_script(&a.desktop, `C:\clips\cut.mp4`), platform.Error.None)
	key(&a, .S, {.Control})
	app.app_poll_dialog(&a)
	testing.expect_value(t, a.export, `C:\clips\cut.mp4`)
	testing.expect_value(t, a.desktop.record.file_picks[1].options.mode, platform.File_Pick_Mode.Save)
	testing.expect_value(t, a.desktop.record.file_picks[1].options.default_extension, "mp4")
}

// A right click opens the menu; resting on Playback speed opens its submenu, which draws over the viewer
// in the theme's surface colour; choosing 2× sets the speed and closes both.
@(test)
context_menu_sets_the_playback_speed_through_its_submenu :: proc(t: ^testing.T) {
	a: app.App
	if !open(t, &a) {return}
	defer app.app_destroy(&a)
	viewer := app.viewer_rect(a.width, a.height, a.scale)
	press(&a, .Right, {viewer.x + 40, viewer.y + 40})
	if !testing.expect(t, a.menu.shown, "a right click opened no menu") {return}
	speed := row_center(&a, &a.menu.menu, 3)
	move(&a, speed)
	app.menu_tick(&a, time.tick_add(time.tick_now(), 10 * time.Millisecond))
	testing.expect(t, !ui.submenu_shown(&a.menu.submenu), "not before the delay")
	app.menu_tick(&a, time.tick_add(time.tick_now(), time.Second))
	if !testing.expect(t, ui.submenu_shown(&a.menu.submenu), "resting opened no submenu") {return}

	pixels, ok := read_frame(t, &a)
	if !ok {return}
	defer delete(pixels)
	surface, _ := ui.menu_layout(&a.menu.submenu.menu, f32(a.width), f32(a.height), a.scale)
	inside := [2]f32{surface.x + surface.width - 6, surface.y + surface.height / 2}
	index := (int(inside.y) * int(a.width) + int(inside.x)) * 4
	behind := app.pattern_color(0)
	drawn := [3]f32{f32(pixels[index + 2]), f32(pixels[index + 1]), f32(pixels[index])} / 255
	testing.expect(t, abs(drawn.r - behind.r) + abs(drawn.g - behind.g) + abs(drawn.b - behind.b) > 0.1, "the submenu draws over the viewer")

	press(&a, .Left, row_center(&a, &a.menu.submenu.menu, 2))
	testing.expect_value(t, a.speed, f32(2))
	testing.expect(t, !a.menu.shown && !ui.submenu_shown(&a.menu.submenu), "choosing closed the menus")
}

// The keyboard opens the submenu at once with Right, and Escape closes the menu before it quits.
@(test)
menu_keys_open_the_submenu_and_escape_closes_before_quitting :: proc(t: ^testing.T) {
	a: app.App
	if !open(t, &a) {return}
	defer app.app_destroy(&a)
	press(&a, .Right, {100, 100})
	ui.menu_select(&a.menu.menu, 3)
	key(&a, .Arrow_Right)
	testing.expect(t, ui.submenu_shown(&a.menu.submenu), "Right opened no submenu")
	testing.expect_value(t, ui.menu_selected(&a.menu.submenu.menu), 0)
	key(&a, .Enter)
	testing.expect_value(t, a.speed, f32(0.5))
	press(&a, .Right, {100, 100})
	key(&a, .Escape)
	testing.expect(t, !a.menu.shown)
	testing.expect_value(t, a.run, host.Run.Running)
	key(&a, .Escape)
	testing.expect(t, a.run == .Quit, "Escape with no menu quits")
}
