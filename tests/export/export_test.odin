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

// Two consecutive 2 s segments in `dir`, as the buffer scan reports them.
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

@(test)
atempo_chain_keeps_factors_in_range :: proc(t: ^testing.T) {
	Vector :: struct {
		speed: f64,
		want:  string,
	}
	vectors := []Vector {
		{0.25, "atempo=0.5,atempo=0.5"},
		{0.5, "atempo=0.5"},
		{0.75, "atempo=0.75"},
		{1, "atempo=1.0"},
		{2, "atempo=2.0"},
		{3, "atempo=2.0,atempo=1.5"},
		{4, "atempo=2.0,atempo=2.0"},
		{8, "atempo=2.0,atempo=2.0,atempo=2.0"},
		{16, "atempo=2.0,atempo=2.0,atempo=2.0,atempo=2.0"},
		{0.1, "atempo=0.5,atempo=0.5,atempo=0.5,atempo=0.8"},
		{0.05, "atempo=0.5,atempo=0.5,atempo=0.5,atempo=0.8"},
		{0.15, "atempo=0.5,atempo=0.5,atempo=0.6"},
		{1.35, "atempo=1.35"},
		{100, "atempo=2.0,atempo=2.0,atempo=2.0,atempo=2.0"},
	}
	for v in vectors {
		got := export.atempo_chain(v.speed, context.temp_allocator)
		testing.expectf(t, got == v.want, "atempo_chain(%v): got %q, want %q", v.speed, got, v.want)
	}
}

@(test)
montage_is_lossless_matrix :: proc(t: ^testing.T) {
	plain := []export.Part{{0, 1000, 1, false, 1}, {2000, 3000, 1, false, 1}}
	sped := []export.Part{{0, 1000, 1, false, 1}, {2000, 3000, 2, false, 1}}
	nearly := []export.Part{{0, 1000, 1.005, false, 1.005}}
	muted := []export.Part{{0, 1000, 1, true, 1}}
	quiet := []export.Part{{0, 1000, 1, false, 1}, {2000, 3000, 1, false, 0.5}}
	loud := []export.Part{{0, 1000, 1, false, 1.5}}
	clips := []export.Audio_Clip{{path = `C:\music.mp3`, at_secs = 0.5, length_secs = 1, volume = 1}}
	Vector :: struct {
		parts: []export.Part,
		audio: []export.Audio_Clip,
		want:  bool,
	}
	vectors := []Vector {
		{plain, nil, true},
		{plain, clips, true},
		{nearly, nil, true},
		{quiet, nil, false},
		{loud, nil, false},
		{sped, nil, false},
		{muted, nil, false},
	}
	for v, i in vectors {
		req := export.Montage_Request {
			parts = v.parts,
			audio = v.audio,
		}
		testing.expectf(t, export.montage_is_lossless(req) == v.want, "vector %d", i)
	}
}

@(test)
single_segment_clip_argv_is_exact :: proc(t: ^testing.T) {
	argv := export.clip_single_argv(`C:\buf\seg one.mp4`, 1.5, 3.25, `C:\clips\out.mp4`, context.temp_allocator)
	want := []string {
		process.tool_path(.Ffmpeg),
		"-y",
		"-hide_banner",
		"-loglevel",
		"error",
		"-nostats",
		"-progress",
		"pipe:1",
		"-ss",
		"1.500",
		"-i",
		`C:\buf\seg one.mp4`,
		"-t",
		"3.250",
		"-c",
		"copy",
		"-map",
		"0",
		"-movflags",
		"+faststart",
		`C:\clips\out.mp4`,
	}
	if !testing.expect_value(t, len(argv), len(want)) {return}
	for arg, i in argv {
		testing.expectf(t, arg == want[i], "argument %d: got %q, want %q", i, arg, want[i])
	}
}

