#+build windows
package export

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:time"

/*
Exports [req.start_ms, req.end_ms) as a lossless clip into req.clips_dir, named after req.title
(fallback "clip"). One overlapping segment is cut with an input seek; several are joined by the
concat demuxer with each file's own inpoint/outpoint, so gaps between segments never shift the cut.
Blocks until ffmpeg finishes; `progress` may be nil and `cancel` may be nil. The Result's strings
are allocated with `allocator`.
*/
export_clip :: proc(
	req: Clip_Request,
	progress: Progress_Proc,
	user: rawptr,
	cancel: ^bool,
	allocator := context.allocator,
) -> Result {
	return clip_export(req, "clip", progress, user, cancel, allocator)
}

/*
export_clip with options: a clip at any compression but Original (or at a bitrate) is exported as a
one-part montage at 1x with its own sound (export_montage_with), falling back to "clip" for the name like
export_clip; at Original it is export_clip's lossless cut. Blocks until done; `progress` and `cancel` may
be nil. The Result's strings are allocated with `allocator`.
*/
export_clip_with :: proc(
	req: Clip_Request,
	options: Montage_Options,
	progress: Progress_Proc,
	user: rawptr,
	cancel: ^bool,
	allocator := context.allocator,
) -> Result {
	if options.compression == .Original && options.video_kbps <= 0 {
		return clip_export(req, "clip", progress, user, cancel, allocator)
	}
	parts := [1]Part{{start_ms = req.start_ms, end_ms = req.end_ms, speed = 1, volume = 1}}
	montage := Montage_Request {
		segments  = req.segments,
		parts     = parts[:],
		title     = req.title,
		clips_dir = req.clips_dir,
	}
	encode := options
	encode.fallback = "clip"
	return export_montage_with(montage, encode, progress, user, cancel, allocator)
}

// export_clip with the title fallback as a parameter, so a one-part montage falls back to "montage".
@(private)
clip_export :: proc(
	req: Clip_Request,
	fallback: string,
	progress: Progress_Proc,
	user: rawptr,
	cancel: ^bool,
	allocator: runtime.Allocator,
) -> Result {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return failure(allocator, "Out of memory")}
	defer virtual.arena_destroy(&arena)
	scratch := virtual.arena_allocator(&arena)

	covers, message := cover(req.segments, req.start_ms, req.end_ms, scratch)
	if message != "" {return failure(allocator, "%s", message)}
	if dir_message, ok := make_dirs(req.clips_dir, scratch); !ok {
		return failure(allocator, "%s", dir_message)
	}
	now := time.now()
	out_path := unique_output_path(req.clips_dir, safe_title(req.title, fallback, scratch), now, scratch)
	tracker := Tracker {
		callback     = progress,
		user         = user,
		total_weight = 1,
	}
	outcome, cut_message := cut_copy(covers, out_path, "Exporting clip", 1, &tracker, cancel, scratch)
	return finish(outcome, cut_message, out_path, now, allocator, scratch)
}

/*
Stream-copies `covers` into `out_path` as one tracker stage named `stage` with `weight`. Several
covers go through a concat list in %TEMP% (clipmos_concat_<uuid>.txt), deleted afterwards whatever
happens. `message` is the user-facing failure, allocated with `scratch`.
*/
@(private, require_results)
cut_copy :: proc(
	covers: []Cover,
	out_path, stage: string,
	weight: f64,
	tracker: ^Tracker,
	cancel: ^bool,
	scratch: runtime.Allocator,
) -> (
	outcome: Outcome,
	message: string,
) {
	tracker_begin(tracker, stage, weight, covers_secs(covers))
	defer tracker_end(tracker)
	if len(covers) == 1 {
		c := covers[0]
		argv := clip_single_argv(c.path, c.in_secs, c.length_secs, out_path, scratch)
		result, detail := run_ffmpeg(argv, tracker, cancel, scratch)
		return result, describe(result, detail, "Failed to run ffmpeg: ", "ffmpeg failed: ", scratch)
	}

	entries := make([]Concat_Entry, len(covers), scratch)
	for c, i in covers {
		entries[i] = Concat_Entry {
			path         = c.path,
			inpoint      = c.in_secs,
			outpoint     = c.in_secs + c.length_secs,
			has_inpoint  = c.in_secs > 0,
			has_outpoint = !c.to_end,
		}
	}
	temp_dir, temp_err := os.temp_directory(scratch)
	if temp_err != nil {
		return .Failed, fmt.aprintf("No temporary folder: %s", os.error_string(temp_err), allocator = scratch)
	}
	list_path := unique_temp_name(temp_dir, "clipmos_concat_", ".txt", scratch)
	if err := os.write_entire_file(list_path, concat_list_text(entries, scratch)); err != nil {
		return .Failed, fmt.aprintf(
			"Could not write the concat list: %s",
			os.error_string(err),
			allocator = scratch,
		)
	}
	defer os.remove(list_path)
	result, detail := run_ffmpeg(concat_argv(list_path, out_path, scratch), tracker, cancel, scratch)
	return result, describe(result, detail, "Failed to run ffmpeg: ", "ffmpeg concat failed: ", scratch)
}
