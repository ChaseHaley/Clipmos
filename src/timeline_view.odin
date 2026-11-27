package main

// The Buffer view's timeline (spec-buffer-ui §4): the whole buffer laid end to end with a zoomable, pannable
// window onto it, ruler labels of buffer-relative media time, session starts, a tint over the current
// session, the clip selection with its Start/End handles (each shown once set), event markers and the
// playhead. Clicking or dragging on the track seeks, double-clicking starts a clip there and dragging on
// from the double click pulls out its end; right-clicking opens the timeline menu.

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
	// The second press of a double click on the track or a marker, held: moving pulls out the clip's end.
	Mark_End,
}

// Timeline_View holds the timeline's window onto the track and its pointer state.
Timeline_View :: struct {
	view:          timeline.View,
	// The track's rect in window pixels as of the last timeline_draw (its width maps zoom anchors).
	track:         Rect,
	width:         f32,
	drag:          Timeline_Drag,
	// The user moved the window by hand (wheel, Ctrl+wheel, scrollbar, a group zoom), so the playback follow
	// leaves it alone until the playhead is back in the window, a seek or playback starts (timeline_follow).
	detached:      bool,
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
	// For a held double click: where it pressed, whether the pointer has moved since, whether it now drives
	// the clip's start (after pulling the end back past it), and the marker it pressed on (0 for the bare
	// track), whose release then does not seek.
	mark_press_x:  f32,
	mark_moved:    bool,
	mark_start:    bool,
	mark_owner:    Id,
	// The marker under the pointer last frame; it is drawn enlarged and on top.
	hover_marker:    Id,
	// The group pills laid out last frame.
	groups:          [dynamic]Timeline_Group,
	// The marker group whose popover is open (0 = none) and the popover row under the pointer (-1 = none),
	// whose tick is lit.
	group_key:       Id,
	group_hover_row: int,
	// Set by timeline_draw when it laid the open group out this frame, with the group's pill and members
	// (labels are frame scratch); the popover draws only then.
	group_seen:      bool,
	group_pill:      Rect,
	group_members:   [dynamic]Timeline_Member,
	popover_scroll:  Scroll,
	popover_rows:    [dynamic]Timeline_Popover_Row,
}

timeline_init :: proc(a: ^App) {
	a.timeline = {
		view            = {zoom = timeline.MIN_ZOOM},
		group_hover_row = -1,
		groups          = make([dynamic]Timeline_Group),
		group_members   = make([dynamic]Timeline_Member),
		popover_rows    = make([dynamic]Timeline_Popover_Row),
	}
}

