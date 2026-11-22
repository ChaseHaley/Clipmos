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

// MIN_MINOR_PX is the narrowest spacing at which unlabelled half-step minor ticks are emitted between the
// majors.
MIN_MINOR_PX :: 12

// Tick is one ruler mark at timeline position `sec`. Major ticks carry a `formatDuration`-style label of the
// buffer-relative media time (spec-buffer-ui E24); minor ticks have an empty label.
Tick :: struct {
	sec:   f64,
	major: bool,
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
// `t = 0, step, 2 * step, ... < total_secs` (plus half-step minors when they are at least MIN_MINOR_PX
// apart). Only the visible range is generated because a 20x track can be very wide. The array and every
// label are allocated with `allocator` (a frame allocator is the usual choice); otherwise release them with
// `ticks_destroy`.
ticks :: proc(v: View, total_secs: f64, width: f32, allocator := context.allocator) -> [dynamic]Tick {
	result := make([dynamic]Tick, allocator)
	visible := view_visible_secs(v, total_secs)
	if visible <= 0 || !(width > 0) {
		return result
	}
	step := tick_step(v.zoom, total_secs)
	interval := step
	per_major := 1
	if step / 2 / visible * f64(width) >= MIN_MINOR_PX {
		interval = step / 2
		per_major = 2
	}
	window_end := v.start_secs + visible
	first := max(0, int(math.floor(v.start_secs / interval)))
	buf: [16]u8
	for k := first; f64(k) * interval < total_secs && f64(k) * interval <= window_end; k += 1 {
		sec := f64(k) * interval
		if sec < v.start_secs {
			continue
		}
		major := k % per_major == 0
		label := ""
		if major {
			label = strings.clone(format_duration(sec, buf[:]), allocator)
		}
		append(&result, Tick{sec = sec, major = major, label = label})
	}
	return result
}

// ticks_destroy frees every label and the array returned by `ticks`, using the array's own allocator.
ticks_destroy :: proc(list: ^[dynamic]Tick) {
	for tick in list^ {
		delete(tick.label, list.allocator)
	}
	delete(list^)
	list^ = nil
}
