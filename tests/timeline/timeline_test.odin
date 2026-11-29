package timeline_test

import "core:math"
import "core:testing"
import "clipmos:buffer"
import "clipmos:timeline"

// BASE_MS is an arbitrary fixed wall-clock origin (2025-07-01 12:00:00 UTC) so every test is deterministic.
BASE_MS :: 1_751_371_200_000

// sample_segments builds three recordings: 10 s, then a 90 s wall-clock gap, 20 s, then an 80 s gap and an
// active segment whose scan reported 5 s.
@(private = "file")
sample_segments :: proc() -> [3]buffer.Segment {
	return {
		{start_ms = BASE_MS, end_ms = BASE_MS + 10_000, duration_secs = 10},
		{start_ms = BASE_MS + 100_000, end_ms = BASE_MS + 120_000, duration_secs = 20},
		{start_ms = BASE_MS + 200_000, end_ms = BASE_MS + 205_000, duration_secs = 5, is_active = true},
	}
}

// sample_track is `sample_segments` built with the wall clock 30 s into the active segment.
@(private = "file")
sample_track :: proc() -> timeline.Track {
	segments := sample_segments()
	return timeline.track_build(segments[:], BASE_MS + 230_000)
}

@(test)
track_build_collapses_gaps_and_extends_active :: proc(t: ^testing.T) {
	track := sample_track()
	defer timeline.track_destroy(&track)

	testing.expect_value(t, len(track.items), 3)
	testing.expect_value(t, track.total_secs, 60.0)
	expected := [3]timeline.Item {
		{segment = 0, start_sec = 0, duration_secs = 10, start_ms = BASE_MS, end_ms = BASE_MS + 10_000},
		{
			segment = 1,
			start_sec = 10,
			duration_secs = 20,
			start_ms = BASE_MS + 100_000,
			end_ms = BASE_MS + 120_000,
		},
		{
			segment = 2,
			start_sec = 30,
			duration_secs = 30,
			start_ms = BASE_MS + 200_000,
			end_ms = BASE_MS + 230_000,
		},
	}
	for item, index in track.items {
		testing.expectf(t, item == expected[index], "item %d: got %v, want %v", index, item, expected[index])
	}
}

@(test)
track_build_keeps_longer_scanned_active_duration :: proc(t: ^testing.T) {
	segments := sample_segments()
	segments[2].duration_secs = 40
	track := timeline.track_build(segments[:], BASE_MS + 210_000)
	defer timeline.track_destroy(&track)

	testing.expect_value(t, track.items[2].duration_secs, 40.0)
	testing.expect_value(t, track.items[2].end_ms, i64(BASE_MS + 240_000))
	testing.expect_value(t, track.total_secs, 70.0)
}

@(test)
track_build_empty :: proc(t: ^testing.T) {
	track := timeline.track_build(nil, BASE_MS)
	defer timeline.track_destroy(&track)

	testing.expect_value(t, len(track.items), 0)
	testing.expect_value(t, track.total_secs, 0.0)
	_, _, ok := timeline.track_span(track)
	testing.expect(t, !ok, "an empty track has no span")
	testing.expect_value(t, timeline.abs_to_pos_snapped(track, BASE_MS), 0.0)
	testing.expect_value(t, timeline.pos_to_abs(track, 5), i64(0))
	item, offset := timeline.locate(track, 5)
	testing.expect_value(t, item, -1)
	testing.expect_value(t, offset, 0.0)
	item, offset = timeline.locate_abs(track, BASE_MS)
	testing.expect_value(t, item, -1)
	testing.expect_value(t, offset, 0.0)
}

