// Package timeline maps the rolling buffer onto the Buffer view's timeline. Segments are laid back to back by
// their media duration (wall-clock gaps between recordings are collapsed), so a timeline position is
// "seconds of concatenated media", while event and clip times are absolute Unix epoch milliseconds. The
// package also owns the zoom/pan view model, the ruler ticks and the clock/duration text formats. Everything
// here is pure: no I/O, no globals, and every allocation goes through an explicit allocator.
package timeline

import "core:math"
import "clipmos:buffer"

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

// track_build lays `segments` (ascending, as the buffer scan returns them) back to back with gaps collapsed,
// each as long as segment_secs makes it at `now_ms`, so the live timeline keeps growing between buffer
// snapshots. `items` is allocated with `allocator`; release it with `track_destroy`.
track_build :: proc(segments: []buffer.Segment, now_ms: i64, allocator := context.allocator) -> Track {
	track := Track {
		items = make([dynamic]Item, 0, len(segments), allocator),
	}
	for segment, index in segments {
		duration := segment_secs(segment, now_ms)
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

// How many seconds of footage `segment` holds at `now_ms`: its scanned duration, and for the file OBS is
// still writing never less than the time since it began (buffer.segment_end). The buffer EDLs the viewer and
// the thumbnail play give each segment this length too.
segment_secs :: proc(segment: buffer.Segment, now_ms: i64) -> f64 {
	return max(segment.duration_secs, f64(buffer.segment_end(segment, now_ms) - segment.start_ms) / 1000)
}

track_destroy :: proc(t: ^Track) {
	delete(t.items)
	t^ = {}
}

// track_span is the absolute time from the track's first item's start to its last item's end; `ok` is false
// for an empty track.
track_span :: proc(t: Track) -> (first_ms, last_ms: i64, ok: bool) {
	if len(t.items) == 0 {
		return
	}
	return t.items[0].start_ms, t.items[len(t.items) - 1].end_ms, true
}

// abs_to_pos_snapped converts an absolute time to a timeline position for drawing: a time inside an item maps
// into it, one inside a gap snaps to the start of the next item, one before the buffer to 0 and one after it
// to `total_secs`, so markers and clip bounds that sit in a gap stay visible (spec-buffer-ui E23). An empty
// track maps everything to 0.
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
