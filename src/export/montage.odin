#+build windows
package export

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "clipmos:process"

// How export_montage_with runs; the zero value is what export_montage uses.
Montage_Options :: struct {
	// Encodes re-encoded montages with libx264 straight away instead of trying h264_nvenc first.
	skip_nvenc:  bool,
	// Re-encodes every part, even of a lossless montage, at this average video bitrate in kbit/s, scaled
	// down when that bitrate is thin for the source picture (fit_height); 0 encodes at a constant quality.
	video_kbps:  int,
	// Without a bitrate, Smaller and Compact re-encode every part, even of a lossless montage, at the
	// compression's quality, picture and frame rate caps (compression_preset). Discord is export_share's.
	compression: Compression,
	// The audio bitrate of re-encoded parts and the audio mix in kbit/s; 0 means the compression's, or
	// DEFAULT_AUDIO_KBPS for Original.
	audio_kbps:  int,
	// The file name's fallback when the title gives none; "" means "montage".
	fallback:    string,
	// With video_kbps, encodes every part in two libx264 passes at TWO_PASS_PRESET, for the best picture
	// that bitrate buys, rather than in one quick pass.
	two_pass:    bool,
}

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
Whether the montage's parts are stream-copied (no part re-encoded): every part at 1x, unmuted and at
volume 1 (each within 0.01). Audio clips do not change it: with them the video is still copied and
only the audio is re-mixed.
*/
montage_is_lossless :: proc(req: Montage_Request) -> bool {
	for p in req.parts {
		if p.muted || abs(p.speed - 1) >= 0.01 || abs(p.volume - 1) >= 0.01 {return false}
	}
	return true
}

/*
Exports the montage into req.clips_dir, named after req.title (fallback "montage"). One lossless
part without audio clips to mix is a plain clip export. Otherwise every part is prepared in
%TEMP%\clipmos_montage_<uuid>: stream-copied when lossless, else re-encoded from the sources with
speed, mute and volume applied, all with one encoder (h264_nvenc, or libx264 for the whole export
when NVENC fails). The parts are then joined with a stream copy, and the audio clips whose files
exist are mixed under them (audio_mix_argv).
Blocks until done; `progress` and `cancel` may be nil. The Result's strings are allocated with
`allocator`.
*/
export_montage :: proc(
	req: Montage_Request,
	progress: Progress_Proc,
	user: rawptr,
	cancel: ^bool,
	allocator := context.allocator,
) -> Result {
	return export_montage_with(req, {}, progress, user, cancel, allocator)
}

// export_montage with options (tests force libx264 so they pass on machines without NVENC; a copy for
// sharing sets a bitrate; a save may ask for compression). At Discord it is export_share's.
export_montage_with :: proc(
	req: Montage_Request,
	options: Montage_Options,
	progress: Progress_Proc,
	user: rawptr,
	cancel: ^bool,
	allocator := context.allocator,
) -> Result {
	if len(req.parts) == 0 {return failure(allocator, "Add at least one clip to the Editor")}
	// export_share comes back here at Original or a bitrate.
	if compression_preset(options.compression).limit_bytes > 0 {
		return export_share(req, 0, options, progress, user, cancel, allocator)
	}
	fallback := options.fallback != "" ? options.fallback : "montage"
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return failure(allocator, "Out of memory")}
	defer virtual.arena_destroy(&arena)
	scratch := virtual.arena_allocator(&arena)

	audio := present_audio(req.audio, scratch)
	mixing := len(audio) > 0
	lossless := montage_is_lossless(req) && options.video_kbps <= 0 && options.compression == .Original
	if len(req.parts) == 1 && lossless && !mixing {
		part := req.parts[0]
		clip := Clip_Request {
			segments  = req.segments,
			start_ms  = part.start_ms,
			end_ms    = part.end_ms,
			title     = req.title,
			clips_dir = req.clips_dir,
		}
		return clip_export(clip, fallback, progress, user, cancel, allocator)
	}

	// Every part is checked before anything runs, so a stale part never fails the export halfway.
	part_covers := make([][]Cover, len(req.parts), scratch)
	output_secs: f64
	for part, i in req.parts {
		covers, message := cover(req.segments, part.start_ms, part.end_ms, scratch)
		if message != "" {return failure(allocator, "Part %d: %s", i + 1, message)}
		part_covers[i] = covers
		output_secs += covers_secs(covers) / (lossless ? 1 : part_speed(part))
	}
	if dir_message, ok := make_dirs(req.clips_dir, scratch); !ok {
		return failure(allocator, "%s", dir_message)
	}
	temp_dir, temp_err := os.temp_directory(scratch)
	if temp_err != nil {return failure(allocator, "No temporary folder: %s", os.error_string(temp_err))}
	work_dir := unique_temp_name(temp_dir, "clipmos_montage_", "", scratch)
	if err := os.make_directory(work_dir); err != nil {
		return failure(allocator, "Could not create %s: %s", work_dir, os.error_string(err))
	}
	defer os.remove_all(work_dir)

	now := time.now()
	out_path := unique_output_path(req.clips_dir, safe_title(req.title, fallback, scratch), now, scratch)
	stitched := mixing ? join(work_dir, "stitched.mp4", scratch) : out_path
	encode_weight: f64 = 1
	if two_passes(options) {encode_weight += FIRST_PASS_WEIGHT}
	tracker := Tracker {
		callback     = progress,
		user         = user,
		total_weight = output_secs * ((lossless ? COPY_WEIGHT : encode_weight) + CONCAT_WEIGHT),
	}
	if mixing {tracker.total_weight += output_secs * MIX_WEIGHT}

	prepared := make([]string, len(req.parts), scratch)
	for &path, i in prepared {
		path = join(work_dir, fmt.aprintf("part_%d.mp4", i, allocator = scratch), scratch)
	}
	outcome: Outcome
	message: string
	if lossless {
		for covers, i in part_covers {
			stage := fmt.aprintf("Cutting part %d of %d", i + 1, len(part_covers), allocator = scratch)
			weight := covers_secs(covers) * COPY_WEIGHT
			outcome, message = cut_copy(covers, prepared[i], stage, weight, &tracker, cancel, scratch)
			if outcome != .Ok {break}
		}
	} else {
		outcome, message = encode_parts(req, part_covers, prepared, options, &tracker, cancel, scratch)
	}

	if outcome == .Ok {
		outcome, message = join_parts(prepared, work_dir, stitched, output_secs, &tracker, cancel, scratch)
	}
	if outcome == .Ok && mixing {
		info := source_info(stitched, cancel, scratch)
		video_secs := info.video_secs > 0 ? info.video_secs : output_secs
		kbps := audio_kbps_for(options.audio_kbps, options.compression)
		argv := audio_mix_argv(stitched, audio, info.has_audio, video_secs, kbps, out_path, scratch)
		tracker_begin(&tracker, "Mixing audio", output_secs * MIX_WEIGHT, video_secs)
		detail: string
		outcome, detail = run_ffmpeg(argv, &tracker, cancel, scratch)
		tracker_end(&tracker)
		message = describe(outcome, detail, "Failed to mix audio: ", "Audio mix failed: ", scratch)
	}
	return finish(outcome, message, out_path, now, allocator, scratch)
}

