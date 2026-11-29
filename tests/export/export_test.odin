#+build windows
package export_test

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import "clipmos:buffer"
import "clipmos:export"
import "clipmos:montage"
import "clipmos:process"

// The media tests generate their own tiny recordings with ffmpeg into a temp folder of their own:
// 160x90 at 15 fps, every frame a keyframe so stream-copy cuts land where asked, with a sine tone.

@(private = "file")
BASE_MS :: i64(1_700_000_000_000)

// The tolerance on output durations, in seconds.
@(private = "file")
DURATION_SLACK :: 0.3

// A fresh temp folder, removed by the caller with os.remove_all. Allocated with the temp allocator.
@(private = "file")
make_temp :: proc(t: ^testing.T) -> (dir: string, ok: bool) {
	path, err := os.make_directory_temp("", "clipmos_export_test_*", context.temp_allocator)
	if !testing.expectf(t, err == nil, "temp folder: %v", err) {return "", false}
	return path, true
}

@(private = "file")
join :: proc(dir, name: string) -> string {
	return strings.concatenate({dir, `\`, name}, context.temp_allocator)
}

// Exports `req` as export.run does, with the tools resolved without a tools folder (the test's own folder,
// then PATH), so no test reads the user's.
@(private = "file")
run_export :: proc(
	req: export.Request,
	out: export.Output,
	progress: export.Progress_Proc,
	user: rawptr,
	cancel: ^bool,
) -> export.Result {
	tools: process.Tools
	process.tools_init(&tools, "")
	defer process.tools_destroy(&tools)
	return export.run(&tools, req, out, progress, user, cancel)
}

// Runs a helper ffmpeg/ffprobe command and returns its stdout (temp allocator).
@(private = "file")
run_tool :: proc(t: ^testing.T, argv: []string) -> (stdout: string, ok: bool) {
	result, err := process.run(argv, {timeout = 60 * time.Second}, context.temp_allocator)
	if !testing.expectf(t, err == .None, "%s did not start: %v", argv[0], err) {return "", false}
	if !testing.expectf(t, result.exit_code == 0, "%s failed: %s", argv[0], result.stderr) {return "", false}
	return result.stdout, true
}

// A `secs` long test recording at `path`.
@(private = "file")
make_video :: proc(t: ^testing.T, path: string, secs: string) -> bool {
	_, ok := run_tool(
		t,
		{
			"ffmpeg",
			"-y",
			"-hide_banner",
			"-loglevel",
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
			secs,
			"-c:v",
			"libx264",
			"-preset",
			"ultrafast",
			"-g",
			"1",
			"-pix_fmt",
			"yuv420p",
			"-c:a",
			"aac",
			"-shortest",
			path,
		},
	)
	return ok
}

// Two consecutive 2 s segments in `dir`, as the buffer scan reports them before it has probed them.
@(private = "file")
make_segments :: proc(t: ^testing.T, dir: string) -> (segments: []buffer.Segment, ok: bool) {
	segments = make([]buffer.Segment, 2, context.temp_allocator)
	for i in 0 ..< 2 {
		name := i == 0 ? "seg_0.mp4" : "seg_1.mp4"
		path := join(dir, name)
		make_video(t, path, "2") or_return
		start := BASE_MS + i64(i) * 2000
		segments[i] = buffer.Segment {
			filename      = name,
			path          = path,
			start_ms      = start,
			end_ms        = start + 2000,
			created_ms    = start,
			modified_ms   = start + 2000,
			duration_secs = 2,
		}
	}
	return segments, true
}

// The container duration ffprobe reads, in seconds.
@(private = "file")
media_duration :: proc(t: ^testing.T, path: string) -> f64 {
	out, ok := run_tool(
		t,
		{"ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "default=nw=1:nk=1", path},
	)
	if !ok {return -1}
	secs, parsed := strconv.parse_f64(strings.trim_space(out))
	testing.expectf(t, parsed, "ffprobe duration %q", out)
	return secs
}

// The codec types of the file's streams, one per line.
@(private = "file")
stream_types :: proc(t: ^testing.T, path: string) -> string {
	out, _ := run_tool(
		t,
		{"ffprobe", "-v", "error", "-show_entries", "stream=codec_type", "-of", "default=nw=1:nk=1", path},
	)
	return out
}

// The loudest sample, in dBFS, of the `length` seconds of the file's audio from `from`, as volumedetect reports
// it; -1000 when it cannot be read.
@(private = "file")
max_volume_db :: proc(t: ^testing.T, path: string, from, length: f64) -> f64 {
	argv := []string {
		"ffmpeg",
		"-hide_banner",
		"-nostats",
		"-ss",
		fmt.tprintf("%.3f", from),
		"-t",
		fmt.tprintf("%.3f", length),
		"-i",
		path,
		"-af",
		"volumedetect",
		"-f",
		"null",
		"-",
	}
	result, err := process.run(argv, {timeout = 60 * time.Second}, context.temp_allocator)
	if !testing.expectf(t, err == .None && result.exit_code == 0, "volumedetect failed: %s", result.stderr) {
		return -1000
	}
	_, found, rest := strings.partition(result.stderr, "max_volume:")
	if !testing.expectf(t, found != "", "no max_volume in %q", result.stderr) {return -1000}
	value, _, _ := strings.partition(strings.trim_space(rest), " ")
	if value == "-inf" {return -1000}
	db, ok := strconv.parse_f64(value)
	testing.expectf(t, ok, "max_volume %q", value)
	return db
}

// A `secs` long 220 Hz tone at `path`, as an audio file to lay under a montage.
@(private = "file")
make_tone :: proc(t: ^testing.T, path: string, secs: string) -> bool {
	argv := []string {
		"ffmpeg",
		"-y",
		"-hide_banner",
		"-loglevel",
		"error",
		"-f",
		"lavfi",
		"-i",
		"sine=frequency=220",
		"-t",
		secs,
		"-c:a",
		"aac",
		path,
	}
	_, ok := run_tool(t, argv)
	return ok
}

@(private = "file")
file_count :: proc(t: ^testing.T, dir: string) -> int {
	if !os.exists(dir) {return 0}
	infos, err := os.read_directory_by_path(dir, -1, context.temp_allocator)
	testing.expectf(t, err == nil, "listing %s: %v", dir, err)
	return len(infos)
}

// What the progress callback saw; also cancels once the encode starts when `cancel_on_encode`.
@(private = "file")
Progress_Log :: struct {
	calls:            int,
	last:             f64,
	in_range:         bool,
	monotonic:        bool,
	cancel_on_encode: bool,
	cancel:           ^bool,
	// Whether a stage was the second of two passes.
	second_pass:      bool,
}

@(private = "file")
log_progress :: proc(fraction: f64, stage: string, user: rawptr) {
	log := (^Progress_Log)(user)
	if fraction < 0 || fraction > 1 {log.in_range = false}
	if fraction < log.last {log.monotonic = false}
	log.last = fraction
	log.calls += 1
	if strings.has_suffix(stage, "pass 2 of 2") {log.second_pass = true}
	if log.cancel_on_encode && strings.has_prefix(stage, "Encoding") {log.cancel^ = true}
}

// A request for `parts` of `segments` into `dir`, named after `title` ("montage" when it gives none).
@(private = "file")
request :: proc(
	segments: []buffer.Segment,
	parts: []export.Part,
	title, dir: string,
	audio: []export.Audio_Clip = nil,
) -> export.Request {
	return {segments = segments, parts = parts, audio = audio, title = title, fallback = "montage", dir = dir}
}

// A clip of [start_ms, end_ms) of `segments` into `dir`, as the app asks for one; temp-allocated.
@(private = "file")
clip :: proc(segments: []buffer.Segment, start_ms, end_ms: i64, dir: string) -> export.Request {
	req := export.clip_request(start_ms, end_ms, dir, context.temp_allocator)
	req.segments = segments
	return req
}

@(private = "file")
expect_saved :: proc(t: ^testing.T, r: export.Result, what: string, loc := #caller_location) -> bool {
	return testing.expectf(t, r.failure == .None, "%s failed: %v %s", what, r.failure, r.detail, loc = loc)
}

@(test)
safe_title_maps_and_trims :: proc(t: ^testing.T) {
	Vector :: struct {
		title, fallback, want: string,
	}
	vectors := []Vector {
		{"My Clip!", "clip", "My_Clip"},
		{"a-b_c9", "clip", "a-b_c9"},
		{"__a  b__", "clip", "a__b"},
		{"héllo", "clip", "h_llo"},
		{"ace 日本", "clip", "ace"},
		{"日本", "montage", "montage"},
		{"   ", "clip", "clip"},
		{"", "montage", "montage"},
		{"_-_", "clip", "-"},
	}
	for v in vectors {
		got := export.safe_title(v.title, v.fallback, context.temp_allocator)
		testing.expectf(t, got == v.want, "safe_title(%q): got %q, want %q", v.title, got, v.want)
	}
}

@(test)
unique_output_path_adds_suffixes_on_collision :: proc(t: ^testing.T) {
	dir, made := make_temp(t)
	if !made {return}
	defer os.remove_all(dir)
	now := time.now()

	first := export.unique_output_path(dir, "kill", now, context.temp_allocator)
	name := first[len(dir) + 1:]
	if !testing.expectf(t, len(name) == len("YYYYMMDD_HHMMSS_kill.mp4"), "name %q", name) {return}
	testing.expect(t, strings.has_prefix(first, dir), "the path is in the clips folder")
	for c, i in name[:15] {
		if i == 8 {
			testing.expectf(t, c == '_', "name %q", name)
		} else {
			testing.expectf(t, c >= '0' && c <= '9', "name %q", name)
		}
	}
	testing.expect(t, strings.has_suffix(name, "_kill.mp4"), "the title follows the stamp")

	stem := first[:len(first) - len(".mp4")]
	testing.expect(t, os.write_entire_file(first, "x") == nil)
	second := export.unique_output_path(dir, "kill", now, context.temp_allocator)
	testing.expect_value(t, second, strings.concatenate({stem, "_2.mp4"}, context.temp_allocator))
	testing.expect(t, os.write_entire_file(second, "x") == nil)
	third := export.unique_output_path(dir, "kill", now, context.temp_allocator)
	testing.expect_value(t, third, strings.concatenate({stem, "_3.mp4"}, context.temp_allocator))
}

// What an export is expected to come to: the footage's at Original, less at a smaller compression, at most
// Discord's size at Discord; under a size it would not fit as it is, what fitting it aims at; refused only when
// its video would be too thin to watch.
@(test)
plan_follows_compression_and_size :: proc(t: ^testing.T) {
	// A minute recorded at 50 Mbit/s, of which ten seconds are exported.
	segments := []buffer.Segment{{start_ms = 0, end_ms = 60_000, duration_secs = 60, size = 375_000_000}}
	ten := request(segments, {{0, 10_000, 1, false, 1}}, "", "")
	original := export.plan(ten, {compression = .Original})
	testing.expectf(t, abs(original.expected_bytes - 62_500_000) <= 1, "Original is %v", original)
	testing.expect(t, original.fits && original.limit_bytes == 0 && original.secs == 10)
	smaller := export.plan(ten, {compression = .Smaller})
	compact := export.plan(ten, {compression = .Compact})
	testing.expectf(t, compact.expected_bytes < smaller.expected_bytes, "Compact %v, Smaller %v", compact, smaller)
	testing.expectf(t, smaller.expected_bytes < original.expected_bytes, "Smaller %v", smaller)
	discord := export.plan(ten, {compression = .Discord})
	testing.expect(t, discord.fits && discord.limit_bytes == export.DISCORD_BYTES)
	testing.expectf(t, discord.expected_bytes <= export.DISCORD_BYTES, "Discord is %v", discord)

	// A copy too big as it is is re-encoded to fit, so it is offered; one that fits as it is keeps its size.
	copy := export.plan(ten, {compression = .Original, limit_bytes = 25_000_000})
	testing.expectf(t, copy.fits && copy.expected_bytes <= 25_000_000, "the 25 MB copy is %v", copy)
	small := export.plan(ten, {compression = .Compact, limit_bytes = 25_000_000})
	testing.expect_value(t, small.expected_bytes, compact.expected_bytes)
	// The copy limit binds Discord when it is the smaller.
	tight := export.plan(ten, {compression = .Discord, limit_bytes = 25_000_000})
	testing.expect(t, tight.fits && tight.limit_bytes == 25_000_000)

	// A minute in 1 MB leaves too few bits for the picture.
	minute := request(segments, {{0, 60_000, 1, false, 1}}, "", "")
	refused := export.plan(minute, {compression = .Original, limit_bytes = 1_000_000})
	testing.expectf(t, !refused.fits, "a minute in 1 MB is %v", refused)
	// At 2x the part plays half as long and takes half the footage.
	fast := export.plan(request(segments, {{0, 10_000, 2, false, 1}}, "", ""), {compression = .Original})
	testing.expectf(t, abs(fast.expected_bytes - 31_250_000) <= 1 && fast.secs == 5, "2x is %v", fast)
	// Nothing to export is expected to take nothing.
	nothing := export.plan(request(segments, nil, "", ""), {compression = .Discord, limit_bytes = 1_000_000})
	testing.expect(t, nothing.fits && nothing.expected_bytes == 0)
}

// A montage request carries the parts whose footage is still there with the speed and gain the montage
// resolves, the Clip Audio mute applied to every part.
@(test)
montage_request_carries_covered_parts_resolved :: proc(t: ^testing.T) {
	segments := []buffer.Segment{{start_ms = 0, end_ms = 5_000}, {start_ms = 19_000, end_ms = 30_000}}
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	montage.add_part(&m, 1_000, 2_000, "a")
	pruned := montage.add_part(&m, 10_000, 11_000, "pruned")
	b := montage.add_part(&m, 20_000, 22_000, "b")
	montage.set_speed(&m, b, 8)
	montage.set_muted(&m, b, true)
	montage.set_part_volume(&m, pruned, 0.5)
	montage.set_part_volume(&m, b, 1.5)
	montage.set_clip_volume(&m, 0.8)

	req, skipped := export.montage_request(m, segments, `C:\clips`)
	defer export.request_destroy(&req)
	testing.expect_value(t, skipped, 1)
	testing.expect_value(t, req.fallback, "montage")
	testing.expect_value(t, req.title, montage.DEFAULT_TITLE)
	testing.expect_value(t, req.dir, `C:\clips`)
	if !testing.expect_value(t, len(req.parts), 2) {return}
	p0, p1 := req.parts[0], req.parts[1]
	testing.expect(t, p0.start_ms == 1_000 && p0.end_ms == 2_000)
	testing.expect(t, p0.speed == 1 && !p0.muted && p0.volume == 0.8)
	testing.expect(t, p1.start_ms == 20_000 && p1.end_ms == 22_000)
	testing.expect(t, p1.speed == 8 && p1.muted)
	testing.expect(t, abs(p1.volume - 1.2) < 1e-9)

	// Muting the Clip Audio track mutes every part.
	montage.set_clip_muted(&m, true)
	muted, _ := export.montage_request(m, segments, "")
	defer export.request_destroy(&muted)
	for part in muted.parts {testing.expect(t, part.muted)}
}

// The audio a montage request lays under the parts follows the exported parts: the spans of parts left out are
// cut out of the clips and what follows moves up, nothing reaches past the end, and muted tracks are left out.
@(test)
montage_request_audio_follows_the_exported_parts :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	// Three 4 s parts; the middle one was pruned, so the export is 8 s long.
	montage.add_part(&m, 0, 4_000, "a")
	montage.add_part(&m, 10_000, 14_000, "pruned")
	montage.add_part(&m, 20_000, 24_000, "c")
	song := montage.Audio_Source{path = "song.mp3", filename = "song.mp3", serve_name = "u_song.mp3"}
	music := montage.add_track(&m)
	montage.set_track_volume(&m, music, 0.5)
	// 2..10 s: across the pruned part, so it is cut into two pieces.
	across := montage.add_audio_clip(&m, music, song, 2, 1, 8, 0)
	montage.set_audio_fades(&m, across, 1, 1)
	// 10..20 s: past the end of the montage, so it is cut there.
	_ = montage.add_audio_clip(&m, music, song, 10, 0, 10, 0)
	muted := montage.add_track(&m)
	_ = montage.add_audio_clip(&m, muted, song, 0, 0, 4, 0)
	montage.set_track_muted(&m, muted, true)

	pruned := []buffer.Segment{{start_ms = 0, end_ms = 5_000}, {start_ms = 19_000, end_ms = 25_000}}
	req, _ := export.montage_request(m, pruned, "")
	defer export.request_destroy(&req)
	Want :: struct {
		at, in_secs, length, fade_in, fade_out: f64,
	}
	want := []Want{{2, 1, 2, 1, 0}, {4, 7, 2, 0, 1}, {6, 0, 2, 0, 0}}
	if !testing.expect_value(t, len(req.audio), len(want)) {return}
	for w, i in want {
		c := req.audio[i]
		testing.expectf(
			t,
			c.at_secs == w.at && c.in_secs == w.in_secs && c.length_secs == w.length &&
			c.fade_in_secs == w.fade_in && c.fade_out_secs == w.fade_out && c.volume == 0.5 && c.path == "song.mp3",
			"piece %d: got %v, expected %v",
			i,
			c,
			w,
		)
	}

	// With every part there, the first clip stays whole.
	whole_segments := []buffer.Segment{{start_ms = 0, end_ms = 25_000}}
	whole, _ := export.montage_request(m, whole_segments, "")
	defer export.request_destroy(&whole)
	if testing.expect(t, len(whole.audio) >= 1) {
		c := whole.audio[0]
		testing.expect(t, c.at_secs == 2 && c.length_secs == 8 && c.fade_out_secs == 1)
	}
}

// An export that cannot be made fails before anything is written, saying why and, for a montage, which part.
@(test)
invalid_ranges_and_active_segments_are_refused :: proc(t: ^testing.T) {
	dir, made := make_temp(t)
	if !made {return}
	defer os.remove_all(dir)
	clips := join(dir, "clips")
	segments := []buffer.Segment {
		{path = join(dir, "a.mp4"), start_ms = BASE_MS, end_ms = BASE_MS + 2000},
		{path = join(dir, "b.mp4"), start_ms = BASE_MS + 2000, end_ms = BASE_MS + 4000, is_active = true},
	}
	Vector :: struct {
		start_ms, end_ms: i64,
		want:             export.Failure,
	}
	vectors := []Vector {
		{BASE_MS + 1000, BASE_MS + 1000, .Empty_Range},
		{BASE_MS + 9000, BASE_MS + 9500, .No_Footage},
		{BASE_MS + 1000, BASE_MS + 2500, .Active_Segment},
	}
	for v in vectors {
		req := clip(segments, v.start_ms, v.end_ms, clips)
		r := run_export(req, {}, nil, nil, nil)
		testing.expectf(t, r.failure == v.want && r.part == 1, "%v..%v: %v", v.start_ms, v.end_ms, r)
		export.result_destroy(&r)
	}

	parts := []export.Part{{BASE_MS, BASE_MS + 1000, 2, false, 1}, {BASE_MS + 2100, BASE_MS + 2500, 1, false, 1}}
	r := run_export(request(segments, parts, "x", clips), {}, nil, nil, nil)
	testing.expectf(t, r.failure == .Active_Segment && r.part == 2, "montage: %v", r)
	export.result_destroy(&r)

	empty := run_export(request(segments, nil, "x", clips), {}, nil, nil, nil)
	testing.expect_value(t, empty.failure, export.Failure.No_Parts)
	export.result_destroy(&empty)
	testing.expect_value(t, file_count(t, clips), 0)
}

// A clip of one segment is cut with a seek; one across segments is joined through a concat list that names
// each file, quotes in its path and all, with its own cut points.
@(test)
clip_export_cuts_one_and_several_segments :: proc(t: ^testing.T) {
	root, made := make_temp(t)
	if !made {return}
	defer os.remove_all(root)
	dir := join(root, "it's")
	if !testing.expect(t, os.make_directory(dir) == nil, "could not make a folder") {return}
	segments, generated := make_segments(t, dir)
	if !generated {return}
	clips := join(root, "clips")

	Vector :: struct {
		start_ms, end_ms: i64,
		want_secs:        f64,
	}
	vectors := []Vector{{BASE_MS + 500, BASE_MS + 1500, 1.0}, {BASE_MS + 500, BASE_MS + 3500, 3.0}}
	for v in vectors {
		log := Progress_Log {
			in_range  = true,
			monotonic = true,
		}
		req := clip(segments, v.start_ms, v.end_ms, clips)
		r := run_export(req, {}, log_progress, &log, nil)
		defer export.result_destroy(&r)
		if !expect_saved(t, r, "the clip") {continue}
		// Two clips saved in the same second get "_2" before the extension.
		name := r.saved.filename
		testing.expectf(t, strings.contains(name, "_clip") && strings.has_suffix(name, ".mp4"), "filename %q", name)
		testing.expect(t, os.is_file(r.saved.path))
		testing.expect(t, r.saved.size > 0)
		got := media_duration(t, r.saved.path)
		testing.expectf(t, abs(got - v.want_secs) <= DURATION_SLACK, "duration %v, want %v", got, v.want_secs)
		testing.expect(t, log.calls > 0 && log.in_range && log.monotonic)
	}
}

@(test)
lossless_montage_joins_parts :: proc(t: ^testing.T) {
	dir, made := make_temp(t)
	if !made {return}
	defer os.remove_all(dir)
	segments, generated := make_segments(t, dir)
	if !generated {return}
	clips := join(dir, "clips")
	// The audio clip's file is missing, so it is left out and the parts are still only stream-copied.
	parts := []export.Part{{BASE_MS + 200, BASE_MS + 1200, 1, false, 1}, {BASE_MS + 2500, BASE_MS + 3500, 1, false, 1}}
	audio := []export.Audio_Clip{{path = join(dir, "missing.m4a"), length_secs = 1, volume = 1}}
	r := run_export(request(segments, parts, "lossless", clips, audio), {}, nil, nil, nil)
	defer export.result_destroy(&r)
	if !expect_saved(t, r, "the export") {return}
	got := media_duration(t, r.saved.path)
	testing.expectf(t, abs(got - 2.0) <= DURATION_SLACK, "duration %v, want 2", got)
	testing.expect_value(t, file_count(t, clips), 1)
}

@(test)
reencoded_montage_applies_speed_mute_volume_and_audio :: proc(t: ^testing.T) {
	dir, made := make_temp(t)
	if !made {return}
	defer os.remove_all(dir)
	segments, generated := make_segments(t, dir)
	if !generated {return}
	music := join(dir, "music.m4a")
	if !make_tone(t, music, "1") {return}
	clips := join(dir, "clips")
	// 1 s at 2x, 1 s across both segments at 0.5x and half volume, and 0.5 s muted at 1x: 0.5 + 2 + 0.5
	// seconds out.
	parts := []export.Part {
		{BASE_MS + 500, BASE_MS + 1500, 2, false, 1},
		{BASE_MS + 1500, BASE_MS + 2500, 0.5, false, 0.5},
		{BASE_MS + 3000, BASE_MS + 3500, 1, true, 1},
	}
	audio := []export.Audio_Clip{{path = music, at_secs = 1, in_secs = 0.2, length_secs = 0.8, volume = 0.5}}
	log := Progress_Log {
		in_range  = true,
		monotonic = true,
	}
	r := run_export(request(segments, parts, "Ramp Mix", clips, audio), {}, log_progress, &log, nil)
	defer export.result_destroy(&r)
	if !expect_saved(t, r, "the export") {return}
	testing.expect(t, strings.has_suffix(r.saved.filename, "_Ramp_Mix.mp4"))
	got := media_duration(t, r.saved.path)
	testing.expectf(t, abs(got - 3.0) <= DURATION_SLACK, "duration %v, want 3", got)
	types := stream_types(t, r.saved.path)
	testing.expectf(t, strings.contains(types, "video") && strings.contains(types, "audio"), "streams %q", types)
	testing.expect(t, log.calls > 0 && log.in_range && log.monotonic)
	testing.expectf(t, log.last > 0.99, "final progress %v", log.last)
	testing.expect_value(t, file_count(t, clips), 1)
}

// Two audio clips under a silent 4 s montage play where they are placed, fade in where asked, and leave the
// rest silent; the video's length bounds the output.
@(test)
audio_clips_play_at_their_positions :: proc(t: ^testing.T) {
	dir, made := make_temp(t)
	if !made {return}
	defer os.remove_all(dir)
	segments, generated := make_segments(t, dir)
	if !generated {return}
	tone := join(dir, "tone.m4a")
	if !make_tone(t, tone, "3") {return}
	clips := join(dir, "clips")
	parts := []export.Part{{BASE_MS, BASE_MS + 2000, 1, true, 1}, {BASE_MS + 2000, BASE_MS + 4000, 1, true, 1}}
	audio := []export.Audio_Clip {
		{path = tone, at_secs = 0.5, in_secs = 0, length_secs = 1, volume = 1, fade_in_secs = 0.3},
		{path = tone, at_secs = 2.5, in_secs = 1, length_secs = 2, volume = 0.5, fade_out_secs = 0.5},
	}
	log := Progress_Log {
		in_range  = true,
		monotonic = true,
	}
	r := run_export(request(segments, parts, "Placed", clips, audio), {}, log_progress, &log, nil)
	defer export.result_destroy(&r)
	if !expect_saved(t, r, "the export") {return}
	got := media_duration(t, r.saved.path)
	testing.expectf(t, abs(got - 4.0) <= DURATION_SLACK, "duration %v, want 4", got)
	types := stream_types(t, r.saved.path)
	testing.expectf(t, strings.contains(types, "video") && strings.contains(types, "audio"), "streams %q", types)
	testing.expect(t, log.calls > 0 && log.in_range && log.monotonic)
	testing.expectf(t, log.last > 0.99, "final progress %v", log.last)
	testing.expect_value(t, file_count(t, clips), 1)

	Window :: struct {
		from, length: f64,
		loud:         bool,
	}
	windows := []Window{{0, 0.35, false}, {0.9, 0.5, true}, {1.7, 0.6, false}, {2.6, 0.4, true}}
	for w in windows {
		db := max_volume_db(t, r.saved.path, w.from, w.length)
		if w.loud {
			testing.expectf(t, db > -30, "%.2f s: %.1f dB, want the tone", w.from, db)
		} else {
			testing.expectf(t, db < -60, "%.2f s: %.1f dB, want silence", w.from, db)
		}
	}
	fading := max_volume_db(t, r.saved.path, 0.5, 0.08)
	full := max_volume_db(t, r.saved.path, 0.9, 0.5)
	testing.expectf(t, fading < full - 6, "fade in: %.1f dB at its start, %.1f dB once in", fading, full)
}

@(test)
cancel_stops_the_export_and_deletes_its_output :: proc(t: ^testing.T) {
	dir, made := make_temp(t)
	if !made {return}
	defer os.remove_all(dir)
	segments, generated := make_segments(t, dir)
	if !generated {return}
	clips := join(dir, "clips")
	cancel := false
	log := Progress_Log {
		in_range         = true,
		monotonic        = true,
		cancel_on_encode = true,
		cancel           = &cancel,
	}
	parts := []export.Part{{BASE_MS, BASE_MS + 4000, 0.25, false, 1}}
	r := run_export(request(segments, parts, "cancelled", clips), {}, log_progress, &log, &cancel)
	defer export.result_destroy(&r)
	testing.expect(t, cancel, "the encode stage started")
	testing.expect_value(t, r.failure, export.Failure.Cancelled)
	testing.expect_value(t, file_count(t, clips), 0)
}

// A 4 s 640x360 recording, every frame a keyframe, as one segment the scan would report with its size.
@(private = "file")
make_large_segment :: proc(t: ^testing.T, dir: string) -> (segments: []buffer.Segment, ok: bool) {
	path := join(dir, "large.mp4")
	argv := []string {
		"ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
		"-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30",
		"-f", "lavfi", "-i", "sine=frequency=440",
		"-t", "4", "-c:v", "libx264", "-preset", "ultrafast", "-g", "1", "-pix_fmt", "yuv420p",
		"-c:a", "aac", "-shortest", path,
	}
	run_tool(t, argv) or_return
	info, err := os.stat(path, context.temp_allocator)
	if !testing.expectf(t, err == nil, "stat %s: %v", path, err) {return nil, false}
	segments = make([]buffer.Segment, 1, context.temp_allocator)
	segments[0] = buffer.Segment {
		filename      = "large.mp4",
		path          = path,
		size          = info.size,
		start_ms      = BASE_MS,
		end_ms        = BASE_MS + 4000,
		created_ms    = BASE_MS,
		modified_ms   = BASE_MS + 4000,
		duration_secs = 4,
	}
	return segments, true
}

// A copy for the clipboard stays lossless when it fits the limit, is re-encoded under the limit when it does
// not, and is refused, leaving nothing behind, when the limit cannot hold it at a watchable bitrate.
@(test)
share_copy_fits_the_size_limit :: proc(t: ^testing.T) {
	dir, made := make_temp(t)
	if !made {return}
	defer os.remove_all(dir)
	segments, generated := make_large_segment(t, dir)
	if !generated {return}
	req := clip(segments, BASE_MS, BASE_MS + 4000, join(dir, "saved"))
	saved := run_export(req, {}, nil, nil, nil)
	defer export.result_destroy(&saved)
	if !expect_saved(t, saved, "the lossless export") {return}
	lossless := saved.saved.size

	req.dir = join(dir, "roomy")
	roomy := run_export(req, {limit_bytes = lossless * 10}, nil, nil, nil)
	defer export.result_destroy(&roomy)
	if expect_saved(t, roomy, "the roomy copy") {
		size := roomy.saved.size
		testing.expectf(t, size == lossless, "a copy that fits is %d bytes, not the lossless %d", size, lossless)
	}

	req.dir = join(dir, "tight")
	limit := lossless / 3
	testing.expect(t, export.plan(req, {limit_bytes = limit}).fits, "the tight copy is not offered")
	tight := run_export(req, {limit_bytes = limit}, nil, nil, nil)
	defer export.result_destroy(&tight)
	if expect_saved(t, tight, "the tight copy") {
		size := tight.saved.size
		testing.expectf(t, size <= limit, "the copy is %d bytes, over the %d limit", size, limit)
		testing.expectf(t, strings.has_suffix(tight.saved.filename, "_clip.mp4"), "filename %q", tight.saved.filename)
		got := media_duration(t, tight.saved.path)
		testing.expectf(t, abs(got - 4) <= DURATION_SLACK, "duration %v, want 4", got)
		types := stream_types(t, tight.saved.path)
		testing.expectf(t, strings.contains(types, "video") && strings.contains(types, "audio"), "streams %q", types)
		testing.expect_value(t, file_count(t, req.dir), 1)
	}

	req.dir = join(dir, "tiny")
	testing.expect(t, !export.plan(req, {limit_bytes = 20_000}).fits, "a 20 kB copy of 4 s is offered")
	tiny := run_export(req, {limit_bytes = 20_000}, nil, nil, nil)
	defer export.result_destroy(&tiny)
	testing.expectf(t, tiny.failure == .Too_Long && tiny.limit_is_output, "a 20 kB copy of 4 s: %v", tiny)
	testing.expect_value(t, file_count(t, req.dir), 0)
}

// A copy expected to fit its limit as it is, because the scan undercounts its footage, but that comes out
// over the limit is re-encoded at the bitrate that fits instead.
@(test)
share_copy_that_comes_out_too_big_is_reencoded :: proc(t: ^testing.T) {
	dir, made := make_temp(t)
	if !made {return}
	defer os.remove_all(dir)
	segments, generated := make_large_segment(t, dir)
	if !generated {return}
	req := clip(segments, BASE_MS, BASE_MS + 4000, join(dir, "saved"))
	saved := run_export(req, {}, nil, nil, nil)
	defer export.result_destroy(&saved)
	if !expect_saved(t, saved, "the lossless export") {return}

	limit := saved.saved.size / 2
	segments[0].size = limit / 4
	plan := export.plan(req, {limit_bytes = limit})
	testing.expectf(t, plan.fits && plan.expected_bytes <= limit, "the copy is not expected to fit: %v", plan)
	req.dir = join(dir, "copy")
	copy := run_export(req, {limit_bytes = limit}, nil, nil, nil)
	defer export.result_destroy(&copy)
	if expect_saved(t, copy, "the copy that came out too big") {
		size := copy.saved.size
		testing.expectf(t, size <= limit, "the copy is %d bytes, over the %d limit", size, limit)
		got := media_duration(t, copy.saved.path)
		testing.expectf(t, abs(got - 4) <= DURATION_SLACK, "duration %v, want 4", got)
		testing.expect_value(t, file_count(t, req.dir), 1)
	}
}

// Discord keeps a clip that fits its size lossless, and otherwise encodes it in two passes that fill the size
// (here a copy limit smaller than Discord's) without going over it.
@(test)
discord_export_fills_its_size :: proc(t: ^testing.T) {
	dir, made := make_temp(t)
	if !made {return}
	defer os.remove_all(dir)
	segments, generated := make_large_segment(t, dir)
	if !generated {return}

	req := clip(segments, BASE_MS, BASE_MS + 4000, join(dir, "lossless"))
	lossless := run_export(req, {}, nil, nil, nil)
	defer export.result_destroy(&lossless)
	if !expect_saved(t, lossless, "the lossless export") {return}
	if !testing.expect(t, lossless.saved.size < export.DISCORD_BYTES, "the test footage is over Discord's size") {
		return
	}
	req.dir = join(dir, "discord")
	saved := run_export(req, {compression = .Discord}, nil, nil, nil)
	defer export.result_destroy(&saved)
	if expect_saved(t, saved, "the Discord save") {
		testing.expect_value(t, saved.saved.size, lossless.saved.size)
	}

	req.dir = join(dir, "copy")
	limit := lossless.saved.size / 3
	log := Progress_Log {
		in_range = true,
	}
	fitted := run_export(req, {compression = .Discord, limit_bytes = limit}, log_progress, &log, nil)
	defer export.result_destroy(&fitted)
	if !expect_saved(t, fitted, "the Discord copy") {return}
	size := fitted.saved.size
	testing.expectf(t, size <= limit, "the copy is %d bytes, over the %d limit", size, limit)
	testing.expectf(t, f64(size) >= 0.8 * f64(limit), "the copy is %d bytes, far under the %d limit", size, limit)
	got := media_duration(t, fitted.saved.path)
	testing.expectf(t, abs(got - 4) <= DURATION_SLACK, "duration %v, want 4", got)
	types := stream_types(t, fitted.saved.path)
	testing.expectf(t, strings.contains(types, "video") && strings.contains(types, "audio"), "streams %q", types)
	testing.expect_value(t, file_count(t, req.dir), 1)
	testing.expect(t, log.second_pass, "the copy was not encoded in two passes")
	// A copy this small can overshoot on the container alone, and its retry starts the progress over.
	testing.expect(t, log.in_range)
	testing.expectf(t, log.last > 0.99, "final progress %v", log.last)
}

// A clip saved at Original is the lossless cut; at Compact it is re-encoded into a valid, smaller MP4 of the
// same length, reporting progress throughout. Cancelling a compressed export leaves nothing.
@(test)
compressed_clip_export_is_smaller_and_valid :: proc(t: ^testing.T) {
	dir, made := make_temp(t)
	if !made {return}
	defer os.remove_all(dir)
	segments, generated := make_large_segment(t, dir)
	if !generated {return}

	req := clip(segments, BASE_MS, BASE_MS + 4000, join(dir, "original"))
	original := run_export(req, {compression = .Original}, nil, nil, nil)
	defer export.result_destroy(&original)
	if !expect_saved(t, original, "the Original export") {return}

	log := Progress_Log {
		in_range  = true,
		monotonic = true,
	}
	compact_dir := join(dir, "compact")
	req.dir = compact_dir
	compact := run_export(req, {compression = .Compact}, log_progress, &log, nil)
	defer export.result_destroy(&compact)
	if !expect_saved(t, compact, "the Compact export") {return}
	testing.expectf(
		t,
		compact.saved.size > 0 && compact.saved.size < original.saved.size,
		"Compact is %d bytes, Original %d",
		compact.saved.size,
		original.saved.size,
	)
	got := media_duration(t, compact.saved.path)
	testing.expectf(t, abs(got - 4) <= DURATION_SLACK, "duration %v, want 4", got)
	types := stream_types(t, compact.saved.path)
	testing.expectf(t, strings.contains(types, "video") && strings.contains(types, "audio"), "streams %q", types)
	probe := []string {
		"ffprobe",
		"-v",
		"error",
		"-show_entries",
		"format=format_name",
		"-of",
		"default=nw=1:nk=1",
		compact.saved.path,
	}
	format, _ := run_tool(t, probe)
	testing.expectf(t, strings.contains(format, "mp4"), "format %q", format)
	testing.expect(t, log.calls > 0 && log.in_range && log.monotonic)
	testing.expectf(t, log.last > 0.99, "final progress %v", log.last)
	testing.expect_value(t, file_count(t, compact_dir), 1)

	cancel := false
	cancel_log := Progress_Log {
		in_range         = true,
		monotonic        = true,
		cancel_on_encode = true,
		cancel           = &cancel,
	}
	cancelled_dir := join(dir, "cancelled")
	req.dir = cancelled_dir
	cancelled := run_export(req, {compression = .Compact}, log_progress, &cancel_log, &cancel)
	defer export.result_destroy(&cancelled)
	testing.expect(t, cancel, "the encode stage started")
	testing.expect_value(t, cancelled.failure, export.Failure.Cancelled)
	testing.expect_value(t, file_count(t, cancelled_dir), 0)
}
