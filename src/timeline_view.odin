package main

// The Buffer view's timeline (spec-buffer-ui §4): the whole buffer laid end to end with a zoomable, pannable
// window onto it, a ruler of buffer-relative media time, segment joins, the clip selection with its Start/End
// handles, event markers and the playhead. Clicking or dragging on the track seeks; right-clicking opens the
// timeline menu.

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "cosmos:ui"
import "clipmos:events"
import "clipmos:timeline"

// TIMELINE_WHEEL_ZOOM is the zoom factor per wheel notch; TIMELINE_BUTTON_ZOOM the factor of the zoom buttons
// and keys (spec-buffer-ui 4.1, 4.2).
TIMELINE_WHEEL_ZOOM :: 1.3
TIMELINE_BUTTON_ZOOM :: 1.4

// How long after a handle drag a press on the track is swallowed, so the release does not also seek (E6).
@(private = "file")
TIMELINE_SWALLOW_MS :: 60

// Timeline_Drag is what a held left button is dragging.
Timeline_Drag :: enum {
	None,
	In_Handle,
	Out_Handle,
	Scrub,
	Thumb,
}

// Timeline_View holds the timeline's window onto the track and its pointer state.
Timeline_View :: struct {
	view:          timeline.View,
	// The track's rect in window pixels as of the last timeline_draw (its width maps zoom anchors).
	track:         Rect,
	width:         f32,
	drag:          Timeline_Drag,
	// The last time a drag seeked to, for the exact seek on release.
	drag_ms:       i64,
	// Where in the scrollbar thumb the pointer grabbed it.
	thumb_grab:    f32,
	swallow_until: i64,
	// An Alt+drag on a handle moves the whole range: the time under the press and the bounds it started
	// from.
	move_range:    bool,
	move_press_ms: i64,
	move_in_ms:    i64,
	move_out_ms:   i64,
	// The marker under the pointer last frame; it is drawn enlarged and on top.
	hover_marker:  Id,
}

timeline_init :: proc(a: ^App) {
	a.timeline = {
		view = {zoom = timeline.MIN_ZOOM},
	}
}

timeline_destroy :: proc(a: ^App) {
	a.timeline = {}
}

// timeline_zoom multiplies the zoom by `factor`, rounded to two decimals and clamped to 1-20, keeping the
// time `anchor_secs` under the same x (E37); an anchor outside the visible window zooms about its centre.
timeline_zoom :: proc(a: ^App, factor: f64, anchor_secs: f64) {
	tl := &a.timeline
	total := a.track.total_secs
	timeline.view_clamp(&tl.view, total)
	prev := tl.view.zoom
	next := clamp(math.round(prev * factor * 100) / 100, timeline.MIN_ZOOM, timeline.MAX_ZOOM)
	if next == prev {
		return
	}
	visible := timeline.view_visible_secs(tl.view, total)
	anchor := anchor_secs
	if math.is_nan(anchor) || anchor < tl.view.start_secs || anchor > tl.view.start_secs + visible {
		anchor = tl.view.start_secs + visible / 2
	}
	x := timeline.view_x(tl.view, total, tl.width, anchor)
	timeline.view_zoom_at(&tl.view, total, tl.width, x, next)
}

// timeline_fit shows the whole buffer again.
timeline_fit :: proc(a: ^App) {
	a.timeline.view = {zoom = timeline.MIN_ZOOM}
}

// timeline_centre_secs is the timeline position at the middle of the visible window.
timeline_centre_secs :: proc(a: ^App) -> f64 {
	v := a.timeline.view
	return v.start_secs + timeline.view_visible_secs(v, a.track.total_secs) / 2
}

// timeline_clock_text is `HH:MM:SS` local wall-clock text of `ms`, valid for this frame.
timeline_clock_text :: proc(ms: i64) -> string {
	buf: [16]u8
	return strings.clone(timeline.format_clock(ms, buf[:]), context.temp_allocator)
}

