package main

// The Buffer view's video viewer: one mpv player that plays the whole rolling buffer as a single EDL of every
// segment (so EDL time runs back to back like `a.track` and the joins are seamless), or one saved clip while
// previewing it. mpv renders into a render.image_target between frames; viewer_draw shows that texture in a
// strict 16:9 box. The playhead is kept as an absolute time, so pruning, which shifts every timeline
// position, never moves what the user is looking at (spec-buffer-ui E1).

import "core:fmt"
import "core:log"
import "core:math"
import "core:strings"
import "core:time"
import "cosmos:host"
import "cosmos:render"
import "cosmos:ui"
import "clipmos:buffer"
import "clipmos:mpv"
import "clipmos:timeline"

// VIEWER_SPEEDS are the playback speeds the dock's speed chips and the `[`/`]` shortcuts step through.
VIEWER_SPEEDS :: [?]f64{0.1, 0.25, 0.5, 1, 2, 4, 8}

// mpv reports nothing when the frame of a landed seek, a frame step or a play change becomes due, so frames
// keep coming this long after one for it to show.
@(private = "file")
VIEWER_SETTLE_MS :: 600

// How close to the loaded end, in seconds, counts as having reached it.
@(private = "file")
VIEWER_END_SLACK :: 0.05

// How much more buffer, in seconds, must exist past the playhead before reaching the loaded end reloads and
// keeps playing rather than stopping there.
@(private = "file")
VIEWER_MORE_SECS :: 0.25

/*
How much sound the viewer's player queues beyond the audio device's buffer. After a speed change mpv counts
that sound at the new speed although it plays at the old one (mpv.player_set_speed), so the picture is off
until it has played: with mpv's 0.2 s, holding Space froze the picture about 135 ms as 2x began and letting
go hurried it up to 11 frames; with 0.05 s about 60 ms and 2 frames, and 2x on the owner's 1440p60
recordings ran without underruns, also decoding in software.
*/
@(private = "file")
VIEWER_AUDIO_BUFFER_SECS :: 0.05

// A held `,` plays backward, which decodes again from this many seconds back for each step; the owner's OBS
// recordings have a keyframe every 2 s, so 3 s reaches one.
@(private = "file")
VIEWER_BACKWARD_STEP_SECS :: 3

// How long Space, a press on the video or a frame key is held before it plays instead of acting once, and how
// fast Space and the press play.
VIEWER_HOLD_MS :: 300
VIEWER_FAST_SPEED :: 2.0

// Viewer_Source is what the player has loaded.
Viewer_Source :: enum {
	None,
	Buffer,
	Preview,
}

// Viewer is the viewer's state. `playing` is the user's intent (mpv's own pause flag follows it); the player
// stays at one address inside App, as mpv's callbacks require.
Viewer :: struct {
	player:          mpv.Player,
	player_ready:    bool,
	// Creating the player failed on this device; it is retried only after a device change.
	player_failed:   bool,
	// The decoder the player was made with, which a backward hold switches away from and back to.
	hwdec:           string,
	// The texture mpv renders into. Reloads keep the previous source's picture in it until the new source
	// has a frame, instead of flashing black.
	target:          Video_Target,
	// The box in window pixels and its size in physical pixels as of the last viewer_draw; the target
	// follows the size.
	box:             Rect,
	box_size:        [2]int,
	source:          Viewer_Source,
	// The segments the loaded (or last attempted) buffer EDL plays, and their summed length. The loaded
	// parts keep mapping EDL time to absolute time even after the buffer pruned or grew around them.
	parts:           [dynamic]Buffer_Part,
	parts_length:    f64,
	// The buffer's segments differ from `parts` (it grew, finalized or pruned a segment). That alone never
	// reloads: only reaching the loaded end, seeking outside it or losing the playhead's segment does.
	stale:           bool,
	// How many loads there have been (logged, for the reload cadence).
	loads:           int,
	// The last load failed; the same footage or clip is not tried again on its own.
	load_failed:     bool,
	// mpv had a load or a seek on its way at the last poll.
	busy:            bool,
	settle_until_ms: i64,
	// The playhead as an absolute time; without one the buffer start is the playhead.
	position_ms:     i64,
	has_position:    bool,
	playing:         bool,
	speed:           f64,
	preview:         bool,
	preview_path:    string,
	preview_name:    string,
	// The Editor is showing: the player is paused and not rendered.
	suspended:       bool,
	// A frame step waiting for a load or seek to land: 1 forward, -1 back, 0 none.
	step:            int,
	// The previous/next frame key held (1 forward, -1 back, 0 none); held long enough, it plays slowly that
	// way (viewer_frame_key).
	frame_key_dir:   int,
	frame_key:       Hold,
	// A frame-key hold turned the audio track off, or switched a backward hold to software decoding, and
	// viewer_hold_restore has not put it back yet.
	hold_audio_off:  bool,
	hold_software:   bool,
	// Space and a press on the video: held, they play at VIEWER_FAST_SPEED (viewer_fast_hold).
	space_hold:      Viewer_Fast_Hold,
	click_hold:      Viewer_Fast_Hold,
	// The event the last event seek went to (viewer_seek_event), which the next and previous event are
	// counted from while the playhead leads up to it.
	event_ms:           i64,
	has_event:          bool,
	// Whether the pointer was on the bare video (no control or popup over it) at the last viewer_draw:
	// resting there (Ui.pointer_moved) for config.cursor_hide_ms hides it (viewer_cursor_hidden).
	hovered:            bool,
	// Play clip is playing the clip range: playback pauses at its end. Any seek or play change ends it.
	playing_clip:     bool,
}

