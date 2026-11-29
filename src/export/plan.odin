#+build windows
package export

import "core:strconv"
import "core:strings"
import "clipmos:buffer"

// What an export is expected to come to.
Plan :: struct {
	// The bytes it is expected to take; 0 when no footage is left to export.
	expected_bytes: i64,
	// Whether it can be made within its size: false when its video would fall under MIN_VIDEO_KBPS.
	fits:           bool,
	// How long it plays.
	secs:           f64,
	// The most bytes it may take, its Output's or its compression's limit; 0 for any size.
	limit_bytes:    i64,
}

// Below this video bitrate in kbit/s an export that must fit a size is refused rather than turned to mush.
MIN_VIDEO_KBPS :: 150

// An export re-encoded to fit in one pass aims at this share of its size, leaving room for the container
// and the encoder's drift.
@(private)
FIT_HEADROOM :: 0.92
// Two passes keep closer to their bitrate (libx264 tends to fall a few percent short), so they aim higher.
@(private)
TWO_PASS_HEADROOM :: 0.97
// After an overshoot the next try aims this much further below what would have fitted.
@(private)
RETRY_MARGIN :: 0.9
// An export re-encoded to fit gives its audio an eighth of the bitrate, within these bounds in kbit/s.
@(private)
FIT_AUDIO_MAX_KBPS :: 160
@(private)
FIT_AUDIO_MIN_KBPS :: 64
// The fewest bits per pixel and frame fit_height keeps a picture height at.
@(private)
FIT_MIN_BITS_PER_PIXEL :: 0.05
// The heights fit_height steps down through, tallest first.
@(private)
FIT_HEIGHTS :: [3]int{1080, 720, 480}

// How the parts are encoded: at a compression's constant quality, or at a set bitrate.
@(private)
Encode :: struct {
	compression: Compression,
	// The average video bitrate in kbit/s, scaled down when thin for the source picture (fit_height); 0
	// encodes at the compression's constant quality.
	video_kbps:  int,
	// 0 means the compression's, or DEFAULT_AUDIO_KBPS.
	audio_kbps:  int,
	// With video_kbps, every part is encoded in two libx264 passes at TWO_PASS_PRESET.
	two_pass:    bool,
}

// How run goes about an export: as it is at `base` first when `as_is`, else (or when that came out too
// big) at `fit`.
@(private)
Strategy :: struct {
	plan:            Plan,
	limit_is_output: bool,
	base:            Compression,
	as_is:           bool,
	fit:             Encode,
}

// What exporting `req` as `out` asks is expected to come to, as run would go about it.
plan :: proc(req: Request, out: Output) -> Plan {
	return strategy(req, out).plan
}

/*
The size limit is the Output's or the compression's, whichever is smaller; a compression with a size
starts from the source (Original). An export without a limit, or expected to fit at its base compression
(estimate), goes as it is. With a limit, `fit` re-encodes at the bitrate that fills its size, in two passes
for a compression with a size: from the start when the export is not expected to fit, and then expected to
take what that aims at, else once the export as it is came out too big.
*/
@(private)
strategy :: proc(req: Request, out: Output) -> (s: Strategy) {
	own := compressions[out.compression].limit_bytes
	limit := out.limit_bytes
	s.limit_is_output = true
	if own > 0 && (limit <= 0 || own < limit) {
		limit = own
		s.limit_is_output = false
	}
	s.plan.limit_bytes = limit
	s.base = own > 0 ? .Original : out.compression
	secs, bytes := measure(req)
	s.plan.secs = secs
	expected := estimate(secs, bytes, s.base)
	headroom := own > 0 ? TWO_PASS_HEADROOM : FIT_HEADROOM
	if limit > 0 {
		s.fit = Encode {
			compression = s.base,
			two_pass    = own > 0,
		}
		s.fit.video_kbps, s.fit.audio_kbps = fit_bitrates(limit, secs, headroom)
	}
	if limit <= 0 || expected <= limit {
		s.as_is = true
		s.plan.expected_bytes = expected
		s.plan.fits = true
		return
	}
	s.plan.fits = s.fit.video_kbps >= MIN_VIDEO_KBPS
	s.plan.expected_bytes = i64(f64(limit) * headroom)
	return
}

/*
How long `req` plays once exported, and the bytes its footage takes in the recordings: each part's share of
each segment (time in gaps between segments has none) at that segment's average rate, over the part's speed
(a re-encode at constant quality keeps roughly the source's rate). A segment of unknown length counts as
nothing.
*/
measure :: proc(req: Request) -> (secs, bytes: f64) {
	for part in req.parts {
		for &segment in req.segments {
			span := buffer.span_of(&segment, part.start_ms, part.end_ms) or_continue
			secs += span.length_secs / part.speed
			bytes += span.bytes / part.speed
		}
	}
	return
}

// The bytes `secs` of output from `bytes` of footage come to at `c`: the footage's, or under a lower
// compression's video and audio bitrate caps, whichever is less. Audio clips are not counted.
@(private)
estimate :: proc(secs, bytes: f64, c: Compression) -> i64 {
	preset := compressions[c]
	if preset.max_kbps <= 0 {return i64(bytes)}
	return i64(min(bytes, f64(preset.max_kbps + preset.audio_kbps) * 1000 / 8 * secs))
}

// The video and audio bitrates in kbit/s that make `secs` of output `headroom` of `limit_bytes`.
@(private)
fit_bitrates :: proc(limit_bytes: i64, secs, headroom: f64) -> (video_kbps, audio_kbps: int) {
	if !(secs > 0) {return 0, 0}
	total := f64(limit_bytes) * 8 * headroom / secs / 1000
	audio_kbps = clamp(int(total / 8), FIT_AUDIO_MIN_KBPS, FIT_AUDIO_MAX_KBPS)
	return int(total) - audio_kbps, audio_kbps
}

/*
The picture height a re-encode at `video_kbps` should scale a `width` x `height` source at `fps` frames
per second to: 0 (the source's own) while the bitrate gives every pixel of every frame at least
FIT_MIN_BITS_PER_PIXEL, else the tallest of FIT_HEIGHTS below the source that does, else the shortest
of them below the source. Never taller than the source; 0 for an unknown source or no bitrate.
*/
@(private)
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
