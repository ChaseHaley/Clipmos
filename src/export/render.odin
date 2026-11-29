#+build windows
package export

import "base:runtime"
import "core:crypto"
import "core:encoding/uuid"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "clipmos:buffer"
import "clipmos:process"

// Stage weights relative to a re-encode, per second of output: stream copies and the audio-only
// audio mix are much faster than encoding video.
@(private)
COPY_WEIGHT :: 0.25
@(private)
CONCAT_WEIGHT :: 0.1
@(private)
MIX_WEIGHT :: 0.3
// The first of two passes, relative to the second: it decodes as much but encodes far less.
@(private)
FIRST_PASS_WEIGHT :: 0.5

/*
Exports `req` once, encoded as `e` asks. Every part is checked before anything runs, so a stale part never
fails the export halfway. A lossless export (every part at 1x with untouched audio, and nothing asked of the
encode) stream-copies its parts; any other re-encodes them. One part is written as the export itself; more
are written to the scratch folder and joined with a stream copy. The audio clips whose files exist are then
mixed under the result. Blocks until done; the Result's strings are allocated with `allocator`.
*/
@(private)
render :: proc(
	tools: ^process.Tools,
	req: Request,
	e: Encode,
	progress: Progress_Proc,
	user: rawptr,
	cancel: ^bool,
	allocator: runtime.Allocator,
) -> Result {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return {failure = .Out_Of_Memory}}
	defer virtual.arena_destroy(&arena)
	scratch := virtual.arena_allocator(&arena)

	lossless := e.video_kbps <= 0 && e.compression == .Original
	for part in req.parts {
		if part.muted || abs(part.speed - 1) >= 0.01 || abs(part.volume - 1) >= 0.01 {lossless = false}
	}
	part_spans := make([][]buffer.Span, len(req.parts), scratch)
	output_secs: f64
	for part, i in req.parts {
		if part.end_ms <= part.start_ms {return {failure = .Empty_Range, part = i + 1}}
		spans := buffer.spans(req.segments, part.start_ms, part.end_ms, scratch)
		if len(spans) == 0 {return {failure = .No_Footage, part = i + 1}}
		for span in spans {
			if span.segment.is_active {return {failure = .Active_Segment, part = i + 1}}
		}
		part_spans[i] = spans
		output_secs += spans_secs(spans) / (lossless ? 1 : part.speed)
	}
	audio := present_audio(req.audio, scratch)
	mixing := len(audio) > 0

	if err := os.make_directory_all(req.dir); err != nil {return settle(file_failure(req.dir, err), allocator)}
	temp_dir, temp_err := os.temp_directory(scratch)
	if temp_err != nil {return settle(file_failure("%TEMP%", temp_err), allocator)}
	work_dir := unique_temp_name(temp_dir, "clipmos_montage_", scratch)
	if err := os.make_directory(work_dir); err != nil {return settle(file_failure(work_dir, err), allocator)}
	defer os.remove_all(work_dir)

	now := time.now()
	out_path := unique_output_path(req.dir, safe_title(req.title, req.fallback, scratch), now, scratch)
	stitched := mixing ? join(work_dir, "stitched.mp4", scratch) : out_path
	joining := len(req.parts) > 1
	encode_weight: f64 = lossless ? COPY_WEIGHT : 1
	if e.two_pass && e.video_kbps > 0 {encode_weight += FIRST_PASS_WEIGHT}
	tracker := Tracker {
		callback     = progress,
		user         = user,
		total_weight = output_secs * encode_weight,
	}
	if joining {tracker.total_weight += output_secs * CONCAT_WEIGHT}
	if mixing {tracker.total_weight += output_secs * MIX_WEIGHT}

	prepared := make([]string, len(req.parts), scratch)
	for &path, i in prepared {
		path = joining ? join(work_dir, fmt.aprintf("part_%d.mp4", i, allocator = scratch), scratch) : stitched
	}
	r: Result
	if lossless {
		for spans, i in part_spans {
			stage := part_stage("Cutting", i, len(part_spans), scratch)
			weight := spans_secs(spans) * COPY_WEIGHT
			list := join(work_dir, fmt.aprintf("cut_%d.txt", i, allocator = scratch), scratch)
			r = cut_copy(tools, spans, prepared[i], list, stage, weight, &tracker, cancel, scratch)
			if r.failure != .None {break}
		}
	} else {
		r = encode_parts(tools, req, part_spans, prepared, work_dir, e, &tracker, cancel, scratch)
	}
	if r.failure == .None && joining {
		r = join_parts(tools, prepared, work_dir, stitched, output_secs, &tracker, cancel, scratch)
	}
	if r.failure == .None && mixing {
		r = mix_audio(tools, stitched, audio, output_secs, audio_kbps(e), out_path, &tracker, cancel, scratch)
	}
	return finish(r, out_path, now, allocator, scratch)
}