// A key or button that acts once when tapped and does something else while held: whether it is down and
// since when, and whether the hold has begun.
Hold :: struct {
	down:     bool,
	since_ms: i64,
	active:   bool,
}

/*
Runs a hold each frame: `pressed` is a new press this frame (repeats while down are ignored) and `held`
whether it is still down. Released before VIEWER_HOLD_MS it is `tapped`; held that long, once `ready`, the
hold has `started`, and its release `ended` it.
*/
hold_update :: proc(
	h: ^Hold,
	pressed, held: bool,
	now_ms: i64,
	ready: bool,
) -> (
	tapped, started, ended: bool,
) {
	if pressed && !h.down {
		h.down, h.since_ms = true, now_ms
	}
	if !h.down {return}
	if held {
		if !h.active && ready && now_ms - h.since_ms >= VIEWER_HOLD_MS {
			h.active = true
			started = true
		}
		return
	}
	h.down = false
	if !h.active {return true, false, false}
	h.active = false
	return false, false, true
}

// A press that plays fast while held, and the play state to return to on release.
Viewer_Fast_Hold :: struct {
	hold:        Hold,
	was_playing: bool,
}

/*
Runs one fast-play press each frame. A short press reports `tapped` on release, for the caller to toggle
play; held, it plays at VIEWER_FAST_SPEED, and the release puts the speed and the play state from before back.
*/
@(private = "file")
viewer_fast_hold :: proc(a: ^App, h: ^Viewer_Fast_Hold, pressed, held: bool) -> (tapped: bool) {
	v := &a.viewer
	started, ended: bool
	tapped, started, ended = hold_update(&h.hold, pressed, held, a.now_ms, v.player_ready && !v.suspended)
	if started {
		h.was_playing = v.playing
		viewer_set_playing(a, true)
		mpv.player_set_speed(&v.player, VIEWER_FAST_SPEED)
	}
	if ended {
		// Pausing first lets viewer_apply_speed drop the sound queued at 2x, which would hurry the picture when
		// play resumes.
		if !h.was_playing {viewer_set_playing(a, false)}
		if v.player_ready {viewer_apply_speed(a, v.speed)}
	}
	// Frames keep coming until the hold turns into playback, which draws on its own.
	if h.hold.down && !h.hold.active {a.dirty = true}
	return
}

// Runs Space each frame (see viewer_fast_hold): true when a tap should toggle play.
viewer_space_key :: proc(a: ^App, pressed, held: bool) -> (tapped: bool) {
	return viewer_fast_hold(a, &a.viewer.space_hold, pressed, held)
}

viewer_fast_playing :: proc(a: ^App) -> bool {
	return a.viewer.space_hold.hold.active || a.viewer.click_hold.hold.active
}

viewer_init :: proc(a: ^App) {
	a.viewer.speed = 1
	a.viewer.target.key = VIEWER_IMAGE_KEY
	a.viewer.parts = make([dynamic]Buffer_Part)
}

viewer_destroy :: proc(a: ^App) {
	v := &a.viewer
	if v.player_ready {
		mpv.player_destroy(&v.player)
	}
	video_target_release(a, &v.target)
	viewer_parts_clear(v)
	delete(v.parts)
	delete(v.preview_path)
	delete(v.preview_name)
	v^ = {}
}

// viewer_device_lost drops the player and its texture, which belong to the lost device; the next poll makes
// a new player on the new device and reloads the source at the remembered position and play state.
viewer_device_lost :: proc(a: ^App) {
	v := &a.viewer
	if v.player_ready {
		mpv.player_destroy(&v.player)
	}
	v.player_ready, v.player_failed = false, false
	video_target_lost(&v.target)
	v.source, v.load_failed, v.busy = .None, false, false
	// The new player starts forward at v.speed, with its audio track and decoder and nothing in flight, so
	// no step, hold or restore is left over from the old one.
	v.step, v.settle_until_ms = 0, 0
	v.frame_key, v.frame_key_dir = {}, 0
	v.space_hold, v.click_hold = {}, {}
	v.hold_audio_off, v.hold_software = false, false
}

