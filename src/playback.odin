package main

import "core:log"
import "core:math"
import "cosmos:render"
import "clipmos:mpv"

// The thumbnail's uploaded pictures take THUMBNAIL_IMAGE_KEY plus their serial, so an upload never names
// different pixels.
VIEWER_IMAGE_KEY :: render.IMAGE_KEY_TARGET | 0x5649
EDITOR_VIDEO_KEY :: render.IMAGE_KEY_TARGET | 0x20
EDITOR_WARM_KEY :: render.IMAGE_KEY_TARGET | 0x21
THUMBNAIL_IMAGE_KEY :: u64(0x0054_484d_0000_0000)

// Video decodes on the device only where it was made with Video, which device_make never gives WARP. A
// Pictures player has no device of the app's, so it decodes on a copy of the device mpv makes itself.
playback_options :: proc(a: ^App, kind: mpv.Player_Kind) -> mpv.Player_Options {
	video := .Video in a.device_options
	options := mpv.Player_Options {
		kind             = kind,
		ao               = "null" if a.options.silent else "",
		shader_cache_dir = a.paths.shader_cache_dir,
	}
	switch kind {
	case .Render:
		options.hwdec = "d3d11va" if video else "no"
	case .Pictures:
		options.hwdec = "d3d11va-copy" if video else "no"
		options.ao = "null"
	case .Audio:
	}
	return options
}

// `has_frame` once the texture holds a picture worth showing.
Video_Target :: struct {
	key:       u64,
	texture:   rawptr,
	size:      [2]int,
	has_frame: bool,
}

// Remaking the texture at another size empties it.
video_target_ensure :: proc(a: ^App, t: ^Video_Target, size: [2]int, what: string) -> bool {
	if t.texture != nil && t.size == size {return true}
	texture, err := render.image_target(a.device, t.key, size.x, size.y)
	if err != .None {
		log.errorf("making the %s texture failed: %v", what, err)
		video_target_lost(t)
		return false
	}
	t.texture, t.size, t.has_frame = texture, size, false
	return true
}

video_target_release :: proc(a: ^App, t: ^Video_Target) {
	if t.texture != nil && a.device != nil {render.image_target_release(a.device, t.key)}
	video_target_lost(t)
}

// Forgets the texture, which went with a lost device.
video_target_lost :: proc(t: ^Video_Target) {
	t.texture, t.size, t.has_frame = nil, {}, false
}

// Its width is even and its edges on whole pixels, so video scales into it evenly.
video_box :: proc(slot: Rect) -> Rect {
	h := min(slot.height, slot.width * 9 / 16)
	w := max(math.floor(h * 16 / 9 / 2) * 2, 0)
	h = math.round(w * 9 / 16)
	return {math.round(slot.x + (slot.width - w) / 2), math.round(slot.y + (slot.height - h) / 2), w, h}
}

// `level` is 0-100.
Volume :: struct {
	level: int,
	muted: bool,
}

// A muted Volume gives 0 rather than using mpv's own mute, which the Editor keeps for its parts.
volume_gain :: proc(v: Volume) -> f64 {
	if v.muted {return 0}
	return f64(v.level) / 100
}
