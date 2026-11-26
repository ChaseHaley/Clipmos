package main

// The event ribbon (WORK-661): after a jump key (Ctrl+Left/Right, H, L) it names the event the jump went to,
// between the events before and after it, in a strip at the bottom of the video. In fullscreen it rides above
// the dock while the dock shows, else sits at the bottom of the screen. It shows until the playhead is
// EVENT_RIBBON_AFTER_MS past the event, fading over the last EVENT_RIBBON_FADE_MS, or leaves the event's
// lead-in.

import "core:fmt"
import "core:math"
import "core:slice"
import "cosmos:ui"
import "clipmos:events"

// How long past its event the ribbon stays, and over how much of that it fades, in milliseconds.
@(private = "file")
EVENT_RIBBON_AFTER_MS :: 1500
@(private = "file")
EVENT_RIBBON_FADE_MS :: 500
// How far the ribbon stays above the bottom it is given, and from the video's sides, in DIPs.
@(private = "file")
EVENT_RIBBON_MARGIN :: 12
@(private = "file")
EVENT_RIBBON_SIDE_MARGIN :: 16

// The jump the ribbon names, and where it was last drawn (empty while hidden).
Event_Ribbon :: struct {
	shown:    bool,
	event_ms: i64,
	rect:     Rect,
}

// Names the event at `event_ms`, which a jump key went to.
event_ribbon_show :: proc(a: ^App, event_ms: i64) {
	a.event_ribbon.shown, a.event_ribbon.event_ms = true, event_ms
}

// One stop of the jump keys: the strongest event at a time, `more` counting the others there.
@(private = "file")
Event_Ribbon_Stop :: struct {
	ms:    i64,
	kind:  events.Kind,
	label: string,
	more:  int,
}

// The times the jump keys step through, oldest first, as shortcuts_jump_event finds them: the scoped events
// on the buffer but session markers. Frame scratch.
@(private = "file")
event_ribbon_stops :: proc(a: ^App) -> []Event_Ribbon_Stop {
	items := a.track.items
	first_ms, last_ms := items[0].start_ms, items[len(items) - 1].end_ms
	scoped := services_scoped_events(a)
	stops := make([dynamic]Event_Ribbon_Stop, 0, len(scoped), context.temp_allocator)
	for e in scoped {
		if e.kind == .Session_Change || e.timestamp_ms < first_ms || e.timestamp_ms > last_ms {continue}
		append(&stops, Event_Ribbon_Stop{e.timestamp_ms, e.kind, e.label, 0})
	}
	slice.stable_sort_by(stops[:], proc(p, q: Event_Ribbon_Stop) -> bool {return p.ms < q.ms})
	n := 0
	for i in 0 ..< len(stops) {
		s := stops[i]
		if n > 0 && stops[n - 1].ms == s.ms {
			last := &stops[n - 1]
			more := last.more + 1
			if events.kind_tier(s.kind) > events.kind_tier(last.kind) {last^ = s}
			last.more = more
			continue
		}
		stops[n] = s
		n += 1
	}
	return stops[:n]
}

// Draws the ribbon centred on `video` with its bottom `bottom_y`, when a jump's event is still ahead or just
// past, and keeps the toast above it.
event_ribbon_draw :: proc(a: ^App, video: Rect, bottom_y: f32) {
	r := &a.event_ribbon
	r.rect = {}
	if !r.shown {return}
	at, ok := viewer_current_ms(a)
	// A seek clamped into a gap lands a little off the lead-in; 250 ms of slack keeps the ribbon then.
	lead_in := r.event_ms - EVENT_PREROLL_MS - 250
	if !ok || viewer_previewing(a) || at < lead_in || at > r.event_ms + EVENT_RIBBON_AFTER_MS {
		r.shown = false
		return
	}
	stops := event_ribbon_stops(a)
	index := -1
	for s, i in stops {
		if s.ms == r.event_ms {index = i;break}
	}
	if index < 0 {
		r.shown = false
		return
	}
	past := at - (r.event_ms + EVENT_RIBBON_AFTER_MS - EVENT_RIBBON_FADE_MS)
	alpha := f32(1) if past <= 0 else clamp(1 - f32(past) / EVENT_RIBBON_FADE_MS, 0, 1)

	Part :: struct {
		stop:    Event_Ribbon_Stop,
		current: bool,
		title:   string,
		width:   f32,
	}
	parts := make([dynamic]Part, 0, 3, context.temp_allocator)
	if index > 0 {append(&parts, Part{stop = stops[index - 1]})}
	append(&parts, Part{stop = stops[index], current = true})
	if index + 1 < len(stops) {append(&parts, Part{stop = stops[index + 1]})}
	pal := palette(a)
	icon, gap, pad := dp(a, 14), dp(a, 6), dp(a, 10)
	chevron, inner, height := dp(a, 12), dp(a, 4), dp(a, 30)
	total := 2 * inner + f32(len(parts) - 1) * chevron
	for &p in parts {
		p.title = p.stop.label if p.stop.more == 0 else fmt.tprintf("%s +%d", p.stop.label, p.stop.more)
		kind: Text_Kind = .Strong if p.current else .Small
		p.width = math.ceil(2 * pad + icon + gap + text_width(a, p.title, kind)) + 1
		total += p.width
	}
	total = min(total, video.width - 2 * dp(a, EVENT_RIBBON_SIDE_MARGIN))
	outer := height + 2 * inner
	strip := Rect {
		math.round(video.x + (video.width - total) / 2),
		bottom_y - dp(a, EVENT_RIBBON_MARGIN) - outer,
		total,
		outer,
	}
	r.rect = strip
	// The toast stacks above the ribbon rather than over it.
	area := a.overlays.toast_area
	if area.width <= 0 || area.height <= 0 {area = {0, 0, f32(a.width), f32(a.height)}}
	toast_area_set(a, {area.x, area.y, area.width, max(0, min(area.height, strip.y - area.y))})

	fade :: proc(c: [4]f32, k: f32) -> [4]f32 {return {c.r, c.g, c.b, c.a * k}}
	radius := ui.pill_radius(strip)
	layer_push(a, {0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	glow(a, strip, fade(pal.scrim, alpha), radius, dp(a, 14))
	fill(a, strip, fade(pal.surface_raised, 0.94 * alpha), radius)
	stroke(a, strip, fade(pal.border, alpha), radius, 1)
	layer_push(a, strip)
	defer layer_pop(a)
	x := strip.x + inner
	y := strip.y + inner
	for p, k in parts {
		if k > 0 {
			chevron_r := Rect{x, math.round(y + (height - chevron) / 2), chevron, chevron}
			glyph_draw(a, .Right, chevron_r, fade(pal.faint, alpha))
			x += chevron
		}
		part := Rect{x, y, p.width, height}
		color := event_color(a, p.stop.kind)
		if p.current {
			fill(a, part, fade(color, 0.22 * alpha), ui.pill_radius(part))
			stroke(a, part, fade(color, 0.85 * alpha), ui.pill_radius(part), 1)
		}
		icon_r := Rect{part.x + pad, math.round(y + (height - icon) / 2), icon, icon}
		glyph_draw(a, event_glyph(p.stop.kind), icon_r, fade(color if p.current else pal.muted, alpha))
		text_x := icon_r.x + icon + gap
		kind: Text_Kind = .Strong if p.current else .Small
		ink := pal.text if p.current else pal.muted
		text(a, {text_x, y, part.x + part.width - text_x, height}, p.title, kind, fade(ink, alpha))
		x += p.width
	}
}