// viewer_poll takes mpv's news: notes failed loads, follows the playhead, keeps the loaded EDL in step with
// the buffer under the reload policy (contract §6, E7-E9, E26) and creates the player lazily.
viewer_poll :: proc(a: ^App) {
	v := &a.viewer
	desired := buffer_parts(a)
	if !v.player_ready {
		if (len(desired) == 0 && !v.preview) || v.suspended || !viewer_ensure_player(a) {
			return
		}
	}
	p := &v.player
	mpv.player_poll(p)
	if v.source != .None && !p.state.loading && p.state.error != .Success {
		// A failed load stops playback without a message, as the prototype did (E27).
		v.source, v.playing, v.load_failed, v.target.has_frame = .None, false, true, false
	}
	busy := mpv.player_busy(p)
	if v.busy && !busy {v.settle_until_ms = a.now_ms + VIEWER_SETTLE_MS}
	v.busy = busy
	viewer_hold_restore(a)
	viewer_step_issue(a)
	v.stale = !buffer_parts_equal(v.parts[:], desired)
	if v.suspended {
		return
	}
	if v.preview {
		if v.source != .Preview && !v.load_failed {
			viewer_load(a, .Preview, v.preview_path, 0, v.playing, "clip preview")
		} else if v.source == .Preview && !p.state.loading && v.playing && p.state.eof {
			v.playing = false
		}
		return
	}
	if len(desired) == 0 {
		if v.source != .None {
			mpv.player_stop(p)
			v.source, v.playing, v.target.has_frame = .None, false, false
			viewer_parts_clear(v)
		}
		return
	}
	if v.source != .Buffer {
		// `parts` are the ones that failed, so other footage is tried.
		if !v.load_failed || v.stale {
			viewer_load_buffer(a, viewer_target_ms(a), v.playing, "buffer source")
		}
		return
	}
	if p.state.loading {
		return
	}
	// Until a seek lands mpv still reports where it was.
	if !busy && p.state.loaded {
		v.position_ms = buffer_parts_ms(v.parts[:], p.state.time_pos)
		v.has_position = true
	}
	clip_ended := timeline.range_valid(a.buf.range) && v.position_ms >= a.buf.range.out_ms
	if v.playing_clip && v.playing && v.has_position && clip_ended {
		viewer_set_playing(a, false)
	}
	if _, kept := buffer_parts_secs(desired, v.position_ms); !kept {
		// The playhead's segment was pruned or deleted: move to where the buffer now continues (E1).
		viewer_load_buffer(a, viewer_target_ms(a), v.playing, "playhead segment removed")
		return
	}
	at_end := !busy && (p.state.eof || (p.state.loaded && p.state.time_pos >= v.parts_length - VIEWER_END_SLACK))
	if v.playing && at_end {
		secs, _ := buffer_parts_secs(desired, v.position_ms)
		if v.stale && secs < buffer_parts_total(desired) - VIEWER_MORE_SECS {
			// The buffer grew past the loaded end: reload and keep playing (E26).
			viewer_load_buffer(a, v.position_ms, true, "reached the loaded end")
		} else {
			v.playing = false
			mpv.player_set_pause(p, true)
		}
	}
}

// viewer_render lets mpv draw its current frame into the viewer's texture, between frames on the UI thread;
// the texture follows the box size viewer_draw last laid out.
viewer_render :: proc(a: ^App) {
	v := &a.viewer
	if !v.player_ready || v.suspended || a.mode != .Buffer || a.device == nil {
		return
	}
	if v.box_size.x < 2 || v.box_size.y < 2 || !video_target_ensure(a, &v.target, v.box_size, "viewer") {
		return
	}
	// The previous source's picture stays until the new source's first frame replaces it, instead of the
	// blank between files.
	if v.source == .None || (!v.player.state.first_frame && v.target.has_frame) {
		return
	}
	if mpv.player_render(&v.player, v.target.texture, v.target.size.x, v.target.size.y) {
		v.target.has_frame = true
	}
}

// The viewer's picture for the ambient backdrop: its image key and size, when it has one.
viewer_video_image :: proc(a: ^App) -> (key: u64, size: [2]int, ok: bool) {
	v := &a.viewer
	if !viewer_has_media(a) || v.source == .None || !v.target.has_frame {return}
	return v.target.key, v.target.size, true
}

// The video box as of the last viewer_draw, in window pixels.
viewer_box :: proc(a: ^App) -> Rect {
	return a.viewer.box
}