// `r` with its detail cloned with `allocator`, for a failure before the export's file was chosen.
@(private)
settle :: proc(r: Result, allocator: runtime.Allocator) -> Result {
	r := r
	r.detail = strings.clone(r.detail, allocator)
	return r
}

// The seconds of media `spans` add up to.
@(private)
spans_secs :: proc(spans: []buffer.Span) -> f64 {
	total: f64
	for span in spans {total += span.length_secs}
	return total
}

// "<verb> part <i + 1> of <count>", or just the verb for a single part; allocated with `scratch`.
@(private)
part_stage :: proc(verb: string, i, count: int, scratch: runtime.Allocator) -> string {
	if count == 1 {return verb}
	return fmt.aprintf("%s part %d of %d", verb, i + 1, count, allocator = scratch)
}

// The clips of `clips` that play something from an existing file; allocated with `scratch`.
@(private)
present_audio :: proc(clips: []Audio_Clip, scratch: runtime.Allocator) -> []Audio_Clip {
	present := make([dynamic]Audio_Clip, 0, len(clips), scratch)
	for c in clips {
		if c.length_secs > 0 && os.is_file(c.path) {append(&present, c)}
	}
	return present[:]
}

/*
Stream-copies `spans` into `out_path` as one tracker stage named `stage` with `weight`. One span is cut
with an input seek; several are joined by the concat demuxer through `list_path` with each file's own
inpoint/outpoint, so gaps between segments never shift the cut.
*/
@(private, require_results)
cut_copy :: proc(
	tools: ^process.Tools,
	spans: []buffer.Span,
	out_path, list_path, stage: string,
	weight: f64,
	tracker: ^Tracker,
	cancel: ^bool,
	scratch: runtime.Allocator,
) -> Result {
	tracker_begin(tracker, stage, weight, spans_secs(spans))
	defer tracker_end(tracker)
	if len(spans) == 1 {
		s := spans[0]
		argv := clip_single_argv(tools, s.segment.path, s.in_secs, s.length_secs, out_path, scratch)
		return run_ffmpeg(argv, .Cut, tracker, cancel, scratch)
	}
	entries := make([]Concat_Entry, len(spans), scratch)
	for s, i in spans {
		entries[i] = Concat_Entry {
			path         = s.segment.path,
			inpoint      = s.in_secs,
			outpoint     = s.in_secs + s.length_secs,
			has_inpoint  = s.in_secs > 0,
			has_outpoint = !s.to_end,
		}
	}
	if err := os.write_entire_file(list_path, concat_list_text(entries, scratch)); err != nil {
		return file_failure(list_path, err)
	}
	return run_ffmpeg(concat_argv(tools, list_path, out_path, scratch), .Cut, tracker, cancel, scratch)
}

/*
Re-encodes every part into `prepared` with one encoder: h264_nvenc first and, if any part fails with it,
the whole set again with libx264, so the parts' streams always match for the copy concat. Two passes are
libx264's alone. A bitrate applies to every part, at the height fit_height picks for the first source;
without one, the compression's caps apply to the first source's picture and frame rate.
*/
@(private, require_results)
encode_parts :: proc(
	tools: ^process.Tools,
	req: Request,
	part_spans: [][]buffer.Span,
	prepared: []string,
	work_dir: string,
	e: Encode,
	tracker: ^Tracker,
	cancel: ^bool,
	scratch: runtime.Allocator,
) -> Result {
	// A segment the probe cache had not read the streams of is probed here, once per file. Its audio
	// decides real or generated audio, and the first part's frame rate (and, at a set bitrate, the
	// height that suits it) becomes every part's.
	probed := make(map[string]buffer.Streams, scratch)
	has_audio := make([][]bool, len(part_spans), scratch)
	first: buffer.Streams
	for spans, i in part_spans {
		has_audio[i] = make([]bool, len(spans), scratch)
		for span, j in spans {
			streams := span.segment.streams
			if !streams.known {
				known: bool
				streams, known = probed[span.segment.path]
				if !known {
					r: Result
					streams, r = source_streams(tools, span.segment.path, cancel)
					if r.failure != .None {return r}
					probed[span.segment.path] = streams
				}
			}
			has_audio[i][j] = streams.has_audio
			if i == 0 && j == 0 {first = streams}
		}
	}
	fps := ""
	if first.rate_den > 0 {fps = fmt.aprintf("%d/%d", first.rate_num, first.rate_den, allocator = scratch)}
	fps = compression_fps(e.compression, fps)
	height := fit_height(first.width, first.height, rate_value(fps), e.video_kbps)
	if e.video_kbps <= 0 {height = compression_height(e.compression, first.height)}
	two_pass := e.two_pass && e.video_kbps > 0
	encoders := [2]Encoder{.Nvenc, .X264}
	done_before := tracker.done_weight
	r: Result
	for encoder in encoders[1 if two_pass else 0:] {
		// A retry with libx264 starts the encode stages over.
		tracker.done_weight = done_before
		for part, i in req.parts {
			encode := Part_Encode {
				spans     = part_spans[i],
				has_audio = has_audio[i],
				part      = part,
				fps       = fps,
				encoder   = encoder,
				encode    = e,
				height    = height,
				// The two passes share their stats through files in the scratch folder.
				passlog   = join(work_dir, fmt.aprintf("pass_%d", i, allocator = scratch), scratch),
			}
			stage := part_stage("Encoding", i, len(req.parts), scratch)
			expected := spans_secs(part_spans[i]) / part.speed
			if two_pass {
				encode.pass = 1
				first_stage := fmt.aprintf("%s, pass 1 of 2", stage, allocator = scratch)
				first_weight := expected * FIRST_PASS_WEIGHT
				r = encode_part(
					tools,
					encode,
					prepared[i],
					first_stage,
					first_weight,
					expected,
					tracker,
					cancel,
					scratch,
				)
				if r.failure != .None {break}
				encode.pass = 2
				stage = fmt.aprintf("%s, pass 2 of 2", stage, allocator = scratch)
			}
			r = encode_part(tools, encode, prepared[i], stage, expected, expected, tracker, cancel, scratch)
			if r.failure != .None {break}
		}
		if r.failure == .None || r.failure == .Cancelled {break}
	}
	return r
}