// timeline_duration_text is `m:ss` / `h:mm:ss` text of `secs`, valid for this frame.
timeline_duration_text :: proc(secs: f64) -> string {
	buf: [16]u8
	return strings.clone(timeline.format_duration(secs, buf[:]), context.temp_allocator)
}

// event_glyph is the icon of an event kind (spec-buffer-ui 4.4 table).
event_glyph :: proc(k: events.Kind) -> Glyph {
	switch k {
	case .Multikill_5k:
		return .Crown
	case .Multikill_4k, .Multikill_3k, .Bomb_Exploded:
		return .Flame
	case .Multikill_2k, .Zeus_Kill:
		return .Bolt
	case .Knife_Kill:
		return .Swords
	case .Blind_Kill:
		return .Eye_Off
	case .Low_Hp_Clutch:
		return .Heart_Pulse
	case .Smoke_Kill:
		return .Fog
	case .Mvp:
		return .Star
	case .High_Dmg:
		return .Sparkles
	case .Headshot:
		return .Crosshair
	case .Kill:
		return .Target
	case .Death:
		return .Skull
	case .Bomb_Planted:
		return .Bomb
	case .Bomb_Defused:
		return .Shield_Check
	case .Round_Start:
		return .Flag
	case .Round_End:
		return .Check_Circle
	case .Bookmark:
		return .Bookmark
	case .Session_Change:
		return .Circle
	}
	return .Circle
}

// event_color is an event's category colour from the theme: plain kills, multikills rising with size, the
// bomb, rounds and deaths muted, and bookmarks, kept apart so markers stay readable.
event_color :: proc(a: ^App, k: events.Kind) -> [4]f32 {
	pal := palette(a)
	switch k {
	case .Multikill_5k, .Mvp:
		return pal.warning
	case .Multikill_4k:
		return pal.danger
	case .Multikill_3k:
		return timeline_mix(pal.accent, pal.danger, 0.5)
	case .Multikill_2k:
		return pal.accent
	case .Knife_Kill, .Zeus_Kill, .Blind_Kill, .Smoke_Kill, .Low_Hp_Clutch, .High_Dmg:
		return timeline_mix(pal.info, pal.accent, 0.5)
	case .Headshot, .Kill:
		return pal.info
	case .Bomb_Planted, .Bomb_Exploded:
		return timeline_mix(pal.warning, pal.danger, 0.5)
	case .Bomb_Defused:
		return pal.success
	case .Round_Start, .Round_End, .Death, .Session_Change:
		return pal.muted
	case .Bookmark:
		return pal.text
	}
	return pal.muted
}

// timeline_draw draws the timeline viewport `r` (1 px outline, the 48 DIP track and the 6 DIP scrollbar)
// and handles its pointer input, wheel included (E4).
timeline_draw :: proc(a: ^App, r: Rect) {
	tl := &a.timeline
	pal := palette(a)
	radius := ui.RADIUS_CONTROL * a.scale
	fill(a, r, pal.surface, radius)
	stroke(a, r, pal.border, radius, 1)
	inner := rect_inset(r, 1, 1)
	bar := cut_bottom(&inner, dp(a, 6))
	track := inner
	tl.track, tl.width = track, track.width
	total := a.track.total_secs
	timeline.view_clamp(&tl.view, total)
	has_track := len(a.track.items) > 0 && total > 0
	if has_track && viewer_playing(a) && !viewer_previewing(a) && tl.drag == .None {
		timeline.view_follow(&tl.view, total, viewer_position_secs(a))
	}
	modal := modal_open(a)

	// The track itself: wheel zoom/pan, click and drag to seek, right-click for the menu.
	track_hit := interact(a, id_of("timeline.track"), track)
	if !modal {
		notches_y, notches_x := wheel_take(a, track)
		if notches_y != 0 && has_track {
			anchor := timeline.view_sec(tl.view, total, track.width, a.ui.pointer.x - track.x)
			timeline_zoom(a, math.pow(TIMELINE_WHEEL_ZOOM, f64(notches_y)), anchor)
		}
		if notches_x != 0 && has_track {
			step := timeline.view_visible_secs(tl.view, total) / 10
			timeline.view_pan(&tl.view, total, -f64(notches_x) * step)
		}
		timeline_track_input(a, track, track_hit, has_track)
	}

	layer_push(a, r)
	if has_track {
		timeline_draw_ruler(a, track)
	}
	band, has_band := timeline_band(a, track)
	if has_band {
		band_fill := pal.accent
		band_fill.a = 0.18
		fill(a, band, band_fill)
		line_v(a, band.x + dp(a, 1), track.y, track.y + track.height, pal.accent, dp(a, 2))
		line_v(a, band.x + band.width - dp(a, 1), track.y, track.y + track.height, pal.accent, dp(a, 2))
	}
	layer_pop(a)
	if has_track {
		timeline_draw_markers(a, r, track, modal)
		timeline_draw_playhead(a, r, track)
	}
	if has_band {
		timeline_draw_handles(a, r, track, band, modal)
	}
	timeline_scrollbar(a, bar, modal)
}

