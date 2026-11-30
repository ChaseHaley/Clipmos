package waveform_test

import "core:os"
import "core:slice"
import "core:testing"
import "clipmos:process"
import "clipmos:waveform"

// Little-endian s16 PCM of `samples`, allocated with the temp allocator.
@(private = "file")
pcm_of :: proc(samples: []i16) -> []u8 {
	out := make([]u8, 2 * len(samples), context.temp_allocator)
	for s, i in samples {
		out[2 * i] = u8(u16(s) & 0xff)
		out[2 * i + 1] = u8(u16(s) >> 8)
	}
	return out
}

// Buckets with `value` each, allocated with the temp allocator.
@(private = "file")
flat :: proc(count: int, value: u8) -> []u8 {
	out := make([]u8, count, context.temp_allocator)
	slice.fill(out, value)
	return out
}

@(private = "file")
expect_columns :: proc(t: ^testing.T, got, want: []f32, loc := #caller_location) {
	testing.expect_value(t, len(got), len(want), loc)
	for i in 0 ..< min(len(got), len(want)) {
		if abs(got[i] - want[i]) > 0.002 {
			testing.expectf(t, false, "column %d: got %v, want %v (all: %v)", i, got[i], want[i], got, loc = loc)
			return
		}
	}
}

@(private = "file")
append_le :: proc(b: ^[dynamic]u8, value: int, size: int) {
	for i in 0 ..< size {append(b, u8(value >> uint(8 * i)))}
}

// Writes `samples` as a mono 16-bit PCM WAV at waveform.SAMPLE_RATE, which ffmpeg decodes back to the same
// samples.
@(private = "file")
write_wav :: proc(t: ^testing.T, path: string, samples: []i16) -> bool {
	pcm := pcm_of(samples)
	b := make([dynamic]u8, context.temp_allocator)
	append(&b, "RIFF")
	append_le(&b, 36 + len(pcm), 4)
	append(&b, "WAVEfmt ")
	append_le(&b, 16, 4)
	// PCM, one channel, the rate, bytes per second, bytes per sample frame, bits per sample.
	append_le(&b, 1, 2)
	append_le(&b, 1, 2)
	append_le(&b, waveform.SAMPLE_RATE, 4)
	append_le(&b, 2 * waveform.SAMPLE_RATE, 4)
	append_le(&b, 2, 2)
	append_le(&b, 16, 2)
	append(&b, "data")
	append_le(&b, len(pcm), 4)
	append(&b, ..pcm)
	err := os.write_entire_file(path, b[:])
	return testing.expectf(t, err == nil, "could not write %s: %v", path, err)
}

