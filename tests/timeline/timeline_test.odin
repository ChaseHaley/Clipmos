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

// buffer_scale is the Buffer timeline's scale over a track `total` seconds long: zoom 1 to 20, no tail.
@(private = "file")
buffer_scale :: proc(total: f64) -> timeline.Scale {
	return {unit_secs = total, min_zoom = 1, max_zoom = 20, content_secs = total}
}

// editor_scale is the Editor's scale on lanes `width` pixels wide over `content` seconds: zoom in pixels per
// second, from fitting the content up to 800, with a quarter of the window as tail.
@(private = "file")
editor_scale :: proc(width: f32, content: f64) -> timeline.Scale {
	return {
		unit_secs = f64(width),
		min_zoom = f64(width) / (content * 1.02),
		max_zoom = 800,
		content_secs = content,
		tail = 0.25,
	}
}

@(test)
view_x_and_view_sec_are_inverse :: proc(t: ^testing.T) {
	width := f32(800)
	Case :: struct {
		scale: timeline.Scale,
		view:  timeline.View,
		span:  f64,
	}
	cases := [?]Case {
		{buffer_scale(600), {zoom = 1}, 600},
		{buffer_scale(600), {zoom = 2.5, start_secs = 100}, 240},
		{buffer_scale(600), {zoom = 20, start_secs = 570}, 30},
		{editor_scale(width, 100), {zoom = 40, start_secs = 12}, 20},
	}
	for c in cases {
		v, s := c.view, c.scale
		span := timeline.view_span(v, s)
		testing.expectf(t, math.abs(span - c.span) < 1e-9, "span %v, want %v", span, c.span)
		testing.expect_value(t, timeline.view_x(v, s, width, v.start_secs), f32(0))
		right := timeline.view_x(v, s, width, v.start_secs + span)
		testing.expectf(t, math.abs(right - width) < 1e-3, "right edge at %v", right)
		px := timeline.view_px_per_sec(v, s, width)
		testing.expectf(t, math.abs(px - f64(width) / span) < 1e-9, "%v px per second", px)
		for x in ([?]f32{0, 1, 123.5, 400, 799}) {
			sec := timeline.view_sec(v, s, width, x)
			back := timeline.view_x(v, s, width, sec)
			testing.expectf(t, math.abs(back - x) < 1e-3, "x %v -> %v s -> x %v", x, sec, back)
		}
	}
}

@(test)
view_zoom_keeps_anchor_fixed :: proc(t: ^testing.T) {
	s := buffer_scale(600)
	width := f32(800)
	for x in ([?]f32{0, 137, 400, 650, 800}) {
		v := timeline.View {
			fit = true,
		}
		timeline.view_clamp(&v, s)
		anchor := timeline.view_sec(v, s, width, x)
		for timeline.view_can_zoom(v, s, true) {
			timeline.view_zoom(&v, s, timeline.BUTTON_ZOOM, anchor)
			drift := math.abs(timeline.view_sec(v, s, width, x) - anchor)
			testing.expectf(t, drift < 1e-6, "zoom in to %v at x %v drifted %v", v.zoom, x, drift)
		}
		testing.expect_value(t, v.zoom, 20.0)
		testing.expect(t, !v.fit, "a zoomed-in view does not fit")
		for timeline.view_can_zoom(v, s, false) {
			timeline.view_zoom(&v, s, 1 / timeline.BUTTON_ZOOM, anchor)
			drift := math.abs(timeline.view_sec(v, s, width, x) - anchor)
			testing.expectf(t, drift < 1e-6, "zoom out to %v at x %v drifted %v", v.zoom, x, drift)
		}
		testing.expect_value(t, v.zoom, 1.0)
		testing.expect_value(t, v.start_secs, 0.0)
		testing.expect(t, v.fit, "zooming all the way out fits the view")
	}
}

@(test)
view_zoom_clamps_and_uses_the_centre_for_an_anchor_off_screen :: proc(t: ^testing.T) {
	s := buffer_scale(600)
	v := timeline.View {
		zoom = 1,
	}
	timeline.view_zoom(&v, s, 50, 300)
	testing.expect_value(t, v.zoom, 20.0)
	testing.expect_value(t, v.start_secs, 285.0)
	timeline.view_zoom(&v, s, 0.001, 300)
	testing.expect_value(t, v.zoom, 1.0)
	testing.expect_value(t, v.start_secs, 0.0)

	// Zooming out near the right end pulls the window back inside the track.
	v = {zoom = 20, start_secs = 570}
	timeline.view_zoom(&v, s, 0.1, 570)
	testing.expect_value(t, v.zoom, 2.0)
	testing.expect_value(t, v.start_secs, 300.0)

	// The window shows 0..300; an anchor at 500 is off screen, so the zoom keeps the centre, 150.
	v = {zoom = 2}
	timeline.view_zoom(&v, s, 2, 500)
	testing.expect_value(t, v.zoom, 4.0)
	testing.expect_value(t, v.start_secs, 75.0)
	v = {zoom = 2}
	timeline.view_zoom(&v, s, 2, math.nan_f64())
	testing.expect_value(t, v.start_secs, 75.0)
}

