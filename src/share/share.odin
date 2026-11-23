#+build windows
/*
Copies for sharing: files put on the Windows clipboard as a file list (CF_HDROP), as Explorer's Copy
puts them, so a paste into Discord, a browser or Explorer takes the files themselves; and the clearing
of the temporary folder those copies live in.
*/
package share

import "core:log"
import "core:os"
import "core:strings"
import w "core:sys/windows"
import "core:time"

// The CF_HDROP header core:sys/windows lacks: where the file list starts, the drop point, whether that
// point is in the non-client area, and whether the list is UTF-16.
@(private)
DROPFILES :: struct {
	files: w.DWORD,
	pt:    w.POINT,
	nc:    w.BOOL,
	wide:  w.BOOL,
}

/*
A movable global memory block holding `paths` as CF_HDROP data: a DROPFILES header, then each path in
UTF-16 with its NUL, then one more NUL. Nil when `paths` is empty, a path is empty, holds a NUL or is
not UTF-8, or memory runs out. The caller owns the block until the clipboard takes it, and frees it
with GlobalFree otherwise.
*/
drop_files :: proc(paths: []string) -> w.HGLOBAL {
	if len(paths) == 0 {return nil}
	wide := make([][]u16, len(paths), context.temp_allocator)
	units := 1
	for path, i in paths {
		if strings.contains_rune(path, 0) {return nil}
		wide[i] = w.utf8_to_utf16(path, context.temp_allocator)
		if len(wide[i]) == 0 {return nil}
		units += len(wide[i]) + 1
	}
	// Zero-initialised, so every terminator is already in place.
	memory := w.HGLOBAL(w.GlobalAlloc(w.GHND, uint(size_of(DROPFILES) + units * size_of(u16))))
	if memory == nil {
		log.errorf("GlobalAlloc failed: %d", w.GetLastError())
		return nil
	}
	data := w.GlobalLock(memory)
	if data == nil {
		log.errorf("GlobalLock failed: %d", w.GetLastError())
		w.GlobalFree(rawptr(memory))
		return nil
	}
	header := (^DROPFILES)(data)
	header.files = size_of(DROPFILES)
	header.wide = true
	list := ([^]u16)(uintptr(data) + size_of(DROPFILES))
	at := 0
	for path in wide {
		copy(list[at:at + len(path)], path)
		at += len(path) + 1
	}
	w.GlobalUnlock(memory)
	return memory
}

/*
Puts `paths` on the clipboard as a file list owned by the window `owner` (an HWND), replacing what was
there. False, with the clipboard untouched, when there is no window or drop_files cannot build the
list; false after emptying it when Windows refuses the data.
*/
set_clipboard_files :: proc(owner: rawptr, paths: []string) -> bool {
	if owner == nil {return false}
	memory := drop_files(paths)
	if memory == nil {return false}
	if !open_clipboard(w.HWND(owner)) {
		w.GlobalFree(rawptr(memory))
		return false
	}
	defer if !w.CloseClipboard() {log.errorf("CloseClipboard failed: %d", w.GetLastError())}
	if !w.EmptyClipboard() {
		log.errorf("EmptyClipboard failed: %d", w.GetLastError())
		w.GlobalFree(rawptr(memory))
		return false
	}
	if w.SetClipboardData(w.CF_HDROP, w.HANDLE(memory)) == nil {
		log.errorf("SetClipboardData failed: %d", w.GetLastError())
		w.GlobalFree(rawptr(memory))
		return false
	}
	return true
}

/*
Deletes the files directly in `dir` last written before `before`, leaving folders alone. A file that
cannot be deleted, such as one an upload still has open, stays for a later prune; a missing `dir` is
nothing to do.
*/
prune :: proc(dir: string, before: time.Time) {
	entries, err := os.read_directory_by_path(dir, -1, context.temp_allocator)
	if err != nil {return}
	for entry in entries {
		if entry.type == .Directory || time.diff(entry.modification_time, before) <= 0 {continue}
		if remove_err := os.remove(entry.fullpath); remove_err != nil {
			log.warnf("could not delete the shared copy %s: %v", entry.name, remove_err)
		}
	}
}

// Opens the clipboard for `owner`, waiting up to 100 ms while clipboard viewers briefly hold it after a
// change.
@(private, require_results)
open_clipboard :: proc(owner: w.HWND) -> bool {
	for attempt in 0 ..< 21 {
		if w.OpenClipboard(owner) {return true}
		code := w.GetLastError()
		if code != w.ERROR_ACCESS_DENIED || attempt == 20 {
			log.errorf("OpenClipboard failed: %d", code)
			return false
		}
		w.Sleep(5)
	}
	return false
}
