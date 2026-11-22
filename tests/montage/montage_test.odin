package montage_test

import "core:os"
import "core:strings"
import "core:testing"
import "clipmos:buffer"
import "clipmos:montage"

// Returns the labels of the parts in order, allocated with the temp allocator.
@(private = "file")
labels :: proc(m: montage.Montage) -> []string {
	result := make([]string, len(m.parts), context.temp_allocator)
	for part, i in m.parts {
		result[i] = part.label
	}
	return result
}

@(private = "file")
expect_labels :: proc(t: ^testing.T, m: montage.Montage, expected: []string, loc := #caller_location) {
	got := labels(m)
	if !testing.expect_value(t, len(got), len(expected), loc) {
		return
	}
	for label, i in expected {
		testing.expectf(t, got[i] == label, "part %d: got %q, expected %q", i, got[i], label, loc = loc)
	}
}

@(private = "file")
segment :: proc(path: string, start_ms, end_ms: i64) -> buffer.Segment {
	return buffer.Segment {
		filename = path,
		path = path,
		start_ms = start_ms,
		end_ms = end_ms,
		created_ms = start_ms,
		duration_secs = f64(end_ms - start_ms) / 1000,
	}
}

@(test)
new_montage_has_the_defaults :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	testing.expect_value(t, len(m.parts), 0)
	testing.expect_value(t, m.title, "highlight")
	testing.expect_value(t, m.clip_volume, 1.0)
	testing.expect_value(t, m.music_volume, 0.35)
	testing.expect_value(t, m.music_offset_secs, 0.0)
	testing.expect(t, !montage.has_music(m))
	testing.expect(t, !m.changed)
	testing.expect_value(t, montage.total_out_secs(m), 0.0)
	index, _ := montage.locate_out(m, 1)
	testing.expect_value(t, index, -1)
	testing.expect(t, !montage.split_at(&m, 0))
}

@(test)
part_edits_follow_the_prototype :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)

	a := montage.add_part(&m, 1_000, 5_000, "A")
	b := montage.add_part(&m, 10_000, 12_000, "B")
	c := montage.add_part(&m, 20_000, 23_000, "C")
	testing.expect(t, a != 0 && b != 0 && c != 0 && a != b && b != c && a != c, "ids must be unique and nonzero")
	testing.expect(t, m.changed)
	testing.expect_value(t, montage.add_part(&m, 5_000, 5_000, "empty"), 0)
	testing.expect_value(t, m.parts[0].speed, 1.0)
	testing.expect(t, !m.parts[0].muted)
	expect_labels(t, m, {"A", "B", "C"})

	testing.expect(t, montage.move_part(&m, c, -1))
	expect_labels(t, m, {"A", "C", "B"})
	testing.expect(t, !montage.move_part(&m, a, -1), "the first part cannot move earlier")
	testing.expect(t, !montage.move_part(&m, b, 1), "the last part cannot move later")
	testing.expect(t, montage.move_part(&m, a, 5), "a large delta stops at the end")
	expect_labels(t, m, {"C", "B", "A"})
	testing.expect(t, !montage.move_part(&m, 999, 1))

	montage.set_speed(&m, b, 4)
	montage.set_muted(&m, b, true)
	copy_id := montage.duplicate_part(&m, b)
	testing.expect(t, copy_id != 0 && copy_id != a && copy_id != b && copy_id != c)
	expect_labels(t, m, {"C", "B", "B (copy)", "A"})
	testing.expect_value(t, m.parts[2].id, copy_id)
	testing.expect_value(t, m.parts[2].start_ms, 10_000)
	testing.expect_value(t, m.parts[2].end_ms, 12_000)
	testing.expect_value(t, m.parts[2].speed, 4.0)
	testing.expect(t, m.parts[2].muted)
	testing.expect_value(t, montage.duplicate_part(&m, 999), 0)

	testing.expect(t, montage.remove_part(&m, b))
	testing.expect(t, !montage.remove_part(&m, b))
	expect_labels(t, m, {"C", "B (copy)", "A"})

	montage.set_speed(&m, a, 100)
	testing.expect_value(t, m.parts[2].speed, 16.0)
	montage.set_speed(&m, a, 0.05)
	testing.expect_value(t, m.parts[2].speed, 0.1)
	montage.set_speed(&m, a, 1.35)
	testing.expect_value(t, m.parts[2].speed, 1.35)
	for speed in montage.SPEEDS {
		montage.set_speed(&m, a, speed)
		testing.expect_value(t, m.parts[2].speed, speed)
	}

	montage.set_muted(&m, a, true)
	testing.expect(t, m.parts[2].muted)
	montage.set_muted(&m, a, false)
	testing.expect(t, !m.parts[2].muted)

	montage.set_label(&m, a, "Ace")
	expect_labels(t, m, {"C", "B (copy)", "Ace"})

	m.changed = false
	montage.set_label(&m, a, "Ace")
	montage.set_muted(&m, a, false)
	testing.expect(t, !m.changed, "edits that change nothing do not mark the montage changed")

	montage.clear_parts(&m)
	testing.expect_value(t, len(m.parts), 0)
	testing.expect(t, m.changed)
}

