#+build windows
package fsx

import "base:runtime"
import "core:crypto"
import "core:encoding/uuid"
import "core:os"
import "core:strings"
import w "core:sys/windows"
import "core:time"

@(private = "file")
REPLACE_ATTEMPTS :: 10

// The longest pause between two replace attempts; the pauses double from 10 ms up to it, so all ten
// attempts take about 650 ms of waiting.
@(private = "file")
REPLACE_BACKOFF_MAX :: 100 * time.Millisecond

// uuid.generate_v4 requires a cryptographic generator; callers (including tests) may use another kind.
uuid_v4 :: proc() -> uuid.Identifier {
	context.random_generator = crypto.random_generator()
	return uuid.generate_v4()
}

/*
Writes data to path so a crash or failure never leaves a half-written file: the data goes to
"<path>.tmp" first, which then replaces path. path's folder is created when missing. `wrote` tells a
failure to write the temporary file (false) from a failure to replace path with it (true); either way
the temporary file is removed and path keeps its old contents.

On Windows, antivirus scanners and the search indexer briefly open new and replaced files without
sharing delete access, which makes the replace fail with a sharing violation or access denied for a
few milliseconds. Those failures are retried with a short backoff, for under a second in all.
*/
@(require_results)
write_atomic :: proc(path: string, data: []u8) -> (ok: bool, wrote: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	// The folder usually exists already, which make_directory_all reports as an error; a real failure
	// shows up when the file is written.
	_ = os.make_directory_all(os.dir(path))
	temp_path := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	if os.write_entire_file(temp_path, data) != nil {
		_ = os.remove(temp_path)
		return false, false
	}

	temp_w := w.utf8_to_wstring(temp_path, context.temp_allocator)
	path_w := w.utf8_to_wstring(path, context.temp_allocator)
	backoff := 10 * time.Millisecond
	for attempt in 1 ..= REPLACE_ATTEMPTS {
		if w.MoveFileExW(temp_w, path_w, w.MOVEFILE_REPLACE_EXISTING | w.MOVEFILE_WRITE_THROUGH) {
			return true, true
		}
		switch w.GetLastError() {
		case w.ERROR_SHARING_VIOLATION, w.ERROR_ACCESS_DENIED, w.ERROR_LOCK_VIOLATION:
		case:
			_ = os.remove(temp_path)
			return false, true
		}
		if attempt < REPLACE_ATTEMPTS {
			time.sleep(backoff)
			backoff = min(backoff * 2, REPLACE_BACKOFF_MAX)
		}
	}
	_ = os.remove(temp_path)
	return false, true
}

// Allocated with the temp allocator.
normalize_dir :: proc(path: string) -> string {
	replaced, _ := strings.replace_all(strings.trim_space(path), "/", `\`, context.temp_allocator)
	return strings.trim_right(replaced, `\`)
}

// Ignores case, as Windows paths do.
add_unique :: proc(list: ^[dynamic]string, path: string) {
	if path == "" {return}
	for existing in list {
		if strings.equal_fold(existing, path) {return}
	}
	append(list, strings.clone(path, list.allocator))
}
