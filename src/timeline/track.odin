// Package timeline maps the rolling buffer onto the Buffer view's timeline. Segments are laid back to back by
// their media duration (wall-clock gaps between recordings are collapsed), so a timeline position is
// "seconds of concatenated media", while event and clip times are absolute Unix epoch milliseconds. The
// package also owns the zoom/pan view model, the ruler ticks and the clock/duration text formats. Everything
// here is pure: no I/O, no globals, and every allocation goes through an explicit allocator.
package timeline

import "core:math"
import "clipmos:buffer"

// `start_ms`/`end_ms` are absolute; the active segment's end follows the wall clock.
Item :: struct {
	start_sec:     f64,
	duration_secs: f64,
	start_ms:      i64,
	end_ms:        i64,
}

Track :: struct {
	items:      [dynamic]Item,
	total_secs: f64,
}

// `segments` ascend, as the buffer scan returns them. Each is as long as segment_secs makes it at `now_ms`,
// so the live timeline keeps growing between buffer snapshots. Release with `track_destroy`.
track_build :: proc(segments: []buffer.Segment, now_ms: i64, allocator := context.allocator) -> Track {
	track := Track {
		items = make([dynamic]Item, 0, len(segments), allocator),
	}
	track_rebuild(&track, segments, now_ms)
	return track
}

// The segment list comes from a single scan, with at most its last segment active.
track_rebuild :: proc(track: ^Track, segments: []buffer.Segment, now_ms: i64) {
	clear(&track.items)
	track.total_secs = 0
	for segment in segments {
		duration := segment_secs(segment, now_ms)
		append(
			&track.items,
			Item {
				start_sec = track.total_secs,
				duration_secs = duration,
				start_ms = segment.start_ms,
				end_ms = segment.start_ms + i64(duration * 1000),
			},
		)
		track.total_secs += duration
	}
}

track_advance :: proc(track: ^Track, segments: []buffer.Segment, now_ms: i64) {
	if len(segments) == 0 {return}
	last := segments[len(segments) - 1]
	if !last.is_active {return}
	item := &track.items[len(track.items) - 1]
	item.duration_secs = segment_secs(last, now_ms)
	item.end_ms = item.start_ms + i64(item.duration_secs * 1000)
	track.total_secs = item.start_sec + item.duration_secs
}

// The file OBS is still writing holds at least the time since it began (buffer.segment_end). The buffer EDLs
// the viewer and the thumbnail play give each segment this length too.
segment_secs :: proc(segment: buffer.Segment, now_ms: i64) -> f64 {
	return max(segment.duration_secs, f64(buffer.segment_end(segment, now_ms) - segment.start_ms) / 1000)
}

track_destroy :: proc(t: ^Track) {
	delete(t.items)
	t^ = {}
}

track_span :: proc(t: Track) -> (first_ms, last_ms: i64, ok: bool) {
	if len(t.items) == 0 {
		return
	}
	return t.items[0].start_ms, t.items[len(t.items) - 1].end_ms, true
}

// A time in a gap snaps to the start of the next item, so markers and clip bounds that sit in a gap stay
// visible (spec-buffer-ui E23).
abs_to_pos_snapped :: proc(t: Track, ms: i64) -> f64 {
	for item in t.items {
		if ms < item.start_ms {
			return item.start_sec
		}
		if ms <= item.end_ms {
			return item.start_sec + f64(ms - item.start_ms) / 1000
		}
	}
	return t.total_secs
}

// As the timeline hit test does (spec-buffer-ui 4.5).
pos_to_abs :: proc(t: Track, sec: f64) -> i64 {
	index, offset := locate(t, sec)
	if index < 0 {
		return 0
	}
	return t.items[index].start_ms + i64(math.round(offset * 1000))
}

// A position exactly on a boundary belongs to the earlier item.
@(private = "file")
locate :: proc(t: Track, sec: f64) -> (item: int, offset_secs: f64) {
	if len(t.items) == 0 {
		return -1, 0
	}
	target := clamp(sec, 0, t.total_secs)
	if math.is_nan(sec) {
		target = 0
	}
	item = len(t.items) - 1
	for candidate, index in t.items {
		if candidate.start_sec <= target && target <= candidate.start_sec + candidate.duration_secs {
			item = index
			break
		}
	}
	found := t.items[item]
	return item, clamp(target - found.start_sec, 0, found.duration_secs)
}

// Where a seek to `ms` lands (spec-recording 4.8 with the spec-buffer-ui E22 fix).
snap_abs :: proc(t: Track, ms: i64) -> (snapped: i64, ok: bool) {
	for item in t.items {
		if ms < item.start_ms {return item.start_ms, true}
		if ms <= item.end_ms {return ms, true}
	}
	if len(t.items) == 0 {return 0, false}
	last := t.items[len(t.items) - 1]
	return last.start_ms + i64(math.round(last.duration_secs * 1000)), true
}
