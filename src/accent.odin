package main

import "core:math"
import "clipmos:config"
import "cosmos:render"
import "cosmos:theme"
import "cosmos:ui"

/*
How selection and emphasis look. The Opaque appearance always draws Aurora; Glassy draws the accent style
chosen in Settings, Vibrancy by default.

- Aurora: a pink-to-blue gradient on accent surfaces, bars, underlines, handles and outlines. Other accent
  marks take the gradient's middle colour.
- Vibrancy: no colour of its own. An accent surface blurs and saturates what is behind it, so it takes its
  tint from the footage under the glass; lines and marks are white.

Each style sets the accent, selection, focus and text-selection colours of the theme and palette, so every
view and Cosmos widget follows it; event colours keep the theme's accent in Palette.event_accent.
*/
Accent_Style :: enum u8 {
	Vibrancy,
	Aurora,
}

ACCENT_STYLE_NAMES := [Accent_Style]string {
	.Vibrancy = config.GLASS_ACCENT_VIBRANCY,
	.Aurora   = config.GLASS_ACCENT_AURORA,
}

// The Glassy accent style a config name stands for; Vibrancy for any other.
accent_style_from_name :: proc(name: string) -> Accent_Style {
	return .Aurora if name == config.GLASS_ACCENT_AURORA else .Vibrancy
}

// The accent style showing now: Aurora under Opaque, else the Glassy choice, from the Settings draft while
// Settings is open so a change previews at once.
accent_style :: proc(a: ^App) -> Accent_Style {
	if glass_is_opaque(a) {return .Aurora}
	if a.settings.open {return a.settings.glass_accent}
	return accent_style_from_name(a.config.glass_accent)
}

// Brings the theme and palette to the accent style showing now; cheap when it has not changed.
accent_update :: proc(a: ^App) {
	style := accent_style(a)
	if a.accent_set && style == a.accent {return}
	a.accent, a.accent_set = style, true
	// No lift and no rim light: Clipmos hovers with a flat fill, as its window controls do.
	t := ui.theme_from(theme.default(), 0, 0)
	event_accent := t.accent
	switch style {
	case .Aurora:
		from, to := accent_aurora(t.accent, t.info)
		t.accent = accent_mix(from, to, 0.5)
		t.selection = accent_alpha(t.accent, 0.16)
		t.text_selection = accent_alpha(t.accent, 0.35)
	case .Vibrancy:
		t.accent, t.accent_text = t.text, t.window
		t.selection = accent_alpha(t.text, 0.10)
		t.text_selection = accent_alpha(t.text, 0.22)
	}
	t.focus = accent_alpha(t.accent, 0.5)
	t.text_selection_text = nil
	a.theme = t
	a.colors = palette_from(t)
	a.colors.event_accent = event_accent
}

// Aurora's ends, drawn from the theme's accent: toward the palette's pink, and toward its info blue.
@(private = "file")
accent_aurora :: proc(accent, info: [4]f32) -> (from, to: [4]f32) {
	return accent_mix(accent, AURORA_PINK, 0.55), accent_mix(accent, info, 0.8)
}

// The family theme's palette pink (palette.5), where Aurora starts.
@(private = "file")
AURORA_PINK :: [4]f32{0.878, 0.608, 0.941, 1}

@(private = "file")
accent_alpha :: proc(c: [4]f32, k: f32) -> [4]f32 {return {c.r, c.g, c.b, c.a * k}}

@(private = "file")
accent_mix :: proc(p, q: [4]f32, t: f32) -> [4]f32 {
	return {math.lerp(p.r, q.r, t), math.lerp(p.g, q.g, t), math.lerp(p.b, q.b, t), math.lerp(p.a, q.a, t)}
}

