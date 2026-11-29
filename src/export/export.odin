#+build windows
/*
Clip and montage export: cuts ranges of the rolling buffer's segments into a new file with ffmpeg. A clip
is a one-part montage at 1x with its own sound. A montage whose parts all play at 1x with untouched audio
is stream-copied (lossless, cut at keyframes); any other re-encodes every part from the source segments
with accurate seeking, then joins the parts and mixes its positioned audio clips under them. Smaller and
Compact re-encode every part at that compression's lower quality and picture size. An export that has to
stay under a size (a copy for sharing, or Discord) goes the same way when it is expected to fit, else it
is re-encoded at the average bitrate that fits; `plan` says what an export is expected to come to.

Exports run on the app's jobs thread: progress is reported through a Progress_Proc and a cancel flag
stops the running ffmpeg. A failed or cancelled export deletes its partial output, and its scratch folder
(%TEMP%\clipmos_montage_<uuid>) is always removed. The segment OBS is still writing (is_active) is never
read; the app splits the recording first.
*/
package export

import "base:runtime"
import "core:os"
import "core:strings"
import "core:time"
import "clipmos:buffer"
import "clipmos:process"

// One montage part: a range of absolute time played at `speed`, with its own audio at gain `volume` or
// muted. Speed and gain are the montage's resolved values (the part's speed and montage.part_gain).
Part :: struct {
	start_ms, end_ms: i64,
	speed:            f64,
	muted:            bool,
	volume:           f64,
}

// One audio clip laid under the montage: `length_secs` of the file at `path` from `in_secs`, starting
// `at_secs` into the exported montage, at gain `volume`, with linear fades in and out.
Audio_Clip :: struct {
	path:                          string,
	at_secs, in_secs, length_secs: f64,
	volume:                        f64,
	fade_in_secs, fade_out_secs:   f64,
}

/*
What to export: `parts` of `segments` (the buffer scan, ascending) with `audio` mixed under them (an audio
clip whose file is missing is left out), into a new file in `dir` named after `title`, or after `fallback`
("clip" or "montage") when the title gives none.
*/
Request :: struct {
	segments: []buffer.Segment,
	parts:    []Part,
	audio:    []Audio_Clip,
	title:    string,
	fallback: string,
	dir:      string,
}

// How an export comes out: at `compression`, and at most `limit_bytes` big (0 for any size).
Output :: struct {
	compression: Compression,
	limit_bytes: i64,
}

// A finished export: the new file.
Saved :: struct {
	filename, path: string,
	created_ms:     i64,
	size:           i64,
}

// Why an export did not save a file.
Failure :: enum {
	None,
	Cancelled,
	No_Parts,
	// Part `part` has an empty or reversed range.
	Empty_Range,
	// No segment holds any of part `part`.
	No_Footage,
	// Part `part` reaches into the segment OBS is still writing.
	Active_Segment,
	// ffprobe could not read the file at `detail`.
	Unreadable,
	// The folder or file at `detail` could not be made, written or read (`os_error`).
	File,
	// ffmpeg could not be started for `step` (`spawn`).
	Not_Started,
	// ffmpeg failed at `step`; `detail` is its stderr.
	Ffmpeg,
	// `secs` of video cannot fit in `limit_bytes` at a bitrate worth watching (MIN_VIDEO_KBPS).
	Too_Long,
	// Every try came out larger than `limit_bytes`.
	Too_Large,
	Out_Of_Memory,
}

// The ffmpeg run an export failed at.
Step :: enum {
	Cut,
	Encode,
	Join,
	Mix,
}

/*
An export's outcome: `saved` when `failure` is None, else what failed and the values that say how. The
strings are allocated with the allocator the export was given; free them with result_destroy.
*/
Result :: struct {
	saved:           Saved,
	failure:         Failure,
	step:            Step,
	// 1-based; 0 when the failure is not about one part.
	part:            int,
	detail:          string,
	os_error:        os.Error,
	spawn:           process.Error,
	secs:            f64,
	limit_bytes:     i64,
	// Whether the size `limit_bytes` is the Output's own limit rather than its compression's.
	limit_is_output: bool,
}

