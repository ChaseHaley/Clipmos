#+build windows
/*
Clip and montage export: cuts ranges of the rolling buffer's segments into new files in the clips
folder with ffmpeg. A clip, and a montage whose parts all play at 1x with untouched audio, is
stream-copied (lossless, cut at keyframes); any other montage re-encodes every part from the source
segments with accurate seeking, then joins the parts and mixes its positioned audio clips under them.
A copy for sharing (export_share) goes the same way into the folder it is given, re-encoded at the
bitrate that fits when it has to stay under a size. A clip or montage saved or copied at Smaller or
Compact re-encodes every part at that compression's lower quality and picture size, for a smaller file;
at Discord it is the best picture that fits DISCORD_BYTES, the source's when it fits and else two libx264
passes at the bitrate that fills it. estimate_size says how big an export is expected to be.

Exports run on the app's jobs thread: progress is reported through a Progress_Proc and a cancel
flag stops the running ffmpeg. A failed or cancelled export deletes its partial output, and the
montage scratch folder (%TEMP%\clipmos_montage_<uuid>) is always removed. The segment OBS is still
writing (is_active) is never read; the app splits the recording first.
*/
package export

import "base:runtime"
import "core:crypto"
import "core:encoding/uuid"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "clipmos:buffer"

// One montage part: a range of absolute time played at `speed`, with its audio muted or not.
Part :: struct {
	start_ms, end_ms: i64,
	speed:            f64,
	muted:            bool,
	// Gain of the part's own audio: the Clip Audio volume times the part's; clamped to [0, 4].
	volume:           f64,
}

// One audio clip laid under the montage: `length_secs` of the file at `path` from `in_secs`, starting
// `at_secs` into the exported montage, at `volume` (clamped to [0, 4]) with linear fades in and out.
Audio_Clip :: struct {
	path:                          string,
	at_secs, in_secs, length_secs: f64,
	volume:                        f64,
	fade_in_secs, fade_out_secs:   f64,
}

// A lossless clip of [start_ms, end_ms) from `segments` (the buffer scan, ascending).
Clip_Request :: struct {
	segments:         []buffer.Segment,
	start_ms, end_ms: i64,
	title, clips_dir: string,
}

// A montage of `parts` from `segments` (the buffer scan, ascending) with `audio` mixed under it; an audio
// clip whose file is missing is left out.
Montage_Request :: struct {
	segments:         []buffer.Segment,
	parts:            []Part,
	title, clips_dir: string,
	audio:            []Audio_Clip,
}

// A finished export: the new file in the clips folder.
Saved :: struct {
	filename, path: string,
	created_ms:     i64,
	size:           i64,
}

// Reports overall progress in [0, 1] and the current stage's text; called on the export's thread.
Progress_Proc :: #type proc(fraction: f64, stage: string, user: rawptr)

/*
An export's outcome: `saved` when ok, otherwise `message` says why (shown as "Export failed:
<message>"), and `cancelled` is set when the cancel flag stopped it. The strings are allocated with
the allocator the export was given; free them with result_destroy.
*/
Result :: struct {
	saved:     Saved,
	ok:        bool,
	cancelled: bool,
	message:   string,
}

// Frees a Result's strings; `allocator` must be the one the export was given.
result_destroy :: proc(r: ^Result, allocator := context.allocator) {
	delete(r.saved.filename, allocator)
	delete(r.saved.path, allocator)
	delete(r.message, allocator)
	r^ = {}
}

@(private)
CANCELLED_MESSAGE :: "Export cancelled"
@(private)
NO_SEGMENTS_MESSAGE :: "No recorded segments cover the selected time range"
@(private)
ACTIVE_MESSAGE :: "The range includes the segment OBS is still recording; finish that segment first"

// A failed Result whose message is formatted with `allocator`.
@(private)
failure :: proc(allocator: runtime.Allocator, format: string, args: ..any) -> Result {
	return Result{message = fmt.aprintf(format, ..args, allocator = allocator)}
}

/*
The Result for an export that wrote, or tried to write, `out_path`: on success the saved file with
its size; otherwise the partial output is deleted and `message` is returned. Strings are allocated
with `allocator`; `scratch` holds the file's stat.
*/
@(private)
finish :: proc(
	outcome: Outcome,
	message, out_path: string,
	now: time.Time,
	allocator, scratch: runtime.Allocator,
) -> Result {
	if outcome != .Ok {
		os.remove(out_path)
		return Result{cancelled = outcome == .Cancelled, message = strings.clone(message, allocator)}
	}
	size: i64
	if info, err := os.stat(out_path, scratch); err == nil {size = info.size}
	return Result {
		ok = true,
		saved = Saved {
			filename = strings.clone(os.base(out_path), allocator),
			path = strings.clone(out_path, allocator),
			created_ms = time.time_to_unix_nano(now) / 1_000_000,
			size = size,
		},
	}
}

// One segment's share of a requested range, in seconds into the segment file.
@(private)
Cover :: struct {
	path:        string,
	in_secs:     f64,
	length_secs: f64,
	// Whether the range runs to the end of the file, so no outpoint is needed.
	to_end:      bool,
}

/*
The segments [start_ms, end_ms) overlaps, in scan order, each with the part of it the range covers.
On failure `message` is the user-facing reason: an empty or reversed range, no overlapping segment,
or an overlapping segment OBS is still writing. Allocated with `allocator`.
*/
@(private, require_results)
cover :: proc(
	segments: []buffer.Segment,
	start_ms, end_ms: i64,
	allocator: runtime.Allocator,
) -> (
	covers: []Cover,
	message: string,
) {
	if end_ms <= start_ms {return nil, "End time must be after start time"}
	list := make([dynamic]Cover, allocator)
	for seg in segments {
		if seg.end_ms <= start_ms || seg.start_ms >= end_ms {continue}
		if seg.is_active {return nil, ACTIVE_MESSAGE}
		from := max(start_ms, seg.start_ms) - seg.start_ms
		to := min(end_ms, seg.end_ms) - seg.start_ms
		append(
			&list,
			Cover {
				path = seg.path,
				in_secs = f64(from) / 1000,
				length_secs = f64(to - from) / 1000,
				to_end = end_ms >= seg.end_ms,
			},
		)
	}
	if len(list) == 0 {return nil, NO_SEGMENTS_MESSAGE}
	return list[:], ""
}

// The seconds of media `covers` add up to.
@(private)
covers_secs :: proc(covers: []Cover) -> f64 {
	total: f64
	for c in covers {total += c.length_secs}
	return total
}

// "<dir>\<prefix><uuid v4><suffix>"; allocated with `allocator`.
@(private)
unique_temp_name :: proc(dir, prefix, suffix: string, allocator: runtime.Allocator) -> string {
	buf: [uuid.EXPECTED_LENGTH]u8
	// generate_v4 insists on a cryptographic generator, which a thread's default context lacks.
	context.random_generator = crypto.random_generator()
	id := uuid.to_string_buffer(uuid.generate_v4(), buf[:])
	name := strings.concatenate({prefix, id, suffix}, allocator)
	return join(dir, name, allocator)
}

// Creates `dir` and its parents; the message says why it could not.
@(private, require_results)
make_dirs :: proc(dir: string, allocator: runtime.Allocator) -> (message: string, ok: bool) {
	err := os.make_directory_all(dir)
	if err == nil {return "", true}
	return fmt.aprintf("Could not create %s: %s", dir, os.error_string(err), allocator = allocator), false
}
