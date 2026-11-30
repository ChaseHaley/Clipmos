#+build windows
package app_headless_test

import "core:testing"
import "clipmos:buffer"
import "clipmos:export"
import "clipmos:montage"
import app "../../src"

// A montage request carries the parts whose footage is still there with the speed and gain the montage
// resolves, the Clip Audio mute applied to every part, and the segments it was built from.
@(test)
montage_request_carries_covered_parts_resolved :: proc(t: ^testing.T) {
	segments := []buffer.Segment{{start_ms = 0, end_ms = 5_000}, {start_ms = 19_000, end_ms = 30_000}}
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	montage.add_part(&m, 1_000, 2_000, "a")
	pruned := montage.add_part(&m, 10_000, 11_000, "pruned")
	b := montage.add_part(&m, 20_000, 22_000, "b")
	montage.set_speed(&m, b, 8)
	montage.set_muted(&m, b, true)
	montage.set_volume(&m, pruned, 0.5)
	montage.set_volume(&m, b, 1.5)
	montage.set_volume(&m, montage.CLIP_AUDIO_ID, 0.8)

	req, skipped := app.jobs_montage_request(m, segments, `C:\clips`, `C:\audio_cache`)
	defer export.request_destroy(&req)
	testing.expect_value(t, skipped, 1)
	testing.expect_value(t, req.fallback, "montage")
	testing.expect_value(t, req.title, montage.DEFAULT_TITLE)
	testing.expect_value(t, req.dir, `C:\clips`)
	testing.expect(t, raw_data(req.segments) == raw_data(segments) && len(req.segments) == len(segments))
	if !testing.expect_value(t, len(req.parts), 2) {return}
	p0, p1 := req.parts[0], req.parts[1]
	testing.expect(t, p0.start_ms == 1_000 && p0.end_ms == 2_000)
	testing.expect(t, p0.speed == 1 && !p0.muted && p0.volume == 0.8)
	testing.expect(t, p1.start_ms == 20_000 && p1.end_ms == 22_000)
	testing.expect(t, p1.speed == 8 && p1.muted)
	testing.expect(t, abs(p1.volume - 1.2) < 1e-9)

	// Muting the Clip Audio track mutes every part.
	montage.set_muted(&m, montage.CLIP_AUDIO_ID, true)
	muted, _ := app.jobs_montage_request(m, segments, "", `C:\audio_cache`)
	defer export.request_destroy(&muted)
	for part in muted.parts {testing.expect(t, part.muted)}
}

// The audio a montage request lays under the parts follows the exported parts: the spans of parts left out
// are cut out of the clips and what follows moves up, nothing reaches past the end, and muted tracks are left
// out.
@(test)
montage_request_audio_follows_the_exported_parts :: proc(t: ^testing.T) {
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	// Three 4 s parts; the middle one was pruned, so the export is 8 s long.
	montage.add_part(&m, 0, 4_000, "a")
	montage.add_part(&m, 10_000, 14_000, "pruned")
	montage.add_part(&m, 20_000, 24_000, "c")
	song := montage.Audio_Source{serve_name = "u_song.mp3"}
	music := montage.add_track(&m)
	montage.set_volume(&m, music, 0.5)
	// 2..10 s: across the pruned part, so it is cut into two pieces.
	across := montage.add_audio_clip(&m, music, song, 2, 1, 8, 0)
	montage.set_audio_fades(&m, across, 1, 1)
	// 10..20 s: past the end of the montage, so it is cut there.
	_ = montage.add_audio_clip(&m, music, song, 10, 0, 10, 0)
	muted := montage.add_track(&m)
	_ = montage.add_audio_clip(&m, muted, song, 0, 0, 4, 0)
	montage.set_muted(&m, muted, true)

	pruned := []buffer.Segment{{start_ms = 0, end_ms = 5_000}, {start_ms = 19_000, end_ms = 25_000}}
	req, _ := app.jobs_montage_request(m, pruned, "", `C:\audio_cache`)
	defer export.request_destroy(&req)
	Want :: struct {
		at, in_secs, length, fade_in, fade_out: f64,
	}
	want := []Want{{2, 1, 2, 1, 0}, {4, 7, 2, 0, 1}, {6, 0, 2, 0, 0}}
	if !testing.expect_value(t, len(req.audio), len(want)) {return}
	for w, i in want {
		c := req.audio[i]
		testing.expectf(
			t,
			c.at_secs == w.at && c.in_secs == w.in_secs && c.length_secs == w.length &&
			c.fade_in_secs == w.fade_in && c.fade_out_secs == w.fade_out && c.volume == 0.5 &&
			c.path == `C:\audio_cache\u_song.mp3`,
			"piece %d: got %v, expected %v",
			i,
			c,
			w,
		)
	}

	// With every part there, the first clip stays whole.
	whole_segments := []buffer.Segment{{start_ms = 0, end_ms = 25_000}}
	whole, _ := app.jobs_montage_request(m, whole_segments, "", `C:\audio_cache`)
	defer export.request_destroy(&whole)
	if testing.expect(t, len(whole.audio) >= 1) {
		c := whole.audio[0]
		testing.expect(t, c.at_secs == 2 && c.length_secs == 8 && c.fade_out_secs == 1)
	}
}

// The length the Editor's Export button shows is what the export renders: the parts the buffer still covers,
// each without the gaps between its segments, at its speed.
@(test)
montage_export_length_counts_what_the_export_renders :: proc(t: ^testing.T) {
	segment :: proc(start_ms, end_ms: i64) -> buffer.Segment {
		return {start_ms = start_ms, end_ms = end_ms, duration_secs = f64(end_ms - start_ms) / 1000}
	}
	segments := []buffer.Segment {
		segment(100_000, 160_000),
		segment(160_500, 220_500),
		segment(300_000, 360_000),
	}
	m: montage.Montage
	montage.montage_init(&m)
	defer montage.montage_destroy(&m)
	montage.add_part(&m, 150_000, 170_000, "across a and b")
	doubled := montage.add_part(&m, 200_000, 210_000, "inside b")
	montage.set_speed(&m, doubled, 2)
	montage.add_part(&m, 230_000, 240_000, "pruned")
	montage.add_part(&m, 359_000, 360_000, "end of c")

	req, _ := app.jobs_montage_request(m, segments, "", `C:\audio_cache`)
	defer export.request_destroy(&req)
	// 19.5 s across the 500 ms split gap, 10 s at double speed, the pruned part left out, then 1 s.
	secs, _ := export.measure(req)
	testing.expect_value(t, secs, 19.5 + 5 + 1)
}