@(test)
view_pan_clamp_and_tail :: proc(t: ^testing.T) {
	s := buffer_scale(600)
	v := timeline.View {
		zoom = 10,
	}
	timeline.view_pan(&v, s, 100)
	testing.expect_value(t, v.start_secs, 100.0)
	testing.expect(t, v.detached, "a pan is the user's own move")
	timeline.view_pan(&v, s, 10_000)
	testing.expect_value(t, v.start_secs, 540.0)
	timeline.view_pan(&v, s, -10_000)
	testing.expect_value(t, v.start_secs, 0.0)

	v = {zoom = 0, start_secs = -5}
	timeline.view_clamp(&v, s)
	testing.expect_value(t, v, timeline.View{zoom = 1, start_secs = 0, fit = true})
	v = {zoom = 4, start_secs = 590}
	timeline.view_clamp(&v, s)
	testing.expect_value(t, v.start_secs, 450.0)
	// The track shrinking under the view (pruning) clamps the window too.
	timeline.view_clamp(&v, buffer_scale(100))
	testing.expect_value(t, v.start_secs, 75.0)

	// The Editor's 100 s at 16 px/s on 800 px: a 50 s window may scroll a quarter of itself past the end.
	e := editor_scale(800, 100)
	v = {zoom = 16}
	timeline.view_pan(&v, e, 10_000)
	testing.expect_value(t, v.start_secs, 62.5)
	testing.expect_value(t, timeline.view_extent(v, e), 112.5)
}

@(test)
view_fit_follows_the_scale_unless_held :: proc(t: ^testing.T) {
	v := timeline.View {
		fit = true,
	}
	timeline.view_clamp(&v, editor_scale(816, 100))
	testing.expect_value(t, v.zoom, 8.0)
	testing.expect_value(t, v.start_secs, 0.0)
	// The content grows: a fitting view takes the new least zoom, unless a drag holds it.
	timeline.view_clamp(&v, editor_scale(816, 200), hold_zoom = true)
	testing.expect_value(t, v.zoom, 8.0)
	timeline.view_clamp(&v, editor_scale(816, 200))
	testing.expect_value(t, v.zoom, 4.0)
	zoomable := timeline.view_can_zoom(v, editor_scale(816, 200), false)
	testing.expect(t, !zoomable, "a fitting view cannot zoom out")

	// Zoomed in, the view keeps its pixels per second as the content changes.
	timeline.view_zoom(&v, editor_scale(816, 200), 2, 0)
	testing.expect(t, !v.fit, "zoomed in")
	timeline.view_clamp(&v, editor_scale(816, 300))
	testing.expect_value(t, v.zoom, 8.0)

	// An empty montage fits at the closest zoom.
	v = {fit = true}
	timeline.view_clamp(&v, editor_scale(816, 0.1))
	testing.expect_value(t, v.zoom, 800.0)
}

@(test)
view_follow_pages_until_the_user_moves :: proc(t: ^testing.T) {
	s := buffer_scale(600)
	v := timeline.View {
		zoom = 10,
	}
	timeline.view_follow(&v, s, 30, true)
	testing.expect_value(t, v.start_secs, 0.0)
	timeline.view_follow(&v, s, 61, false)
	testing.expect_value(t, v.start_secs, 0.0)
	timeline.view_follow(&v, s, 61, true)
	testing.expectf(t, math.abs(v.start_secs - 55) < 1e-9, "paged to %v", v.start_secs)
	timeline.view_follow(&v, s, 20, true)
	testing.expectf(t, math.abs(v.start_secs - 14) < 1e-9, "paged back to %v", v.start_secs)
	timeline.view_follow(&v, s, 599, true)
	testing.expect_value(t, v.start_secs, 540.0)

	// Moved by hand, the window stays put until the playhead comes back into it.
	timeline.view_pan(&v, s, -300)
	timeline.view_follow(&v, s, 599, true)
	testing.expect_value(t, v.start_secs, 240.0)
	testing.expect(t, v.detached, "still detached")
	timeline.view_follow(&v, s, 250, true)
	testing.expect(t, !v.detached, "the playhead in the window attaches the view again")
	timeline.view_follow(&v, s, 400, true)
	testing.expectf(t, math.abs(v.start_secs - 394) < 1e-9, "paged to %v", v.start_secs)
}

@(test)
view_thumb_tracks_the_window :: proc(t: ^testing.T) {
	s := buffer_scale(600)
	v := timeline.View {
		zoom = 1,
	}
	timeline.view_clamp(&v, s)
	_, _, scrollable := timeline.view_thumb(v, s, 400, 16)
	testing.expect(t, !scrollable, "a fitting view has no thumb")

	v = {zoom = 4, start_secs = 225}
	offset, size, ok := timeline.view_thumb(v, s, 400, 16)
	testing.expect(t, ok, "a zoomed view has a thumb")
	testing.expect_value(t, size, f32(100))
	testing.expect_value(t, offset, f32(150))
	timeline.view_scroll_to(&v, s, 400, size, 300)
	testing.expect_value(t, v.start_secs, 450.0)
	testing.expect(t, v.detached, "dragging the thumb is the user's own move")
	timeline.view_scroll_to(&v, s, 400, size, -50)
	testing.expect_value(t, v.start_secs, 0.0)

	// A thumb never gets thinner than its least size.
	v = {zoom = 20}
	_, size, _ = timeline.view_thumb(v, s, 200, 16)
	testing.expect_value(t, size, f32(16))
}

