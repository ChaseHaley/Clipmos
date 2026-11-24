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
	_, ok := timeline.abs_to_pos(track, BASE_MS)
	testing.expect(t, !ok, "an empty track maps no time")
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
			sec, ok := timeline.abs_to_pos(track, ms)
			testing.expectf(t, ok, "%d ms should map", ms)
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
		back, ok := timeline.abs_to_pos(track, ms)
		testing.expectf(t, ok, "position %v -> %d ms should map back", sec, ms)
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
	_, ok := timeline.abs_to_pos(track, gap_ms)
	testing.expect(t, !ok, "a time in a gap has no exact position")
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
handles_keep_minimum_clip_length :: proc(t: ^testing.T) {
	testing.expect_value(t, timeline.clamp_in_handle(9_900, 10_000, true), i64(9_750))
	testing.expect_value(t, timeline.clamp_in_handle(5_000, 10_000, true), i64(5_000))
	testing.expect_value(t, timeline.clamp_in_handle(20_000, 0, false), i64(20_000))
	testing.expect_value(t, timeline.clamp_out_handle(10_100, 10_000, true), i64(10_250))
	testing.expect_value(t, timeline.clamp_out_handle(15_000, 10_000, true), i64(15_000))
	testing.expect_value(t, timeline.clamp_out_handle(1_000, 0, false), i64(1_000))
}

// Dragging a handle past the other bound swaps them: Start dragged beyond End becomes End, and the other way.
@(test)
handles_trade_places_when_crossed :: proc(t: ^testing.T) {
	Case :: struct {
		start:            bool,
		target:           i64,
		in_ms, out_ms:    i64,
		now_start:        bool,
	}
	cases := [?]Case {
		// Up to the End bound Start stays Start, MIN_CLIP_MS short of it.
		{true, 9_900, 9_750, 10_000, true},
		// Past it: the old End is the new Start, the dragged handle is End at the pointer.
		{true, 12_000, 10_000, 12_000, false},
		// Just past it: End keeps the minimum length.
		{true, 10_100, 10_000, 10_250, false},
		{false, 3_000, 3_000, 5_000, true},
		{false, 5_100, 5_000, 5_250, false},
	}
	for c in cases {
		new_in, new_out, now_start := timeline.drag_handle(c.start, c.target, 5_000, 10_000)
		testing.expectf(
			t,
			new_in == c.in_ms && new_out == c.out_ms && now_start == c.now_start,
			"drag %v to %d: got [%d, %d] start=%v, want [%d, %d] start=%v",
			c.start, c.target, new_in, new_out, now_start, c.in_ms, c.out_ms, c.now_start,
		)
	}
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

				majors := 0
				previous_sec := -1.0
				previous_major := -1.0
				for tick, index in list {
					testing.expectf(t, tick.sec > previous_sec, "tick %d not increasing", index)
					testing.expectf(
						t,
						tick.sec >= v.start_secs && tick.sec <= v.start_secs + visible && tick.sec < total,
						"tick %v outside the visible window",
						tick.sec,
					)
					if index > 0 {
						gap_px := (tick.sec - previous_sec) / visible * f64(width)
						testing.expectf(t, gap_px >= timeline.MIN_MINOR_PX - 1e-6, "ticks %v px apart", gap_px)
					}
					if tick.major {
						majors += 1
						testing.expectf(
							t,
							tick.label == timeline.format_duration(tick.sec, buf[:]),
							"major %v labelled %q",
							tick.sec,
							tick.label,
						)
						remainder := math.mod(tick.sec, step)
						testing.expectf(t, remainder < 1e-9, "major %v is not a multiple of %v", tick.sec, step)
						if previous_major >= 0 {
							testing.expectf(
								t,
								math.abs(tick.sec - previous_major - step) < 1e-9,
								"majors %v and %v skip a step",
								previous_major,
								tick.sec,
							)
						}
						previous_major = tick.sec
					} else {
						testing.expectf(t, tick.label == "", "minor %v has a label", tick.sec)
					}
					previous_sec = tick.sec
				}
				testing.expectf(t, majors >= 1, "%v s @ %vx from %v: no major tick", total, zoom, v.start_secs)
			}
		}
	}
}

@(test)
ticks_two_hour_labels :: proc(t: ^testing.T) {
	list := timeline.ticks({zoom = 1}, 7200, 800)
	defer timeline.ticks_destroy(&list)

	labels := [?]string{"0:00", "15:00", "30:00", "45:00", "1:00:00", "1:15:00", "1:30:00", "1:45:00"}
	majors := 0
	for tick in list {
		if !tick.major {
			continue
		}
		if majors < len(labels) {
			testing.expect_value(t, tick.label, labels[majors])
		}
		majors += 1
	}
	testing.expect_value(t, majors, len(labels))
}

@(test)
ticks_empty_inputs :: proc(t: ^testing.T) {
	list := timeline.ticks({zoom = 1}, 0, 800)
	testing.expect_value(t, len(list), 0)
	timeline.ticks_destroy(&list)
	list = timeline.ticks({zoom = 1}, 60, 0)
	testing.expect_value(t, len(list), 0)
	timeline.ticks_destroy(&list)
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
