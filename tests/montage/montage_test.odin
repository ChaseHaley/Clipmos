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
	testing.expect(t, !m.clip_muted)
	testing.expect_value(t, len(m.tracks), 0)
	testing.expect_value(t, m.revision, 0)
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
	testing.expect(t, m.revision > 0, "adding parts moves the revision on")
	testing.expect_value(t, montage.add_part(&m, 5_000, 5_000, "empty"), 0)
	testing.expect_value(t, m.parts[0].speed, 1.0)
	testing.expect_value(t, m.parts[0].volume, 1.0)
	testing.expect(t, !m.parts[0].muted)
	expect_labels(t, m, {"A", "B", "C"})

	testing.expect(t, montage.move_part(&m, c, -1))
	expect_labels(t, m, {"A", "C", "B"})
	testing.expect(t, !montage.move_part(&m, a, -1), "the first part cannot move earlier")
	testing.expect(t, !montage.move_part(&m, b, 1), "the last part cannot move later")
	testing.expect(t, montage.move_part(&m, a, 5), "a large delta stops at the end")
	expect_labels(t, m, {"C", "B", "A"})
	testing.expect(t, montage.move_part_to(&m, b, 0), "a drag moves a part to any place")
	expect_labels(t, m, {"B", "C", "A"})
	testing.expect(t, !montage.move_part_to(&m, b, -3), "a part already first stays")
	testing.expect(t, montage.move_part_to(&m, b, 1))
	expect_labels(t, m, {"C", "B", "A"})

	montage.set_volume(&m, b, 3)
	testing.expect_value(t, m.parts[1].volume, 2.0)
	montage.set_volume(&m, b, 1)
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

	montage.set_muted(&m, a, true)
	testing.expect(t, m.parts[2].muted)
	montage.set_muted(&m, a, false)
	testing.expect(t, !m.parts[2].muted)

	montage.set_label(&m, a, "Ace")
	expect_labels(t, m, {"C", "B (copy)", "Ace"})

	before := m.revision
	montage.set_label(&m, a, "Ace")
	montage.set_muted(&m, a, false)
	montage.set_speed(&m, a, m.parts[2].speed)
	testing.expect_value(t, m.revision, before)

	montage.clear_parts(&m)
	testing.expect_value(t, len(m.parts), 0)
	testing.expect(t, m.revision != before)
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
	before := m.revision

	testing.expect(t, !montage.split_at(&m, 0.01), "10 ms into the first part")
	testing.expect(t, !montage.split_at(&m, 1.99), "10 ms before the first part ends")
	// 0.005 s of output at 2x is 10 ms of source.
	testing.expect(t, !montage.split_at(&m, 2.005), "10 ms into the second part")
	testing.expect(t, !montage.split_at(&m, 7), "at the very end")
	testing.expect_value(t, len(m.parts), 2)
	testing.expect_value(t, m.revision, before)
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

	testing.expect(t, montage.trim(&m, id, .Start, -1_000, 9_500, 30_000))
	testing.expect_value(t, part.start_ms, 9_500)
	before := m.revision
	testing.expect(t, !montage.trim(&m, id, .Start, -1_000, 9_500, 30_000), "a trim against the limit is no edit")
	testing.expect_value(t, part.start_ms, 9_500)
	testing.expect_value(t, m.revision, before)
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
part_spans_split_at_segment_boundaries_and_skip_gaps :: proc(t: ^testing.T) {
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

	spans := montage.part_spans(m, segments)
	defer delete(spans)
	Want :: struct {
		part:                 int,
		path:                 string,
		in_secs, length_secs: f64,
	}
	expected := []Want {
		{part = 0, path = "a.mp4", in_secs = 50, length_secs = 10},
		{part = 0, path = "b.mp4", in_secs = 0, length_secs = 9.5},
		{part = 1, path = "b.mp4", in_secs = 39.5, length_secs = 10},
		{part = 3, path = "c.mp4", in_secs = 59, length_secs = 1},
	}
	if !testing.expect_value(t, len(spans), len(expected)) {
		return
	}
	for s, i in spans {
		got := Want{s.part, s.span.segment.path, s.span.in_secs, s.span.length_secs}
		testing.expectf(t, got == expected[i], "span %d: got %v, expected %v", i, got, expected[i])
	}
}