@(test)
split_at_one_x_covers_the_same_source :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	original := montage.add_part(&m, 100_000, 110_000, "R3")
	other := montage.add_part(&m, 200_000, 202_000, "Next")

	testing.expect(t, montage.split_at(&m, 3))
	expect_labels(t, m, {"R3 (A)", "R3 (B)", "Next"})
	left, right := m.parts[0], m.parts[1]
	testing.expect_value(t, left.start_ms, 100_000)
	testing.expect_value(t, left.end_ms, 103_000)
	testing.expect_value(t, right.start_ms, 103_000)
	testing.expect_value(t, right.end_ms, 110_000)
	testing.expect(t, left.id != right.id && left.id != original && right.id != original)
	testing.expect(t, left.id != other && right.id != other)
	testing.expect_value(t, montage.total_out_secs(m), 12.0)

	// Labels accumulate across repeated splits.
	testing.expect(t, montage.split_at(&m, 5))
	expect_labels(t, m, {"R3 (A)", "R3 (B) (A)", "R3 (B) (B)", "Next"})
}

@(test)
split_at_two_x_maps_output_time_to_source :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	montage.add_part(&m, 100_000, 102_000, "One")
	fast := montage.add_part(&m, 200_000, 210_000, "Two")
	montage.set_speed(&m, fast, 2)
	montage.set_muted(&m, fast, true)
	testing.expect_value(t, montage.total_out_secs(m), 7.0)

	// 2 s of the first part, then 2.5 s of output at 2x is 5 s into the second part's source.
	testing.expect(t, montage.split_at(&m, 4.5))
	expect_labels(t, m, {"One", "Two (A)", "Two (B)"})
	left, right := m.parts[1], m.parts[2]
	testing.expect_value(t, left.start_ms, 200_000)
	testing.expect_value(t, left.end_ms, 205_000)
	testing.expect_value(t, right.start_ms, 205_000)
	testing.expect_value(t, right.end_ms, 210_000)
	testing.expect(t, left.speed == 2 && right.speed == 2)
	testing.expect(t, left.muted && right.muted)
	testing.expect(t, left.id != right.id && left.id != fast && right.id != fast)
	testing.expect(t, left.id != m.parts[0].id && right.id != m.parts[0].id)
	testing.expect_value(t, montage.total_out_secs(m), 7.0)
}

@(test)
split_at_refuses_slices_near_part_edges :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	montage.add_part(&m, 100_000, 102_000, "One")
	fast := montage.add_part(&m, 200_000, 210_000, "Two")
	montage.set_speed(&m, fast, 2)
	m.changed = false

	testing.expect(t, !montage.split_at(&m, 0.01), "10 ms into the first part")
	testing.expect(t, !montage.split_at(&m, 1.99), "10 ms before the first part ends")
	// 0.005 s of output at 2x is 10 ms of source.
	testing.expect(t, !montage.split_at(&m, 2.005), "10 ms into the second part")
	testing.expect(t, !montage.split_at(&m, 7), "at the very end")
	testing.expect_value(t, len(m.parts), 2)
	testing.expect(t, !m.changed)
	// 0.01 s of output at 2x is exactly the 20 ms minimum.
	testing.expect(t, montage.split_at(&m, 2.01))
	testing.expect_value(t, m.parts[1].end_ms, 200_020)
}

@(test)
split_at_works_anywhere_inside_a_short_part :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	montage.add_part(&m, 100_000, 100_700, "Short")
	// 0.3 s into a 0.7 s part, which the old 400 ms rule refused.
	testing.expect(t, montage.split_at(&m, 0.3))
	testing.expect_value(t, len(m.parts), 2)
	testing.expect_value(t, m.parts[0].end_ms, 100_300)
	testing.expect_value(t, m.parts[1].start_ms, 100_300)
}

