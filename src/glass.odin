package main

import "core:math"
import "core:time"
import "clipmos:config"
import "cosmos:host"
import "cosmos:platform"
import "cosmos:render"
import "cosmos:ui"

// Shared frosted-glass and ambient-glow parameters, in DIPs. Both windowed islands and fullscreen overlays
// draw with the same material so the whole app speaks one visual language.
ISLAND_RADIUS :: 14
CARD_RADIUS :: 10
GLASS_BLUR :: 24
GLASS_SATURATE :: 0.5
GLASS_CARD_ALPHA :: 0.07
// The ink wash behind a hovered button, the window controls included.
HOVER_FILL_ALPHA :: GLASS_CARD_ALPHA * 1.8

// Ambient glow behind windowed views: the active video texture cover-fitted to the window, blurred and
// saturated, then tempered by a dark veil whose strength follows the user's ambient_brightness setting.
@(private = "file")
AMBIENT_BLUR :: 24
@(private = "file")
AMBIENT_SATURATE :: 0.75
// Slight zoom into the video frame so blurred edges stay rich instead of darkening at the borders.
@(private = "file")
AMBIENT_CROP :: 0.06
// How long Adaptive mode takes to crossfade between Windows 11 Mica and the video's ambient glow.
@(private = "file")
AMBIENT_FADE_MS :: 320 * time.Millisecond

// Runtime state of the window backdrop and Adaptive mode's Mica-to-video crossfade.
Glass_State :: struct {
	backdrop:         platform.Window_Backdrop,
	backdrop_applied: bool,
	backdrop_synced:  bool,
	ambient_mix:      ui.Motion,
	ambient_seeded:   bool,
}

// `opaque` when the surfaces are solid, under the Opaque style or glass at full frost; `accent` is the style
// showing, Aurora when opaque. The levels run from 0 to 1; `uses_mica` asks Windows 11 for a wallpaper
// backdrop beneath the glass, and `uses_ambient` enables the video-driven ambient glow.
Appearance :: struct {
	style:                       config.Appearance_Style,
	opaque:                      bool,
	uses_mica:                   bool,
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
		style        = style,
		uses_mica    = style == .Mica || style == .Adaptive,
		uses_ambient = style == .Ambient || style == .Adaptive,
		accent       = c.glass_accent,
		brightness   = f32(c.ambient_brightness) / 100 if style != .Mica else 0,
		softness     = f32(c.ambient_softness) / 100,
		frost        = f32(c.glass_frost) / 100,
	}
	if look.frost >= 1 {look.opaque, look.accent = true, .Aurora}
	return look
}

// The Windows 11 system backdrop the current style and fullscreen state want behind the window.
// Mica_Alt (DWMSBT_TABBEDWINDOW) keeps a richer desktop wallpaper tint in dark mode than plain Mica.
glass_desired_backdrop :: proc(a: ^App) -> platform.Window_Backdrop {
	if app_fullscreen(a) || !appearance(a).uses_mica {return .None}
	return .Mica_Alt
}

// Keeps the OS window's DWM backdrop attribute in sync with the active appearance style and fullscreen state.
glass_sync_window :: proc(a: ^App) {
	if a.window == 0 {return}
	desired := glass_desired_backdrop(a)
	if a.glass.backdrop_synced && a.glass.backdrop == desired {return}
	applied, err := platform.window_set_backdrop(&a.desktop, a.window, desired)
	if err != .None {return}
	a.glass.backdrop = desired
	a.glass.backdrop_applied = applied
	a.glass.backdrop_synced = true
}

// True when the frame should clear to transparent so the Windows 11 DWM backdrop shows through the
// DirectComposition swap chain; false on fullscreen, non-Mica styles, older Windows, or offscreen tests.
glass_transparent_surface :: proc(a: ^App) -> bool {
	if app_fullscreen(a) || !appearance(a).uses_mica || !a.glass.backdrop_applied {return false}
	return render.surface_transparent(host.surface_get(a.surface))
}

// On WARP (the headless test suite's CPU rasterizer), a full-window 24 px Gaussian blur takes seconds per
// frame and starves mpv's real-time playback threads, so WARP stays on the solid window colour.
glass_backdrop :: proc(a: ^App, full: Rect) {
	p := palette(a)
	transparent := glass_transparent_surface(a)
	if !transparent {
		fill(a, full, p.window)
	}
	if a.driver == .Warp {return}
	look := appearance(a)
	if !look.uses_ambient || look.brightness <= 0 {
		a.glass.ambient_seeded = false
		return
	}
	key, size, has_video := glass_ambient_source(a)
	mix := glass_ambient_mix(a, look, has_video)
	if !has_video || mix <= 0 || full.width <= 0 || full.height <= 0 {return}
	uv := glass_cover_uv(full, size)
	veil := clamp(1 - look.brightness, 0, 1)
	if mix < 1 {
		// Exact linear crossfade between the base backdrop (Mica or p.window, 0) and the full Ambient
		// glow (1): veil alpha a_w = mix * veil, video alpha a_v = mix * (1 - veil) / (1 - a_w).
		a_w := mix * veil
		a_v := (mix * (1 - veil)) / max(1 - a_w, 0.0001)
		_ = render.push_image(&a.list, {rect = full, uv = uv, key = key, fade = 1 - a_v})
		sigma := math.round(dp(a, AMBIENT_BLUR) * look.softness)
		if sigma >= 1 {
			_ = render.push_backdrop_blur(&a.list, full, sigma, 0, AMBIENT_SATURATE)
		}
		if a_w > 0 {
			fill(a, full, color_alpha(p.window, a_w))
		}
	} else {
		_ = render.push_image(&a.list, {rect = full, uv = uv, key = key})
		sigma := math.round(dp(a, AMBIENT_BLUR) * look.softness)
		if sigma >= 1 {
			_ = render.push_backdrop_blur(&a.list, full, sigma, 0, AMBIENT_SATURATE)
		}
		if veil > 0 {
			fill(a, full, color_alpha(p.window, veil))
		}
	}
	_ = render.push_layer(&a.list, full)
}

@(private = "file")
glass_ambient_mix :: proc(a: ^App, look: Appearance, has_video: bool) -> f32 {
	if look.style != .Adaptive {
		a.glass.ambient_seeded = false
		return 1 if has_video else 0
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
// glass_backdrop or DWM Mica, so each island avoids a redundant full blur pass).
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
