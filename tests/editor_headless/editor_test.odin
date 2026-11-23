#+build windows
package editor_headless_test

import "core:fmt"
import "core:log"
import "core:os"
import w "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"
import "clipmos:buffer"
import "clipmos:config"
import "clipmos:montage"
import app "../../src"

// The Editor preview cuts between montage parts of long-GOP footage (a keyframe every 250 frames, as OBS
// records) without a seek: before the playhead reaches a boundary, the next part already waits in a player of
// its own, loaded, at its start and paused, so the cut only swaps players instead of making one player decode
// from the previous keyframe. For each boundary the test seeks (paused) to just before it, checks the next
// part is prerolled, then plays across it and checks the next part's player took over, waiting on state, not
// on wall-clock playback speed (WARP renders slowly under the test budget). On the headless platform and
// WARP; without ffmpeg the test logs and passes.

foreign import kernel32 "system:kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	SetFileTime :: proc(file: w.HANDLE, creation, last_access, last_write: ^w.FILETIME) -> w.BOOL ---
}

@(private = "file")
SEGMENT_SECS :: 20
// Each part's source length.
@(private = "file")
PART_MS :: 2000
// How far before a boundary (output seconds) each check starts playing.
@(private = "file")
LEAD_SECS :: 0.3
// How long a state may take to arrive: generous, since WARP renders slowly under the test budget.
@(private = "file")
WAIT :: 60 * time.Second

