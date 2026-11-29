#+build windows
package buffer_test

import "core:fmt"
import "core:os"
import "core:strings"
import w "core:sys/windows"
import "core:testing"
import "core:time"
import "clipmos:buffer"
import "clipmos:process"

// Every test works in a temporary folder of its own and sets each file's creation and modified times
// explicitly, so ordering, durations and the active rule do not depend on when the test runs. Files that
// need a real duration are tiny MP4s made with ffmpeg; the rest are zero-filled files ffprobe rejects.

foreign import kernel32 "system:kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	SetFileTime :: proc(file: w.HANDLE, creation, last_access, last_write: ^w.FILETIME) -> w.BOOL ---
}

// A fixed point in time the tests build file times around (2023-11-14, UTC).
@(private = "file")
T :: i64(1_700_000_000_000)

// The length of the MP4s make_media writes.
@(private = "file")
MEDIA_SECS :: 2.0

// A scratch folder, and a probe cache over tools resolved without a tools folder (the app's folder, then
// PATH), so no test reads the user's own.
@(private = "file")
Fixture :: struct {
	dir:   string,
	tools: ^process.Tools,
	cache: buffer.Probe_Cache,
}

@(private = "file")
fixture_make :: proc(t: ^testing.T) -> (f: Fixture, ok: bool) {
	dir, err := os.make_directory_temp("", "clipmos_buffer_test_*", context.allocator)
	if !testing.expectf(t, err == nil, "could not make a temp folder: %v", err) {return {}, false}
	f = Fixture {
		dir   = dir,
		tools = new(process.Tools),
	}
	process.tools_init(f.tools, "")
	buffer.cache_init(&f.cache, f.tools)
	return f, true
}

@(private = "file")
fixture_destroy :: proc(f: ^Fixture) {
	buffer.cache_destroy(&f.cache)
	process.tools_destroy(f.tools)
	free(f.tools)
	_ = os.remove_all(f.dir)
	delete(f.dir)
}

// Whether cache_save writes the cache, which it does only when the cache changed since it was last saved.
@(private = "file")
cache_saves :: proc(f: ^Fixture) -> bool {
	path := path_in(f.dir, "probe_cache.json")
	buffer.cache_save(&f.cache, path)
	return os.remove(path) == nil
}

