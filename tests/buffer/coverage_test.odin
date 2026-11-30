package buffer_test

import "core:testing"
import "clipmos:buffer"

// A finished segment of [start_ms, end_ms) as a scan reports it, `size` bytes over its whole length.
@(private = "file")
finished :: proc(start_ms, end_ms: i64, size: i64 = 0) -> buffer.Segment {
	return {start_ms = start_ms, end_ms = end_ms, duration_secs = f64(end_ms - start_ms) / 1000, size = size}
}

@(test)
spans_split_a_range_at_segments_and_skip_gaps :: proc(t: ^testing.T) {
	segments := []buffer.Segment{finished(0, 10_000, 10_000), finished(10_500, 20_000, 19_000)}
	list := buffer.spans(segments, 5_000, 15_000, context.temp_allocator)
	if testing.expect_value(t, len(list), 2) {
		a, b := list[0], list[1]
		testing.expect(t, a.segment == &segments[0] && b.segment == &segments[1], "spans name the wrong segments")
		testing.expect_value(t, a.in_secs, 5.0)
		testing.expect_value(t, a.length_secs, 5.0)
		testing.expect(t, a.to_end, "the range runs past the first segment's end")
		testing.expect_value(t, a.bytes, 5_000.0)
		// The 500 ms gap holds nothing: the second share starts at the file's start.
		testing.expect_value(t, b.in_secs, 0.0)
		testing.expect_value(t, b.length_secs, 4.5)
		testing.expect(t, !b.to_end, "the range ends inside the second segment")
		testing.expect_value(t, b.bytes, 9_000.0)
	}
	testing.expect_value(t, len(buffer.spans(segments, 10_100, 10_400, context.temp_allocator)), 0)
	testing.expect_value(t, len(buffer.spans(segments, 20_000, 30_000, context.temp_allocator)), 0)
	// A segment whose length is unknown takes no bytes.
	unknown := []buffer.Segment{{start_ms = 0, end_ms = 10_000, size = 5_000}}
	list = buffer.spans(unknown, 0, 5_000, context.temp_allocator)
	if testing.expect_value(t, len(list), 1) {
		testing.expect_value(t, list[0].bytes, 0.0)
	}
	free_all(context.temp_allocator)
}

// Footage counts as present across gaps up to GAP_TOLERANCE_MS, at either end of the range too.
@(test)
covered_tolerates_short_gaps_only :: proc(t: ^testing.T) {
	gap :: buffer.GAP_TOLERANCE_MS
	segments := []buffer.Segment {
		finished(0, 10_000),
		finished(10_000 + gap, 20_000),
		finished(40_000, 50_000),
	}
	Case :: struct {
		start_ms, end_ms: i64,
		covered:          bool,
	}
	cases := []Case {
		{2_000, 8_000, true},
		{0, 20_000, true},
		{19_000, 20_000 + gap, true},
		{19_000, 20_000 + gap + 1, false},
		{40_000 - gap, 45_000, true},
		{40_000 - gap - 1, 45_000, false},
		{15_000, 45_000, false},
		{25_000, 30_000, false},
		{60_000, 70_000, false},
	}
	for c in cases {
		got := buffer.covered(segments, c.start_ms, c.end_ms)
		testing.expectf(t, got == c.covered, "%d..%d: covered %v, want %v", c.start_ms, c.end_ms, got, c.covered)
	}
	wider := []buffer.Segment{finished(0, 10_000), finished(10_000 + gap + 1, 20_000)}
	testing.expect(t, !buffer.covered(wider, 0, 20_000), "a gap over the tolerance is a hole")
	testing.expect(t, !buffer.covered(nil, 0, 500), "no segments cover nothing")
}

// The segment OBS is still writing ends at the wall clock once that passes its scanned end.
@(test)
the_active_segment_reaches_the_wall_clock :: proc(t: ^testing.T) {
	done := finished(0, 10_000)
	live := finished(10_000, 12_000)
	live.is_active = true
	testing.expect_value(t, buffer.segment_end(done, 30_000), i64(10_000))
	testing.expect_value(t, buffer.segment_end(live, 11_000), i64(12_000))
	testing.expect_value(t, buffer.segment_end(live, 30_000), i64(30_000))

	segments := []buffer.Segment{done, live}
	testing.expect(t, !buffer.touches_active(segments, 0, 9_000, 12_000), "finished footage is not active")
	testing.expect(t, !buffer.touches_active(segments, 0, 10_000, 12_000), "a range ending at its start")
	testing.expect(t, buffer.touches_active(segments, 5_000, 10_500, 12_000), "a range reaching into it")
	testing.expect(t, !buffer.touches_active(segments, 13_000, 14_000, 12_000), "past its end at the scan")
	testing.expect(t, buffer.touches_active(segments, 13_000, 14_000, 15_000), "the file has grown since")
	testing.expect(t, !buffer.touches_active(segments[:1], 0, 50_000, 50_000), "no file is active")
}