@(test)
abs_and_pos_round_trip :: proc(t: ^testing.T) {
	track := sample_track()
	defer timeline.track_destroy(&track)

	for item in track.items {
		for offset_ms in ([?]i64{1, 250, 1_234, 4_999}) {
			ms := item.start_ms + offset_ms
			sec := timeline.abs_to_pos_snapped(track, ms)
			testing.expectf(
				t,
				math.abs(sec - (item.start_sec + f64(offset_ms) / 1000)) < 1e-9,
				"%d ms mapped to %v",
				ms,
				sec,
			)
			testing.expect_value(t, timeline.pos_to_abs(track, sec), ms)
		}
	}
	for sec in ([?]f64{0.5, 9.75, 10.5, 29.001, 45.25, 59.999}) {
		ms := timeline.pos_to_abs(track, sec)
		back := timeline.abs_to_pos_snapped(track, ms)
		testing.expectf(t, math.abs(back - sec) <= 0.0005 + 1e-9, "position %v came back as %v", sec, back)
	}
}

@(test)
pos_to_abs_clamps_to_track :: proc(t: ^testing.T) {
	track := sample_track()
	defer timeline.track_destroy(&track)

	testing.expect_value(t, timeline.pos_to_abs(track, -3), i64(BASE_MS))
	testing.expect_value(t, timeline.pos_to_abs(track, 1000), i64(BASE_MS + 230_000))
	// A boundary belongs to the earlier segment: its end, not the next segment's start.
	testing.expect_value(t, timeline.pos_to_abs(track, 10), i64(BASE_MS + 10_000))
}

@(test)
gap_times_snap_to_next_segment :: proc(t: ^testing.T) {
	track := sample_track()
	defer timeline.track_destroy(&track)

	gap_ms := i64(BASE_MS + 50_000)
	testing.expect_value(t, timeline.abs_to_pos_snapped(track, gap_ms), 10.0)
	testing.expect_value(t, timeline.abs_to_pos_snapped(track, BASE_MS + 150_000), 30.0)
	testing.expect_value(t, timeline.abs_to_pos_snapped(track, BASE_MS - 1), 0.0)
	testing.expect_value(t, timeline.abs_to_pos_snapped(track, BASE_MS + 999_999), 60.0)
	testing.expect_value(t, timeline.abs_to_pos_snapped(track, BASE_MS + 105_000), 15.0)

	// Seeking into a gap lands on the next segment's start, not the end of the buffer.
	item, offset := timeline.locate_abs(track, gap_ms)
	testing.expect_value(t, item, 1)
	testing.expect_value(t, offset, 0.0)
	item, offset = timeline.locate_abs(track, BASE_MS - 5_000)
	testing.expect_value(t, item, 0)
	testing.expect_value(t, offset, 0.0)
	item, offset = timeline.locate_abs(track, BASE_MS + 999_999)
	testing.expect_value(t, item, 2)
	testing.expect_value(t, offset, 30.0)
	item, offset = timeline.locate_abs(track, BASE_MS + 104_500)
	testing.expect_value(t, item, 1)
	testing.expect_value(t, offset, 4.5)
}

@(test)
locate_at_boundaries :: proc(t: ^testing.T) {
	track := sample_track()
	defer timeline.track_destroy(&track)

	Case :: struct {
		sec:    f64,
		item:   int,
		offset: f64,
	}
	cases := [?]Case {
		{sec = -1, item = 0, offset = 0},
		{sec = 0, item = 0, offset = 0},
		{sec = 10, item = 0, offset = 10},
		{sec = 10.5, item = 1, offset = 0.5},
		{sec = 30, item = 1, offset = 20},
		{sec = 30.25, item = 2, offset = 0.25},
		{sec = 60, item = 2, offset = 30},
		{sec = 75, item = 2, offset = 30},
		{sec = math.nan_f64(), item = 0, offset = 0},
	}
	for c in cases {
		item, offset := timeline.locate(track, c.sec)
		testing.expectf(t, item == c.item, "locate(%v): item %d, want %d", c.sec, item, c.item)
		testing.expectf(
			t,
			math.abs(offset - c.offset) < 1e-9,
			"locate(%v): offset %v, want %v",
			c.sec,
			offset,
			c.offset,
		)
	}
}

