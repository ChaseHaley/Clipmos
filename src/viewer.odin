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
import "cosmos:platform"
import "cosmos:render"
import "cosmos:ui"
import "clipmos:buffer"
import "clipmos:mpv"
import "clipmos:timeline"

// VIEWER_IMAGE_KEY names the texture mpv renders the buffer or a previewed clip into.
VIEWER_IMAGE_KEY :: render.IMAGE_KEY_TARGET | 0x5649

// VIEWER_SPEEDS are the playback speeds the dock's speed chips and the `[`/`]` shortcuts step through.
VIEWER_SPEEDS :: [?]f64{0.1, 0.25, 0.5, 1, 2, 4, 8}

// How long after a seek or load the player's reported position is ignored (it still reports where it was)
// and frames keep being drawn so the new picture shows.
@(private = "file")
VIEWER_SEEK_HOLD_MS :: 300
@(private = "file")
VIEWER_SETTLE_MS :: 600

// How long frame steps and viewer_hold_restore wait at most for a seek viewer_await_seek noted to land;
// decoding a 2 s keyframe interval of 1440p60 in software took up to a second.
@(private = "file")
VIEWER_AWAIT_SEEK_MS :: 2000

// How close to the loaded end, in seconds, counts as having reached it.
@(private = "file")
VIEWER_END_SLACK :: 0.05

// How much more buffer, in seconds, must exist past the playhead before reaching the loaded end reloads and
// keeps playing rather than stopping there.
@(private = "file")
VIEWER_MORE_SECS :: 0.25

// How long after a load the viewer keeps showing the previous picture while waiting for the new source's
// first frame; a source that never reports one is drawn anyway after this.
@(private = "file")
VIEWER_FIRST_FRAME_WAIT_MS :: 2000

/*
How much sound the viewer's player queues beyond the audio device's buffer. After a speed change mpv counts
that sound at the new speed although it plays at the old one (mpv.player_set_speed), so the picture is off
until it has played: with mpv's 0.2 s, holding Space froze the picture about 135 ms as 2x began and letting
go hurried it up to 11 frames; with 0.05 s about 60 ms and 2 frames, and 2x on the owner's 1440p60
recordings ran without underruns, also decoding in software.
*/
@(private = "file")
VIEWER_AUDIO_BUFFER_SECS :: 0.05

// Viewer_Part is one segment file in the loaded EDL: `length` seconds of `path` starting at absolute time
// `start_ms`. The viewer owns `path`.
Viewer_Part :: struct {
	path:     string,
	start_ms: i64,
	length:   f64,
}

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
	texture:         rawptr,
	target_size:     [2]int,
	// The box in window pixels and its size in physical pixels as of the last viewer_draw; the target
	// follows the size.
	box:             Rect,
	box_size:        [2]int,
	// The target holds a picture worth keeping: the loaded source's, or the previous one's while a new
	// source loads (reloads keep it on screen instead of flashing black).
	frame_ready:     bool,
	source:          Viewer_Source,
	// The segments the loaded (or last attempted) buffer EDL plays, and their summed length. The loaded
	// parts keep mapping EDL time to absolute time even after the buffer pruned or grew around them.
	parts:           [dynamic]Viewer_Part,
	parts_length:    f64,
	// The buffer's segments differ from `parts` (it grew, finalized or pruned a segment). That alone never
	// reloads: only reaching the loaded end, seeking outside it or losing the playhead's segment does.
	stale:           bool,
	// When the last load started, and how many loads there have been (logged, for the reload cadence).
	load_started_ms: i64,
	loads:           int,
	// The last load failed; it is not retried until the buffer changes or the user acts.
	load_failed:     bool,
	// A load is in flight: positions are ignored until mpv reports the file loaded (E9).
	pending:         bool,
	pending_play:    bool,
	// A seek asked for while loading, applied once the file is loaded.
	pending_seek:    bool,
	pending_secs:    f64,
	hold_until_ms:   i64,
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
	// A frame step waiting for a seek or load to settle: 1 forward, -1 back, 0 none.
	step:            int,
	// Until then frame steps and viewer_hold_restore wait for a seek that leaves the playhead where it is to
	// land (viewer_await_seek).
	await_seek_until_ms: i64,
	// The previous/next frame key held (1 forward, -1 back, 0 none) since `frame_key_since_ms`, and whether
	// it has turned into slow playback that way (viewer_frame_key).
	frame_key_dir:      int,
	frame_key_since_ms: i64,
	frame_key_playing:  bool,
	// A frame-key hold turned the audio track off, or switched a backward hold to software decoding, and
	// viewer_hold_restore has not put it back yet.
	hold_audio_off:     bool,
	hold_software:      bool,
	// Space and a press on the video: held, they play at VIEWER_FAST_SPEED (viewer_fast_hold).
	space_hold:         Viewer_Fast_Hold,
	click_hold:         Viewer_Fast_Hold,
	// The event the last event seek went to (viewer_seek_event), which the next and previous event are
	// counted from while the playhead leads up to it.
	event_ms:           i64,
	has_event:          bool,
	// Whether the pointer was on the bare video (no control or popup over it) at the last viewer_draw, and
	// when it last moved: resting there for config.cursor_hide_ms hides it (viewer_cursor_hidden).
	hovered:            bool,
	pointer_moved_at:   time.Tick,
	// Play clip is playing the clip range: playback pauses at its end. Any seek or play change ends it.
	playing_clip:       bool,
}

