#+build windows
package export

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "clipmos:process"

// Starts every ffmpeg argv: overwrite the output, no banner or stats on stderr (so a failure's stderr
// is just the error), and progress as key=value lines on stdout. Allocated with `allocator`.
@(private)
ffmpeg_argv :: proc(allocator: runtime.Allocator) -> [dynamic]string {
	argv := make([dynamic]string, allocator)
	append(&argv, process.tool_path(.Ffmpeg), "-y", "-hide_banner", "-loglevel", "error", "-nostats")
	append(&argv, "-progress", "pipe:1")
	return argv
}

// The speed range export accepts; anything outside is clamped.
MIN_SPEED :: 0.1
MAX_SPEED :: 16.0

// One concat demuxer entry: a file, optionally cut to [inpoint, outpoint] seconds into it.
Concat_Entry :: struct {
	path:         string,
	inpoint:      f64,
	outpoint:     f64,
	has_inpoint:  bool,
	has_outpoint: bool,
}

// One source file's share of a re-encoded part: `length_secs` seconds from `in_secs` into the file.
Piece :: struct {
	path:        string,
	in_secs:     f64,
	length_secs: f64,
	// Whether the file has an audio stream; a piece without one gets silence of its length.
	has_audio:   bool,
}

Encoder :: enum {
	Nvenc,
	X264,
}

// Everything one re-encoded montage part needs.
Part_Encode :: struct {
	pieces:      []Piece,
	// Already clamped to [MIN_SPEED, MAX_SPEED].
	speed:       f64,
	// The part's audio gain in [0, 4]; ignored when muted.
	volume:      f64,
	muted:       bool,
	// The output frame rate as ffprobe reports it ("30/1"); "" keeps the source timing. Every part gets
	// the same rate, so the parts' H.264 headers match for the stream-copy concat.
	fps:         string,
	encoder:     Encoder,
	// The average video bitrate in kbit/s; 0 encodes at a constant quality instead.
	video_kbps:  int,
	// The constant quality and bitrate cap when video_kbps is 0; one without a quality, such as Original,
	// keeps the high default quality.
	compression: Compression,
	// The audio bitrate in kbit/s; 0 means the compression's, or DEFAULT_AUDIO_KBPS at Original.
	audio_kbps:  int,
	// The output picture height; 0 keeps the source's.
	height:      int,
	// With video_kbps and libx264: 1 or 2 for the first or second of two passes, which share their stats
	// through the files named from `passlog`; 0 encodes in one pass.
	pass:        int,
	passlog:     string,
}

// The libx264 preset of two-pass encodes, which are for the best picture at a size rather than speed.
@(private)
TWO_PASS_PRESET :: "slow"

// The audio bitrate of re-encoded parts and the audio mix, in kbit/s, unless an export asks for another.
@(private)
DEFAULT_AUDIO_KBPS :: 192

/*
The audio tempo filters for `speed` (clamped to [MIN_SPEED, MAX_SPEED]): atempo only accepts factors
in [0.5, 2], so larger or smaller speeds become a chain whose factors multiply to the speed, such as
"atempo=2.0,atempo=2.0,atempo=2.0" for 8. The last factor is printed with up to four decimals and at
least one. Allocated with `allocator`.
*/
atempo_chain :: proc(speed: f64, allocator := context.allocator) -> string {
	s := clamp(speed, MIN_SPEED, MAX_SPEED)
	b := strings.builder_make(allocator)
	for s > 2 {
		strings.write_string(&b, "atempo=2.0,")
		s /= 2
	}
	for s < 0.5 {
		strings.write_string(&b, "atempo=0.5,")
		s /= 0.5
	}
	buf: [64]u8
	strings.write_string(&b, "atempo=")
	strings.write_string(&b, short_float(buf[:], s))
	return strings.to_string(b)
}

// `v` with four decimals, trailing zeros dropped down to one decimal ("2.0", "0.75"), in `buf`.
@(private)
short_float :: proc(buf: []u8, v: f64) -> string {
	s := fmt.bprintf(buf, "%.4f", v)
	for len(s) > 2 && s[len(s) - 1] == '0' && s[len(s) - 2] != '.' {
		s = s[:len(s) - 1]
	}
	return s
}