@(test)
trim_respects_the_limits_and_minimum_length :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	id := montage.add_part(&m, 10_000, 20_000, "P")
	part := &m.parts[0]

	montage.trim(&m, id, .Start, -1_000, 9_500, 30_000)
	testing.expect_value(t, part.start_ms, 9_500)
	montage.trim(&m, id, .Start, -1_000, 9_500, 30_000)
	testing.expect_value(t, part.start_ms, 9_500)
	montage.trim(&m, id, .Start, 1_000, 9_500, 30_000)
	testing.expect_value(t, part.start_ms, 10_500)
	montage.trim(&m, id, .Start, 100_000, 9_500, 30_000)
	testing.expect_value(t, part.start_ms, 19_750)

	montage.trim(&m, id, .Start, -9_750, 0, 30_000)
	testing.expect_value(t, part.start_ms, 10_000)
	montage.trim(&m, id, .End, 5_000, 0, 22_000)
	testing.expect_value(t, part.end_ms, 22_000)
	montage.trim(&m, id, .End, 1_000, 0, 22_000)
	testing.expect_value(t, part.end_ms, 22_000)
	montage.trim(&m, id, .End, -1_000, 0, 22_000)
	testing.expect_value(t, part.end_ms, 21_000)
	montage.trim(&m, id, .End, -100_000, 0, 22_000)
	testing.expect_value(t, part.end_ms, 10_250)

	// A part starting before the footage is not pulled further out, and moving inward snaps to the limit.
	outside := montage.add_part(&m, 5_000, 15_000, "Q")
	q := &m.parts[1]
	montage.trim(&m, outside, .Start, -1_000, 9_500, 30_000)
	testing.expect_value(t, q.start_ms, 5_000)
	montage.trim(&m, outside, .Start, 1_000, 9_500, 30_000)
	testing.expect_value(t, q.start_ms, 9_500)
	testing.expect_value(t, q.end_ms, 15_000)
}

@(test)
output_time_mapping_with_mixed_speeds :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	montage.add_part(&m, 0, 4_000, "1x")
	fast := montage.add_part(&m, 10_000, 18_000, "2x")
	slow := montage.add_part(&m, 20_000, 21_000, "0.5x")
	montage.set_speed(&m, fast, 2)
	montage.set_speed(&m, slow, 0.5)

	testing.expect_value(t, montage.part_out_secs(m.parts[0]), 4.0)
	testing.expect_value(t, montage.part_out_secs(m.parts[1]), 4.0)
	testing.expect_value(t, montage.part_out_secs(m.parts[2]), 2.0)
	testing.expect_value(t, montage.total_out_secs(m), 10.0)
	testing.expect_value(t, montage.out_of_part(m, 0), 0.0)
	testing.expect_value(t, montage.out_of_part(m, 1), 4.0)
	testing.expect_value(t, montage.out_of_part(m, 2), 8.0)
	testing.expect_value(t, montage.out_of_part(m, 3), 10.0)

	Case :: struct {
		out_sec:   f64,
		index:     int,
		source_ms: i64,
	}
	cases := []Case {
		{-1, 0, 0},
		{0, 0, 0},
		{1.5, 0, 1_500},
		{4, 0, 4_000}, // At a boundary the earlier part wins.
		{4.01, 1, 10_020},
		{5, 1, 12_000},
		{8, 1, 18_000},
		{9, 2, 20_500},
		{10, 2, 21_000},
		{100, 2, 21_000},
	}
	for c in cases {
		index, source_ms := montage.locate_out(m, c.out_sec)
		testing.expectf(t, index == c.index && source_ms == c.source_ms,
			"locate_out(%v): got (%d, %d), expected (%d, %d)", c.out_sec, index, source_ms, c.index, c.source_ms)
	}
}

