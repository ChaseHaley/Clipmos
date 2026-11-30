#+build windows
package editor_headless_test

import "core:fmt"
import "core:os"
import "core:testing"
import "clipmos:montage"
import "clipmos:mpv"
import app "../../src"
import "../support/footage"
import "../support/harness"

// The Editor preview plays across cuts in long-GOP footage (a keyframe every 250 frames, as OBS records).
// Each check seeks paused just before a boundary, then plays through it without losing the preview. Waits
// follow the visible playhead and rendered image, not player-slot flags or wall-clock playback speed.

// One 20 s segment with a tone and a keyframe only every 250 frames.
@(private = "file")
FOOTAGE :: footage.Spec {
	segments = 1,
	secs     = 20,
	fps      = 30,
	tone     = true,
	keyint   = 250,
}
// Each part's source length.
@(private = "file")
PART_MS :: 2000
// How far before a boundary (output seconds) each check starts playing.
@(private = "file")
LEAD_SECS :: 0.3

@(test)
editor_preview_plays_across_part_boundaries :: proc(t: ^testing.T) {
	harness.run(t, run)
}

// What a check waits for: the boundary, whether its preview lost its picture, and the reported volumes.
@(private = "file")
Watch :: struct {
	next:                   int,
	lost_frame:             bool,
	want_video, want_audio: f64,
}

@(private = "file")
run :: proc(t: ^testing.T, h: ^harness.Rig) {
	media, made := footage.segments(t, FOOTAGE, footage.now_ms() - 10 * 60 * 1000)
	if !made {return}
	defer delete(media)
	if !harness.start(h) || !harness.load_buffer(h, media, 1) {return}
	a := h.app
	segments := app.services_segments(a)

	// Three parts, each starting seconds after the keyframe before it, one of them slowed down.
	Spec :: struct {
		offset_ms: i64,
		speed:     f64,
	}
	specs := [?]Spec{{3200, 1}, {5100, 0.5}, {3200, 1}}
	for spec in specs {
		start := segments[0].start_ms + spec.offset_ms
		id := montage.add_part(&a.montage, start, start + PART_MS, "part")
		montage.set_speed(&a.montage, id, spec.speed)
	}
	app.app_set_mode(a, .Editor)
	if !testing.expect(t, harness.wait(h, shows_frame), "the preview showed no frame") {return}

	w: Watch
	for b in 0 ..< len(specs) - 1 {
		w.next = b + 1
		boundary := montage.out_of_part(a.montage, w.next)
		app.editor_seek(a, boundary - LEAD_SECS, true)
		if !testing.expectf(t, harness.wait_with(h, &w, before_boundary),
			   "boundary %d: the paused preview never showed part %d", w.next, w.next) {return}
		app.editor_toggle_play(a)
		crossed := harness.wait_with(h, &w, taken_over)
		app.editor_set_playing(a, false)
		if !testing.expectf(t, crossed, "boundary %d: part %d never took over (at %.3f of %.3f)",
			w.next, w.next + 1, a.editor.out_secs, boundary) {return}
		testing.expectf(t, a.editor.out_secs >= boundary, "boundary %d: the playhead is at %.3f, before %.3f",
			w.next, a.editor.out_secs, boundary)
		testing.expect(t, !w.lost_frame, "the preview lost its picture while crossing the cut")
	}

	check_master_volume(h, &w)
	check_popup_escape(h)

	// The last part plays to the end of the montage and stops there.
	total := montage.total_out_secs(a.montage)
	app.editor_seek(a, total - LEAD_SECS, true)
	if !testing.expect(t, harness.wait(h, shows_frame), "the last part never showed") {return}
	app.editor_toggle_play(a)
	testing.expect(t, harness.wait(h, stopped), "the montage never finished playing")
	testing.expectf(t, a.editor.out_secs == total, "stopped at %.3f of %.3f", a.editor.out_secs, total)
}

