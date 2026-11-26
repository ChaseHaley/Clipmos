package main

import "cosmos:render"
import "cosmos:ui"

// Shared frosted-glass and ambient-glow parameters, in DIPs. Both windowed islands and fullscreen overlays
// draw with the same material so the whole app speaks one visual language.
ISLAND_GAP :: 10
GLASS_BLUR :: 24
GLASS_SATURATE :: 0.5
GLASS_ALPHA :: 0.42
GLASS_CARD_ALPHA :: 0.07
GLASS_TRACK :: [4]f32{0, 0, 0, 0.28}

// Ambient glow behind windowed views: the active video texture cover-fitted to the window, blurred and
// saturated, then tempered by a dark veil so the crisp center video and floating islands stay legible.
@(private = "file")
AMBIENT_BLUR :: 24
@(private = "file")
AMBIENT_SATURATE :: 0.75
@(private = "file")
AMBIENT_VEIL_ALPHA :: 0.56
// Slight zoom into the video frame so blurred edges stay rich instead of darkening at the borders.
@(private = "file")
AMBIENT_CROP :: 0.06

// Draws the windowed ambient backdrop over `full`: a blurred, saturated mirror of the active video texture
// when footage is ready, else the theme's window background. On WARP (the headless test suite's CPU
// rasterizer), a full-window 24 px Gaussian blur takes seconds per frame and starves mpv's real-time
// playback threads, so WARP stays on the solid window colour.
glass_backdrop :: proc(a: ^App, full: Rect) {
	p := palette(a)
	fill(a, full, p.window)
	if a.driver == .Warp {return}
	key, size, ok := glass_ambient_source(a)
	if !ok || full.width <= 0 || full.height <= 0 {return}
	uv := glass_cover_uv(full, size)
	_ = render.push_image(&a.list, {rect = full, uv = uv, key = key})
	_ = render.push_backdrop_blur(&a.list, full, dp(a, AMBIENT_BLUR), 0, AMBIENT_SATURATE)
	fill(a, full, rail_alpha(p.window, AMBIENT_VEIL_ALPHA))
	_ = render.push_layer(&a.list, full)
}

// The currently active video texture and its pixel dimensions for the ambient backdrop, if any.
@(private = "file")
glass_ambient_source :: proc(a: ^App) -> (key: u64, size: [2]int, ok: bool) {
	switch a.mode {
	case .Buffer:
		v := &a.viewer
		media := len(a.track.items) > 0 || v.preview
		ready := media && v.source != .None && v.frame_ready && v.texture != nil
		if ready && v.target_size.x > 0 && v.target_size.y > 0 {
			return VIEWER_IMAGE_KEY, v.target_size, true
		}
	case .Editor:
		ep := &a.editor.player
		ready := len(a.montage.parts) > 0 && ep.video_ok && ep.has_frame && ep.target != nil
		if ready && ep.target_size.x > 0 && ep.target_size.y > 0 {
			return EDITOR_VIDEO_KEY, ep.target_size, true
		}
	}
	return 0, {}, false
}

// Cover-fit UVs for mapping a texture of `src` pixels onto `dst` without distortion, zoomed by AMBIENT_CROP.
@(private = "file")
glass_cover_uv :: proc(dst: Rect, src: [2]int) -> Rect {
	dst_aspect := dst.width / max(dst.height, 1)
	src_aspect := f32(src.x) / max(f32(src.y), 1)
	u0, v0, u1, v1: f32 = 0, 0, 1, 1
	if dst_aspect > src_aspect {
		scale := src_aspect / dst_aspect
		pad := (1 - scale) * 0.5
		v0, v1 = pad, 1 - pad
	} else if src_aspect > dst_aspect {
		scale := dst_aspect / src_aspect
		pad := (1 - scale) * 0.5
		u0, u1 = pad, 1 - pad
	}
	du := (u1 - u0) * AMBIENT_CROP
	dv := (v1 - v0) * AMBIENT_CROP
	return {u0 + du, v0 + dv, (u1 - u0) - 2 * du, (v1 - v0) - 2 * dv}
}

// Draws a frosted-glass island at `island` over the windowed ambient backdrop (already blurred once by
// glass_backdrop, so each island avoids a redundant full blur pass).
glass_island :: proc(a: ^App, island: Rect, radius: f32 = -1) {
	p := palette(a)
	rad := ui.RADIUS_OVERLAY * a.scale if radius < 0 else radius
	fill(a, island, rail_alpha(p.surface, GLASS_ALPHA), rad)
	stroke(a, island, p.border, rad)
}

// Draws a frosted-glass island over crisp unblurred content (fullscreen video or a modal over the UI):
// blurs and saturates what sits behind `island`, then lays the translucent tint and hairline border over it.
// Content drawn after it lands on the enclosing clip so popovers can still rise outside the island.
glass_overlay :: proc(a: ^App, island: Rect, radius: f32 = -1) {
	p := palette(a)
	rad := ui.RADIUS_OVERLAY * a.scale if radius < 0 else radius
	_ = render.push_backdrop_blur(&a.list, island, dp(a, GLASS_BLUR), rad, GLASS_SATURATE)
	fill(a, island, rail_alpha(p.surface, GLASS_ALPHA), rad)
	stroke(a, island, p.border, rad)
	_ = render.push_layer(&a.list, a.ui.clips[a.ui.clip_depth])
}
