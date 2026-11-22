package montage

import "core:math"
import "clipmos:buffer"
import "clipmos:export"

// Footage counts as present across gaps between segments up to this long, such as the recorder's
// stop/start split fallback leaves; longer holes mean the footage was pruned or deleted.
COVER_GAP_TOLERANCE_MS :: 1000

// Returns how long the part lasts in the output: its source length divided by its clamped speed.
part_out_secs :: proc(p: Part) -> f64 {
	if p.end_ms <= p.start_ms {
		return 0
	}
	return f64(p.end_ms - p.start_ms) / 1000 / part_speed(p)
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
			ms := f64(part.start_ms) + (t - start) * part_speed(part) * 1000
			return i, clamp(i64(math.round(ms)), part.start_ms, part.end_ms)
		}
		start += length
	}
	unreachable()
}

// Reports whether the buffer still holds the part's footage: the segments, ascending by start_ms as a
// buffer scan lists them, cover the part's whole range apart from gaps of at most COVER_GAP_TOLERANCE_MS.
// A part whose footage was pruned, cleared or deleted is not covered.
part_covered :: proc(p: Part, segments: []buffer.Segment) -> bool {
	covered_to := p.start_ms
	touched := false
	for segment in segments {
		if segment.end_ms <= covered_to || segment.start_ms >= p.end_ms {
			continue
		}
		if segment.start_ms - covered_to > COVER_GAP_TOLERANCE_MS {
			return false
		}
		covered_to = max(covered_to, segment.end_ms)
		touched = true
		if covered_to >= p.end_ms {
			return true
		}
	}
	return touched && p.end_ms - covered_to <= COVER_GAP_TOLERANCE_MS
}

// A piece of a part inside one buffer segment file, in montage order.
Source_Range :: struct {
	// The index of the part in Montage.parts.
	part:        int,
	// The segment file; borrowed from the segments given to source_ranges.
	path:        string,
	// Where the piece starts in the file, and its source length.
	start_secs:  f64,
	length_secs: f64,
}

// Maps every part onto the buffer segment files holding its footage, in montage order, for the preview's
// edit list. A part spanning a segment boundary yields one range per segment, time in gaps between segments
// is skipped, and parts that are not covered (part_covered) yield nothing. Segments must be ascending by
// start_ms. The returned array is allocated with allocator; its paths borrow from segments.
source_ranges :: proc(
	m: Montage,
	segments: []buffer.Segment,
	allocator := context.allocator,
) -> [dynamic]Source_Range {
	ranges := make([dynamic]Source_Range, allocator)
	for part, i in m.parts {
		if !part_covered(part, segments) {
			continue
		}
		for segment in segments {
			from := max(part.start_ms, segment.start_ms)
			to := min(part.end_ms, segment.end_ms)
			if to <= from {
				continue
			}
			append(
				&ranges,
				Source_Range {
					part = i,
					path = segment.path,
					start_secs = f64(from - segment.start_ms) / 1000,
					length_secs = f64(to - from) / 1000,
				},
			)
		}
	}
	return ranges
}

// Returns the parts as export takes them, in montage order, allocated with allocator. Speeds are passed as
// stored; export clamps them itself.
to_export_parts :: proc(m: Montage, allocator := context.allocator) -> [dynamic]export.Part {
	parts := make([dynamic]export.Part, 0, len(m.parts), allocator)
	for part in m.parts {
		append(
			&parts,
			export.Part{start_ms = part.start_ms, end_ms = part.end_ms, speed = part.speed, muted = part.muted},
		)
	}
	return parts
}