// Runs one encode of a part into `out_path` as the tracker stage `stage` with `weight`, writing
// `expected_secs` of media.
@(private, require_results)
encode_part :: proc(
	tools: ^process.Tools,
	p: Part_Encode,
	out_path, stage: string,
	weight, expected_secs: f64,
	tracker: ^Tracker,
	cancel: ^bool,
	scratch: runtime.Allocator,
) -> Result {
	tracker_begin(tracker, stage, weight, expected_secs)
	defer tracker_end(tracker)
	return run_ffmpeg(part_encode_argv(tools, p, out_path, scratch), .Encode, tracker, cancel, scratch)
}

// Joins the prepared parts into `out_path` with a stream copy, through work_dir\concat.txt.
@(private, require_results)
join_parts :: proc(
	tools: ^process.Tools,
	prepared: []string,
	work_dir, out_path: string,
	output_secs: f64,
	tracker: ^Tracker,
	cancel: ^bool,
	scratch: runtime.Allocator,
) -> Result {
	entries := make([]Concat_Entry, len(prepared), scratch)
	for path, i in prepared {entries[i] = Concat_Entry{path = path}}
	list_path := join(work_dir, "concat.txt", scratch)
	if err := os.write_entire_file(list_path, concat_list_text(entries, scratch)); err != nil {
		return file_failure(list_path, err)
	}
	tracker_begin(tracker, "Joining parts", output_secs * CONCAT_WEIGHT, output_secs)
	defer tracker_end(tracker)
	return run_ffmpeg(concat_argv(tools, list_path, out_path, scratch), .Join, tracker, cancel, scratch)
}

// Lays `audio` under the stitched video into `out_path`, the audio encoded at `kbps`.
@(private, require_results)
mix_audio :: proc(
	tools: ^process.Tools,
	stitched: string,
	audio: []Audio_Clip,
	output_secs: f64,
	kbps: int,
	out_path: string,
	tracker: ^Tracker,
	cancel: ^bool,
	scratch: runtime.Allocator,
) -> Result {
	streams, r := source_streams(tools, stitched, cancel)
	if r.failure != .None {return r}
	video_secs := streams.video_secs > 0 ? streams.video_secs : output_secs
	argv := audio_mix_argv(tools, stitched, audio, streams.has_audio, video_secs, kbps, out_path, scratch)
	tracker_begin(tracker, "Mixing audio", output_secs * MIX_WEIGHT, video_secs)
	defer tracker_end(tracker)
	return run_ffmpeg(argv, .Mix, tracker, cancel, scratch)
}

// The streams of the file at `path`, probed now; a failure when ffprobe could not read it or was cancelled.
@(private)
source_streams :: proc(
	tools: ^process.Tools,
	path: string,
	cancel: ^bool,
) -> (
	streams: buffer.Streams,
	r: Result,
) {
	info, ok := buffer.probe(tools, path, cancel)
	switch {
	case ok:
		return info.streams, {}
	case cancel != nil && sync.atomic_load(cancel):
		return {}, {failure = .Cancelled}
	}
	return {}, {failure = .Unreadable, detail = path}
}

// "<dir>\<prefix><uuid v4>"; allocated with `allocator`.
@(private)
unique_temp_name :: proc(dir, prefix: string, allocator: runtime.Allocator) -> string {
	buf: [uuid.EXPECTED_LENGTH]u8
	// generate_v4 insists on a cryptographic generator, which a thread's default context lacks.
	context.random_generator = crypto.random_generator()
	id := uuid.to_string_buffer(uuid.generate_v4(), buf[:])
	return join(dir, strings.concatenate({prefix, id}, allocator), allocator)
}
