#+build windows
package export

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "clipmos:buffer"
import "clipmos:process"

// The audio every re-encoded part, generated silence and the audio mix are brought to, so the parts' audio
// streams match for the copy concat.
@(private)
AUDIO_RATE :: "48000"
@(private)
AUDIO_FORMAT :: "aformat=sample_rates=" + AUDIO_RATE + ":channel_layouts=stereo"
@(private)
SILENCE :: "anullsrc=r=" + AUDIO_RATE + ":cl=stereo"

// The libx264 preset of two-pass encodes, which are for the best picture at a size rather than speed.
@(private)
TWO_PASS_PRESET :: "slow"

// The audio bitrate of re-encoded parts and the audio mix, in kbit/s, unless an export asks for another.
@(private)
DEFAULT_AUDIO_KBPS :: 192

/*
Starts every export's ffmpeg argv: the shared start, overwriting the output, no stats on stderr, and
progress as key=value lines on stdout. Allocated with `allocator`.
*/
@(private)
ffmpeg_argv :: proc(tools: ^process.Tools, allocator: runtime.Allocator) -> [dynamic]string {
	argv := process.ffmpeg_argv(process.tool_path(tools, .Ffmpeg, allocator), allocator)
	append(&argv, "-y", "-nostats", "-progress", "pipe:1")
	return argv
}

// One concat demuxer entry: a file, optionally cut to [inpoint, outpoint] seconds into it.
@(private)
Concat_Entry :: struct {
	path:         string,
	inpoint:      f64,
	outpoint:     f64,
	has_inpoint:  bool,
	has_outpoint: bool,
}

@(private)
Encoder :: enum {
	Nvenc,
	X264,
}

// Everything one re-encoded montage part needs.
@(private)
Part_Encode :: struct {
	spans:      []buffer.Span,
	// Whether each span's file has an audio stream; a span without one gets silence of its length.
	has_audio:  []bool,
	part:       Part,
	// The output frame rate as ffprobe reports it ("30/1"); "" keeps the source timing. Every part gets
	// the same rate, so the parts' H.264 headers match for the stream-copy concat.
	fps:        string,
	encoder:    Encoder,
	encode:     Encode,
	// The output picture height; 0 keeps the source's.
	height:     int,
	// With a bitrate and libx264: 1 or 2 for the first or second of two passes, which share their stats
	// through the files named from `passlog`; 0 encodes in one pass.
	pass:       int,
	passlog:    string,
}