// A press that plays fast while held: whether it is down and since when, whether it has turned into fast
// playback, and the play state to return to on release.
Viewer_Fast_Hold :: struct {
	down:        bool,
	since_ms:    i64,
	fast:        bool,
	was_playing: bool,
}

// How long Space or a press on the video is held before it plays fast instead of toggling play, and how fast.
VIEWER_FAST_HOLD_MS :: 300
VIEWER_FAST_SPEED :: 2.0

/*
Runs one fast-play press each frame: `pressed` is a new press this frame (key repeats are ignored while
down) and `held` whether it is still down. A short press reports `tapped` on release, for the caller to
toggle play; held past VIEWER_FAST_HOLD_MS it plays at VIEWER_FAST_SPEED, and the release puts the speed and
the play state from before back.
*/
viewer_fast_hold :: proc(a: ^App, h: ^Viewer_Fast_Hold, pressed, held: bool) -> (tapped: bool) {
	v := &a.viewer
	if pressed && !h.down {
		h.down, h.since_ms = true, a.now_ms
	}
	if !h.down {return false}
	if held {
		if !h.fast && a.now_ms - h.since_ms >= VIEWER_FAST_HOLD_MS && v.player_ready && !v.suspended {
			h.fast, h.was_playing = true, v.playing
			viewer_set_playing(a, true)
			mpv.player_set_speed(&v.player, VIEWER_FAST_SPEED)
		}
		// Frames keep coming until the hold turns into playback, which draws on its own.
		if !h.fast {a.dirty = true}
		return false
	}
	h.down = false
	if !h.fast {return true}
	h.fast = false
	// Pausing first lets viewer_apply_speed drop the sound queued at 2x, which would hurry the picture when
	// play resumes.
	if !h.was_playing {viewer_set_playing(a, false)}
	if v.player_ready {viewer_apply_speed(a, v.speed)}
	return false
}

// viewer_fast_playing reports fast playback from a held Space or press on the video.
viewer_fast_playing :: proc(a: ^App) -> bool {
	return a.viewer.space_hold.fast || a.viewer.click_hold.fast
}

viewer_init :: proc(a: ^App) {
	a.viewer.speed = 1
	a.viewer.parts = make([dynamic]Viewer_Part)
}

viewer_destroy :: proc(a: ^App) {
	v := &a.viewer
	if v.player_ready {
		mpv.player_destroy(&v.player)
	}
	if v.texture != nil && a.device != nil {
		render.image_target_release(a.device, VIEWER_IMAGE_KEY)
	}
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
	v.texture, v.target_size, v.frame_ready = nil, {}, false
	v.source, v.pending, v.pending_seek, v.load_failed = .None, false, false, false
	// The new player starts with its audio track and decoder.
	v.hold_audio_off, v.hold_software = false, false
}

