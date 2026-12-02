package main

import "core:math"
import "core:time"
import "clipmos:config"
import "cosmos:host"
import "cosmos:platform"
import "cosmos:render"
import "cosmos:ui"

// Shared frosted-glass and backdrop parameters, in DIPs. Both windowed islands and fullscreen overlays
// draw with the same material so the whole app speaks one visual language.
ISLAND_RADIUS :: 14
CARD_RADIUS :: 10
GLASS_BLUR :: 24
GLASS_SATURATE :: 0.5
GLASS_CARD_ALPHA :: 0.07
// The ink wash behind a hovered button, the window controls included.
HOVER_FILL_ALPHA :: GLASS_CARD_ALPHA * 1.8

// Backdrop behind windowed views: the desktop wallpaper (aligned to screen coordinates) and/or the active
// video texture cover-fitted to the window, blurred and saturated, then tempered by a dark veil whose
// strength follows the user's ambient_brightness setting.
@(private = "file")
AMBIENT_BLUR :: 24
@(private = "file")
AMBIENT_SATURATE :: 0.75
// Slight zoom into the video frame so blurred edges stay rich instead of darkening at the borders.
@(private = "file")
AMBIENT_CROP :: 0.06
// How long Adaptive mode takes to crossfade between the desktop wallpaper and the video's ambient glow.
@(private = "file")
AMBIENT_FADE_MS :: 320 * time.Millisecond
// Distinct upload key for the GPU desktop wallpaper texture (neither IMAGE_KEY_RENDERED nor TARGET).
@(private = "file")
WALLPAPER_IMAGE_KEY :: u64(0x0057_414c_0000_0001)

// Runtime state of the desktop wallpaper texture and Adaptive mode's wallpaper-to-video crossfade.
Glass_State :: struct {
	wallpaper:      host.Wallpaper_Backdrop,
	ambient_mix:    ui.Motion,
	ambient_seeded: bool,
}

glass_init :: proc(a: ^App) {
	host.wallpaper_init(&a.glass.wallpaper, WALLPAPER_IMAGE_KEY)
}

glass_wallpaper_invalidate :: proc(a: ^App) {
	host.wallpaper_invalidate(&a.glass.wallpaper)
}

// `opaque` when the surfaces are solid, under the Opaque style or glass at full frost; `accent` is the style
// showing, Aurora when opaque. The levels run from 0 to 1; `uses_wallpaper` samples the desktop wallpaper
// aligned to the window's screen rect, and `uses_ambient` enables the video-driven ambient glow.
Appearance :: struct {
	style:                       config.Appearance_Style,
	opaque:                      bool,
	uses_wallpaper:              bool,
	uses_ambient:                bool,
	accent:                      config.Glass_Accent,
	brightness, softness, frost: f32,
}

appearance :: proc(a: ^App) -> Appearance {
	c := settings_shown(a)
	if c.appearance_style == .Opaque {
		return {style = .Opaque, opaque = true, accent = .Aurora, brightness = 0, softness = 1, frost = 1}
	}
	style := c.appearance_style
	look := Appearance {
		style          = style,
		uses_wallpaper = style == .Desktop || style == .Adaptive,
		uses_ambient   = style == .Ambient || style == .Adaptive,
		accent         = c.glass_accent,
		brightness     = f32(c.ambient_brightness) / 100,
		softness       = f32(c.ambient_softness) / 100,
		frost          = f32(c.glass_frost) / 100,
	}
	if look.frost >= 1 {look.opaque, look.accent = true, .Aurora}
	return look
}

// On WARP (the headless test suite's CPU rasterizer), a full-window 24 px Gaussian blur takes seconds per
// frame and starves mpv's real-time playback threads, so WARP stays on the solid window colour.
glass_backdrop :: proc(a: ^App, full: Rect) {
	p := palette(a)
	fill(a, full, p.window)
	if a.driver == .Warp {return}
	look := appearance(a)
	if look.brightness <= 0 || full.width <= 0 || full.height <= 0 {
		a.glass.ambient_seeded = false
		return
	}
	sigma := math.round(dp(a, AMBIENT_BLUR) * look.softness)
	vid_key, vid_size, has_video := u64(0), [2]int{}, false
	if look.uses_ambient {
		vid_key, vid_size, has_video = glass_ambient_source(a)
	}
	mix := glass_ambient_mix(a, look, has_video)
	wp_key := u64(0)
	has_wallpaper := false
	wp_dst, wp_uv: Rect
	if look.uses_wallpaper && mix < 1 {
		has_tex: bool
		wp_key, has_tex = host.wallpaper_blurred(
			&a.glass.wallpaper,
			&a.desktop,
			a.window,
			a.device,
			sigma,
			AMBIENT_SATURATE,
		)
		if has_tex {
			if client, err := platform.window_client_screen_rect(&a.desktop, a.window); err == .None {
				wp_dst, wp_uv, has_wallpaper = host.wallpaper_crop(a.glass.wallpaper, client)
			}
		}
	}
	drew_backdrop := false
	if has_video && mix > 0 {
		uv := glass_cover_uv(full, vid_size)
		_ = render.push_image(&a.list, {rect = full, uv = uv, key = vid_key})
		if sigma >= 1 {
			_ = render.push_backdrop_blur(&a.list, full, sigma, 0, AMBIENT_SATURATE)
		}
		drew_backdrop = true
	}
	if look.uses_wallpaper && mix < 1 {
		wp_alpha := 1 - mix
		if has_wallpaper {
			if a.glass.wallpaper.position == .Fit || a.glass.wallpaper.position == .Center {
				glass_letterbox(a, full, wp_dst, color_alpha(a.glass.wallpaper.background, wp_alpha))
			}
			_ = render.push_image(&a.list, {rect = wp_dst, uv = wp_uv, key = wp_key, fade = mix})
			drew_backdrop = true
		} else if a.glass.wallpaper.loaded {
			fill(a, full, color_alpha(a.glass.wallpaper.background, wp_alpha))
			drew_backdrop = true
		}
	}
	if !drew_backdrop {return}
	veil := clamp(1 - look.brightness, 0, 1)
	if veil > 0 {
		fill(a, full, color_alpha(p.window, veil))
	}
	_ = render.push_layer(&a.list, full)
}

