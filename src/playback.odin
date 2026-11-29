package main

// What the Buffer viewer, the timeline thumbnail and the Editor preview share about playing video with mpv:
// the players' options, the textures they render into under one table of image keys, the 16:9 box video is
// shown in, and the volume settings.

import "core:log"
import "core:math"
import "cosmos:render"
import "clipmos:mpv"

// The image keys video is drawn under. Render targets carry IMAGE_KEY_TARGET; the thumbnail's uploaded
// pictures take THUMBNAIL_IMAGE_KEY plus their serial, so an upload never names different pixels.
VIEWER_IMAGE_KEY :: render.IMAGE_KEY_TARGET | 0x5649
EDITOR_VIDEO_KEY :: render.IMAGE_KEY_TARGET | 0x20
EDITOR_WARM_KEY :: render.IMAGE_KEY_TARGET | 0x21
THUMBNAIL_IMAGE_KEY :: u64(0x0054_484d_0000_0000)

// The options a player of `kind` starts with: video decodes on the device where it was made with Video,
// which device_make never gives WARP, else in software; a Pictures player, which has no device of the app's,
// decodes on a copy of the device mpv makes itself. Every player is silent with App_Options.silent.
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

// A texture a player renders into, under image key `key`, `size` pixels; `has_frame` once it holds a
// picture worth showing.
Video_Target :: struct {
	key:       u64,
	texture:   rawptr,
	size:      [2]int,
	has_frame: bool,
}

// Makes the texture `size` pixels when it is missing or another size, which empties it. False when it cannot
// be made; the error is logged as the `what` texture's.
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

// The largest 16:9 box centred in `slot`, its width even and its edges on whole pixels, so video scales into
// it evenly. Zero-sized when `slot` holds none.
video_box :: proc(slot: Rect) -> Rect {
	h := min(slot.height, slot.width * 9 / 16)
	w := max(math.floor(h * 16 / 9 / 2) * 2, 0)
	h = math.round(w * 9 / 16)
	return {math.round(slot.x + (slot.width - w) / 2), math.round(slot.y + (slot.height - h) / 2), w, h}
}

// A volume setting kept in the config: a 0-100 level and a mute flag.
Volume :: struct {
	level: ^int,
	muted: ^bool,
}

volume_level :: proc(v: Volume) -> int {
	return clamp(v.level^, 0, 100)
}

// The factor a player's volume is multiplied by: 0 when muted.
volume_gain :: proc(v: Volume) -> f64 {
	if v.muted^ {return 0}
	return f64(volume_level(v)) / 100
}

// Sets the level, clamped to 0-100; a level above 0 also unmutes. Reports whether anything changed.
volume_set_level :: proc(v: Volume, level: int) -> (changed: bool) {
	clamped := clamp(level, 0, 100)
	if clamped == v.level^ && !(clamped > 0 && v.muted^) {return false}
	v.level^ = clamped
	if clamped > 0 {v.muted^ = false}
	return true
}

volume_set_muted :: proc(v: Volume, muted: bool) -> (changed: bool) {
	if v.muted^ == muted {return false}
	v.muted^ = muted
	return true
}