// In the Editor, Escape closes an open popup (here the topbar's Filter popup) and keeps the selection; the next
// Escape clears the selection.
@(private = "file")
check_popup_escape :: proc(h: ^harness.Rig) {
	t, a := h.t, h.app
	part := a.montage.parts[0].id
	app.editor_select(a, part)
	filter := app.id_of("topbar.filter")
	app.popup_open(a, filter)
	harness.pump(h, 2)
	if !testing.expect(t, app.popup_is_open(a, filter), "the Filter popup did not open in the Editor") {return}
	harness.key(h, .Escape)
	testing.expect(t, !app.popup_is_open(a, filter), "Escape left the Filter popup open in the Editor")
	selected, kept := app.editor_selected_part(a)
	testing.expect(t, kept && selected.id == part, "Escape on the popup lost the selection")
	harness.key(h, .Escape)
	_, still := app.editor_selected_part(a)
	testing.expect(t, !still, "the second Escape kept the selection")
}

// Master volume scales the preview's reported video and audio levels, before and after a cut; muting
// silences both. The montage's own levels, which export uses, stay as they were.
@(private = "file")
check_master_volume :: proc(h: ^harness.Rig, w: ^Watch) {
	t, a := h.t, h.app
	// Not in the temp allocator, which every turn of the app's loop frees.
	if !testing.expect_value(t, os.make_directory_all(a.paths.audio_cache_dir), nil) {return}
	music, _ := os.join_path({a.paths.audio_cache_dir, "music.m4a"}, context.allocator)
	defer delete(music)
	tone := "sine=frequency=330:sample_rate=48000"
	if !footage.ffmpeg(t, "-f", "lavfi", "-i", tone, "-t", "10", "-c:a", "aac", music) {return}
	source := montage.Audio_Source{serve_name = "music.m4a"}
	track := montage.add_track(&a.montage)
	montage.add_audio_clip(&a.montage, track, source, 0, 0, 10, 10)
	montage.set_volume(&a.montage, track, 0.5)
	montage.set_volume(&a.montage, montage.CLIP_AUDIO_ID, 0.8)
	w.next = 1
	app.editor_seek(a, montage.out_of_part(a.montage, w.next) - LEAD_SECS, true)
	shown := harness.wait_with(h, w, before_boundary)
	if !testing.expect(t, shown, "master volume: the first part never showed") {return}

	app.volume_set_level(a, .Editor_Master, 50)
	w.want_video, w.want_audio = 40, 25
	testing.expectf(t, harness.wait_with(h, w, levels_applied), "master 50%%: video %v, audio %.1f",
		video_volumes(a), audio_volume(a))
	app.editor_toggle_play(a)
	crossed := harness.wait_with(h, w, taken_over)
	app.editor_set_playing(a, false)
	if !testing.expect(t, crossed, "master volume: the second part never took over") {return}
	testing.expectf(t, harness.wait_with(h, w, levels_applied), "after the cut: video %v, audio %.1f",
		video_volumes(a), audio_volume(a))

	app.volume_set_muted(a, .Editor_Master, true)
	w.want_video, w.want_audio = 0, 0
	testing.expectf(t, harness.wait_with(h, w, levels_applied), "muted: video %v, audio %.1f", video_volumes(a),
		audio_volume(a))
	app.volume_set_muted(a, .Editor_Master, false)
	app.volume_set_level(a, .Editor_Master, 100)
	audio := a.montage.tracks[0]
	testing.expect(t, a.montage.clip_volume == 0.8 && audio.volume == 0.5 && audio.clips[0].volume == 1,
		"the master volume changed the montage's own levels")

	check_audio_clip_start(h, w, source)
}

// Where the clip check_audio_clip_start adds starts in output time, and where in its file it starts.
@(private = "file")
LATE_AT :: 1.0
@(private = "file")
LATE_IN :: 2.0

// A late audio clip stays silent before its start, then plays at the file position its timeline time maps
// to. Its distinct duration lets the test identify the source mpv reports, not an internal track id.
@(private = "file")
check_audio_clip_start :: proc(h: ^harness.Rig, w: ^Watch, source: montage.Audio_Source) {
	t, a := h.t, h.app
	path, _ := os.join_path({a.paths.audio_cache_dir, "late.m4a"}, context.allocator)
	defer delete(path)
	original, _ := os.join_path({a.paths.audio_cache_dir, source.serve_name}, context.temp_allocator)
	if !footage.ffmpeg(t, "-i", original, "-t", "6", "-c", "copy", path) {return}
	late_source := montage.Audio_Source{serve_name = "late.m4a"}
	late := montage.add_track(&a.montage)
	testing.expect(t, montage.add_audio_clip(&a.montage, late, late_source, LATE_AT, LATE_IN, 3, 6) != 0,
		"the late audio clip was not added")
	app.editor_seek(a, LATE_AT - 0.5, true)
	if !testing.expect(t, harness.wait(h, video_settled), "the preview never settled before the audio clip") {
		return
	}
	p := audio_player(a, 6)
	testing.expect(t, p == nil || p.state.paused, "the late audio clip played before its start")
	app.editor_toggle_play(a)
	started := harness.wait_with(h, w, late_playing)
	app.editor_set_playing(a, false)
	testing.expectf(t, started, "the audio clip never played in step: at %.3f, %v", a.editor.out_secs,
		late_state(a))
}

