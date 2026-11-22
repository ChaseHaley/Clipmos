package main

import "core:fmt"
import "core:log"
import "core:math"
import "core:strings"
import "cosmos:host"
import "cosmos:platform"
import "cosmos:render"
import "cosmos:ui"
import "clipmos:buffer"
import "clipmos:montage"
import "clipmos:mpv"

// The texture the Editor preview's video player renders into; the Buffer viewer uses other target keys.
EDITOR_VIDEO_KEY :: render.IMAGE_KEY_TARGET | 0x20
// The music is re-seeked when it drifts further than this from the montage's output time.
EDITOR_MUSIC_DRIFT :: 0.15
// A seek or a load that mpv has not confirmed after this long is taken as done, so the playhead never sticks.
EDITOR_SEEK_TIMEOUT_MS :: 1500
EDITOR_LOAD_TIMEOUT_MS :: 2000
// The music player is not re-seeked again sooner than this, so a slow seek does not pile up more seeks.
EDITOR_MUSIC_SEEK_GAP_MS :: 250
// Playing from within this many seconds of the end starts again from the beginning (spec-montage 4.3).
EDITOR_RESTART_SECS :: 0.15

// One stretch of the preview's EDL timeline: `length` seconds of part `part`, starting `part_offset` source
// seconds into the part, at `edl_start` on the timeline mpv plays.
Editor_Range :: struct {
	part:                          int,
	edl_start, part_offset, length: f64,
}

// The per-part settings last sent to the video player, so they are only sent again when they change.
Editor_Applied :: struct {
	valid:         bool,
	speed, volume: f64,
	muted:         bool,
}

// The Editor preview: a video player that plays every covered part back to back as one EDL at native speed,
// with the part's speed, mute flag and the clip volume applied while it plays, and an audio-only music player
// kept in step with the output time. Both are made on first use. Output time is the Editor playhead
// (Editor.out_secs); EDL time is the position in the loaded edit list, which skips pruned footage.
Editor_Player :: struct {
	video:                      mpv.Player,
	video_ok, video_failed:     bool,
	music:                      mpv.Player,
	music_ok, music_failed:     bool,
	// The texture the video renders into, the size it was made at, and the preview box size drawn last.
	target:                     rawptr,
	target_size, slot_size:     [2]int,
	has_frame:                  bool,
	// The loaded edit list (owned), the parts it was built from and its ranges.
	url:                        string,
	parts_hash:                 u64,
	ranges:                     [dynamic]Editor_Range,
	awaiting_load:              bool,
	load_ms:                    i64,
	seek_pending:               bool,
	seek_edl:                   f64,
	seek_ms:                    i64,
	// Whether the user wants playback running; it survives loads and seeks.
	want_play:                  bool,
	// A playhead drag is under way: playback position updates are ignored meanwhile.
	scrubbing:                  bool,
	// When the last frame step was asked for; 0 when none is settling.
	step_ms:                    i64,
	applied:                    Editor_Applied,
	// The loaded music path (owned), the last music seek, and the pause state and volume last sent.
	music_url:                  string,
	music_seek_ms:              i64,
	music_paused:               bool,
	music_volume:               f64,
}

editor_player_destroy :: proc(a: ^App) {
	ep := &a.editor.player
	if ep.video_ok {mpv.player_destroy(&ep.video)}
	if ep.music_ok {mpv.player_destroy(&ep.music)}
	if ep.target != nil && a.device != nil {render.image_target_release(a.device, EDITOR_VIDEO_KEY)}
	delete(ep.url)
	delete(ep.ranges)
	delete(ep.music_url)
	ep^ = {}
}

// Drops the video player and its texture, which belong to the lost device; the next poll makes them again on
// the new device and reloads the montage at the current playhead. The music player has no device and stays.
editor_device_lost :: proc(a: ^App) {
	ep := &a.editor.player
	if ep.video_ok {mpv.player_destroy(&ep.video)}
	ep.video_ok, ep.video_failed = false, false
	ep.target, ep.target_size, ep.has_frame = nil, {}, false
	delete(ep.url)
	ep.url, ep.parts_hash = "", 0
	clear(&ep.ranges)
	ep.awaiting_load, ep.seek_pending = false, false
	ep.applied = {}
}

editor_wants_frames :: proc(a: ^App) -> bool {
	ep := &a.editor.player
	busy := ep.want_play || ep.awaiting_load || ep.seek_pending || ep.scrubbing || ep.step_ms != 0
	return a.mode == .Editor && busy
}

editor_playing :: proc(a: ^App) -> bool {
	return a.editor.player.want_play
}

