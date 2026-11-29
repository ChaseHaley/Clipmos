package timeline

import "core:math"
import "core:strings"

// TICK_STEPS are the candidate labelled tick intervals in seconds. The whole-second ones from 1 to 900 are
// the prototype's (spec-buffer-ui 4.3); the longer ones keep the ruler readable on multi-hour buffers, where
// the prototype fell back to 900 s and crowded the labels, and the sub-second ones serve a closely zoomed
// Editor.
TICK_STEPS :: [?]f64 {
	0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200, 86400,
}

// Tick_Spacing says how a ruler spaces its ticks: labelled ticks at least `label_gap` pixels apart at a step
// of TICK_STEPS no shorter than `min_step`, and, when `minor_gap` is above 0, unlabelled ticks between them
// at a fifth (or else a half) of the step, at least `minor_gap` pixels apart.
Tick_Spacing :: struct {
	label_gap: f32,
	minor_gap: f32,
	min_step:  f64,
}

// Tick is one ruler mark at timeline position `sec`: a labelled one with its `format_duration` text (tenths
// under a one-second step), or a minor one with no label.
Tick :: struct {
	sec:   f64,
	label: string,
}

// tick_step is the labelled tick interval for a window `width` pixels wide showing `span` seconds: the first
// TICK_STEPS entry from `spacing.min_step` whose ticks lie `spacing.label_gap` apart, else the largest entry.
@(private = "file")
tick_step :: proc(span: f64, width: f32, spacing: Tick_Spacing) -> f64 {
	steps := TICK_STEPS
	for step in steps {
		if step >= spacing.min_step && step / span * f64(width) >= f64(spacing.label_gap) {
			return step
		}
	}
	return steps[len(steps) - 1]
}

// ticks returns the ruler ticks inside the window and before the view's extent, in increasing `sec` order,
// at multiples of the tick step from 0. Only the window's ticks are generated because a closely zoomed
// timeline can be very wide. The array and every label are allocated with `allocator`, a frame allocator in
// the app.
ticks :: proc(
	v: View,
	s: Scale,
	width: f32,
	spacing: Tick_Spacing,
	allocator := context.allocator,
) -> [dynamic]Tick {
	result := make([dynamic]Tick, allocator)
	span := view_span(v, s)
	if span <= 0 || !(width > 0) {
		return result
	}
	step := tick_step(span, width, spacing)
	per_step := 1
	if spacing.minor_gap > 0 {
		per_step = 5 if step / 5 / span * f64(width) >= f64(spacing.minor_gap) else 2
	}
	interval := step / f64(per_step)
	window_end := v.start_secs + span
	extent := view_extent(v, s)
	buf: [16]u8
	for k := max(0, int(math.floor(v.start_secs / interval))); ; k += 1 {
		sec := f64(k) * interval
		if sec > window_end || sec >= extent {
			break
		}
		if sec < v.start_secs {
			continue
		}
		tick := Tick {
			sec = sec,
		}
		if k % per_step == 0 {
			tick.label = strings.clone(format_duration(sec, buf[:], tenths = step < 1), allocator)
		}
		append(&result, tick)
	}
	return result
}
