package timeline

import "core:math"

// MIN_ZOOM and MAX_ZOOM bound the timeline zoom factor (spec-buffer-ui 4.1).
MIN_ZOOM :: 1.0
MAX_ZOOM :: 20.0

// FOLLOW_LEAD is the fraction of the visible window left before the playhead when `view_follow` pages the
// view, so the playhead re-enters near the left edge with most of the window ahead of it.
FOLLOW_LEAD :: 0.1

// View is the visible window of the timeline: `zoom` is how many viewport widths the whole track spans and
// `start_secs` is the timeline position at the viewport's left edge. The zero value is not valid; use
// `View{zoom = 1}` (or call `view_clamp`).
View :: struct {
	zoom:       f64,
	start_secs: f64,
}

// view_visible_secs is how many timeline seconds the viewport shows at the view's zoom (0 for an empty
// track). The zoom is read through the same clamp `view_clamp` applies.
view_visible_secs :: proc(v: View, total_secs: f64) -> f64 {
	if !(total_secs > 0) {
		return 0
	}
	return total_secs / clamp_zoom(v.zoom)
}

// view_x maps timeline position `sec` to a viewport x in pixels (0 = left edge, `width` = right edge).
// Positions outside the visible window map outside `[0, width]`.
view_x :: proc(v: View, total_secs: f64, width: f32, sec: f64) -> f32 {
	visible := view_visible_secs(v, total_secs)
	if visible <= 0 {
		return 0
	}
	return f32((sec - v.start_secs) / visible * f64(width))
}

// view_sec maps a viewport x in pixels to a timeline position; it is the inverse of `view_x`. The result is
// not clamped to the track.
view_sec :: proc(v: View, total_secs: f64, width: f32, x: f32) -> f64 {
	if width <= 0 {
		return v.start_secs
	}
	return v.start_secs + f64(x) / f64(width) * view_visible_secs(v, total_secs)
}

// view_zoom_at sets the zoom to `zoom` (clamped to MIN_ZOOM..MAX_ZOOM) while keeping the timeline position
// under viewport x `x` fixed (spec-buffer-ui E37; buttons pass the viewport centre), then clamps the window
// to the track.
view_zoom_at :: proc(v: ^View, total_secs: f64, width: f32, x: f32, zoom: f64) {
	anchor := view_sec(v^, total_secs, width, x)
	v.zoom = clamp_zoom(zoom)
	if width > 0 {
		v.start_secs = anchor - f64(x) / f64(width) * view_visible_secs(v^, total_secs)
	}
	view_clamp(v, total_secs)
}

// view_pan scrolls the window by `delta_secs` (positive = later) and clamps it to the track.
view_pan :: proc(v: ^View, total_secs: f64, delta_secs: f64) {
	if !math.is_nan(delta_secs) {
		v.start_secs += delta_secs
	}
	view_clamp(v, total_secs)
}

// view_clamp brings the zoom into MIN_ZOOM..MAX_ZOOM and the window inside the track:
// `0 <= start_secs <= total_secs - visible`. Call it whenever the track length changes.
view_clamp :: proc(v: ^View, total_secs: f64) {
	v.zoom = clamp_zoom(v.zoom)
	max_start := max(0, total_secs - view_visible_secs(v^, total_secs))
	if math.is_nan(v.start_secs) {
		v.start_secs = 0
	}
	v.start_secs = clamp(v.start_secs, 0, max_start)
}

// view_contains reports whether timeline position `sec` is inside the visible window, edges included.
view_contains :: proc(v: View, total_secs: f64, sec: f64) -> bool {
	return sec >= v.start_secs && sec <= v.start_secs + view_visible_secs(v, total_secs)
}

// view_follow keeps the playhead at timeline position `sec` visible while playing: when it leaves the
// window on either side, the window pages so the playhead sits FOLLOW_LEAD of the window from the left edge.
view_follow :: proc(v: ^View, total_secs: f64, sec: f64) {
	visible := view_visible_secs(v^, total_secs)
	if visible <= 0 || math.is_nan(sec) {
		view_clamp(v, total_secs)
		return
	}
	if !view_contains(v^, total_secs, sec) {
		v.start_secs = sec - visible * FOLLOW_LEAD
	}
	view_clamp(v, total_secs)
}

// clamp_zoom limits a zoom factor to MIN_ZOOM..MAX_ZOOM; NaN becomes MIN_ZOOM.
@(private)
clamp_zoom :: proc(zoom: f64) -> f64 {
	if math.is_nan(zoom) {
		return MIN_ZOOM
	}
	return clamp(zoom, MIN_ZOOM, MAX_ZOOM)
}
