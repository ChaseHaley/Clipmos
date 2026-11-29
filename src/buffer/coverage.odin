package buffer

// Footage counts as present across gaps between segments up to this long, such as the recorder's stop/start
// split fallback leaves; longer holes mean the footage was pruned or deleted.
GAP_TOLERANCE_MS :: 1000

// One segment's share of a time range.
Span :: struct {
	// Borrowed from the segments the span was taken from.
	segment:     ^Segment,
	// Where the share starts in the file, and how long it lasts.
	in_secs:     f64,
	length_secs: f64,
	// The range runs to the end of the file.
	to_end:      bool,
	// What the share takes in the file at the segment's average rate; 0 for a segment of unknown length.
	bytes:       f64,
}

// The end of `segment` at `now_ms`: the file OBS is still writing has grown since the scan that timed it.
segment_end :: proc(segment: Segment, now_ms: i64) -> i64 {
	return max(segment.end_ms, now_ms) if segment.is_active else segment.end_ms
}

// The time [start_ms, end_ms) shares with `segment`, as long as it is at `now_ms`; ok is false when none.
overlap :: proc(segment: Segment, start_ms, end_ms, now_ms: i64) -> (from, to: i64, ok: bool) {
	from, to = max(start_ms, segment.start_ms), min(end_ms, segment_end(segment, now_ms))
	return from, to, from < to
}

// The share of [start_ms, end_ms) that `segment` holds as scanned; ok is false when they do not overlap.
span_of :: proc(segment: ^Segment, start_ms, end_ms: i64) -> (span: Span, ok: bool) {
	from, to := overlap(segment^, start_ms, end_ms, 0) or_return
	span = Span {
		segment     = segment,
		in_secs     = f64(from - segment.start_ms) / 1000,
		length_secs = f64(to - from) / 1000,
		to_end      = end_ms >= segment.end_ms,
	}
	if segment.duration_secs > 0 {span.bytes = f64(segment.size) / segment.duration_secs * span.length_secs}
	return span, true
}

/*
The shares of [start_ms, end_ms) the segments hold, in their order; time in gaps between segments has none.
`segments` must be ascending by start_ms, as a scan lists them. Allocated with `allocator`.
*/
spans :: proc(segments: []Segment, start_ms, end_ms: i64, allocator := context.allocator) -> []Span {
	list := make([dynamic]Span, allocator)
	for &segment in segments {
		if span, ok := span_of(&segment, start_ms, end_ms); ok {append(&list, span)}
	}
	return list[:]
}

/*
Whether the segments still hold the footage of [start_ms, end_ms): they cover it apart from gaps of at most
GAP_TOLERANCE_MS. `segments` must be ascending by start_ms. A range whose footage was pruned, cleared or
deleted is not covered.
*/
covered :: proc(segments: []Segment, start_ms, end_ms: i64) -> bool {
	covered_to := start_ms
	touched := false
	for segment in segments {
		if segment.end_ms <= covered_to || segment.start_ms >= end_ms {continue}
		if segment.start_ms - covered_to > GAP_TOLERANCE_MS {return false}
		covered_to = max(covered_to, segment.end_ms)
		touched = true
		if covered_to >= end_ms {return true}
	}
	return touched && end_ms - covered_to <= GAP_TOLERANCE_MS
}

// Whether [start_ms, end_ms) reaches into the segment OBS is still writing, as long as it is at `now_ms`.
touches_active :: proc(segments: []Segment, start_ms, end_ms, now_ms: i64) -> bool {
	for segment in segments {
		if !segment.is_active {continue}
		if _, _, ok := overlap(segment, start_ms, end_ms, now_ms); ok {return true}
	}
	return false
}