// viewer_draw lays out the strict 16:9 box centred in `slot` (spec-buffer-ui 2.2) and draws the video, its
// outline, the clip preview badge or the empty-state card.
viewer_draw :: proc(a: ^App, slot: Rect) {
	v := &a.viewer
	pal := palette(a)
	v.hovered = false
	box := video_box(slot)
	if box.width < 2 || box.height < 2 {
		v.box_size = {}
		return
	}
	v.box, v.box_size = box, {int(box.width), int(box.height)}
	// Fullscreen video fills the window edge to edge, without the framed box's rounding and outline.
	fullscreen := app_fullscreen(a)
	radius := 0 if fullscreen else dp(a, ISLAND_RADIUS)
	if !fullscreen {
		glow(a, box, pal.scrim, radius, dp(a, 16))
	}
	fill(a, box, pal.video_bg, radius)
	media := viewer_has_media(a)
	if key, size, shown := viewer_video_image(a); shown && size == v.box_size {
		layer_push(a, box)
		// A rounded clip inside the pushed layer rounds the video's corners like the outline.
		_ = render.push_layer(&a.list, box, radius)
		_ = render.push_image(&a.list, {rect = box, uv = {0, 0, 1, 1}, key = key})
		layer_pop(a)
	}
	if !fullscreen {
		stroke(a, box, pal.border, radius, 1)
	}
	if media && !modal_open(a) {
		// Like YouTube: a click toggles play, holding the press plays at 2x until release, and a
		// double-click toggles fullscreen (its two clicks leave the play state where it was). The preview
		// badge registers later, so its clicks stay its own.
		hit := interact(a, id_of("viewer.video"), box)
		v.hovered = hit.hovered
		if viewer_cursor_hidden(a) {cursor_hide(a)}
		if viewer_fast_hold(a, &v.click_hold, hit.pressed, hit.dragging || hit.pressed) {
			viewer_toggle_play(a)
		}
		if hit.double_clicked {
			app_toggle_fullscreen(a)
		}
	}
	if !media {
		viewer_empty_card(a, box)
	}
	if v.preview {
		viewer_preview_badge(a, box)
	}
}

// Whether the cursor hides now: it has rested on the video for the Hide Cursor setting.
viewer_cursor_hidden :: proc(a: ^App) -> bool {
	delay, ok := viewer_cursor_delay(a)
	return ok && time.tick_diff(a.ui.pointer_moved, a.ui.now) >= delay
}

// When the resting cursor hides, so the loop wakes for it with nothing else to do.
viewer_cursor_deadline :: proc(a: ^App) -> (deadline: time.Tick, found: bool) {
	delay := viewer_cursor_delay(a) or_return
	if viewer_cursor_hidden(a) {return}
	return time.tick_add(a.ui.pointer_moved, delay), true
}

// How long the pointer must rest before it hides, windowed or fullscreen. Not ok when it never hides: the
// setting is off, the pointer is not on the Buffer view's bare video, or a fullscreen panel other than a
// pinned dock is out.
@(private = "file")
viewer_cursor_delay :: proc(a: ^App) -> (delay: time.Duration, ok: bool) {
	ms := a.config.cursor_hide_ms
	if ms <= 0 || a.mode != .Buffer || !a.viewer.hovered {return}
	if app_fullscreen(a) && fullscreen_panel_out(a) {return}
	return time.Duration(ms) * time.Millisecond, true
}

viewer_wants_frames :: proc(a: ^App) -> bool {
	v := &a.viewer
	if !v.player_ready || v.suspended {
		return false
	}
	if v.playing || v.step != 0 || mpv.player_busy(&v.player) || a.now_ms < v.settle_until_ms {
		return true
	}
	return v.source != .None && v.box_size != v.target.size
}

// viewer_current_ms is the playhead as an absolute time, kept on the buffer (the remembered position while
// previewing a clip); without a playhead yet it is the buffer start. False when the buffer is empty.
viewer_current_ms :: proc(a: ^App) -> (ms: i64, ok: bool) {
	if len(a.track.items) == 0 {
		return 0, false
	}
	return viewer_target_ms(a), true
}

viewer_position_secs :: proc(a: ^App) -> f64 {
	ms, ok := viewer_current_ms(a)
	if !ok {
		return 0
	}
	return timeline.abs_to_pos_snapped(a.track, ms)
}

// How far before an event a seek to it lands, so the moments leading up to it play (E21).
EVENT_PREROLL_MS :: 5000
// A seek clamped into a gap lands a little off the lead-in; this much slack still counts it as leading up.
@(private = "file")
EVENT_LEAD_IN_SLACK_MS :: 250

// viewer_seek_event moves the playhead EVENT_PREROLL_MS before the event at `event_ms` and remembers the
// event for viewer_seeked_event.
viewer_seek_event :: proc(a: ^App, event_ms: i64) {
	viewer_seek_ms(a, event_ms - EVENT_PREROLL_MS)
	a.viewer.event_ms, a.viewer.has_event = event_ms, true
}

// viewer_seeked_event is the event the last event seek went to while the playhead is in its lead-in (a seek
// clamped into the buffer lands later, but before the event) or at most `after_ms` past it.
viewer_seeked_event :: proc(a: ^App, after_ms: i64 = 0) -> (event_ms: i64, ok: bool) {
	at := viewer_current_ms(a) or_return
	v := &a.viewer
	lead_in := v.event_ms - EVENT_PREROLL_MS - EVENT_LEAD_IN_SLACK_MS
	if !v.has_event || at < lead_in || at > v.event_ms + after_ms {return}
	return v.event_ms, true
}