@(test)
range_drag_keeps_minimum_clip_length :: proc(t: ^testing.T) {
	r := timeline.Range{5_000, 10_000, true, true}
	testing.expect(t, timeline.range_drag(&r, true, 9_900), "a Start drag short of End stays Start")
	testing.expect_value(t, r, timeline.Range{9_750, 10_000, true, true})
	r = {5_000, 10_000, true, true}
	testing.expect(t, !timeline.range_drag(&r, false, 5_100), "an End drag short of Start stays End")
	testing.expect_value(t, r, timeline.Range{5_000, 5_250, true, true})
	// A lone bound just follows the pointer.
	r = {in_ms = 5_000, has_in = true}
	testing.expect(t, timeline.range_drag(&r, true, 20_000), "a lone Start stays Start")
	testing.expect_value(t, r, timeline.Range{in_ms = 20_000, has_in = true})
}

// Dragging a handle past the other bound swaps them: Start dragged beyond End becomes End, and the other way.
@(test)
range_handles_trade_places_when_crossed :: proc(t: ^testing.T) {
	Case :: struct {
		start:         bool,
		target:        i64,
		in_ms, out_ms: i64,
		now_start:     bool,
	}
	cases := [?]Case {
		// Past End: the old End is the new Start, the dragged handle is End at the pointer.
		{true, 12_000, 10_000, 12_000, false},
		// Just past it: End keeps the minimum length.
		{true, 10_100, 10_000, 10_250, false},
		{false, 3_000, 3_000, 5_000, true},
	}
	for c in cases {
		r := timeline.Range{5_000, 10_000, true, true}
		now_start := timeline.range_drag(&r, c.start, c.target)
		testing.expectf(
			t,
			r == {c.in_ms, c.out_ms, true, true} && now_start == c.now_start,
			"drag %v to %d: got %v start=%v, want [%d, %d] start=%v",
			c.start, c.target, r, now_start, c.in_ms, c.out_ms, c.now_start,
		)
	}
}

// Pulling End out of a lone Start (a held double click) sets it, at least MIN_CLIP_MS on.
@(test)
range_drag_pulls_end_from_start :: proc(t: ^testing.T) {
	r := timeline.Range{in_ms = 5_000, has_in = true}
	testing.expect(t, !timeline.range_drag(&r, false, 5_100), "the pulled End became Start")
	testing.expect_value(t, r, timeline.Range{5_000, 5_250, true, true})
}

// A bound set closer than MIN_CLIP_MS to the other clears the other (E5), so a set pair is never shorter.
@(test)
range_marks_keep_minimum_clip_length :: proc(t: ^testing.T) {
	r: timeline.Range
	timeline.range_mark_in(&r, 1_000)
	timeline.range_mark_out(&r, 6_000)
	testing.expect(t, timeline.range_valid(r), "Start then End made no range")
	testing.expect_value(t, timeline.range_duration_ms(r), i64(5_000))
	timeline.range_mark_in(&r, 5_900)
	testing.expect(t, r.has_in && !r.has_out, "a Start 100 ms before End kept End")
	timeline.range_mark_out(&r, 5_000)
	testing.expect(t, !r.has_in && r.has_out, "an End before Start kept Start")
	timeline.range_clear(&r)
	testing.expect(t, !r.has_in && !r.has_out && !timeline.range_valid(r), "clear left a bound")
	testing.expect_value(t, timeline.range_duration_ms(r), i64(0))
}

// Start on an empty range opens the automatic length, cut at the buffer's end, unless that is too short.
@(test)
range_mark_in_opens_automatic_end :: proc(t: ^testing.T) {
	r: timeline.Range
	timeline.range_mark_in(&r, 1_000, 30_000, 100_000)
	testing.expect_value(t, r, timeline.Range{1_000, 31_000, true, true})
	timeline.range_mark_in(&r, 2_000, 30_000, 100_000)
	testing.expect_value(t, r.out_ms, i64(31_000))
	r = {}
	timeline.range_mark_in(&r, 90_000, 30_000, 100_000)
	testing.expect_value(t, r, timeline.Range{90_000, 100_000, true, true})
	r = {}
	timeline.range_mark_in(&r, 99_900, 30_000, 100_000)
	testing.expect(t, r.has_in && !r.has_out, "an automatic end under MIN_CLIP_MS was set")
	r = {}
	timeline.range_mark_in(&r, 1_000)
	testing.expect(t, r.has_in && !r.has_out, "no automatic length still set an end")
}

