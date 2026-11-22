package main

import "core:fmt"
import "core:time"
import "cosmos:input"
import "cosmos:render"
import "cosmos:ui"

// What a menu row does: its payload.
Menu_Action :: enum u32 {
	None,
	Open,
	Export,
	Speed,
	Quit,
}

// The playback speeds the Speed submenu offers; a row's payload is its index.
SPEEDS :: [?]f32{0.5, 1, 2}
// The submenu's width in DIPs.
SPEED_MENU_WIDTH :: 160

// The right-click menu over the viewer, with its Playback speed submenu, which opens after the pointer
// rests on its row (ui.SUBMENU_DELAY) and stays while the pointer heads for it.
Context_Menu :: struct {
	menu:    ui.Menu,
	shown:   bool,
	submenu: ui.Submenu,
}

menu_init :: proc(m: ^Context_Menu) {
	ui.menu_init(&m.menu)
	ui.menu_init(&m.submenu.menu)
}

menu_destroy :: proc(m: ^Context_Menu) {
	ui.menu_destroy(&m.menu)
	ui.menu_destroy(&m.submenu.menu)
}

// Shows the menu with its top left at `point`.
menu_open :: proc(a: ^App, point: [2]f32) {
	m := &a.menu
	ui.menu_clear(&m.menu)
	add :: proc(m: ^ui.Menu, item: ui.Menu_Item) {_, _ = ui.menu_add(m, item)}
	add(
		&m.menu,
		{label = "Open videos…", shortcut = "Ctrl+O", enabled = true, payload = u32(Menu_Action.Open)},
	)
	add(
		&m.menu,
		{label = "Export clip…", shortcut = "Ctrl+S", enabled = true, payload = u32(Menu_Action.Export)},
	)
	add(&m.menu, {separator = true})
	add(&m.menu, {label = "Playback speed", enabled = true, submenu = true, payload = u32(Menu_Action.Speed)})
	add(&m.menu, {separator = true})
	add(&m.menu, {label = "Quit", enabled = true, payload = u32(Menu_Action.Quit)})
	ui.menu_anchor(&m.menu, point.x, point.y)
	ui.menu_select(&m.menu, -1)
	_ = ui.submenu_close(&m.submenu)
	m.shown = true
}

menu_close :: proc(a: ^App) {
	a.menu.shown = false
	_ = ui.submenu_close(&a.menu.submenu)
}

// Builds the speed rows into the submenu and hangs it beside row `row`.
@(private = "file")
speed_open :: proc(a: ^App, row: int, select_first: bool) {
	sub := &a.menu.submenu
	ui.menu_clear(&sub.menu)
	speeds := SPEEDS
	for speed, i in speeds {
		label := fmt.tprintf("%g×", speed)
		_, _ = ui.menu_add(&sub.menu, {label = label, enabled = true, checked = speed == a.speed, payload = u32(i)})
	}
	ui.submenu_place(
		sub,
		&a.menu.menu,
		row,
		SPEED_MENU_WIDTH,
		select_first,
		f32(a.width),
		f32(a.height),
		a.scale,
	)
}

// Opens the submenu the pointer has rested on long enough, and closes one an aim stopped short of.
menu_tick :: proc(a: ^App, now: time.Tick) {
	if !a.menu.shown {return}
	width, height := f32(a.width), f32(a.height)
	sub := &a.menu.submenu
	if row, due := ui.submenu_due(sub, &a.menu.menu, a.pointer, now, width, height, a.scale); due {
		speed_open(a, row, false)
		ui.submenu_aim(sub, &a.menu.menu, a.pointer, now, width, height, a.scale)
		return
	}
	_ = ui.submenu_tick(sub, now)
}

// The pointer moved over the menu: the submenu keeps it while it heads there, and the row under it is
// selected.
menu_hover :: proc(a: ^App, point: [2]f32, now: time.Tick) {
	if !a.menu.shown {return}
	width, height := f32(a.width), f32(a.height)
	keeps, _ := ui.submenu_hover(&a.menu.submenu, &a.menu.menu, point, now, width, height, a.scale)
	if keeps {return}
	ui.menu_select(&a.menu.menu, ui.menu_hit(&a.menu.menu, point.x, point.y, width, height, a.scale))
}

// A press while the menu shows: a row chooses, anywhere else closes the menu. True when the menu took it.
menu_press :: proc(a: ^App, e: input.Mouse_Button_Event) -> bool {
	if !a.menu.shown {return false}
	width, height := f32(a.width), f32(a.height)
	x, y := f32(e.x), f32(e.y)
	sub := &a.menu.submenu
	if ui.submenu_shown(sub) {
		if row := ui.menu_hit(&sub.menu, x, y, width, height, a.scale); row >= 0 {
			speed_choose(a, row)
			return true
		}
	}
	row := ui.menu_hit(&a.menu.menu, x, y, width, height, a.scale)
	if row < 0 {
		menu_close(a)
		return true
	}
	menu_choose(a, row)
	return true
}

// The menu's keys while it shows: the submenu's first, then the menu's own; Right on Playback speed opens
// the submenu at once. True when the menu took the key.
menu_key :: proc(a: ^App, e: input.Key_Event) -> bool {
	if !a.menu.shown {return false}
	sub := &a.menu.submenu
	switch ui.submenu_key(sub, e) {
	case .Taken:
		return true
	case .Chosen:
		speed_choose(a, ui.menu_selected(&sub.menu))
		return true
	case .Pass:
	}
	switch ui.menu_key(&a.menu.menu, e) {
	case .None:
		return false
	case .Changed:
	case .Chosen:
		menu_choose(a, ui.menu_selected(&a.menu.menu))
	case .Closed:
		menu_close(a)
	case .Submenu:
		speed_open(a, ui.menu_selected(&a.menu.menu), true)
	}
	return true
}

@(private = "file")
menu_choose :: proc(a: ^App, row: int) {
	item := a.menu.menu.items[row]
	if !item.enabled || item.separator {return}
	switch Menu_Action(item.payload) {
	case .None:
	case .Open:
		menu_close(a)
		app_open_videos(a)
	case .Export:
		menu_close(a)
		app_export(a)
	case .Speed:
		speed_open(a, row, true)
	case .Quit:
		menu_close(a)
		app_quit(a)
	}
}

@(private = "file")
speed_choose :: proc(a: ^App, row: int) {
	speeds := SPEEDS
	if row >= 0 && row < len(speeds) {a.speed = speeds[row]}
	menu_close(a)
}

// Draws the menu and its submenu over everything else.
menu_draw :: proc(a: ^App) -> render.Build_Status {
	if !a.menu.shown {return .Ok}
	width, height := f32(a.width), f32(a.height)
	if status := ui.menu_draw(&a.menu.menu, &a.list, &a.text, a.theme, width, height, a.scale, a.pointer);
	   status != .Ok {
		return status
	}
	if !ui.submenu_shown(&a.menu.submenu) {return .Ok}
	return ui.menu_draw(&a.menu.submenu.menu, &a.list, &a.text, a.theme, width, height, a.scale, a.pointer)
}
