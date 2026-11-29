package timeline

import "core:math"
import "core:strings"

// TICK_STEPS are the candidate major tick intervals in seconds. The first eleven are the prototype's
// (spec-buffer-ui 4.3); the longer ones keep the ruler readable on multi-hour buffers, where the prototype
// fell back to 900 s and crowded the labels.
TICK_STEPS :: [?]f64 {
	1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200, 86400,
}

// TICKS_PER_VIEWPORT is the prototype's tick budget per viewport width at zoom 1 (`round(8 * zoom)` over
// the whole track), and MIN_TICKS its floor (spec-buffer-ui 4.3).
TICKS_PER_VIEWPORT :: 8
MIN_TICKS :: 6

// Tick is one labelled ruler mark at timeline position `sec`; the label is a `formatDuration`-style text of
// the buffer-relative media time (spec-buffer-ui E24).
Tick :: struct {
	sec:   f64,
	label: string,
}

// tick_step is the major tick interval for a track of `total_secs` at `zoom`: the first TICK_STEPS entry not
// below `total_secs / max(MIN_TICKS, round(TICKS_PER_VIEWPORT * zoom))`, else the largest entry.
tick_step :: proc(zoom: f64, total_secs: f64) -> f64 {
	target := max(MIN_TICKS, math.round(TICKS_PER_VIEWPORT * clamp_zoom(zoom)))
	raw := total_secs / target
	for step in TICK_STEPS {
		if step >= raw {
			return step
		}
	}
	return TICK_STEPS[len(TICK_STEPS) - 1]
}

// ticks returns the ruler ticks inside the visible window, in increasing `sec` order, at
// `t = 0, step, 2 * step, ... < total_secs`. Only the visible range is generated because a 20x track can be
// very wide. The array and every label are allocated with `allocator`, a frame allocator in the app.
ticks :: proc(v: View, total_secs: f64, width: f32, allocator := context.allocator) -> [dynamic]Tick {
	result := make([dynamic]Tick, allocator)
	visible := view_visible_secs(v, total_secs)
	if visible <= 0 || !(width > 0) {
		return result
	}
	step := tick_step(v.zoom, total_secs)
	window_end := v.start_secs + visible
	first := max(0, int(math.floor(v.start_secs / step)))
	buf: [16]u8
	for k := first; f64(k) * step < total_secs && f64(k) * step <= window_end; k += 1 {
		sec := f64(k) * step
		if sec < v.start_secs {
			continue
		}
		append(&result, Tick{sec = sec, label = strings.clone(format_duration(sec, buf[:]), allocator)})
	}
	return result
}