// Loaded video and the music file's audio play at the volumes `w` wants.
@(private = "file")
levels_applied :: proc(a: ^app.App, w: ^Watch) -> bool {
	volumes := video_volumes(a)
	if len(volumes) == 0 || abs(audio_volume(a) - w.want_audio) >= 0.01 {return false}
	for v in volumes {
		if abs(v - w.want_video) >= 0.01 {return false}
	}
	return true
}

// The volumes mpv reports for loaded video sources; frame scratch.
@(private = "file")
video_volumes :: proc(a: ^app.App) -> []f64 {
	volumes := make([dynamic]f64, context.temp_allocator)
	for p in harness.editor_players(a, .Render) {
		if p.state.loaded {append(&volumes, mpv_volume(p))}
	}
	return volumes[:]
}

// The volume mpv reports for the music file, or -1 while it is not loaded.
@(private = "file")
audio_volume :: proc(a: ^app.App) -> f64 {
	p := audio_player(a, 10)
	if p == nil {return -1}
	return mpv_volume(p)
}

// The audio fixture identified by mpv's reported duration: 10 s for music and 6 s for the late source.
@(private = "file")
audio_player :: proc(a: ^app.App, secs: f64) -> ^mpv.Player {
	for p in harness.editor_players(a, .Audio) {
		duration, known := harness.property(p, "duration")
		if p.state.loaded && known && abs(duration - secs) < 0.1 {return p}
	}
	return nil
}

@(private = "file")
late_state :: proc(a: ^app.App) -> string {
	p := audio_player(a, 6)
	if p == nil {return "no loaded audio"}
	return fmt.tprintf("paused %v, busy %v, at %.3f", p.state.paused, mpv.player_busy(p), p.state.time_pos)
}

// The late clip plays, well into it, at the file position the output time maps to.
@(private = "file")
late_playing :: proc(a: ^app.App, _: ^Watch) -> bool {
	p := audio_player(a, 6)
	out := a.editor.out_secs
	if p == nil || out < LATE_AT + 0.2 {return false}
	want := LATE_IN + (out - LATE_AT)
	return !p.state.paused && !mpv.player_busy(p) && abs(p.state.time_pos - want) < 0.25
}

// The preview draws a frame of the part under the playhead.
@(private = "file")
shows_frame :: proc(a: ^app.App) -> bool {
	_, _, ok := app.editor_video_image(a)
	return ok
}

// A frame is shown after all the video sources mpv reports have settled.
@(private = "file")
video_settled :: proc(a: ^app.App) -> bool {
	if !shows_frame(a) {return false}
	loaded := false
	for p in harness.editor_players(a, .Render) {
		if mpv.player_busy(p) {return false}
		loaded ||= p.state.loaded
	}
	return loaded
}

@(private = "file")
before_boundary :: proc(a: ^app.App, w: ^Watch) -> bool {
	return video_settled(a) && a.editor.out_secs < montage.out_of_part(a.montage, w.next)
}

// Observe every loop turn through the cut; advance into the following part, not just to its boundary.
@(private = "file")
taken_over :: proc(a: ^app.App, w: ^Watch) -> bool {
	w.lost_frame ||= !shows_frame(a)
	return a.editor.out_secs >= montage.out_of_part(a.montage, w.next) + 0.15
}

@(private = "file")
stopped :: proc(a: ^app.App) -> bool {
	return !app.editor_playing(a)
}

// The volume mpv plays `p` at now.
@(private = "file")
mpv_volume :: proc(p: ^mpv.Player) -> f64 {
	volume, ok := harness.property(p, "volume")
	return volume if ok else -1
}