// Paints an accent surface over `r`: a filled button, a selected segment or a segmented pair's sliding pill.
// `color` is the accent, or another colour such as Danger's, which tints the style's surface. `hover` and
// `press` run from 0 to 1; `hero` is the one most important action on screen. Returns the ink for content on
// it.
accent_surface :: proc(
	a: ^App,
	r: Rect,
	radius: f32,
	color: [4]f32,
	hover, press: f32,
	hero := false,
	enabled := true,
) -> (
	ink: [4]f32,
) {
	pal := palette(a)
	tinted := color.rgb != pal.accent.rgb
	if r.height < dp(a, 10) {
		accent_bar(a, r, color, radius)
		return pal.text
	}
	fade := f32(1 if enabled else ui.DISABLED_ALPHA)
	switch a.accent {
	case .Aurora:
		if tinted {
			fill(a, r, accent_alpha(color, fade), radius)
		} else {
			from, to := accent_aurora(pal.event_accent, pal.info)
			accent_gradient(a, r, radius, accent_alpha(from, fade), accent_alpha(to, fade), false)
		}
		ink = pal.accent_text
	case .Vibrancy:
		body := accent_alpha({1, 1, 1, 1}, 0.09 + 0.05 * hover + (0.05 if hero else 0))
		if tinted {body = accent_alpha(color, 0.30 + 0.08 * hover)}
		if enabled {
			accent_frosted(a, r, radius, body)
		} else {
			fill(a, r, accent_alpha(body, 0.5), radius)
		}
		ink = pal.text
	}
	if !enabled {
		ink.a *= ui.DISABLED_ALPHA
		return
	}
	if hover > 0 && a.accent == .Aurora {fill(a, r, {1, 1, 1, 0.12 * hover}, radius)}
	if press > 0 {fill(a, r, accent_alpha(a.theme.pressed, press), radius)}
	return
}

// Fills a bar, line or handle in `color`; Aurora runs its gradient along an accent one's long side.
accent_bar :: proc(a: ^App, r: Rect, color: [4]f32, radius: f32 = 0) {
	pal := palette(a)
	if a.accent != .Aurora || color.rgb != pal.accent.rgb {
		fill(a, r, color, radius)
		return
	}
	from, to := accent_aurora(pal.event_accent, pal.info)
	accent_gradient(a, r, radius, accent_alpha(from, color.a), accent_alpha(to, color.a), r.height > r.width)
}

// Outlines `r` in `color`; Aurora runs its gradient across an accent outline from left to right, in slices.
accent_outline :: proc(a: ^App, r: Rect, color: [4]f32, radius: f32 = 0, width: f32 = 1) {
	pal := palette(a)
	if a.accent != .Aurora || color.rgb != pal.accent.rgb {
		stroke(a, r, color, radius, width)
		return
	}
	from, to := accent_aurora(pal.event_accent, pal.info)
	n := OUTLINE_SLICES
	for i in 0 ..< n {
		x0 := math.round(r.x + r.width * f32(i) / f32(n))
		x1 := math.round(r.x + r.width * f32(i + 1) / f32(n))
		layer_push(a, {x0, r.y - 1, x1 - x0, r.height + 2})
		stroke(a, r, accent_alpha(accent_mix(from, to, (f32(i) + 0.5) / f32(n)), color.a), radius, width)
		layer_pop(a)
	}
}

@(private = "file")
OUTLINE_SLICES :: 8

// Vibrancy's glass: blurs what is behind `r` and lifts its saturation, so the footage under it shows through
// as colour, then lays `body` and a hairline over it.
@(private = "file")
accent_frosted :: proc(a: ^App, r: Rect, radius: f32, body: [4]f32) {
	blurred := render.push_backdrop_blur(&a.list, r, dp(a, VIBRANCY_BLUR), radius, VIBRANCY_SATURATE) == .None
	fill(a, r, body, radius)
	stroke(a, r, {1, 1, 1, 0.14}, radius, 1)
	if blurred {_ = render.push_layer(&a.list, a.ui.clips[a.ui.clip_depth])}
}

// Vibrancy's blur, in DIPs, and the saturation it adds to what it blurs.
@(private = "file")
VIBRANCY_BLUR :: 14
@(private = "file")
VIBRANCY_SATURATE :: 1.4

// Fills `r` with a gradient from `from` to `to`, top to bottom when `vertical`, else left to right, in
// pixel-aligned strips on a layer clipped to the rounded shape.
@(private = "file")
accent_gradient :: proc(a: ^App, r: Rect, radius: f32, from, to: [4]f32, vertical: bool) {
	if r.width <= 0 || r.height <= 0 {return}
	if render.push_layer(&a.list, r, radius) != .None {return}
	start := vertical ? r.y : r.x
	extent := vertical ? r.height : r.width
	n := clamp(int(extent / max(1, 2 * a.scale)), 1, 48)
	for i in 0 ..< n {
		p0 := math.floor(start + extent * f32(i) / f32(n))
		p1 := math.floor(start + extent * f32(i + 1) / f32(n))
		if i == n - 1 {p1 = math.ceil(start + extent)}
		c := accent_mix(from, to, (f32(i) + 0.5) / f32(n))
		strip := vertical ? Rect{r.x, p0, r.width, p1 - p0} : Rect{p0, r.y, p1 - p0, r.height}
		fill(a, strip, c)
	}
	_ = render.push_layer(&a.list, a.ui.clips[a.ui.clip_depth])
}
