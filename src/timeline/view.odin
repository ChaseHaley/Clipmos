package timeline

import "core:math"

// FOLLOW_LEAD is the fraction of the visible window left before the playhead when `view_follow` pages the
// view, so the playhead re-enters near the left edge with most of the window ahead of it.
FOLLOW_LEAD :: 0.1

// WHEEL_ZOOM is the zoom factor per wheel notch; BUTTON_ZOOM the factor of the zoom buttons and keys
// (spec-buffer-ui 4.1, 4.2).
WHEEL_ZOOM :: 1.3
BUTTON_ZOOM :: 1.4

// Scale is what a View is laid over. At zoom `z` the window shows `unit_secs / z` seconds, and the zoom
// stays within `min_zoom..max_zoom` (the least wins when they cross). The window may scroll over the
// content and a tail after it, `tail` times the window's span. At the least zoom the view fits: it shows
// the timeline from 0.
Scale :: struct {
	unit_secs:          f64,
	min_zoom, max_zoom: f64,
	content_secs:       f64,
	tail:               f64,
}

// View is a window onto a timeline: its zoom (see Scale) and the timeline position at its left edge.
View :: struct {
	zoom:       f64,
	start_secs: f64,
	// The view keeps to the least zoom from the start as the scale changes, until it zooms in.
	fit:        bool,
	// The user moved the window, so the playback follow leaves it alone until the playhead is back in it.
	detached:   bool,
}

// view_span is how many timeline seconds the window shows (0 for an empty scale), at the zoom `view_clamp`
// would keep.
view_span :: proc(v: View, s: Scale) -> f64 {
	if !(s.unit_secs > 0) {
		return 0
	}
	return s.unit_secs / clamp_zoom(v.zoom, s)
}

// view_extent is how far the window may scroll: the content and its tail.
view_extent :: proc(v: View, s: Scale) -> f64 {
	return s.content_secs + view_span(v, s) * s.tail
}

// view_x maps timeline position `sec` to an x in pixels on a window `width` wide (0 = left edge). Positions
// outside the window map outside `[0, width]`.
view_x :: proc(v: View, s: Scale, width: f32, sec: f64) -> f32 {
	span := view_span(v, s)
	if span <= 0 {
		return 0
	}
	return f32((sec - v.start_secs) / span * f64(width))
}

// view_sec maps an x in pixels on a window `width` wide to a timeline position; the inverse of `view_x`,
// not clamped to the timeline.
view_sec :: proc(v: View, s: Scale, width: f32, x: f32) -> f64 {
	if width <= 0 {
		return v.start_secs
	}
	return v.start_secs + f64(x) / f64(width) * view_span(v, s)
}

// view_px_per_sec is how many pixels one timeline second takes on a window `width` wide (0 for an empty
// scale).
view_px_per_sec :: proc(v: View, s: Scale, width: f32) -> f64 {
	span := view_span(v, s)
	if span <= 0 {
		return 0
	}
	return f64(width) / span
}

// view_contains reports whether timeline position `sec` is inside the window, edges included.
view_contains :: proc(v: View, s: Scale, sec: f64) -> bool {
	return sec >= v.start_secs && sec <= v.start_secs + view_span(v, s)
}

// view_can_zoom reports whether zooming in (`closer`) or out would change the view.
view_can_zoom :: proc(v: View, s: Scale, closer: bool) -> bool {
	zoom := clamp_zoom(v.zoom, s)
	return zoom < s.max_zoom if closer else !v.fit && zoom > min(s.min_zoom, s.max_zoom)
}

// view_clamp brings the view inside its scale: a fitting view (or one zoomed out past the least zoom) takes
// the least zoom, unless `hold_zoom`, which keeps a zoom inside the limits as it is; the window stays within
// `0..view_extent`, and a fitting view starts at 0. Call it whenever the scale changes.
view_clamp :: proc(v: ^View, s: Scale, hold_zoom := false) {
	lo := min(s.min_zoom, s.max_zoom)
	if !hold_zoom && (v.fit || !(v.zoom > lo)) {
		v.zoom, v.fit = lo, true
	}
	v.zoom = clamp_zoom(v.zoom, s)
	span := view_span(v^, s)
	if math.is_nan(v.start_secs) {
		v.start_secs = 0
	}
	v.start_secs = clamp(v.start_secs, 0, max(0, view_extent(v^, s) - span))
	if v.fit {
		v.start_secs = 0
	}
}

