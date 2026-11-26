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

// Returns the parts export renders, in montage order: those whose footage is still there (`covered[i]` for
// part i, as part_covered reports it), with the Clip Audio track's volume and mute applied to each.
// Allocated with allocator. Speeds are passed as stored; export clamps them itself.
to_export_parts :: proc(m: Montage, covered: []bool, allocator := context.allocator) -> [dynamic]export.Part {
	parts := make([dynamic]export.Part, 0, len(m.parts), allocator)
	for part, i in m.parts {
		if !covered[i] {
			continue
		}
		exported := export.Part {
			start_ms = part.start_ms,
			end_ms   = part.end_ms,
			speed    = part.speed,
			muted    = part.muted || m.clip_muted,
			volume   = m.clip_volume * part.volume,
		}
		append(&parts, exported)
	}
	return parts
}

// Returns the audio clips export lays under the montage, from the tracks that are not muted, on the
// timeline of the exported parts: the spans of parts that are not covered (`covered[i]` for part i) are cut
// out of the clips and what follows moves up, and nothing reaches past the montage's end. A clip cut in
// pieces keeps its fade in on its first piece and its fade out on its last; a piece's volume is its clip's
// times its track's. Allocated with allocator; the paths borrow from m.
to_export_audio :: proc(
	m: Montage,
	covered: []bool,
	allocator := context.allocator,
) -> [dynamic]export.Audio_Clip {
	clips := make([dynamic]export.Audio_Clip, allocator)
	for track in m.tracks {
		if track.muted {
			continue
		}
		for c in track.clips {
			clip_end := audio_clip_end(c)
			first := len(clips)
			span_start, exported_start: f64
			for part, i in m.parts {
				span_end := span_start + part_out_secs(part)
				defer span_start = span_end
				if !covered[i] {
					continue
				}
				defer exported_start += span_end - span_start
				lo, hi := max(c.at_secs, span_start), min(clip_end, span_end)
				if hi <= lo {
					continue
				}
				piece := export.Audio_Clip {
					path          = c.source.path,
					at_secs       = exported_start + (lo - span_start),
					in_secs       = c.in_secs + (lo - c.at_secs),
					length_secs   = hi - lo,
					volume        = c.volume * track.volume,
					fade_in_secs  = c.fade_in_secs if lo == c.at_secs else 0,
					fade_out_secs = c.fade_out_secs if hi == clip_end else 0,
				}
				// Neighbouring covered parts leave the clip in one piece.
				if len(clips) > first {
					last := &clips[len(clips) - 1]
					if abs(last.at_secs + last.length_secs - piece.at_secs) < 0.000_000_001 &&
					   abs(last.in_secs + last.length_secs - piece.in_secs) < 0.000_000_001 {
						last.length_secs += piece.length_secs
						last.fade_out_secs = piece.fade_out_secs
						continue
					}
				}
				append(&clips, piece)
			}
			for &piece in clips[first:] {
				piece.fade_in_secs = min(piece.fade_in_secs, piece.length_secs)
				piece.fade_out_secs = min(piece.fade_out_secs, piece.length_secs - piece.fade_in_secs)
			}
		}
	}
	return clips
}
