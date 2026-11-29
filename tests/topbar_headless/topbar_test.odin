#+build windows
package topbar_headless_test

import "core:fmt"
import "core:os"
import "core:testing"
import "core:thread"
import "clipmos:config"
import "cosmos:host"
import "cosmos:input"
import "cosmos:pixels"
import "cosmos:render"
import app "../../src"

// Clipmos on the headless platform and WARP, on temporary folders without the recorder or the GSI server: the
// brand button opens the app menu, and a second click, Escape, a press elsewhere, Settings opening or the Filter
// popup opening closes it; its Update says a test build is not installed and starts nothing, and its Restart and
// Quit end the loop as a restart and a quit. The open menu is captured to build/test/captures/topbar_menu.png
// for review.

@(private = "file")
CAPTURES :: "build/test/captures"

@(test)
brand_menu_restarts_and_quits :: proc(t: ^testing.T) {
	root, temp_error := os.make_directory_temp("", "clipmos-topbar-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(root)
	defer {_ = os.remove_all(root)}
	if !testing.expect_value(t, os.make_directory_all(CAPTURES), nil) {return}
	// The app runs on a thread of its own, as in tests/app_headless (render setup may raise C++ exceptions).
	worker := thread.create_and_start_with_poly_data2(t, root, run_menu, context)
	thread.join(worker)
	thread.destroy(worker)
}

@(private = "file")
run_menu :: proc(t: ^testing.T, root: string) {
	a := new(app.App)
	defer free(a)
	data, _ := os.join_path({root, "data"}, context.temp_allocator)
	videos, _ := os.join_path({root, "videos"}, context.temp_allocator)
	options := app.App_Options {
		paths  = config.paths_at(data, videos),
		silent = true,
		app_id = app.TEST_APP_ID,
	}
	started := app.app_init(a, .Warp, options)
	defer app.app_destroy(a)
	if !testing.expect(t, started, "Clipmos did not start") {return}
	pump(a, 3)
	brand_id := app.id_of("topbar.brand")
	brand, drawn := control_rect(a, brand_id)
	if !testing.expect(t, drawn, "the brand button was not drawn") {return}
	brand_at := centre(brand)

	// A click opens the menu; a second click, Escape, a press elsewhere and Settings opening close it.
	click(a, brand_at)
	testing.expect(t, app.popup_is_open(a, brand_id), "a click on the brand did not open the menu")
	capture(t, a, "topbar_menu")
	click(a, brand_at)
	testing.expect(t, !app.popup_is_open(a, brand_id), "a second click on the brand did not close the menu")
	click(a, brand_at)
	key(a, .Escape)
	testing.expect(t, !app.popup_is_open(a, brand_id), "Escape did not close the menu")
	click(a, brand_at)
	// The window's bottom-left corner, in the gap around the islands, holds no control.
	click(a, {2, f32(a.height) - 2})
	testing.expect(t, !app.popup_is_open(a, brand_id), "a press elsewhere did not close the menu")
	click(a, brand_at)
	app.settings_open(a)
	pump(a, 2)
	testing.expect(t, !app.popup_is_open(a, brand_id), "Settings opening did not close the menu")
	key(a, .Escape)
	testing.expect(t, !app.modal_open(a), "Escape did not close Settings")

	// One popup is open at a time: opening the Filter popup closes the menu.
	filter_id := app.id_of("topbar.filter")
	filter, filter_drawn := control_rect(a, filter_id)
	if !testing.expect(t, filter_drawn, "the Filter button was not drawn") {return}
	click(a, brand_at)
	click(a, centre(filter))
	testing.expect(t, app.popup_is_open(a, filter_id), "a click on Filter did not open its popup")
	testing.expect(t, !app.popup_is_open(a, brand_id), "the Filter popup left the menu open")
	key(a, .Escape)
	testing.expect(t, !app.popup_is_open(a, filter_id), "Escape did not close the Filter popup")

	// Update, Restart, then Quit. A test build has no update.ps1 beside it.
	choose(t, a, brand_at, 0)
	testing.expect_value(t, a.overlays.toast_text, "Only an installed Clipmos updates itself")
	testing.expect(t, a.update.run == nil, "Update started an updater in a build that is not installed")
	testing.expect_value(t, a.run, host.Run.Running)

	choose(t, a, brand_at, 1)
	testing.expect_value(t, a.run, host.Run.Restart)
	testing.expect(t, !app.popup_is_open(a, brand_id), "Restart left the menu open")

	a.run = .Running
	choose(t, a, brand_at, 2)
	testing.expect_value(t, a.run, host.Run.Quit)
}

// Opens the brand menu at `brand_at` and clicks its row `row`.
@(private = "file")
choose :: proc(t: ^testing.T, a: ^app.App, brand_at: [2]f32, row: int) {
	click(a, brand_at)
	item, drawn := control_rect(a, app.id_of("topbar.menu.item", row))
	if !testing.expectf(t, drawn, "the menu's row %d was not drawn", row) {return}
	click(a, centre(item))
}

// Where the last frame drew control `id`.
@(private = "file")
control_rect :: proc(a: ^app.App, id: app.Id) -> (r: app.Rect, found: bool) {
	for region in a.ui.regions {
		if region.id == id {return region.rect, true}
	}
	return
}

@(private = "file")
centre :: proc(r: app.Rect) -> [2]f32 {
	return {r.x + r.width / 2, r.y + r.height / 2}
}

@(private = "file")
pump :: proc(a: ^app.App, frames: int) {
	for _ in 0 ..< frames {
		a.dirty = true
		app.app_tick(a)
		free_all(context.temp_allocator)
	}
}

// A left click at `at`, in window pixels, with a frame after the press and after the release.
@(private = "file")
click :: proc(a: ^app.App, at: [2]f32) {
	app.app_event(a, input.Mouse_Move_Event{window = a.window, x = i32(at.x), y = i32(at.y)})
	for pressed in ([2]bool{true, false}) {
		e := input.Mouse_Button_Event {
			window  = a.window,
			button  = .Left,
			pressed = pressed,
			x       = i32(at.x),
			y       = i32(at.y),
		}
		app.app_event(a, e)
		pump(a, 2)
	}
}

@(private = "file")
key :: proc(a: ^app.App, k: input.Key) {
	app.app_event(a, input.Key_Event{window = a.window, key = k, pressed = true})
	pump(a, 2)
}

// Renders one more frame and writes it as a PNG capture.
@(private = "file")
capture :: proc(t: ^testing.T, a: ^app.App, name: string) {
	app.app_frame(a)
	surface := host.surface_get(a.surface)
	if !testing.expectf(t, surface != nil, "%s: no surface", name) {return}
	bgra, err := render.surface_read_pixels(a.device, surface, context.allocator)
	defer delete(bgra)
	if !testing.expectf(t, err == .None, "%s: reading the frame failed: %v", name, err) {return}
	img, image_error := pixels.image_from_bgra(bgra, int(a.width), {0, 0, int(a.width), int(a.height)})
	if !testing.expectf(t, image_error == .None, "%s: converting the frame failed", name) {return}
	defer pixels.image_destroy(&img)
	path := fmt.tprintf("%s/%s.png", CAPTURES, name)
	testing.expectf(t, pixels.png_write(path, img) == .None, "%s: writing %s failed", name, path)
}
