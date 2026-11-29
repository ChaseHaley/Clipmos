#+build windows
package export

import "base:runtime"
import "core:os"
import "core:strconv"
import "core:strings"

// A copy re-encoded to fit in one pass aims at this share of the limit, leaving room for the container and
// the encoder's drift.
@(private)
SHARE_HEADROOM :: 0.92
// Two passes keep closer to their bitrate (libx264 tends to fall a few percent short), so they aim higher.
@(private)
TWO_PASS_HEADROOM :: 0.97
// After an overshoot the next try aims this much further below what would have fitted.
@(private)
SHARE_RETRY_MARGIN :: 0.9
// A copy re-encoded to fit gives its audio an eighth of the bitrate, within these bounds in kbit/s.
@(private)
SHARE_AUDIO_MAX_KBPS :: 160
@(private)
SHARE_AUDIO_MIN_KBPS :: 64
// Below this video bitrate in kbit/s a copy is refused rather than turned to mush.
SHARE_MIN_VIDEO_KBPS :: 150
// The fewest bits per pixel and frame fit_height keeps a picture height at.
@(private)
FIT_MIN_BITS_PER_PIXEL :: 0.05
// The heights fit_height steps down through, tallest first.
@(private)
FIT_HEIGHTS :: [3]int{1080, 720, 480}

/*
Exports `req` for sharing into req.clips_dir, at most `limit_bytes` big (0 = any size), or the size of a
compression that has one (Discord) when that is smaller; a clip is a one-part montage at 1x. `options` are
passed on with their bitrates set here. A copy expected to fit at options.compression (estimate_size), or
at Original for a compression with a size, is exported as Save would, lossless when it can be. One that is
not expected to, or that came out too big, is re-encoded at the average bitrate that fits (in two passes
for a compression with a size), and once more lower if the encoder overshot. A copy so long that its
video bitrate would fall under SHARE_MIN_VIDEO_KBPS is refused. Blocks until done; `progress` and `cancel`
may be nil. The Result's strings are allocated with `allocator`.
*/
export_share :: proc(
	req: Montage_Request,
	limit_bytes: i64,
	options: Montage_Options,
	progress: Progress_Proc,
	user: rawptr,
	cancel: ^bool,
	allocator := context.allocator,
) -> Result {
	own := compression_preset(options.compression).limit_bytes
	limit := limit_bytes
	if own > 0 && (limit <= 0 || own < limit) {limit = own}
	// A compression with a size starts from the source and, when that is too big, fills its size.
	base := options
	if own > 0 {base.compression = .Original}
	if limit <= 0 {return export_montage_with(req, base, progress, user, cancel, allocator)}
	secs, _ := share_measure(req)
	if estimate_size(req, base.compression) <= limit {
		r := export_montage_with(req, base, progress, user, cancel, allocator)
		if !r.ok || r.saved.size <= limit {return r}
		share_discard(&r, allocator)
	}
	megabytes := limit / 1_000_000
	fit := base
	fit.two_pass = own > 0
	video, audio := share_bitrates(limit, secs, fit.two_pass ? TWO_PASS_HEADROOM : SHARE_HEADROOM)
	if video < SHARE_MIN_VIDEO_KBPS {
		// Only the copy size limit can be raised.
		advice := "shorten it" if limit != limit_bytes else "shorten it or raise the copy size limit in Settings"
		return failure(allocator, "%.0f s of video cannot fit in %d MB; %s", secs, megabytes, advice)
	}
	fit.audio_kbps = audio
	for _ in 0 ..< 2 {
		fit.video_kbps = video
		r := export_montage_with(req, fit, progress, user, cancel, allocator)
		if !r.ok || r.saved.size <= limit {return r}
		// The encoder overshot: aim lower by as much, and a margin.
		video = int(f64(video) * f64(limit) / f64(r.saved.size) * SHARE_RETRY_MARGIN)
		share_discard(&r, allocator)
		if video < SHARE_MIN_VIDEO_KBPS {break}
	}
	return failure(allocator, "The video came out larger than %d MB", megabytes)
}