// viewer_poll takes mpv's news: finishes pending loads, follows the playhead, keeps the loaded EDL in step
// with the buffer under the reload policy (contract §6, E7-E9, E26) and creates the player lazily.
viewer_poll :: proc(a: ^App) {
	v := &a.viewer
	desired := viewer_desired_parts(a)
	if !v.player_ready {
		if (len(desired) == 0 && !v.preview) || v.suspended || !viewer_ensure_player(a) {
			return
		}
	}
	p := &v.player
	mpv.player_poll(p)
	if v.pending {
		if p.state.error != .Success {
			// A failed load stops playback without a message, as the prototype did (E27).
			v.pending, v.pending_seek, v.playing = false, false, false
			v.source, v.load_failed, v.frame_ready = .None, true, false
		} else if p.state.loaded {
			v.pending = false
			// The loaded file starts where `start=` asked; a seek asked for meanwhile goes after it.
			if v.pending_seek {
				mpv.player_seek(p, v.pending_secs, true)
				v.pending_seek = false
			}
			v.hold_until_ms = a.now_ms + VIEWER_SEEK_HOLD_MS
			mpv.player_set_pause(p, !v.pending_play)
			v.playing = v.pending_play
			v.settle_until_ms = a.now_ms + VIEWER_SETTLE_MS
		}
	}
	viewer_hold_restore(a)
	viewer_step_issue(a)
	was_stale := v.stale
	v.stale = !viewer_parts_equal(v.parts[:], desired)
	if v.stale && !was_stale {
		v.load_failed = false
	}
	if v.suspended {
		return
	}
	if v.preview {
		if v.source != .Preview && !v.load_failed {
			viewer_load(a, .Preview, v.preview_path, 0, v.playing, "clip preview")
		} else if v.source == .Preview && !v.pending && v.playing && p.state.eof {
			v.playing = false
		}
		return
	}
	if len(desired) == 0 {
		if v.source != .None {
			mpv.player_command(p, "stop")
			v.source, v.pending, v.playing, v.frame_ready = .None, false, false, false
			viewer_parts_clear(v)
		}
		return
	}
	if v.source != .Buffer {
		if !v.load_failed {
			viewer_load_buffer(a, viewer_target_ms(a), v.playing, "buffer source")
		}
		return
	}
	if v.pending {
		return
	}
	if a.now_ms >= v.hold_until_ms && !p.state.seeking && p.state.loaded {
		v.position_ms = viewer_parts_ms(v.parts[:], p.state.time_pos)
		v.has_position = true
	}
	if v.playing_clip && v.playing && v.has_position && range_valid(a) && v.position_ms >= a.buf.range.out_ms {
		viewer_set_playing(a, false)
	}
	if _, kept := viewer_parts_secs(desired, v.position_ms); !kept {
		// The playhead's segment was pruned or deleted: move to where the buffer now continues (E1).
		viewer_load_buffer(a, viewer_target_ms(a), v.playing, "playhead segment removed")
		return
	}
	at_end := p.state.eof || (p.state.loaded && p.state.time_pos >= v.parts_length - VIEWER_END_SLACK)
	if v.playing && at_end {
		secs, _ := viewer_parts_secs(desired, v.position_ms)
		if v.stale && secs < viewer_parts_total(desired) - VIEWER_MORE_SECS {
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
	if v.box_size.x < 2 || v.box_size.y < 2 {
		return
	}
	if v.texture == nil || v.target_size != v.box_size {
		texture, err := render.image_target(a.device, VIEWER_IMAGE_KEY, v.box_size.x, v.box_size.y)
		if err != .None {
			log.errorf("making the viewer texture failed: %v", err)
			v.texture, v.target_size = nil, {}
			return
		}
		v.texture, v.target_size, v.frame_ready = texture, v.box_size, false
	}
	if v.source == .None {
		return
	}
	// Until the new source has its first frame, the target keeps the previous picture (a reload or a clip
	// preview switch would otherwise flash the blank between files).
	waiting := !v.player.state.restarted && a.now_ms - v.load_started_ms < VIEWER_FIRST_FRAME_WAIT_MS
	if waiting && v.frame_ready {
		return
	}
	if mpv.player_render(&v.player, v.texture, v.target_size.x, v.target_size.y) {
		v.frame_ready = true
	}
}

// viewer_draw lays out the strict 16:9 box centred in `slot` (spec-buffer-ui 2.2) and draws the video, its
// outline, the clip preview badge or the empty-state card.
viewer_draw :: proc(a: ^App, slot: Rect) {
	v := &a.viewer
	pal := palette(a)
	v.hovered = false
	h := min(slot.height, slot.width * 9 / 16)
	w := math.floor(h * 16 / 9 / 2) * 2
	h = math.round(w * 9 / 16)
	if w < 2 || h < 2 {
		v.box_size = {}
		return
	}
	box := Rect{math.round(slot.x + (slot.width - w) / 2), math.round(slot.y + (slot.height - h) / 2), w, h}
	v.box, v.box_size = box, {int(w), int(h)}
	// Fullscreen video fills the window edge to edge, without the framed box's rounding and outline.
	fullscreen := app_fullscreen(a)
	radius := 0 if fullscreen else dp(a, ISLAND_RADIUS)
	if !fullscreen {
		glow(a, box, pal.scrim, radius, dp(a, 16))
	}
	fill(a, box, pal.video_bg, radius)
	media := viewer_has_media(a)
	if media && v.source != .None && v.frame_ready && v.texture != nil && v.target_size == v.box_size {
		layer_push(a, box)
		// A rounded clip inside the pushed layer rounds the video's corners like the outline.
		_ = render.push_layer(&a.list, box, radius)
		_ = render.push_image(&a.list, {rect = box, uv = {0, 0, 1, 1}, key = VIEWER_IMAGE_KEY})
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

// Notes pointer movement, which brings a hidden cursor back.
viewer_pointer_moved :: proc(a: ^App) {
	a.viewer.pointer_moved_at = host.clock_now(&a.clock)
}

// Whether the cursor hides now: it has rested on the video for the Hide Cursor setting.
viewer_cursor_hidden :: proc(a: ^App) -> bool {
	delay, ok := viewer_cursor_delay(a)
	return ok && time.tick_diff(a.viewer.pointer_moved_at, a.ui.now) >= delay
}

// When the resting cursor hides, so the loop wakes for it with nothing else to do.
viewer_cursor_deadline :: proc(a: ^App) -> (deadline: time.Tick, found: bool) {
	delay := viewer_cursor_delay(a) or_return
	if viewer_cursor_hidden(a) {return}
	return time.tick_add(a.viewer.pointer_moved_at, delay), true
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
	if v.playing || v.pending || v.step != 0 || v.player.state.seeking || a.now_ms < v.settle_until_ms {
		return true
	}
	loading := !v.player.state.restarted && a.now_ms - v.load_started_ms < VIEWER_FIRST_FRAME_WAIT_MS
	if v.source != .None && loading {
		return true
	}
	return v.source != .None && v.box_size != v.target_size
}

// viewer_current_ms is the playhead as an absolute time, kept on the buffer (the remembered position while
// previewing a clip); without a playhead yet it is the buffer start. False when the buffer is empty.
viewer_current_ms :: proc(a: ^App) -> (ms: i64, ok: bool) {
	if len(a.track.items) == 0 {
		return 0, false
	}
	return viewer_target_ms(a), true
}

// viewer_position_secs is the playhead on `a.track` in timeline seconds.
viewer_position_secs :: proc(a: ^App) -> f64 {
	ms, ok := viewer_current_ms(a)
	if !ok {
		return 0
	}
	return timeline.abs_to_pos_snapped(a.track, ms)
}

// How far before an event a seek to it lands, so the moments leading up to it play (E21).
EVENT_PREROLL_MS :: 5000

// viewer_seek_event moves the playhead EVENT_PREROLL_MS before the event at `event_ms` and remembers the
// event for viewer_event_anchor_ms.
viewer_seek_event :: proc(a: ^App, event_ms: i64) {
	viewer_seek_ms(a, event_ms - EVENT_PREROLL_MS)
	a.viewer.event_ms, a.viewer.has_event = event_ms, true
}

// viewer_event_anchor_ms is where the next and previous event are counted from: the event the last event
// seek went to while the playhead still leads up to it (a seek clamped into the buffer lands later, but
// before the event), else the playhead.
viewer_event_anchor_ms :: proc(a: ^App) -> (ms: i64, ok: bool) {
	ms = viewer_current_ms(a) or_return
	v := &a.viewer
	if v.has_event && ms >= v.event_ms - EVENT_PREROLL_MS && ms <= v.event_ms {return v.event_ms, true}
	return ms, true
}

// viewer_seek_ms moves the playhead to absolute time `ms`, leaving clip preview first, and lets the timeline
// follow it again. A time in a gap goes to the next segment's start, one outside the buffer to its nearer end
// (E22). Inexact seeks go to keyframes for live scrubbing; only a target outside the loaded EDL reloads.
viewer_seek_ms :: proc(a: ^App, ms: i64, exact := true) {
	v := &a.viewer
	item, offset := timeline.locate_abs(a.track, ms)
	if item < 0 {
		return
	}
	timeline_follow(a)
	v.playing_clip = false
	target := a.track.items[item].start_ms + i64(math.round(offset * 1000))
	v.position_ms, v.has_position = target, true
	v.load_failed = false
	if v.preview {
		viewer_preview_free(v)
		viewer_load_buffer(a, target, v.playing, "left clip preview")
		return
	}
	if !v.player_ready || v.suspended {
		return
	}
	if v.pending {
		if v.source == .Buffer {
			secs, _ := viewer_parts_secs(v.parts[:], target)
			v.pending_seek, v.pending_secs = true, secs
		}
		return
	}
	secs, inside := viewer_parts_secs(v.parts[:], target)
	if v.source == .Buffer && inside {
		mpv.player_seek(&v.player, secs, exact)
		v.hold_until_ms = a.now_ms + VIEWER_SEEK_HOLD_MS
		v.settle_until_ms = a.now_ms + VIEWER_SETTLE_MS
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
	if !range_valid(a) {return}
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
	v.load_failed = false
	if !v.player_ready || v.source == .None {
		// The next poll loads the source with this play state.
		return
	}
	if v.pending {
		v.pending_play = playing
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
	if v.player_ready && !v.frame_key_playing {
		viewer_apply_speed(a, v.speed)
	}
}

/*
Gives mpv `speed`. While playing, the sound already queued at the old speed carries straight on and the
picture stays within a few frames of it (VIEWER_AUDIO_BUFFER_SECS). Paused, that sound would hurry or hold
the picture when play resumes, so an exact seek in place drops it, leaving the frame shown; a seek already
in flight drops it anyway, and a second one could swallow a frame step asked for between them.
*/
@(private = "file")
viewer_apply_speed :: proc(a: ^App, speed: f64) {
	v := &a.viewer
	p := &v.player
	if !mpv.player_set_speed(p, speed) || v.playing || v.source == .None || v.pending {return}
	if p.state.seeking || a.now_ms < v.hold_until_ms || viewer_awaiting_seek(a) {return}
	mpv.player_refresh_seek(p)
	viewer_await_seek(a)
}

// Notes a seek mpv makes while the playhead stays (a refresh, turning round, a new decoder, a step back):
// frame steps wait for it to land, as mpv drops a step asked for meanwhile and may not report the seek at
// once, and so does viewer_hold_restore; VIEWER_AWAIT_SEEK_MS at most.
@(private = "file")
viewer_await_seek :: proc(a: ^App) {
	a.viewer.player.state.restarted = false
	a.viewer.await_seek_until_ms = a.now_ms + VIEWER_AWAIT_SEEK_MS
}

// Whether a seek viewer_await_seek noted is still in flight.
@(private = "file")
viewer_awaiting_seek :: proc(a: ^App) -> bool {
	return !a.viewer.player.state.restarted && a.now_ms < a.viewer.await_seek_until_ms
}

// viewer_volume is the buffer playback volume, 0-100, kept in the config so it lasts across runs.
viewer_volume :: proc(a: ^App) -> int {
	return clamp(a.config.buffer_volume, 0, 100)
}

viewer_muted :: proc(a: ^App) -> bool {
	return a.config.buffer_muted
}

// viewer_set_volume sets the buffer playback volume (clamped to 0-100); a level above 0 also unmutes. The
// config is saved shortly after the last change. In fullscreen the timeline comes out briefly to show the
// level, also when it is already at the end it was pushed towards.
viewer_set_volume :: proc(a: ^App, volume: int) {
	fullscreen_flash(a, .Bottom)
	level := clamp(volume, 0, 100)
	if level == a.config.buffer_volume && !(level > 0 && a.config.buffer_muted) {
		return
	}
	a.config.buffer_volume = level
	if level > 0 {
		a.config.buffer_muted = false
	}
	viewer_apply_volume(a)
	services_config_changed(a)
}

viewer_set_muted :: proc(a: ^App, muted: bool) {
	fullscreen_flash(a, .Bottom)
	if a.config.buffer_muted == muted {
		return
	}
	a.config.buffer_muted = muted
	viewer_apply_volume(a)
	services_config_changed(a)
}

viewer_toggle_mute :: proc(a: ^App) {
	viewer_set_muted(a, !a.config.buffer_muted)
}

// viewer_apply_volume hands the configured level and mute to mpv: at creation, after every load and on
// every change, so the level never falls back to mpv's default.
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
// polls. mpv drops a step asked for while a seek or load is still settling, so such a step waits in `step`
// for viewer_poll.
viewer_step_frame :: proc(a: ^App, forward: bool) {
	v := &a.viewer
	if !v.player_ready || v.source == .None || v.suspended {
		return
	}
	v.playing, v.pending_play = false, false
	mpv.player_set_pause(&v.player, true)
	v.step = 1 if forward else -1
	viewer_step_issue(a)
}

// viewer_step_issue sends the waiting frame step once no load or seek is in flight.
@(private = "file")
viewer_step_issue :: proc(a: ^App) {
	v := &a.viewer
	waiting := v.pending || v.player.state.seeking || a.now_ms < v.hold_until_ms || viewer_awaiting_seek(a)
	if v.step == 0 || waiting {return}
	mpv.player_command(&v.player, "frame-step" if v.step > 0 else "frame-back-step")
	// Stepping back is an exact seek.
	if v.step < 0 {viewer_await_seek(a)}
	v.step = 0
	// A step is a tiny seek: every position reported from now on is the stepped frame's, so none is held.
	v.hold_until_ms = a.now_ms
	v.settle_until_ms = a.now_ms + VIEWER_SETTLE_MS
}

// How long a frame key is held before it plays slowly instead of stepping once.
VIEWER_FRAME_KEY_HOLD_MS :: 300

/*
Runs the previous/next frame keys each frame: `pressed` is the direction of a press this frame (key
repeats included, 0 for none) and `held` the direction held now (0 for none). A new press steps one
frame; held past VIEWER_FRAME_KEY_HOLD_MS it plays that way, backward too, without sound, at the configured
percent of normal speed, and releasing it pauses on the frame reached.
*/
viewer_frame_key :: proc(a: ^App, pressed, held: int) {
	v := &a.viewer
	if v.frame_key_playing && held != v.frame_key_dir {viewer_frame_key_stop(a)}
	if held == 0 {
		v.frame_key_dir = 0
		return
	}
	// Frames keep coming until the hold turns into playback, which draws on its own.
	if !v.frame_key_playing {a.dirty = true}
	if pressed != 0 && pressed != v.frame_key_dir {
		viewer_step_frame(a, pressed > 0)
		v.frame_key_dir, v.frame_key_since_ms = pressed, a.now_ms
		return
	}
	hold_done := a.now_ms - v.frame_key_since_ms >= VIEWER_FRAME_KEY_HOLD_MS
	if !v.frame_key_playing && v.frame_key_dir == held && hold_done {viewer_frame_key_start(a)}
}

// viewer_frame_key_playing reports slow playback from a held frame key, which the timeline follows.
viewer_frame_key_playing :: proc(a: ^App) -> bool {
	return a.viewer.frame_key_playing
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
	if !v.player_ready || v.source == .None || v.suspended || v.pending {return}
	p := &v.player
	v.step = 0
	v.frame_key_playing = true
	timeline_follow(a)
	if !v.hold_audio_off {
		mpv.player_set_audio(p, false)
		v.hold_audio_off = true
	}
	backward := v.frame_key_dir < 0
	if backward && !v.hold_software && viewer_player_options(a).hwdec != "no" {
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
	v.frame_key_playing = false
	if !v.player_ready {return}
	p := &v.player
	mpv.player_set_pause(p, true)
	if v.frame_key_dir < 0 {
		mpv.player_set_backward(p, false)
		viewer_await_seek(a)
	}
	mpv.player_set_speed(p, v.speed)
}

/*
Puts back what a frame-key hold switched off, one change at a time once mpv has nothing in flight: first
the hardware decoder, whose change seeks to the frame shown, then the audio track, which, turned on while a
seek is in flight, lands the picture on a later keyframe. `now` puts both back at once, for a load that
replaces the file anyway.
*/
@(private = "file")
viewer_hold_restore :: proc(a: ^App, now := false) {
	v := &a.viewer
	if v.frame_key_playing || !(v.hold_software || v.hold_audio_off) {return}
	p := &v.player
	idle := !v.pending && v.step == 0 && !p.state.seeking && a.now_ms >= v.hold_until_ms
	idle = idle && !viewer_awaiting_seek(a)
	if !now && !idle {return}
	if v.hold_software {
		v.hold_software = false
		mpv.player_set_hwdec(p, viewer_player_options(a).hwdec)
		if !now {
			viewer_await_seek(a)
			return
		}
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
	v.load_failed = false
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
	v.playing, v.pending_play = false, false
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

// viewer_has_media reports whether there is anything to show: buffer segments or a previewed clip.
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
	item, offset := timeline.locate_abs(a.track, v.position_ms)
	return a.track.items[item].start_ms + i64(math.round(offset * 1000))
}

// viewer_player_options are the options every buffer player starts with: hardware decoding where the device
// supports it, software on WARP; no sound on the headless test platform.
viewer_player_options :: proc(a: ^App) -> mpv.Player_Options {
	options := mpv.Player_Options {
		hwdec            = "d3d11va",
		ao               = "null" if platform.HEADLESS else "",
		shader_cache_dir = a.paths.shader_cache_dir,
		audio_buffer     = VIEWER_AUDIO_BUFFER_SECS,
	}
	if a.driver == .Warp || render.device_driver(a.device) == .Warp || .Video not_in a.device_options {
		options.hwdec = "no"
	}
	return options
}

// viewer_ensure_player makes the player on the current device.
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
	options := viewer_player_options(a)
	if err := mpv.player_create(&v.player, native, host.waker_platform(&a.desktop), options); err != .None {
		log.errorf("the viewer could not start mpv: %v", err)
		v.player_failed = true
		return false
	}
	v.player_ready = true
	mpv.player_set_speed(&v.player, v.speed)
	viewer_apply_volume(a)
	return true
}

// viewer_load replaces the player's source with `url`, starting at `secs` without first showing frame 0, and
// marks the load pending until mpv reports it loaded. The previous picture stays in the target until the new
// source has a frame (viewer_render). Every load is logged with its reason, so the reload cadence shows.
@(private = "file")
viewer_load :: proc(a: ^App, source: Viewer_Source, url: string, secs: f64, play: bool, reason: string) {
	v := &a.viewer
	p := &v.player
	// The new file starts with the audio track and decoder a finished hold would have put back.
	viewer_hold_restore(a, now = true)
	p.state.loaded, p.state.eof, p.state.error, p.state.restarted = false, false, .Success, false
	mpv.player_set_pause(p, true)
	mpv.player_command(p, "loadfile", url, "replace", "-1", fmt.tprintf("start=%.3f", max(secs, 0)))
	viewer_apply_volume(a)
	v.source = source
	v.pending, v.pending_play, v.pending_seek = true, play, false
	v.playing = play
	v.loads += 1
	v.load_started_ms = a.now_ms
	v.settle_until_ms = a.now_ms + VIEWER_SETTLE_MS
	log.infof("viewer load #%d (%v at %.3f s): %s", v.loads, source, secs, reason)
}

// viewer_load_buffer loads an EDL of every current segment and starts it at absolute time `target_ms`.
@(private = "file")
viewer_load_buffer :: proc(a: ^App, target_ms: i64, play: bool, reason: string) {
	v := &a.viewer
	desired := viewer_desired_parts(a)
	if len(desired) == 0 || !v.player_ready || v.suspended {
		return
	}
	url := viewer_parts_take(&v.parts, desired)
	v.parts_length = viewer_parts_total(v.parts[:])
	v.stale = false
	secs, _ := viewer_parts_secs(v.parts[:], target_ms)
	v.position_ms, v.has_position = viewer_parts_ms(v.parts[:], secs), true
	viewer_load(a, .Buffer, url, secs, play, reason)
}

// viewer_parts_take replaces `parts` with owned copies of `desired` and returns the EDL URL that plays them,
// in frame scratch.
viewer_parts_take :: proc(parts: ^[dynamic]Viewer_Part, desired: []Viewer_Part) -> string {
	viewer_parts_free(parts)
	edl := make([]mpv.Edl_Part, len(desired), context.temp_allocator)
	for part, i in desired {
		append(parts, Viewer_Part{path = strings.clone(part.path), start_ms = part.start_ms, length = part.length})
		edl[i] = {path = part.path, start = 0, length = part.length}
	}
	return mpv.edl_url(edl, context.temp_allocator)
}

// viewer_parts_free frees the paths of `parts` and empties it.
viewer_parts_free :: proc(parts: ^[dynamic]Viewer_Part) {
	for part in parts {
		delete(part.path)
	}
	clear(parts)
}

// viewer_desired_parts is the EDL the buffer needs now: every segment with media, the still-written one at
// the length already on disk. Paths are borrowed from the snapshot; the slice is frame scratch.
viewer_desired_parts :: proc(a: ^App) -> []Viewer_Part {
	segments := services_segments(a)
	parts := make([dynamic]Viewer_Part, 0, len(segments), context.temp_allocator)
	for s in segments {
		length := s.duration_secs
		if s.is_active {
			length = max(length, f64(s.modified_ms - s.start_ms) / 1000)
		}
		if !(length > 0) || math.is_inf(length) {
			continue
		}
		append(&parts, Viewer_Part{path = s.path, start_ms = s.start_ms, length = length})
	}
	return parts[:]
}

viewer_parts_equal :: proc(x, y: []Viewer_Part) -> bool {
	if len(x) != len(y) {
		return false
	}
	for part, i in x {
		if part.path != y[i].path || part.start_ms != y[i].start_ms || abs(part.length - y[i].length) > 0.001 {
			return false
		}
	}
	return true
}

@(private = "file")
viewer_parts_total :: proc(parts: []Viewer_Part) -> f64 {
	total: f64
	for part in parts {
		total += part.length
	}
	return total
}

// viewer_parts_secs is where absolute time `ms` sits on the EDL of `parts`. `inside` is false when the time
// is not in any part: then `secs` is the start of the next part, or the end.
viewer_parts_secs :: proc(parts: []Viewer_Part, ms: i64) -> (secs: f64, inside: bool) {
	begin: f64
	for part in parts {
		if ms < part.start_ms {
			return begin, false
		}
		if ms <= part.start_ms + i64(part.length * 1000) {
			return begin + clamp(f64(ms - part.start_ms) / 1000, 0, part.length), true
		}
		begin += part.length
	}
	return begin, false
}

// viewer_parts_ms is the absolute time at EDL position `secs` of `parts`.
@(private = "file")
viewer_parts_ms :: proc(parts: []Viewer_Part, secs: f64) -> i64 {
	begin: f64
	for part in parts {
		if secs < begin + part.length {
			return part.start_ms + i64(math.round(max(secs - begin, 0) * 1000))
		}
		begin += part.length
	}
	if len(parts) == 0 {
		return 0
	}
	last := parts[len(parts) - 1]
	return last.start_ms + i64(math.round(last.length * 1000))
}

@(private = "file")
viewer_parts_clear :: proc(v: ^Viewer) {
	viewer_parts_free(&v.parts)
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