@(test)
montage_json_round_trips_tracks_and_clips :: proc(t: ^testing.T) {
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
	montage.set_volume(&saved, montage.CLIP_AUDIO_ID, 1.25)
	montage.set_muted(&saved, montage.CLIP_AUDIO_ID, true)
	first := montage.add_part(&saved, 1_700_000_000_000, 1_700_000_004_000, "R1 (0:04)")
	second := montage.add_part(&saved, 1_700_000_010_000, 1_700_000_020_000, "日本")
	montage.set_speed(&saved, second, 2)
	montage.set_muted(&saved, second, true)
	montage.set_volume(&saved, second, 0.4)
	montage.remove_part(&saved, first)
	third := montage.add_part(&saved, 1_700_000_030_000, 1_700_000_031_000, "last")
	song := montage.Audio_Source{serve_name = "uuid_a b.mp3"}
	music := montage.add_track(&saved)
	montage.set_volume(&saved, music, 0.7)
	montage.set_muted(&saved, music, true)
	clip := montage.add_audio_clip(&saved, music, song, 1.5, 15, 4, 200)
	montage.set_volume(&saved, clip, 0.6)
	montage.set_audio_fades(&saved, clip, 0.5, 1)
	_ = montage.add_track(&saved)

	if !testing.expect(t, montage.montage_save(saved, path), "save failed") {
		return
	}
	temp_path := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	testing.expect(t, !os.exists(temp_path), "the temporary file must be gone")
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	testing.expect_value(t, read_err, nil)
	testing.expect(t, strings.contains(string(data), `"serve_name"`))
	testing.expect(t, !strings.contains(string(data), `"path"`) && !strings.contains(string(data), `"filename"`))

	loaded: montage.Montage
	montage.montage_init(&loaded)
	defer montage.montage_destroy(&loaded)
	montage.montage_load(&loaded, path)
	testing.expect_value(t, loaded.revision, 0)
	testing.expect_value(t, loaded.title, saved.title)
	testing.expect_value(t, loaded.clip_volume, 1.25)
	testing.expect(t, loaded.clip_muted)
	testing.expect_value(t, loaded.next_id, saved.next_id)
	if testing.expect_value(t, len(loaded.parts), 2) {
		for part, i in saved.parts {
			testing.expectf(t, loaded.parts[i] == part, "part %d: got %v, expected %v", i, loaded.parts[i], part)
		}
		testing.expect_value(t, loaded.parts[0].id, second)
		testing.expect_value(t, loaded.parts[1].id, third)
	}
	if testing.expect_value(t, len(loaded.tracks), 2) {
		for track, i in saved.tracks {
			got := loaded.tracks[i]
			testing.expect(t, got.id == track.id && got.name == track.name && got.muted == track.muted)
			testing.expect_value(t, got.volume, track.volume)
			if !testing.expect_value(t, len(got.clips), len(track.clips)) {
				continue
			}
			for c, j in track.clips {
				testing.expectf(t, got.clips[j] == c, "clip %d: got %v, expected %v", j, got.clips[j], c)
			}
		}
	}
	fresh := montage.add_part(&loaded, 0, 1_000, "new")
	testing.expect(t, fresh > second && fresh > third && fresh > clip, "new ids never repeat loaded ones")
}

@(test)
version_1_music_becomes_an_audio_track :: proc(t: ^testing.T) {
	dir, dir_err := os.make_directory_temp("", "clipmos_montage_test_*", context.allocator)
	if !testing.expect(t, dir_err == nil, "could not create a temp dir") {
		return
	}
	defer delete(dir)
	defer os.remove_all(dir)
	path, _ := os.join_path({dir, "montage.json"}, context.temp_allocator)
	text := `{"next_id": 3, "title": "old", "clip_volume": 1, "music_volume": 0.6, "music_offset_secs": 15,
		"music": {"path": "C:\\Music\\a.mp3", "filename": "a.mp3", "serve_name": "uuid_a.mp3"},
		"parts": [{"id": 1, "label": "a", "start_ms": 0, "end_ms": 4000, "speed": 2, "muted": false},
		{"id": 2, "label": "b", "start_ms": 10000, "end_ms": 13000, "speed": 1, "muted": true}]}`
	testing.expect(t, os.write_entire_file(path, text) == nil)

	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	montage.montage_load(&m, path)
	expect_labels(t, m, {"a", "b"})
	for part in m.parts {
		testing.expect_value(t, part.volume, 1.0)
	}
	if !testing.expect_value(t, len(m.tracks), 1) || !testing.expect_value(t, len(m.tracks[0].clips), 1) {
		return
	}
	track := m.tracks[0]
	testing.expect_value(t, track.name, "Music")
	testing.expect_value(t, track.volume, 1.0)
	c := track.clips[0]
	testing.expect_value(t, c.source.serve_name, "uuid_a.mp3")
	testing.expect_value(t, c.at_secs, 0.0)
	testing.expect_value(t, c.in_secs, 15.0)
	testing.expect_value(t, c.length_secs, 5.0)
	testing.expect_value(t, c.volume, 0.6)
	ids := []u64{m.parts[0].id, m.parts[1].id, track.id, c.id}
	for id, i in ids {
		for other in ids[i + 1:] {
			testing.expect(t, id != other, "every id is unique")
		}
	}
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
	testing.expect_value(t, len(m.tracks), 0)
	expect_labels(t, m, {"a", "b"})
	if len(m.parts) == 2 {
		testing.expect_value(t, m.parts[0].id, 5)
		testing.expect_value(t, m.parts[0].speed, 16.0)
		testing.expect_value(t, m.parts[1].id, 8)
		testing.expect(t, m.parts[1].muted)
	}
	testing.expect_value(t, m.next_id, 9)
}