// Takes the players' events, keeps the loaded edit list in step with the montage and the buffer, moves the
// playhead with playback, applies the part settings and syncs the music. Also runs the library's own polling.
editor_poll :: proc(a: ^App) {
	library_poll(a)
	editor_selection_fix(a)
	ep := &a.editor.player
	if ep.video_ok {mpv.player_poll(&ep.video)}
	if ep.music_ok {mpv.player_poll(&ep.music)}
	if a.mode != .Editor {return}
	if len(a.montage.parts) == 0 {
		if ep.want_play {editor_set_playing(a, false)}
		a.editor.out_secs = 0
		editor_music_sync(a)
		return
	}
	editor_player_ensure(a)
	if ep.video_ok {
		editor_player_sync_source(a)
		editor_player_track(a)
		editor_player_apply(a)
	}
	editor_music_sync(a)
}

// Renders the current video frame into the preview texture, between frames on the immediate context.
editor_render :: proc(a: ^App) {
	ep := &a.editor.player
	if a.mode != .Editor || !ep.video_ok || a.device == nil {return}
	w, h := ep.slot_size.x, ep.slot_size.y
	if w < 1 || h < 1 {return}
	if ep.target == nil || ep.target_size != ep.slot_size {
		texture, err := render.image_target(a.device, EDITOR_VIDEO_KEY, w, h)
		if err != .None {
			log.errorf("making the Editor preview texture failed: %v", err)
			ep.target = nil
			return
		}
		ep.target, ep.target_size, ep.has_frame = texture, ep.slot_size, false
	}
	if mpv.player_render(&ep.video, ep.target, w, h) {ep.has_frame = true}
}

// Starts or stops playback. Starting at the end plays from the beginning; parts whose footage was pruned are
// skipped, with a notice.
editor_toggle_play :: proc(a: ^App) {
	ep := &a.editor.player
	if ep.want_play {
		editor_set_playing(a, false)
		return
	}
	if len(a.montage.parts) == 0 {return}
	segments := services_segments(a)
	pruned := 0
	for part in a.montage.parts {
		if !montage.part_covered(part, segments) {pruned += 1}
	}
	if pruned == len(a.montage.parts) {
		notify(a, .Error, "The footage of every part was pruned from the buffer")
		return
	}
	if pruned > 0 {
		notify(a, .Info, fmt.tprintf("Skipping %d part(s) whose footage was pruned", pruned))
	}
	start := a.editor.out_secs
	if start >= montage.total_out_secs(a.montage) - EDITOR_RESTART_SECS {start = 0}
	ep.want_play = true
	editor_seek(a, start, true)
	if ep.video_ok && !ep.awaiting_load {mpv.player_set_pause(&ep.video, false)}
}

editor_set_playing :: proc(a: ^App, playing: bool) {
	ep := &a.editor.player
	if playing {
		if !ep.want_play {editor_toggle_play(a)}
		return
	}
	ep.want_play = false
	if ep.video_ok {mpv.player_set_pause(&ep.video, true)}
	if ep.music_ok {
		mpv.player_set_pause(&ep.music, true)
		ep.music_paused = true
	}
}

// Moves the playhead to output time `out_secs` and seeks the video there (keyframe seeks follow a drag; exact
// ones land on the frame). A time inside a pruned part only moves the playhead while paused; during playback
// it jumps to the next part that still has footage, or stops at the end.
editor_seek :: proc(a: ^App, out_secs: f64, exact: bool) {
	e := &a.editor
	ep := &e.player
	total := montage.total_out_secs(a.montage)
	e.out_secs = clamp(out_secs, 0, total)
	if !ep.video_ok || ep.url == "" || ep.awaiting_load {return}
	edl, ok := editor_out_to_edl(a, e.out_secs)
	if !ok {
		if !ep.want_play {return}
		next, found := editor_next_covered(a, e.out_secs)
		if !found {
			editor_set_playing(a, false)
			e.out_secs = total
			return
		}
		edl = ep.ranges[next].edl_start
		e.out_secs, _ = editor_edl_to_out(a, edl)
	}
	mpv.player_seek(&ep.video, edl, exact)
	ep.seek_pending, ep.seek_edl, ep.seek_ms = true, edl, a.now_ms
}

// How long after a frame step the playhead keeps following the video's position.
EDITOR_STEP_SETTLE_MS :: 500