/*
The seconds an ffmpeg `-progress` line reports as written so far: `out_time_us=<microseconds>`, or
the older `out_time_ms=`, which despite its name also counts microseconds. Any other line, or "N/A",
gives ok = false.
*/
progress_seconds :: proc(line: string) -> (secs: f64, ok: bool) {
	value: string
	switch {
	case strings.has_prefix(line, "out_time_us="):
		value = line[len("out_time_us="):]
	case strings.has_prefix(line, "out_time_ms="):
		value = line[len("out_time_ms="):]
	case:
		return 0, false
	}
	micros := strconv.parse_i64(strings.trim_space(value)) or_return
	return f64(micros) / 1_000_000, true
}

/*
The concat demuxer list for `entries`: per entry `file '<path>'`, every ' in the path written as
'\'' so the quoting survives, then `inpoint`/`outpoint` lines when set. Allocated with `allocator`.
*/
concat_list_text :: proc(entries: []Concat_Entry, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for e in entries {
		strings.write_string(&b, "file '")
		for i in 0 ..< len(e.path) {
			if e.path[i] == '\'' {
				strings.write_string(&b, `'\''`)
			} else {
				strings.write_byte(&b, e.path[i])
			}
		}
		strings.write_string(&b, "'\n")
		if e.has_inpoint {fmt.sbprintf(&b, "inpoint %.3f\n", e.inpoint)}
		if e.has_outpoint {fmt.sbprintf(&b, "outpoint %.3f\n", e.outpoint)}
	}
	return strings.to_string(b)
}

/*
The lossless cut of one segment: an input seek to `offset_secs` (so the copy starts at the keyframe
at or before it), `duration_secs` long, every stream copied. The slice and its formatted numbers are
allocated with `allocator`; use an arena, the elements are not separately freeable.
*/
clip_single_argv :: proc(
	segment_path: string,
	offset_secs, duration_secs: f64,
	out_path: string,
	allocator := context.allocator,
) -> []string {
	argv := ffmpeg_argv(allocator)
	append(&argv, "-ss", secs3(offset_secs, allocator), "-i", segment_path)
	append(&argv, "-t", secs3(duration_secs, allocator))
	append(&argv, "-c", "copy", "-map", "0", "-movflags", "+faststart", out_path)
	return argv[:]
}

/*
Joins the files a concat list names, every stream copied. Used for multi-segment clips (the list
carries the per-file cut points) and for joining montage parts. Allocated with `allocator`.
*/
concat_argv :: proc(list_path, out_path: string, allocator := context.allocator) -> []string {
	argv := ffmpeg_argv(allocator)
	append(&argv, "-f", "concat", "-safe", "0", "-i", list_path)
	append(&argv, "-c", "copy", "-map", "0", "-movflags", "+faststart", out_path)
	return argv[:]
}

/*
The filter graph of one re-encoded part, with outputs [v] and [a]. The pieces are joined, re-timed
from zero, sped up or slowed down with setpts and the atempo chain, and the video is brought to the
common frame rate and, when `height` is set, scaled to it. A muted part's audio, and the audio of a
piece without any, is generated silence, so every part has the same audio stream for the concat.
Allocated with `allocator`.
*/
part_filter :: proc(p: Part_Encode, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	n := len(p.pieces)
	for i in 0 ..< n {fmt.sbprintf(&b, "[%d:v:0]", i)}
	if n > 1 {fmt.sbprintf(&b, "concat=n=%d:v=1:a=0,", n)}
	fmt.sbprintf(&b, "setpts=(PTS-STARTPTS)/%.4f", p.speed)
	if p.fps != "" {fmt.sbprintf(&b, ",fps=%s", p.fps)}
	if p.height > 0 {fmt.sbprintf(&b, ",scale=-2:%d", p.height)}
	strings.write_string(&b, "[v];")

	if p.muted {
		total: f64
		for piece in p.pieces {total += piece.length_secs}
		fmt.sbprintf(&b, "%s,atrim=duration=%.3f[a]", SILENCE, total / p.speed)
		return strings.to_string(b)
	}
	for piece, i in p.pieces {
		if piece.has_audio {
			fmt.sbprintf(&b, "[%d:a:0]aformat=sample_rates=48000:channel_layouts=stereo[a%d];", i, i)
		} else {
			fmt.sbprintf(&b, "%s,atrim=duration=%.3f[a%d];", SILENCE, piece.length_secs, i)
		}
	}
	for i in 0 ..< n {fmt.sbprintf(&b, "[a%d]", i)}
	if n > 1 {fmt.sbprintf(&b, "concat=n=%d:v=0:a=1,", n)}
	fmt.sbprintf(&b, "asetpts=PTS-STARTPTS,%s,volume=%.3f[a]", atempo_chain(p.speed, allocator), p.volume)
	return strings.to_string(b)
}

