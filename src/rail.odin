package main

// Shared rail metrics in DIPs (spec-buffer-ui 2.1): the fixed rail-head, the scrolling rail-body's padding
// and item gap, and the line heights the cards and rows lay their text out on.
RAIL_HEAD_HEIGHT :: 28
RAIL_HEAD_INSET :: 10
RAIL_PADDING :: 8
RAIL_GAP :: 6
RAIL_ICON :: 22
RAIL_LINE_BODY :: 16
RAIL_LINE_SMALL :: 15
RAIL_CARD_PAD_X :: 8
RAIL_CARD_PAD_Y :: 7

// Draws an ACE's glow `spread` around `r` in `color`, then an opaque base over `r`, so the glow only rims
// what is drawn on `r` next, even where the raised surface is translucent (on fullscreen's glass).
rail_ace_glow :: proc(a: ^App, r: Rect, color: [4]f32, radius, spread: f32) {
	glow(a, r, color, radius, spread)
	fill(a, r, palette(a).surface, radius)
}
