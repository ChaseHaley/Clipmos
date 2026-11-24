package main

// The timeline's hover thumbnail: while the pointer is over the bare timeline track, a picture of the footage
// under it shows above the timeline with that moment's clock and follows the pointer. A silent second mpv
// player keeps its own EDL of the buffer, as the viewer does, and seeks it to the hovered time: to a keyframe
// while the pointer moves, so the picture keeps up, then exactly once the pointer rests. The viewer and its
// playhead never move. The player is made on the first hover and kept until exit or a device loss.

import "core:fmt"
import "core:log"
import "core:math"
import "cosmos:host"
import "cosmos:render"
import "cosmos:ui"
import "clipmos:mpv"

// THUMBNAIL_IMAGE_KEY names the texture the thumbnail player renders into.
THUMBNAIL_IMAGE_KEY :: render.IMAGE_KEY_TARGET | 0x5448

// The picture's width; its height follows at 16:9.
@(private = "file")
THUMBNAIL_WIDTH_DIPS :: 240

// How long the hovered time stays put before the keyframe picture is replaced by the exact frame.
THUMBNAIL_REST_MS :: 120

// How long after asking mpv for a picture frames keep being drawn so it shows.
@(private = "file")
THUMBNAIL_SETTLE_MS :: 300

// Timeline_Thumbnail is the hover thumbnail's player and state. The player stays at one address inside App,
// as mpv's callbacks require.
Timeline_Thumbnail :: struct {
	player:        mpv.Player,
	player_ready:  bool,
	// Creating the player failed on this device; it is retried only after a device change.
	player_failed: bool,
	texture:       rawptr,
	target_size:   [2]int,
	// The texture holds a picture of the buffer.
	frame_ready:   bool,
	// The segments the loaded (or last attempted) EDL plays. `loaded` while that EDL is the player's,
	// `pending` until mpv reports it loaded; a failed load is retried only once the buffer changes.
	parts:         [dynamic]Viewer_Part,
	loaded:        bool,
	pending:       bool,
	load_failed:   bool,
	// timeline_draw found the pointer over the bare track this frame (`seen`) at absolute time `hover_ms`,
	// window x `hover_x`, with the timeline's top at `top`. thumbnail_draw turns `seen` into `hovered`,
	// which the next poll and render act on.
	seen:          bool,
	hovered:       bool,
	hover_ms:      i64,
	hover_x:       f32,
	top:           f32,
	// The time mpv was last asked to show, whether exactly, and when.
	sought_ms:     i64,
	exact:         bool,
	asked_ms:      i64,
}

thumbnail_destroy :: proc(a: ^App) {
	t := &a.thumbnail
	if t.player_ready {
		mpv.player_destroy(&t.player)
	}
	if t.texture != nil && a.device != nil {
		render.image_target_release(a.device, THUMBNAIL_IMAGE_KEY)
	}
	viewer_parts_free(&t.parts)
	delete(t.parts)
	t^ = {}
}

// thumbnail_device_lost drops the player and its texture, which belong to the lost device; the next hover
// makes them again on the new one.
thumbnail_device_lost :: proc(a: ^App) {
	t := &a.thumbnail
	if t.player_ready {
		mpv.player_destroy(&t.player)
	}
	t.player_ready, t.player_failed = false, false
	t.texture, t.target_size, t.frame_ready = nil, {}, false
	t.loaded, t.pending, t.load_failed = false, false, false
	viewer_parts_free(&t.parts)
}

// thumbnail_hover shows the thumbnail this frame for absolute time `ms`, under window x `x`, above a timeline
// whose top is at `top`.
thumbnail_hover :: proc(a: ^App, ms: i64, x, top: f32) {
	t := &a.thumbnail
	t.seen, t.hover_ms, t.hover_x, t.top = true, ms, x, top
}

// thumbnail_poll takes mpv's news and, while hovered, brings the player to the hovered time: a load when its
// EDL does not cover it, else a keyframe seek for a new time and an exact one once it rests.
thumbnail_poll :: proc(a: ^App) {
	t := &a.thumbnail
	if t.player_ready {
		mpv.player_poll(&t.player)
	}
	if !t.hovered {
		return
	}
	desired := viewer_desired_parts(a)
	if len(desired) == 0 || !thumbnail_ensure_player(a) {
		return
	}
	p := &t.player
	if t.pending {
		if p.state.error != .Success {
			t.pending, t.loaded, t.load_failed = false, false, true
		} else if p.state.loaded {
			t.pending = false
		}
		return
	}
	secs, inside := viewer_parts_secs(t.parts[:], t.hover_ms)
	same := viewer_parts_equal(t.parts[:], desired)
	if !t.loaded || (!inside && !same) {
		if !(t.load_failed && same) {
			thumbnail_load(a, desired)
		}
		return
	}
	if t.hover_ms != t.sought_ms {
		thumbnail_seek(a, secs, false)
	} else if !t.exact && a.now_ms - t.asked_ms >= THUMBNAIL_REST_MS {
		thumbnail_seek(a, secs, true)
	}
}

