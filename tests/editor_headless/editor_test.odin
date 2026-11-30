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

// The Editor preview cuts between montage parts of long-GOP footage (a keyframe every 250 frames, as OBS
// records) without a seek: before the playhead reaches a boundary, the next part already waits in a player of
// its own, loaded, at its start and paused, so the cut only swaps players instead of making one player decode
// from the previous keyframe. For each boundary the test seeks (paused) to just before it, checks the next
// part is prerolled, then plays across it and checks the next part's player took over, waiting on state, not
// on wall-clock playback speed (WARP renders slowly under the test budget). On the headless platform and
// WARP.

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
editor_prerolls_the_next_part_before_each_boundary :: proc(t: ^testing.T) {
	harness.run(t, run)
}

// What the checks below wait for: the part a check crosses into, the audio tracks they add and the volumes
// the players should reach.
@(private = "file")
Watch :: struct {
	next:                   int,
	track, late:            u64,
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
		testing.expectf(t, harness.wait_with(h, &w, prerolled), "boundary %d: part %d was never prerolled", w.next,
			w.next + 1)
		app.editor_toggle_play(a)
		crossed := harness.wait_with(h, &w, taken_over)
		app.editor_set_playing(a, false)
		if !testing.expectf(t, crossed, "boundary %d: part %d never took over (at %.3f of %.3f)",
			w.next, w.next + 1, a.editor.out_secs, boundary) {return}
		testing.expectf(t, a.editor.out_secs >= boundary, "boundary %d: the playhead is at %.3f, before %.3f",
			w.next, a.editor.out_secs, boundary)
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

/*
The master volume scales the preview only: the video players and the audio track's player get the product
of the montage's levels and the master level, the prerolled next part before the cut too, muting silences
them all, and the montage's own levels (what export uses) stay as they were. Then check_audio_clip_start
runs on the same tone.
*/
@(private = "file")
check_master_volume :: proc(h: ^harness.Rig, w: ^Watch) {
	t, a := h.t, h.app
	// Not in the temp allocator, which every turn of the app's loop frees.
	music, _ := os.join_path({h.root, "music.m4a"}, context.allocator)
	defer delete(music)
	tone := "sine=frequency=330:sample_rate=48000"
	if !footage.ffmpeg(t, "-f", "lavfi", "-i", tone, "-t", "10", "-c:a", "aac", music) {return}
	source := montage.Audio_Source{path = music, filename = "music.m4a", serve_name = "music.m4a"}
	w.track = montage.add_track(&a.montage)
	montage.add_audio_clip(&a.montage, w.track, source, 0, 0, 10, 10)
	montage.set_volume(&a.montage, w.track, 0.5)
	montage.set_volume(&a.montage, montage.CLIP_AUDIO_ID, 0.8)
	w.next = 1
	app.editor_seek(a, montage.out_of_part(a.montage, w.next) - LEAD_SECS, true)
	shown := harness.wait_with(h, w, before_boundary)
	if !testing.expect(t, shown, "master volume: the first part never showed") {return}
	testing.expect(t, harness.wait_with(h, w, prerolled), "master volume: the second part was never prerolled")

	app.volume_set_level(a, .Editor_Master, 50)
	w.want_video, w.want_audio = 40, 25
	testing.expectf(t, harness.wait_with(h, w, levels_applied), "master 50%%: video %v, audio %.1f",
		video_volumes(a), audio_volume(a, w.track))
	app.editor_toggle_play(a)
	crossed := harness.wait_with(h, w, taken_over)
	app.editor_set_playing(a, false)
	if !testing.expect(t, crossed, "master volume: the second part never took over") {return}
	testing.expectf(t, harness.wait_with(h, w, levels_applied), "after the cut: video %v, audio %.1f",
		video_volumes(a), audio_volume(a, w.track))

	app.volume_set_muted(a, .Editor_Master, true)
	w.want_video, w.want_audio = 0, 0
	testing.expectf(t, harness.wait_with(h, w, levels_applied), "muted: video %v, audio %.1f", video_volumes(a),
		audio_volume(a, w.track))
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

// An audio clip starting LATE_AT into the montage: with the playhead paused half a second before it, its
// track's player waits paused with the clip's file loaded at the clip's start, and playing into the clip
// starts that player at the file position the output time maps to.
@(private = "file")
check_audio_clip_start :: proc(h: ^harness.Rig, w: ^Watch, source: montage.Audio_Source) {
	t, a := h.t, h.app
	w.late = montage.add_track(&a.montage)
	testing.expect(t, montage.add_audio_clip(&a.montage, w.late, source, LATE_AT, LATE_IN, 3, 10) != 0,
		"the late audio clip was not added")
	app.editor_seek(a, LATE_AT - 0.5, true)
	testing.expectf(t, harness.wait_with(h, w, late_preloaded), "the audio clip was never preloaded: %v",
		late_state(a, w.late))
	app.editor_toggle_play(a)
	started := harness.wait_with(h, w, late_playing)
	app.editor_set_playing(a, false)
	testing.expectf(t, started, "the audio clip never played in step: at %.3f, %v", a.editor.out_secs,
		late_state(a, w.late))
}

// Every video player holding a part, and the audio track's player, play at the volumes `w` wants.
@(private = "file")
levels_applied :: proc(a: ^app.App, w: ^Watch) -> bool {
	volumes := video_volumes(a)
	if len(volumes) == 0 || abs(audio_volume(a, w.track) - w.want_audio) >= 0.01 {return false}
	for v in volumes {
		if abs(v - w.want_video) >= 0.01 {return false}
	}
	return true
}

// The volumes mpv reports for the video players holding a part; frame scratch.
@(private = "file")
video_volumes :: proc(a: ^app.App) -> []f64 {
	volumes := make([dynamic]f64, context.temp_allocator)
	for &s in a.editor.player.slots {
		if s.held && s.player.state.loaded {append(&volumes, mpv_volume(&s.player))}
	}
	return volumes[:]
}

// The volume mpv reports for the player of the audio track with id `id`, or -1 without one.
@(private = "file")
audio_volume :: proc(a: ^app.App, id: u64) -> f64 {
	p := audio_player(a, id)
	if p == nil {return -1}
	return mpv_volume(p)
}

// The audio-only player playing the audio track with id `id`, or nil while it has none.
@(private = "file")
audio_player :: proc(a: ^app.App, id: u64) -> ^mpv.Player {
	for au in a.editor.player.audio {
		if au.track_id == id && au.ok {return &au.player}
	}
	return nil
}

// The late track's player state, for failure messages.
@(private = "file")
late_state :: proc(a: ^app.App, late: u64) -> string {
	p := audio_player(a, late)
	if p == nil {return "no player"}
	return fmt.tprintf("loaded %v, paused %v, busy %v, at %.3f", p.state.loaded, p.state.paused,
		mpv.player_busy(p), p.state.time_pos)
}

// The late clip waits before its start: loaded, paused and at its start in the file.
@(private = "file")
late_preloaded :: proc(a: ^app.App, w: ^Watch) -> bool {
	p := audio_player(a, w.late)
	if p == nil || a.editor.out_secs >= LATE_AT {return false}
	return p.state.loaded && p.state.paused && !mpv.player_busy(p) && abs(p.state.time_pos - LATE_IN) < 0.05
}

// The late clip plays, well into it, at about the file position the output time maps to.
@(private = "file")
late_playing :: proc(a: ^app.App, w: ^Watch) -> bool {
	p := audio_player(a, w.late)
	out := a.editor.out_secs
	if p == nil || out < LATE_AT + 0.2 {return false}
	want := LATE_IN + (out - LATE_AT)
	return p.state.loaded && !p.state.paused && !mpv.player_busy(p) && abs(p.state.time_pos - want) < 0.25
}

// The preview draws a frame of the part under the playhead.
@(private = "file")
shows_frame :: proc(a: ^app.App) -> bool {
	_, _, ok := app.editor_video_image(a)
	return ok
}

// The player the preview shows, or nil without one.
@(private = "file")
active_player :: proc(a: ^app.App) -> ^mpv.Player {
	ep := &a.editor.player
	if !ep.has_active {return nil}
	return &ep.slots[ep.active].player
}

// The paused preview shows the settled frame of part `w.next - 1`, just before its boundary.
@(private = "file")
before_boundary :: proc(a: ^app.App, w: ^Watch) -> bool {
	p := active_player(a)
	if p == nil || !shows_frame(a) || !p.state.loaded || mpv.player_busy(p) {return false}
	return a.editor.out_secs < montage.out_of_part(a.montage, w.next)
}

// Part `w.next` waits in another player, loaded and decoded at its start, paused and rendered once, so the
// cut needs no load, seek or first render.
@(private = "file")
prerolled :: proc(a: ^app.App, w: ^Watch) -> bool {
	ep := &a.editor.player
	for &s, i in ep.slots {
		if (ep.has_active && ep.active == i) || !s.held || s.part != w.next || !s.warm {continue}
		p := &s.player
		if p.state.loaded && !mpv.player_busy(p) && p.state.paused && abs(p.state.time_pos) <= 0.03 {return true}
	}
	return false
}

// The playhead follows the playing player, so it reaching the boundary means part `w.next` took over; a slow
// software-rendered turn may even have played on past it.
@(private = "file")
taken_over :: proc(a: ^app.App, w: ^Watch) -> bool {
	return a.editor.out_secs >= montage.out_of_part(a.montage, w.next)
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