// viewer_event_anchor_ms is where the next and previous event are counted from: viewer_seeked_event, else
// the playhead.
viewer_event_anchor_ms :: proc(a: ^App) -> (ms: i64, ok: bool) {
	if event, seeked := viewer_seeked_event(a); seeked {return event, true}
	return viewer_current_ms(a)
}

// viewer_seek_ms moves the playhead to absolute time `ms`, leaving clip preview first, and lets the timeline
// follow it again. A time in a gap goes to the next segment's start, one outside the buffer to its nearer end
// (E22). Inexact seeks go to keyframes for live scrubbing; only a target outside the loaded EDL reloads.
viewer_seek_ms :: proc(a: ^App, ms: i64, exact := true) {
	v := &a.viewer
	target, ok := timeline.snap_abs(a.track, ms)
	if !ok {
		return
	}
	timeline_follow(a)
	v.playing_clip = false
	v.position_ms, v.has_position = target, true
	if v.preview {
		viewer_preview_free(v)
		viewer_load_buffer(a, target, v.playing, "left clip preview")
		return
	}
	if !v.player_ready || v.suspended {
		return
	}
	secs, inside := buffer_parts_secs(v.parts[:], target)
	if v.source == .Buffer && inside {
		mpv.player_seek(&v.player, secs, exact)
		return
	}
	viewer_load_buffer(a, target, v.playing, "seek outside the loaded buffer")
}

viewer_seek_secs :: proc(a: ^App, track_secs: f64, exact := true) {
	if len(a.track.items) == 0 {
		return
	}
	viewer_seek_ms(a, timeline.pos_to_abs(a.track, track_secs), exact)
}

viewer_playing :: proc(a: ^App) -> bool {
	return a.viewer.playing
}

// Plays or pauses; in fullscreen the timeline comes out briefly.
viewer_toggle_play :: proc(a: ^App) {
	viewer_set_playing(a, !a.viewer.playing)
	fullscreen_flash(a, .Bottom)
}

// Plays the clip range from its start, pausing at its end.
viewer_play_clip :: proc(a: ^App) {
	if !timeline.range_valid(a.buf.range) {return}
	viewer_seek_ms(a, a.buf.range.in_ms)
	viewer_set_playing(a, true)
	a.viewer.playing_clip = true
}

// viewer_set_playing plays or pauses. Playing at the end of a clip preview starts it over; playing at the
// loaded end of the buffer continues into newer footage when there is some (the next poll reloads). Starting
// playback lets the timeline follow the playhead again.
viewer_set_playing :: proc(a: ^App, playing: bool) {
	v := &a.viewer
	if !viewer_has_media(a) || v.suspended {
		return
	}
	if playing && !v.playing {timeline_follow(a)}
	v.playing_clip = false
	v.playing = playing
	if !v.player_ready || v.source == .None {
		// The next load starts with this play state.
		return
	}
	p := &v.player
	if playing && p.state.eof {
		if v.source == .Preview {
			mpv.player_seek(p, 0, true)
		} else {
			// viewer_poll reloads when the buffer grew past the loaded end, else stops again.
			return
		}
	}
	mpv.player_set_pause(p, !playing)
	v.settle_until_ms = a.now_ms + VIEWER_SETTLE_MS
}

viewer_speed :: proc(a: ^App) -> f64 {
	return a.viewer.speed
}

// viewer_set_speed sets the playback speed; it lasts across reloads, clip previews and view switches. A held
// frame key keeps its own speed until it is let go.
viewer_set_speed :: proc(a: ^App, speed: f64) {
	v := &a.viewer
	v.speed = clamp(speed, VIEWER_SPEEDS[0], VIEWER_SPEEDS[len(VIEWER_SPEEDS) - 1])
	if v.player_ready && !v.frame_key.active {
		viewer_apply_speed(a, v.speed)
	}
}

/*
Gives mpv `speed`. While playing, the sound already queued at the old speed carries straight on and the
picture stays within a few frames of it (VIEWER_AUDIO_BUFFER_SECS). Paused, that sound would hurry or hold
the picture when play resumes, so an exact seek in place drops it, leaving the frame shown. It also rebuilds
the audio chain for the new speed while paused: otherwise mpv rebuilds it when play resumes, or a frame step
plays, with a seek of its own that drops the step. A load on its way starts with the new speed anyway.
*/
@(private = "file")
viewer_apply_speed :: proc(a: ^App, speed: f64) {
	v := &a.viewer
	p := &v.player
	if !mpv.player_set_speed(p, speed) || v.playing || v.source == .None || p.state.loading {return}
	mpv.player_refresh_seek(p)
}

// The buffer playback volume and mute, kept in the config so they last across runs.
@(private = "file")
viewer_volume_setting :: proc(a: ^App) -> Volume {
	return {&a.config.buffer_volume, &a.config.buffer_muted}
}

