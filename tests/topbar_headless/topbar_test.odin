#+build windows
package topbar_headless_test

import "core:testing"
import "cosmos:host"
import app "../../src"
import "../support/harness"

// Clipmos on the headless platform and WARP, on temporary folders without the recorder or the GSI server: the
// brand button opens the app menu, and a second click, Escape, a press elsewhere, Settings opening or the Filter
// popup opening closes it; its Update says a test build is not installed and starts nothing, and its Restart and
// Quit end the loop as a restart and a quit. The open menu is captured to build/test/captures/topbar_menu.png
// for review.

@(test)
brand_menu_restarts_and_quits :: proc(t: ^testing.T) {
	harness.run(t, run_menu)
}

@(private = "file")
run_menu :: proc(t: ^testing.T, h: ^harness.Rig) {
	if !harness.start(h) {return}
	a := h.app
	brand_id := app.id_of("topbar.brand")
	brand, drawn := harness.control(h, "topbar.brand")
	if !testing.expect(t, drawn, "the brand button was not drawn") {return}
	brand_at := harness.centre(brand)

	// A click opens the menu; a second click, Escape, a press elsewhere and Settings opening close it.
	harness.click(h, brand_at)
	testing.expect(t, app.popup_is_open(a, brand_id), "a click on the brand did not open the menu")
	harness.capture(h, "topbar_menu")
	harness.click(h, brand_at)
	testing.expect(t, !app.popup_is_open(a, brand_id), "a second click on the brand did not close the menu")
	harness.click(h, brand_at)
	harness.key(h, .Escape)
	testing.expect(t, !app.popup_is_open(a, brand_id), "Escape did not close the menu")
	harness.click(h, brand_at)
	// The window's bottom-left corner, in the gap around the islands, holds no control.
	harness.click(h, {2, f32(a.height) - 2})
	testing.expect(t, !app.popup_is_open(a, brand_id), "a press elsewhere did not close the menu")
	harness.click(h, brand_at)
	app.settings_open(a)
	harness.pump(h, 2)
	testing.expect(t, !app.popup_is_open(a, brand_id), "Settings opening did not close the menu")
	harness.key(h, .Escape)
	testing.expect(t, !app.modal_open(a), "Escape did not close Settings")
	check_settings_picker(t, h)

	// One popup is open at a time: opening the Filter popup closes the menu.
	filter_id := app.id_of("topbar.filter")
	harness.click(h, brand_at)
	if !harness.click_control(h, "topbar.filter") {return}
	testing.expect(t, app.popup_is_open(a, filter_id), "a click on Filter did not open its popup")
	testing.expect(t, !app.popup_is_open(a, brand_id), "the Filter popup left the menu open")
	harness.key(h, .Escape)
	testing.expect(t, !app.popup_is_open(a, filter_id), "Escape did not close the Filter popup")

	// Update, Restart, then Quit. A test build has no update.ps1 beside it.
	choose(h, brand_at, 0)
	testing.expect_value(t, harness.logged(h, "toast: Only an installed Clipmos updates itself"), 1)
	testing.expect(t, !app.update_running(a), "Update started an updater in a build that is not installed")
	testing.expect_value(t, a.run, host.Run.Running)

	choose(h, brand_at, 1)
	testing.expect_value(t, a.run, host.Run.Restart)
	testing.expect(t, !app.popup_is_open(a, brand_id), "Restart left the menu open")

	a.run = .Running
	choose(h, brand_at, 2)
	testing.expect_value(t, a.run, host.Run.Quit)
}

// The watched-games picker is one shared popup inside Settings: it owns Escape, keys, the wheel and outside
// presses without closing the panel, and choosing an executable edits the draft and closes only the picker.
@(private = "file")
check_settings_picker :: proc(t: ^testing.T, h: ^harness.Rig) {
	a := h.app
	anchor := app.games_menu_anchor()
	app.settings_open(a)
	harness.pump(h, 2)
	if !harness.click_control(h, "settings.watched_games", 1) {return}
	if !testing.expect(t, app.popup_is_open(a, anchor), "Add Running did not open the shared Settings popup") {return}

	watched, drawn := harness.control(h, "settings.watched_games")
	if !testing.expect(t, drawn, "the watched-games field was not drawn") {return}
	offset := a.settings.scroll.offset
	harness.wheel(h, harness.centre(watched), -1)
	testing.expect_value(t, a.settings.scroll.offset, offset)
	harness.key(h, .Arrow_Down)
	harness.key(h, .Space)
	harness.key(h, .Enter)
	testing.expect(t, app.popup_is_open(a, anchor), "keys escaped the picker or closed it")
	testing.expect(t, app.modal_open(a), "picker keys submitted Settings")
	harness.key(h, .Escape)
	testing.expect(t, !app.popup_is_open(a, anchor), "Escape left the Settings picker open")
	testing.expect(t, app.modal_open(a), "the picker's Escape also closed Settings")

	if !harness.click_control(h, "settings.watched_games", 1) {return}
	harness.click(h, {2, f32(a.height) - 2})
	testing.expect(t, !app.popup_is_open(a, anchor), "an outside press left the Settings picker open")
	testing.expect(t, app.modal_open(a), "the picker's outside press activated the Settings scrim")

	if !harness.click_control(h, "settings.watched_games", 1) {return}
	before_len := len(app.field_text(&a.settings.text[.Watched_Games]))
	if !harness.click_control(h, "settings.games_menu.preset", 0) {return}
	testing.expect(t, !app.popup_is_open(a, anchor), "choosing a game left the Settings picker open")
	testing.expect(t, len(app.field_text(&a.settings.text[.Watched_Games])) > before_len, "choosing a game did not append its executable")
	testing.expect(t, app.modal_open(a), "choosing a game closed Settings")
	harness.key(h, .Escape)
	testing.expect(t, !app.modal_open(a), "Escape did not close Settings after its picker closed")
}

// Opens the brand menu at `brand_at` and clicks its row `row`.
@(private = "file")
choose :: proc(h: ^harness.Rig, brand_at: [2]f32, row: int) {
	harness.click(h, brand_at)
	_ = harness.click_control(h, "topbar.menu.item", row)
}