@(test)
audio_clips_place_without_overlapping :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	song := montage.Audio_Source{serve_name = "u_song.mp3"}
	hit := montage.Audio_Source{serve_name = "u_hit.wav"}

	// The first clip makes a track; one that would overlap goes on a new track below.
	first := montage.place_audio_clip(&m, song, 2, 10, 0)
	testing.expect_value(t, len(m.tracks), 1)
	testing.expect_value(t, m.tracks[0].name, "Audio 1")
	second := montage.place_audio_clip(&m, hit, 5, 1, 0.5)
	testing.expect_value(t, len(m.tracks), 2)
	testing.expect_value(t, m.tracks[1].clips[0].length_secs, 0.5)
	// One that fits after the first goes on the first track.
	third := montage.place_audio_clip(&m, hit, 12, 0.5, 0.5)
	testing.expect_value(t, len(m.tracks[0].clips), 2)
	testing.expect(t, first != 0 && second != 0 && third != 0)
	testing.expect_value(t, montage.place_audio_clip(&m, hit, 0, 0.05, 0), 0)

	// Moving onto an occupied stretch lands in the nearest free place: after the third clip, which is
	// nearer than the space before the first.
	top := m.tracks[0].id
	testing.expect(t, montage.move_audio_clip(&m, second, top, 11))
	ti, ci, ok := montage.find_audio_clip(m, second)
	testing.expect(t, ok && ti == 0 && ci == 2)
	testing.expect_value(t, m.tracks[0].clips[2].at_secs, 12.5)
	testing.expect_value(t, len(m.tracks[1].clips), 0)
	testing.expect(t, !montage.move_audio_clip(&m, second, top, 11.5), "a clip already there stays")
	testing.expect(t, montage.audio_fits(m.tracks[0], 0, 0, 2))
	testing.expect(t, !montage.audio_fits(m.tracks[0], 0, 1, 2))
	testing.expect(t, montage.audio_fits(m.tracks[0], first, 1, 2), "a clip never blocks itself")

	index, found := montage.audio_clip_at(m.tracks[0], 12.7)
	testing.expect(t, found && m.tracks[0].clips[index].id == second)
	_, found = montage.audio_clip_at(m.tracks[0], 1)
	testing.expect(t, !found)
	index, found = montage.audio_clip_after(m.tracks[0], 3)
	testing.expect(t, found && m.tracks[0].clips[index].id == third)

	// Tracks move, mute and go away with their clips.
	extra := m.tracks[1].id
	testing.expect(t, montage.move_track(&m, extra, -1))
	testing.expect_value(t, m.tracks[0].id, extra)
	testing.expect_value(t, montage.add_track(&m), m.tracks[2].id)
	testing.expect_value(t, m.tracks[2].name, "Audio 3")
	testing.expect(t, montage.remove_track(&m, top))
	_, _, ok = montage.find_audio_clip(m, first)
	testing.expect(t, !ok)
}