// view_zoom multiplies the zoom by `factor`, rounded to two decimals and kept inside the limits, keeping
// timeline position `anchor` under the same x (E37); an anchor outside the window, or NaN, zooms about the
// window's centre. Zooming out to the least zoom fits the view.
view_zoom :: proc(v: ^View, s: Scale, factor: f64, anchor: f64) {
	view_clamp(v, s, hold_zoom = true)
	lo := min(s.min_zoom, s.max_zoom)
	next := clamp(math.round(v.zoom * factor * 100) / 100, lo, s.max_zoom)
	if next == v.zoom {
		return
	}
	// Where the anchor sits across the window; an anchor on an edge stays there however the window's start
	// rounded on the way.
	at := anchor
	share := (at - v.start_secs) / view_span(v^, s)
	if !(share >= -ANCHOR_SLACK && share <= 1 + ANCHOR_SLACK) {
		at, share = v.start_secs + view_span(v^, s) / 2, 0.5
	}
	v.zoom = next
	v.fit = next <= lo * 1.0001
	v.start_secs = at - share * view_span(v^, s)
	view_clamp(v, s, hold_zoom = true)
}

@(private = "file")
ANCHOR_SLACK :: 0.000_000_001

// view_pan scrolls the window by `delta_secs` (positive = later) as the user's own move: the view stops
// fitting and the follow leaves it alone.
view_pan :: proc(v: ^View, s: Scale, delta_secs: f64) {
	if !math.is_nan(delta_secs) {
		v.start_secs += delta_secs
	}
	v.fit, v.detached = false, true
	view_clamp(v, s, hold_zoom = true)
}

// view_follow keeps the playhead at timeline position `sec` in view: a detached view attaches again once the
// playhead is inside it, and while `playing` an attached view whose playhead left it pages so the playhead
// sits FOLLOW_LEAD of the window from the left edge.
view_follow :: proc(v: ^View, s: Scale, sec: f64, playing: bool) {
	inside := view_contains(v^, s, sec)
	if v.detached && inside {
		v.detached = false
	}
	if playing && !v.detached && !inside && !math.is_nan(sec) {
		v.start_secs = sec - view_span(v^, s) * FOLLOW_LEAD
	}
	view_clamp(v, s, hold_zoom = true)
}

// view_thumb places a scrollbar thumb on a bar `length` pixels long: its offset from the bar's start and its
// size, at least `min_size`. `ok` is false when there is nothing to scroll.
view_thumb :: proc(v: View, s: Scale, length, min_size: f32) -> (offset, size: f32, ok: bool) {
	span, extent := view_span(v, s), view_extent(v, s)
	if v.fit || !(extent > 0) || span >= extent {
		return 0, 0, false
	}
	size = max(length * f32(span / extent), min_size)
	offset = (length - size) * f32(v.start_secs / (extent - span))
	return offset, size, true
}

// view_scroll_to scrolls the window so a thumb `size` pixels long sits `offset` pixels into a bar `length`
// long, as the user's own move.
view_scroll_to :: proc(v: ^View, s: Scale, length, size, offset: f32) {
	room := length - size
	if room <= 0 {
		return
	}
	frac := clamp(offset / room, 0, 1)
	v.start_secs = f64(frac) * (view_extent(v^, s) - view_span(v^, s))
	v.detached = true
	view_clamp(v, s, hold_zoom = true)
}

// clamp_zoom limits a zoom to the scale's limits; NaN becomes the least.
@(private)
clamp_zoom :: proc(zoom: f64, s: Scale) -> f64 {
	lo := min(s.min_zoom, s.max_zoom)
	if math.is_nan(zoom) {
		return lo
	}
	return clamp(zoom, lo, s.max_zoom)
}
