package main

// The timeline's hover thumbnail: while the pointer is over the bare timeline track, a picture of the footage
// under it shows above the timeline with that moment's clock and follows the pointer. A silent second mpv
// player keeps its own EDL of the buffer, as the viewer does, and seeks it to the hovered time: to a keyframe
// while the pointer moves, so the picture keeps up, then exactly once the pointer rests. The viewer and its
// playhead never move. The player is made on the first hover and kept until exit.
//
// What it costs the playing viewer, measured on 1440p60 recordings like the owner's:
// - One seek is in flight at a time. Each flushes mpv's decoder and decodes from a keyframe; asking at every
//   frame kept mpv decoding without end and finished few pictures.
// - The player stays off the UI thread and the app's device: it decodes with d3d11va-copy on a device of
//   mpv's own, scales each frame to the thumbnail's size in software and hands the picture over as RGBA
//   pixels, which become an image. Rendered on the app's device, its decoder's rebuild at every segment
//   boundary held the UI thread for about 40 ms.
// - mpv makes a hardware decoder afresh for every segment file it enters, and making one stalls the GPU's
//   video decoding for every program, the viewer's included. Moving into another segment therefore waits
//   until THUMBNAIL_SEGMENT_SWITCH_MS have passed since the last switch; within a segment pictures follow
//   the pointer as fast as mpv makes them.

import "core:fmt"
import "core:log"
import "core:math"
import "cosmos:host"
import "cosmos:render"
import "cosmos:ui"
import "clipmos:mpv"

// THUMBNAIL_IMAGE_KEY plus a picture's serial names that picture's image: image_upload keys never name
// different pixels. Images no longer drawn are evicted with the others.
@(private = "file")
THUMBNAIL_IMAGE_KEY :: u64(0x0054_484d_0000_0000)

// The picture's width; its height follows at 16:9.
@(private = "file")
THUMBNAIL_WIDTH_DIPS :: 240

// How long the hovered time stays put before the keyframe picture is replaced by the exact frame.
THUMBNAIL_REST_MS :: 120

// The least time between asking for pictures in two different segments. Sweeping across segments at 600
// px/s dropped 19 to 44 viewer frames in 12 s with no limit and 1 with this one.
THUMBNAIL_SEGMENT_SWITCH_MS :: 500

// How long a seek may go unanswered before the thumbnail asks for the hovered time again anyway.
@(private = "file")
THUMBNAIL_SEEK_TIMEOUT_MS :: 1000

// How long after asking mpv for a picture frames keep being drawn so it shows.
@(private = "file")
THUMBNAIL_SETTLE_MS :: 300

// Timeline_Thumbnail is the hover thumbnail's player and state. The player stays at one address inside App,
// as mpv's callbacks require.
Timeline_Thumbnail :: struct {
	player:        mpv.Player,
	player_ready:  bool,
	// Creating the player failed; it is not retried.
	player_failed: bool,
	// The size, in pixels, the player scales its pictures to fit.
	size:          [2]int,
	// The segments the loaded (or last attempted) EDL plays. `loaded` while that EDL is the player's,
	// `pending` until mpv reports it loaded; a failed load is retried only once the buffer changes.
	parts:         [dynamic]Viewer_Part,
	loaded:        bool,
	pending:       bool,
	load_failed:   bool,
	// timeline_draw found the pointer over the bare track this frame (`seen`) at absolute time `hover_ms`,
	// window x `hover_x`, with the timeline's top at `top`; `slack_ms` is half the time one track pixel
	// spans. thumbnail_draw turns `seen` into `hovered`, which the next poll and render act on.
	seen:          bool,
	hovered:       bool,
	hover_ms:      i64,
	slack_ms:      i64,
	hover_x:       f32,
	top:           f32,
	// The time mpv was last asked to show, whether exactly, and when. Until mpv shows it (its
	// Playback_Restart) no other is asked for, except that a move abandons an exact seek. `pictured` once
	// the picture of what it shows is asked for.
	sought_ms:     i64,
	exact:         bool,
	asked_ms:      i64,
	pictured:      bool,
	// The part of `parts` the time asked for is in, and when the asking last moved to another part.
	part:          int,
	switched_ms:   i64,
}

thumbnail_destroy :: proc(a: ^App) {
	t := &a.thumbnail
	if t.player_ready {
		mpv.player_destroy(&t.player)
	}
	viewer_parts_free(&t.parts)
	delete(t.parts)
	t^ = {}
}

// thumbnail_hover shows the thumbnail this frame for absolute time `ms`, under window x `x`, above a timeline
// whose top is at `top` and one of whose pixels spans `pixel_ms`.
thumbnail_hover :: proc(a: ^App, ms: i64, pixel_ms: f64, x, top: f32) {
	t := &a.thumbnail
	t.seen, t.hover_ms, t.slack_ms, t.hover_x, t.top = true, ms, i64(pixel_ms / 2), x, top
}