// Each 10 ms bucket is the loudest sample in it, of either sign, scaled to 0..255 and rounded; a trailing
// partial bucket counts.
@(test)
decode_takes_the_loudest_sample_of_each_bucket :: proc(t: ^testing.T) {
	root, temp_error := os.make_directory_temp("", "clipmos-waveform-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(root)
	defer {_ = os.remove_all(root)}
	tools: process.Tools
	process.tools_init(&tools, "")
	defer process.tools_destroy(&tools)

	samples := make([]i16, 2 * waveform.SAMPLES_PER_BUCKET + 3, context.temp_allocator)
	samples[5] = 16384
	samples[6] = -32768
	samples[waveform.SAMPLES_PER_BUCKET + 10] = -100
	samples[2 * waveform.SAMPLES_PER_BUCKET + 1] = 32767
	path, _ := os.join_path({root, "peaks.wav"}, context.temp_allocator)
	if !write_wav(t, path, samples) {return}
	buckets, _, status := waveform.decode(&tools, path, 0, 0, nil)
	defer delete(buckets)
	testing.expect_value(t, status, waveform.Decode_Status.Ok)
	testing.expectf(t, slice.equal(buckets, []u8{255, 1, 255}), "buckets %v", buckets)

	silent, _ := os.join_path({root, "silent.wav"}, context.temp_allocator)
	if !write_wav(t, silent, make([]i16, 40, context.temp_allocator)) {return}
	quiet, _, quiet_status := waveform.decode(&tools, silent, 0, 0, nil)
	defer delete(quiet)
	testing.expect_value(t, quiet_status, waveform.Decode_Status.Ok)
	testing.expect(t, slice.equal(quiet, []u8{0}), "silence is not one empty bucket")
}

@(test)
columns_fold_buckets_and_leave_the_rest :: proc(t: ^testing.T) {
	// One second: 50 quiet buckets, then 50 loud ones.
	buckets := make([]u8, 100)
	slice.fill(buckets[:50], 51)
	slice.fill(buckets[50:], 255)
	peaks := waveform.peaks_make(buckets)
	defer waveform.peaks_destroy(&peaks)
	out: [4]f32
	waveform.file_columns(out[:], 0, 1, peaks)
	expect_columns(t, out[:], {0.2, 0.2, 1, 1})
	// A range reaching past both ends of the file is silent outside it.
	waveform.file_columns(out[:], -1, 3, peaks)
	expect_columns(t, out[:], {0, 1, 0, 0})
	// A column straddling the quiet/loud edge takes the loud side.
	cols3: [3]f32
	waveform.file_columns(cols3[:], 0, 1, peaks)
	expect_columns(t, cols3[:], {0.2, 1, 1})
	// A range wholly outside the file.
	waveform.file_columns(out[:], 5, 6, peaks)
	expect_columns(t, out[:], {0, 0, 0, 0})
}

@(test)
columns_narrower_than_a_bucket_take_its_value :: proc(t: ^testing.T) {
	peaks := waveform.peaks_make(slice.clone([]u8{0, 255, 51}))
	defer waveform.peaks_destroy(&peaks)
	out: [6]f32
	// 0.03 s over 6 columns: two columns per bucket.
	waveform.file_columns(out[:], 0, 0.03, peaks)
	expect_columns(t, out[:], {0, 0, 1, 1, 0.2, 0.2})
}

// Columns spanning whole blocks of buckets and the partial block after them show the loudest bucket in them.
@(test)
columns_wider_than_blocks_show_their_loudest_bucket :: proc(t: ^testing.T) {
	buckets := make([]u8, 3 * waveform.BLOCK_BUCKETS + 10)
	buckets[3] = 153
	buckets[waveform.BLOCK_BUCKETS + 17] = 255
	buckets[2 * waveform.BLOCK_BUCKETS + 3] = 51
	buckets[3 * waveform.BLOCK_BUCKETS + 5] = 102
	peaks := waveform.peaks_make(buckets)
	defer waveform.peaks_destroy(&peaks)
	out: [3]f32
	waveform.file_columns(out[:], 0, 30, peaks)
	expect_columns(t, out[:], {0.6, 1, 0.2})
	one: [1]f32
	waveform.file_columns(one[:], 0, 30.1, peaks)
	expect_columns(t, one[:], {1})
	waveform.file_columns(one[:], 20, 30.1, peaks)
	expect_columns(t, one[:], {0.4})
}

// Columns overlapping a footage file that is not analysed yet show -1; the rest keep their value.
@(test)
footage_not_analysed_marks_the_columns_it_overlaps :: proc(t: ^testing.T) {
	f: waveform.Footage
	defer waveform.footage_destroy(&f)
	out: [4]f32
	waveform.footage_mark_unknown(out[:], 0, 4, 1.5, 0.7, &f)
	expect_columns(t, out[:], {0, -1, -1, 0})
	out = {}
	waveform.footage_mark_unknown(out[:], 0, 4, -10, 10.5, &f)
	waveform.footage_mark_unknown(out[:], 0, 4, 3.9, 46.1, &f)
	expect_columns(t, out[:], {-1, 0, 0, -1})
	out = {}
	waveform.footage_mark_unknown(out[:], 0, 4, 2, 0, &f)
	expect_columns(t, out[:], {0, 0, 0, 0})
}

@(test)
columns_of_nothing_stay_silent :: proc(t: ^testing.T) {
	empty := waveform.peaks_make(nil)
	defer waveform.peaks_destroy(&empty)
	peaks := waveform.peaks_make(slice.clone([]u8{255}))
	defer waveform.peaks_destroy(&peaks)
	out: [2]f32
	waveform.file_columns(out[:], 0, 1, empty)
	waveform.file_columns(out[:], 1, 1, peaks)
	expect_columns(t, out[:], {0, 0})
	waveform.file_columns(nil, 0, 1, peaks)
}

@(test)
footage_plan_merges_contiguous_missing_chunks :: proc(t: ^testing.T) {
	f: waveform.Footage
	defer waveform.footage_destroy(&f)
	runs: [dynamic]waveform.Run
	defer delete(runs)
	// Footage lasting 160 s that starts 5 s before the view: chunks 0..15, in two runs of at most 12.
	waveform.footage_plan(&f, 0, 1000, -5, 160, 0, &runs)
	testing.expect(t, slice.equal(runs[:], []waveform.Run{{0, 12}, {12, 4}}))
	// Everything is pending, so nothing is asked again.
	clear(&runs)
	waveform.footage_plan(&f, 0, 1000, -5, 160, 0, &runs)
	testing.expect_value(t, len(runs), 0)
	// A view inside the file asks only for the chunks it overlaps, and a stored chunk splits the runs.
	f2: waveform.Footage
	defer waveform.footage_destroy(&f2)
	waveform.footage_finish(&f2, {first = 2, count = 1}, flat(waveform.CHUNK_BUCKETS, 1), .Ok, false, 0)
	waveform.footage_plan(&f2, 15, 45, 0, 3600, 0, &runs)
	testing.expect(t, slice.equal(runs[:], []waveform.Run{{1, 1}, {3, 2}}))
	// A view before the file's start or past its footage asks for nothing.
	clear(&runs)
	waveform.footage_plan(&f2, 0, 10, 20, 100, 0, &runs)
	waveform.footage_plan(&f2, 0, 10, -200, 100, 0, &runs)
	testing.expect_value(t, len(runs), 0)
}

// A run of the file OBS is writing that comes back short leaves the rest of its chunks unknown and asks
// again later; once OBS is done with the file the same short output is final.
@(test)
footage_finish_retries_partial_chunks_of_the_live_file :: proc(t: ^testing.T) {
	f: waveform.Footage
	defer waveform.footage_destroy(&f)
	runs: [dynamic]waveform.Run
	defer delete(runs)
	waveform.footage_plan(&f, 0, 30, 0, 30, 0, &runs)
	testing.expect(t, slice.equal(runs[:], []waveform.Run{{0, 3}}))
	// The file OBS is writing gave 1.5 chunks: from 15 s on the 30 s view in 5 s columns is unknown.
	buckets := flat(waveform.CHUNK_BUCKETS + waveform.CHUNK_BUCKETS / 2, 10)
	waveform.footage_finish(&f, runs[0], buckets, .Ok, true, 1000)
	out: [6]f32
	waveform.footage_mark_unknown(out[:], 0, 30, 0, 30, &f)
	expect_columns(t, out[:], {0, 0, 0, -1, -1, -1})
	clear(&runs)
	waveform.footage_plan(&f, 0, 30, 0, 30, 1000 + waveform.PARTIAL_RETRY_MS - 1, &runs)
	testing.expect_value(t, len(runs), 0)
	waveform.footage_plan(&f, 0, 30, 0, 30, 1000 + waveform.PARTIAL_RETRY_MS, &runs)
	testing.expect(t, slice.equal(runs[:], []waveform.Run{{1, 2}}))
	waveform.footage_finish(&f, runs[0], flat(waveform.CHUNK_BUCKETS / 2, 10), .Ok, false, 9000)
	out = {}
	waveform.footage_mark_unknown(out[:], 0, 30, 0, 30, &f)
	expect_columns(t, out[:], {0, 0, 0, 0, 0, 0})
	clear(&runs)
	waveform.footage_plan(&f, 0, 30, 0, 30, 1_000_000, &runs)
	testing.expect_value(t, len(runs), 0)

	// A chunk a few buckets short is complete even while OBS writes.
	near: waveform.Footage
	defer waveform.footage_destroy(&near)
	waveform.footage_plan(&near, 0, 10, 0, 10, 0, &runs)
	waveform.footage_finish(&near, runs[len(runs) - 1], flat(waveform.CHUNK_BUCKETS - 2, 10), .Ok, true, 0)
	clear(&runs)
	waveform.footage_plan(&near, 0, 10, 0, 10, 1_000_000, &runs)
	testing.expect_value(t, len(runs), 0)
}

// A failed or cancelled run of the file OBS is writing, or a cancelled one of a finished file, is tried again
// later; a failed run of a finished file would fail again, so it counts as silence.
@(test)
footage_finish_retries_or_silences_a_failed_run :: proc(t: ^testing.T) {
	Vector :: struct {
		status: waveform.Decode_Status,
		active: bool,
		retry:  bool,
	}
	vectors := []Vector {
		{.Failed, true, true},
		{.Cancelled, true, true},
		{.Cancelled, false, true},
		{.Failed, false, false},
	}
	runs: [dynamic]waveform.Run
	defer delete(runs)
	for v in vectors {
		f: waveform.Footage
		defer waveform.footage_destroy(&f)
		clear(&runs)
		waveform.footage_plan(&f, 0, 10, 0, 10, 0, &runs)
		waveform.footage_finish(&f, runs[0], nil, v.status, v.active, 100)
		clear(&runs)
		waveform.footage_plan(&f, 0, 10, 0, 10, 100 + waveform.FAIL_RETRY_MS - 1, &runs)
		testing.expectf(t, len(runs) == 0, "%v: asked again before its retry time", v)
		waveform.footage_plan(&f, 0, 10, 0, 10, 100 + waveform.FAIL_RETRY_MS, &runs)
		testing.expectf(t, (len(runs) == 1) == v.retry, "%v: asked again: %d runs", v, len(runs))
		out: [2]f32
		waveform.footage_mark_unknown(out[:], 0, 10, 0, 10, &f)
		want := f32(-1) if v.retry else 0
		testing.expectf(t, out[0] == want, "%v: the column is %v", v, out[0])
	}
}

@(test)
footage_columns_show_unknown_known_and_gaps :: proc(t: ^testing.T) {
	// Two files: A covers 0..20 s of the view, B starts at 30 s and lasts 20 s. A's first chunk is loud, its
	// second partial (half known); B is not analysed.
	a, b: waveform.Footage
	defer waveform.footage_destroy(&a)
	defer waveform.footage_destroy(&b)
	half := flat(waveform.CHUNK_BUCKETS + waveform.CHUNK_BUCKETS / 2, 255)
	waveform.footage_finish(&a, {0, 2}, half, .Ok, true, 0)
	out: [10]f32
	slice.fill(out[:], 0)
	// The view is 0..50 s in 5 s columns.
	waveform.footage_mark_unknown(out[:], 0, 50, 0, 20, &a)
	waveform.footage_mark_unknown(out[:], 0, 50, 30, 20, &b)
	waveform.footage_fold(out[:], 0, 50, 0, &a)
	waveform.footage_fold(out[:], 0, 50, 30, &b)
	expect_columns(t, out[:], {1, 1, 1, -1, 0, 0, -1, -1, -1, -1})
}

// Decodes a generated tone with the real ffmpeg: three seconds at -18 dBFS make 300 buckets near 0.125 of
// full scale, and a seeked decode of one second makes 100.
@(test)
decode_reads_a_tone_through_ffmpeg :: proc(t: ^testing.T) {
	root, temp_error := os.make_directory_temp("", "clipmos-waveform-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(root)
	defer {_ = os.remove_all(root)}
	path, _ := os.join_path({root, "tone.wav"}, context.temp_allocator)
	// The tools resolve without a tools folder: the test's own folder, then PATH.
	tools: process.Tools
	process.tools_init(&tools, "")
	defer process.tools_destroy(&tools)
	argv := []string {
		process.tool_path(&tools, .Ffmpeg, context.temp_allocator), "-hide_banner", "-loglevel", "error",
		"-nostdin", "-y",
		"-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3", path,
	}
	result, err := process.run(argv, {}, context.allocator)
	delete(result.stdout)
	defer delete(result.stderr)
	if !testing.expectf(t, err == .None && result.exit_code == 0, "ffmpeg failed: %v %s", err, result.stderr) {
		return
	}

	buckets, secs, status := waveform.decode(&tools, path, 0, 0, nil)
	defer delete(buckets)
	testing.expect_value(t, status, waveform.Decode_Status.Ok)
	testing.expectf(t, abs(secs - 3) < 0.01, "decoded %v s", secs)
	testing.expectf(t, abs(len(buckets) - 300) <= 1, "%d buckets", len(buckets))
	// lavfi's sine is 1/8 of full scale: 32 of 255.
	for value, i in buckets[:min(len(buckets), 299)] {
		if !testing.expectf(t, value >= 30 && value <= 34, "bucket %d is %d", i, value) {break}
	}

	part, part_secs, part_status := waveform.decode(&tools, path, 1, 1, nil)
	defer delete(part)
	testing.expect_value(t, part_status, waveform.Decode_Status.Ok)
	testing.expectf(t, abs(part_secs - 1) < 0.01, "decoded %v s", part_secs)
	testing.expectf(t, abs(len(part) - 100) <= 1, "%d buckets", len(part))

	_, _, missing := waveform.decode(&tools, "Z:/no/such/file.wav", 0, 0, nil)
	testing.expect_value(t, missing, waveform.Decode_Status.Failed)
}