viewer_volume :: proc(a: ^App) -> int {
	return volume_level(viewer_volume_setting(a))
}

viewer_muted :: proc(a: ^App) -> bool {
	return a.config.buffer_muted
}

// viewer_set_volume sets the buffer playback volume (clamped to 0-100); a level above 0 also unmutes. The
// config is saved shortly after the last change. In fullscreen the timeline comes out briefly to show the
// level, also when it is already at the end it was pushed towards.
viewer_set_volume :: proc(a: ^App, volume: int) {
	fullscreen_flash(a, .Bottom)
	if volume_set_level(viewer_volume_setting(a), volume) {
		viewer_apply_volume(a)
		services_config_changed(a)
	}
}

viewer_set_muted :: proc(a: ^App, muted: bool) {
	fullscreen_flash(a, .Bottom)
	if volume_set_muted(viewer_volume_setting(a), muted) {
		viewer_apply_volume(a)
		services_config_changed(a)
	}
}

viewer_toggle_mute :: proc(a: ^App) {
	viewer_set_muted(a, !a.config.buffer_muted)
}

@(private = "file")
viewer_apply_volume :: proc(a: ^App) {
	v := &a.viewer
	if !v.player_ready {
		return
	}
	mpv.player_set_volume(&v.player, f64(viewer_volume(a)))
	mpv.player_set_mute(&v.player, a.config.buffer_muted)
}

// viewer_step_frame pauses, then shows exactly the next or previous frame (a held key plays instead, see
// viewer_frame_key). The playhead follows the stepped frame through mpv's position reports on the next
// polls. mpv drops a step asked for while a load or seek is on its way, so such a step waits in `step` for
// viewer_poll.
viewer_step_frame :: proc(a: ^App, forward: bool) {
	v := &a.viewer
	if !v.player_ready || v.source == .None || v.suspended {
		return
	}
	v.playing = false
	mpv.player_set_pause(&v.player, true)
	v.step = 1 if forward else -1
	viewer_step_issue(a)
}

@(private = "file")
viewer_step_issue :: proc(a: ^App) {
	v := &a.viewer
	if v.step == 0 || mpv.player_busy(&v.player) {return}
	mpv.player_step(&v.player, v.step > 0)
	v.step = 0
	v.settle_until_ms = a.now_ms + VIEWER_SETTLE_MS
}

/*
Runs the previous/next frame keys each frame: `pressed` is the direction of a press this frame (key
repeats included, 0 for none) and `held` the direction held now (0 for none). A new press steps one
frame; held past VIEWER_HOLD_MS it plays that way, backward too, without sound, at the configured percent
of normal speed, and releasing it pauses on the frame reached.
*/
viewer_frame_key :: proc(a: ^App, pressed, held: int) {
	v := &a.viewer
	if held != v.frame_key_dir {
		if _, _, ended := hold_update(&v.frame_key, false, false, a.now_ms, false); ended {
			viewer_frame_key_stop(a)
		}
		v.frame_key_dir = 0
	}
	if held == 0 {
		return
	}
	if pressed != 0 && pressed != v.frame_key_dir {
		viewer_step_frame(a, pressed > 0)
		v.frame_key_dir = pressed
	}
	if v.frame_key_dir == 0 {
		return
	}
	ready := v.player_ready && v.source != .None && !v.suspended && !v.player.state.loading
	dir := v.frame_key_dir
	if _, started, _ := hold_update(&v.frame_key, pressed == dir, held == dir, a.now_ms, ready); started {
		viewer_frame_key_start(a)
	}
	// Frames keep coming until the hold turns into playback, which draws on its own.
	if !v.frame_key.active {a.dirty = true}
}

// viewer_frame_key_playing reports slow playback from a held frame key, which the timeline follows.
viewer_frame_key_playing :: proc(a: ^App) -> bool {
	return a.viewer.frame_key.active
}

/*
Plays the held direction slowly without the audio track. The hold is silent anyway; OBS's Hybrid MP4 keeps
each fragment's sound after all its video, so playing backward with sound queued more than mpv's 150 MiB
of 1440p video looking for it and stalled ("Backward playback is likely stuck"); and no sound is left
queued at the old speed to hurry the picture. Backward also decodes in software: a keyframe interval does
not fit the hardware decoder's 30 surfaces, so mpv fell back to software for the rest of the file, and
without that fallback it stopped at EDL part boundaries. viewer_hold_restore puts both back afterwards.
*/
@(private = "file")
viewer_frame_key_start :: proc(a: ^App) {
	v := &a.viewer
	p := &v.player
	v.step = 0
	timeline_follow(a)
	if !v.hold_audio_off {
		mpv.player_set_audio(p, false)
		v.hold_audio_off = true
	}
	backward := v.frame_key_dir < 0
	if backward && !v.hold_software && v.hwdec != "no" {
		mpv.player_set_hwdec(p, "no")
		v.hold_software = true
	}
	mpv.player_set_speed(p, f64(a.config.frame_hold_speed_pct) / 100)
	mpv.player_set_backward(p, backward)
	mpv.player_set_pause(p, false)
}