// timeline_time_at is the absolute time under window x, clamped to the track (spec-buffer-ui 4.5).
@(private = "file")
timeline_time_at :: proc(a: ^App, track: Rect, x: f32) -> i64 {
	sec := timeline.view_sec(a.timeline.view, a.track.total_secs, track.width, x - track.x)
	return timeline.pos_to_abs(a.track, clamp(sec, 0, a.track.total_secs))
}

// timeline_x is the window x of timeline position `sec`.
@(private = "file")
timeline_x :: proc(a: ^App, track: Rect, sec: f64) -> f32 {
	return track.x + timeline.view_x(a.timeline.view, a.track.total_secs, track.width, sec)
}

// timeline_track_input turns presses on the empty track into seeks: a click seeks exactly, a drag scrubs on
// keyframes and seeks exactly on release (4.6); a right-click opens the menu at that time (4.8).
@(private = "file")
timeline_track_input :: proc(a: ^App, track: Rect, hit: Interaction, has_track: bool) {
	tl := &a.timeline
	if !has_track {
		return
	}
	if hit.right_clicked {
		timeline_menu_open(a, hit.pos, timeline_time_at(a, track, hit.pos.x))
		return
	}
	if hit.pressed && tl.drag == .None {
		if a.now_ms < tl.swallow_until {
			return
		}
		timeline_menu_close(a)
		tl.drag = .Scrub
		tl.drag_ms = timeline_time_at(a, track, hit.pos.x)
	}
	if tl.drag != .Scrub {
		return
	}
	target := timeline_time_at(a, track, hit.pos.x)
	if hit.released || .Left not_in a.ui.mouse_down {
		tl.drag = .None
		viewer_seek_ms(a, target, true)
		return
	}
	if hit.dragging && target != tl.drag_ms {
		tl.drag_ms = target
		viewer_seek_ms(a, target, false)
	}
}

// timeline_draw_ruler draws the ticks with their buffer-relative labels and the segment joins (4.3, 4.4).
@(private = "file")
timeline_draw_ruler :: proc(a: ^App, track: Rect) {
	pal := palette(a)
	total := a.track.total_secs
	ticks := timeline.ticks(a.timeline.view, total, track.width, context.temp_allocator)
	for tick in ticks {
		x := math.round(timeline_x(a, track, tick.sec))
		if tick.major {
			line_v(a, x, track.y, track.y + track.height, pal.faint)
			label := Rect{x + dp(a, 3), track.y + dp(a, 2), dp(a, 64), dp(a, 14)}
			text(a, label, tick.label, .Tiny, pal.muted)
		} else {
			line_v(a, x, track.y, track.y + dp(a, 8), pal.faint)
		}
	}
	for item, i in a.track.items {
		if i == 0 {
			continue
		}
		x := math.round(timeline_x(a, track, item.start_sec))
		if x >= track.x && x <= track.x + track.width {
			line_v(a, x, track.y, track.y + track.height, pal.faint)
		}
	}
}