// The silent stereo source muted parts and audio-less pieces get.
@(private)
SILENCE :: "anullsrc=r=48000:cl=stereo"

/*
Re-encodes one montage part straight from its source files: each piece is an accurately seeked
input (`-ss` before `-i`, decoded from the keyframe before), and part_filter does the rest. A first
pass writes only its stats, not `out_path`. Allocated with `allocator`; use an arena.
*/
part_encode_argv :: proc(p: Part_Encode, out_path: string, allocator := context.allocator) -> []string {
	argv := ffmpeg_argv(allocator)
	for piece in p.pieces {
		append(&argv, "-ss", secs3(piece.in_secs, allocator), "-t", secs3(piece.length_secs, allocator))
		append(&argv, "-i", piece.path)
	}
	append(&argv, "-filter_complex", part_filter(p, allocator), "-map", "[v]", "-map", "[a]")
	switch p.encoder {
	case .Nvenc:
		append(&argv, "-c:v", "h264_nvenc", "-preset", "p4")
	case .X264:
		append(&argv, "-c:v", "libx264", "-preset", p.pass > 0 ? TWO_PASS_PRESET : "veryfast")
	}
	if p.pass > 0 {
		// The second pass spends the bits where the first found the picture needs them, so peaks are not
		// capped.
		pass := fmt.aprintf("%d", p.pass, allocator = allocator)
		append(&argv, "-b:v", kbps(p.video_kbps, allocator), "-pass", pass, "-passlogfile", p.passlog)
	} else if p.video_kbps > 0 {
		// Peaks may reach half again the average, so busy moments keep their detail.
		append(&argv, "-b:v", kbps(p.video_kbps, allocator), "-maxrate", kbps(p.video_kbps * 3 / 2, allocator))
		append(&argv, "-bufsize", kbps(p.video_kbps * 2, allocator))
	} else if preset := compression_preset(p.compression); preset.quality > 0 {
		quality := fmt.aprintf("%d", preset.quality, allocator = allocator)
		append(&argv, p.encoder == .Nvenc ? "-cq" : "-crf", quality)
		// Without an average bitrate h264_nvenc aims at its default one instead of the constant quality.
		if p.encoder == .Nvenc {append(&argv, "-b:v", "0")}
		append(&argv, "-maxrate", kbps(preset.max_kbps, allocator))
		append(&argv, "-bufsize", kbps(preset.max_kbps * 2, allocator))
	} else {
		append(&argv, p.encoder == .Nvenc ? "-cq" : "-crf", "20")
	}
	audio := kbps(audio_kbps_for(p.audio_kbps, p.compression), allocator)
	append(&argv, "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", audio, "-ar", "48000")
	if p.pass == 1 {
		append(&argv, "-f", "null", "NUL")
	} else {
		append(&argv, "-movflags", "+faststart", out_path)
	}
	return argv[:]
}

// The audio bitrate in kbit/s an export encodes at: `requested` when set, else the compression's, else
// DEFAULT_AUDIO_KBPS.
@(private)
audio_kbps_for :: proc(requested: int, c: Compression) -> int {
	if requested > 0 {return requested}
	preset := compression_preset(c)
	return preset.audio_kbps > 0 ? preset.audio_kbps : DEFAULT_AUDIO_KBPS
}

// Whether the audio mix plays `c` under a montage `video_secs` long: it lasts some time and starts before
// the end.
@(private)
mix_plays :: proc(c: Audio_Clip, video_secs: f64) -> bool {
	return c.length_secs > 0 && c.at_secs < video_secs
}

