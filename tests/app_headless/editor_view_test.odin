#+build windows
package app_headless_test

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "clipmos:montage"
import app "../../src"
import "../support/footage"
import "../support/harness"

// Starts the scene and switches to the Editor, waiting for its preview's first frame.
@(private = "file")
start_editor :: proc(h: ^harness.Rig) -> bool {
	if !start_scene(h) {return false}
	app.app_set_mode(h.app, .Editor)
	shows :: proc(a: ^app.App) -> bool {
		_, _, ok := app.editor_video_image(a)
		return ok
	}
	return testing.expect(h.t, harness.wait(h, shows), "the editor showed no frame")
}

/*
The Editor with two audio tracks under the montage: a pulsing tone with fades in and out, selected, and a
short stretch of it on a second track. The capture waits for the waveforms of the tone and of the footage,
and the tone's clip learns the file's length without changing its own.
*/
@(test)
editor_shows_tracks_and_their_waveforms :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_editor(h) {return}
		a := h.app
		// Not in the temp allocator, which every turn of the app's loop frees.
		if !testing.expect_value(t, os.make_directory_all(a.paths.audio_cache_dir), nil) {return}
		music, _ := os.join_path({a.paths.audio_cache_dir, "pulse.m4a"}, context.allocator)
		defer delete(music)
		pulse := "aevalsrc=0.8*sin(2*PI*220*t)*abs(sin(PI*t)):s=48000:d=8"
		if !footage.ffmpeg(t, "-f", "lavfi", "-i", pulse, "-c:a", "aac", music) {return}
		source := montage.Audio_Source{serve_name = "pulse.m4a"}
		tone := montage.add_track(&a.montage)
		clip := montage.add_audio_clip(&a.montage, tone, source, 0.5, 0, 4, 0)
		montage.set_audio_fades(&a.montage, clip, 1, 1.5)
		hits := montage.add_track(&a.montage)
		_ = montage.add_audio_clip(&a.montage, hits, source, 2, 1, 1.2, 0)
		app.editor_select(a, clip)
		analysed :: proc(a: ^app.App, music: ^string) -> bool {
			secs, ok := app.waveform_file_secs(a, music^)
			if !ok || a.montage.tracks[0].clips[0].file_secs != secs {return false}
			part := a.montage.parts[0]
			peaks: [8]f32
			app.waveform_footage_columns(a, f64(part.start_ms), f64(part.end_ms), peaks[:])
			for v in peaks {
				if v <= 0 {return false}
			}
			return true
		}
		testing.expect(t, harness.wait_with(h, &music, analysed), "the waveforms were never analysed")
		c := a.montage.tracks[0].clips[0]
		testing.expectf(t, abs(c.file_secs - 8) < 0.1 && c.length_secs == 4, "the tone's clip is %v", c)
		harness.pump(h, 10)
		harness.capture(h, "editor")
	})
}

