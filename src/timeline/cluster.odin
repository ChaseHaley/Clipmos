package timeline

// Cluster is one drawn marker on the timeline: `count` consecutive markers starting at `first` (indices into
// the sorted positions given to `cluster_markers`), drawn as one pill `width` wide centred at `x`. A
// singleton keeps its own position and width.
Cluster :: struct {
	first, count: int,
	x, width:     f32,
}

// cluster_markers groups marker positions `xs` (ascending, pixels) whose pills `widths` wide would overlap,
// greedily from left to right: a marker joins the open group while its pill and the previous marker's come
// closer than `gap`, and the group's span stays within `max_span`, so an evenly spaced chain breaks into
// several groups instead of collapsing into one across the track. Markers that merely sit near each other
// stay single. A group's pill is its widest member's plus `badge` (the `+N` count) and sits at the midpoint
// of its first and last member, kept inside `[lo, hi]` and pushed apart from its neighbours where it would
// overlap them (as far as the range allows). The result is allocated with `allocator`.
cluster_markers :: proc(
	xs, widths: []f32,
	gap, badge, max_span, lo, hi: f32,
	allocator := context.allocator,
) -> [dynamic]Cluster {
	result := make([dynamic]Cluster, 0, len(xs), allocator)
	for x, i in xs {
		if len(result) > 0 {
			open := &result[len(result) - 1]
			last := open.first + open.count - 1
			touching := x - xs[last] < (widths[last] + widths[i]) / 2 + gap
			if touching && x - xs[open.first] <= max_span {
				open.count += 1
				continue
			}
		}
		append(&result, Cluster{first = i, count = 1})
	}
	for &c in result {
		c.width = 0
		for w in widths[c.first:][:c.count] {c.width = max(c.width, w)}
		if c.count > 1 {c.width += badge}
	}
	// The pills' centres may come no closer than half of each plus the gap.
	apart :: proc(a, b: Cluster, gap: f32) -> f32 {return (a.width + b.width) / 2 + gap}
	for &c, k in result {
		c.x = clamp((xs[c.first] + xs[c.first + c.count - 1]) / 2, lo, max(lo, hi))
		if k > 0 {
			c.x = max(c.x, result[k - 1].x + apart(result[k - 1], c, gap))
		}
	}
	// Pushing right may run past `hi`; pull the tail back left, keeping them apart.
	for k := len(result) - 1; k >= 0; k -= 1 {
		limit := max(lo, hi)
		if k + 1 < len(result) {
			limit = min(limit, result[k + 1].x - apart(result[k], result[k + 1], gap))
		}
		result[k].x = max(lo, min(result[k].x, limit))
	}
	return result
}
