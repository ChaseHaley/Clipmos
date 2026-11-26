package main

import win "core:sys/windows"
import "cosmos:platform"

foreign import comctl32 "system:Comctl32.lib"

// The smallest client area the Buffer view lays out in without overlap (spec-buffer-ui 2.5), in DIPs.
WINDOW_MIN_WIDTH :: 1120
WINDOW_MIN_HEIGHT :: 640

// The subclass's id among any others on the window.
@(private = "file")
WINDOW_MIN_SUBCLASS :: 0xC1135

@(private = "file", default_calling_convention = "system")
foreign comctl32 {
	RemoveWindowSubclass :: proc(
		hwnd: win.HWND,
		pfnSubclass: win.SUBCLASSPROC,
		uIdSubclass: win.UINT_PTR,
	) -> win.BOOL ---
}

// Keeps the window from being sized below the minimum client area. Cosmos has no minimum-size call, so
// Clipmos subclasses its window and answers WM_GETMINMAXINFO itself, scaled to the window's current DPI. The
// headless platform has no native window, so there this does nothing.
window_min_install :: proc(a: ^App) {
	when !platform.HEADLESS {
		hwnd := win.HWND(platform.window_native_handle(&a.desktop, a.window))
		if hwnd == nil {return}
		win.SetWindowSubclass(hwnd, window_min_proc, WINDOW_MIN_SUBCLASS, 0)
	}
}

// Takes the subclass off again before the window goes.
window_min_remove :: proc(a: ^App) {
	when !platform.HEADLESS {
		hwnd := win.HWND(platform.window_native_handle(&a.desktop, a.window))
		if hwnd == nil {return}
		_ = RemoveWindowSubclass(hwnd, window_min_proc, WINDOW_MIN_SUBCLASS)
	}
}

// Starts a native Win32 title-bar drag (Aero Snap, multi-monitor DPI) from an open topbar gap.
window_begin_drag :: proc(a: ^App) {
	when !platform.HEADLESS {
		hwnd := win.HWND(platform.window_native_handle(&a.desktop, a.window))
		if hwnd == nil {return}
		_ = win.ReleaseCapture()
		_ = win.SendMessageW(hwnd, win.WM_NCLBUTTONDOWN, win.HTCAPTION, 0)
	}
}

// Lets the window procedure fill the limits, then raises the minimum track size to the minimum client area
// at the window's DPI plus its frame.
@(private = "file")
window_min_proc :: proc "system" (
	hwnd: win.HWND,
	msg: win.UINT,
	wparam: win.WPARAM,
	lparam: win.LPARAM,
	_: win.UINT_PTR,
	_: win.DWORD_PTR,
) -> win.LRESULT {
	result := win.DefSubclassProc(hwnd, msg, wparam, lparam)
	if msg != win.WM_GETMINMAXINFO {return result}
	info := (^win.MINMAXINFO)(uintptr(lparam))
	dpi := win.GetDpiForWindow(hwnd)
	if dpi == 0 {dpi = 96}
	frame := win.RECT {
		right  = i32(WINDOW_MIN_WIDTH * dpi / 96),
		bottom = i32(WINDOW_MIN_HEIGHT * dpi / 96),
	}
	style := win.DWORD(win.GetWindowLongW(hwnd, win.GWL_STYLE))
	extended := win.DWORD(win.GetWindowLongW(hwnd, win.GWL_EXSTYLE))
	_ = win.AdjustWindowRectExForDpi(&frame, style, false, extended, dpi)
	info.ptMinTrackSize = {frame.right - frame.left, frame.bottom - frame.top}
	return result
}