@(test)
audio_clip_trims_splits_and_fades :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	song := montage.Audio_Source{serve_name = "u_song.mp3"}
	track := montage.add_track(&m)
	before := montage.add_audio_clip(&m, track, song, 0, 0, 2, 0)
	id := montage.add_audio_clip(&m, track, song, 5, 10, 10, 30)
	after := montage.add_audio_clip(&m, track, song, 20, 0, 3, 0)
	clip :: proc(m: montage.Montage, id: u64) -> montage.Audio_Clip {
		ti, ci, _ := montage.find_audio_clip(m, id)
		return m.tracks[ti].clips[ci]
	}

	// The start moves the in point with it, stops at the neighbour before, and keeps the audio in place.
	montage.trim_audio_clip(&m, id, .Start, 7)
	c := clip(m, id)
	testing.expect(t, c.at_secs == 7 && c.in_secs == 12 && c.length_secs == 8)
	montage.trim_audio_clip(&m, id, .Start, 1)
	c = clip(m, id)
	testing.expect(t, c.at_secs == 2 && c.in_secs == 7 && c.length_secs == 13)
	// The end stops at the next clip, and at the end of the file once that is known.
	montage.trim_audio_clip(&m, id, .End, 40)
	testing.expect_value(t, montage.audio_clip_end(clip(m, id)), 20.0)
	montage.set_audio_file_secs(&m, "u_song.mp3", 12)
	c = clip(m, id)
	testing.expect(t, c.file_secs == 12 && c.length_secs == 5, "the clip shrinks to the file's end")
	testing.expect_value(t, clip(m, after).length_secs, 3.0)
	montage.trim_audio_clip(&m, id, .End, 0)
	testing.expect(t, abs(clip(m, id).length_secs - montage.MIN_AUDIO_SECS) < 1e-9)
	montage.trim_audio_clip(&m, id, .End, 6)

	// Fades stay inside the clip and shape its gain.
	montage.set_audio_fades(&m, id, 1, 10)
	c = clip(m, id)
	testing.expect(t, c.fade_in_secs == 1 && c.fade_out_secs == 3, "the fade out takes what the fade in leaves")
	testing.expect_value(t, montage.audio_fade_gain(c, 2.5), 0.5)
	testing.expect_value(t, montage.audio_fade_gain(c, 4.5), 0.5)
	testing.expect_value(t, montage.audio_fade_gain(c, 3), 1.0)
	testing.expect_value(t, montage.audio_fade_gain(c, 7), 0.0)

	// A split keeps the audio where it was, the fade in on the left and the fade out on the right.
	right := montage.split_audio_clip(&m, id, 3.5)
	testing.expect(t, right != 0)
	l, r := clip(m, id), clip(m, right)
	testing.expect(t, l.at_secs == 2 && l.length_secs == 1.5 && l.fade_in_secs == 1 && l.fade_out_secs == 0)
	testing.expect(t, r.at_secs == 3.5 && r.in_secs == 8.5 && r.length_secs == 2.5)
	testing.expect(t, r.fade_in_secs == 0 && r.fade_out_secs == 2.5)
	testing.expect_value(t, montage.split_audio_clip(&m, id, 2.05), 0)

	copied := montage.duplicate_audio_clip(&m, right)
	testing.expect_value(t, clip(m, copied).at_secs, 6.0)
	testing.expect(t, montage.uses_audio_source(m, "u_song.mp3"))
	montage.remove_audio_source(&m, "u_song.mp3")
	testing.expect(t, !montage.uses_audio_source(m, "u_song.mp3"))
	testing.expect_value(t, len(m.tracks[0].clips), 0)
	testing.expect(t, !montage.remove_audio_clip(&m, before))
}

@(test)
montage_clone_is_deep :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	part := montage.add_part(&m, 0, 4_000, "a")
	track := montage.add_track(&m)
	song := montage.Audio_Source{serve_name = "u_song.mp3"}
	clip := montage.add_audio_clip(&m, track, song, 0, 0, 3, 0)

	copy := montage.montage_clone(m)
	montage.set_label(&m, part, "changed")
	montage.trim_audio_clip(&m, clip, .End, 1)
	montage.remove_track(&m, track)
	testing.expect_value(t, copy.parts[0].label, "a")
	if testing.expect_value(t, len(copy.tracks), 1) {
		testing.expect_value(t, copy.tracks[0].clips[0].length_secs, 3.0)
		testing.expect_value(t, copy.tracks[0].clips[0].source.serve_name, "u_song.mp3")
	}
	montage.montage_destroy(&copy)
}

@(test)
volume_and_mute_go_to_what_the_id_names :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	part := montage.add_part(&m, 0, 2_000, "A")
	track := montage.add_track(&m)
	song := montage.Audio_Source{serve_name = "u_song.mp3"}
	clip := montage.add_audio_clip(&m, track, song, 0, 0, 1, 0)

	montage.set_volume(&m, part, 9)
	montage.set_volume(&m, clip, 9)
	montage.set_volume(&m, track, 9)
	montage.set_volume(&m, montage.CLIP_AUDIO_ID, 9)
	testing.expect_value(t, m.parts[0].volume, montage.PART_VOLUME_MAX)
	testing.expect_value(t, m.tracks[0].clips[0].volume, montage.AUDIO_VOLUME_MAX)
	testing.expect_value(t, m.tracks[0].volume, montage.TRACK_VOLUME_MAX)
	testing.expect_value(t, m.clip_volume, montage.CLIP_VOLUME_MAX)

	montage.set_muted(&m, part, true)
	montage.set_muted(&m, track, true)
	montage.set_muted(&m, montage.CLIP_AUDIO_ID, true)
	testing.expect(t, m.parts[0].muted && m.tracks[0].muted && m.clip_muted)

	// An audio clip has no mute, and an unknown id or a value that is not a number changes nothing.
	before := m.revision
	montage.set_muted(&m, clip, false)
	montage.set_volume(&m, 999, 0.5)
	nan := 0.0
	montage.set_volume(&m, part, nan / nan)
	testing.expect_value(t, m.revision, before)
}