// timeline_band is the clip selection's rect on the track, when both bounds are set and in order. Bounds in
// a gap snap to the next segment so the range stays visible (E23).
@(private = "file")
timeline_band :: proc(a: ^App, track: Rect) -> (band: Rect, ok: bool) {
	b := a.buf
	if !b.has_in || !b.has_out || b.out_ms <= b.in_ms || len(a.track.items) == 0 {
		return {}, false
	}
	in_x := timeline_x(a, track, timeline.abs_to_pos_snapped(a.track, b.in_ms))
	out_x := timeline_x(a, track, timeline.abs_to_pos_snapped(a.track, b.out_ms))
	if out_x <= in_x {
		return {}, false
	}
	return {in_x, track.y, out_x - in_x, track.height}, true
}

@(private = "file")
Timeline_Marker :: struct {
	rect:    Rect,
	kind:    events.Kind,
	tier:    events.Tier,
	tag:     string,
	// Index into this frame's scoped events.
	event:   int,
	// Drawn icon-only because its full pill would overlap a marker placed before it.
	compact: bool,
	hovered: bool,
}

// timeline_draw_markers draws one marker per scoped event that falls on the buffer (so the filter chips and
// the selected session filter them too, E32), with the hovered one enlarged on top and its tooltip; a click
// seeks five seconds before the event (E21). In a cluster, markers are placed highest tier first (earliest
// first within a tier); one whose full pill would overlap an already placed marker drops its tag, so tags
// never draw over each other. Lower tiers draw first, each group in its own layer, so higher tiers sit on
// top.
@(private = "file")
timeline_draw_markers :: proc(a: ^App, clip: Rect, track: Rect, modal: bool) {
	tl := &a.timeline
	items := a.track.items
	first_ms, last_ms := items[0].start_ms, items[len(items) - 1].end_ms
	scoped := services_scoped_events(a)
	markers := make([dynamic]Timeline_Marker, 0, len(scoped), context.temp_allocator)
	centre_y := track.y + track.height * 0.56
	for e, index in scoped {
		if e.kind == .Session_Change || e.timestamp_ms < first_ms || e.timestamp_ms > last_ms {
			continue
		}
		x := timeline_x(a, track, timeline.abs_to_pos_snapped(a.track, e.timestamp_ms))
		if x < track.x - dp(a, 40) || x > track.x + track.width + dp(a, 40) {
			continue
		}
		tier := events.kind_tier(e.kind)
		tag := events.kind_tag(e.kind)
		m := Timeline_Marker {
			kind  = e.kind,
			tier  = tier,
			tag   = tag,
			event = index,
		}
		m.rect = timeline_marker_rect(a, x, centre_y, tier, tag)
		append(&markers, m)
	}
	// Higher tiers claim their room first; the stable sort keeps time order within a tier.
	slice.stable_sort_by(markers[:], proc(x, y: Timeline_Marker) -> bool {return x.tier > y.tier})
	gap := dp(a, 2)
	for &m, i in markers {
		if m.tag == "" {
			continue
		}
		for placed in markers[:i] {
			r := placed.rect
			if m.rect.x < r.x + r.width + gap && r.x < m.rect.x + m.rect.width + gap {
				m.compact = true
				break
			}
		}
	}
	for &m in markers {
		id := id_of(scoped[m.event].id)
		m.hovered = tl.hover_marker == id
		x := m.rect.x + m.rect.width / 2
		if m.hovered {
			m.rect = timeline_scale_rect(timeline_marker_rect(a, x, centre_y, m.tier, m.tag), 1.25)
			m.compact = false
		} else if m.compact {
			m.rect = timeline_marker_rect(a, x, centre_y, m.tier, "")
		}
	}
	// Register hits and draw in stacking order: by tier, icon-only before tagged, the hovered one last.
	hover: Id
	for tier in events.Tier {
		for compact in ([2]bool{true, false}) {
			pushed := false
			for m in markers {
				if m.tier != tier || m.compact != compact || m.hovered {
					continue
				}
				if !pushed {
					layer_push(a, clip)
					pushed = true
				}
				timeline_marker_place(a, scoped[m.event], m, modal, &hover)
			}
			if pushed {
				layer_pop(a)
			}
		}
	}
	for m in markers {
		if m.hovered {
			layer_push(a, clip)
			timeline_marker_place(a, scoped[m.event], m, modal, &hover)
			layer_pop(a)
		}
	}
	tl.hover_marker = hover
}

