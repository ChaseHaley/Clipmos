package main

import "core:log"
import "core:time"
import "cosmos:host"
import "cosmos:platform"

// The tray menu's command ids.
@(private = "file")
TRAY_OPEN :: 1
@(private = "file")
TRAY_AUTO_RECORD :: 2
@(private = "file")
TRAY_QUIT :: 3
// How long after a failed tray icon Clipmos tries again: at sign-in the taskbar may not be ready yet.
@(private = "file")
TRAY_RETRY :: 5 * time.Second

/*
The system tray icon, shown while minimize_to_tray is on: closing the window hides Clipmos there, where it
keeps recording, and the icon or its menu brings it back. Cosmos's tray menu has no checked items, so the
Auto-Record item names its state.
*/
Tray :: struct {
	shown:      bool,
	// Whether the menu was set since the icon appeared, and the Auto-Record state it names.
	menu_built: bool,
	menu_auto:  bool,
	// Whether the window is hidden in the tray; nothing draws meanwhile.
	hidden:     bool,
	// When an icon that failed to appear is tried again.
	retry_at:   time.Tick,
}

/*
Adds the tray icon at startup when the config asks for it. With `--minimized` Clipmos stays hidden in the
tray, or, with no icon, minimized on the taskbar; the window was created hidden, so it never flashes up. A
window kept hidden by App_Options.hidden gets no icon either. Otherwise the window shows with its first
frame (app_show).
*/
tray_start :: proc(a: ^App) {
	tray_sync(a, host.clock_now(&a.clock))
	if !a.options.minimized || a.options.hidden {return}
	if a.tray.shown {
		a.tray.hidden = true
	} else {
		platform.window_caption_action(&a.desktop, a.window, .Minimize)
		a.shown = true
	}
}

/*
Keeps the icon in step with the config each turn: added while minimize_to_tray is on (retried every
TRAY_RETRY after a failure), removed when it is turned off, and its menu rebuilt when Auto-Record changes.
*/
tray_sync :: proc(a: ^App, now: time.Tick) {
	t := &a.tray
	if !a.config.minimize_to_tray || a.options.hidden {
		if t.shown && platform.tray_destroy(&a.desktop) != .None {log.error("removing the tray icon failed")}
		t.shown = false
		t.retry_at = {}
		return
	}
	if !t.shown {
		if time.tick_diff(t.retry_at, now) < 0 {return}
		if err := platform.tray_create(&a.desktop, "Clipmos"); err != .None {
			log.errorf("adding the tray icon failed: %v", err)
			t.retry_at = time.tick_add(now, TRAY_RETRY)
			return
		}
		t.shown, t.menu_built = true, false
	}
	if t.menu_built && t.menu_auto == a.config.auto_record {return}
	t.menu_built, t.menu_auto = true, a.config.auto_record
	items := [?]platform.Tray_Menu_Item {
		{id = TRAY_OPEN, title = "Open Clipmos"},
		{id = TRAY_AUTO_RECORD, title = a.config.auto_record ? "Auto-Record: On" : "Auto-Record: Off"},
		{separator = true},
		{id = TRAY_QUIT, title = "Quit"},
	}
	if err := platform.tray_set_menu(&a.desktop, items[:]); err != .None {
		log.errorf("setting the tray menu failed: %v", err)
	}
}

/*
Answers the window's close button (or Alt+F4) with minimize_to_tray on: the players pause and the window
hides in the tray, or minimizes to the taskbar while the icon is missing, so recording goes on either way.
False when the setting is off and the caller quits.
*/
tray_close_request :: proc(a: ^App) -> bool {
	if !a.config.minimize_to_tray || a.options.hidden {return false}
	if !a.tray.shown {
		platform.window_caption_action(&a.desktop, a.window, .Minimize)
		return true
	}
	viewer_set_playing(a, false)
	editor_set_playing(a, false)
	if platform.window_hide(&a.desktop, a.window) != .None {
		log.error("hiding the window failed")
		return true
	}
	a.tray.hidden = true
	return true
}

// Shows the window again, as it was before it hid, restores it when minimized, and brings it to the front.
// A window that never drew, as after `--minimized`, waits for its first frame instead (app_show).
tray_show :: proc(a: ^App) {
	a.dirty = true
	if !a.shown {
		a.tray.hidden = false
		return
	}
	if a.tray.hidden {
		if platform.window_show_raised(&a.desktop, a.window) != .None {log.error("showing the window failed")}
		a.tray.hidden = false
	}
	// Windows may refuse the foreground to a process the user is not using; the window shows anyway.
	_ = platform.window_focus(&a.desktop, a.window)
}

// Runs a tray menu command: Open Clipmos, the Auto-Record toggle, or Quit, which shuts down as closing the
// window does with the tray off.
tray_menu_command :: proc(a: ^App, id: u32) {
	switch id {
	case TRAY_OPEN:
		tray_show(a)
	case TRAY_AUTO_RECORD:
		services_set_auto(a, !a.config.auto_record)
	case TRAY_QUIT:
		host.quit(&a.run)
	}
}
