#+build windows
/*
Media for tests, made with FFmpeg and dated as OBS's split recording leaves its segments. `build.ps1 test`
puts the pinned FFmpeg first on PATH; an FFmpeg that cannot run fails the test that needs it. Generated
segments are kept in build/test/footage, one folder per kind, so each kind is encoded once and later tests
only date them.
*/
package footage

import "core:fmt"
import "core:os"
import "core:strings"
import w "core:sys/windows"
import "core:testing"
import "core:time"

foreign import kernel32 "system:kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	SetFileTime :: proc(file: w.HANDLE, creation, last_access, last_write: ^w.FILETIME) -> w.BOOL ---
}

// The Unix epoch in milliseconds after FILETIME's (1601-01-01).
@(private = "file")
UNIX_EPOCH_AS_FILETIME_MS :: 11_644_473_600_000

@(private = "file")
CACHE :: "build/test/footage"

// The marker a footage folder holds once every segment in it was written.
@(private = "file")
READY :: "ready"

/*
`segments` test-pattern segments of `secs` seconds at `fps`, named segment_1.mp4 on, with a tone of its own in
each when `tone`, and a keyframe every `keyint` frames as OBS records (0 leaves it to x264).
*/
Spec :: struct {
	segments: int,
	secs:     int,
	fps:      int,
	tone:     bool,
	keyint:   int,
}

// The wall clock in Unix milliseconds.
now_ms :: proc() -> i64 {
	return time.time_to_unix_nano(time.now()) / i64(time.Millisecond)
}

/*
The folder holding `spec`'s segments, generated when missing, each dated `spec.secs` after the one before from
`base_ms`, created then and modified at its end. The folder is allocated; false when FFmpeg failed, which the
test reports.
*/
@(require_results)
segments :: proc(t: ^testing.T, spec: Spec, base_ms: i64) -> (dir: string, ok: bool) {
	// A warm media cache must not turn a missing FFmpeg into a passing setup.
	if !ffmpeg(t, "-version") {return "", false}
	key := fmt.tprintf("%dx%ds_%dfps_%s_g%d", spec.segments, spec.secs, spec.fps, spec.tone ? "tone" : "mute",
		spec.keyint)
	dir, _ = os.join_path({CACHE, key}, context.allocator)
	ready, _ := os.join_path({dir, READY}, context.temp_allocator)
	if !os.exists(ready) {
		_ = os.remove_all(dir)
		if !testing.expect_value(t, os.make_directory_all(dir), nil) || !generate(t, spec, dir) ||
		   !testing.expect_value(t, os.write_entire_file(ready, nil), nil) {
			delete(dir)
			return "", false
		}
	}
	for i in 0 ..< spec.segments {
		created := base_ms + i64(i * spec.secs * 1000)
		if !set_times(t, segment_path(dir, i), created, created + i64(spec.secs * 1000)) {
			delete(dir)
			return "", false
		}
	}
	return dir, true
}

// The `i`th segment's path in `dir`, counting from 0; frame scratch.
segment_path :: proc(dir: string, i: int) -> string {
	return fmt.tprintf("%s/segment_%d.mp4", dir, i + 1)
}

@(private = "file")
generate :: proc(t: ^testing.T, spec: Spec, dir: string) -> bool {
	for i in 0 ..< spec.segments {
		args := make([dynamic]string, context.temp_allocator)
		append(&args, "-f", "lavfi", "-i", fmt.tprintf("testsrc2=size=320x180:rate=%d", spec.fps))
		if spec.tone {
			append(&args, "-f", "lavfi", "-i", fmt.tprintf("sine=frequency=%d:sample_rate=48000", 330 + 110 * i))
		}
		append(&args, "-t", fmt.tprintf("%d", spec.secs), "-pix_fmt", "yuv420p")
		append(&args, "-c:v", "libx264", "-preset", "ultrafast")
		if spec.keyint > 0 {
			gop := fmt.tprintf("%d", spec.keyint)
			append(&args, "-g", gop, "-keyint_min", gop, "-sc_threshold", "0")
		}
		if spec.tone {append(&args, "-c:a", "aac")}
		append(&args, segment_path(dir, i))
		if !ffmpeg(t, ..args[:]) {return false}
	}
	return true
}

// Runs FFmpeg quietly with `args`, overwriting its output; a run that cannot start or fails fails the test.
ffmpeg :: proc(t: ^testing.T, args: ..string) -> bool {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, "ffmpeg", "-hide_banner", "-loglevel", "error", "-y")
	append(&command, ..args)
	state, stdout, stderr, exec_error := os.process_exec({command = command[:]}, context.allocator)
	defer delete(stdout)
	defer delete(stderr)
	ran := exec_error == nil
	if !testing.expectf(t, ran, "FFmpeg could not run (%v); build.ps1 test puts it on PATH", exec_error) {
		return false
	}
	shown := strings.join(args, " ", context.temp_allocator)
	return testing.expectf(t, state.exit_code == 0, "ffmpeg %s failed: %s", shown, string(stderr))
}

// Sets a file's creation and modified times, in Unix milliseconds.
set_times :: proc(t: ^testing.T, path: string, created_ms, modified_ms: i64) -> bool {
	handle := w.CreateFileW(
		w.utf8_to_wstring(path, context.temp_allocator),
		w.FILE_WRITE_ATTRIBUTES,
		w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE,
		nil,
		w.OPEN_EXISTING,
		w.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	if !testing.expectf(t, handle != w.INVALID_HANDLE_VALUE, "could not open %s", path) {return false}
	defer w.CloseHandle(handle)
	creation, last_write := file_time(created_ms), file_time(modified_ms)
	return testing.expectf(t, bool(SetFileTime(handle, &creation, nil, &last_write)), "could not date %s", path)
}

@(private = "file")
file_time :: proc(ms: i64) -> w.FILETIME {
	ticks := u64(ms + UNIX_EPOCH_AS_FILETIME_MS) * 10_000
	return {dwLowDateTime = w.DWORD(ticks & 0xFFFF_FFFF), dwHighDateTime = w.DWORD(ticks >> 32)}
}