// timeline_marker_rect is a marker pill centred on x: icon plus the short tag, or icon only for "".
@(private = "file")
timeline_marker_rect :: proc(a: ^App, x, centre_y: f32, tier: events.Tier, tag: string) -> Rect {
	h, pad, icon := timeline_marker_metrics(a, tier)
	w := pad * 2 + icon
	if tag != "" {
		w += dp(a, 3) + text_width(a, tag, .Tiny)
	}
	w = max(w, dp(a, 19))
	return {math.round(x - w / 2), math.round(centre_y - h / 2), w, h}
}

// timeline_marker_place registers a marker's hit region, runs its input and draws it.
@(private = "file")
timeline_marker_place :: proc(a: ^App, e: events.Event, m: Timeline_Marker, modal: bool, hover: ^Id) {
	id := id_of(e.id)
	hit := interact(a, id, m.rect, .Hand)
	if !modal {
		timeline_marker_input(a, e, id, m.rect, hit, hover)
	}
	timeline_draw_marker(a, m)
}

// timeline_marker_input gives a marker its tooltip `<label> (<clock>)` and seeks five seconds before the
// event on click (E21); the click does not reach the track.
@(private = "file")
timeline_marker_input :: proc(a: ^App, e: events.Event, id: Id, rect: Rect, hit: Interaction, hover: ^Id) {
	if hit.hovered {
		hover^ = id
		tooltip_set(a, id, rect, fmt.tprintf("%s (%s)", e.label, timeline_clock_text(e.timestamp_ms)))
	}
	if hit.clicked {
		timeline_menu_close(a)
		viewer_seek_ms(a, e.timestamp_ms - 5000, true)
	}
}

// timeline_marker_metrics is a marker's height, horizontal padding and icon size for its tier (4.4).
@(private = "file")
timeline_marker_metrics :: proc(a: ^App, tier: events.Tier) -> (height, pad, icon: f32) {
	switch tier {
	case .Normal:
		return dp(a, 19), dp(a, 4), dp(a, 10)
	case .Multikill:
		return dp(a, 21), dp(a, 5), dp(a, 10)
	case .Ace:
		return dp(a, 23), dp(a, 6), dp(a, 11)
	}
	return dp(a, 19), dp(a, 4), dp(a, 10)
}

@(private = "file")
timeline_draw_marker :: proc(a: ^App, m: Timeline_Marker) {
	pal := palette(a)
	color := event_color(a, m.kind)
	radius := ui.pill_radius(m.rect)
	if m.tier == .Ace {
		glow(a, m.rect, color, radius, dp(a, 6))
	}
	fill(a, m.rect, timeline_mix(pal.surface_raised, color, 0.28), radius)
	edge := color
	edge.a = 0.85
	stroke(a, m.rect, edge, radius, 1)
	_, pad, icon := timeline_marker_metrics(a, m.tier)
	scale := m.rect.height / (timeline_marker_height(a, m.tier))
	pad *= scale
	icon = math.round(icon * scale)
	icon_r := Rect{m.rect.x + pad, math.round(m.rect.y + (m.rect.height - icon) / 2), icon, icon}
	if m.tag == "" || m.compact {
		icon_r.x = math.round(m.rect.x + (m.rect.width - icon) / 2)
	}
	glyph_draw(a, event_glyph(m.kind), icon_r, color)
	if m.tag != "" && !m.compact {
		tag_x := icon_r.x + icon + dp(a, 3)
		tag_r := Rect{tag_x, m.rect.y, m.rect.x + m.rect.width - pad - tag_x + dp(a, 2), m.rect.height}
		text(a, tag_r, m.tag, .Tiny, pal.text)
	}
}

