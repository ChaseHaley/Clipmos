package main

import win "core:sys/windows"
import "cosmos:platform"

// The Win32 calls Cosmos has no API for: the window's minimum size and multi-pill caption hit-testing.
// The headless platform gives windows no native handle, so there they do nothing.

foreign import comctl32 "system:Comctl32.lib"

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

// Installs Clipmos's window subclass for minimum track sizing (WM_GETMINMAXINFO) and native caption
// hit-testing (WM_NCHITTEST -> HTCAPTION in the open gaps between the floating topbar pills).
window_min_install :: proc(a: ^App) {
	hwnd := win.HWND(platform.window_native_handle(&a.desktop, a.window))
	if hwnd == nil {return}
	win.SetWindowSubclass(hwnd, window_min_proc, WINDOW_MIN_SUBCLASS, win.DWORD_PTR(uintptr(a)))
}

window_min_remove :: proc(a: ^App) {
	hwnd := win.HWND(platform.window_native_handle(&a.desktop, a.window))
	if hwnd == nil {return}
	_ = RemoveWindowSubclass(hwnd, window_min_proc, WINDOW_MIN_SUBCLASS)
}

// Answers WM_NCHITTEST with HTCAPTION over open topbar drag gaps (so Windows natively handles drag,
// Aero Snap, and double-click maximize/restore) and raises the minimum track size on WM_GETMINMAXINFO.
@(private = "file")
window_min_proc :: proc "system" (
	hwnd: win.HWND,
	msg: win.UINT,
	wparam: win.WPARAM,
	lparam: win.LPARAM,
	_: win.UINT_PTR,
	ref_data: win.DWORD_PTR,
) -> win.LRESULT {
	result := win.DefSubclassProc(hwnd, msg, wparam, lparam)
	if msg == win.WM_NCHITTEST && result == win.HTCLIENT {
		a := (^App)(uintptr(ref_data))
		pt := win.POINT {
			i32(cast(i16)u16(uintptr(lparam) & 0xffff)),
			i32(cast(i16)u16(uintptr(lparam) >> 16)),
		}
		if bool(win.ScreenToClient(hwnd, &pt)) && topbar_is_drag_point(a, f32(pt.x), f32(pt.y)) {
			return win.HTCAPTION
		}
		return result
	}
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