@(test)
part_covered_tolerates_split_gaps_only :: proc(t: ^testing.T) {
	segments := []buffer.Segment {
		segment("a.mp4", 100_000, 160_000),
		segment("b.mp4", 160_500, 220_500),
		segment("c.mp4", 300_000, 360_000),
	}
	Case :: struct {
		start_ms, end_ms: i64,
		covered:          bool,
	}
	cases := []Case {
		{110_000, 120_000, true},
		{150_000, 170_000, true}, // Across the 500 ms split gap.
		{100_000, 220_500, true},
		{355_000, 361_000, true}, // 1 s past the last segment is within tolerance.
		{355_000, 365_000, false},
		{230_000, 240_000, false}, // Inside the pruned hole.
		{210_000, 310_000, false},
		{50_000, 60_000, false}, // Before the buffer.
		{98_000, 110_000, false}, // Its first 2 s were pruned.
		{99_500, 110_000, true},
	}
	for c in cases {
		part := montage.Part{start_ms = c.start_ms, end_ms = c.end_ms, speed = 1}
		testing.expectf(t, montage.part_covered(part, segments) == c.covered,
			"part %d..%d: expected covered = %v", c.start_ms, c.end_ms, c.covered)
	}
	testing.expect(t, !montage.part_covered({start_ms = 0, end_ms = 500, speed = 1}, nil))
}

@(test)
source_ranges_split_at_segment_boundaries_and_skip_gaps :: proc(t: ^testing.T) {
	segments := []buffer.Segment {
		segment("a.mp4", 100_000, 160_000),
		segment("b.mp4", 160_500, 220_500),
		segment("c.mp4", 300_000, 360_000),
	}
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	montage.add_part(&m, 150_000, 170_000, "across a and b")
	montage.add_part(&m, 200_000, 210_000, "inside b")
	montage.add_part(&m, 230_000, 240_000, "pruned")
	montage.add_part(&m, 359_000, 360_000, "end of c")

	ranges := montage.source_ranges(m, segments)
	defer delete(ranges)
	expected := []montage.Source_Range {
		{part = 0, path = "a.mp4", start_secs = 50, length_secs = 10},
		{part = 0, path = "b.mp4", start_secs = 0, length_secs = 9.5},
		{part = 1, path = "b.mp4", start_secs = 39.5, length_secs = 10},
		{part = 3, path = "c.mp4", start_secs = 59, length_secs = 1},
	}
	if !testing.expect_value(t, len(ranges), len(expected)) {
		return
	}
	for source, i in ranges {
		testing.expectf(t, source == expected[i], "range %d: got %v, expected %v", i, source, expected[i])
	}
}

@(test)
export_parts_carry_times_speed_and_mute :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	montage.add_part(&m, 1_000, 2_000, "a")
	b := montage.add_part(&m, 3_000, 5_000, "b")
	montage.set_speed(&m, b, 8)
	montage.set_muted(&m, b, true)

	parts := montage.to_export_parts(m)
	defer delete(parts)
	if !testing.expect_value(t, len(parts), 2) {
		return
	}
	testing.expect(t, parts[0].start_ms == 1_000 && parts[0].end_ms == 2_000)
	testing.expect(t, parts[0].speed == 1 && !parts[0].muted)
	testing.expect(t, parts[1].start_ms == 3_000 && parts[1].end_ms == 5_000)
	testing.expect(t, parts[1].speed == 8 && parts[1].muted)
}