/*
The picture height a re-encode at `video_kbps` should scale a `width` x `height` source at `fps` frames
per second to: 0 (the source's own) while the bitrate gives every pixel of every frame at least
FIT_MIN_BITS_PER_PIXEL, else the tallest of FIT_HEIGHTS below the source that does, else the shortest
of them below the source. Never taller than the source; 0 for an unknown source or no bitrate.
*/
fit_height :: proc(width, height: int, fps: f64, video_kbps: int) -> int {
	if video_kbps <= 0 || width <= 0 || height <= 0 || !(fps > 0) {return 0}
	aspect := f64(width) / f64(height)
	bits := f64(video_kbps) * 1000
	enough :: proc(h: int, aspect, fps, bits: f64) -> bool {
		return bits / (aspect * f64(h) * f64(h) * fps) >= FIT_MIN_BITS_PER_PIXEL
	}
	if enough(height, aspect, fps, bits) {return 0}
	chosen := 0
	for h in FIT_HEIGHTS {
		if h >= height {continue}
		chosen = h
		if enough(h, aspect, fps, bits) {break}
	}
	return chosen
}

/*
How long `req` plays once exported, and the bytes its footage takes in the recordings: each covered
stretch of a segment at that segment's average bytes per second, over the part's speed (a re-encode
at constant quality keeps roughly the source's rate). A segment of unknown size counts as nothing.
*/
@(private)
share_measure :: proc(req: Montage_Request) -> (secs, bytes: f64) {
	for part in req.parts {
		speed := part_speed(part)
		for seg in req.segments {
			from, to := max(part.start_ms, seg.start_ms), min(part.end_ms, seg.end_ms)
			if to <= from {continue}
			out := f64(to - from) / 1000 / speed
			secs += out
			if seg.duration_secs > 0 {bytes += f64(seg.size) / seg.duration_secs * out}
		}
	}
	return
}

/*
The bytes `req` is expected to come out at, exported at `c`. At Original it is the recorded footage's
(share_measure): a stream copy, or a re-encode near the source's rate. A lower compression stays under its
preset's video and audio bitrate caps, so it is the footage's or the caps', whichever is less. Discord is
the footage's when that fits its size, else the share of its size two passes aim at. Audio clips are not
counted.
*/
estimate_size :: proc(req: Montage_Request, c: Compression) -> i64 {
	secs, bytes := share_measure(req)
	preset := compression_preset(c)
	if preset.max_kbps > 0 {
		bytes = min(bytes, f64(preset.max_kbps + preset.audio_kbps) * 1000 / 8 * secs)
	}
	if preset.limit_bytes > 0 && bytes > f64(preset.limit_bytes) {
		bytes = f64(preset.limit_bytes) * TWO_PASS_HEADROOM
	}
	return i64(bytes)
}

// The video and audio bitrates in kbit/s that make `secs` of output `headroom` of `limit_bytes`.
@(private)
share_bitrates :: proc(limit_bytes: i64, secs, headroom: f64) -> (video_kbps, audio_kbps: int) {
	if !(secs > 0) {return 0, 0}
	total := f64(limit_bytes) * 8 * headroom / secs / 1000
	audio_kbps = clamp(int(total / 8), SHARE_AUDIO_MIN_KBPS, SHARE_AUDIO_MAX_KBPS)
	return int(total) - audio_kbps, audio_kbps
}

// Deletes a too-big copy and frees its Result.
@(private)
share_discard :: proc(r: ^Result, allocator: runtime.Allocator) {
	os.remove(r.saved.path)
	result_destroy(r, allocator)
}

// The frames per second of an ffprobe rate such as "60/1" or "30000/1001"; 0 when it does not parse.
@(private)
rate_value :: proc(rate: string) -> f64 {
	num, _, den := strings.partition(rate, "/")
	n, n_ok := strconv.parse_f64(num)
	if !n_ok {return 0}
	if den == "" {return n}
	d, d_ok := strconv.parse_f64(den)
	if !d_ok || d == 0 {return 0}
	return n / d
}