timeline_destroy :: proc(a: ^App) {
	delete(a.timeline.groups)
	delete(a.timeline.group_members)
	delete(a.timeline.popover_rows)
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

// TIMELINE_SPAN_MARGIN is the share of a fitted span left free on each side.
@(private = "file")
TIMELINE_SPAN_MARGIN :: 0.02

// timeline_fit_span zooms so absolute times start_ms..end_ms fill the viewport, centred with a small margin,
// as far as MAX_ZOOM allows; the playback follow leaves the window alone until the playhead is in it.
timeline_fit_span :: proc(a: ^App, start_ms, end_ms: i64) {
	total := a.track.total_secs
	if len(a.track.items) == 0 || !(total > 0) {return}
	lo := timeline.abs_to_pos_snapped(a.track, start_ms)
	hi := timeline.abs_to_pos_snapped(a.track, end_ms)
	span := max(hi - lo, 1) * (1 + 2 * TIMELINE_SPAN_MARGIN)
	v := timeline.View{zoom = total / span}
	timeline.view_clamp(&v, total)
	v.start_secs = (lo + hi) / 2 - timeline.view_visible_secs(v, total) / 2
	timeline.view_clamp(&v, total)
	a.timeline.view = v
	a.timeline.detached = true
}

// timeline_fit_session fits the current session, or the whole buffer when there are no sessions.
timeline_fit_session :: proc(a: ^App) {
	if i := services_current_session(a); i >= 0 {
		session := a.sessions[i]
		timeline_fit_span(a, session.start_ms, session.end_ms)
	} else {
		timeline_fit(a)
	}
}

// timeline_follow lets the playback follow page the window to the playhead again after the user moved it.
timeline_follow :: proc(a: ^App) {
	a.timeline.detached = false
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
		return timeline_mix(pal.event_accent, pal.danger, 0.5)
	case .Multikill_2k:
		return pal.event_accent
	case .Knife_Kill, .Zeus_Kill, .Blind_Kill, .Smoke_Kill, .Low_Hp_Clutch, .High_Dmg:
		return timeline_mix(pal.info, pal.event_accent, 0.5)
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
	fill(a, r, pal.track, radius)
	stroke(a, r, pal.border, radius, 1)
	inner := rect_inset(r, 1, 1)
	bar := cut_bottom(&inner, dp(a, 6))
	track := inner
	tl.track, tl.width = track, track.width
	total := a.track.total_secs
	timeline.view_clamp(&tl.view, total)
	has_track := len(a.track.items) > 0 && total > 0
	playhead := viewer_position_secs(a)
	if tl.detached && timeline.view_contains(tl.view, total, playhead) {
		tl.detached = false
	}
	moving := viewer_playing(a) || viewer_frame_key_playing(a)
	if has_track && moving && !viewer_previewing(a) && tl.drag == .None && !tl.detached {
		timeline.view_follow(&tl.view, total, playhead)
	}
	modal := modal_open(a)

	// The track itself: click and drag to seek, right-click for the menu. The wheel anywhere on the
	// viewport (track, ruler, markers, scrollbar) pans: down or right is later, a tenth of the visible span
	// per notch; Ctrl+wheel zooms about the cursor (E4: the wheel never also scrolls anything else). Either
	// way the window stays where the user put it while playing.
	track_hit := interact(a, id_of("timeline.track"), track)
	if !modal {
		notches_y, notches_x := wheel_take(a, r)
		if has_track && .Control in a.ui.modifiers {
			if notches_y != 0 {
				x := clamp(a.ui.wheel_pos.x, track.x, track.x + track.width) - track.x
				anchor := timeline.view_sec(tl.view, total, track.width, x)
				timeline_zoom(a, math.pow(TIMELINE_WHEEL_ZOOM, f64(notches_y)), anchor)
				tl.detached = true
			}
		} else if has_track && (notches_y != 0 || notches_x != 0) {
			step := timeline.view_visible_secs(tl.view, total) / 10
			timeline.view_pan(&tl.view, total, -f64(notches_y + notches_x) * step)
			tl.detached = true
		}
		timeline_track_input(a, track, track_hit, has_track)
		// The bare track (not a marker, a group or a handle, which own their hover) shows the hover
		// thumbnail, except while dragging or with a menu or popover open.
		if has_track && track_hit.hovered && tl.drag == .None && !timeline_menu_is_open(a) {
			pixel_ms := timeline.view_visible_secs(tl.view, total) * 1000 / f64(max(track.width, 1))
			thumbnail_hover(a, timeline_time_at(a, track, a.ui.pointer.x), pixel_ms, a.ui.pointer.x, r.y)
		}
	}

	layer_push(a, r)
	if has_track {
		timeline_draw_session(a, track)
		timeline_draw_ruler(a, track)
	}
	band, has_band := timeline_band(a, track)
	if has_band {
		band_fill := pal.accent
		band_fill.a = 0.18
		fill(a, band, band_fill)
	}
	if x, ok := timeline_bound_x(a, track, true); ok {
		accent_bar(a, {x + dp(a, 1), track.y, dp(a, 2), track.height}, pal.accent)
	}
	if x, ok := timeline_bound_x(a, track, false); ok {
		accent_bar(a, {x - dp(a, 1), track.y, dp(a, 2), track.height}, pal.accent)
	}
	layer_pop(a)
	if has_track {
		timeline_draw_markers(a, r, track, modal)
		timeline_draw_playhead(a, r, track)
	}
	timeline_draw_handles(a, r, track, modal)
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
// keyframes and seeks exactly on release (4.6); a double click starts a clip there (timeline_mark_press); a
// right-click opens the menu at that time (4.8). It also runs a held double click's drag, wherever it
// pressed.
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
		if hit.double_clicked {
			timeline_mark_press(a, hit.pos.x, 0)
		} else {
			timeline_menu_close(a)
			tl.drag, tl.drag_ms = .Scrub, timeline_time_at(a, track, hit.pos.x)
		}
	}
	if tl.drag == .Mark_End {
		timeline_mark_end_input(a, track)
		return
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

// timeline_mark_press starts a clip at window x for a double click on the track or on the marker `owner`
// (0 for the track) and moves the playhead there; held, timeline_mark_end_input drags out its end.
@(private = "file")
timeline_mark_press :: proc(a: ^App, x: f32, owner: Id) {
	tl := &a.timeline
	timeline_menu_close(a)
	mark_in(a, timeline_time_at(a, tl.track, x))
	viewer_seek_ms(a, a.buf.in_ms, true)
	tl.drag, tl.drag_ms = .Mark_End, a.buf.in_ms
	tl.mark_press_x, tl.mark_moved, tl.mark_start, tl.mark_owner = x, false, false, owner
}

// timeline_mark_end_input runs a held double click. Once the pointer moves the clip's end follows it out from
// the start the double click set (replacing any end it already had); pulled back past the start it becomes
// the start, as a dragged handle does (timeline.drag_handle). The viewer scrubs along and seeks exactly on
// release.
@(private = "file")
timeline_mark_end_input :: proc(a: ^App, track: Rect) {
	tl := &a.timeline
	b := &a.buf
	if .Left not_in a.ui.mouse_down {
		tl.drag = .None
		if tl.mark_moved {viewer_seek_ms(a, tl.drag_ms, true)}
		return
	}
	x := a.ui.pointer.x
	target := timeline_time_at(a, track, x)
	out := b.out_ms
	if !tl.mark_moved {
		if abs(x - tl.mark_press_x) <= dp(a, 4) {return}
		tl.mark_moved, out = true, b.in_ms
	} else if target == tl.drag_ms {
		return
	}
	start: bool
	b.in_ms, b.out_ms, start = timeline.drag_handle(tl.mark_start, target, b.in_ms, out)
	b.has_out, tl.mark_start = true, start
	tl.drag_ms = target
	viewer_seek_ms(a, target, false)
}

// timeline_marker_press runs a marker's presses: a click seeks five seconds before the event at `ms` (E21),
// and a double click starts a clip under the pointer as on the bare track, its release seeking nowhere.
@(private = "file")
timeline_marker_press :: proc(a: ^App, id: Id, hit: Interaction, ms: i64) {
	tl := &a.timeline
	if hit.pressed {
		tl.mark_owner = 0
		if hit.double_clicked && tl.drag == .None {timeline_mark_press(a, hit.pos.x, id)}
	}
	if hit.clicked && tl.mark_owner != id {
		timeline_menu_close(a)
		viewer_seek_event(a, ms)
	}
}

// timeline_draw_ruler draws the major ticks' buffer-relative labels without tick lines and a line where each
// later session starts. Segment joins are not drawn: they are recording splits, not moments the user
// navigates by.
@(private = "file")
timeline_draw_ruler :: proc(a: ^App, track: Rect) {
	pal := palette(a)
	total := a.track.total_secs
	ticks := timeline.ticks(a.timeline.view, total, track.width, context.temp_allocator)
	for tick in ticks {
		if !tick.major {
			continue
		}
		x := math.round(timeline_x(a, track, tick.sec))
		label := Rect{x + dp(a, 3), track.y + dp(a, 2), dp(a, 64), dp(a, 14)}
		text(a, label, tick.label, .Tiny, pal.muted)
	}
	first_ms := a.track.items[0].start_ms
	// Muted rather than accent so a session start never reads as the playhead.
	color := pal.muted
	for block in a.sessions {
		if block.start_ms <= first_ms {
			continue
		}
		x := math.round(timeline_x(a, track, timeline.abs_to_pos_snapped(a.track, block.start_ms)))
		if x > track.x && x <= track.x + track.width {
			line_v(a, x, track.y, track.y + track.height, color, dp(a, 1))
		}
	}
}

// TIMELINE_SESSION_TINT is the accent's alpha over the current session's stretch: well under the clip
// selection's 0.18, so the two never read alike.
@(private = "file")
TIMELINE_SESSION_TINT :: 0.07

// timeline_draw_session tints the current session's stretch of the track, so the timeline shows which
// session the playhead is in while every session's events stay on it.
@(private = "file")
timeline_draw_session :: proc(a: ^App, track: Rect) {
	i := services_current_session(a)
	if i < 0 {
		return
	}
	session := a.sessions[i]
	lo := math.round(timeline_x(a, track, timeline.abs_to_pos_snapped(a.track, session.start_ms)))
	hi := math.round(timeline_x(a, track, timeline.abs_to_pos_snapped(a.track, session.end_ms)))
	lo, hi = max(lo, track.x), min(hi, track.x + track.width)
	if hi <= lo {
		return
	}
	tint := palette(a).accent
	tint.a = TIMELINE_SESSION_TINT
	fill(a, {lo, track.y, hi - lo, track.height}, tint)
}

// timeline_band is the clip selection's rect on the track, when both bounds are set and in order.
@(private = "file")
timeline_band :: proc(a: ^App, track: Rect) -> (band: Rect, ok: bool) {
	in_x := timeline_bound_x(a, track, true) or_return
	out_x := timeline_bound_x(a, track, false) or_return
	if out_x <= in_x {
		return {}, false
	}
	return {in_x, track.y, out_x - in_x, track.height}, true
}

// timeline_bound_x is the window x of the clip's Start (`start`) or End bound, when it is set. A bound in a
// gap snaps to the next segment so it stays visible (E23).
@(private = "file")
timeline_bound_x :: proc(a: ^App, track: Rect, start: bool) -> (x: f32, ok: bool) {
	b := a.buf
	set := b.has_in if start else b.has_out
	if !set || len(a.track.items) == 0 {
		return
	}
	ms := b.in_ms if start else b.out_ms
	return timeline_x(a, track, timeline.abs_to_pos_snapped(a.track, ms)), true
}

// Timeline_Marker is one drawn pill: a single event, or a group of nearby events shown by its strongest
// member with `more` counting the others. The Buffer timeline and the Editor's Clips track share it.
Timeline_Marker :: struct {
	rect:    Rect,
	kind:    events.Kind,
	tier:    events.Tier,
	tag:     string,
	more:    int,
	hovered: bool,
}

// Timeline_Member is one event of a marker group, oldest first: its time, its place on the track and what the
// popover lists. `label` is frame scratch.
Timeline_Member :: struct {
	ms:    i64,
	sec:   f64,
	x:     f32,
	kind:  events.Kind,
	label: string,
}

// Timeline_Group is a group pill as last laid out, for hit tests and tests: its id, rect, member count and
// the times of its first and last member.
Timeline_Group :: struct {
	key:               Id,
	pill:              Rect,
	count:             int,
	first_ms, last_ms: i64,
}

// Timeline_Popover_Row is a row of the group popover as last drawn: its rect and its event's time.
Timeline_Popover_Row :: struct {
	rect: Rect,
	ms:   i64,
}

// TIMELINE_GROUP_SPAN is how many pill spacings a group may span before the next marker starts a new one.
TIMELINE_GROUP_SPAN :: 3

// timeline_draw_markers draws the scoped events that fall on the visible track, so the filter chips filter
// them too. Only events whose pills would overlap are grouped (timeline cluster_markers): a group draws one
// pill, its strongest member's glyph and tag with a `+N` count, over thin ticks at each member's real time.
// A single marker enlarges on hover with its tooltip and seeks five seconds before the event on click
// (E21); a group opens its popover on hover and seeks before its first event on click.
@(private = "file")
timeline_draw_markers :: proc(a: ^App, clip: Rect, track: Rect, modal: bool) {
	tl := &a.timeline
	pal := palette(a)
	items := a.track.items
	first_ms, last_ms := items[0].start_ms, items[len(items) - 1].end_ms
	scoped := services_scoped_events(a)
	Entry :: struct {
		member: Timeline_Member,
		id:     string,
		width:  f32,
	}
	entries := make([dynamic]Entry, 0, len(scoped), context.temp_allocator)
	widest := dp(a, 19)
	for e in scoped {
		if e.kind == .Session_Change || e.timestamp_ms < first_ms || e.timestamp_ms > last_ms {
			continue
		}
		sec := timeline.abs_to_pos_snapped(a.track, e.timestamp_ms)
		x := timeline_x(a, track, sec)
		if x < track.x || x > track.x + track.width {
			continue
		}
		tier := events.kind_tier(e.kind)
		width := timeline_marker_rect(a, x, 0, tier, events.kind_tag(e.kind)).width
		widest = max(widest, width)
		append(&entries, Entry{{e.timestamp_ms, sec, x, e.kind, e.label}, e.id, width})
	}
	slice.stable_sort_by(entries[:], proc(p, q: Entry) -> bool {return p.member.ms < q.member.ms})
	members := make([]Timeline_Member, len(entries), context.temp_allocator)
	xs := make([]f32, len(entries), context.temp_allocator)
	widths := make([]f32, len(entries), context.temp_allocator)
	for entry, i in entries {
		members[i], xs[i], widths[i] = entry.member, entry.member.x, entry.width
	}
	badge_w := timeline_badge_width(a)
	gap := dp(a, 2)
	// A group pill is at most this wide; it bounds the span a group may cover and keeps pills on the track.
	pill := widest + badge_w + gap
	lo, hi := track.x + pill / 2, track.x + track.width - pill / 2
	span := TIMELINE_GROUP_SPAN * pill
	clusters := timeline.cluster_markers(xs, widths, gap, badge_w, span, lo, hi, context.temp_allocator)

	clear(&tl.groups)
	open_found := false
	hover: Id
	centre_y := track.y + track.height * 0.56
	layer_push(a, clip)
	// Ticks first, along the track's bottom edge at each event's real time: every kill in its event colour,
	// so kills merged into a group pill still show where they happened, and every member of the open
	// group in the accent, the hovered popover row's taller.
	bottom := track.y + track.height
	for c in clusters {
		open := c.count > 1 && id_of(entries[c.first].id, c.count) == tl.group_key
		for m, i in members[c.first:][:c.count] {
			if !open && m.kind not_in events.KILL_KINDS {
				continue
			}
			lit := open && i == tl.group_hover_row
			tick_h := dp(a, 9) if lit else dp(a, 6)
			color := pal.accent if open else event_color(a, m.kind)
			line_v(a, math.round(m.x), bottom - tick_h, bottom, color, dp(a, 2) if lit else dp(a, 1))
		}
	}
	hovered_single := -1
	for c, k in clusters {
		group := members[c.first:][:c.count]
		if c.count == 1 {
			if id_of(entries[c.first].id) == tl.hover_marker {
				// Drawn last, over its neighbours.
				hovered_single = k
				continue
			}
			timeline_single_marker(a, group[0], entries[c.first].id, c.x, centre_y, modal, &hover)
			continue
		}
		lead := group[0]
		for m in group {
			if events.kind_tier(m.kind) > events.kind_tier(lead.kind) {
				lead = m
			}
		}
		marker := Timeline_Marker {
			kind = lead.kind,
			tier = events.kind_tier(lead.kind),
			tag  = events.kind_tag(lead.kind),
			more = c.count - 1,
		}
		marker.rect = timeline_marker_rect(a, c.x, centre_y, marker.tier, marker.tag)
		marker.rect.width += badge_w
		marker.rect.x = math.round(c.x - marker.rect.width / 2)
		key := id_of(entries[c.first].id, c.count)
		append(&tl.groups, Timeline_Group{key, marker.rect, c.count, group[0].ms, group[c.count - 1].ms})
		hit := interact(a, key, marker.rect, .Hand)
		if !modal {
			if hit.hovered && key != tl.group_key {
				tl.group_key, tl.group_hover_row = key, -1
				tl.popover_scroll = {}
			}
			// Like a single marker: five seconds before the group's first event.
			timeline_marker_press(a, key, hit, group[0].ms)
		}
		if key == tl.group_key {
			open_found = true
			tl.group_seen, tl.group_pill = true, marker.rect
			clear(&tl.group_members)
			append(&tl.group_members, ..group)
		}
		marker.hovered = hit.hovered || key == tl.group_key
		timeline_draw_marker(a, marker)
	}
	layer_pop(a)
	if hovered_single >= 0 {
		c := clusters[hovered_single]
		layer_push(a, clip)
		timeline_single_marker(a, members[c.first], entries[c.first].id, c.x, centre_y, modal, &hover)
		layer_pop(a)
	}
	tl.hover_marker = hover
	if tl.group_key != 0 && !open_found {
		timeline_group_close(a)
	}
}

// timeline_single_marker draws one ungrouped event marker at `x` (enlarged while hovered; the caller draws
// that one last, in its own layer) and runs its tooltip and click.
@(private = "file")
timeline_single_marker :: proc(
	a: ^App,
	m: Timeline_Member,
	event_id: string,
	x, centre_y: f32,
	modal: bool,
	hover: ^Id,
) {
	id := id_of(event_id)
	marker := Timeline_Marker {
		kind    = m.kind,
		tier    = events.kind_tier(m.kind),
		tag     = events.kind_tag(m.kind),
		hovered = a.timeline.hover_marker == id,
	}
	marker.rect = timeline_marker_rect(a, x, centre_y, marker.tier, marker.tag)
	if marker.hovered {
		marker.rect = timeline_scale_rect(marker.rect, 1.25)
	}
	hit := interact(a, id, marker.rect, .Hand)
	if !modal {
		timeline_marker_input(a, m, id, marker.rect, hit, hover)
	}
	timeline_draw_marker(a, marker)
}

// timeline_group_close closes the marker group popover.
timeline_group_close :: proc(a: ^App) {
	tl := &a.timeline
	tl.group_key, tl.group_hover_row = 0, -1
	clear(&tl.popover_rows)
}

// timeline_group_open reports whether a marker group popover is showing.
timeline_group_open :: proc(a: ^App) -> bool {
	return a.timeline.group_key != 0
}

// timeline_popover_draw draws the open group's popover above the track, over every view: its events oldest
// first (at most eight rows, then it scrolls), each with its glyph, label and clock. Hovering a row lights
// its tick; clicking it seeks five seconds before the event and closes. The popover stays while the pointer
// is over the pill, the popover or the strip between them; a press elsewhere or Escape closes it.
timeline_popover_draw :: proc(a: ^App) {
	tl := &a.timeline
	seen := tl.group_seen
	tl.group_seen = false
	clear(&tl.popover_rows)
	if tl.group_key == 0 {
		return
	}
	if !seen || a.mode != .Buffer || modal_open(a) {
		timeline_group_close(a)
		return
	}
	pal := palette(a)
	pad, row_h := dp(a, 5), dp(a, 24)
	rows := len(tl.group_members)
	width := dp(a, 250)
	height := pad * 2 + f32(min(rows, 8)) * row_h
	pill := tl.group_pill
	x := clamp(math.round(pill.x + pill.width / 2 - width / 2), 0, max(0, f32(a.width) - width))
	y := max(0, math.round(tl.track.y - dp(a, 6) - height))
	panel := Rect{x, y, width, height}
	bridge := Rect{pill.x, panel.y + panel.height, pill.width, pill.y - (panel.y + panel.height)}
	pointer := a.ui.pointer
	over := rect_contains(pill, pointer) || rect_contains(panel, pointer) || rect_contains(bridge, pointer)
	if !over {
		timeline_group_close(a)
		return
	}

	layer_push(a, Rect{0, 0, f32(a.width), f32(a.height)})
	defer layer_pop(a)
	glass_popup(a, panel)
	_ = interact(a, id_of("timeline.popover"), panel)
	body := rect_inset(panel, pad, pad)
	scroll_id := id_of("timeline.popover.scroll")
	origin := scroll_begin(a, scroll_id, &tl.popover_scroll, body)
	tl.group_hover_row = -1
	chosen: i64
	has_choice := false
	icon := dp(a, 14)
	for m, i in tl.group_members {
		row := Rect{body.x, origin + f32(i) * row_h, body.width, row_h}
		hit := interact(a, id_of("timeline.popover.row", i), row, .Hand)
		append(&tl.popover_rows, Timeline_Popover_Row{row, m.ms})
		if hit.hovered {
			tl.group_hover_row = i
			fill(a, row, pal.selection, ui.pill_radius(row))
		}
		content := rect_inset(row, dp(a, 8), 0)
		glyph_r := cut_left(&content, icon)
		glyph_r = {glyph_r.x, math.round(row.y + (row.height - icon) / 2), icon, icon}
		glyph_draw(a, event_glyph(m.kind), glyph_r, event_color(a, m.kind))
		_ = cut_left(&content, dp(a, 8))
		clock := timeline_clock_text(m.ms)
		clock_r := cut_right(&content, text_width(a, clock, .Small))
		text(a, clock_r, clock, .Small, pal.muted, .Right)
		_ = cut_right(&content, dp(a, 8))
		text(a, content, m.label, .Body, pal.text)
		if hit.clicked {
			chosen, has_choice = m.ms, true
		}
	}
	scroll_end(a, scroll_id, &tl.popover_scroll, body, f32(rows) * row_h)
	if has_choice {
		timeline_group_close(a)
		viewer_seek_event(a, chosen)
	}
}

// timeline_badge_width is the room a group pill adds for its `+N` count.
timeline_badge_width :: proc(a: ^App) -> f32 {
	return math.round(text_width(a, "+99", .Tiny) + dp(a, 8))
}

// timeline_marker_rect is a marker pill centred on x: icon plus the short tag, or icon only for "".
timeline_marker_rect :: proc(a: ^App, x, centre_y: f32, tier: events.Tier, tag: string) -> Rect {
	h, pad, icon := timeline_marker_metrics(a, tier)
	w := pad * 2 + icon
	if tag != "" {
		w += dp(a, 3) + text_width(a, tag, .Tiny)
	}
	w = max(w, dp(a, 19))
	return {math.round(x - w / 2), math.round(centre_y - h / 2), w, h}
}

// timeline_marker_input gives a single marker its tooltip `<label> (<clock>)` and its presses
// (timeline_marker_press), which do not reach the track.
@(private = "file")
timeline_marker_input :: proc(a: ^App, m: Timeline_Member, id: Id, rect: Rect, hit: Interaction, hover: ^Id) {
	if hit.hovered {
		hover^ = id
		tooltip_set(a, id, rect, fmt.tprintf("%s (%s)", m.label, timeline_clock_text(m.ms)))
	}
	timeline_marker_press(a, id, hit, m.ms)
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
	if m.tag == "" && m.more == 0 {
		icon_r.x = math.round(m.rect.x + (m.rect.width - icon) / 2)
	}
	glyph_draw(a, event_glyph(m.kind), icon_r, color)
	body := Rect{icon_r.x + icon, m.rect.y, m.rect.x + m.rect.width - icon_r.x - icon, m.rect.height}
	if m.more > 0 {
		// The count sits in a small darker pill at the right end.
		badge_w := timeline_badge_width(a) - dp(a, 2)
		badge_r := Rect{m.rect.x + m.rect.width - pad / 2 - badge_w, m.rect.y + dp(a, 3), badge_w, 0}
		badge_r.height = m.rect.height - dp(a, 6)
		fill(a, badge_r, timeline_mix(pal.surface, color, 0.15), ui.pill_radius(badge_r))
		count := fmt.tprintf("+%d", m.more) if m.more < 99 else "+99"
		text(a, badge_r, count, .Tiny, pal.text, .Center)
		body.width = badge_r.x - body.x
	}
	if m.tag != "" {
		tag_r := Rect{body.x + dp(a, 3), body.y, body.width - dp(a, 3), body.height}
		text(a, tag_r, m.tag, .Tiny, pal.text)
	}
}

@(private = "file")
timeline_marker_height :: proc(a: ^App, tier: events.Tier) -> f32 {
	h, _, _ := timeline_marker_metrics(a, tier)
	return h
}

// timeline_draw_playhead draws the notch playhead, overshooting the track by 2 px; it is hidden while
// previewing a clip (E25).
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
	over := dp(a, 2)
	layer_push(a, rect_inset(clip, 0, -over))
	playhead_draw(a, x, track.y - over, track.y + track.height + over)
	layer_pop(a)
}

// Draws a playhead at `x` from `top` to `bottom`: short tabs at both ends on a soft shadow, and only a faint
// line between, so the markers and blocks it passes stay readable. The Buffer timeline and the Editor's lanes
// share it.
playhead_draw :: proc(a: ^App, x, top, bottom: f32) {
	pal := palette(a)
	fill(a, {math.round(x) - 0.5, top, 1, bottom - top}, rail_alpha(pal.text, PLAYHEAD_LINE_ALPHA))
	tab_w, tab_h := dp(a, PLAYHEAD_TAB_W), dp(a, PLAYHEAD_TAB_H)
	for y in ([2]f32{top, bottom - tab_h}) {
		tab := Rect{math.round(x - tab_w / 2), y, tab_w, tab_h}
		glow(a, tab, {0, 0, 0, 0.4}, tab_h / 2, dp(a, 2))
		fill(a, tab, pal.text, tab_h / 2)
	}
}

// The playhead's tabs, in DIPs, and the opacity of the line between them.
@(private = "file")
PLAYHEAD_TAB_W :: 8
@(private = "file")
PLAYHEAD_TAB_H :: 4
@(private = "file")
PLAYHEAD_LINE_ALPHA :: 0.35

// timeline_draw_handles draws and drives the Start/End clip handles at the clip's bounds (4.7), each once it
// is set: a 12 DIP resize zone each, dragging with a live keyframe scrub, an exact seek on release, at least
// 250 ms apart.
@(private = "file")
timeline_draw_handles :: proc(a: ^App, clip: Rect, track: Rect, modal: bool) {
	tl := &a.timeline
	pal := palette(a)
	layer_push(a, clip)
	defer layer_pop(a)
	half := dp(a, 6)
	whole := a.buf.has_in && a.buf.has_out
	kinds := [2]Timeline_Drag{.In_Handle, .Out_Handle}
	for kind, i in kinds {
		x := timeline_bound_x(a, track, kind == .In_Handle) or_continue
		zone := Rect{x - half, track.y, 2 * half, track.height}
		// Alt over a handle of a whole range moves the range, which the move cursor announces.
		moving := (whole && .Alt in a.ui.modifiers) || (tl.drag == kind && tl.move_range)
		hit := interact(a, id_of("timeline.handle", i), zone, .Resize_All if moving else .Resize_Horizontal)
		if !modal {
			timeline_handle_input(a, track, kind, hit)
		}
		active := hit.hovered || tl.drag == kind
		grip_h := dp(a, 20) * (1.25 if active else 1)
		grip_y := math.round(track.y + (track.height - grip_h) / 2)
		grip := Rect{math.round(x - dp(a, 2)), grip_y, dp(a, 4), grip_h}
		color := timeline_mix(pal.accent, pal.text, 0.3) if active else pal.accent
		accent_bar(a, grip, color, ui.pill_radius(grip))
	}
}

// timeline_handle_input drags one handle. A plain drag moves that bound (kept MIN_CLIP_MS from the other);
// dragged past the other bound it becomes that bound, so Start dragged beyond End turns into End and the old
// End becomes Start. A lone bound just follows the pointer. Alt+drag on a whole range shifts both bounds by
// the pointer's travel, keeping the length and staying inside the buffer. Either way the viewer scrubs along
// with the dragged edge and seeks exactly on release.
@(private = "file")
timeline_handle_input :: proc(a: ^App, track: Rect, kind: Timeline_Drag, hit: Interaction) {
	tl := &a.timeline
	b := &a.buf
	if hit.pressed && tl.drag == .None {
		timeline_menu_close(a)
		tl.drag = kind
		tl.drag_ms = b.in_ms if kind == .In_Handle else b.out_ms
		tl.move_range = .Alt in a.ui.modifiers && b.has_in && b.has_out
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
		if b.has_in && b.has_out {
			start: bool
			b.in_ms, b.out_ms, start = timeline.drag_handle(kind == .In_Handle, target, b.in_ms, b.out_ms)
			tl.drag = .In_Handle if start else .Out_Handle
		} else if kind == .In_Handle {
			b.in_ms = target
		} else {
			b.out_ms = target
		}
	}
	if target == tl.drag_ms {
		return
	}
	tl.drag_ms = target
	viewer_seek_ms(a, target, false)
}

// timeline_scrollbar draws the 6 DIP horizontal scrollbar: a draggable thumb, a press beside it centres the
// window there, and an accent mark shows where the playhead is in the whole buffer.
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
				tl.detached = true
			}
			if .Left not_in a.ui.mouse_down {
				tl.drag = .None
			}
		}
	}
	color := pal.muted if tl.drag == .Thumb || thumb_hit.hovered else pal.faint
	fill(a, thumb, color, ui.pill_radius(thumb))
	if ms, ok := viewer_current_ms(a); ok && !viewer_previewing(a) {
		frac := clamp(timeline.abs_to_pos_snapped(a.track, ms) / total, 0, 1)
		x := math.round(bar.x + f32(frac) * (bar.width - dp(a, 2)))
		accent_bar(a, {x, bar.y, dp(a, 2), bar.height}, pal.accent, dp(a, 1))
	}
}

// timeline_scale_rect grows `r` by `factor` about its centre.
timeline_scale_rect :: proc(r: Rect, factor: f32) -> Rect {
	w, h := r.width * factor, r.height * factor
	return {r.x - (w - r.width) / 2, r.y - (h - r.height) / 2, w, h}
}

// timeline_mix blends two colours, `t` = 0 giving `x`.
timeline_mix :: proc(x, y: [4]f32, t: f32) -> [4]f32 {
	return x + (y - x) * t
}
