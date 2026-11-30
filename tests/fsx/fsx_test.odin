package fsx_test

import "core:encoding/uuid"
import "core:os"
import "core:strings"
import w "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"
import "clipmos:fsx"

@(test)
test_uuid_v4_uses_system_entropy :: proc(t: ^testing.T) {
	buf: [uuid.EXPECTED_LENGTH]u8
	id := uuid.to_string_buffer(fsx.uuid_v4(), buf[:])
	testing.expect_value(t, len(id), uuid.EXPECTED_LENGTH)
	testing.expect_value(t, id[14], u8('4'))
	testing.expect(t, id[19] == '8' || id[19] == '9' || id[19] == 'a' || id[19] == 'b')
}

// A scratch directory under the system temp folder, removed with its contents when the test ends.
@(private = "file")
temp_dir :: proc(t: ^testing.T) -> string {
	dir, err := os.make_directory_temp("", "clipmos_fsx_*", context.allocator)
	testing.expect(t, err == nil, "could not create the temp dir")
	testing.cleanup(t, proc(user: rawptr) {
		path := (^string)(user)
		_ = os.remove_all(path^)
		delete(path^)
		free(path)
	}, new_clone(dir))
	return dir
}

// Expects path to hold exactly want.
@(private = "file")
expect_contents :: proc(t: ^testing.T, path, want: string, loc := #caller_location) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if testing.expectf(t, err == nil, "could not read %s: %v", path, err, loc = loc) {
		testing.expect_value(t, string(data), want, loc = loc)
	}
}

// Opens path for reading while sharing read and write access but not delete, as an antivirus scanner
// does, so it cannot be replaced while the handle is open.
@(private = "file")
lock_file :: proc(t: ^testing.T, path: string) -> (handle: w.HANDLE, ok: bool) {
	handle = w.CreateFileW(
		w.utf8_to_wstring(path, context.temp_allocator),
		w.GENERIC_READ,
		w.FILE_SHARE_READ | w.FILE_SHARE_WRITE,
		nil,
		w.OPEN_EXISTING,
		w.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	ok = testing.expectf(t, handle != w.INVALID_HANDLE_VALUE, "could not open %s: %d", path, w.GetLastError())
	return
}

@(test)
test_write_creates_folder_and_replaces :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	path := strings.concatenate({dir, `\sub\folder\file.json`}, context.temp_allocator)
	temp_path := strings.concatenate({path, ".tmp"}, context.temp_allocator)

	ok, wrote := fsx.write_atomic(path, transmute([]u8)string("first"))
	testing.expect(t, ok && wrote, "the first write failed")
	expect_contents(t, path, "first")
	testing.expect(t, !os.exists(temp_path), "the temporary file was left behind")

	ok, wrote = fsx.write_atomic(path, transmute([]u8)string("second, longer"))
	testing.expect(t, ok && wrote, "the replacing write failed")
	expect_contents(t, path, "second, longer")
	testing.expect(t, !os.exists(temp_path), "the temporary file was left behind")
}

@(test)
test_replace_waits_out_a_brief_lock :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	path := strings.concatenate({dir, `\file.json`}, context.temp_allocator)
	if ok, _ := fsx.write_atomic(path, transmute([]u8)string("old")); !testing.expect(t, ok, "setup failed") {
		return
	}
	handle, locked := lock_file(t, path)
	if !locked {
		return
	}
	// Another thread holds the file for 150 ms, then lets go, as a scanner would.
	release := thread.create_and_start_with_poly_data(handle, proc(handle: w.HANDLE) {
		time.sleep(150 * time.Millisecond)
		w.CloseHandle(handle)
	})
	ok, wrote := fsx.write_atomic(path, transmute([]u8)string("new"))
	thread.join(release)
	thread.destroy(release)

	testing.expect(t, ok && wrote, "the write did not wait out the lock")
	expect_contents(t, path, "new")
	testing.expect(t, !os.exists(strings.concatenate({path, ".tmp"}, context.temp_allocator)))
}

@(test)
test_replace_gives_up_on_a_lasting_lock :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	path := strings.concatenate({dir, `\file.json`}, context.temp_allocator)
	if ok, _ := fsx.write_atomic(path, transmute([]u8)string("old")); !testing.expect(t, ok, "setup failed") {
		return
	}
	handle, locked := lock_file(t, path)
	if !locked {
		return
	}

	start := time.tick_now()
	ok, wrote := fsx.write_atomic(path, transmute([]u8)string("new"))
	elapsed := time.tick_since(start)
	w.CloseHandle(handle)

	testing.expect(t, !ok, "the write claims to have replaced a locked file")
	testing.expect(t, wrote, "the temporary file should have been written")
	// The retries wait about 650 ms in all; the bound only tells giving up from waiting on the lock.
	testing.expectf(t, elapsed < 10 * time.Second, "gave up only after %v", elapsed)
	expect_contents(t, path, "old")
	testing.expect(t, !os.exists(strings.concatenate({path, ".tmp"}, context.temp_allocator)))
}