// Pauses on the frame reached and puts the speed and direction back; viewer_hold_restore brings the decoder
// and the audio track back once mpv has turned round on that frame.
@(private = "file")
viewer_frame_key_stop :: proc(a: ^App) {
	v := &a.viewer
	if !v.player_ready {return}
	p := &v.player
	mpv.player_set_pause(p, true)
	mpv.player_set_backward(p, false)
	mpv.player_set_speed(p, v.speed)
}

/*
Puts back what a frame-key hold switched off, one change at a time once mpv has nothing on its way: first
the hardware decoder, whose change seeks to the frame shown, then the audio track, which, turned on while a
seek is on its way, lands the picture on a later keyframe. `now` puts both back at once, for a load that
replaces the file anyway.
*/
@(private = "file")
viewer_hold_restore :: proc(a: ^App, now := false) {
	v := &a.viewer
	if v.frame_key.active || !(v.hold_software || v.hold_audio_off) {return}
	p := &v.player
	if !now && (v.step != 0 || mpv.player_busy(p)) {return}
	if v.hold_software {
		v.hold_software = false
		mpv.player_set_hwdec(p, v.hwdec)
		if !now {return}
	}
	v.hold_audio_off = false
	mpv.player_set_audio(p, true)
}

// viewer_preview_clip shows a saved clip from its start in place of the buffer, keeping the play state and
// the buffer position (spec-buffer-ui 5.3).
viewer_preview_clip :: proc(a: ^App, clip: buffer.Clip) {
	v := &a.viewer
	viewer_preview_free(v)
	v.preview = true
	v.preview_path = strings.clone(clip.path)
	v.preview_name = strings.clone(clip.filename)
	// Another clip is worth a try after one failed.
	v.load_failed = false
	if v.player_ready && !v.suspended {
		viewer_load(a, .Preview, v.preview_path, 0, v.playing, "clip preview")
	}
}

// viewer_exit_preview returns to the buffer at the remembered position and play state (E8).
viewer_exit_preview :: proc(a: ^App) {
	v := &a.viewer
	if !v.preview {
		return
	}
	viewer_preview_free(v)
	viewer_load_buffer(a, viewer_target_ms(a), v.playing, "back from clip preview")
}

viewer_previewing :: proc(a: ^App) -> bool {
	return a.viewer.preview
}

// viewer_suspend pauses for the Editor; the play state is dropped so returning does not resume (E10).
viewer_suspend :: proc(a: ^App) {
	v := &a.viewer
	if v.suspended {
		return
	}
	v.suspended = true
	v.playing = false
	if v.player_ready {
		mpv.player_set_pause(&v.player, true)
	}
}

// viewer_resume shows the buffer again, paused where it was; a buffer that changed meanwhile reloads at the
// same position on the next poll.
viewer_resume :: proc(a: ^App) {
	v := &a.viewer
	v.suspended = false
	v.settle_until_ms = a.now_ms + VIEWER_SETTLE_MS
}

@(private = "file")
viewer_has_media :: proc(a: ^App) -> bool {
	return len(a.track.items) > 0 || len(services_segments(a)) > 0 || a.viewer.preview
}

// viewer_target_ms is the remembered playhead, kept inside the buffer: a pruned position falls forward to the
// oldest remaining segment, a gap to the next segment (spec-buffer-ui §10.7, E22).
@(private = "file")
viewer_target_ms :: proc(a: ^App) -> i64 {
	v := &a.viewer
	if len(a.track.items) == 0 {
		return v.position_ms
	}
	if !v.has_position {
		return a.track.items[0].start_ms
	}
	target, _ := timeline.snap_abs(a.track, v.position_ms)
	return target
}

@(private = "file")
viewer_ensure_player :: proc(a: ^App) -> bool {
	v := &a.viewer
	if v.player_ready {
		return true
	}
	if v.player_failed || a.device == nil {
		return false
	}
	native, _ := render.device_native_handles(a.device)
	options := playback_options(a, .Render)
	options.audio_buffer = VIEWER_AUDIO_BUFFER_SECS
	options.backward_step = VIEWER_BACKWARD_STEP_SECS
	if err := mpv.player_create(&v.player, native, host.waker_platform(&a.desktop), options); err != .None {
		log.errorf("the viewer could not start mpv: %v", err)
		v.player_failed = true
		return false
	}
	v.player_ready, v.hwdec = true, options.hwdec
	mpv.player_set_speed(&v.player, v.speed)
	viewer_apply_volume(a)
	return true
}