// BUFFER_SPACING is the Buffer ruler's: a label at most every eighth of the viewport, whole seconds.
@(private = "file")
BUFFER_SPACING :: timeline.Tick_Spacing {
	label_gap = 100,
	min_step  = 1,
}

@(test)
ticks_are_ordered_labelled_and_evenly_dense :: proc(t: ^testing.T) {
	width := f32(800)
	totals := [?]f64{60, 600, 7200}
	zooms := [?]f64{1, 1.4, 2, 3.3, 7.5, 13, 20}
	fractions := [?]f64{0, 0.37, 1}
	buf: [16]u8
	for total in totals {
		s := buffer_scale(total)
		for zoom in zooms {
			for fraction in fractions {
				v := timeline.View {
					zoom = zoom,
				}
				span := timeline.view_span(v, s)
				v.start_secs = (total - span) * fraction
				list := timeline.ticks(v, s, width, BUFFER_SPACING, context.temp_allocator)
				step := timeline.tick_step(span, width, BUFFER_SPACING)
				step_px := step / span * f64(width)
				testing.expectf(t, step >= 1, "%v s @ %vx: step %v under a second", total, zoom, step)
				testing.expectf(t, step_px >= 100 - 1e-6, "%v s @ %vx: step %v px", total, zoom, step_px)
				if step > 1 {
					sparse := step_px > 250 + 1e-6
					testing.expectf(t, !sparse, "%v s @ %vx: step %v px is too sparse", total, zoom, step_px)
				}

				previous_sec := -1.0
				for tick, index in list {
					testing.expectf(
						t,
						tick.sec >= v.start_secs && tick.sec <= v.start_secs + span && tick.sec < total,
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
	list := timeline.ticks({zoom = 1}, buffer_scale(7200), 800, BUFFER_SPACING, context.temp_allocator)
	defer free_all(context.temp_allocator)

	labels := [?]string{"0:00", "15:00", "30:00", "45:00", "1:00:00", "1:15:00", "1:30:00", "1:45:00"}
	testing.expect_value(t, len(list), len(labels))
	for tick, i in list[:min(len(list), len(labels))] {
		testing.expect_value(t, tick.label, labels[i])
	}
}

@(test)
ticks_minor_and_tenths_when_close :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// One second across 800 px: labels every 0.1 s (80 px) and minor ticks a fifth of that (16 px) apart.
	spacing := timeline.Tick_Spacing {
		label_gap = 72,
		minor_gap = 10,
	}
	v := timeline.View {
		zoom       = 800,
		start_secs = 2,
	}
	list := timeline.ticks(v, editor_scale(800, 10), 800, spacing, context.temp_allocator)
	testing.expectf(t, len(list) == 50 || len(list) == 51, "%d ticks", len(list))
	labelled := 0
	for tick in list {
		if tick.label != "" {labelled += 1}
	}
	testing.expectf(t, labelled >= 10, "%d labelled ticks", labelled)
	testing.expect_value(t, list[0].label, "0:02.0")
	testing.expect_value(t, list[1].label, "")
	testing.expect_value(t, list[5].label, "0:02.1")
	testing.expect_value(t, list[15].label, "0:02.3")

	// Minor ticks that would crowd closer than the gap come at half steps: 5 s labels 40 px apart.
	spacing.label_gap = 40
	v = {zoom = 8}
	list = timeline.ticks(v, editor_scale(800, 200), 800, spacing, context.temp_allocator)
	testing.expect_value(t, timeline.tick_step(100, 800, spacing), 5.0)
	testing.expect_value(t, list[1].sec, 2.5)
	testing.expect_value(t, list[1].label, "")
	testing.expect_value(t, list[2].label, "0:05")
}

@(test)
ticks_empty_inputs :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	empty := timeline.ticks({zoom = 1}, buffer_scale(0), 800, BUFFER_SPACING, context.temp_allocator)
	testing.expect_value(t, len(empty), 0)
	empty = timeline.ticks({zoom = 1}, buffer_scale(60), 0, BUFFER_SPACING, context.temp_allocator)
	testing.expect_value(t, len(empty), 0)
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
	tenths := [?]Case {
		{0.1 * 3, "0:00.3"},
		{1.96, "0:01.9"},
		{61.25, "1:01.2"},
		{3600.5, "1:00:00.5"},
		{-1, "0:00.0"},
	}
	for c in tenths {
		testing.expect_value(t, timeline.format_duration(c.secs, buf[:], tenths = true), c.text)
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