// Pauses and steps the video one frame forward or back; the playhead, the part settings and the music follow
// where the step lands.
editor_step_frame :: proc(a: ^App, forward: bool) {
	ep := &a.editor.player
	if !ep.video_ok || ep.url == "" || ep.awaiting_load {return}
	editor_set_playing(a, false)
	ep.scrubbing = false
	mpv.player_command(&ep.video, "frame-step" if forward else "frame-back-step")
	ep.step_ms = a.now_ms
}

// Draws the strict 16:9 preview inside `slot`: the video, the part badge and the pruned-footage notice.
editor_preview_draw :: proc(a: ^App, slot: Rect) {
	e := &a.editor
	ep := &e.player
	pal := palette(a)
	box := render.rect_fit(slot, 16.0 / 9.0)
	ep.slot_size = {int(box.width), int(box.height)}
	fill(a, box, pal.video_bg, ui.RADIUS_CONTROL * a.scale)
	// A click on the picture plays or pauses, as on a video site.
	if interact(a, id_of("editor.preview"), box, .Hand).clicked {editor_toggle_play(a)}
	index, _ := montage.locate_out(a.montage, e.out_secs)
	covered := index >= 0 && montage.part_covered(a.montage.parts[index], services_segments(a))
	if ep.video_ok && ep.has_frame && ep.url != "" && covered {
		_ = render.push_image(&a.list, {rect = box, uv = {0, 0, 1, 1}, key = EDITOR_VIDEO_KEY})
	}
	layer_push(a, box)
	defer layer_pop(a)
	if ep.video_failed {
		text(a, box, "Preview unavailable", .Body, pal.muted, .Center)
	} else if index >= 0 && !covered {
		text(a, box, "Footage pruned", .Strong, pal.warning, .Center)
	}
	if index < 0 {return}
	part := a.montage.parts[index]
	badge := fmt.tprintf("Part %d/%d · %s", index + 1, len(a.montage.parts), editor_speed_label(part.speed))
	if part.muted {badge = fmt.tprintf("%s · MUTED", badge)}
	pad := dp(a, 10)
	h := dp(a, 24)
	pill(a, {box.x + pad, box.y + pad, pill_width(a, badge), h}, badge)
}

// Makes the video player on first use: software decoding on WARP or a device without video support, and no
// sound on the headless platform.
@(private = "file")
editor_player_ensure :: proc(a: ^App) {
	ep := &a.editor.player
	if ep.video_ok || ep.video_failed || a.device == nil {return}
	native, _ := render.device_native_handles(a.device)
	err := mpv.player_create(&ep.video, native, host.waker_platform(&a.desktop), editor_player_options(a))
	if err != .None {
		log.errorf("making the Editor preview player failed: %v", err)
		ep.video_failed = true
		return
	}
	ep.video_ok = true
	mpv.player_set_pause(&ep.video, true)
}

@(private = "file")
editor_player_options :: proc(a: ^App) -> mpv.Player_Options {
	options: mpv.Player_Options
	video_decode := a.device != nil && .Video in a.device_options && render.device_driver(a.device) != .Warp
	options.hwdec = "d3d11va" if video_decode else "no"
	when platform.HEADLESS {options.ao = "null"}
	return options
}

// Reloads the edit list when the montage's parts change, and when the buffer's segments change (a growing
// active segment) only while paused or once playback reaches the loaded end, so playback does not stutter.
@(private = "file")
editor_player_sync_source :: proc(a: ^App) {
	ep := &a.editor.player
	hash := editor_parts_hash(a.montage)
	ranges, url := editor_build_edl(a.montage, services_segments(a))
	if url == ep.url {
		if hash != ep.parts_hash {
			editor_ranges_keep(ep, ranges[:])
			ep.parts_hash = hash
			ep.applied.valid = false
		}
		return
	}
	if hash == ep.parts_hash && ep.want_play && !ep.video.state.eof {return}
	editor_ranges_keep(ep, ranges[:])
	ep.parts_hash = hash
	ep.applied.valid = false
	delete(ep.url)
	ep.url = strings.clone(url)
	ep.seek_pending = false
	if url == "" {
		ep.awaiting_load = false
		mpv.player_command(&ep.video, "stop")
		return
	}
	// The load happens paused, so the new list does not play from its start before the seek to the playhead.
	mpv.player_set_pause(&ep.video, true)
	mpv.player_load(&ep.video, url)
	ep.awaiting_load, ep.load_ms = true, a.now_ms
}

@(private = "file")
editor_ranges_keep :: proc(ep: ^Editor_Player, ranges: []Editor_Range) {
	clear(&ep.ranges)
	append(&ep.ranges, ..ranges)
}

