// Audio peaks for the editor timeline's waveforms: ffmpeg decodes audio to mono 8 kHz 16-bit PCM, which
// becomes one loudness byte per 10 ms bucket, and the timeline folds those buckets into the columns it
// draws. Everything here runs on the calling thread; the app's waveform service runs decode on a worker.
// Imported as `import "clipmos:waveform"`.
package waveform

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:time"
import "clipmos:process"

// How many buckets one second of audio makes.
BUCKETS_PER_SEC :: 100
// The rate ffmpeg resamples to, and so how many samples each bucket covers.
SAMPLE_RATE :: 8000
SAMPLES_PER_BUCKET :: SAMPLE_RATE / BUCKETS_PER_SEC
// Buckets per block: a block's peak is kept so a column covering it whole reads one byte, not a thousand.
BLOCK_BUCKETS :: 1000
// How long one ffmpeg run may take before it is killed.
DECODE_TIMEOUT :: 5 * time.Minute

/*
The peaks of a whole audio file: one byte per bucket, the loudest sample of its 10 ms scaled to 0..255
of full scale, and the peak of every complete BLOCK_BUCKETS run of buckets. Both slices are owned.
*/
Peaks :: struct {
	buckets: []u8,
	blocks:  []u8,
}

// What a decode run came to.
Decode_Status :: enum {
	Ok,
	// ffmpeg could not start, failed, or timed out.
	Failed,
	Cancelled,
}

// The number of buckets `byte_count` bytes of PCM make; a trailing partial bucket counts.
bucket_count :: proc(byte_count: int) -> int {
	samples := byte_count / 2
	return (samples + SAMPLES_PER_BUCKET - 1) / SAMPLES_PER_BUCKET
}

/*
Fills `out` with the peaks of `pcm`, mono signed 16-bit little-endian samples: out[i] is the loudest
|sample| of bucket i scaled to 0..255, rounded. `out` must hold bucket_count(len(pcm)) bytes; a trailing
odd byte is ignored.
*/
extract :: proc(pcm: []u8, out: []u8) {
	samples := len(pcm) / 2
	for i in 0 ..< len(out) {
		first := i * SAMPLES_PER_BUCKET
		last := min(first + SAMPLES_PER_BUCKET, samples)
		loudest: int
		for s in first ..< last {
			value := int(i16(u16(pcm[2 * s]) | u16(pcm[2 * s + 1]) << 8))
			loudest = max(loudest, abs(value))
		}
		out[i] = u8(min((loudest * 255 + 16384) / 32768, 255))
	}
}

// Makes the peaks of a file from its buckets, which the result takes ownership of.
peaks_make :: proc(buckets: []u8, allocator := context.allocator) -> Peaks {
	blocks := make([]u8, len(buckets) / BLOCK_BUCKETS, allocator)
	for &block, i in blocks {
		block, _ = slice.max(buckets[i * BLOCK_BUCKETS:(i + 1) * BLOCK_BUCKETS])
	}
	return Peaks{buckets = buckets, blocks = blocks}
}

peaks_destroy :: proc(p: ^Peaks, allocator := context.allocator) {
	delete(p.buckets, allocator)
	delete(p.blocks, allocator)
	p^ = {}
}

/*
The ffmpeg command line that writes the audio of `path` to stdout as mono 8 kHz s16le: all of it when
`length_secs` is 0, else `length_secs` from `start_secs`, seeking on the input so a long file is not read
from its start. The slice and the two numbers in it are allocated with `allocator`.
*/
@(private = "file")
decode_argv :: proc(
	tools: ^process.Tools,
	path: string,
	start_secs, length_secs: f64,
	allocator: runtime.Allocator,
) -> []string {
	argv := process.ffmpeg_argv(tools, allocator)
	if length_secs > 0 {
		append(&argv, "-ss", fmt.aprintf("%.3f", start_secs, allocator = allocator))
		append(&argv, "-t", fmt.aprintf("%.3f", length_secs, allocator = allocator))
	}
	rate := fmt.aprint(SAMPLE_RATE, allocator = allocator)
	append(&argv, "-i", path, "-vn", "-ac", "1", "-ar", rate, "-f", "s16le", "-acodec", "pcm_s16le", "pipe:1")
	return argv[:]
}