// Reports overall progress in [0, 1] and the current stage's text; called on the export's thread.
Progress_Proc :: #type proc(fraction: f64, stage: string, user: rawptr)

// Frees a Result's strings; `allocator` must be the one the export was given.
result_destroy :: proc(r: ^Result, allocator := context.allocator) {
	delete(r.saved.filename, allocator)
	delete(r.saved.path, allocator)
	delete(r.detail, allocator)
	r^ = {}
}

/*
Exports `req` as `out` asks: at its compression, and when it must stay under a size (the Output's limit or
the compression's, whichever is smaller), as `plan` decides: the export as it would be without a size when
that is expected to fit, else (or when it came out too big) re-encoded at the average bitrate that fits,
in two passes for a compression with a size, and once more lower if the encoder overshot. An export whose
video would fall under MIN_VIDEO_KBPS is refused. ffmpeg and ffprobe run as `tools` resolves them. Blocks
until done; `progress` and `cancel` may be nil. The Result's strings are allocated with `allocator`.
*/
run :: proc(
	tools: ^process.Tools,
	req: Request,
	out: Output,
	progress: Progress_Proc,
	user: rawptr,
	cancel: ^bool,
	allocator := context.allocator,
) -> Result {
	if len(req.parts) == 0 {return {failure = .No_Parts}}
	s := strategy(req, out)
	limit := s.plan.limit_bytes
	if !s.plan.fits {
		return {failure = .Too_Long, secs = s.plan.secs, limit_bytes = limit, limit_is_output = s.limit_is_output}
	}
	if s.as_is {
		r := render(tools, req, {compression = s.base}, progress, user, cancel, allocator)
		if r.failure != .None || limit <= 0 || r.saved.size <= limit {return r}
		discard(&r, allocator)
	}
	fit := s.fit
	for _ in 0 ..< 2 {
		r := render(tools, req, fit, progress, user, cancel, allocator)
		if r.failure != .None || r.saved.size <= limit {return r}
		// The encoder overshot: aim lower by as much, and a margin.
		fit.video_kbps = int(f64(fit.video_kbps) * f64(limit) / f64(r.saved.size) * RETRY_MARGIN)
		discard(&r, allocator)
		if fit.video_kbps < MIN_VIDEO_KBPS {break}
	}
	return {failure = .Too_Large, limit_bytes = limit, limit_is_output = s.limit_is_output}
}

// Deletes a too-big export and frees its Result.
@(private)
discard :: proc(r: ^Result, allocator: runtime.Allocator) {
	os.remove(r.saved.path)
	result_destroy(r, allocator)
}

/*
The Result for an export that wrote, or tried to write, `out_path`: on success the saved file with its
size; otherwise the partial output is deleted and `failed` is returned. Strings are cloned with
`allocator`; `scratch` holds the file's stat.
*/
@(private)
finish :: proc(
	failed: Result,
	out_path: string,
	now: time.Time,
	allocator, scratch: runtime.Allocator,
) -> Result {
	r := failed
	if r.failure == .None {
		info, err := os.stat(out_path, scratch)
		if err == nil {
			return Result {
				saved = Saved {
					filename = strings.clone(os.base(out_path), allocator),
					path = strings.clone(out_path, allocator),
					created_ms = time.time_to_unix_nano(now) / 1_000_000,
					size = info.size,
				},
			}
		}
		r = {failure = .File, detail = out_path, os_error = err}
	}
	os.remove(out_path)
	r.detail = strings.clone(r.detail, allocator)
	return r
}

// A File failure for `path`, which is cloned when the export finishes.
@(private)
file_failure :: proc(path: string, err: os.Error) -> Result {
	return {failure = .File, detail = path, os_error = err}
}