/*
The filter graph that lays `clips` under the stitched montage, with one output [aout] exactly `video_secs`
long. The base is the stitched audio padded with silence, or generated silence when the stitched file has
none. Every clip the mix plays (mix_plays), input 1, 2, ... in order, is brought to 48 kHz stereo, scaled
by its volume (clamped to [0, 4]), faded in from its start and out to its end over its fades (each only
when above 0, at most its length), and delayed to at_secs; amix adds them to the base without halving
(normalize=0) or a ramp when one ends, for as long as the base lasts. Allocated with `allocator`.
*/
audio_mix_filter :: proc(
	clips: []Audio_Clip,
	stitched_has_audio: bool,
	video_secs: f64,
	allocator := context.allocator,
) -> string {
	b := strings.builder_make(allocator)
	if stitched_has_audio {
		strings.write_string(&b, "[0:a]aformat=sample_rates=48000:channel_layouts=stereo,apad,")
	} else {
		strings.write_string(&b, SILENCE + ",")
	}
	fmt.sbprintf(&b, "atrim=duration=%.3f", video_secs)
	played := 0
	for c in clips {
		if mix_plays(c, video_secs) {played += 1}
	}
	if played == 0 {
		strings.write_string(&b, "[aout]")
		return strings.to_string(b)
	}
	strings.write_string(&b, "[base];")
	input := 0
	for c in clips {
		if !mix_plays(c, video_secs) {continue}
		input += 1
		fmt.sbprintf(&b, "[%d:a]aformat=sample_rates=48000:channel_layouts=stereo,asetpts=PTS-STARTPTS", input)
		fmt.sbprintf(&b, ",volume=%.3f", clamp(c.volume, 0, 4))
		fade_in := min(c.fade_in_secs, c.length_secs)
		if fade_in > 0 {fmt.sbprintf(&b, ",afade=t=in:st=0:d=%.3f", fade_in)}
		fade_out := min(c.fade_out_secs, c.length_secs)
		if fade_out > 0 {fmt.sbprintf(&b, ",afade=t=out:st=%.3f:d=%.3f", c.length_secs - fade_out, fade_out)}
		fmt.sbprintf(&b, ",adelay=%d:all=1[c%d];", i64(max(c.at_secs, 0) * 1000 + 0.5), input)
	}
	strings.write_string(&b, "[base]")
	for i in 1 ..= played {fmt.sbprintf(&b, "[c%d]", i)}
	fmt.sbprintf(&b, "amix=inputs=%d:duration=first:dropout_transition=0:normalize=0[aout]", played + 1)
	return strings.to_string(b)
}

/*
Lays `clips` under the stitched montage with audio_mix_filter: each clip the mix plays is an input
seeked to in_secs (clamped to >= 0) and cut to length_secs, after the stitched file. The video is copied
and bounds the output; the audio is encoded at `audio_kbps` (0 = DEFAULT_AUDIO_KBPS). The caller leaves
out clips whose file is missing. Allocated with `allocator`; use an arena.
*/
audio_mix_argv :: proc(
	stitched_path: string,
	clips: []Audio_Clip,
	stitched_has_audio: bool,
	video_secs: f64,
	audio_kbps: int,
	out_path: string,
	allocator := context.allocator,
) -> []string {
	argv := ffmpeg_argv(allocator)
	append(&argv, "-i", stitched_path)
	for c in clips {
		if !mix_plays(c, video_secs) {continue}
		append(&argv, "-ss", secs3(max(c.in_secs, 0), allocator), "-t", secs3(c.length_secs, allocator))
		append(&argv, "-i", c.path)
	}
	filter := audio_mix_filter(clips, stitched_has_audio, video_secs, allocator)
	append(&argv, "-filter_complex", filter, "-map", "0:v:0", "-map", "[aout]")
	audio := kbps(audio_kbps > 0 ? audio_kbps : DEFAULT_AUDIO_KBPS, allocator)
	append(&argv, "-c:v", "copy", "-c:a", "aac", "-b:a", audio, "-movflags", "+faststart", out_path)
	return argv[:]
}