// thumbnail_render lets mpv draw the hovered picture into the thumbnail's texture, between frames on the UI
// thread. Until the first one arrives the texture keeps the last picture.
thumbnail_render :: proc(a: ^App) {
	t := &a.thumbnail
	if !t.player_ready || !t.hovered || a.device == nil {
		return
	}
	size := thumbnail_size(a)
	if t.texture == nil || t.target_size != size {
		texture, err := render.image_target(a.device, THUMBNAIL_IMAGE_KEY, size.x, size.y)
		if err != .None {
			log.errorf("making the timeline thumbnail texture failed: %v", err)
			t.texture, t.target_size = nil, {}
			return
		}
		t.texture, t.target_size, t.frame_ready = texture, size, false
	}
	if t.pending || !t.loaded || !t.player.state.restarted {
		return
	}
	if mpv.player_render(&t.player, t.texture, size.x, size.y) {
		t.frame_ready = true
	}
}

// thumbnail_wants_frames keeps frames coming while the hovered picture is on its way.
thumbnail_wants_frames :: proc(a: ^App) -> bool {
	t := &a.thumbnail
	if !t.player_ready || !t.hovered {
		return false
	}
	return t.pending || t.player.state.seeking || !t.exact || a.now_ms - t.asked_ms < THUMBNAIL_SETTLE_MS
}

// thumbnail_draw draws the thumbnail timeline_draw asked for this frame, over every view: a raised card
// centred on the pointer just above the timeline, kept inside the window, with the picture (black until the
// first arrives) and the hovered moment's clock below it.
thumbnail_draw :: proc(a: ^App) {
	t := &a.thumbnail
	t.hovered, t.seen = t.seen, false
	if !t.hovered {
		return
	}
	pal := palette(a)
	size := thumbnail_size(a)
	pad := math.round(dp(a, 4))
	label_h := math.round(dp(a, 22))
	picture_w, picture_h := f32(size.x), f32(size.y)
	width, height := picture_w + 2 * pad, pad + picture_h + label_h
	x := clamp(math.round(t.hover_x - width / 2), 0, max(0, f32(a.width) - width))
	y := max(0, math.round(t.top - dp(a, 6) - height))
	card := Rect{x, y, width, height}
	picture := Rect{x + pad, y + pad, picture_w, picture_h}

	layer_push(a, Rect{0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	radius := ui.RADIUS_OVERLAY * a.scale
	glow(a, card, pal.scrim, radius, dp(a, 12))
	fill(a, card, pal.surface_raised, radius)
	stroke(a, card, pal.border, radius, 1)
	picture_radius := ui.RADIUS_CONTROL * a.scale
	fill(a, picture, pal.video_bg, picture_radius)
	if t.frame_ready && t.texture != nil && t.target_size == size {
		layer_push(a, picture)
		_ = render.push_layer(&a.list, picture, picture_radius)
		_ = render.push_image(&a.list, {rect = picture, uv = {0, 0, 1, 1}, key = THUMBNAIL_IMAGE_KEY})
		layer_pop(a)
	}
	label := Rect{x, picture.y + picture_h, width, label_h}
	text(a, label, timeline_clock_text(t.hover_ms), .Small, pal.text, .Center)
}

// thumbnail_size is the picture's size in physical pixels: THUMBNAIL_WIDTH_DIPS wide, even, at 16:9.
@(private = "file")
thumbnail_size :: proc(a: ^App) -> [2]int {
	width := int(math.round(dp(a, THUMBNAIL_WIDTH_DIPS) / 2)) * 2
	return {width, int(math.round(f32(width) * 9 / 16))}
}

// thumbnail_ensure_player makes the silent, paused player on the current device.
@(private = "file")
thumbnail_ensure_player :: proc(a: ^App) -> bool {
	t := &a.thumbnail
	if t.player_ready {
		return true
	}
	if t.player_failed || a.device == nil {
		return false
	}
	native, _ := render.device_native_handles(a.device)
	options := viewer_player_options(a)
	options.ao = "null"
	if err := mpv.player_create(&t.player, native, host.waker_platform(&a.desktop), options); err != .None {
		log.errorf("the timeline thumbnail could not start mpv: %v", err)
		t.player_failed = true
		return false
	}
	t.player_ready = true
	mpv.player_set_pause(&t.player, true)
	mpv.player_set_audio(&t.player, false)
	return true
}

// thumbnail_load loads an EDL of `desired`, the buffer's current segments, starting exactly at the hovered
// time.
@(private = "file")
thumbnail_load :: proc(a: ^App, desired: []Viewer_Part) {
	t := &a.thumbnail
	p := &t.player
	url := viewer_parts_take(&t.parts, desired)
	secs, _ := viewer_parts_secs(t.parts[:], t.hover_ms)
	p.state.loaded, p.state.eof, p.state.error, p.state.restarted = false, false, .Success, false
	mpv.player_command(p, "loadfile", url, "replace", "-1", fmt.tprintf("start=%.3f", max(secs, 0)))
	t.loaded, t.pending, t.load_failed = true, true, false
	t.sought_ms, t.exact, t.asked_ms = t.hover_ms, true, a.now_ms
}

@(private = "file")
thumbnail_seek :: proc(a: ^App, secs: f64, exact: bool) {
	t := &a.thumbnail
	mpv.player_seek(&t.player, secs, exact)
	t.sought_ms, t.exact, t.asked_ms = t.hover_ms, exact, a.now_ms
}