@(test)
editor_prerolls_the_next_part_before_each_boundary :: proc(t: ^testing.T) {
	root, temp_error := os.make_directory_temp("", "clipmos-editor-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(root)
	defer {_ = os.remove_all(root)}
	media, _ := os.join_path({root, "media"}, context.allocator)
	defer delete(media)
	if !make_segment(t, media) {
		log.info("ffmpeg is unavailable: the editor test needs footage and is skipped")
		return
	}
	// mpv's Direct3D 11 setup throws and catches C++ exceptions, which stop a test on its own thread, so the
	// app runs on a thread of its own (see tests/mpv_headless).
	worker := thread.create_and_start_with_poly_data3(t, root, media, run, context)
	thread.join(worker)
	thread.destroy(worker)
}

@(private = "file")
run :: proc(t: ^testing.T, root, media: string) {
	data, _ := os.join_path({root, "data"}, context.temp_allocator)
	videos, _ := os.join_path({root, "videos"}, context.temp_allocator)
	a := new(app.App)
	defer free(a)
	started := app.app_init(a, .Warp, {paths = config.paths_at(data, videos), services = false})
	defer app.app_destroy(a)
	if !testing.expect(t, started, "Clipmos did not start") {return}
	cache: buffer.Probe_Cache
	now := time.time_to_unix_nano(time.now()) / i64(time.Millisecond)
	a.snapshot = {buffer = buffer.scan(media, &cache, false, now), scanned_ms = now}
	buffer.cache_destroy(&cache)
	a.has_snapshot = true
	segments := a.snapshot.buffer.segments[:]
	if !testing.expectf(t, len(segments) == 1, "scanned %d segments", len(segments)) {return}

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
	a.mode = .Editor
	app.editor_enter(a)
	if !testing.expect(t, wait_for(a, app.editor_preview_ready), "the preview showed no frame") {return}

	for b in 0 ..< len(specs) - 1 {
		next = b + 1
		boundary := montage.out_of_part(a.montage, next)
		app.editor_seek(a, boundary - LEAD_SECS, true)
		if !testing.expectf(t, wait_for(a, before_boundary), "boundary %d: the paused preview never showed part %d",
			next, next) {return}
		testing.expectf(t, wait_for(a, prerolled), "boundary %d: part %d was never prerolled", next, next + 1)
		app.editor_toggle_play(a)
		crossed := wait_for(a, taken_over)
		app.editor_set_playing(a, false)
		if !testing.expectf(t, crossed, "boundary %d: part %d never took over (active part %d, at %.3f of %.3f)",
			next, next + 1, app.editor_active_part(a), a.editor.out_secs, boundary) {return}
		testing.expectf(t, a.editor.out_secs >= boundary, "boundary %d: the playhead is at %.3f, before %.3f",
			next, a.editor.out_secs, boundary)
	}

	check_master_volume(t, a, root)

	// The last part plays to the end of the montage and stops there.
	total := montage.total_out_secs(a.montage)
	app.editor_seek(a, total - LEAD_SECS, true)
	if !testing.expect(t, wait_for(a, app.editor_preview_ready), "the last part never showed") {return}
	app.editor_toggle_play(a)
	testing.expect(t, wait_for(a, stopped), "the montage never finished playing")
	testing.expectf(t, a.editor.out_secs == total, "stopped at %.3f of %.3f", a.editor.out_secs, total)
}

// The master volume scales the preview only: the active video player and the music player get the product of
// the montage's level and the master level, the prerolled next part has it before the cut and keeps it
// after taking over, muting silences both, and the montage's own levels (what export uses) stay as they were.
@(private = "file")
check_master_volume :: proc(t: ^testing.T, a: ^app.App, root: string) {
	music := fmt.tprintf("%s/music.m4a", root)
	if !make_music(t, music) {return}
	montage.set_music(&a.montage, {path = music, filename = "music.m4a", serve_name = "music.m4a"})
	montage.set_clip_volume(&a.montage, 0.8)
	montage.set_music_volume(&a.montage, 0.5)
	next = 1
	app.editor_seek(a, montage.out_of_part(a.montage, next) - LEAD_SECS, true)
	if !testing.expect(t, wait_for(a, before_boundary), "master volume: the first part never showed") {return}
	testing.expect(t, wait_for(a, prerolled), "master volume: the second part was never prerolled")

	app.editor_set_master_volume(a, 50)
	want_video, want_music = 40, 25
	testing.expectf(t, wait_for(a, levels_applied), "master 50%%: video %.1f (prerolled %.1f), music %.1f",
		active_volume(a), prerolled_volume(a), a.editor.player.music.state.volume)
	testing.expectf(t, wait_for(a, prerolled_level), "the prerolled part got volume %.1f", prerolled_volume(a))
	app.editor_toggle_play(a)
	crossed := wait_for(a, taken_over)
	app.editor_set_playing(a, false)
	if !testing.expect(t, crossed, "master volume: the second part never took over") {return}
	testing.expectf(t, wait_for(a, levels_applied), "after the cut: video %.1f, music %.1f", active_volume(a),
		a.editor.player.music.state.volume)

	app.editor_set_master_muted(a, true)
	want_video, want_music = 0, 0
	testing.expectf(t, wait_for(a, levels_applied), "muted: video %.1f, music %.1f", active_volume(a),
		a.editor.player.music.state.volume)
	app.editor_set_master_muted(a, false)
	app.editor_set_master_volume(a, 100)
	testing.expect(t, a.montage.clip_volume == 0.8 && a.montage.music_volume == 0.5,
		"the master volume changed the montage's own levels")
}

// The volumes check_master_volume waits for.
@(private = "file")
want_video, want_music: f64

@(private = "file")
levels_applied :: proc(a: ^app.App) -> bool {
	music := a.editor.player.music.state.volume
	return abs(active_volume(a) - want_video) < 0.01 && abs(music - want_music) < 0.01
}

// The volume mpv reports for the active video player, or -1 without one.
@(private = "file")
active_volume :: proc(a: ^app.App) -> f64 {
	ep := &a.editor.player
	if !ep.has_active {return -1}
	return ep.slots[ep.active].player.state.volume
}

// The volume mpv reports for the player holding the next part, or -1 without one.
@(private = "file")
prerolled_volume :: proc(a: ^app.App) -> f64 {
	ep := &a.editor.player
	for s, i in ep.slots {
		if s.held && s.part == next && !(ep.has_active && ep.active == i) {return s.player.state.volume}
	}
	return -1
}

@(private = "file")
prerolled_level :: proc(a: ^app.App) -> bool {
	return abs(prerolled_volume(a) - want_video) < 0.01
}

// Writes a 10 s tone to `path` as music for the montage. False when ffmpeg fails.
@(private = "file")
make_music :: proc(t: ^testing.T, path: string) -> bool {
	state, stdout, stderr, exec_error := os.process_exec(
		{
			command = {
				"ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
				"-f", "lavfi", "-i", "sine=frequency=330:sample_rate=48000", "-t", "10", "-c:a", "aac", path,
			},
		},
		context.allocator,
	)
	delete(stdout)
	defer delete(stderr)
	return testing.expectf(t, exec_error == nil && state.exit_code == 0, "ffmpeg failed: %v %s", exec_error,
		string(stderr))
}

// The part the current check crosses into; the wait conditions below read it.
@(private = "file")
next: int

@(private = "file")
before_boundary :: proc(a: ^app.App) -> bool {
	return app.editor_preview_ready(a) && app.editor_active_part(a) == next - 1
}

@(private = "file")
prerolled :: proc(a: ^app.App) -> bool {
	return app.editor_prerolled(a, next)
}

// The next part took over; a slow software-rendered turn may even have played on past it.
@(private = "file")
taken_over :: proc(a: ^app.App) -> bool {
	return app.editor_active_part(a) >= next
}

@(private = "file")
stopped :: proc(a: ^app.App) -> bool {
	return !app.editor_playing(a)
}

// Turns the app's loop until `done` holds or WAIT passes.
@(private = "file")
wait_for :: proc(a: ^app.App, done: proc(a: ^app.App) -> bool) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		if pump(a, 1, done) {return true}
	}
	return false
}