// Moving keeps the length and never carries the range further outside [first, last].
@(test)
range_move_stays_in_the_buffer :: proc(t: ^testing.T) {
	from := timeline.Range{10_000, 15_000, true, true}
	r := from
	timeline.range_move(&r, from, 3_000, 0, 100_000)
	testing.expect_value(t, r, timeline.Range{13_000, 18_000, true, true})
	timeline.range_move(&r, from, -50_000, 0, 100_000)
	testing.expect_value(t, r, timeline.Range{0, 5_000, true, true})
	timeline.range_move(&r, from, 500_000, 0, 100_000)
	testing.expect_value(t, r, timeline.Range{95_000, 100_000, true, true})
	// Already past the start: it may stay but not move further out.
	from = {-2_000, 3_000, true, true}
	timeline.range_move(&r, from, -1_000, 0, 100_000)
	testing.expect_value(t, r, from)
}

@(test)
range_clear_if_touching_half_open :: proc(t: ^testing.T) {
	r := timeline.Range{10_000, 15_000, true, true}
	timeline.range_clear_if_touching(&r, 15_001, 20_000)
	testing.expect(t, timeline.range_valid(r), "a range outside the span was cleared")
	timeline.range_clear_if_touching(&r, 0, 10_000)
	testing.expect(t, timeline.range_valid(r), "the span's end is not in it")
	timeline.range_clear_if_touching(&r, 15_000, 20_000)
	testing.expect(t, !r.has_in && !r.has_out, "a bound on the span's start did not clear the range")
}

@(test)
track_span_of_items :: proc(t: ^testing.T) {
	track := sample_track()
	defer timeline.track_destroy(&track)
	first, last, ok := timeline.track_span(track)
	testing.expect(t, ok, "a built track has a span")
	testing.expect_value(t, first, i64(BASE_MS))
	testing.expect_value(t, last, i64(BASE_MS + 230_000))
}

@(test)
view_x_and_view_sec_are_inverse :: proc(t: ^testing.T) {
	total := 600.0
	width := f32(800)
	views := [?]timeline.View{{zoom = 1}, {zoom = 2.5, start_secs = 100}, {zoom = 20, start_secs = 570}}
	for v in views {
		visible := timeline.view_visible_secs(v, total)
		testing.expectf(t, math.abs(visible - total / v.zoom) < 1e-9, "visible %v at zoom %v", visible, v.zoom)
		testing.expect_value(t, timeline.view_x(v, total, width, v.start_secs), f32(0))
		right := timeline.view_x(v, total, width, v.start_secs + visible)
		testing.expectf(t, math.abs(right - width) < 1e-3, "right edge at %v", right)
		for x in ([?]f32{0, 1, 123.5, 400, 799}) {
			sec := timeline.view_sec(v, total, width, x)
			back := timeline.view_x(v, total, width, sec)
			testing.expectf(t, math.abs(back - x) < 1e-3, "x %v -> %v s -> x %v", x, sec, back)
		}
	}
}

@(test)
view_zoom_at_keeps_anchor_fixed :: proc(t: ^testing.T) {
	total := 600.0
	width := f32(800)
	for x in ([?]f32{0, 137, 400, 650, 800}) {
		v := timeline.View {
			zoom = 1,
		}
		anchor := timeline.view_sec(v, total, width, x)
		zoom := 1.0
		for zoom < timeline.MAX_ZOOM {
			zoom *= 1.4
			timeline.view_zoom_at(&v, total, width, x, zoom)
			drift := math.abs(timeline.view_sec(v, total, width, x) - anchor)
			testing.expectf(t, drift < 1e-6, "zoom in to %v at x %v drifted %v", v.zoom, x, drift)
		}
		testing.expect_value(t, v.zoom, timeline.MAX_ZOOM)
		for zoom > timeline.MIN_ZOOM {
			zoom /= 1.4
			timeline.view_zoom_at(&v, total, width, x, zoom)
			drift := math.abs(timeline.view_sec(v, total, width, x) - anchor)
			testing.expectf(t, drift < 1e-6, "zoom out to %v at x %v drifted %v", v.zoom, x, drift)
		}
		testing.expect_value(t, v.zoom, timeline.MIN_ZOOM)
		testing.expect_value(t, v.start_secs, 0.0)
	}
}

