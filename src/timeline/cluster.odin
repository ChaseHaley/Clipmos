package timeline

// Cluster is one drawn marker on the timeline: `count` consecutive markers starting at `first` (indices into
// the sorted positions given to `cluster_markers`), drawn as one pill centred at `x`. A singleton keeps its
// own position.
Cluster :: struct {
	first, count: int,
	x:            f32,
}

// cluster_markers groups marker positions `xs` (ascending, pixels) so that no two drawn pills come closer
// than `spacing` (a pill's width plus a gap), greedily from left to right. A marker joins the open group
// while it sits less than `spacing` after the previous marker and the group's span stays within `max_span`,
// so an evenly spaced chain breaks into several groups instead of collapsing into one across the track. Each
// group sits at the midpoint of its first and last member, kept inside `[lo, hi]` and pushed apart from its
// neighbours where a span cap left them closer than `spacing` (as far as the range allows). The result is
// allocated with `allocator`.
cluster_markers :: proc(
	xs: []f32,
	spacing, max_span, lo, hi: f32,
	allocator := context.allocator,
) -> [dynamic]Cluster {
	result := make([dynamic]Cluster, 0, len(xs), allocator)
	for x, i in xs {
		if len(result) > 0 {
			open := &result[len(result) - 1]
			last := open.first + open.count - 1
			if x - xs[last] < spacing && x - xs[open.first] <= max_span {
				open.count += 1
				continue
			}
		}
		append(&result, Cluster{first = i, count = 1})
	}
	for &c, k in result {
		c.x = clamp((xs[c.first] + xs[c.first + c.count - 1]) / 2, lo, max(lo, hi))
		if k > 0 {
			c.x = max(c.x, result[k - 1].x + spacing)
		}
	}
	// Pushing right may run past `hi`; pull the tail back left, keeping the spacing.
	for k := len(result) - 1; k >= 0; k -= 1 {
		limit := max(lo, hi)
		if k + 1 < len(result) {
			limit = min(limit, result[k + 1].x - spacing)
		}
		result[k].x = max(lo, min(result[k].x, limit))
	}
	return result
}
