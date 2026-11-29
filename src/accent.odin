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

// The theme and palette the views draw with, built by accent_update for the accent style and the solid or
// glass surfaces showing, and the ends of Aurora's gradient; `built` once they have been.
Look :: struct {
	theme:                  ui.Theme,
	colors:                 Palette,
	aurora_from, aurora_to: [4]f32,
	accent:                 config.Glass_Accent,
	opaque:                 bool,
	built:                  bool,
}

// Brings the theme and palette to the accent style and the surfaces showing now (appearance); cheap when
// neither has changed.
accent_update :: proc(a: ^App) {
	shown := appearance(a)
	l := &a.look
	if l.built && shown.accent == l.accent && shown.opaque == l.opaque {return}
	l.accent, l.opaque, l.built = shown.accent, shown.opaque, true
	// No lift and no rim light: Clipmos hovers with a flat fill, as its window controls do.
	t := ui.theme_from(theme.default(), 0, 0)
	event_accent := t.accent
	// Aurora runs from the theme's accent leaning toward the palette's pink to it leaning toward info blue.
	l.aurora_from, l.aurora_to = color_mix(t.accent, AURORA_PINK, 0.55), color_mix(t.accent, t.info, 0.8)
	switch shown.accent {
	case .Aurora:
		t.accent = color_mix(l.aurora_from, l.aurora_to, 0.5)
		t.selection = color_alpha(t.accent, 0.16)
		t.text_selection = color_alpha(t.accent, 0.35)
	case .Vibrancy:
		t.accent, t.accent_text = t.text, t.window
		t.selection = color_alpha(t.text, 0.10)
		t.text_selection = color_alpha(t.text, 0.22)
	}
	t.focus = color_alpha(t.accent, 0.5)
	t.text_selection_text = nil
	l.theme = t
	l.colors = palette_from(t, shown.opaque)
	l.colors.event_accent = event_accent
}

// The family theme's palette pink (palette.5).
@(private = "file")
AURORA_PINK :: [4]f32{0.878, 0.608, 0.941, 1}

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
	switch a.look.accent {
	case .Aurora:
		if tinted {
			fill(a, r, color_alpha(color, fade), radius)
		} else {
			from, to := a.look.aurora_from, a.look.aurora_to
			accent_gradient(a, r, radius, color_alpha(from, fade), color_alpha(to, fade), false)
		}
		ink = pal.accent_text
	case .Vibrancy:
		body := color_alpha({1, 1, 1, 1}, 0.09 + 0.05 * hover + (0.05 if hero else 0))
		if tinted {body = color_alpha(color, 0.30 + 0.08 * hover)}
		if enabled {
			accent_frosted(a, r, radius, body)
		} else {
			fill(a, r, color_alpha(body, 0.5), radius)
		}
		ink = pal.text
	}
	if !enabled {
		ink.a *= ui.DISABLED_ALPHA
		return
	}
	if hover > 0 && a.look.accent == .Aurora {fill(a, r, {1, 1, 1, 0.12 * hover}, radius)}
	if press > 0 {fill(a, r, color_alpha(a.look.theme.pressed, press), radius)}
	return
}

// Fills a bar, line or handle in `color`; Aurora runs its gradient along an accent one's long side.
accent_bar :: proc(a: ^App, r: Rect, color: [4]f32, radius: f32 = 0) {
	pal := palette(a)
	if a.look.accent != .Aurora || color.rgb != pal.accent.rgb {
		fill(a, r, color, radius)
		return
	}
	from, to := a.look.aurora_from, a.look.aurora_to
	accent_gradient(a, r, radius, color_alpha(from, color.a), color_alpha(to, color.a), r.height > r.width)
}

// Outlines `r` in `color`; Aurora runs its gradient across an accent outline from left to right, in slices.
accent_outline :: proc(a: ^App, r: Rect, color: [4]f32, radius: f32 = 0, width: f32 = 1) {
	pal := palette(a)
	if a.look.accent != .Aurora || color.rgb != pal.accent.rgb {
		stroke(a, r, color, radius, width)
		return
	}
	from, to := a.look.aurora_from, a.look.aurora_to
	n := OUTLINE_SLICES
	for i in 0 ..< n {
		x0 := math.round(r.x + r.width * f32(i) / f32(n))
		x1 := math.round(r.x + r.width * f32(i + 1) / f32(n))
		layer_push(a, {x0, r.y - 1, x1 - x0, r.height + 2})
		stroke(a, r, color_alpha(color_mix(from, to, (f32(i) + 0.5) / f32(n)), color.a), radius, width)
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
	if blurred {layer_resume(a)}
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
		c := color_mix(from, to, (f32(i) + 0.5) / f32(n))
		strip := vertical ? Rect{r.x, p0, r.width, p1 - p0} : Rect{p0, r.y, p1 - p0, r.height}
		fill(a, strip, c)
	}
	layer_resume(a)
}