@(test)
concat_list_escapes_quotes_and_cuts_per_file :: proc(t: ^testing.T) {
	entries := []export.Concat_Entry {
		{path = `C:\b\it's.mp4`, inpoint = 0.5, has_inpoint = true},
		{path = `C:\b\two.mp4`},
		{path = `C:\b\three.mp4`, outpoint = 1.25, has_outpoint = true},
	}
	got := export.concat_list_text(entries, context.temp_allocator)
	want := "file 'C:\\b\\it'\\''s.mp4'\ninpoint 0.500\n" + "file 'C:\\b\\two.mp4'\n" +
		"file 'C:\\b\\three.mp4'\noutpoint 1.250\n"
	testing.expect_value(t, got, want)
}

@(test)
progress_lines_parse_microseconds :: proc(t: ^testing.T) {
	secs, ok := export.progress_seconds("out_time_us=1500000")
	testing.expect(t, ok && secs == 1.5)
	secs, ok = export.progress_seconds("out_time_ms=250000")
	testing.expect(t, ok && secs == 0.25)
	_, ok = export.progress_seconds("out_time_us=N/A")
	testing.expect(t, !ok)
	_, ok = export.progress_seconds("frame=12")
	testing.expect(t, !ok)
}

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
		want:             string,
	}
	vectors := []Vector {
		{BASE_MS + 1000, BASE_MS + 1000, "End time must be after start time"},
		{BASE_MS + 9000, BASE_MS + 9500, "No recorded segments cover the selected time range"},
		{BASE_MS + 1000, BASE_MS + 2500, "still recording"},
	}
	for v in vectors {
		req := export.Clip_Request{segments, v.start_ms, v.end_ms, "x", clips}
		r := export.export_clip(req, nil, nil, nil)
		testing.expect(t, !r.ok && !r.cancelled)
		testing.expectf(t, strings.contains(r.message, v.want), "message %q, want %q", r.message, v.want)
		export.result_destroy(&r)
	}

	montage := export.Montage_Request {
		segments  = segments,
		parts     = []export.Part {
			{BASE_MS, BASE_MS + 1000, 2, false, 1},
			{BASE_MS + 2100, BASE_MS + 2500, 1, false, 1},
		},
		clips_dir = clips,
	}
	r := export.export_montage(montage, nil, nil, nil)
	testing.expectf(t, !r.ok && strings.has_prefix(r.message, "Part 2: "), "message %q", r.message)
	testing.expect(t, strings.contains(r.message, "still recording"))
	export.result_destroy(&r)

	empty := export.export_montage({clips_dir = clips}, nil, nil, nil)
	testing.expect_value(t, empty.message, "Add at least one clip to the Editor")
	export.result_destroy(&empty)
	testing.expect_value(t, file_count(t, clips), 0)
}

