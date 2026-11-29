package timeline

// MIN_CLIP_MS is the shortest clip range (spec-buffer-ui 4.7). It holds for every way a range is formed:
// a bound set closer than this to the other clears the other, a dragged handle stops this far from the other,
// and an automatic end that would leave less is not set.
MIN_CLIP_MS :: 250

// Range is the Buffer view's clip range in absolute milliseconds. Each bound may be unset; when both are set
// `out_ms - in_ms >= MIN_CLIP_MS`. Only the procs below write it.
Range :: struct {
	in_ms, out_ms:   i64,
	has_in, has_out: bool,
}

/*
range_mark_in sets the Start bound at `ms`; an End bound less than MIN_CLIP_MS after it is cleared (E5).
On a range with no bound set, a positive `auto_len_ms` also sets the End that much later, at most at
`buffer_end_ms`, unless that leaves less than MIN_CLIP_MS.
*/
range_mark_in :: proc(r: ^Range, ms: i64, auto_len_ms: i64 = 0, buffer_end_ms: i64 = 0) {
	fresh := !r.has_in && !r.has_out
	r.in_ms, r.has_in = ms, true
	if r.has_out && r.out_ms - ms < MIN_CLIP_MS {
		r.has_out = false
	}
	if fresh && auto_len_ms > 0 {
		out := min(ms + auto_len_ms, buffer_end_ms)
		if out - ms >= MIN_CLIP_MS {
			r.out_ms, r.has_out = out, true
		}
	}
}

// range_mark_out sets the End bound at `ms`; a Start bound less than MIN_CLIP_MS before it is cleared (E5).
range_mark_out :: proc(r: ^Range, ms: i64) {
	r.out_ms, r.has_out = ms, true
	if r.has_in && ms - r.in_ms < MIN_CLIP_MS {
		r.has_in = false
	}
}

range_clear :: proc(r: ^Range) {
	r.has_in, r.has_out = false, false
}

// range_valid reports whether both bounds are set, so the range can be played, exported or added.
range_valid :: proc(r: Range) -> bool {
	return r.has_in && r.has_out && r.out_ms - r.in_ms >= MIN_CLIP_MS
}

// range_duration_ms is the range's length; 0 unless it is valid.
range_duration_ms :: proc(r: Range) -> i64 {
	return r.out_ms - r.in_ms if range_valid(r) else 0
}

/*
range_drag moves the Start (`start`) or End bound to `target_ms` as its handle is dragged and reports which
bound the handle now drives. A lone bound (or the End pulled out of a lone Start) follows the target; with the
other bound set the dragged one stays MIN_CLIP_MS from it until the target passes it, when the handles trade
places: the other bound takes the dragged one's place and the handle carries on as the other kind.
*/
range_drag :: proc(r: ^Range, start: bool, target_ms: i64) -> (now_start: bool) {
	anchored := r.has_out if start else r.has_in
	if !anchored {
		if start {
			r.in_ms, r.has_in = target_ms, true
		} else {
			r.out_ms, r.has_out = target_ms, true
		}
		return start
	}
	switch {
	case start && target_ms > r.out_ms:
		r.in_ms, r.out_ms, now_start = r.out_ms, max(target_ms, r.out_ms + MIN_CLIP_MS), false
	case !start && target_ms < r.in_ms:
		r.in_ms, r.out_ms, now_start = min(target_ms, r.in_ms - MIN_CLIP_MS), r.in_ms, true
	case start:
		r.in_ms, now_start = min(target_ms, r.out_ms - MIN_CLIP_MS), true
	case:
		r.out_ms, now_start = max(target_ms, r.in_ms + MIN_CLIP_MS), false
	}
	r.has_in, r.has_out = true, true
	return
}

// range_move shifts the valid range `from` by `delta_ms`, keeping its length, without carrying it further
// past `first_ms` or `last_ms` (a range already reaching past one may stay where it is).
range_move :: proc(r: ^Range, from: Range, delta_ms, first_ms, last_ms: i64) {
	lo, hi := first_ms - from.in_ms, last_ms - from.out_ms
	delta := clamp(delta_ms, min(lo, 0), max(hi, 0))
	r^ = from
	r.in_ms, r.out_ms = from.in_ms + delta, from.out_ms + delta
}

// range_clear_if_touching clears the range when a set bound lies in [lo_ms, hi_ms), as when that footage is
// deleted (E18).
range_clear_if_touching :: proc(r: ^Range, lo_ms, hi_ms: i64) {
	inside :: proc(ms, lo, hi: i64) -> bool {return lo <= ms && ms < hi}
	if (r.has_in && inside(r.in_ms, lo_ms, hi_ms)) || (r.has_out && inside(r.out_ms, lo_ms, hi_ms)) {
		range_clear(r)
	}
}