@(test)
edit_points_leave_out_what_the_edit_moves :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	_ = montage.add_part(&m, 0, 2_000, "A")
	b := montage.add_part(&m, 10_000, 13_000, "B")
	_ = montage.add_part(&m, 20_000, 21_000, "C")
	track := montage.add_track(&m)
	song := montage.Audio_Source{serve_name = "u_song.mp3"}
	clip := montage.add_audio_clip(&m, track, song, 1, 0, 0.5, 0)

	sum :: proc(points: [dynamic]f64) -> (total: f64) {
		for p in points {total += p}
		return
	}
	// Start, end, the part starts 0, 2 and 5, and the clip's edges 1 and 1.5.
	all := montage.edit_points(m, allocator = context.temp_allocator)
	testing.expect_value(t, len(all), 7)
	testing.expect_value(t, sum(all), 0 + 6 + 0 + 2 + 5 + 1 + 1.5)
	// Editing B moves the start of C after it; B's own start stays.
	part_edit := montage.edit_points(m, b, context.temp_allocator)
	testing.expect_value(t, sum(part_edit), 0 + 6 + 0 + 2 + 1 + 1.5)
	clip_edit := montage.edit_points(m, clip, context.temp_allocator)
	testing.expect_value(t, sum(clip_edit), 0 + 6 + 0 + 2 + 5)
}

@(test)
old_audio_sources_load_as_portable_library_names :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "clipmos_montage_migrate_*", context.allocator)
	if !testing.expect_value(t, err, nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	path, _ := os.join_path({dir, "montage.json"}, context.temp_allocator)
	cases := []struct {
		json: string,
		names: []string,
	} {
		{
			`{"music": {"path": "C:\\old-data\\audio_cache\\uuid_song.mp3", "filename": "song.mp3"}}`,
			{"uuid_song.mp3"},
		},
		{
			`{"music": {"filename": "C:\\old-data\\uuid_song.mp3"}}`,
			{"uuid_song.mp3"},
		},
		{
			`{"version": 2, "tracks": [{"id": 1, "volume": 1, "clips": [
				{"id": 2, "length_secs": 1, "source": {
					"path": "C:\\old-data\\audio_cache\\uuid_song.mp3", "filename": "song.mp3"}},
				{"id": 3, "at_secs": 1, "length_secs": 1, "source": {"filename": "uuid_hit.wav"}},
				{"id": 4, "at_secs": 2, "length_secs": 1, "source": {"serve_name": "uuid_only.mp3"}},
				{"id": 5, "at_secs": 3, "length_secs": 1, "source": {}}
			]}]}`,
			{"uuid_song.mp3", "uuid_hit.wav", "uuid_only.mp3"},
		},
	}
	for c in cases {
		if !testing.expect_value(t, os.write_entire_file(path, c.json), nil) {continue}
		m: montage.Montage
		montage.montage_init(&m)
		defer montage.montage_destroy(&m)
		montage.montage_load(&m, path)
		if !testing.expect_value(t, len(m.tracks), 1) {continue}
		if !testing.expect_value(t, len(m.tracks[0].clips), len(c.names)) {continue}
		for name, i in c.names {
			testing.expect_value(t, m.tracks[0].clips[i].source.serve_name, name)
		}
		if !testing.expect(t, montage.montage_save(m, path)) {continue}
		reloaded: montage.Montage
		montage.montage_init(&reloaded)
		defer montage.montage_destroy(&reloaded)
		montage.montage_load(&reloaded, path)
		if !testing.expect_value(t, len(reloaded.tracks), 1) {continue}
		if !testing.expect_value(t, len(reloaded.tracks[0].clips), len(c.names)) {continue}
		for name, i in c.names {
			testing.expect_value(t, reloaded.tracks[0].clips[i].source.serve_name, name)
		}
	}
}
