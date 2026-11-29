#+build windows
package tray_headless_test

import "core:os"
import "core:testing"
import "core:thread"
import "clipmos:config"
import "cosmos:host"
import "cosmos:platform"
import app "../../src"

// Clipmos on the headless platform and WARP, started as the Run value starts it (`--minimized`), on
// temporary folders without the recorder or the GSI server: the tray icon, hiding to it on close, showing
// from it, its Auto-Record item and Quit. The headless platform records the icon and its menu; no real tray
// icon or window appears.

@(test)
minimized_start_hides_to_the_tray_and_comes_back :: proc(t: ^testing.T) {
	root, temp_error := os.make_directory_temp("", "clipmos-tray-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(root)
	defer {_ = os.remove_all(root)}
	// The app runs on a thread of its own, as in tests/app_headless (render setup may raise C++ exceptions).
	worker := thread.create_and_start_with_poly_data2(t, root, run_tray, context)
	thread.join(worker)
	thread.destroy(worker)
}

@(test)
tray_off_closes_and_minimizes_to_the_taskbar :: proc(t: ^testing.T) {
	root, temp_error := os.make_directory_temp("", "clipmos-tray-off-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(root)
	defer {_ = os.remove_all(root)}
	worker := thread.create_and_start_with_poly_data2(t, root, run_tray_off, context)
	thread.join(worker)
	thread.destroy(worker)
}

// Paths under `root`'s data and videos folders, allocated; app_init takes ownership of them.
@(private = "file")
paths_under :: proc(root: string) -> config.Paths {
	data, _ := os.join_path({root, "data"}, context.temp_allocator)
	videos, _ := os.join_path({root, "videos"}, context.temp_allocator)
	return config.paths_at(data, videos)
}

@(private = "file")
pump :: proc(a: ^app.App, frames: int) {
	for _ in 0 ..< frames {
		app.app_tick(a)
		free_all(context.temp_allocator)
	}
}

// The id of the recorded tray menu item titled `title`, 0 when there is none.
@(private = "file")
menu_id :: proc(a: ^app.App, title: string) -> u32 {
	for item in a.desktop.record.tray_menu {
		if item.title == title {return item.id}
	}
	return 0
}

@(private = "file")
run_tray :: proc(t: ^testing.T, root: string) {
	a := new(app.App)
	defer free(a)
	options := app.App_Options {
		paths     = paths_under(root),
		minimized = true,
		silent    = true,
		app_id    = app.TEST_APP_ID,
	}
	started := app.app_init(a, .Warp, options)
	defer app.app_destroy(a)
	if !testing.expect(t, started, "Clipmos did not start") {return}
	pump(a, 3)

	// Started hidden in the tray, with its menu.
	testing.expect(t, a.desktop.record.tray_shown, "no tray icon")
	testing.expect_value(t, a.desktop.record.tray_tooltip, "Clipmos")
	testing.expect(t, !app.tray_drawable(a), "the window is not hidden in the tray")
	testing.expect(t, !platform.window_is_focused(&a.desktop, a.window), "the hidden window has focus")
	titles := [?]string{"Open Clipmos", "Auto-Record: On", "", "Quit"}
	if testing.expect_value(t, len(a.desktop.record.tray_menu), len(titles)) {
		for item, i in a.desktop.record.tray_menu {
			testing.expect_value(t, item.title, titles[i])
			testing.expect_value(t, item.separator, i == 2)
		}
	}

	// A click on the icon shows and focuses the window.
	app.app_event(a, platform.Tray_Event{})
	pump(a, 2)
	testing.expect(t, app.tray_drawable(a), "the icon click left the window hidden")
	testing.expect(t, platform.window_is_focused(&a.desktop, a.window), "the shown window has no focus")

	// Closing hides it again and Clipmos keeps running.
	app.app_event(a, platform.Close_Request_Event{a.window})
	pump(a, 2)
	testing.expect(t, host.running(a.run), "closing quit Clipmos")
	testing.expect(t, !app.tray_drawable(a), "closing did not hide the window in the tray")
	testing.expect(t, !platform.window_is_focused(&a.desktop, a.window), "the hidden window has focus")

	// Open Clipmos shows it.
	app.app_event(a, platform.Tray_Menu_Event{menu_id(a, "Open Clipmos")})
	testing.expect(t, app.tray_drawable(a), "Open Clipmos left the window hidden")
	focused := platform.window_is_focused(&a.desktop, a.window)
	testing.expect(t, focused, "Open Clipmos did not focus the window")

	// Auto-Record toggles and the menu names the new state.
	app.app_event(a, platform.Tray_Menu_Event{menu_id(a, "Auto-Record: On")})
	pump(a, 1)
	testing.expect(t, !a.config.auto_record, "Auto-Record did not turn off")
	testing.expect(t, menu_id(a, "Auto-Record: Off") != 0, "the menu does not show Auto-Record: Off")

	// A second launch asks the primary to show itself; hidden in the tray, it comes back.
	app.app_event(a, platform.Close_Request_Event{a.window})
	app.app_event(a, platform.Activate_Request_Event{})
	testing.expect(t, app.tray_drawable(a), "a second launch left the window hidden")

	// Quit ends the loop.
	app.app_event(a, platform.Tray_Menu_Event{menu_id(a, "Quit")})
	testing.expect(t, !host.running(a.run), "Quit did not stop Clipmos")
}

@(private = "file")
run_tray_off :: proc(t: ^testing.T, root: string) {
	paths := paths_under(root)
	c := config.config_default(paths, context.temp_allocator)
	c.minimize_to_tray = false
	message, saved := config.config_save(c, paths)
	if !testing.expectf(t, saved, "saving the config failed: %s", message) {
		config.paths_destroy(&paths)
		return
	}

	a := new(app.App)
	defer free(a)
	started := app.app_init(a, .Warp, {paths = paths, minimized = true, silent = true, app_id = app.TEST_APP_ID})
	defer app.app_destroy(a)
	if !testing.expect(t, started, "Clipmos did not start") {return}
	pump(a, 3)

	// Without the tray, --minimized leaves the window minimized on the taskbar.
	testing.expect(t, !a.desktop.record.tray_shown, "a tray icon with the tray turned off")
	testing.expect(t, app.tray_drawable(a), "the window is hidden in a tray that is off")
	testing.expect_value(t, a.width, 0)

	// Applying the setting on adds the icon; applying it off removes it.
	set_tray(t, a, true)
	testing.expect(t, a.desktop.record.tray_shown, "turning the tray on added no icon")
	set_tray(t, a, false)
	testing.expect(t, !a.desktop.record.tray_shown, "turning the tray off left the icon")

	// Closing quits, as before the tray existed.
	app.app_event(a, platform.Close_Request_Event{a.window})
	testing.expect(t, !host.running(a.run), "closing with the tray off did not quit")
}

// Applies the config with minimize_to_tray set to `on`, as Settings does.
@(private = "file")
set_tray :: proc(t: ^testing.T, a: ^app.App, on: bool) {
	c := config.config_clone(a.config, context.temp_allocator)
	c.minimize_to_tray = on
	message, ok := app.services_apply_config(a, c)
	testing.expectf(t, ok, "applying the config failed: %s", message)
}