@(private = "file")
glass_letterbox :: proc(a: ^App, outer, inner: Rect, color: render.Color) {
	if inner.y > outer.y {fill(a, {outer.x, outer.y, outer.width, inner.y - outer.y}, color)}
	inner_bottom := inner.y + inner.height
	outer_bottom := outer.y + outer.height
	if inner_bottom < outer_bottom {
		fill(a, {outer.x, inner_bottom, outer.width, outer_bottom - inner_bottom}, color)
	}
	if inner.x > outer.x {fill(a, {outer.x, inner.y, inner.x - outer.x, inner.height}, color)}
	inner_right := inner.x + inner.width
	outer_right := outer.x + outer.width
	if inner_right < outer_right {
		fill(a, {inner_right, inner.y, outer_right - inner_right, inner.height}, color)
	}
}

@(private = "file")
glass_ambient_mix :: proc(a: ^App, look: Appearance, has_video: bool) -> f32 {
	if look.style != .Adaptive {
		a.glass.ambient_seeded = false
		return 1 if look.uses_ambient && has_video else 0
	}
	target := f32(1) if has_video && glass_video_playing(a) else f32(0)
	if !a.glass.ambient_seeded {
		ui.motion_target(&a.glass.ambient_mix, target, 0, .Decelerate, false)
		a.glass.ambient_seeded = true
		return target
	}
	ui.motion_target(&a.glass.ambient_mix, target, AMBIENT_FADE_MS, .Decelerate, a.ui.animations)
	_ = ui.motion_update(&a.glass.ambient_mix, a.ui.frame)
	if ui.motion_active(a.glass.ambient_mix) {a.ui.animating = true}
	return clamp(a.glass.ambient_mix.value, 0, 1)
}

@(private = "file")
glass_video_playing :: proc(a: ^App) -> bool {
	switch a.mode {
	case .Buffer:
		return viewer_playing(a) || viewer_frame_key_playing(a)
	case .Editor:
		return editor_playing(a)
	}
	return false
}

@(private = "file")
glass_ambient_source :: proc(a: ^App) -> (key: u64, size: [2]int, ok: bool) {
	switch a.mode {
	case .Buffer:
		return viewer_video_image(a)
	case .Editor:
		return editor_video_image(a)
	}
	return 0, {}, false
}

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

// Draws a frosted-glass island at `island` over the windowed backdrop (already blurred once by
// glass_backdrop, so each island avoids a redundant full blur pass).
glass_island :: proc(a: ^App, island: Rect, radius: f32 = -1) {
	p := palette(a)
	frost := appearance(a).frost
	rad := dp(a, ISLAND_RADIUS) if radius < 0 else radius
	fill(a, island, color_alpha(p.surface, frost), rad)
	stroke(a, island, p.border, rad)
}

// For crisp unblurred content behind (fullscreen video or a modal over the UI). Content drawn after it lands
// on the enclosing clip so popovers can still rise outside the island.
glass_overlay :: proc(a: ^App, island: Rect, radius: f32 = -1) {
	p := palette(a)
	frost := appearance(a).frost
	rad := dp(a, ISLAND_RADIUS) if radius < 0 else radius
	if frost < 1 {
		_ = render.push_backdrop_blur(&a.list, island, dp(a, GLASS_BLUR), rad, GLASS_SATURATE)
	}
	fill(a, island, color_alpha(p.surface, frost), rad)
	stroke(a, island, p.border, rad)
	if frost < 1 {layer_resume(a)}
}

glass_popup :: proc(a: ^App, panel: Rect, radius: f32 = -1) {
	p := palette(a)
	rad := dp(a, ISLAND_RADIUS) if radius < 0 else radius
	glow(a, panel, p.scrim, rad, dp(a, 14))
	glass_overlay(a, panel, rad)
}
