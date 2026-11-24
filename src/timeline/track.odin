// Package timeline maps the rolling buffer onto the Buffer view's timeline. Segments are laid back to back by
// their media duration (wall-clock gaps between recordings are collapsed), so a timeline position is
// "seconds of concatenated media", while event and clip times are absolute Unix epoch milliseconds. The
// package also owns the zoom/pan view model, the ruler ticks and the clock/duration text formats. Everything
// here is pure: no I/O, no globals, and every allocation goes through an explicit allocator.
package timeline

import "core:math"
import "clipmos:buffer"

// MIN_CLIP_MS is the shortest clip range the Start/End handles may form (spec-buffer-ui 4.7).
MIN_CLIP_MS :: 250

// Item is one buffer segment placed on the timeline. `segment` indexes the `[]buffer.Segment` the track was
// built from; `start_sec` is the sum of all earlier durations; `start_ms`/`end_ms` are the segment's absolute
// bounds (the active segment's end follows the wall clock).
Item :: struct {
	segment:       int,
	start_sec:     f64,
	duration_secs: f64,
	start_ms:      i64,
	end_ms:        i64,
}

// Track is the whole buffer laid out end to end; `total_secs` is the sum of every item's duration.
Track :: struct {
	items:      [dynamic]Item,
	total_secs: f64,
}

// track_build lays `segments` (ascending, as the buffer scan returns them) back to back with gaps collapsed.
// The active segment's duration is extended to `now_ms` so the live timeline keeps growing between buffer
// snapshots; it never shrinks below the scanned duration. `items` is allocated with `allocator`; release it
// with `track_destroy`.
track_build :: proc(segments: []buffer.Segment, now_ms: i64, allocator := context.allocator) -> Track {
	track := Track {
		items = make([dynamic]Item, 0, len(segments), allocator),
	}
	for segment, index in segments {
		duration := segment.duration_secs
		if !(duration > 0) || math.is_inf(duration) {
			duration = 0
		}
		if segment.is_active {
			duration = max(duration, f64(now_ms - segment.start_ms) / 1000)
		}
		append(
			&track.items,
			Item {
				segment = index,
				start_sec = track.total_secs,
				duration_secs = duration,
				start_ms = segment.start_ms,
				end_ms = segment.start_ms + i64(duration * 1000),
			},
		)
		track.total_secs += duration
	}
	return track
}

// track_destroy frees the item array and resets the track to empty.
track_destroy :: proc(t: ^Track) {
	delete(t.items)
	t^ = {}
}

// abs_to_pos converts an absolute time to a timeline position. The first item whose `[start_ms, end_ms]`
// contains `ms` wins; a time in a gap between recordings or outside the buffer reports `ok = false`.
abs_to_pos :: proc(t: Track, ms: i64) -> (sec: f64, ok: bool) {
	for item in t.items {
		if item.start_ms <= ms && ms <= item.end_ms {
			return item.start_sec + f64(ms - item.start_ms) / 1000, true
		}
	}
	return 0, false
}

// abs_to_pos_snapped is `abs_to_pos` for drawing: a time inside a gap snaps to the start of the next item,
// a time before the buffer to 0 and a time after it to `total_secs`, so markers and clip bounds that sit in a
// gap stay visible (spec-buffer-ui E23). An empty track maps everything to 0.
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

// pos_to_abs converts a timeline position to an absolute time, as the timeline hit test does (spec-buffer-ui
// 4.5): `sec` is clamped to the track, the first item with `start_sec <= sec <= end` is used (else the last),
// and the offset into it is rounded to whole milliseconds. An empty track returns 0.
pos_to_abs :: proc(t: Track, sec: f64) -> i64 {
	index, offset := locate(t, sec)
	if index < 0 {
		return 0
	}
	return t.items[index].start_ms + i64(math.round(offset * 1000))
}

// locate finds the item under timeline position `sec` (clamped to the track) and the offset into that
// item's media, clamped to `[0, duration_secs]`. A position exactly on a boundary belongs to the earlier
// item. An empty track returns `item = -1`.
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

// locate_abs is where a seek to absolute time `ms` lands (spec-recording 4.8 with the spec-buffer-ui E22
// fix): the item containing `ms`; else, inside a gap, the next item at offset 0; else the first item at 0
// when `ms` precedes the buffer, or the last item at its end when it follows it. An empty track returns
// `item = -1`.
locate_abs :: proc(t: Track, ms: i64) -> (item: int, offset_secs: f64) {
	for candidate, index in t.items {
		if ms < candidate.start_ms {
			return index, 0
		}
		if ms <= candidate.end_ms {
			return index, clamp(f64(ms - candidate.start_ms) / 1000, 0, candidate.duration_secs)
		}
	}
	if len(t.items) == 0 {
		return -1, 0
	}
	last := len(t.items) - 1
	return last, t.items[last].duration_secs
}

// clamp_in_handle is where the Start handle lands when dragged to `target_ms`: at least MIN_CLIP_MS before
// the End bound when one is set (spec-buffer-ui 4.7).
clamp_in_handle :: proc(target_ms: i64, out_ms: i64, has_out: bool) -> i64 {
	if has_out {
		return min(target_ms, out_ms - MIN_CLIP_MS)
	}
	return target_ms
}

// clamp_out_handle is where the End handle lands when dragged to `target_ms`: at least MIN_CLIP_MS after the
// Start bound when one is set (spec-buffer-ui 4.7).
clamp_out_handle :: proc(target_ms: i64, in_ms: i64, has_in: bool) -> i64 {
	if has_in {
		return max(target_ms, in_ms + MIN_CLIP_MS)
	}
	return target_ms
}

/*
drag_handle is where both bounds land when the Start (`start` set) or End handle of the range
[in_ms, out_ms] is dragged to `target_ms`: that bound follows, kept MIN_CLIP_MS from the other, until the
target passes the other bound; then the handles trade places, the other bound becomes the dragged one's,
and the dragged handle carries on as the other kind (`start` comes back flipped).
*/
drag_handle :: proc(start: bool, target_ms, in_ms, out_ms: i64) -> (new_in, new_out: i64, now_start: bool) {
	switch {
	case start && target_ms > out_ms:
		return out_ms, clamp_out_handle(target_ms, out_ms, true), false
	case !start && target_ms < in_ms:
		return clamp_in_handle(target_ms, in_ms, true), in_ms, true
	case start:
		return clamp_in_handle(target_ms, out_ms, true), out_ms, true
	case:
		return in_ms, clamp_out_handle(target_ms, in_ms, true), false
	}
}