/*
Decodes the audio of `path` (all of it when `length_secs` is 0, else that much from `start_secs`) with the
ffmpeg `tools` resolves and returns its buckets, allocated with `allocator`, and how long the decoded audio
lasts. Setting `cancel` from any thread kills ffmpeg. The command line is scratch from the temp allocator,
and ffmpeg's output from context.allocator is freed before it returns.
*/
decode :: proc(
	tools: ^process.Tools,
	path: string,
	start_secs, length_secs: f64,
	cancel: ^bool,
	allocator := context.allocator,
) -> (
	buckets: []u8,
	secs: f64,
	status: Decode_Status,
) {
	argv := decode_argv(tools, path, start_secs, length_secs, context.temp_allocator)
	result, err := process.run(argv, {timeout = DECODE_TIMEOUT, cancel = cancel}, context.allocator)
	defer {
		delete(result.stdout)
		delete(result.stderr)
	}
	switch {
	case result.cancelled:
		return nil, 0, .Cancelled
	case err != .None, result.timed_out, result.exit_code != 0:
		return nil, 0, .Failed
	}
	pcm := transmute([]u8)result.stdout
	buckets = make([]u8, bucket_count(len(pcm)), allocator)
	extract(pcm, buckets)
	return buckets, f64(len(pcm) / 2) / SAMPLE_RATE, .Ok
}

/*
Raises out[i] to the loudest bucket (0..1) inside column i, the columns splitting [from, to) seconds
evenly, for buckets whose first starts at `at` seconds. A column narrower than a bucket takes the bucket
it lies in; columns the buckets do not reach keep their value. `blocks` holds the peak of each complete
BLOCK_BUCKETS run of `buckets` (or fewer, or none). Allocates nothing.
*/
fold :: proc(out: []f32, from, to, at: f64, buckets, blocks: []u8) {
	n := len(out)
	if n == 0 || to <= from || len(buckets) == 0 {return}
	width := (to - from) / f64(n)
	end := at + f64(len(buckets)) / BUCKETS_PER_SEC
	first := index_floor((at - from) / width, n)
	last := index_ceil((end - from) / width, n)
	for i in first ..< last {
		start := from + f64(i) * width
		b0 := index_floor((start - at) * BUCKETS_PER_SEC, len(buckets))
		b1 := index_ceil((start + width - at) * BUCKETS_PER_SEC, len(buckets))
		if b1 <= b0 {
			if b0 >= len(buckets) {continue}
			b1 = b0 + 1
		}
		out[i] = max(out[i], f32(range_peak(buckets, blocks, b0, b1)) / 255)
	}
}

// Sets out[i] to -1 (not analysed) for every column overlapping [span_from, span_to) seconds, the columns
// splitting [from, to) evenly.
mark_unknown :: proc(out: []f32, from, to, span_from, span_to: f64) {
	n := len(out)
	if n == 0 || to <= from || span_to <= span_from {return}
	width := (to - from) / f64(n)
	first := index_floor((span_from - from) / width, n)
	last := index_ceil((span_to - from) / width, n)
	for i in first ..< last {out[i] = -1}
}

// Fills `out` with the columns of a whole file's peaks over [from, to) seconds of the file: 0 outside it.
file_columns :: proc(out: []f32, from, to: f64, peaks: Peaks) {
	slice.fill(out, 0)
	fold(out, from, to, 0, peaks.buckets, peaks.blocks)
}

// The loudest bucket in buckets[b0:b1], reading a block's peak for every complete block inside.
@(private = "file")
range_peak :: proc(buckets, blocks: []u8, b0, b1: int) -> u8 {
	peak: u8
	i := b0
	for i < b1 {
		block := i / BLOCK_BUCKETS
		if i % BLOCK_BUCKETS == 0 && i + BLOCK_BUCKETS <= b1 && block < len(blocks) {
			peak = max(peak, blocks[block])
			i += BLOCK_BUCKETS
			continue
		}
		peak = max(peak, buckets[i])
		i += 1
	}
	return peak
}

// floor(x) clamped to [0, limit], safe for any x.
@(private = "file")
index_floor :: proc(x: f64, limit: int) -> int {
	return int(clamp(math.floor(x), 0, f64(limit)))
}

// ceil(x) clamped to [0, limit], safe for any x.
@(private = "file")
index_ceil :: proc(x: f64, limit: int) -> int {
	return int(clamp(math.ceil(x), 0, f64(limit)))
}
