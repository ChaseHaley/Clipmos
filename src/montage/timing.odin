package montage

import "core:math"
import "clipmos:buffer"

// Returns how long the part lasts in the output: its source length divided by its clamped speed.
part_out_secs :: proc(p: Part) -> f64 {
	if p.end_ms <= p.start_ms {
		return 0
	}
	return part_offset_at(p, f64(p.end_ms))
}

// Returns the output seconds from the part's start to source time `source_ms` played at the part's speed;
// part_source_at is its inverse. Neither is clamped to the part.
part_offset_at :: proc(p: Part, source_ms: f64) -> f64 {
	return (source_ms - f64(p.start_ms)) / 1000 / p.speed
}

// Returns the source time, in milliseconds, `offset_secs` of output into the part.
part_source_at :: proc(p: Part, offset_secs: f64) -> f64 {
	return f64(p.start_ms) + offset_secs * p.speed * 1000
}

// Returns the montage's edit points in output seconds, unordered: its start and end, the starts of its parts
// and both edges of every audio clip, without those that move while the part or audio clip with id `skip`
// is edited: the clip's own edges, or the starts of the parts after the part.
edit_points :: proc(m: Montage, skip: u64 = 0, allocator := context.allocator) -> [dynamic]f64 {
	points := make([dynamic]f64, 0, len(m.parts) + 2, allocator)
	append(&points, 0, total_out_secs(m))
	at: f64
	for part in m.parts {
		append(&points, at)
		if part.id == skip {break}
		at += part_out_secs(part)
	}
	for track in m.tracks {
		for c in track.clips {
			if c.id != skip {append(&points, c.at_secs, audio_clip_end(c))}
		}
	}
	return points
}

// Returns the output length of the whole montage.
total_out_secs :: proc(m: Montage) -> f64 {
	return out_of_part(m, len(m.parts))
}

// Returns the output time at which part index starts; an index past the end gives the total length.
out_of_part :: proc(m: Montage, index: int) -> f64 {
	total: f64
	for part in m.parts[:clamp(index, 0, len(m.parts))] {
		total += part_out_secs(part)
	}
	return total
}

// Maps an output time onto the part playing at it and the absolute source time shown there. out_sec is
// clamped into the montage; at the exact boundary between two parts the earlier part wins. Returns index -1
// when the montage has no parts.
locate_out :: proc(m: Montage, out_sec: f64) -> (index: int, source_ms: i64) {
	if len(m.parts) == 0 {
		return -1, 0
	}
	t := out_sec if out_sec == out_sec else 0
	t = clamp(t, 0, total_out_secs(m))
	start: f64
	for part, i in m.parts {
		length := part_out_secs(part)
		if t <= start + length || i == len(m.parts) - 1 {
			ms := part_source_at(part, t - start)
			return i, clamp(i64(math.round(ms)), part.start_ms, part.end_ms)
		}
		start += length
	}
	unreachable()
}

// Reports whether the buffer still holds the part's footage (buffer.covered). `segments` must be ascending
// by start_ms, as a buffer scan lists them.
part_covered :: proc(p: Part, segments: []buffer.Segment) -> bool {
	return buffer.covered(segments, p.start_ms, p.end_ms)
}

// A share of a part held by one buffer segment file, in montage order.
Part_Span :: struct {
	// The index of the part in Montage.parts.
	part: int,
	span: buffer.Span,
}

// Maps every part onto the buffer segment files holding its footage, in montage order, for the preview's
// edit list. A part spanning a segment boundary yields one span per segment, time in gaps between segments
// is skipped, and parts that are not covered (part_covered) yield nothing. Segments must be ascending by
// start_ms. The returned array is allocated with allocator; its spans borrow from segments.
part_spans :: proc(
	m: Montage,
	segments: []buffer.Segment,
	allocator := context.allocator,
) -> [dynamic]Part_Span {
	list := make([dynamic]Part_Span, allocator)
	for part, i in m.parts {
		if !part_covered(part, segments) {continue}
		for &segment in segments {
			if span, ok := buffer.span_of(&segment, part.start_ms, part.end_ms); ok {
				append(&list, Part_Span{part = i, span = span})
			}
		}
	}
	return list
}

// The output length of the footage an export renders: the parts the buffer covers (part_covered), each
// without the gaps between its segments, at its speed. Segments must be ascending by start_ms.
covered_out_secs :: proc(m: Montage, segments: []buffer.Segment) -> f64 {
	total: f64
	for part in m.parts {
		if !part_covered(part, segments) {continue}
		for &segment in segments {
			if span, ok := buffer.span_of(&segment, part.start_ms, part.end_ms); ok {
				total += span.length_secs / part.speed
			}
		}
	}
	return total
}
