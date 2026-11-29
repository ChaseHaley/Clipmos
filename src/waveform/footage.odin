package waveform

import "core:slice"

// Buffer footage is analysed in chunks of this much file time, so an hours-long segment is never decoded
// whole; a chunk is exactly one block.
CHUNK_SECS :: 10
CHUNK_BUCKETS :: CHUNK_SECS * BUCKETS_PER_SEC
// The most chunks one ffmpeg run decodes: contiguous missing chunks share a run, since starting ffmpeg
// costs far more than decoding a few more seconds.
RUN_MAX_CHUNKS :: 12
// A chunk this few buckets short of CHUNK_BUCKETS is complete: input seeking can shave a few samples.
CHUNK_SLACK :: 5
// How soon a chunk of the segment OBS is still writing, which came back short, is decoded again.
PARTIAL_RETRY_MS :: 5000
// How soon a chunk whose run failed while OBS was still writing its segment is tried again.
FAIL_RETRY_MS :: 30_000

// Where a chunk's analysis stands.
Chunk_State :: enum u8 {
	// Never decoded, or its run failed and it waits for `retry_ms`.
	Missing,
	// Decoded from a file OBS was still writing and shorter than a chunk: what follows `count` is not known
	// yet, and the chunk is decoded again after `retry_ms`.
	Partial,
	// Final: `count` buckets, and silence after them.
	Done,
}

/*
One chunk of a footage file: its first `count` buckets, their peak, and whether a run decoding it is on
its way (`pending`).
*/
Chunk :: struct {
	state:    Chunk_State,
	pending:  bool,
	peak:     u8,
	count:    u16,
	retry_ms: i64,
	buckets:  [CHUNK_BUCKETS]u8,
}

// The chunks of one footage file analysed so far, by index from its start; the slice only ever grows.
Footage :: struct {
	chunks: [dynamic]Chunk,
}

// Chunks first ..< first + count of one footage file, decoded by one ffmpeg run.
Run :: struct {
	first, count: int,
}

footage_destroy :: proc(f: ^Footage) {
	delete(f.chunks)
	f^ = {}
}

// The run's place in its file, in seconds, for decode.
run_span :: proc(run: Run) -> (start_secs, length_secs: f64) {
	return f64(run.first * CHUNK_SECS), f64(run.count * CHUNK_SECS)
}

/*
Appends to `runs` the chunks of a footage file that need decoding for the view [from, to) seconds, the
file's start lying at `at` seconds and its footage lasting `secs`, and marks them pending. Contiguous
chunks share a run of at most RUN_MAX_CHUNKS; runs already in `runs` are left alone. A chunk is decoded
when it is missing or partial and its retry time `now_ms` has passed, and no run for it is pending.
*/
footage_plan :: proc(f: ^Footage, from, to, at, secs: f64, now_ms: i64, runs: ^[dynamic]Run) {
	c0, c1 := chunk_range(from - at, min(to - at, secs))
	if c1 <= c0 {return}
	if len(f.chunks) < c1 {resize(&f.chunks, c1)}
	start := len(runs)
	for c in c0 ..< c1 {
		chunk := &f.chunks[c]
		if chunk.pending || chunk.state == .Done || now_ms < chunk.retry_ms {continue}
		chunk.pending = true
		if len(runs) > start {
			last := &runs[len(runs) - 1]
			if last.first + last.count == c && last.count < RUN_MAX_CHUNKS {
				last.count += 1
				continue
			}
		}
		append(runs, Run{first = c, count = 1})
	}
}

/*
Ends a run that decoded `buckets` with `status`, from a file OBS was still writing when the run was asked
for (`active`) or not. A run of a finished file is final: a chunk its buckets do not fill ends in silence,
and a failed run counts as silence, since decoding it again would fail again. A run of the file OBS is
writing leaves such a chunk partial, decoded again after PARTIAL_RETRY_MS, and a failed or cancelled run
keeps what its chunks had and is tried again after FAIL_RETRY_MS.
*/
footage_finish :: proc(
	f: ^Footage,
	run: Run,
	buckets: []u8,
	status: Decode_Status,
	active: bool,
	now_ms: i64,
) {
	switch {
	case status == .Ok:
		footage_store(f, run, buckets, !active, now_ms)
	case status == .Failed && !active:
		footage_store(f, run, nil, true, now_ms)
	case:
		footage_fail(f, run, now_ms)
	}
}

@(private = "file")
footage_store :: proc(f: ^Footage, run: Run, buckets: []u8, final: bool, now_ms: i64) {
	if len(f.chunks) < run.first + run.count {resize(&f.chunks, run.first + run.count)}
	for k in 0 ..< run.count {
		chunk := &f.chunks[run.first + k]
		from := min(k * CHUNK_BUCKETS, len(buckets))
		part := buckets[from:min(from + CHUNK_BUCKETS, len(buckets))]
		copy(chunk.buckets[:], part)
		chunk.count = u16(len(part))
		chunk.peak, _ = slice.max(part)
		chunk.pending = false
		complete := len(part) >= CHUNK_BUCKETS - CHUNK_SLACK
		chunk.state = complete || final ? .Done : .Partial
		chunk.retry_ms = chunk.state == .Partial ? now_ms + PARTIAL_RETRY_MS : 0
	}
}

@(private = "file")
footage_fail :: proc(f: ^Footage, run: Run, now_ms: i64) {
	last := min(run.first + run.count, len(f.chunks))
	for c in run.first ..< last {
		f.chunks[c].pending = false
		f.chunks[c].retry_ms = now_ms + FAIL_RETRY_MS
	}
}

/*
Marks -1 in the columns splitting the view [from, to) seconds where a footage file starting at `at` and
lasting `secs` is not analysed yet: missing chunks, and what follows a partial chunk's buckets. Run it
over every file before footage_fold, which raises the analysed columns above it.
*/
footage_mark_unknown :: proc(out: []f32, from, to, at, secs: f64, f: ^Footage) {
	c0, c1 := chunk_range(from - at, min(to - at, secs))
	for c in c0 ..< c1 {
		start := at + f64(c * CHUNK_SECS)
		end := min(start + CHUNK_SECS, at + secs)
		if c < len(f.chunks) {
			chunk := &f.chunks[c]
			if chunk.state == .Done {continue}
			start += f64(chunk.count) / BUCKETS_PER_SEC
		}
		mark_unknown(out, from, to, start, end)
	}
}

// Raises the columns splitting the view [from, to) seconds to the analysed peaks of a footage file starting
// at `at` seconds. Allocates nothing.
footage_fold :: proc(out: []f32, from, to, at: f64, f: ^Footage) {
	c0, c1 := chunk_range(from - at, to - at)
	for c in c0 ..< min(c1, len(f.chunks)) {
		chunk := &f.chunks[c]
		if chunk.count == 0 {continue}
		blocks := [1]u8{chunk.peak}
		whole := int(chunk.count) == CHUNK_BUCKETS ? 1 : 0
		fold(out, from, to, at + f64(c * CHUNK_SECS), chunk.buckets[:chunk.count], blocks[:whole])
	}
}

// The chunks overlapping [from, to) seconds of file time, clamped to the file's start.
@(private = "file")
chunk_range :: proc(from, to: f64) -> (first, last: int) {
	if to <= max(from, 0) {return 0, 0}
	first = int(max(from, 0) / CHUNK_SECS)
	last = int(to / CHUNK_SECS)
	if f64(last * CHUNK_SECS) < to {last += 1}
	return first, last
}