/*
The Editor's timeline by mouse and keys, as a user drives it: a click on an event marker puts the playhead on
it; a part dragged before the other reorders the Clips track (captured mid-drag as editor_drags_reorder) and
Ctrl+Z takes that back; a part's end dragged left trims it; an audio clip dragged right moves along its track,
and dragged onto the row below the last track gets a track of its own; Ctrl+Z and Ctrl+Y step through those
edits. Alt keeps the drags from snapping, so where they land follows the pointer alone.
*/
@(test)
editor_drags_reorder_trim_and_move :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_editor(h) {return}
		a := h.app
		segments := app.services_segments(a)
		if !testing.expect_value(t, os.make_directory_all(a.paths.audio_cache_dir), nil) {return}
		cached, _ := os.join_path({a.paths.audio_cache_dir, "s1.mp4"}, context.temp_allocator)
		if !testing.expect_value(t, os.copy_file(cached, segments[0].path), nil) {return}
		song := montage.Audio_Source{serve_name = "s1.mp4"}
		track := montage.add_track(&a.montage)
		audio := montage.add_audio_clip(&a.montage, track, song, 0.5, 0, 1, 0)
		harness.pump(h, 5)
		labels :: proc(a: ^app.App) -> string {
			names := make([]string, len(a.montage.parts), context.temp_allocator)
			for part, i in a.montage.parts {names[i] = part.label}
			return strings.join(names, ",", context.temp_allocator)
		}
		testing.expectf(t, labels(a) == "Round 1,3K", "the parts start as %s", labels(a))
		first, drawn := harness.control(h, "editor.block", int(a.montage.parts[0].id) * 2)
		if !testing.expect(t, drawn, "Round 1's block was not drawn") {return}
		clips_y := first.y + first.height / 2
		// The window x of montage time `secs`, from where the last frame drew the first part, which is the
		// montage's start up to the second part's; the view fits the montage again after each edit.
		x :: proc(h: ^harness.Rig, secs: f64) -> f32 {
			first, _ := harness.control(h, "editor.block", int(h.app.montage.parts[0].id) * 2)
			length := montage.out_of_part(h.app.montage, 1)
			return first.x + f32(secs / length) * first.width
		}

		// A click on Round 1's headshot marker, 2.2 s into its footage and so 1.2 s into the montage, puts the
		// playhead on the headshot.
		marker, shown := harness.control(h, fmt.tprintf("editor.event.%s", "event-3"), int(a.montage.parts[0].id))
		if testing.expect(t, shown, "the headshot's marker was not drawn") {
			harness.click(h, harness.centre(marker))
			playhead := a.editor.out_secs
			testing.expectf(t, abs(playhead - 1.2) < 0.02, "the marker click left the playhead at %.3f", playhead)
		}

		// The 3K part (2 s to 5 s) dragged by its middle to the very start drops before Round 1.
		to := [2]f32{x(h, 0.6), clips_y}
		harness.drag(h, {x(h, 3.5), clips_y}, to, {.Alt}, hold = true)
		harness.capture(h, "editor_drags_reorder")
		harness.button(h, to, false, {.Alt})
		harness.pump(h, 3)
		testing.expectf(t, labels(a) == "3K,Round 1", "after the reorder the parts are %s", labels(a))
		harness.key(h, .Z, {.Control})
		testing.expectf(t, labels(a) == "Round 1,3K", "Ctrl+Z left the parts as %s", labels(a))

		// Round 1's end (at 2 s) dragged half a second left trims half a second of its footage.
		end_before := a.montage.parts[0].end_ms
		edge := x(h, 2) - 1
		harness.drag(h, {edge, clips_y}, {x(h, 1.5) - 1, clips_y}, {.Alt})
		trimmed := end_before - a.montage.parts[0].end_ms
		testing.expectf(t, abs(trimmed - 500) <= 20, "the end trim took %d ms off, not 500", trimmed)

		// The audio clip (0.5 s to 1.5 s) dragged one second right starts at 1.5 s.
		block, found := harness.control(h, "editor.audio", int(audio))
		if !testing.expect(t, found, "the audio clip was not drawn") {return}
		track_y := block.y + block.height / 2
		harness.drag(h, {x(h, 1), track_y}, {x(h, 2), track_y}, {.Alt})
		clip := a.montage.tracks[0].clips[0]
		testing.expectf(t, abs(clip.at_secs - 1.5) < 0.02, "the moved clip starts at %.3f", clip.at_secs)
		// Dragged onto the row below the last track, it gets a new track.
		add_y := block.y + block.height + app.dp(a, app.EDITOR_LANE_GAP) + app.dp(a, app.EDITOR_ADD_ROW_H) / 2
		harness.drag(h, {x(h, 2), track_y}, {x(h, 2), add_y}, {.Alt})
		tracks := a.montage.tracks[:]
		moved := len(tracks) == 2 && len(tracks[0].clips) == 0 && len(tracks[1].clips) == 1
		testing.expectf(t, moved, "the clip did not move to a new track (%d tracks)", len(tracks))
		harness.key(h, .Z, {.Control})
		testing.expect(t, len(a.montage.tracks[0].clips) == 1, "Ctrl+Z did not bring the clip back")
		harness.key(h, .Y, {.Control})
		testing.expect(t, len(a.montage.tracks) == 2, "Ctrl+Y did not make the new track again")
		harness.pump(h, 10)
		harness.capture(h, "editor_drags")
	})
}