// Finishes loads and seeks, then follows playback: the playhead follows the video, and playback stops at
// the end of the montage.
@(private = "file")
editor_player_track :: proc(a: ^App) {
	e := &a.editor
	ep := &e.player
	st := &ep.video.state
	if ep.awaiting_load {
		if !st.loaded {return}
		if st.path != ep.url && a.now_ms - ep.load_ms < EDITOR_LOAD_TIMEOUT_MS {return}
		ep.awaiting_load = false
		editor_seek(a, e.out_secs, true)
		mpv.player_set_pause(&ep.video, !ep.want_play)
	}
	if ep.seek_pending {
		done := !st.seeking && abs(st.time_pos - ep.seek_edl) < 0.3
		if !done && a.now_ms - ep.seek_ms < EDITOR_SEEK_TIMEOUT_MS {return}
		ep.seek_pending = false
		if ep.want_play {mpv.player_set_pause(&ep.video, false)}
	}
	if ep.step_ms != 0 && !ep.want_play {
		// A frame step is under way: follow where it lands until it settles.
		if a.now_ms - ep.step_ms > EDITOR_STEP_SETTLE_MS {
			ep.step_ms = 0
		} else if !st.seeking && ep.url != "" {
			e.out_secs, _ = editor_edl_to_out(a, st.time_pos)
		}
		return
	}
	if !ep.want_play || ep.scrubbing || ep.url == "" {return}
	out, _ := editor_edl_to_out(a, st.time_pos)
	e.out_secs = out
	at_end := st.eof || (st.duration > 0 && st.time_pos >= st.duration - 0.03)
	if at_end {
		editor_set_playing(a, false)
		e.out_secs = montage.total_out_secs(a.montage)
	}
}

// Sends the speed, mute flag and clip volume of the part under the playhead to the video player when they
// differ from what it last got.
@(private = "file")
editor_player_apply :: proc(a: ^App) {
	ep := &a.editor.player
	index := -1
	if ep.want_play && len(ep.ranges) > 0 && !ep.seek_pending {
		_, index = editor_edl_to_out(a, ep.video.state.time_pos)
	} else {
		index, _ = montage.locate_out(a.montage, a.editor.out_secs)
	}
	if index < 0 || index >= len(a.montage.parts) {return}
	part := a.montage.parts[index]
	want := Editor_Applied {
		valid  = true,
		speed  = montage.part_speed(part),
		volume = a.montage.clip_volume * 100,
		muted  = part.muted,
	}
	if ep.applied.valid && ep.applied == want {return}
	if !ep.applied.valid || ep.applied.speed != want.speed {mpv.player_set_speed(&ep.video, want.speed)}
	if !ep.applied.valid || ep.applied.volume != want.volume {mpv.player_set_volume(&ep.video, want.volume)}
	if !ep.applied.valid || ep.applied.muted != want.muted {mpv.player_set_mute(&ep.video, want.muted)}
	ep.applied = want
}

// Keeps the music player on the montage's music: loaded and looping, at `offset + output time` (wrapped by
// the track length, as export loops it), re-seeked on drift, at the music volume, and paused unless the video
// is really playing.
@(private = "file")
editor_music_sync :: proc(a: ^App) {
	ep := &a.editor.player
	if !montage.has_music(a.montage) || a.mode != .Editor {
		if ep.music_ok && ep.music_url != "" {
			mpv.player_set_pause(&ep.music, true)
			ep.music_paused = true
			if !montage.has_music(a.montage) {
				mpv.player_command(&ep.music, "stop")
				delete(ep.music_url)
				ep.music_url = ""
			}
		}
		return
	}
	if !ep.music_ok {
		if ep.music_failed {return}
		options: mpv.Player_Options
		when platform.HEADLESS {options.ao = "null"}
		if err := mpv.player_create(&ep.music, nil, host.waker_platform(&a.desktop), options); err != .None {
			log.errorf("making the music player failed: %v", err)
			ep.music_failed = true
			return
		}
		ep.music_ok = true
		mpv.player_set_loop(&ep.music, true)
		mpv.player_set_pause(&ep.music, true)
		ep.music_paused = true
	}
	if ep.music_url != a.montage.music.path {
		delete(ep.music_url)
		ep.music_url = strings.clone(a.montage.music.path)
		mpv.player_load(&ep.music, ep.music_url)
		ep.music_seek_ms, ep.music_volume = 0, -1
	}
	volume := a.montage.music_volume * 100
	if ep.music_volume != volume {
		mpv.player_set_volume(&ep.music, volume)
		ep.music_volume = volume
	}
	running := ep.want_play && !ep.awaiting_load && !ep.seek_pending && !ep.scrubbing
	if ep.music_paused == running {
		mpv.player_set_pause(&ep.music, !running)
		ep.music_paused = !running
	}
	st := &ep.music.state
	if !st.loaded || st.seeking {return}
	target := a.montage.music_offset_secs + a.editor.out_secs
	drift := abs(st.time_pos - target)
	if st.duration > 0 {
		target = math.mod(target, st.duration)
		drift = abs(st.time_pos - target)
		drift = min(drift, st.duration - drift)
	}
	if drift > EDITOR_MUSIC_DRIFT && a.now_ms - ep.music_seek_ms >= EDITOR_MUSIC_SEEK_GAP_MS {
		mpv.player_seek(&ep.music, target, true)
		ep.music_seek_ms = a.now_ms
	}
}