@(test)
view_zoom_at_clamps :: proc(t: ^testing.T) {
	total := 600.0
	width := f32(800)
	v := timeline.View {
		zoom = 1,
	}
	timeline.view_zoom_at(&v, total, width, 400, 50)
	testing.expect_value(t, v.zoom, 20.0)
	testing.expect_value(t, v.start_secs, 285.0)
	timeline.view_zoom_at(&v, total, width, 400, 0.1)
	testing.expect_value(t, v.zoom, 1.0)
	testing.expect_value(t, v.start_secs, 0.0)

	// Zooming out near the right end pulls the window back inside the track.
	v = {zoom = 20, start_secs = 570}
	timeline.view_zoom_at(&v, total, width, 0, 2)
	testing.expect_value(t, v.zoom, 2.0)
	testing.expect_value(t, v.start_secs, 300.0)
}

@(test)
view_pan_clamp_and_follow :: proc(t: ^testing.T) {
	total := 600.0
	v := timeline.View {
		zoom = 10,
	}
	timeline.view_pan(&v, total, 100)
	testing.expect_value(t, v.start_secs, 100.0)
	timeline.view_pan(&v, total, 10_000)
	testing.expect_value(t, v.start_secs, 540.0)
	timeline.view_pan(&v, total, -10_000)
	testing.expect_value(t, v.start_secs, 0.0)

	v = {zoom = 0, start_secs = -5}
	timeline.view_clamp(&v, total)
	testing.expect_value(t, v, timeline.View{zoom = 1, start_secs = 0})
	v = {zoom = 4, start_secs = 590}
	timeline.view_clamp(&v, total)
	testing.expect_value(t, v.start_secs, 450.0)
	// The track shrinking under the view (pruning) clamps the window too.
	timeline.view_clamp(&v, 100)
	testing.expect_value(t, v.start_secs, 75.0)

	v = {zoom = 10, start_secs = 0}
	timeline.view_follow(&v, total, 30)
	testing.expect_value(t, v.start_secs, 0.0)
	timeline.view_follow(&v, total, 61)
	testing.expectf(t, math.abs(v.start_secs - 55) < 1e-9, "paged to %v", v.start_secs)
	timeline.view_follow(&v, total, 20)
	testing.expectf(t, math.abs(v.start_secs - 14) < 1e-9, "paged back to %v", v.start_secs)
	timeline.view_follow(&v, total, 599)
	testing.expect_value(t, v.start_secs, 540.0)
}

