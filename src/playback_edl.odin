package main

// Buffer EDLs: edit lists of buffer footage that one mpv player plays as a single timeline, part after part
// with no gaps, while each part keeps the absolute time its footage was recorded at. The viewer and the
// thumbnail play every segment this way, and the Editor each montage part.

import "core:math"
import "core:strings"
import "clipmos:mpv"
import "clipmos:timeline"

// `length` seconds of the segment file `path` from `file_secs` into it, recorded from absolute time
// `start_ms` on. A `live` part is of the file OBS is still writing, whose length grows with the clock.
Buffer_Part :: struct {
	path:      string,
	start_ms:  i64,
	file_secs: f64,
	length:    f64,
	live:      bool,
}

// The EDL of the whole buffer now: every segment, as long as the timeline's track makes it
// (timeline.segment_secs). Paths are borrowed from the snapshot; the slice is frame scratch.
buffer_parts :: proc(a: ^App) -> []Buffer_Part {
	segments := services_segments(a)
	parts := make([]Buffer_Part, len(segments), context.temp_allocator)
	for s, i in segments {
		length := timeline.segment_secs(s, a.now_ms)
		parts[i] = {path = s.path, start_ms = s.start_ms, length = length, live = s.is_active}
	}
	return parts
}

// The edl:// URL that plays `parts`, in frame scratch.
buffer_edl_url :: proc(parts: []Buffer_Part) -> string {
	edl := make([]mpv.Edl_Part, len(parts), context.temp_allocator)
	for part, i in parts {
		edl[i] = {path = part.path, start = part.file_secs, length = part.length}
	}
	return mpv.edl_url(edl, context.temp_allocator)
}

// Replaces `parts` with copies of `from` that own their paths.
buffer_parts_take :: proc(parts: ^[dynamic]Buffer_Part, from: []Buffer_Part) {
	buffer_parts_free(parts)
	for part in from {
		copied := part
		copied.path = strings.clone(part.path)
		append(parts, copied)
	}
}

// Frees the paths buffer_parts_take copied and empties `parts`.
buffer_parts_free :: proc(parts: ^[dynamic]Buffer_Part) {
	for part in parts {
		delete(part.path)
	}
	clear(parts)
}

// Whether `x` and `y` play the same footage. A live part's length is left out, as it grows every frame:
// callers that follow the growth compare buffer_parts_total.
buffer_parts_equal :: proc(x, y: []Buffer_Part) -> bool {
	if len(x) != len(y) {
		return false
	}
	for part, i in x {
		other := y[i]
		if part.path != other.path || part.start_ms != other.start_ms || part.live != other.live ||
		   abs(part.file_secs - other.file_secs) > 0.001 {
			return false
		}
		if !part.live && abs(part.length - other.length) > 0.001 {
			return false
		}
	}
	return true
}

// The EDL's length in seconds.
buffer_parts_total :: proc(parts: []Buffer_Part) -> f64 {
	total: f64
	for part in parts {
		total += part.length
	}
	return total
}

// Where absolute time `ms` sits on the EDL of `parts`, a part's end included. `inside` is false when the time
// is in no part: then `secs` is the start of the next part, or the end.
buffer_parts_secs :: proc(parts: []Buffer_Part, ms: i64) -> (secs: f64, inside: bool) {
	begin: f64
	for part in parts {
		if ms < part.start_ms {
			return begin, false
		}
		if ms <= part.start_ms + i64(part.length * 1000) {
			return begin + clamp(f64(ms - part.start_ms) / 1000, 0, part.length), true
		}
		begin += part.length
	}
	return begin, false
}

// The absolute time at `secs` on the EDL of `parts`; a part boundary belongs to the later part, and times
// past the end map to the last part's end.
buffer_parts_ms :: proc(parts: []Buffer_Part, secs: f64) -> i64 {
	begin: f64
	for part in parts {
		if secs < begin + part.length {
			return part.start_ms + i64(math.round(max(secs - begin, 0) * 1000))
		}
		begin += part.length
	}
	if len(parts) == 0 {
		return 0
	}
	last := parts[len(parts) - 1]
	return last.start_ms + i64(math.round(last.length * 1000))
}

// The index of the part absolute time `ms` is in, or of the next part after it, or the last; -1 without
// parts.
buffer_parts_index :: proc(parts: []Buffer_Part, ms: i64) -> int {
	for part, i in parts {
		if ms <= part.start_ms + i64(part.length * 1000) {
			return i
		}
	}
	return len(parts) - 1
}