// thumbnail_poll takes mpv's news and, while hovered, brings the player to the hovered time: a load when its
// EDL does not cover it, else a keyframe seek for a new time and an exact one once it rests, each once the
// last is shown and, into another segment, once the segment switch interval has passed. A time less than
// half a track pixel from the last one asked for is the same time: the recording growing moves the time under
// a resting pointer a little every frame. Once mpv shows the time asked for, its picture is asked for.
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
	if size := thumbnail_size(a); size != t.size {
		mpv.player_set_picture_size(p, size.x, size.y)
		t.size = size
	}
	if t.pending {
		if p.state.error != .Success {
			t.pending, t.loaded, t.load_failed = false, false, true
		} else if p.state.loaded {
			t.pending = false
		}
		return
	}
	if p.state.restarted && !t.pictured {
		mpv.player_request_picture(p)
		t.pictured = true
	}
	secs, inside := viewer_parts_secs(t.parts[:], t.hover_ms)
	same := viewer_parts_equal(t.parts[:], desired)
	if !t.loaded || (!inside && !same) {
		if !(t.load_failed && same) {
			thumbnail_load(a, desired)
		}
		return
	}
	part := thumbnail_part(t.parts[:], t.hover_ms)
	if part != t.part && a.now_ms - t.switched_ms < THUMBNAIL_SEGMENT_SWITCH_MS {
		return
	}
	moved := abs(t.hover_ms - t.sought_ms) > t.slack_ms
	waiting := !p.state.restarted && a.now_ms - t.asked_ms < THUMBNAIL_SEEK_TIMEOUT_MS
	if moved && (!waiting || t.exact) {
		thumbnail_seek(a, secs, false)
	} else if !moved && !waiting && !t.exact && a.now_ms - t.asked_ms >= THUMBNAIL_REST_MS {
		thumbnail_seek(a, secs, true)
	}
}

// thumbnail_render makes the player's newest picture an image, between frames on the UI thread; after an
// eviction or a device loss it is made again. Until the first picture arrives there is none.
thumbnail_render :: proc(a: ^App) {
	t := &a.thumbnail
	picture := &t.player.picture
	if !t.hovered || a.device == nil || picture.serial == 0 {
		return
	}
	key := THUMBNAIL_IMAGE_KEY + picture.serial
	if !render.image_known(a.device, key) {
		render.image_upload(a.device, key, picture.width, picture.height, picture.pixels[:])
	}
}

// thumbnail_wants_frames keeps frames coming while the hovered picture is on its way, a segment switch
// waiting among them.
thumbnail_wants_frames :: proc(a: ^App) -> bool {
	t := &a.thumbnail
	if !t.player_ready || !t.hovered {
		return false
	}
	return(
		t.pending ||
		t.player.state.seeking ||
		!t.exact ||
		a.now_ms - t.asked_ms < THUMBNAIL_SETTLE_MS ||
		a.now_ms - t.switched_ms < THUMBNAIL_SEGMENT_SWITCH_MS \
	)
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
	if image := &t.player.picture; image.serial != 0 {
		// The picture fits the box with its aspect kept, centred; one from before a DPI change is scaled
		// until the next arrives.
		fit := min(picture_w / f32(image.width), picture_h / f32(image.height))
		w, h := math.round(f32(image.width) * fit), math.round(f32(image.height) * fit)
		left, top := math.round((picture_w - w) / 2), math.round((picture_h - h) / 2)
		shown := Rect{picture.x + left, picture.y + top, w, h}
		layer_push(a, picture)
		_ = render.push_layer(&a.list, picture, picture_radius)
		_ = render.push_image(&a.list, {rect = shown, uv = {0, 0, 1, 1}, key = THUMBNAIL_IMAGE_KEY + image.serial})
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

// thumbnail_part is the index of the part of `parts` absolute time `ms` is in, or the nearest one.
@(private = "file")
thumbnail_part :: proc(parts: []Viewer_Part, ms: i64) -> int {
	for part, i in parts {
		if ms <= part.start_ms + i64(part.length * 1000) {
			return i
		}
	}
	return len(parts) - 1
}

// thumbnail_ensure_player makes the silent, paused pictures player. It decodes as the viewer does, but with
// a copy of d3d11va, on a device of mpv's own, since it renders nothing on the app's.
@(private = "file")
thumbnail_ensure_player :: proc(a: ^App) -> bool {
	t := &a.thumbnail
	if t.player_ready {
		return true
	}
	if t.player_failed || a.device == nil {
		return false
	}
	options := viewer_player_options(a)
	options.ao = "null"
	options.pictures = true
	if options.hwdec == "d3d11va" {
		options.hwdec = "d3d11va-copy"
	}
	if err := mpv.player_create(&t.player, nil, host.waker_platform(&a.desktop), options); err != .None {
		log.errorf("the timeline thumbnail could not start mpv: %v", err)
		t.player_failed = true
		return false
	}
	t.player_ready, t.size = true, {}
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
	t.sought_ms, t.exact, t.asked_ms, t.pictured = t.hover_ms, true, a.now_ms, false
	t.part, t.switched_ms = thumbnail_part(t.parts[:], t.hover_ms), a.now_ms
}

// thumbnail_seek asks for the hovered time, which is in flight until mpv's Playback_Restart; until its
// picture comes, the last one stays.
@(private = "file")
thumbnail_seek :: proc(a: ^App, secs: f64, exact: bool) {
	t := &a.thumbnail
	t.player.state.restarted = false
	mpv.player_seek(&t.player, secs, exact)
	t.sought_ms, t.exact, t.asked_ms, t.pictured = t.hover_ms, exact, a.now_ms, false
	if part := thumbnail_part(t.parts[:], t.hover_ms); part != t.part {
		t.part, t.switched_ms = part, a.now_ms
	}
}