@(test)
clip_export_cuts_one_and_several_segments :: proc(t: ^testing.T) {
	dir, made := make_temp(t)
	if !made {return}
	defer os.remove_all(dir)
	segments, generated := make_segments(t, dir)
	if !generated {return}
	clips := join(dir, "clips")

	Vector :: struct {
		start_ms, end_ms: i64,
		title:            string,
		want_secs:        f64,
	}
	vectors := []Vector {
		{BASE_MS + 500, BASE_MS + 1500, "single", 1.0},
		{BASE_MS + 500, BASE_MS + 3500, "span", 3.0},
	}
	for v in vectors {
		log := Progress_Log {
			in_range  = true,
			monotonic = true,
		}
		req := export.Clip_Request{segments, v.start_ms, v.end_ms, v.title, clips}
		r := export.export_clip(req, log_progress, &log, nil)
		defer export.result_destroy(&r)
		if !testing.expectf(t, r.ok, "%s: %s", v.title, r.message) {continue}
		suffix := strings.concatenate({"_", v.title, ".mp4"}, context.temp_allocator)
		testing.expectf(t, strings.has_suffix(r.saved.filename, suffix), "filename %q", r.saved.filename)
		testing.expect(t, os.is_file(r.saved.path))
		testing.expect(t, r.saved.size > 0)
		got := media_duration(t, r.saved.path)
		testing.expectf(
			t,
			abs(got - v.want_secs) <= DURATION_SLACK,
			"%s: duration %v, want %v",
			v.title,
			got,
			v.want_secs,
		)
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
	req := export.Montage_Request {
		segments  = segments,
		parts     = []export.Part {
			{BASE_MS + 200, BASE_MS + 1200, 1, false, 1},
			{BASE_MS + 2500, BASE_MS + 3500, 1, false, 1},
		},
		title     = "lossless",
		clips_dir = clips,
		audio     = []export.Audio_Clip{{path = join(dir, "missing.m4a"), length_secs = 1, volume = 1}},
	}
	r := export.export_montage(req, nil, nil, nil)
	defer export.result_destroy(&r)
	if !testing.expectf(t, r.ok, "export failed: %s", r.message) {return}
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
	req := export.Montage_Request {
		segments  = segments,
		parts     = parts,
		title     = "Ramp Mix",
		clips_dir = clips,
		audio     = []export.Audio_Clip{{path = music, at_secs = 1, in_secs = 0.2, length_secs = 0.8, volume = 0.5}},
	}
	log := Progress_Log {
		in_range  = true,
		monotonic = true,
	}
	r := export.export_montage_with(req, {skip_nvenc = true}, log_progress, &log, nil)
	defer export.result_destroy(&r)
	if !testing.expectf(t, r.ok, "export failed: %s", r.message) {return}
	testing.expect(t, strings.has_suffix(r.saved.filename, "_Ramp_Mix.mp4"))
	got := media_duration(t, r.saved.path)
	testing.expectf(t, abs(got - 3.0) <= DURATION_SLACK, "duration %v, want 3", got)
	types := stream_types(t, r.saved.path)
	testing.expectf(t, strings.contains(types, "video") && strings.contains(types, "audio"), "streams %q", types)
	testing.expect(t, log.calls > 0 && log.in_range && log.monotonic)
	testing.expectf(t, log.last > 0.99, "final progress %v", log.last)
	testing.expect_value(t, file_count(t, clips), 1)
}

// The mix filter pads the stitched audio to the video's length, or stands silence in for it, and lays every clip
// that starts before the end over it with its volume, fades and delay; the argv seeks and cuts each clip's file.
@(test)
audio_mix_filter_and_argv_place_the_clips :: proc(t: ^testing.T) {
	clips := []export.Audio_Clip {
		{path = `C:\a.m4a`, at_secs = 0.5, in_secs = 0, length_secs = 1, volume = 1, fade_in_secs = 0.3},
		{path = `C:\b.mp3`, at_secs = 2.5, in_secs = 1, length_secs = 1, volume = 0.5, fade_out_secs = 0.5},
		{path = `C:\late.mp3`, at_secs = 4, length_secs = 1, volume = 1},
		{path = `C:\empty.mp3`, at_secs = 1, length_secs = 0, volume = 1},
	}
	FORMAT :: "aformat=sample_rates=48000:channel_layouts=stereo"
	want :=
		"[0:a]" + FORMAT + ",apad,atrim=duration=4.000[base];" +
		"[1:a]" + FORMAT + ",asetpts=PTS-STARTPTS,volume=1.000,afade=t=in:st=0:d=0.300,adelay=500:all=1[c1];" +
		"[2:a]" + FORMAT + ",asetpts=PTS-STARTPTS,volume=0.500,afade=t=out:st=0.500:d=0.500,adelay=2500:all=1[c2];" +
		"[base][c1][c2]amix=inputs=3:duration=first:dropout_transition=0:normalize=0[aout]"
	testing.expect_value(t, export.audio_mix_filter(clips, true, 4, context.temp_allocator), want)

	// Without stitched audio the base is silence; a gain over 4 is clamped and fades longer than the clip
	// cover it.
	odd := []export.Audio_Clip {
		{path = `C:\a.m4a`, at_secs = 0, length_secs = 2, volume = 9, fade_in_secs = 3, fade_out_secs = 3},
	}
	want =
		"anullsrc=r=48000:cl=stereo,atrim=duration=3.500[base];" +
		"[1:a]" + FORMAT + ",asetpts=PTS-STARTPTS,volume=4.000,afade=t=in:st=0:d=2.000," +
		"afade=t=out:st=0.000:d=2.000,adelay=0:all=1[c1];" +
		"[base][c1]amix=inputs=2:duration=first:dropout_transition=0:normalize=0[aout]"
	testing.expect_value(t, export.audio_mix_filter(odd, false, 3.5, context.temp_allocator), want)

	// No clip plays: the base alone is the output.
	testing.expect_value(
		t,
		export.audio_mix_filter(clips[2:], false, 4, context.temp_allocator),
		"anullsrc=r=48000:cl=stereo,atrim=duration=4.000[aout]",
	)

	argv := export.audio_mix_argv(`C:\work\stitched.mp4`, clips, true, 4, 0, `C:\clips\out.mp4`, context.temp_allocator)
	want_argv := []string {
		process.tool_path(.Ffmpeg),
		"-y",
		"-hide_banner",
		"-loglevel",
		"error",
		"-nostats",
		"-progress",
		"pipe:1",
		"-i",
		`C:\work\stitched.mp4`,
		"-ss",
		"0.000",
		"-t",
		"1.000",
		"-i",
		`C:\a.m4a`,
		"-ss",
		"1.000",
		"-t",
		"1.000",
		"-i",
		`C:\b.mp3`,
		"-filter_complex",
		export.audio_mix_filter(clips, true, 4, context.temp_allocator),
		"-map",
		"0:v:0",
		"-map",
		"[aout]",
		"-c:v",
		"copy",
		"-c:a",
		"aac",
		"-b:a",
		"192k",
		"-movflags",
		"+faststart",
		`C:\clips\out.mp4`,
	}
	if !testing.expectf(t, len(argv) == len(want_argv), "%d arguments, want %d", len(argv), len(want_argv)) {return}
	for arg, i in argv {
		testing.expectf(t, arg == want_argv[i], "argument %d: got %q, want %q", i, arg, want_argv[i])
	}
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
	req := export.Montage_Request {
		segments  = segments,
		parts     = []export.Part{{BASE_MS, BASE_MS + 2000, 1, true, 1}, {BASE_MS + 2000, BASE_MS + 4000, 1, true, 1}},
		title     = "Placed",
		clips_dir = clips,
		audio     = []export.Audio_Clip {
			{path = tone, at_secs = 0.5, in_secs = 0, length_secs = 1, volume = 1, fade_in_secs = 0.3},
			{path = tone, at_secs = 2.5, in_secs = 1, length_secs = 2, volume = 0.5, fade_out_secs = 0.5},
		},
	}
	log := Progress_Log {
		in_range  = true,
		monotonic = true,
	}
	r := export.export_montage_with(req, {skip_nvenc = true}, log_progress, &log, nil)
	defer export.result_destroy(&r)
	if !testing.expectf(t, r.ok, "export failed: %s", r.message) {return}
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
	req := export.Montage_Request {
		segments  = segments,
		parts     = []export.Part{{BASE_MS, BASE_MS + 4000, 0.25, false, 1}},
		title     = "cancelled",
		clips_dir = clips,
	}
	r := export.export_montage_with(req, {skip_nvenc = true}, log_progress, &log, &cancel)
	defer export.result_destroy(&r)
	testing.expect(t, cancel, "the encode stage started")
	testing.expect(t, r.cancelled && !r.ok)
	testing.expect_value(t, r.message, "Export cancelled")
	testing.expect_value(t, file_count(t, clips), 0)
}

// The picture height a fitted copy is scaled to steps down only as the bitrate thins, and never above the
// source.
@(test)
fit_height_steps_down_with_the_bitrate :: proc(t: ^testing.T) {
	Vector :: struct {
		width, height: int,
		fps:           f64,
		kbps:          int,
		want:          int,
	}
	vectors := []Vector {
		{2560, 1440, 60, 30_000, 0},
		{2560, 1440, 60, 8_000, 1080},
		{2560, 1440, 60, 3_000, 720},
		{2560, 1440, 60, 500, 480},
		{1280, 720, 60, 1_000, 480},
		{854, 480, 30, 100, 0},
		{2560, 1440, 60, 0, 0},
		{0, 0, 60, 8_000, 0},
	}
	for v in vectors {
		got := export.fit_height(v.width, v.height, v.fps, v.kbps)
		testing.expectf(t, got == v.want, "%dx%d at %d kbit/s: height %d, want %d", v.width, v.height, v.kbps, got, v.want)
	}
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
	req := export.Montage_Request {
		segments  = segments,
		parts     = []export.Part{{BASE_MS, BASE_MS + 4000, 1, false, 1}},
		clips_dir = join(dir, "saved"),
	}
	saved := export.export_montage(req, nil, nil, nil)
	defer export.result_destroy(&saved)
	if !testing.expectf(t, saved.ok, "the lossless export failed: %s", saved.message) {return}
	lossless := saved.saved.size
	options := export.Montage_Options {
		skip_nvenc = true,
		fallback   = "clip",
	}

	req.clips_dir = join(dir, "roomy")
	roomy := export.export_share(req, lossless * 10, options, nil, nil, nil)
	defer export.result_destroy(&roomy)
	if testing.expectf(t, roomy.ok, "the roomy copy failed: %s", roomy.message) {
		size := roomy.saved.size
		testing.expectf(t, size == lossless, "a copy that fits is %d bytes, not the lossless %d", size, lossless)
	}

	req.clips_dir = join(dir, "tight")
	limit := lossless / 3
	tight := export.export_share(req, limit, options, nil, nil, nil)
	defer export.result_destroy(&tight)
	if testing.expectf(t, tight.ok, "the tight copy failed: %s", tight.message) {
		size := tight.saved.size
		testing.expectf(t, size <= limit, "the copy is %d bytes, over the %d limit", size, limit)
		testing.expectf(t, strings.has_suffix(tight.saved.filename, "_clip.mp4"), "filename %q", tight.saved.filename)
		got := media_duration(t, tight.saved.path)
		testing.expectf(t, abs(got - 4) <= DURATION_SLACK, "duration %v, want 4", got)
		types := stream_types(t, tight.saved.path)
		testing.expectf(t, strings.contains(types, "video") && strings.contains(types, "audio"), "streams %q", types)
		testing.expect_value(t, file_count(t, req.clips_dir), 1)
	}

	req.clips_dir = join(dir, "tiny")
	tiny := export.export_share(req, 20_000, options, nil, nil, nil)
	defer export.result_destroy(&tiny)
	testing.expect(t, !tiny.ok && !tiny.cancelled, "a 20 kB copy of 4 s was made")
	testing.expectf(t, strings.contains(tiny.message, "cannot fit"), "message %q", tiny.message)
	testing.expect_value(t, file_count(t, req.clips_dir), 0)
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

	lossless_req := export.Clip_Request{segments, BASE_MS, BASE_MS + 4000, "lossless", join(dir, "lossless")}
	lossless := export.export_clip(lossless_req, nil, nil, nil)
	defer export.result_destroy(&lossless)
	if !testing.expectf(t, lossless.ok, "the lossless export failed: %s", lossless.message) {return}
	if !testing.expect(t, lossless.saved.size < export.DISCORD_BYTES, "the test footage is over Discord's size") {
		return
	}
	saved_req := export.Clip_Request{segments, BASE_MS, BASE_MS + 4000, "discord", join(dir, "discord")}
	saved := export.export_clip_with(saved_req, {compression = .Discord}, nil, nil, nil)
	defer export.result_destroy(&saved)
	if testing.expectf(t, saved.ok, "the Discord save failed: %s", saved.message) {
		testing.expect_value(t, saved.saved.size, lossless.saved.size)
		testing.expectf(t, strings.has_suffix(saved.saved.filename, "_discord.mp4"), "filename %q", saved.saved.filename)
	}

	req := export.Montage_Request {
		segments  = segments,
		parts     = []export.Part{{BASE_MS, BASE_MS + 4000, 1, false, 1}},
		clips_dir = join(dir, "copy"),
	}
	limit := lossless.saved.size / 3
	log := Progress_Log {
		in_range = true,
	}
	options := export.Montage_Options {
		compression = .Discord,
		fallback    = "clip",
	}
	fitted := export.export_share(req, limit, options, log_progress, &log, nil)
	defer export.result_destroy(&fitted)
	if !testing.expectf(t, fitted.ok, "the Discord copy failed: %s", fitted.message) {return}
	size := fitted.saved.size
	testing.expectf(t, size <= limit, "the copy is %d bytes, over the %d limit", size, limit)
	testing.expectf(t, f64(size) >= 0.8 * f64(limit), "the copy is %d bytes, far under the %d limit", size, limit)
	got := media_duration(t, fitted.saved.path)
	testing.expectf(t, abs(got - 4) <= DURATION_SLACK, "duration %v, want 4", got)
	types := stream_types(t, fitted.saved.path)
	testing.expectf(t, strings.contains(types, "video") && strings.contains(types, "audio"), "streams %q", types)
	testing.expect_value(t, file_count(t, req.clips_dir), 1)
	testing.expect(t, log.second_pass, "the copy was not encoded in two passes")
	// A copy this small can overshoot on the container alone, and its retry starts the progress over.
	testing.expect(t, log.in_range)
	testing.expectf(t, log.last > 0.99, "final progress %v", log.last)
}

// The expected size of an export: the footage's at Original, the bitrate caps' when a compression is smaller,
// and at Discord the footage's while it fits, else what two passes aim at.
@(test)
estimate_size_follows_compression :: proc(t: ^testing.T) {
	// A minute recorded at 50 Mbit/s, of which ten seconds are exported.
	segments := []buffer.Segment{{start_ms = 0, end_ms = 60_000, duration_secs = 60, size = 375_000_000}}
	req := export.Montage_Request {
		segments = segments,
		parts    = []export.Part{{0, 10_000, 1, false, 1}},
	}
	near :: proc(got, want: i64) -> bool {return abs(got - want) <= 1}
	original := export.estimate_size(req, .Original)
	testing.expectf(t, near(original, 62_500_000), "Original is %d", original)
	// Smaller is capped at 12000 + 160 kbit/s, Compact at 5000 + 128.
	smaller := export.estimate_size(req, .Smaller)
	testing.expectf(t, near(smaller, 15_200_000), "Smaller is %d", smaller)
	compact := export.estimate_size(req, .Compact)
	testing.expectf(t, near(compact, 6_410_000), "Compact is %d", compact)
	// Too big for Discord, it is the 97% of 50 MB two passes aim at.
	discord := export.estimate_size(req, .Discord)
	testing.expectf(t, near(discord, 48_500_000), "Discord is %d", discord)
	// At 2x the part plays half as long, and fits Discord as it is.
	req.parts = []export.Part{{0, 10_000, 2, false, 1}}
	fast := export.estimate_size(req, .Original)
	testing.expectf(t, near(fast, 31_250_000), "Original at 2x is %d", fast)
	fast_discord := export.estimate_size(req, .Discord)
	testing.expectf(t, near(fast_discord, 31_250_000), "Discord at 2x is %d", fast_discord)
}

// Whether `flag` is directly followed by `value` somewhere in `argv`.
@(private = "file")
has_pair :: proc(argv: []string, flag, value: string) -> bool {
	for arg, i in argv[:max(len(argv) - 1, 0)] {
		if arg == flag && argv[i + 1] == value {return true}
	}
	return false
}

@(private = "file")
has_arg :: proc(argv: []string, value: string) -> bool {
	for arg in argv {
		if arg == value {return true}
	}
	return false
}

// At Original a re-encoded part keeps the exact argv it always had, for both encoders.
@(test)
original_part_encode_argv_is_unchanged :: proc(t: ^testing.T) {
	pieces := []export.Piece{{path = `C:\buf\seg.mp4`, in_secs = 1.5, length_secs = 2, has_audio = true}}
	for encoder in export.Encoder {
		p := export.Part_Encode {
			pieces  = pieces,
			speed   = 1,
			volume  = 1,
			fps     = "60/1",
			encoder = encoder,
		}
		argv := export.part_encode_argv(p, `C:\work\part_0.mp4`, context.temp_allocator)
		codec, preset, quality_flag := "libx264", "veryfast", "-crf"
		if encoder == .Nvenc {codec, preset, quality_flag = "h264_nvenc", "p4", "-cq"}
		want := []string {
			process.tool_path(.Ffmpeg),
			"-y",
			"-hide_banner",
			"-loglevel",
			"error",
			"-nostats",
			"-progress",
			"pipe:1",
			"-ss",
			"1.500",
			"-t",
			"2.000",
			"-i",
			`C:\buf\seg.mp4`,
			"-filter_complex",
			export.part_filter(p, context.temp_allocator),
			"-map",
			"[v]",
			"-map",
			"[a]",
			"-c:v",
			codec,
			"-preset",
			preset,
			quality_flag,
			"20",
			"-pix_fmt",
			"yuv420p",
			"-c:a",
			"aac",
			"-b:a",
			"192k",
			"-ar",
			"48000",
			"-movflags",
			"+faststart",
			`C:\work\part_0.mp4`,
		}
		if !testing.expectf(t, len(argv) == len(want), "%v: %d arguments, want %d", encoder, len(argv), len(want)) {
			continue
		}
		for arg, i in argv {
			testing.expectf(t, arg == want[i], "%v argument %d: got %q, want %q", encoder, i, arg, want[i])
		}
	}
}

// Smaller and Compact re-encode at their constant quality under a bitrate cap, with their audio rate; NVENC
// gets no average bitrate so it honours -cq.
@(test)
compressed_part_encode_argv_sets_quality_caps_and_audio :: proc(t: ^testing.T) {
	Vector :: struct {
		compression:             export.Compression,
		encoder:                 export.Encoder,
		quality_flag, quality:   string,
		maxrate, bufsize, audio: string,
	}
	vectors := []Vector {
		{.Smaller, .X264, "-crf", "27", "12000k", "24000k", "160k"},
		{.Smaller, .Nvenc, "-cq", "27", "12000k", "24000k", "160k"},
		{.Compact, .X264, "-crf", "31", "5000k", "10000k", "128k"},
		{.Compact, .Nvenc, "-cq", "31", "5000k", "10000k", "128k"},
	}
	pieces := []export.Piece{{path = `C:\buf\seg.mp4`, in_secs = 0, length_secs = 3, has_audio = true}}
	for v in vectors {
		p := export.Part_Encode {
			pieces      = pieces,
			speed       = 1,
			volume      = 1,
			fps         = export.compression_fps(v.compression, "144/1"),
			encoder     = v.encoder,
			compression = v.compression,
			height      = export.compression_height(v.compression, 1440),
		}
		argv := export.part_encode_argv(p, `C:\work\part_0.mp4`, context.temp_allocator)
		name := v.compression
		flag, quality := v.quality_flag, v.quality
		testing.expectf(t, has_pair(argv, flag, quality), "%v %v: no %s %s", name, v.encoder, flag, quality)
		testing.expectf(t, has_pair(argv, "-maxrate", v.maxrate), "%v %v: maxrate", name, v.encoder)
		testing.expectf(t, has_pair(argv, "-bufsize", v.bufsize), "%v %v: bufsize", name, v.encoder)
		testing.expectf(t, has_pair(argv, "-b:a", v.audio), "%v %v: audio", name, v.encoder)
		testing.expectf(t, has_pair(argv, "-b:v", "0") == (v.encoder == .Nvenc), "%v %v: -b:v", name, v.encoder)
		codec := "h264_nvenc" if v.encoder == .Nvenc else "libx264"
		testing.expectf(t, has_pair(argv, "-c:v", codec), "%v %v: codec", name, v.encoder)
		testing.expect(t, has_arg(argv, "+faststart"))
		filter := export.part_filter(p, context.temp_allocator)
		want_scale := "scale=-2:1080" if v.compression == .Smaller else "scale=-2:720"
		testing.expectf(t, strings.contains(filter, want_scale), "%v filter %q", name, filter)
		want_fps := ",fps=144/1," if v.compression == .Smaller else ",fps=60,"
		testing.expectf(t, strings.contains(filter, want_fps), "%v filter %q", name, filter)
	}
}

// A compression caps the picture height and frame rate only when the source exceeds them.
@(test)
compression_caps_height_and_fps :: proc(t: ^testing.T) {
	testing.expect_value(t, export.compression_height(.Original, 2160), 0)
	testing.expect_value(t, export.compression_height(.Smaller, 1440), 1080)
	testing.expect_value(t, export.compression_height(.Smaller, 1080), 0)
	testing.expect_value(t, export.compression_height(.Compact, 1080), 720)
	testing.expect_value(t, export.compression_height(.Compact, 480), 0)
	testing.expect_value(t, export.compression_height(.Compact, 0), 0)
	testing.expect_value(t, export.compression_fps(.Original, "240/1"), "240/1")
	testing.expect_value(t, export.compression_fps(.Smaller, "240/1"), "240/1")
	testing.expect_value(t, export.compression_fps(.Compact, "240/1"), "60")
	testing.expect_value(t, export.compression_fps(.Compact, "60000/1001"), "60000/1001")
	testing.expect_value(t, export.compression_fps(.Compact, "30/1"), "30/1")
	testing.expect_value(t, export.compression_fps(.Compact, ""), "")
}

// A clip saved at Original is export_clip's lossless cut; at Compact it is re-encoded into a valid, smaller
// MP4 of the same length, reporting progress throughout. Cancelling a compressed export leaves nothing.
@(test)
compressed_clip_export_is_smaller_and_valid :: proc(t: ^testing.T) {
	dir, made := make_temp(t)
	if !made {return}
	defer os.remove_all(dir)
	segments, generated := make_large_segment(t, dir)
	if !generated {return}

	lossless_req := export.Clip_Request{segments, BASE_MS, BASE_MS + 4000, "lossless", join(dir, "lossless")}
	lossless := export.export_clip(lossless_req, nil, nil, nil)
	defer export.result_destroy(&lossless)
	if !testing.expectf(t, lossless.ok, "the lossless export failed: %s", lossless.message) {return}

	original_req := export.Clip_Request{segments, BASE_MS, BASE_MS + 4000, "original", join(dir, "original")}
	original := export.export_clip_with(original_req, {compression = .Original}, nil, nil, nil)
	defer export.result_destroy(&original)
	if !testing.expectf(t, original.ok, "the Original export failed: %s", original.message) {return}
	testing.expect_value(t, original.saved.size, lossless.saved.size)

	log := Progress_Log {
		in_range  = true,
		monotonic = true,
	}
	compact_req := export.Clip_Request{segments, BASE_MS, BASE_MS + 4000, "compact", join(dir, "compact")}
	options := export.Montage_Options {
		skip_nvenc  = true,
		compression = .Compact,
	}
	compact := export.export_clip_with(compact_req, options, log_progress, &log, nil)
	defer export.result_destroy(&compact)
	if !testing.expectf(t, compact.ok, "the Compact export failed: %s", compact.message) {return}
	filename := compact.saved.filename
	testing.expectf(t, strings.has_suffix(filename, "_compact.mp4"), "filename %q", filename)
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
	testing.expect_value(t, file_count(t, compact_req.clips_dir), 1)

	cancel := false
	cancel_log := Progress_Log {
		in_range         = true,
		monotonic        = true,
		cancel_on_encode = true,
		cancel           = &cancel,
	}
	cancelled_req := export.Clip_Request{segments, BASE_MS, BASE_MS + 4000, "cancelled", join(dir, "cancelled")}
	cancelled := export.export_clip_with(cancelled_req, options, log_progress, &cancel_log, &cancel)
	defer export.result_destroy(&cancelled)
	testing.expect(t, cancel, "the encode stage started")
	testing.expect(t, cancelled.cancelled && !cancelled.ok)
	testing.expect_value(t, file_count(t, cancelled_req.clips_dir), 0)
}