@(private = "file")
pump :: proc(a: ^app.App, frames: int, done: proc(a: ^app.App) -> bool) -> bool {
	for _ in 0 ..< frames {
		a.dirty = true
		app.app_tick(a)
		free_all(context.temp_allocator)
		if done != nil && done(a) {return true}
		time.sleep(5 * time.Millisecond)
	}
	return done == nil
}

// Writes one 20 s 30 fps test-pattern segment with a tone and a keyframe only every 250 frames into `dir`,
// dated as OBS would leave it. False when ffmpeg cannot run.
@(private = "file")
make_segment :: proc(t: ^testing.T, dir: string) -> bool {
	if os.make_directory_all(dir) != nil {return false}
	path := fmt.tprintf("%s/segment.mp4", dir)
	state, stdout, stderr, exec_error := os.process_exec(
		{
			command = {
				"ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
				"-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30",
				"-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
				"-t", fmt.tprintf("%d", SEGMENT_SECS), "-pix_fmt", "yuv420p",
				"-c:v", "libx264", "-preset", "ultrafast", "-g", "250", "-keyint_min", "250", "-sc_threshold", "0",
				"-c:a", "aac", "-shortest", path,
			},
		},
		context.allocator,
	)
	delete(stdout)
	defer delete(stderr)
	if exec_error != nil {return false}
	if !testing.expectf(t, state.exit_code == 0, "ffmpeg failed: %s", string(stderr)) {return false}
	base := time.time_to_unix_nano(time.now()) / i64(time.Millisecond) - 10 * 60 * 1000
	return set_times(t, path, base, base + SEGMENT_SECS * 1000)
}

// Sets a file's creation and modified times, in Unix milliseconds.
@(private = "file")
set_times :: proc(t: ^testing.T, path: string, created_ms, modified_ms: i64) -> bool {
	handle := w.CreateFileW(
		w.utf8_to_wstring(path, context.temp_allocator),
		w.FILE_WRITE_ATTRIBUTES,
		w.FILE_SHARE_READ | w.FILE_SHARE_WRITE,
		nil,
		w.OPEN_EXISTING,
		0,
		nil,
	)
	if !testing.expectf(t, handle != w.INVALID_HANDLE_VALUE, "opening %s failed", path) {return false}
	defer w.CloseHandle(handle)
	created, modified := file_time(created_ms), file_time(modified_ms)
	return testing.expectf(t, SetFileTime(handle, &created, nil, &modified) != w.FALSE, "dating %s failed", path)
}

// A Win32 file time for Unix milliseconds.
@(private = "file")
file_time :: proc(ms: i64) -> w.FILETIME {
	ticks := u64(ms + 11_644_473_600_000) * 10_000
	return {dwLowDateTime = w.DWORD(ticks & 0xFFFF_FFFF), dwHighDateTime = w.DWORD(ticks >> 32)}
}
