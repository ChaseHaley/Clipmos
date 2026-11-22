package timeline_test

import "core:testing"
import "clipmos:timeline"

// No two drawn pills of `clusters` are closer than `spacing`, and the groups cover every marker in order.
@(private = "file")
expect_well_formed :: proc(t: ^testing.T, clusters: []timeline.Cluster, n: int, spacing: f32) {
	next := 0
	for c, k in clusters {
		testing.expect_value(t, c.first, next)
		testing.expect(t, c.count > 0)
		next += c.count
		if k > 0 {
			testing.expectf(t, c.x - clusters[k - 1].x >= spacing - 0.001, "pills %d and %d overlap", k - 1, k)
		}
	}
	testing.expect_value(t, next, n)
}

@(test)
cluster_isolated_markers_stay_single :: proc(t: ^testing.T) {
	xs := [?]f32{10, 100, 200, 300}
	clusters := timeline.cluster_markers(xs[:], 40, 120, 0, 1000)
	defer delete(clusters)
	testing.expect_value(t, len(clusters), 4)
	for c, i in clusters {
		testing.expect_value(t, c.count, 1)
		testing.expect_value(t, c.x, xs[i])
	}
	expect_well_formed(t, clusters[:], len(xs), 40)
}

@(test)
cluster_tight_run_becomes_one_group :: proc(t: ^testing.T) {
	xs := [?]f32{50, 300, 305, 310, 318, 325, 331, 600}
	clusters := timeline.cluster_markers(xs[:], 40, 120, 0, 1000)
	defer delete(clusters)
	testing.expect_value(t, len(clusters), 3)
	testing.expect_value(t, clusters[0].count, 1)
	testing.expect_value(t, clusters[1].first, 1)
	testing.expect_value(t, clusters[1].count, 6)
	testing.expect_value(t, clusters[1].x, f32(315.5))
	testing.expect_value(t, clusters[2].count, 1)
	expect_well_formed(t, clusters[:], len(xs), 40)
}

@(test)
cluster_chain_is_capped :: proc(t: ^testing.T) {
	// 40 markers 35 px apart, just under the 40 px spacing, across 1400 px.
	xs: [40]f32
	for i in 0 ..< len(xs) {
		xs[i] = 20 + f32(i) * 35
	}
	clusters := timeline.cluster_markers(xs[:], 40, 120, 0, 1500)
	defer delete(clusters)
	testing.expectf(t, len(clusters) >= 8, "the chain collapsed into %d groups", len(clusters))
	for c in clusters {
		span := xs[c.first + c.count - 1] - xs[c.first]
		testing.expectf(t, span <= 120, "a group spans %v px", span)
	}
	expect_well_formed(t, clusters[:], len(xs), 40)
}

@(test)
cluster_stays_in_range :: proc(t: ^testing.T) {
	xs := [?]f32{0, 2, 4, 996, 998, 1000}
	clusters := timeline.cluster_markers(xs[:], 40, 120, 10, 990)
	defer delete(clusters)
	testing.expect_value(t, len(clusters), 2)
	testing.expect_value(t, clusters[0].x, f32(10))
	testing.expect_value(t, clusters[1].x, f32(990))
}

@(test)
cluster_regroups_with_zoom :: proc(t: ^testing.T) {
	// The same event times at 1x and 8x: px per second grows, so the run separates.
	secs := [?]f64{10, 10.4, 10.8, 11.2, 11.6}
	xs_at :: proc(secs: []f64, px_per_sec: f32) -> [5]f32 {
		xs: [5]f32
		for s, i in secs {
			xs[i] = f32(s) * px_per_sec
		}
		return xs
	}
	low := xs_at(secs[:], 20)
	near := timeline.cluster_markers(low[:], 40, 120, 0, 10_000)
	defer delete(near)
	testing.expect_value(t, len(near), 1)
	high := xs_at(secs[:], 160)
	far := timeline.cluster_markers(high[:], 40, 120, 0, 10_000)
	defer delete(far)
	testing.expect_value(t, len(far), 5)
}

@(test)
cluster_empty :: proc(t: ^testing.T) {
	clusters := timeline.cluster_markers(nil, 40, 120, 0, 100)
	defer delete(clusters)
	testing.expect_value(t, len(clusters), 0)
}
