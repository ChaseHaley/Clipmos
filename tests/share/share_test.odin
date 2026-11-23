#+build windows
package share_test

import "core:os"
import w "core:sys/windows"
import "core:testing"
import "core:time"
import "clipmos:share"

// The file list a copy puts on the clipboard, read back by the shell's own CF_HDROP reader, so what Discord
// or Explorer pastes is checked without touching the real clipboard.
@(test)
drop_files_reads_back_through_the_shell :: proc(t: ^testing.T) {
	paths := []string{`C:\Users\me\AppData\Local\Clipmos\clipboard\20261122_203000_Ünïcode ace.mp4`, `D:\x.mp4`}
	memory := share.drop_files(paths)
	if !testing.expect(t, memory != nil, "no CF_HDROP block") {return}
	defer w.GlobalFree(rawptr(memory))
	drop := w.HDROP(memory)
	count := w.DragQueryFileW(drop, 0xFFFFFFFF, nil, 0)
	if !testing.expect_value(t, count, w.UINT(len(paths))) {return}
	for want, i in paths {
		buf: [512]u16
		n := w.DragQueryFileW(drop, w.UINT(i), raw_data(buf[:]), len(buf))
		got, _ := w.utf16_to_utf8(buf[:n], context.temp_allocator)
		testing.expect_value(t, got, want)
	}
}

@(test)
drop_files_refuses_what_it_cannot_list :: proc(t: ^testing.T) {
	testing.expect(t, share.drop_files(nil) == nil, "an empty list made a block")
	testing.expect(t, share.drop_files({`C:\a.mp4`, ""}) == nil, "an empty path made a block")
	testing.expect(t, share.drop_files({"C:\\a\x00b.mp4"}) == nil, "a path holding NUL made a block")
}

// Only copies written before the cutoff go: a fresh copy may still be waiting to be pasted.
@(test)
prune_deletes_only_older_files :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "clipmos_share_*", context.temp_allocator)
	if !testing.expectf(t, err == nil, "temp folder: %v", err) {return}
	defer os.remove_all(dir)
	old, _ := os.join_path({dir, "old.mp4"}, context.temp_allocator)
	fresh, _ := os.join_path({dir, "fresh.mp4"}, context.temp_allocator)
	sub, _ := os.join_path({dir, "folder"}, context.temp_allocator)
	for path in ([]string{old, fresh}) {
		testing.expect_value(t, os.write_entire_file(path, []u8{1, 2, 3}), nil)
	}
	testing.expect_value(t, os.make_directory(sub), nil)
	now := time.now()
	two_hours_ago := time.time_add(now, -2 * time.Hour)
	testing.expect_value(t, os.change_times(old, two_hours_ago, two_hours_ago), nil)

	share.prune(dir, time.time_add(now, -time.Hour))
	testing.expect(t, !os.exists(old), "the old copy was kept")
	testing.expect(t, os.exists(fresh), "the fresh copy was deleted")
	testing.expect(t, os.is_directory(sub), "a folder was deleted")

	share.prune(`C:\no\such\clipmos\folder`, now)
}