// The path of `name` in `dir`, allocated with the temp allocator.
@(private = "file")
path_in :: proc(dir, name: string) -> string {
	return strings.concatenate({dir, `\`, name}, context.temp_allocator)
}

// A Win32 file time for Unix milliseconds.
@(private = "file")
file_time :: proc(ms: i64) -> w.FILETIME {
	ticks := u64(ms + 11_644_473_600_000) * 10_000
	return {dwLowDateTime = w.DWORD(ticks & 0xFFFF_FFFF), dwHighDateTime = w.DWORD(ticks >> 32)}
}

// Sets a file's creation and modified times, in Unix milliseconds.
@(private = "file")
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
	return testing.expectf(t, bool(SetFileTime(handle, &creation, nil, &last_write)), "could not time %s", path)
}

// Writes `size` zero bytes as `name` in `dir` with the given times.
@(private = "file")
write_plain :: proc(t: ^testing.T, dir, name: string, size: int, created_ms, modified_ms: i64) -> bool {
	path := path_in(dir, name)
	data := make([]u8, size, context.temp_allocator)
	err := os.write_entire_file(path, data)
	if !testing.expectf(t, err == nil, "could not write %s: %v", path, err) {return false}
	return set_times(t, path, created_ms, modified_ms)
}

// Writes a MEDIA_SECS-long MP4 with video and audio as `name` in `dir` with the given times.
@(private = "file")
make_media :: proc(t: ^testing.T, dir, name: string, created_ms, modified_ms: i64) -> bool {
	path := path_in(dir, name)
	argv := []string {
		"ffmpeg",
		"-y",
		"-v",
		"error",
		"-f",
		"lavfi",
		"-i",
		"testsrc2=size=160x90:rate=15",
		"-f",
		"lavfi",
		"-i",
		"sine=frequency=440",
		"-t",
		"2",
		"-c:v",
		"libx264",
		"-preset",
		"ultrafast",
		"-c:a",
		"aac",
		"-shortest",
		path,
	}
	result, err := process.run(argv, {timeout = 60 * time.Second}, context.allocator)
	defer {
		delete(result.stdout)
		delete(result.stderr)
	}
	if !testing.expectf(t, err == .None && result.exit_code == 0, "ffmpeg failed: %v %s", err, result.stderr) {
		return false
	}
	return set_times(t, path, created_ms, modified_ms)
}

@(private = "file")
expect_near :: proc(t: ^testing.T, got, want, tolerance: f64, loc := #caller_location) -> bool {
	return testing.expectf(t, abs(got - want) <= tolerance, "got %v, want %v", got, want, loc = loc)
}

@(test)
scan_keeps_only_large_video_files_directly_in_the_folder :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	ok = write_plain(t, f.dir, "a.mp4", 2048, T, T + 5000)
	ok = ok && write_plain(t, f.dir, "b.MKV", 2048, T + 1000, T + 6000)
	ok = ok && write_plain(t, f.dir, "c.webm", 1024, T + 2000, T + 7000)
	ok = ok && write_plain(t, f.dir, "d.mp4", 1023, T + 3000, T + 8000)
	ok = ok && write_plain(t, f.dir, "e.txt", 4096, T + 4000, T + 9000)
	ok = ok && write_plain(t, f.dir, "noext", 4096, T + 4000, T + 9000)
	ok = ok && write_plain(t, f.dir, ".mp4", 4096, T + 4000, T + 9000)
	// A folder named like a video, and a video inside it, are both ignored: the scan is not recursive.
	folder := path_in(f.dir, "f.mp4")
	ok = ok && testing.expect(t, os.make_directory(folder) == nil, "could not make a folder")
	ok = ok && write_plain(t, folder, "g.mp4", 4096, T + 4000, T + 9000)
	if !ok {return}

	summary := buffer.scan(f.dir, &f.cache, false, T + 100_000)
	defer buffer.summary_destroy(&summary)
	if !testing.expect_value(t, len(summary.segments), 3) {return}
	testing.expect_value(t, summary.segments[0].filename, "a.mp4")
	testing.expect_value(t, summary.segments[1].filename, "b.MKV")
	testing.expect_value(t, summary.segments[2].filename, "c.webm")
	testing.expect_value(t, summary.segments[0].path, path_in(f.dir, "a.mp4"))
	testing.expect_value(t, summary.segments[2].size, 1024)
	testing.expect_value(t, summary.total_size, 2048 + 2048 + 1024)
}

@(test)
scan_orders_by_creation_then_name_and_falls_back_to_file_times :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	ok = write_plain(t, f.dir, "z.mp4", 2048, T, T + 5000)
	// Modified only 500 ms after creation: the duration is still at least a second.
	ok = ok && write_plain(t, f.dir, "m.mp4", 2048, T, T + 500)
	ok = ok && write_plain(t, f.dir, "a.mp4", 2048, T + 60_000, T + 62_500)
	if !ok {return}

	summary := buffer.scan(f.dir, &f.cache, false, T + 100_000)
	defer buffer.summary_destroy(&summary)
	if !testing.expect_value(t, len(summary.segments), 3) {return}
	m, z, a := summary.segments[0], summary.segments[1], summary.segments[2]
	testing.expect_value(t, m.filename, "m.mp4")
	testing.expect_value(t, z.filename, "z.mp4")
	testing.expect_value(t, a.filename, "a.mp4")
	testing.expect_value(t, m.created_ms, T)
	testing.expect_value(t, m.modified_ms, T + 500)
	testing.expect_value(t, m.duration_secs, 1.0)
	testing.expect_value(t, z.duration_secs, 5.0)
	testing.expect_value(t, a.duration_secs, 2.5)
	testing.expect_value(t, m.start_ms, T)
	testing.expect_value(t, m.end_ms, T + 1000)
	testing.expect_value(t, z.end_ms, T + 5000)
	testing.expect_value(t, a.start_ms, T + 60_000)
	testing.expect_value(t, a.end_ms, T + 62_500)
	for segment in summary.segments {testing.expect(t, !segment.is_active, "nothing is active")}
	testing.expect_value(t, summary.total_duration_secs, 8.5)
	testing.expect_value(t, summary.oldest_ms, T)
	testing.expect_value(t, summary.newest_ms, T + 62_500)
}

@(test)
scan_of_an_empty_folder_creates_it :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	dir := path_in(f.dir, `buffer\nested`)
	summary := buffer.scan(dir, &f.cache, true, T)
	defer buffer.summary_destroy(&summary)
	testing.expect_value(t, len(summary.segments), 0)
	testing.expect_value(t, summary.total_duration_secs, 0)
	testing.expect(t, os.is_directory(dir), "the buffer folder was not created")
}

@(test)
failed_probes_are_cached_until_the_file_changes :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	if !write_plain(t, f.dir, "broken.mp4", 2048, T, T + 3000) {return}

	summary := buffer.scan(f.dir, &f.cache, false, T + 100_000)
	buffer.summary_destroy(&summary)
	info, cached := buffer.cache_get(&f.cache, "broken.mp4", 2048, T + 3000)
	testing.expect(t, cached, "the failed probe was not cached")
	testing.expect_value(t, info.duration_secs, 0)
	testing.expect(t, cache_saves(&f), "a new entry is saved")

	// The same name with another modified time is a different file to the cache.
	if !set_times(t, path_in(f.dir, "broken.mp4"), T, T + 4000) {return}
	_, cached = buffer.cache_get(&f.cache, "broken.mp4", 2048, T + 4000)
	testing.expect(t, !cached, "a changed file must not hit the old entry")
	summary = buffer.scan(f.dir, &f.cache, false, T + 100_000)
	defer buffer.summary_destroy(&summary)
	if testing.expect_value(t, len(summary.segments), 1) {
		testing.expect_value(t, summary.segments[0].duration_secs, 4.0)
	}
	_, cached = buffer.cache_get(&f.cache, "broken.mp4", 2048, T + 4000)
	testing.expect(t, cached, "the changed file was not probed and cached")
}

// The recorder's first snapshot must not wait for ffprobe: a file the cache lacks takes its file times.
@(test)
a_scan_without_probing_leaves_misses_to_the_next_scan :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	if !make_media(t, f.dir, "clip.mp4", T, T + 9000) {return}

	summary := buffer.scan(f.dir, &f.cache, false, T + 100_000, probe = false)
	defer buffer.summary_destroy(&summary)
	if testing.expect_value(t, len(summary.segments), 1) {
		testing.expect_value(t, summary.segments[0].duration_secs, 9.0)
	}
	_, cached := buffer.cache_get(&f.cache, "clip.mp4", summary.segments[0].size, T + 9000)
	testing.expect(t, !cached, "a scan without probing must not probe")
	testing.expect(t, !cache_saves(&f), "a scan without probing must not change the cache")
}

@(test)
finished_segments_are_probed_once :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	if !make_media(t, f.dir, "clip.mp4", T, T + 9000) {return}

	summary := buffer.scan(f.dir, &f.cache, false, T + 100_000)
	if !testing.expect_value(t, len(summary.segments), 1) {
		buffer.summary_destroy(&summary)
		return
	}
	segment := summary.segments[0]
	expect_near(t, segment.duration_secs, MEDIA_SECS, 0.2)
	info, cached := buffer.cache_get(&f.cache, "clip.mp4", segment.size, segment.modified_ms)
	testing.expect(t, cached, "the probe was not cached")
	testing.expect_value(t, info.duration_secs, segment.duration_secs)
	testing.expect(t, segment.streams.known && segment.streams.has_audio, "the scan did not read the streams")
	buffer.summary_destroy(&summary)

	// A planted duration proves the next scan reads the cache instead of running ffprobe again.
	buffer.cache_put(&f.cache, "clip.mp4", segment.size, segment.modified_ms, {duration_secs = 42})
	summary = buffer.scan(f.dir, &f.cache, false, T + 100_000)
	defer buffer.summary_destroy(&summary)
	if testing.expect_value(t, len(summary.segments), 1) {
		testing.expect_value(t, summary.segments[0].duration_secs, 42.0)
		testing.expect_value(t, summary.segments[0].end_ms, T + 42_000)
	}
}

@(test)
probe_reads_media_and_rejects_other_files :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	ok = make_media(t, f.dir, "clip.mp4", T, T)
	ok = ok && write_plain(t, f.dir, "zeros.mp4", 4096, T, T)
	if !ok {return}
	info, probed := buffer.probe(f.tools, path_in(f.dir, "clip.mp4"))
	testing.expect(t, probed, "the MP4 was not probed")
	expect_near(t, info.duration_secs, MEDIA_SECS, 0.2)
	s := info.streams
	testing.expect(t, s.known && s.has_audio, "the MP4's audio was not found")
	testing.expectf(t, s.width == 160 && s.height == 90, "the picture is %dx%d", s.width, s.height)
	testing.expectf(t, s.rate_num == 15 && s.rate_den == 1, "the rate is %d/%d", s.rate_num, s.rate_den)
	expect_near(t, s.video_secs, MEDIA_SECS, 0.2)
	_, probed = buffer.probe(f.tools, path_in(f.dir, "zeros.mp4"))
	testing.expect(t, !probed, "a file of zeros cannot be probed")
	_, probed = buffer.probe(f.tools, path_in(f.dir, "missing.mp4"))
	testing.expect(t, !probed, "a missing file cannot be probed")
}

@(test)
the_active_segment_grows_with_the_wall_clock :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	now := T + 100_000
	ok = write_plain(t, f.dir, "old.mp4", 2048, T, T + 60_000)
	ok = ok && make_media(t, f.dir, "live.mp4", now - 30_000, now - 1000)
	if !ok {return}

	{
		// Recording, and written a second ago: active, and 30 s long by the wall clock, not the 2 s on disk.
		summary := buffer.scan(f.dir, &f.cache, true, now)
		defer buffer.summary_destroy(&summary)
		if !testing.expect_value(t, len(summary.segments), 2) {return}
		old, live := summary.segments[0], summary.segments[1]
		testing.expect(t, !old.is_active, "only the newest segment can be active")
		testing.expect(t, live.is_active, "the newest segment is active while OBS records")
		testing.expect_value(t, live.duration_secs, 30.0)
		testing.expect_value(t, live.end_ms, now)
		testing.expect_value(t, summary.newest_ms, now)
		_, cached := buffer.cache_get(&f.cache, "live.mp4", live.size, live.modified_ms)
		testing.expect(t, !cached, "the active segment must not be cached")
	}
	{
		// Half a second after creation the wall clock gives the 1 s minimum; the file is never probed.
		summary := buffer.scan(f.dir, &f.cache, true, now - 29_500)
		defer buffer.summary_destroy(&summary)
		if !testing.expect_value(t, len(summary.segments), 2) {return}
		testing.expect(t, summary.segments[1].is_active, "the newest segment is active")
		testing.expect_value(t, summary.segments[1].duration_secs, 1.0)
	}
	{
		// Not written for 10 s: OBS records somewhere else, so the file is finished.
		summary := buffer.scan(f.dir, &f.cache, true, now + 9000)
		defer buffer.summary_destroy(&summary)
		if !testing.expect_value(t, len(summary.segments), 2) {return}
		testing.expect(t, !summary.segments[1].is_active, "a file idle for 10 s is not active")
		expect_near(t, summary.segments[1].duration_secs, MEDIA_SECS, 0.2)
	}
	{
		summary := buffer.scan(f.dir, &f.cache, false, now)
		defer buffer.summary_destroy(&summary)
		if !testing.expect_value(t, len(summary.segments), 2) {return}
		testing.expect(t, !summary.segments[1].is_active, "nothing is active while OBS is not recording")
	}
}

// The name write_minutes gives segment `i`, allocated with the temp allocator.
@(private = "file")
segment_name :: proc(i: int) -> string {
	return fmt.tprintf("seg%d.mp4", i)
}

// Writes `count` zero-filled segments seg0.mp4.. of 60 s each, one minute apart, starting at T.
@(private = "file")
write_minutes :: proc(t: ^testing.T, dir: string, count: int) -> bool {
	for i in 0 ..< count {
		name := segment_name(i)
		start := T + i64(i) * 60_000
		if !write_plain(t, dir, name, 2048, start, start + 60_000) {return false}
	}
	return true
}

@(private = "file")
segment_exists :: proc(dir: string, i: int) -> bool {
	name := segment_name(i)
	return os.exists(path_in(dir, name))
}

// Scans the fixture's folder at `now_ms`, OBS recording or not, for a prune, clear or delete to act on.
@(private = "file")
scan_at :: proc(f: ^Fixture, recording: bool, now_ms: i64) -> buffer.Summary {
	return buffer.scan(f.dir, &f.cache, recording, now_ms)
}

@(test)
prune_deletes_the_oldest_segments_down_to_the_cap :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	if !write_minutes(t, f.dir, 5) {return}

	// Five minutes against a two-minute cap: the three oldest go and the newest two fill the cap.
	summary := scan_at(&f, false, T + 400_000)
	defer buffer.summary_destroy(&summary)
	oldest, has := buffer.prune(&summary, 2)
	testing.expect(t, has, "the buffer is not empty")
	testing.expect_value(t, oldest, T + 3 * 60_000)
	for i in 0 ..< 3 {testing.expectf(t, !segment_exists(f.dir, i), "seg%d.mp4 was kept", i)}
	for i in 3 ..< 5 {testing.expectf(t, segment_exists(f.dir, i), "seg%d.mp4 was deleted", i)}
	// The summary keeps what is left, for the snapshot it goes into.
	testing.expect_value(t, len(summary.segments), 2)
	testing.expect_value(t, summary.total_duration_secs, 120)
	testing.expect_value(t, summary.oldest_ms, T + 3 * 60_000)

	// Within the cap nothing more is deleted and the oldest start is still reported.
	oldest, has = buffer.prune(&summary, 2)
	testing.expect(t, has, "the buffer is not empty")
	testing.expect_value(t, oldest, T + 3 * 60_000)
	testing.expect(t, segment_exists(f.dir, 3), "a segment within the cap was deleted")
}

@(test)
prune_never_deletes_the_newest_segment :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	if !write_minutes(t, f.dir, 2) {return}
	// A rolling length below one minute counts as one, which even the newest segment alone fills.
	summary := scan_at(&f, false, T + 400_000)
	defer buffer.summary_destroy(&summary)
	oldest, has := buffer.prune(&summary, 0)
	testing.expect(t, has, "the buffer is not empty")
	testing.expect_value(t, oldest, T + 60_000)
	testing.expect(t, !segment_exists(f.dir, 0), "the older segment was kept")
	testing.expect(t, segment_exists(f.dir, 1), "the newest segment was deleted")
}

@(test)
prune_keeps_the_active_segment :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	if !write_minutes(t, f.dir, 3) {return}
	// seg2.mp4 was written 1 s ago while OBS records, so it is active (and 59 s of wall clock long).
	now := T + 3 * 60_000 - 1000
	summary := scan_at(&f, true, now)
	defer buffer.summary_destroy(&summary)
	oldest, has := buffer.prune(&summary, 1)
	testing.expect(t, has, "the buffer is not empty")
	testing.expect_value(t, oldest, T + 2 * 60_000)
	testing.expect(t, !segment_exists(f.dir, 1), "seg1.mp4 is over the cap")
	testing.expect(t, segment_exists(f.dir, 2), "the active segment was deleted")
}

@(test)
prune_stops_at_a_file_it_cannot_delete :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	if !write_minutes(t, f.dir, 4) {return}
	// Opened without sharing, as a player or export might hold it, seg1.mp4 cannot be deleted.
	locked := w.CreateFileW(
		w.utf8_to_wstring(path_in(f.dir, "seg1.mp4"), context.temp_allocator),
		w.GENERIC_READ,
		0,
		nil,
		w.OPEN_EXISTING,
		w.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	if !testing.expect(t, locked != w.INVALID_HANDLE_VALUE, "could not lock seg1.mp4") {return}
	summary := scan_at(&f, false, T + 400_000)
	defer buffer.summary_destroy(&summary)
	oldest, has := buffer.prune(&summary, 1)
	w.CloseHandle(locked)
	testing.expect(t, has, "the buffer is not empty")
	testing.expect_value(t, oldest, T + 60_000)
	testing.expect(t, !segment_exists(f.dir, 0), "seg0.mp4 is over the cap")
	for i in 1 ..< 4 {testing.expectf(t, segment_exists(f.dir, i), "seg%d.mp4 left a hole", i)}
}

@(test)
prune_of_an_empty_buffer_has_no_oldest :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	summary := scan_at(&f, false, T)
	defer buffer.summary_destroy(&summary)
	_, has := buffer.prune(&summary, 1)
	testing.expect(t, !has, "an empty buffer has no oldest segment")
}

@(test)
clear_deletes_everything_but_the_active_segment :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	if !write_minutes(t, f.dir, 3) {return}
	summary := scan_at(&f, true, T + 3 * 60_000 - 1000)
	deleted := buffer.clear(&summary)
	buffer.summary_destroy(&summary)
	testing.expect_value(t, deleted, 2)
	testing.expect(t, !segment_exists(f.dir, 0) && !segment_exists(f.dir, 1), "a finished segment was kept")
	testing.expect(t, segment_exists(f.dir, 2), "the active segment was deleted")

	// Once OBS stops, the last segment goes too.
	summary = scan_at(&f, false, T + 3 * 60_000 - 1000)
	defer buffer.summary_destroy(&summary)
	deleted = buffer.clear(&summary)
	testing.expect_value(t, deleted, 1)
	testing.expect(t, !segment_exists(f.dir, 2), "the last segment was kept")
	testing.expect_value(t, len(summary.segments), 0)
}

// A session's delete takes only the segments lying wholly inside its span (give or take RANGE_SLACK_MS):
// a segment reaching into a neighbouring session holds that session's footage too.
@(test)
delete_range_deletes_only_segments_inside :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	if !write_minutes(t, f.dir, 4) {return}
	// seg0 and seg2 straddle the range's ends, so only seg1 (60-120 s) goes.
	summary := scan_at(&f, false, T + 400_000)
	deleted := buffer.delete_range(&summary, T + 30_000, T + 150_000)
	testing.expect_value(t, deleted, 1)
	testing.expect(t, !segment_exists(f.dir, 1), "the segment inside was kept")
	testing.expect(t, segment_exists(f.dir, 0) && segment_exists(f.dir, 2), "a straddling segment was deleted")

	// Within the slack a segment still counts as inside.
	deleted = buffer.delete_range(&summary, T + 1500, T + 58_500)
	buffer.summary_destroy(&summary)
	testing.expect_value(t, deleted, 1)
	testing.expect(t, !segment_exists(f.dir, 0), "seg0.mp4 is inside the slack")

	// The active segment is never deleted, whatever the range.
	summary = scan_at(&f, true, T + 4 * 60_000 - 1000)
	defer buffer.summary_destroy(&summary)
	everything_end := max(i64) - buffer.RANGE_SLACK_MS
	deleted = buffer.delete_range(&summary, 0, everything_end)
	testing.expect_value(t, deleted, 1)
	testing.expect(t, !segment_exists(f.dir, 2), "seg2.mp4 is inside the range")
	testing.expect(t, segment_exists(f.dir, 3), "the active segment was deleted")
}

// segments_in_range counts what delete_range deletes, for the confirmation text.
@(test)
segments_in_range_matches_delete_range :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	if !write_minutes(t, f.dir, 4) {return}
	// seg3.mp4 was written 1 s ago while OBS records, so it is active and never counts.
	summary := scan_at(&f, true, T + 4 * 60_000 - 1000)
	defer buffer.summary_destroy(&summary)
	count, secs := buffer.segments_in_range(summary.segments[:], 200_000, 230_000)
	testing.expect_value(t, count, 0)
	testing.expect_value(t, secs, 0)
	count, secs = buffer.segments_in_range(summary.segments[:], T + 30_000, T + 4 * 60_000)
	testing.expect_value(t, count, 2)
	testing.expect_value(t, secs, 120)
	testing.expect_value(t, buffer.delete_range(&summary, T + 30_000, T + 4 * 60_000), count)
}

@(test)
list_clips_lists_videos_newest_first :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	ok = write_plain(t, f.dir, "first.mp4", 4096, T + 50_000, T)
	ok = ok && write_plain(t, f.dir, "third.MOV", 10, T, T + 20_000)
	ok = ok && write_plain(t, f.dir, "second.mkv", 2048, T, T + 10_000)
	ok = ok && write_plain(t, f.dir, "notes.txt", 2048, T, T + 30_000)
	if !ok {return}

	clips := buffer.list_clips(f.dir)
	defer buffer.clips_destroy(&clips)
	if !testing.expect_value(t, len(clips), 3) {return}
	testing.expect_value(t, clips[0].filename, "third.MOV")
	testing.expect_value(t, clips[0].created_ms, T + 20_000)
	testing.expect_value(t, clips[0].size, 10)
	testing.expect_value(t, clips[0].path, path_in(f.dir, "third.MOV"))
	testing.expect_value(t, clips[1].filename, "second.mkv")
	// The clip time is the modified time, not the creation time.
	testing.expect_value(t, clips[2].filename, "first.mp4")
	testing.expect_value(t, clips[2].created_ms, T)
}

@(test)
probe_cache_round_trips_and_drops_vanished_files :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	ok = write_plain(t, f.dir, "kept.mp4", 2048, T, T + 3000)
	ok = ok && write_plain(t, f.dir, "probed.mp4", 2048, T + 10_000, T + 13_000)
	if !ok {return}
	// The scan caches failed probes of both files and remembers the folder.
	summary := buffer.scan(f.dir, &f.cache, false, T + 100_000)
	buffer.summary_destroy(&summary)
	streams := buffer.Streams {
		known     = true,
		has_audio = true,
		width     = 1920,
		height    = 1080,
		rate_num  = 60,
		rate_den  = 1,
	}
	buffer.cache_put(&f.cache, "probed.mp4", 2048, T + 13_000, {duration_secs = 3.25, streams = streams})
	buffer.cache_put(&f.cache, "gone.mp4", 4096, T, {duration_secs = 12.5})

	cache_path := path_in(f.dir, "probe_cache.json")
	buffer.cache_save(&f.cache, cache_path)
	testing.expect(t, os.exists(cache_path), "the cache was not saved")
	testing.expect(t, !os.exists(path_in(f.dir, "probe_cache.json.tmp")), "the temp file was left behind")
	_, cached := buffer.cache_get(&f.cache, "gone.mp4", 4096, T)
	testing.expect(t, !cached, "the entry of a vanished file was kept")

	loaded: buffer.Probe_Cache
	buffer.cache_init(&loaded, f.tools)
	defer buffer.cache_destroy(&loaded)
	buffer.cache_load(&loaded, cache_path)
	info: buffer.Media_Info
	info, cached = buffer.cache_get(&loaded, "kept.mp4", 2048, T + 3000)
	testing.expect(t, cached && info.duration_secs == 0, "the failed probe did not round trip")
	info, cached = buffer.cache_get(&loaded, "probed.mp4", 2048, T + 13_000)
	testing.expect(t, cached && info.duration_secs == 3.25, "the duration did not round trip")
	testing.expectf(t, info.streams == streams, "the streams came back as %v", info.streams)
	_, cached = buffer.cache_get(&loaded, "gone.mp4", 4096, T)
	testing.expect(t, !cached, "the vanished file came back")
	loaded_path := path_in(f.dir, "loaded.json")
	buffer.cache_save(&loaded, loaded_path)
	testing.expect(t, !os.exists(loaded_path), "loading is not a change")

	// Saving an unchanged cache writes nothing; a change is written again.
	testing.expect(t, os.remove(cache_path) == nil, "could not remove the saved cache")
	buffer.cache_save(&f.cache, cache_path)
	testing.expect(t, !os.exists(cache_path), "an unchanged cache was saved")
	buffer.cache_put(&f.cache, "kept.mp4", 2048, T + 3000, {duration_secs = 1.5})
	buffer.cache_save(&f.cache, cache_path)
	testing.expect(t, os.exists(cache_path), "a changed cache was not saved")
}

// A cache file written before the cache held streams still gives its durations, with the streams unknown.
@(test)
probe_cache_loads_durations_without_streams :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	old := path_in(f.dir, "old.json")
	text := `[{"filename": "a.mp4", "size_bytes": 2048, "modified_ms": 5, "duration_secs": 7.5}]`
	if !testing.expect(t, os.write_entire_file(old, text) == nil, "could not write") {return}
	buffer.cache_load(&f.cache, old)
	info, cached := buffer.cache_get(&f.cache, "a.mp4", 2048, 5)
	testing.expect(t, cached && info.duration_secs == 7.5, "the old duration was not loaded")
	testing.expect(t, !info.streams.known, "an old entry knows no streams")
}

@(test)
probe_cache_load_ignores_a_missing_or_corrupt_file :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	buffer.cache_load(&f.cache, path_in(f.dir, "missing.json"))
	corrupt := path_in(f.dir, "corrupt.json")
	if !testing.expect(t, os.write_entire_file(corrupt, "{not json") == nil, "could not write") {return}
	buffer.cache_load(&f.cache, corrupt)
	testing.expect(t, !cache_saves(&f), "a failed load added entries")
}

@(test)
prune_spares_kept_footage_and_leaves_it_out_of_the_cap :: proc(t: ^testing.T) {
	f, ok := fixture_make(t)
	if !ok {return}
	defer fixture_destroy(&f)
	if !write_minutes(t, f.dir, 6) {return}
	// A session kept over minutes 1-2 (seg1, seg2): six minutes of footage against a two-minute cap. The
	// kept two do not count, so of the four rolling minutes the oldest two go (seg0 and seg3), the kept
	// ones stay in the hole, and events are pruned before the oldest rolling segment left.
	kept := []buffer.Kept{{start_ms = T + 60_000 + 5000, end_ms = T + 3 * 60_000 - 5000}}
	summary := scan_at(&f, false, T + 400_000)
	defer buffer.summary_destroy(&summary)
	oldest, has := buffer.prune(&summary, 2, kept)
	testing.expect(t, has, "the buffer is not empty")
	testing.expect_value(t, oldest, T + 4 * 60_000)
	want := [6]bool{false, true, true, false, true, true}
	for exists, i in want {
		testing.expectf(t, segment_exists(f.dir, i) == exists, "seg%d.mp4 exists: want %v", i, exists)
	}

	// Clear Buffer leaves the kept footage too.
	deleted := buffer.clear(&summary, kept)
	testing.expect_value(t, deleted, 2)
	testing.expect(t, segment_exists(f.dir, 1) && segment_exists(f.dir, 2), "Clear Buffer deleted kept footage")
}