@(test)
ticks_are_ordered_labelled_and_evenly_dense :: proc(t: ^testing.T) {
	width := f32(800)
	totals := [?]f64{60, 600, 7200}
	zooms := [?]f64{1, 1.4, 2, 3.3, 7.5, 13, 20}
	fractions := [?]f64{0, 0.37, 1}
	buf: [16]u8
	for total in totals {
		for zoom in zooms {
			for fraction in fractions {
				v := timeline.View {
					zoom = zoom,
				}
				visible := timeline.view_visible_secs(v, total)
				v.start_secs = (total - visible) * fraction
				list := timeline.ticks(v, total, width, context.temp_allocator)
				step := timeline.tick_step(zoom, total)

				target := max(6, math.round(8 * zoom))
				nominal_px := zoom * f64(width) / target
				step_px := step / visible * f64(width)
				testing.expectf(t, step_px >= nominal_px - 1e-6, "%v s @ %vx: step %v px", total, zoom, step_px)
				if total / target >= 1 {
					testing.expectf(
						t,
						step_px <= 2.5 * nominal_px + 1e-6,
						"%v s @ %vx: step %v px is too sparse",
						total,
						zoom,
						step_px,
					)
				}

				previous_sec := -1.0
				for tick, index in list {
					testing.expectf(
						t,
						tick.sec >= v.start_secs && tick.sec <= v.start_secs + visible && tick.sec < total,
						"tick %v outside the visible window",
						tick.sec,
					)
					testing.expectf(
						t,
						tick.label == timeline.format_duration(tick.sec, buf[:]),
						"tick %v labelled %q",
						tick.sec,
						tick.label,
					)
					remainder := math.mod(tick.sec, step)
					testing.expectf(t, remainder < 1e-9, "tick %v is not a multiple of %v", tick.sec, step)
					if index > 0 {
						testing.expectf(
							t,
							math.abs(tick.sec - previous_sec - step) < 1e-9,
							"ticks %v and %v skip a step",
							previous_sec,
							tick.sec,
						)
					}
					previous_sec = tick.sec
				}
				testing.expectf(t, len(list) >= 1, "%v s @ %vx from %v: no tick", total, zoom, v.start_secs)
			}
		}
	}
	free_all(context.temp_allocator)
}

@(test)
ticks_two_hour_labels :: proc(t: ^testing.T) {
	list := timeline.ticks({zoom = 1}, 7200, 800, context.temp_allocator)
	defer free_all(context.temp_allocator)

	labels := [?]string{"0:00", "15:00", "30:00", "45:00", "1:00:00", "1:15:00", "1:30:00", "1:45:00"}
	testing.expect_value(t, len(list), len(labels))
	for tick, i in list[:min(len(list), len(labels))] {
		testing.expect_value(t, tick.label, labels[i])
	}
}

@(test)
ticks_empty_inputs :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, len(timeline.ticks({zoom = 1}, 0, 800, context.temp_allocator)), 0)
	testing.expect_value(t, len(timeline.ticks({zoom = 1}, 60, 0, context.temp_allocator)), 0)
}

@(test)
format_duration_shapes :: proc(t: ^testing.T) {
	Case :: struct {
		secs: f64,
		text: string,
	}
	cases := [?]Case {
		{0, "0:00"},
		{0.99, "0:00"},
		{59.9, "0:59"},
		{61, "1:01"},
		{3599.5, "59:59"},
		{3600, "1:00:00"},
		{3725, "1:02:05"},
		{36_000, "10:00:00"},
		{-5, "0:00"},
		{math.inf_f64(1), "0:00"},
		{math.nan_f64(), "0:00"},
	}
	buf: [16]u8
	for c in cases {
		testing.expect_value(t, timeline.format_duration(c.secs, buf[:]), c.text)
	}
}

@(test)
format_clock_shapes :: proc(t: ^testing.T) {
	buf_a, buf_b: [16]u8
	// 12:34:56.789 UTC; every time zone offset is a whole number of minutes, so the seconds survive.
	ms := i64(BASE_MS + 34 * 60_000 + 56_789)
	text := timeline.format_clock(ms, buf_a[:])
	testing.expect_value(t, len(text), 8)
	testing.expect_value(t, text[2], ':')
	testing.expect_value(t, text[5], ':')
	testing.expect_value(t, text[6:], "56")
	for c, index in text {
		if index != 2 && index != 5 {
			testing.expectf(t, c >= '0' && c <= '9', "%q is not HH:MM:SS", text)
		}
	}
	hours := int(text[0] - '0') * 10 + int(text[1] - '0')
	testing.expectf(t, hours < 24, "%q has an invalid hour", text)

	testing.expect_value(t, timeline.format_clock(ms + 1_000, buf_b[:])[6:], "57")
	// One day later (no daylight-saving switch in early July) is the same wall-clock time.
	testing.expect_value(t, timeline.format_clock(ms + 86_400_000, buf_b[:]), text)

	small: [4]u8
	testing.expect(t, len(timeline.format_clock(ms, small[:])) <= 4, "a short buffer never overflows")
}