// `v` seconds as ffmpeg gets them, with three decimals; allocated with `allocator`.
@(private)
secs3 :: proc(v: f64, allocator: runtime.Allocator) -> string {
	return fmt.aprintf("%.3f", v, allocator = allocator)
}

// `v` kbit/s as ffmpeg takes a bitrate ("192k"); allocated with `allocator`.
@(private)
kbps :: proc(v: int, allocator: runtime.Allocator) -> string {
	return fmt.aprintf("%dk", v, allocator = allocator)
}

// Turns ffmpeg's progress into overall export progress. The export is split into stages with
// weights (roughly the seconds of media each writes); a stage's own fraction is its output seconds
// so far over the seconds it is expected to write.
@(private)
Tracker :: struct {
	callback:      Progress_Proc,
	user:          rawptr,
	total_weight:  f64,
	done_weight:   f64,
	stage:         string,
	stage_weight:  f64,
	expected_secs: f64,
}

@(private)
tracker_begin :: proc(t: ^Tracker, stage: string, weight, expected_secs: f64) {
	t.stage, t.stage_weight, t.expected_secs = stage, weight, expected_secs
	tracker_report(t, 0)
}

@(private)
tracker_end :: proc(t: ^Tracker) {
	t.done_weight += t.stage_weight
	t.stage_weight = 0
}

@(private)
tracker_report :: proc(t: ^Tracker, stage_fraction: f64) {
	if t.callback == nil || t.total_weight <= 0 {return}
	fraction := (t.done_weight + t.stage_weight * clamp(stage_fraction, 0, 1)) / t.total_weight
	t.callback(clamp(fraction, 0, 1), t.stage, t.user)
}

// process.run's line callback; `user` is the ^Tracker.
@(private)
tracker_line :: proc(line: string, user: rawptr) {
	t := (^Tracker)(user)
	secs, ok := progress_seconds(line)
	if !ok || t.expected_secs <= 0 {return}
	tracker_report(t, secs / t.expected_secs)
}

@(private)
Outcome :: enum {
	Ok,
	// ffmpeg could not be started.
	Spawn_Failed,
	// ffmpeg, or a step around it, failed.
	Failed,
	Cancelled,
}

/*
Runs one ffmpeg command, feeding its progress to `tracker` and killing it when `cancel` turns true.
`detail` is the reason for a spawn failure or ffmpeg's trimmed stderr for a failed run, allocated
with `scratch`, which also holds the run's output.
*/
@(private, require_results)
run_ffmpeg :: proc(
	argv: []string,
	tracker: ^Tracker,
	cancel: ^bool,
	scratch: runtime.Allocator,
) -> (
	outcome: Outcome,
	detail: string,
) {
	options := process.Run_Options {
		cancel  = cancel,
		on_line = tracker_line,
		user    = tracker,
	}
	result, err := process.run(argv, options, scratch)
	if err != .None {return .Spawn_Failed, spawn_error_text(err)}
	if result.cancelled {return .Cancelled, ""}
	if result.exit_code != 0 {return .Failed, strings.trim_space(result.stderr)}
	tracker_report(tracker, 1)
	return .Ok, ""
}

// Why a program could not be run, for "Failed to run ffmpeg: <reason>".
@(private)
spawn_error_text :: proc(err: process.Error) -> string {
	switch err {
	case .None:
		return ""
	case .Not_Found:
		return "the program was not found on PATH"
	case .Start_Failed:
		return "Windows could not start it"
	case .Io:
		return "reading its output failed"
	}
	return ""
}

/*
The user-facing message for a run that did not succeed: `spawn_prefix` + reason when it could not
start, `failed_prefix` + stderr when it failed, the cancel text when cancelled. Allocated with
`scratch`.
*/
@(private)
describe :: proc(
	outcome: Outcome,
	detail, spawn_prefix, failed_prefix: string,
	scratch: runtime.Allocator,
) -> string {
	switch outcome {
	case .Ok:
		return ""
	case .Spawn_Failed:
		return strings.concatenate({spawn_prefix, detail}, scratch)
	case .Failed:
		return strings.concatenate({failed_prefix, detail}, scratch)
	case .Cancelled:
		return CANCELLED_MESSAGE
	}
	return ""
}
