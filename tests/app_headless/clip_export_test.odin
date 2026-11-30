#+build windows
package app_headless_test

import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import app "../../src"
import "../support/footage"
import "../support/harness"

// Ctrl+S in the Buffer opens the quality popup (captured as export_quality), and Enter exports the clip range
// alone at the highlighted Original, though the Editor holds clips: the Editor exports its own.
@(test)
ctrl_s_saves_the_clip :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		if !start_scene(h) {return}
		a := h.app
		harness.key(h, .S, {.Control})
		opened := app.export_quality_showing(a, .Clip, .Save)
		if !testing.expect(t, opened, "Ctrl+S did not open the quality popup") {return}
		harness.capture(h, "export_quality")
		harness.key(h, .Enter)
		testing.expect(t, !app.export_quality_showing(a, .Clip, .Save), "Enter left the quality popup open")
		idle :: proc(a: ^app.App) -> bool {return !app.jobs_busy(a)}
		if !testing.expect(t, harness.wait(h, idle, 60 * time.Second), "the export never finished") {return}
		files, _ := os.read_all_directory_by_path(a.config.clips_dir, context.temp_allocator)
		saved := len(files) == 1 && strings.has_suffix(files[0].name, "_clip.mp4")
		testing.expectf(t, saved, "the clips folder holds %v", files)
	})
}

// Three 15 s segments without sound.
@(private = "file")
LONG_FOOTAGE :: footage.Spec {
	segments = 3,
	secs     = 15,
	fps      = 30,
}

/*
With the clipboard limit at 1 MB, a 45 s clip cannot be copied at a watchable bitrate at any quality: the Copy
popup greys every quality out (captured as copy_too_long), Enter copies nothing and Escape closes it; the
clipboard is left alone.
*/
@(test)
copy_refuses_a_clip_too_long_for_the_clipboard :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {
		media, made := footage.segments(t, LONG_FOOTAGE, footage.now_ms() - BUFFER_AGE_MS)
		if !made {return}
		defer delete(media)
		if !harness.start(h) || !harness.load_buffer(h, media, LONG_FOOTAGE.segments) {return}
		a := h.app
		segments := app.services_segments(a)
		app.buffer_action_run(a, .Start_Clip, segments[0].start_ms)
		app.buffer_action_run(a, .End_Clip, segments[len(segments) - 1].end_ms)
		app.services_set_setting(a, .Copy_Limit_Mb, 1)
		harness.pump(h, 2)
		harness.key(h, .C, {.Control})
		if !testing.expect(t, app.export_quality_showing(a, .Clip, .Copy), "Ctrl+C did not open the Copy popup") {
			return
		}
		harness.key(h, .Enter)
		harness.key(h, .Arrow_Down)
		harness.key(h, .Enter)
		refused := app.export_quality_showing(a, .Clip, .Copy) && !app.jobs_busy(a)
		testing.expectf(t, refused, "Enter on a quality too long to copy started a %v job", app.jobs_status(a).kind)
		harness.capture(h, "copy_too_long")
		harness.key(h, .Escape)
		testing.expect(t, !app.export_quality_showing(a, .Clip, .Copy), "Escape left the Copy popup open")
	})
}