/*
The audio tempo filters for `speed`: atempo only accepts factors in [0.5, 2], so larger or smaller speeds
become a chain whose factors multiply to the speed, such as "atempo=2.0,atempo=2.0,atempo=2.0" for 8. The
last factor is printed with up to four decimals and at least one. Allocated with `allocator`.
*/
@(private)
atempo_chain :: proc(speed: f64, allocator: runtime.Allocator) -> string {
	s := speed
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
@(private)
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
@(private)
concat_list_text :: proc(entries: []Concat_Entry, allocator: runtime.Allocator) -> string {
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
at or before it), `duration_secs` long, every stream copied. Allocated with `allocator`; use an arena.
*/
@(private)
clip_single_argv :: proc(
	tools: ^process.Tools,
	segment_path: string,
	offset_secs, duration_secs: f64,
	out_path: string,
	allocator: runtime.Allocator,
) -> []string {
	argv := ffmpeg_argv(tools, allocator)
	append(&argv, "-ss", secs3(offset_secs, allocator), "-i", segment_path)
	append(&argv, "-t", secs3(duration_secs, allocator))
	append(&argv, "-c", "copy", "-map", "0", "-movflags", "+faststart", out_path)
	return argv[:]
}

/*
Joins the files a concat list names, every stream copied. Used for cuts across segments (the list
carries the per-file cut points) and for joining montage parts. Allocated with `allocator`.
*/
@(private)
concat_argv :: proc(
	tools: ^process.Tools,
	list_path, out_path: string,
	allocator: runtime.Allocator,
) -> []string {
	argv := ffmpeg_argv(tools, allocator)
	append(&argv, "-f", "concat", "-safe", "0", "-i", list_path)
	append(&argv, "-c", "copy", "-map", "0", "-movflags", "+faststart", out_path)
	return argv[:]
}

/*
The filter graph of one re-encoded part, with outputs [v] and [a]. The spans are joined, re-timed from
zero, sped up or slowed down with setpts and the atempo chain, and the video is brought to the common
frame rate and, when `height` is set, scaled to it. A muted part's audio, and the audio of a span whose
file has none, is generated silence, so every part has the same audio stream for the concat. Allocated
with `allocator`.
*/
@(private)
part_filter :: proc(p: Part_Encode, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	n := len(p.spans)
	speed := p.part.speed
	for i in 0 ..< n {fmt.sbprintf(&b, "[%d:v:0]", i)}
	if n > 1 {fmt.sbprintf(&b, "concat=n=%d:v=1:a=0,", n)}
	fmt.sbprintf(&b, "setpts=(PTS-STARTPTS)/%.4f", speed)
	if p.fps != "" {fmt.sbprintf(&b, ",fps=%s", p.fps)}
	if p.height > 0 {fmt.sbprintf(&b, ",scale=-2:%d", p.height)}
	strings.write_string(&b, "[v];")

	if p.part.muted {
		total: f64
		for span in p.spans {total += span.length_secs}
		fmt.sbprintf(&b, "%s,atrim=duration=%.3f[a]", SILENCE, total / speed)
		return strings.to_string(b)
	}
	for span, i in p.spans {
		if p.has_audio[i] {
			fmt.sbprintf(&b, "[%d:a:0]%s[a%d];", i, AUDIO_FORMAT, i)
		} else {
			fmt.sbprintf(&b, "%s,atrim=duration=%.3f[a%d];", SILENCE, span.length_secs, i)
		}
	}
	for i in 0 ..< n {fmt.sbprintf(&b, "[a%d]", i)}
	if n > 1 {fmt.sbprintf(&b, "concat=n=%d:v=0:a=1,", n)}
	tempo := atempo_chain(speed, allocator)
	fmt.sbprintf(&b, "asetpts=PTS-STARTPTS,%s,volume=%.3f[a]", tempo, p.part.volume)
	return strings.to_string(b)
}

/*
Re-encodes one montage part straight from its source files: each span is an accurately seeked input (`-ss`
before `-i`, decoded from the keyframe before), and part_filter does the rest. A first pass writes only its
stats, not `out_path`. Allocated with `allocator`; use an arena.
*/
@(private)
part_encode_argv :: proc(
	tools: ^process.Tools,
	p: Part_Encode,
	out_path: string,
	allocator: runtime.Allocator,
) -> []string {
	argv := ffmpeg_argv(tools, allocator)
	for span in p.spans {
		append(&argv, "-ss", secs3(span.in_secs, allocator), "-t", secs3(span.length_secs, allocator))
		append(&argv, "-i", span.segment.path)
	}
	append(&argv, "-filter_complex", part_filter(p, allocator), "-map", "[v]", "-map", "[a]")
	switch p.encoder {
	case .Nvenc:
		append(&argv, "-c:v", "h264_nvenc", "-preset", "p4")
	case .X264:
		append(&argv, "-c:v", "libx264", "-preset", p.pass > 0 ? TWO_PASS_PRESET : "veryfast")
	}
	video_kbps := p.encode.video_kbps
	if p.pass > 0 {
		// The second pass spends the bits where the first found the picture needs them, so peaks are not
		// capped.
		pass := fmt.aprintf("%d", p.pass, allocator = allocator)
		append(&argv, "-b:v", kbps(video_kbps, allocator), "-pass", pass, "-passlogfile", p.passlog)
	} else if video_kbps > 0 {
		// Peaks may reach half again the average, so busy moments keep their detail.
		append(&argv, "-b:v", kbps(video_kbps, allocator), "-maxrate", kbps(video_kbps * 3 / 2, allocator))
		append(&argv, "-bufsize", kbps(video_kbps * 2, allocator))
	} else if preset := compressions[p.encode.compression]; preset.quality > 0 {
		quality := fmt.aprintf("%d", preset.quality, allocator = allocator)
		append(&argv, p.encoder == .Nvenc ? "-cq" : "-crf", quality)
		// Without an average bitrate h264_nvenc aims at its default one instead of the constant quality.
		if p.encoder == .Nvenc {append(&argv, "-b:v", "0")}
		append(&argv, "-maxrate", kbps(preset.max_kbps, allocator))
		append(&argv, "-bufsize", kbps(preset.max_kbps * 2, allocator))
	} else {
		append(&argv, p.encoder == .Nvenc ? "-cq" : "-crf", "20")
	}
	audio := kbps(audio_kbps(p.encode), allocator)
	append(&argv, "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", audio, "-ar", AUDIO_RATE)
	if p.pass == 1 {
		append(&argv, "-f", "null", "NUL")
	} else {
		append(&argv, "-movflags", "+faststart", out_path)
	}
	return argv[:]
}

// The audio bitrate in kbit/s `e` encodes at: its own when set, else its compression's, else
// DEFAULT_AUDIO_KBPS.
@(private)
audio_kbps :: proc(e: Encode) -> int {
	if e.audio_kbps > 0 {return e.audio_kbps}
	preset := compressions[e.compression]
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
none. Every clip the mix plays (mix_plays), input 1, 2, ... in order, is brought to the common audio format,
scaled by its volume, faded in from its start and out to its end over its fades (each only when above 0, at
most its length), and delayed to at_secs; amix adds them to the base without halving (normalize=0) or a
ramp when one ends, for as long as the base lasts. Allocated with `allocator`.
*/
@(private)
audio_mix_filter :: proc(
	clips: []Audio_Clip,
	stitched_has_audio: bool,
	video_secs: f64,
	allocator: runtime.Allocator,
) -> string {
	b := strings.builder_make(allocator)
	if stitched_has_audio {
		strings.write_string(&b, "[0:a]" + AUDIO_FORMAT + ",apad,")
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
		fmt.sbprintf(&b, "[%d:a]%s,asetpts=PTS-STARTPTS,volume=%.3f", input, AUDIO_FORMAT, c.volume)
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
and bounds the output; the audio is encoded at `audio_kbps`. The caller leaves out clips whose file is
missing. Allocated with `allocator`; use an arena.
*/
@(private)
audio_mix_argv :: proc(
	tools: ^process.Tools,
	stitched_path: string,
	clips: []Audio_Clip,
	stitched_has_audio: bool,
	video_secs: f64,
	audio_kbps: int,
	out_path: string,
	allocator: runtime.Allocator,
) -> []string {
	argv := ffmpeg_argv(tools, allocator)
	append(&argv, "-i", stitched_path)
	for c in clips {
		if !mix_plays(c, video_secs) {continue}
		append(&argv, "-ss", secs3(max(c.in_secs, 0), allocator), "-t", secs3(c.length_secs, allocator))
		append(&argv, "-i", c.path)
	}
	filter := audio_mix_filter(clips, stitched_has_audio, video_secs, allocator)
	append(&argv, "-filter_complex", filter, "-map", "0:v:0", "-map", "[aout]")
	audio := kbps(audio_kbps, allocator)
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

/*
Runs one ffmpeg command for `step`, feeding its progress to `tracker` and killing it when `cancel` turns
true. A failure's stderr is cloned with `allocator`, which also holds the run's output.
*/
@(private, require_results)
run_ffmpeg :: proc(
	argv: []string,
	step: Step,
	tracker: ^Tracker,
	cancel: ^bool,
	allocator: runtime.Allocator,
) -> Result {
	options := process.Run_Options {
		cancel  = cancel,
		on_line = tracker_line,
		user    = tracker,
	}
	result, err := process.run(argv, options, allocator)
	if err != .None {return {failure = .Not_Started, step = step, spawn = err}}
	if result.cancelled {return {failure = .Cancelled}}
	if result.exit_code != 0 {
		return {failure = .Ffmpeg, step = step, detail = strings.trim_space(result.stderr)}
	}
	tracker_report(tracker, 1)
	return {}
}