// viewer_load replaces the player's source with `url`, starting at `secs` without first showing frame 0. The
// previous picture stays in the target until the new source has a frame (viewer_render). Every load is
// logged with its reason, so the reload cadence shows.
@(private = "file")
viewer_load :: proc(a: ^App, source: Viewer_Source, url: string, secs: f64, play: bool, reason: string) {
	v := &a.viewer
	p := &v.player
	// The new file starts with the audio track and decoder a finished hold would have put back.
	viewer_hold_restore(a, now = true)
	mpv.player_set_pause(p, !play)
	mpv.player_load(p, url, secs)
	v.source, v.playing, v.load_failed = source, play, false
	v.loads += 1
	log.infof("viewer load #%d (%v at %.3f s): %s", v.loads, source, secs, reason)
}

// viewer_load_buffer loads an EDL of every current segment and starts it at absolute time `target_ms`.
@(private = "file")
viewer_load_buffer :: proc(a: ^App, target_ms: i64, play: bool, reason: string) {
	v := &a.viewer
	desired := buffer_parts(a)
	if len(desired) == 0 || !v.player_ready || v.suspended {
		return
	}
	buffer_parts_take(&v.parts, desired)
	v.parts_length = buffer_parts_total(v.parts[:])
	v.stale = false
	secs, _ := buffer_parts_secs(v.parts[:], target_ms)
	v.position_ms, v.has_position = buffer_parts_ms(v.parts[:], secs), true
	viewer_load(a, .Buffer, buffer_edl_url(v.parts[:]), secs, play, reason)
}

@(private = "file")
viewer_parts_clear :: proc(v: ^Viewer) {
	buffer_parts_free(&v.parts)
	v.parts_length = 0
}

@(private = "file")
viewer_preview_free :: proc(v: ^Viewer) {
	delete(v.preview_path)
	delete(v.preview_name)
	v.preview_path, v.preview_name, v.preview = "", "", false
}

// viewer_empty_card is the centred card shown while there is no footage (spec-buffer-ui 8, States): the setup
// checklist while something recording needs is not ready, otherwise the "Armed & waiting" card. That one is
// drawn top-down from the box centre, then moved up by half its measured height.
@(private = "file")
viewer_empty_card :: proc(a: ^App, box: Rect) {
	if setup_checklist_draw(a, box) {
		return
	}
	pal := palette(a)
	pad := dp(a, 20)
	card_w := min(dp(a, 400), box.width - dp(a, 32))
	if card_w <= 2 * pad {
		return
	}
	heading := "Auto-record is off"
	if a.config.auto_record {
		games := "cs2.exe"
		if len(a.config.watched_games) > 0 {
			games = strings.join(a.config.watched_games[:], ", ", context.temp_allocator)
		}
		heading = fmt.tprintf("Waiting for %s", games)
	}
	mark := render.draw_mark(&a.list)
	x := math.round(box.x + (box.width - card_w) / 2)
	top := math.round(box.y + box.height / 2)
	inner := Rect{x + pad, top + pad, card_w - 2 * pad, 0}
	used := text_wrap(a, {inner.x, inner.y, inner.width, box.height}, heading, .Title, pal.text)
	card := Rect{x, top, card_w, used + 2 * pad}
	// Rects draw before text within a layer, so the card fills behind the text drawn above.
	fill(a, card, pal.surface_raised, ui.RADIUS_OVERLAY * a.scale)
	stroke(a, card, pal.border, ui.RADIUS_OVERLAY * a.scale, 1)
	render.draw_translate(&a.list, mark, {0, -math.round(card.height / 2)}, box)
}

// viewer_preview_badge is the "Preview: <file>" badge with its "Back to Buffer" button, inset in the box's
// top-left corner (spec-buffer-ui 5.3).
@(private = "file")
viewer_preview_badge :: proc(a: ^App, box: Rect) {
	pal := palette(a)
	inset, pad_x, pad_y, gap := dp(a, 10), dp(a, 10), dp(a, 4), dp(a, 8)
	label := fmt.tprintf("Preview: %s", a.viewer.preview_name)
	back := "Back to Buffer"
	button_w := button_width(a, back)
	button_h := dp(a, 24)
	w := min(pad_x + text_width(a, label, .Small) + gap + button_w + pad_x, box.width - 2 * inset)
	badge := Rect{box.x + inset, box.y + inset, w, button_h + 2 * pad_y}
	if badge.width <= button_w + 2 * pad_x {
		return
	}
	surface := pal.surface
	surface.a = 0.92
	fill(a, badge, surface, ui.RADIUS_OVERLAY * a.scale)
	stroke(a, badge, pal.border, ui.RADIUS_OVERLAY * a.scale, 1)
	row := rect_inset(badge, pad_x, pad_y)
	button_r := cut_right(&row, button_w)
	_ = cut_right(&row, gap)
	text(a, row, label, .Small, pal.text)
	if button(a, id_of("viewer.back_to_buffer"), button_r, back) {
		viewer_exit_preview(a)
	}
}