// A part's speed clamped to what export supports.
@(private)
part_speed :: proc(p: Part) -> f64 {
	return clamp(p.speed, MIN_SPEED, MAX_SPEED)
}

// Whether `options` encode in two passes: two_pass at a set bitrate.
@(private)
two_passes :: proc(options: Montage_Options) -> bool {
	return options.two_pass && options.video_kbps > 0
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
Re-encodes every part into `prepared` with one encoder: h264_nvenc first (unless skipped) and, if any
part fails with it, the whole set again with libx264, so the parts' streams always match for the
copy concat. Two passes are libx264's alone. A bitrate in `options` applies to every part, at the height
fit_height picks for the first source; without one, the compression's caps apply to the first source's
picture and frame rate. `message` is the user-facing failure, allocated with `scratch`.
*/
@(private, require_results)
encode_parts :: proc(
	req: Montage_Request,
	part_covers: [][]Cover,
	prepared: []string,
	options: Montage_Options,
	tracker: ^Tracker,
	cancel: ^bool,
	scratch: runtime.Allocator,
) -> (
	outcome: Outcome,
	message: string,
) {
	// Each source is probed once: its audio decides real or generated audio, and the first part's
	// frame rate (and, at a set bitrate, the height that suits it) becomes every part's.
	infos := make(map[string]Source_Info, scratch)
	pieces := make([][]Piece, len(part_covers), scratch)
	for covers, i in part_covers {
		pieces[i] = make([]Piece, len(covers), scratch)
		for c, j in covers {
			info, known := infos[c.path]
			if !known {
				info = source_info(c.path, cancel, scratch)
				infos[c.path] = info
			}
			pieces[i][j] = Piece {
				path        = c.path,
				in_secs     = c.in_secs,
				length_secs = c.length_secs,
				has_audio   = info.has_audio,
			}
		}
	}
	first_info := infos[part_covers[0][0].path]
	fps := compression_fps(options.compression, first_info.fps)
	height := fit_height(first_info.width, first_info.height, rate_value(fps), options.video_kbps)
	if options.video_kbps <= 0 {height = compression_height(options.compression, first_info.height)}
	two_pass := two_passes(options)
	encoders := [2]Encoder{.Nvenc, .X264}
	first := options.skip_nvenc || two_pass ? 1 : 0
	for encoder in encoders[first:] {
		// A retry with libx264 starts the encode stages over.
		tracker.done_weight = 0
		for part, i in req.parts {
			speed := part_speed(part)
			encode := Part_Encode {
				pieces      = pieces[i],
				speed       = speed,
				volume      = clamp(part.volume, 0, 4),
				muted       = part.muted,
				fps         = fps,
				encoder     = encoder,
				video_kbps  = options.video_kbps,
				compression = options.compression,
				audio_kbps  = options.audio_kbps,
				height      = height,
				// The stats sit beside the part, in the scratch folder.
				passlog     = prepared[i],
			}
			stage := fmt.aprintf("Encoding part %d of %d", i + 1, len(req.parts), allocator = scratch)
			expected := covers_secs(part_covers[i]) / speed
			if two_pass {
				encode.pass = 1
				first_stage := fmt.aprintf("%s, pass 1 of 2", stage, allocator = scratch)
				weight := expected * FIRST_PASS_WEIGHT
				outcome, message = encode_part(
					encode,
					prepared[i],
					first_stage,
					weight,
					expected,
					tracker,
					cancel,
					scratch,
				)
				if outcome != .Ok {break}
				encode.pass = 2
				stage = fmt.aprintf("%s, pass 2 of 2", stage, allocator = scratch)
			}
			outcome, message = encode_part(encode, prepared[i], stage, expected, expected, tracker, cancel, scratch)
			if outcome != .Ok {break}
		}
		if outcome == .Ok || outcome == .Cancelled {break}
	}
	return outcome, message
}

/*
Runs one encode of a part into `out_path` as the tracker stage `stage` with `weight`, writing
`expected_secs` of media. `message` is the user-facing failure, allocated with `scratch`.
*/
@(private, require_results)
encode_part :: proc(
	p: Part_Encode,
	out_path, stage: string,
	weight, expected_secs: f64,
	tracker: ^Tracker,
	cancel: ^bool,
	scratch: runtime.Allocator,
) -> (
	outcome: Outcome,
	message: string,
) {
	tracker_begin(tracker, stage, weight, expected_secs)
	detail: string
	outcome, detail = run_ffmpeg(part_encode_argv(p, out_path, scratch), tracker, cancel, scratch)
	tracker_end(tracker)
	return outcome, describe(outcome, detail, "Failed to run ffmpeg: ", "ffmpeg encode failed: ", scratch)
}

/*
Joins the prepared parts into `out_path` with a stream copy, through work_dir\concat.txt.
`message` is the user-facing failure, allocated with `scratch`.
*/
@(private, require_results)
join_parts :: proc(
	prepared: []string,
	work_dir, out_path: string,
	output_secs: f64,
	tracker: ^Tracker,
	cancel: ^bool,
	scratch: runtime.Allocator,
) -> (
	outcome: Outcome,
	message: string,
) {
	entries := make([]Concat_Entry, len(prepared), scratch)
	for path, i in prepared {entries[i] = Concat_Entry{path = path}}
	list_path := join(work_dir, "concat.txt", scratch)
	if err := os.write_entire_file(list_path, concat_list_text(entries, scratch)); err != nil {
		return .Failed, fmt.aprintf(
			"Failed to join the clips: %s",
			os.error_string(err),
			allocator = scratch,
		)
	}
	tracker_begin(tracker, "Joining parts", output_secs * CONCAT_WEIGHT, output_secs)
	defer tracker_end(tracker)
	detail: string
	outcome, detail = run_ffmpeg(concat_argv(list_path, out_path, scratch), tracker, cancel, scratch)
	failed, prefix := "Failed to join the clips: ", "Joining the clips failed: "
	return outcome, describe(outcome, detail, failed, prefix, scratch)
}

// What a source file's streams decide for a re-encode or an audio mix.
@(private)
Source_Info :: struct {
	has_audio:     bool,
	// The first video stream's frame rate ("60/1"); "" when unknown.
	fps:           string,
	// The first video stream's picture size; 0 when unknown.
	width, height: int,
	// The first video stream's length in seconds; 0 when unknown.
	video_secs:    f64,
}

/*
Probes `path` with ffprobe. A file ffprobe cannot read is taken to have audio (OBS recordings do),
so the encode reports the real problem. Strings are allocated with `scratch`.
*/
@(private)
source_info :: proc(path: string, cancel: ^bool, scratch: runtime.Allocator) -> Source_Info {
	argv := []string {
		process.tool_path(.Ffprobe),
		"-v",
		"error",
		"-show_entries",
		"stream=codec_type,r_frame_rate,width,height,duration",
		"-of",
		"default=noprint_wrappers=1",
		path,
	}
	result, err := process.run(argv, {cancel = cancel}, scratch)
	if err != .None || result.exit_code != 0 || result.cancelled {return {has_audio = true}}
	info: Source_Info
	video := false
	text := result.stdout
	for line in strings.split_lines_iterator(&text) {
		key, _, value := strings.partition(strings.trim_space(line), "=")
		switch key {
		case "codec_type":
			video = value == "video"
			if value == "audio" {info.has_audio = true}
		case "r_frame_rate":
			if video && info.fps == "" && value != "0/0" {info.fps = value}
		case "width":
			if video && info.width == 0 {info.width, _ = strconv.parse_int(value)}
		case "height":
			if video && info.height == 0 {info.height, _ = strconv.parse_int(value)}
		case "duration":
			if video && info.video_secs == 0 {info.video_secs, _ = strconv.parse_f64(value)}
		}
	}
	return info
}