@(test)
montage_json_round_trips_including_music :: proc(t: ^testing.T) {
	dir, dir_err := os.make_directory_temp("", "clipmos_montage_test_*", context.allocator)
	if !testing.expect(t, dir_err == nil, "could not create a temp dir") {
		return
	}
	defer delete(dir)
	defer os.remove_all(dir)
	path, _ := os.join_path({dir, "data", "montage.json"}, context.temp_allocator)

	saved: montage.Montage
	montage.montage_init(&saved)
	defer montage.montage_destroy(&saved)
	montage.set_title(&saved, "Ace \"round\" ünïcode")
	montage.set_clip_volume(&saved, 1.25)
	montage.set_music(&saved, {path = `C:\Music\a b.mp3`, filename = "a b.mp3", serve_name = "uuid_a b.mp3"})
	montage.set_music_volume(&saved, 0.6)
	montage.set_music_offset(&saved, 15)
	first := montage.add_part(&saved, 1_700_000_000_000, 1_700_000_004_000, "R1 (0:04)")
	second := montage.add_part(&saved, 1_700_000_010_000, 1_700_000_020_000, "日本")
	montage.set_speed(&saved, second, 2)
	montage.set_muted(&saved, second, true)
	montage.remove_part(&saved, first)
	third := montage.add_part(&saved, 1_700_000_030_000, 1_700_000_031_000, "last")

	if !testing.expect(t, montage.montage_save(&saved, path), "save failed") {
		return
	}
	testing.expect(t, !saved.changed)
	temp_path := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	testing.expect(t, !os.exists(temp_path), "the temporary file must be gone")

	loaded: montage.Montage
	montage.montage_init(&loaded)
	defer montage.montage_destroy(&loaded)
	montage.montage_load(&loaded, path)
	testing.expect(t, !loaded.changed)
	testing.expect_value(t, loaded.title, saved.title)
	testing.expect_value(t, loaded.clip_volume, 1.25)
	testing.expect_value(t, loaded.music.path, `C:\Music\a b.mp3`)
	testing.expect_value(t, loaded.music.filename, "a b.mp3")
	testing.expect_value(t, loaded.music.serve_name, "uuid_a b.mp3")
	testing.expect_value(t, loaded.music_volume, 0.6)
	testing.expect_value(t, loaded.music_offset_secs, 15.0)
	testing.expect_value(t, loaded.next_id, saved.next_id)
	if testing.expect_value(t, len(loaded.parts), 2) {
		for part, i in saved.parts {
			testing.expectf(t, loaded.parts[i] == part, "part %d: got %v, expected %v", i, loaded.parts[i], part)
		}
		testing.expect_value(t, loaded.parts[0].id, second)
		testing.expect_value(t, loaded.parts[1].id, third)
	}

	// Saving again replaces the existing file.
	montage.clear_music(&loaded)
	testing.expect(t, montage.montage_save(&loaded, path), "second save failed")
	reloaded: montage.Montage
	montage.montage_init(&reloaded)
	defer montage.montage_destroy(&reloaded)
	montage.montage_load(&reloaded, path)
	testing.expect(t, !montage.has_music(reloaded))
	testing.expect_value(t, len(reloaded.parts), 2)
	fresh := montage.add_part(&reloaded, 0, 1_000, "new")
	testing.expect(t, fresh > second && fresh > third, "new ids never repeat loaded ones")
}

@(test)
montage_load_keeps_defaults_without_a_file :: proc(t: ^testing.T) {
	dir, dir_err := os.make_directory_temp("", "clipmos_montage_test_*", context.allocator)
	if !testing.expect(t, dir_err == nil, "could not create a temp dir") {
		return
	}
	defer delete(dir)
	defer os.remove_all(dir)
	path, _ := os.join_path({dir, "montage.json"}, context.temp_allocator)

	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	montage.montage_load(&m, path)
	testing.expect_value(t, m.title, "highlight")
	testing.expect_value(t, len(m.parts), 0)

	testing.expect(t, os.write_entire_file(path, "not json") == nil)
	montage.add_part(&m, 0, 1_000, "kept")
	montage.montage_load(&m, path)
	testing.expect_value(t, len(m.parts), 1)
}

@(test)
montage_load_repairs_bad_values :: proc(t: ^testing.T) {
	dir, dir_err := os.make_directory_temp("", "clipmos_montage_test_*", context.allocator)
	if !testing.expect(t, dir_err == nil, "could not create a temp dir") {
		return
	}
	defer delete(dir)
	defer os.remove_all(dir)
	path, _ := os.join_path({dir, "montage.json"}, context.temp_allocator)
	text := `{"next_id": 1, "clip_volume": 9, "music_offset_secs": -3, "parts": [
		{"id": 5, "label": "a", "start_ms": 0, "end_ms": 1000, "speed": 100, "muted": false},
		{"id": 5, "label": "b", "start_ms": 0, "end_ms": 1000, "speed": 1, "muted": true},
		{"id": 7, "label": "empty", "start_ms": 5, "end_ms": 5, "speed": 1, "muted": false}]}`
	testing.expect(t, os.write_entire_file(path, text) == nil)

	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	montage.montage_load(&m, path)
	testing.expect_value(t, m.title, "highlight")
	testing.expect_value(t, m.clip_volume, 1.5)
	testing.expect_value(t, m.music_volume, 0.35)
	testing.expect_value(t, m.music_offset_secs, 0.0)
	expect_labels(t, m, {"a", "b"})
	if len(m.parts) == 2 {
		testing.expect_value(t, m.parts[0].id, 5)
		testing.expect_value(t, m.parts[0].speed, 16.0)
		testing.expect_value(t, m.parts[1].id, 8)
		testing.expect(t, m.parts[1].muted)
	}
	testing.expect_value(t, m.next_id, 9)
}