// The edit list of every covered part in order and its ranges, both in the temp allocator; the url is empty
// when no part has footage left.
@(private = "file")
editor_build_edl :: proc(m: montage.Montage, segments: []buffer.Segment) -> ([dynamic]Editor_Range, string) {
	sources := montage.source_ranges(m, segments, context.temp_allocator)
	parts := make([dynamic]mpv.Edl_Part, 0, len(sources), context.temp_allocator)
	ranges := make([dynamic]Editor_Range, 0, len(sources), context.temp_allocator)
	edl: f64
	for source in sources {
		part := m.parts[source.part]
		// The range's start inside the part comes from its segment's start time, so gaps between segments
		// inside a part keep the output mapping exact.
		from_ms := part.start_ms
		for segment in segments {
			if segment.path == source.path {
				from_ms = segment.start_ms + i64(math.round(source.start_secs * 1000))
				break
			}
		}
		append(
			&ranges,
			Editor_Range {
				part = source.part,
				edl_start = edl,
				part_offset = max(f64(from_ms - part.start_ms) / 1000, 0),
				length = source.length_secs,
			},
		)
		append(&parts, mpv.Edl_Part{path = source.path, start = source.start_secs, length = source.length_secs})
		edl += source.length_secs
	}
	if len(parts) == 0 {return ranges, ""}
	return ranges, mpv.edl_url(parts[:], context.temp_allocator)
}

// A hash of everything about the parts that the edit list and its mapping depend on, in order.
@(private = "file")
editor_parts_hash :: proc(m: montage.Montage) -> u64 {
	h := u64(14695981039346656037)
	mix :: proc(h: ^u64, v: u64) {
		for i in 0 ..< 8 {
			h^ = (h^ ~ ((v >> (u64(i) * 8)) & 0xff)) * 1099511628211
		}
	}
	mix(&h, u64(len(m.parts)))
	for part in m.parts {
		mix(&h, part.id)
		mix(&h, u64(part.start_ms))
		mix(&h, u64(part.end_ms))
		mix(&h, transmute(u64)montage.part_speed(part))
	}
	return h
}

// Maps EDL time onto output time and the part playing there.
editor_edl_to_out :: proc(a: ^App, t: f64) -> (out: f64, part: int) {
	ranges := a.editor.player.ranges[:]
	for r, i in ranges {
		if t >= r.edl_start + r.length && i < len(ranges) - 1 {continue}
		if r.part >= len(a.montage.parts) {return a.editor.out_secs, -1}
		p := a.montage.parts[r.part]
		offset := r.part_offset + clamp(t - r.edl_start, 0, r.length)
		return montage.out_of_part(a.montage, r.part) + offset / montage.part_speed(p), r.part
	}
	return a.editor.out_secs, -1
}

// Maps output time onto EDL time; false when the part there has no footage in the loaded list.
@(private = "file")
editor_out_to_edl :: proc(a: ^App, out: f64) -> (edl: f64, ok: bool) {
	index, source_ms := montage.locate_out(a.montage, out)
	if index < 0 {return 0, false}
	offset := f64(source_ms - a.montage.parts[index].start_ms) / 1000
	last_end: f64
	found := false
	for r in a.editor.player.ranges {
		if r.part != index {continue}
		if offset < r.part_offset + r.length {return r.edl_start + max(offset - r.part_offset, 0), true}
		last_end, found = r.edl_start + r.length, true
	}
	return last_end, found
}

// The first range of the first part after output time `out` that has footage.
@(private = "file")
editor_next_covered :: proc(a: ^App, out: f64) -> (range: int, ok: bool) {
	index, _ := montage.locate_out(a.montage, out)
	for r, i in a.editor.player.ranges {
		if r.part > index {return i, true}
	}
	return -1, false
}
