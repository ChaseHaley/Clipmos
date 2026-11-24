#+build windows
package process

import "base:runtime"
import "core:slice"
import "core:strings"
import w "core:sys/windows"

// The longest image path windowed_names reads, in UTF-16 units; long paths past it are skipped.
@(private = "file")
IMAGE_PATH_UNITS :: 32 * 1024

/*
The executable names (such as "cs2.exe", in their case on disk) of the processes that own a window the
user sees as an app: a visible, uncloaked, titled top-level window that has no owner and is not a tool
window. One name per process, in no particular order; processes the app may not query are left out. The
slice and every name are allocated with `allocator`; the scratch comes from context.temp_allocator.
*/
@(require_results)
windowed_names :: proc(allocator: runtime.Allocator) -> (names: []string, err: Error) {
	pids := make([dynamic]w.DWORD, context.temp_allocator)
	if !bool(w.EnumWindows(collect_window_pid, w.LPARAM(uintptr(&pids)))) {return nil, .Io}
	slice.sort(pids[:])
	list := make([dynamic]string, allocator)
	wide := make([]u16, IMAGE_PATH_UNITS, context.temp_allocator)
	for pid, i in pids {
		if i > 0 && pids[i - 1] == pid {continue}
		path := image_path(pid, wide) or_continue
		base := path[strings.last_index_byte(path, '\\') + 1:]
		name, alloc_err := strings.clone(base, allocator)
		if alloc_err != nil {
			for entry in list {delete(entry, allocator)}
			delete(list)
			return nil, .Io
		}
		append(&list, name)
	}
	return list[:], .None
}

// EnumWindows' callback: appends the process id of each app window (as windowed_names describes them) to
// the [dynamic]w.DWORD `param` points at.
@(private = "file")
collect_window_pid :: proc "system" (hwnd: w.HWND, param: w.LPARAM) -> w.BOOL {
	context = runtime.default_context()
	if !bool(w.IsWindowVisible(hwnd)) || w.GetWindow(hwnd, w.GW_OWNER) != nil {return true}
	if u32(w.GetWindowLongW(hwnd, w.GWL_EXSTYLE)) & w.WS_EX_TOOLWINDOW != 0 {return true}
	if w.GetWindowTextLengthW(hwnd) == 0 {return true}
	// Suspended Store apps and windows on other virtual desktops are visible but cloaked.
	cloaked: u32
	attribute := w.DWORD(w.DWMWINDOWATTRIBUTE.DWMWA_CLOAKED)
	result := w.DwmGetWindowAttribute(hwnd, attribute, &cloaked, size_of(cloaked))
	if result >= 0 && cloaked != 0 {return true}
	pid: w.DWORD
	if w.GetWindowThreadProcessId(hwnd, &pid) == 0 || pid == 0 {return true}
	append((^[dynamic]w.DWORD)(rawptr(uintptr(param))), pid)
	return true
}

// The full image path of process `pid`, decoded into context.temp_allocator through the scratch `wide`.
@(private = "file", require_results)
image_path :: proc(pid: w.DWORD, wide: []u16) -> (path: string, ok: bool) {
	handle := w.OpenProcess(w.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if handle == nil {return "", false}
	defer w.CloseHandle(handle)
	size := w.DWORD(len(wide))
	if !bool(QueryFullProcessImageNameW(handle, 0, raw_data(wide), &size)) {return "", false}
	decoded, err := w.utf16_to_utf8(wide[:size], context.temp_allocator)
	return decoded, err == nil && decoded != ""
}
