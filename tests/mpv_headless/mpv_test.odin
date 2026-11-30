package mpv_headless_test

import "core:log"
import "core:os"
import "core:testing"
import "core:time"
import "core:thread"
import "clipmos:mpv"
import "cosmos:render"
import d3d "vendor:directx/d3d11"

// The generated clip's size, which the viewer's texture matches.
WIDTH :: 320
HEIGHT :: 180
TARGET_KEY :: render.IMAGE_KEY_TARGET | 1

// libmpv plays a generated clip in software and renders it on WARP into an image_target texture, loads and
// seeks exactly, plays an EDL of a file whose name needs the length prefix, and an audio-only player reads
// the clip without a device and plays no louder than its volume_max.
@(test)
player_renders_seeks_and_plays_an_edl_on_warp :: proc(t: ^testing.T) {
	directory, temp_error := os.make_directory_temp("", "clipmos-mpv-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(directory)
	defer {_ = os.remove_all(directory)}
	clip, _ := os.join_path({directory, "clip.mp4"}, context.temp_allocator)
	state, stdout, stderr, exec_error := os.process_exec(
		{
			command = {
				"ffmpeg", "-hide_banner", "-loglevel", "error",
				"-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30",
				"-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
				"-t", "2", "-pix_fmt", "yuv420p", "-c:v", "libx264", "-c:a", "aac", clip,
			},
		},
		context.allocator,
	)
	defer delete(stdout)
	defer delete(stderr)
	if exec_error != nil {
		log.infof("skipped: ffmpeg could not run (%v), so it is probably not on PATH", exec_error)
		return
	}
	if !testing.expectf(t, state.exit_code == 0, "ffmpeg failed: %s", string(stderr)) {return}
	awkward, _ := os.join_path({directory, "a,b;ü.mp4"}, context.temp_allocator)
	if !testing.expect_value(t, os.copy_file(awkward, clip), nil) {return}

	// While it starts, mpv's Direct3D 11 renderer runs Windows code that throws and catches C++ exceptions
	// internally. The test runner's vectored exception handler stops a test at the first such exception
	// raised on the test's own thread, even one that is caught, so the player runs on a thread of its own
	// and the test waits for it.
	worker := thread.create_and_start_with_poly_data3(t, clip, awkward, play, context)
	thread.join(worker)
	thread.destroy(worker)
}

// The playing half of player_renders_seeks_and_plays_an_edl_on_warp, on a thread of its own.
@(private = "file")
play :: proc(t: ^testing.T, clip, awkward: string) {
	if err := mpv.load(); !testing.expectf(t, err == nil, "loading libmpv failed: %v", err) {return}
	device, device_error := render.device_create(.Warp)
	if !testing.expect_value(t, device_error, render.Error.None) {return}
	defer render.device_destroy(device)
	texture, target_error := render.image_target(device, TARGET_KEY, WIDTH, HEIGHT)
	if !testing.expect_value(t, target_error, render.Error.None) {return}
	defer render.image_target_release(device, TARGET_KEY)
	native, _ := render.device_native_handles(device)

	p: mpv.Player
	if !testing.expect_value(t, mpv.player_create(&p, native, {}, {hwdec = "no", ao = "null"}), mpv.Error.None) {
		return
	}
	defer mpv.player_destroy(&p)
	// Paused, the player holds the first frame.
	mpv.player_set_pause(&p, true)
	mpv.player_load(&p, clip)
	testing.expect(t, p.state.loading, "a load is not under way")
	deadline := time.tick_add(time.tick_now(), 5 * time.Second)
	pictured := false
	for !pictured && before(deadline) {
		pump(&p, texture)
		if p.state.first_frame {pictured = !texture_is_uniform(t, native, texture)}
	}
	if !testing.expect(t, pictured, "mpv rendered no picture of the clip within 5 s") {return}
	testing.expect_value(t, property_int(&p, "video-params/w"), WIDTH)
	testing.expect_value(t, property_int(&p, "video-params/h"), HEIGHT)
	duration := property_double(&p, "duration")
	testing.expectf(t, abs(duration - 2) < 0.1, "the clip lasts %v s, not 2", duration)
	testing.expect(t, p.state.paused, "the player is not paused")

	mpv.player_seek(&p, 1, true)
	testing.expect(t, mpv.player_busy(&p), "the seek is not under way")
	deadline = time.tick_add(time.tick_now(), 5 * time.Second)
	for mpv.player_busy(&p) && before(deadline) {pump(&p, texture)}
	landed := p.state.time_pos
	testing.expectf(t, abs(landed - 1) < 0.05, "the exact seek to 1 s landed at %v s", landed)

	// The whole clip, then its middle second, from a path with a comma, a semicolon and a non-ASCII letter,
	// from 2.5 s on.
	url := mpv.edl_url({{awkward, 0, 2}, {awkward, 0.5, 1}})
	defer delete(url)
	mpv.player_load(&p, url, 2.5)
	deadline = time.tick_add(time.tick_now(), 5 * time.Second)
	for mpv.player_busy(&p) && before(deadline) {pump(&p, texture)}
	testing.expectf(t, p.state.loaded, "the EDL did not load: %v", p.state.error)
	duration = property_double(&p, "duration")
	testing.expectf(t, abs(duration - 3) < 0.1, "the EDL lasts %v s, not 3", duration)
	testing.expectf(t, abs(p.state.time_pos - 2.5) < 0.05, "the EDL started at %v s, not 2.5", p.state.time_pos)
	// The clip is 30 fps, which an EDL of it reports too.
	frame := mpv.player_frame_secs(&p)
	testing.expectf(t, abs(frame - 1.0 / 30) < 0.001, "an EDL frame lasts %v s, not 1/30", frame)

	music: mpv.Player
	options := mpv.Player_Options{kind = .Audio, ao = "null", volume_max = 300}
	if !testing.expect_value(t, mpv.player_create(&music, nil, {}, options), mpv.Error.None) {return}
	defer mpv.player_destroy(&music)
	mpv.player_set_pause(&music, true)
	mpv.player_load(&music, clip)
	deadline = time.tick_add(time.tick_now(), 5 * time.Second)
	for mpv.player_busy(&music) && before(deadline) {
		mpv.player_poll(&music)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, music.state.loaded, "the audio-only player did not load the clip")
	length := property_double(&music, "duration")
	testing.expectf(t, abs(length - 2) < 0.1, "audio-only, the clip lasts %v s", length)
	testing.expect(t, !mpv.player_render(&music, texture, WIDTH, HEIGHT), "an audio-only player rendered")

	mpv.player_set_volume(&music, 400)
	deadline = time.tick_add(time.tick_now(), 5 * time.Second)
	for property_double(&music, "volume") != 300 && before(deadline) {
		mpv.player_poll(&music)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect_value(t, property_double(&music, "volume"), 300)
}

@(private = "file")
before :: proc(deadline: time.Tick) -> bool {
	return time.tick_diff(time.tick_now(), deadline) > 0
}

/*
Speed changes keep the sound going and the picture in step, with an audio buffer like the viewer's and a
device buffer like WASAPI's. While playing, as a held Space goes from 1x to 2x and back, the sound never
stops (reloading the audio output to drop the sound queued at the old speed cut it for 100 to 400 ms) and
the picture moves at most the queued sound's length times the change ahead of or behind the clock at once:
0.07 s at 60 fps is about 4 frames, which this test measures as 4.4 to 5.9 since the picture moves in whole
frames and mpv changes speed a moment after it is asked to; mpv's default 0.2 s buffer made it 13. Sound
queued at 4x waits through a pause; after the speed goes back to 1x, a refresh seek drops it, so play resumes
at 1x from the frame shown instead of hurrying.
*/
@(test)
speed_changes_keep_the_sound_going_and_the_picture_in_step :: proc(t: ^testing.T) {
	directory, temp_error := os.make_directory_temp("", "clipmos-mpv-speed-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(directory)
	defer {_ = os.remove_all(directory)}
	clip, _ := os.join_path({directory, "clip.mp4"}, context.temp_allocator)
	state, stdout, stderr, exec_error := os.process_exec(
		{
			command = {
				"ffmpeg", "-hide_banner", "-loglevel", "error",
				"-f", "lavfi", "-i", "testsrc2=size=320x180:rate=60",
				"-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
				"-t", "8", "-pix_fmt", "yuv420p", "-c:v", "libx264", "-g", "120", "-c:a", "aac", clip,
			},
		},
		context.allocator,
	)
	defer delete(stdout)
	defer delete(stderr)
	if exec_error != nil {
		log.infof("skipped: ffmpeg could not run (%v), so it is probably not on PATH", exec_error)
		return
	}
	if !testing.expectf(t, state.exit_code == 0, "ffmpeg failed: %s", string(stderr)) {return}
	worker := thread.create_and_start_with_poly_data2(t, clip, change_speeds, context)
	thread.join(worker)
	thread.destroy(worker)
}

@(private = "file")
change_speeds :: proc(t: ^testing.T, clip: string) {
	if err := mpv.load(); !testing.expectf(t, err == nil, "loading libmpv failed: %v", err) {return}
	device, device_error := render.device_create(.Warp)
	if !testing.expect_value(t, device_error, render.Error.None) {return}
	defer render.device_destroy(device)
	texture, target_error := render.image_target(device, TARGET_KEY, WIDTH, HEIGHT)
	if !testing.expect_value(t, target_error, render.Error.None) {return}
	defer render.image_target_release(device, TARGET_KEY)
	native, _ := render.device_native_handles(device)
	p: mpv.Player
	options := mpv.Player_Options{hwdec = "no", ao = "null", audio_buffer = 0.05}
	if !testing.expect_value(t, mpv.player_create(&p, native, {}, options), mpv.Error.None) {return}
	defer mpv.player_destroy(&p)
	// The null output's own buffer stands in for WASAPI's.
	_ = mpv.lib.set_property_string(p.handle, "ao-null-buffer", "0.02")
	mpv.player_set_pause(&p, true)
	mpv.player_load(&p, clip)
	deadline := time.tick_add(time.tick_now(), 5 * time.Second)
	for mpv.player_busy(&p) && before(deadline) {pump(&p, texture)}
	if !testing.expect(t, p.state.loaded, "the clip did not load") {return}

	Watch :: struct {
		speed:     f64,
		last:      f64,
		last_at:   time.Tick,
		frames:    int,
		worst:     f64,
		worst_at:  f64,
		audio:     f64,
		audio_at:  time.Tick,
		audio_gap: time.Duration,
	}
	/*
	Plays for `ms` at `speed`, noting the longest time mpv's audio clock stood still and how far, in frames,
	the picture got ahead of or behind the clock between two rendered pictures: a frame the test's loop
	rendered late, as when the machine is busy, shows as far on as the time it waited, and is in step. The
	time before the speed changed counts at the speed before.
	*/
	watch :: proc(p: ^mpv.Player, texture: rawptr, w: ^Watch, ms: int, speed: f64) {
		switched := time.tick_now()
		before_speed := w.speed
		w.speed = speed
		until := time.tick_add(switched, time.Duration(ms) * time.Millisecond)
		if w.audio_at == {} {w.audio_at = time.tick_now()}
		for before(until) {
			mpv.player_poll(p)
			if mpv.player_render(p, texture, WIDTH, HEIGHT) {
				now := time.tick_now()
				pos := property_double(p, "time-pos")
				if w.frames > 0 {
					clock := speed * time.duration_seconds(time.tick_diff(w.last_at, now))
					if time.tick_diff(w.last_at, switched) > 0 {
						clock = before_speed * time.duration_seconds(time.tick_diff(w.last_at, switched)) +
							speed * time.duration_seconds(time.tick_diff(switched, now))
					}
					off := abs(pos - w.last - clock) * 60
					if off > w.worst {w.worst, w.worst_at = off, pos}
				}
				w.last, w.last_at = pos, now
				w.frames += 1
			}
			audio: f64
			heard := mpv.Mpv_Error(mpv.lib.get_property(p.handle, "audio-pts", .Double, &audio)) == .Success
			if heard && audio != w.audio {
				w.audio, w.audio_at = audio, time.tick_now()
			}
			w.audio_gap = max(w.audio_gap, time.tick_since(w.audio_at))
			time.sleep(2 * time.Millisecond)
		}
	}
	w: Watch
	mpv.player_set_pause(&p, false)
	watch(&p, texture, &w, 800, 1)
	mpv.player_set_speed(&p, 2)
	watch(&p, texture, &w, 1000, 2)
	fast_end := w.last
	mpv.player_set_speed(&p, 1)
	watch(&p, texture, &w, 600, 1)
	testing.expectf(t, w.worst <= 7, "the picture was %.1f frames off the clock at %.3f s", w.worst, w.worst_at)
	gap := time.duration_milliseconds(w.audio_gap)
	testing.expectf(t, gap <= 50, "the sound stood still for %.0f ms", gap)
	testing.expectf(t, w.last - fast_end > 0.3, "back at 1x the picture moved only %.3f s in 0.6 s", w.last - fast_end)

	mpv.player_set_speed(&p, 4)
	watch(&p, texture, &w, 500, 4)
	mpv.player_set_pause(&p, true)
	mpv.player_set_speed(&p, 1)
	deadline = time.tick_add(time.tick_now(), 3 * time.Second)
	for !p.state.paused && before(deadline) {pump(&p, texture)}
	shown := property_double(&p, "time-pos")
	mpv.player_refresh_seek(&p)
	deadline = time.tick_add(time.tick_now(), 3 * time.Second)
	for mpv.player_busy(&p) && before(deadline) {pump(&p, texture)}
	paused := property_double(&p, "time-pos")
	kept := abs(paused - shown) < 0.5 / 60
	testing.expectf(t, kept, "the refresh seek moved the paused picture from %.3f to %.3f s", shown, paused)
	mpv.player_set_pause(&p, false)
	resumed := Watch{speed = 1, last = paused}
	watch(&p, texture, &resumed, 400, 1)
	// 0.4 s at 1x; the sound queued at 4x would add about 3 times the 0.07 s queue.
	moved := resumed.last - paused
	testing.expectf(t, moved < 0.5, "playing on at 1x after the pause moved %.3f s in 0.4 s", moved)
}

// One pass of a UI loop: takes mpv's events and renders a frame when one is due.
@(private = "file")
pump :: proc(p: ^mpv.Player, texture: rawptr) {
	mpv.player_poll(p)
	mpv.player_render(p, texture, WIDTH, HEIGHT)
	time.sleep(2 * time.Millisecond)
}

// The number property `name` as mpv has it now.
@(private = "file")
property_double :: proc(p: ^mpv.Player, name: cstring) -> f64 {
	value: f64
	_ = mpv.lib.get_property(p.handle, name, .Double, &value)
	return value
}

@(private = "file")
property_int :: proc(p: ^mpv.Player, name: cstring) -> int {
	value: i64
	_ = mpv.lib.get_property(p.handle, name, .Int64, &value)
	return int(value)
}

// Whether every pixel of the WIDTH x HEIGHT `texture` on `device` has one colour, read back through a
// staging texture on the device's immediate context.
@(private = "file")
texture_is_uniform :: proc(t: ^testing.T, device, texture: rawptr) -> bool {
	native := (^d3d.IDevice)(device)
	ctx: ^d3d.IDeviceContext
	native->GetImmediateContext(&ctx)
	defer ctx->Release()
	desc := d3d.TEXTURE2D_DESC {
		Width = WIDTH,
		Height = HEIGHT,
		MipLevels = 1,
		ArraySize = 1,
		Format = .R8G8B8A8_UNORM,
		SampleDesc = {Count = 1},
		Usage = .STAGING,
		CPUAccessFlags = {.READ},
	}
	staging: ^d3d.ITexture2D
	hr := native->CreateTexture2D(&desc, nil, &staging)
	if !testing.expectf(t, hr >= 0, "CreateTexture2D failed: 0x%08x", u32(hr)) {return true}
	defer staging->Release()
	ctx->CopyResource(staging, (^d3d.ITexture2D)(texture))
	mapped: d3d.MAPPED_SUBRESOURCE
	hr = ctx->Map(staging, 0, .READ, {}, &mapped)
	if !testing.expectf(t, hr >= 0, "Map failed: 0x%08x", u32(hr)) {return true}
	defer ctx->Unmap(staging, 0)
	pixels := ([^]u8)(mapped.pData)
	for y in 0 ..< HEIGHT {
		row := pixels[y * int(mapped.RowPitch):]
		for x in 0 ..< WIDTH {
			// Compare red, green and blue with the first pixel's.
			for channel in 0 ..< 3 {
				if row[x * 4 + channel] != pixels[channel] {return false}
			}
		}
	}
	return true
}