@(private = "file")
timeline_marker_height :: proc(a: ^App, tier: events.Tier) -> f32 {
	h, _, _ := timeline_marker_metrics(a, tier)
	return h
}

// timeline_draw_playhead draws the 2 px playhead with its glow, overshooting the track by 2 px; it is hidden
// while previewing a clip (E25).
@(private = "file")
timeline_draw_playhead :: proc(a: ^App, clip: Rect, track: Rect) {
	if viewer_previewing(a) {
		return
	}
	if _, ok := viewer_current_ms(a); !ok {
		return
	}
	x := math.round(timeline_x(a, track, viewer_position_secs(a)))
	if x < track.x - 1 || x > track.x + track.width + 1 {
		return
	}
	pal := palette(a)
	w := dp(a, 2)
	over := dp(a, 2)
	head := Rect{x - w / 2, track.y - over, w, track.height + 2 * over}
	layer_push(a, rect_inset(clip, 0, -over))
	glow(a, head, pal.accent, ui.pill_radius(head), dp(a, 5))
	fill(a, head, pal.text, ui.pill_radius(head))
	layer_pop(a)
}

// timeline_draw_handles draws and drives the Start/End clip handles at the selection's edges (4.7): a 12 DIP
// resize zone each, dragging with a live keyframe scrub, an exact seek on release, at least 250 ms apart.
@(private = "file")
timeline_draw_handles :: proc(a: ^App, clip: Rect, track: Rect, band: Rect, modal: bool) {
	tl := &a.timeline
	pal := palette(a)
	layer_push(a, clip)
	defer layer_pop(a)
	half := dp(a, 6)
	edges := [2]f32{band.x, band.x + band.width}
	kinds := [2]Timeline_Drag{.In_Handle, .Out_Handle}
	for kind, i in kinds {
		x := edges[i]
		zone := Rect{x - half, track.y, 2 * half, track.height}
		// Alt over a handle moves the whole range, which the move cursor announces.
		moving := .Alt in a.ui.modifiers || (tl.drag == kind && tl.move_range)
		hit := interact(a, id_of("timeline.handle", i), zone, .Resize_All if moving else .Resize_Horizontal)
		if !modal {
			timeline_handle_input(a, track, kind, hit)
		}
		active := hit.hovered || tl.drag == kind
		grip_h := dp(a, 20) * (1.25 if active else 1)
		grip_y := math.round(track.y + (track.height - grip_h) / 2)
		grip := Rect{math.round(x - dp(a, 2)), grip_y, dp(a, 4), grip_h}
		color := timeline_mix(pal.accent, pal.text, 0.3) if active else pal.accent
		fill(a, grip, color, ui.pill_radius(grip))
	}
}

// timeline_handle_input drags one handle. A plain drag moves that bound (kept MIN_CLIP_MS from the other);
// Alt+drag shifts both bounds by the pointer's travel, keeping the length and staying inside the buffer.
// Either way the viewer scrubs along with the dragged edge and seeks exactly on release.
@(private = "file")
timeline_handle_input :: proc(a: ^App, track: Rect, kind: Timeline_Drag, hit: Interaction) {
	tl := &a.timeline
	b := &a.buf
	if hit.pressed && tl.drag == .None {
		timeline_menu_close(a)
		b.active_round = -1
		tl.drag = kind
		tl.drag_ms = b.in_ms if kind == .In_Handle else b.out_ms
		tl.move_range = .Alt in a.ui.modifiers
		tl.move_press_ms = timeline_time_at(a, track, hit.pos.x)
		tl.move_in_ms, tl.move_out_ms = b.in_ms, b.out_ms
	}
	if tl.drag != kind {
		return
	}
	if hit.released || .Left not_in a.ui.mouse_down {
		tl.drag = .None
		tl.move_range = false
		tl.swallow_until = a.now_ms + TIMELINE_SWALLOW_MS
		viewer_seek_ms(a, tl.drag_ms, true)
		return
	}
	target := timeline_time_at(a, track, hit.pos.x)
	if tl.move_range {
		items := a.track.items
		lo := items[0].start_ms - tl.move_in_ms
		hi := items[len(items) - 1].end_ms - tl.move_out_ms
		// A range already reaching past an end may stay where it is but never moves further out.
		delta := clamp(target - tl.move_press_ms, min(lo, 0), max(hi, 0))
		b.in_ms, b.out_ms = tl.move_in_ms + delta, tl.move_out_ms + delta
		target = b.in_ms if kind == .In_Handle else b.out_ms
	} else if target != tl.drag_ms {
		if kind == .In_Handle {
			b.in_ms = timeline.clamp_in_handle(target, b.out_ms, b.has_out)
		} else {
			b.out_ms = timeline.clamp_out_handle(target, b.in_ms, b.has_in)
		}
	}
	if target == tl.drag_ms {
		return
	}
	tl.drag_ms = target
	viewer_seek_ms(a, target, false)
}

// timeline_scrollbar draws the 6 DIP horizontal scrollbar: a draggable thumb, and a press beside it centres
// the window there.
@(private = "file")
timeline_scrollbar :: proc(a: ^App, bar: Rect, modal: bool) {
	tl := &a.timeline
	pal := palette(a)
	total := a.track.total_secs
	visible := timeline.view_visible_secs(tl.view, total)
	if !(total > 0) || visible >= total {
		return
	}
	thumb_w := max(bar.width * f32(visible / total), dp(a, 16))
	room := bar.width - thumb_w
	thumb_x := bar.x + room * f32(tl.view.start_secs / (total - visible))
	thumb := Rect{thumb_x, bar.y + dp(a, 1), thumb_w, bar.height - dp(a, 2)}
	bar_hit := interact(a, id_of("timeline.scrollbar"), bar)
	thumb_hit := interact(a, id_of("timeline.thumb"), thumb)
	if !modal {
		if thumb_hit.pressed && tl.drag == .None {
			tl.drag = .Thumb
			tl.thumb_grab = thumb_hit.pos.x - thumb.x
		} else if bar_hit.pressed && tl.drag == .None {
			tl.drag = .Thumb
			tl.thumb_grab = thumb_w / 2
		}
		if tl.drag == .Thumb {
			pos := a.ui.pointer
			if room > 0 {
				frac := clamp((pos.x - tl.thumb_grab - bar.x) / room, 0, 1)
				tl.view.start_secs = f64(frac) * (total - visible)
				timeline.view_clamp(&tl.view, total)
			}
			if .Left not_in a.ui.mouse_down {
				tl.drag = .None
			}
		}
	}
	color := pal.muted if tl.drag == .Thumb || thumb_hit.hovered else pal.faint
	fill(a, thumb, color, ui.pill_radius(thumb))
}

// timeline_scale_rect grows `r` by `factor` about its centre.
@(private = "file")
timeline_scale_rect :: proc(r: Rect, factor: f32) -> Rect {
	w, h := r.width * factor, r.height * factor
	return {r.x - (w - r.width) / 2, r.y - (h - r.height) / 2, w, h}
}

// timeline_mix blends two colours, `t` = 0 giving `x`.
timeline_mix :: proc(x, y: [4]f32, t: f32) -> [4]f32 {
	return x + (y - x) * t
}
