package main

// The Buffer view's timeline (spec-buffer-ui §4): the whole buffer laid end to end with a zoomable, pannable
// window onto it, ruler labels of buffer-relative media time, session starts, a tint over the current
// session, the clip selection with its Start/End handles (each shown once set), event markers and the
// playhead. Clicking or dragging on the track seeks, double-clicking starts a clip there and dragging on
// from the double click pulls out its end; right-clicking opens the timeline menu.

import "core:fmt"
import "core:math"
import "core:strings"
import "cosmos:ui"
import "clipmos:events"
import "clipmos:timeline"

// The Buffer timeline's zoom: how many viewport widths the whole buffer spans (spec-buffer-ui 4.1).
TIMELINE_MIN_ZOOM :: 1.0
TIMELINE_MAX_ZOOM :: 20.0

// How many labelled ruler ticks fit one viewport width at most (spec-buffer-ui 4.3).
@(private = "file")
TIMELINE_TICKS_PER_VIEWPORT :: 8

// How long after a handle drag a press on the track is swallowed, so the release does not also seek (E6).
@(private = "file")
TIMELINE_SWALLOW_MS :: 60

Timeline_Drag :: enum {
	None,
	In_Handle,
	Out_Handle,
	Scrub,
	Thumb,
	// The second press of a double click on the track or a marker, held: moving pulls out the clip's end.
	Mark_End,
}

Timeline_View :: struct {
	// The window onto the track; detached while the user moved it by hand (wheel, Ctrl+wheel, scrollbar, a
	// group zoom) until the playhead is back in it, a seek or playback starts (timeline_follow).
	view:          timeline.View,
	// The track's rect in window pixels as of the last timeline_draw (its width maps zoom anchors).
	track:         Rect,
	drag:          Timeline_Drag,
	// The last time a drag seeked to, for the exact seek on release.
	drag_ms:       i64,
	// Where in the scrollbar thumb the pointer grabbed it.
	thumb_grab:    f32,
	swallow_until: i64,
	// An Alt+drag on a handle moves the whole range: the time under the press and the range it started
	// from.
	move_range:    bool,
	move_press_ms: i64,
	move_from:     timeline.Range,
	// For a held double click: where it pressed, whether the pointer has moved since, whether it now drives
	// the clip's start (after pulling the end back past it), and the marker it pressed on (0 for the bare
	// track), whose release then does not seek.
	mark_press_x:  f32,
	mark_moved:    bool,
	mark_start:    bool,
	mark_owner:    Id,
	// The marker under the pointer last frame; it is drawn enlarged and on top.
	hover_marker:    Id,
	// The bare track under the pointer, as of build `hover_build` (0 = never); see timeline_hover.
	hover:           Timeline_Hover,
	hover_build:     u64,
	// The group pills laid out last frame.
	groups:          [dynamic]Timeline_Group,
	// The marker group whose popover the popup layer has open, and the popover row under the pointer (-1 =
	// none), whose tick is lit.
	group_key:       Id,
	group_hover_row: int,
	// The open group's members as timeline_draw laid them out in build `group_build`; their labels are frame
	// scratch, so the popover draws them only in that build.
	group_members:   [dynamic]Timeline_Member,
	group_build:     u64,
	popover_scroll:  Scroll,
	popover_rows:    [dynamic]Timeline_Popover_Row,
}

// Timeline_Hover is where the pointer rests on the bare track: absolute time `ms`, half the time one track
// pixel spans (`slack_ms`), the pointer's window x and the timeline's top.
Timeline_Hover :: struct {
	ms, slack_ms: i64,
	x, top:       f32,
}

timeline_init :: proc(a: ^App) {
	a.timeline = {
		view            = {zoom = TIMELINE_MIN_ZOOM, fit = true},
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

// timeline_scale lays the view over the whole buffer: zoom 1 shows all of it, without a tail.
timeline_scale :: proc(a: ^App) -> timeline.Scale {
	total := a.track.total_secs
	return {
		unit_secs = total,
		min_zoom = TIMELINE_MIN_ZOOM,
		max_zoom = TIMELINE_MAX_ZOOM,
		content_secs = total,
	}
}

// timeline_hover is the bare track under the pointer when the latest build found it there; the hover
// thumbnail follows it.
timeline_hover :: proc(a: ^App) -> (hover: Timeline_Hover, ok: bool) {
	tl := &a.timeline
	return tl.hover, tl.hover_build != 0 && tl.hover_build == a.ui.build
}

// timeline_zoom multiplies the zoom by `factor` about the time `anchor_secs` (timeline.view_zoom).
timeline_zoom :: proc(a: ^App, factor: f64, anchor_secs: f64) {
	timeline.view_zoom(&a.timeline.view, timeline_scale(a), factor, anchor_secs)
}

timeline_fit :: proc(a: ^App) {
	v := &a.timeline.view
	v.zoom, v.start_secs, v.fit = TIMELINE_MIN_ZOOM, 0, true
}

// TIMELINE_SPAN_MARGIN is the share of a fitted span left free on each side.
@(private = "file")
TIMELINE_SPAN_MARGIN :: 0.02

// timeline_fit_span zooms so absolute times start_ms..end_ms fill the viewport, centred with a small margin,
// as far as TIMELINE_MAX_ZOOM allows; the playback follow leaves the window alone until the playhead is in
// it.
timeline_fit_span :: proc(a: ^App, start_ms, end_ms: i64) {
	total := a.track.total_secs
	if len(a.track.items) == 0 || !(total > 0) {return}
	s := timeline_scale(a)
	lo := timeline.abs_to_pos_snapped(a.track, start_ms)
	hi := timeline.abs_to_pos_snapped(a.track, end_ms)
	span := max(hi - lo, 1) * (1 + 2 * TIMELINE_SPAN_MARGIN)
	v := timeline.View {
		zoom     = total / span,
		detached = true,
	}
	timeline.view_clamp(&v, s)
	v.start_secs = (lo + hi) / 2 - timeline.view_span(v, s) / 2
	timeline.view_clamp(&v, s)
	a.timeline.view = v
}

// timeline_fit_session fits the current session, or the whole buffer when there are no sessions.
timeline_fit_session :: proc(a: ^App) {
	if i := sessions_current(a); i >= 0 {
		session := a.sessions[i]
		timeline_fit_span(a, session.start_ms, session.end_ms)
	} else {
		timeline_fit(a)
	}
}

// timeline_follow lets the playback follow page the window to the playhead again after the user moved it.
timeline_follow :: proc(a: ^App) {
	a.timeline.view.detached = false
}

// timeline_clock_text is `HH:MM:SS` local wall-clock text of `ms`, valid for this frame.
timeline_clock_text :: proc(ms: i64) -> string {
	buf: [16]u8
	return strings.clone(timeline.format_clock(ms, buf[:]), context.temp_allocator)
}

// timeline_duration_text is `m:ss` / `h:mm:ss` text of `secs` (`m:ss.t` with `tenths`), valid for this frame.
timeline_duration_text :: proc(secs: f64, tenths := false) -> string {
	buf: [16]u8
	return strings.clone(timeline.format_duration(secs, buf[:], tenths), context.temp_allocator)
}

// timeline_draw draws the timeline viewport `r` (1 px outline, the track and the 6 DIP scrollbar) and handles
// its pointer input, wheel included (E4).
timeline_draw :: proc(a: ^App, r: Rect) {
	tl := &a.timeline
	pal := palette(a)
	radius := ui.RADIUS_CONTROL * a.scale
	fill(a, r, pal.glass_track, radius)
	stroke(a, r, pal.border, radius, 1)
	inner := rect_inset(r, 1, 1)
	bar := cut_bottom(&inner, dp(a, 6))
	track := inner
	tl.track = track
	s := timeline_scale(a)
	timeline.view_clamp(&tl.view, s)
	has_track := len(a.track.items) > 0 && s.unit_secs > 0
	moving := viewer_playing(a) || viewer_frame_key_playing(a)
	following := has_track && moving && !viewer_previewing(a) && tl.drag == .None
	timeline.view_follow(&tl.view, s, viewer_position_secs(a), following)
	modal := modal_open(a)

	// The track itself: click and drag to seek, right-click for the menu. The wheel anywhere on the
	// viewport (track, ruler, markers, scrollbar) pans or zooms (E4: the wheel never also scrolls anything
	// else).
	track_hit := interact(a, id_of("timeline.track"), track)
	if !modal {
		timeline_wheel(a, r, track, &tl.view, s)
		timeline_track_input(a, track, track_hit, has_track)
		// The bare track (not a marker, a group or a handle, which own their hover) shows the hover
		// thumbnail, except while dragging or with a menu or popover open.
		quiet := tl.drag == .None && !popup_any_open(a)
		if has_track && track_hit.hovered && quiet {
			pixel_ms := timeline.view_span(tl.view, s) * 1000 / f64(max(track.width, 1))
			x := a.ui.pointer.x
			tl.hover = {timeline_time_at(a, track, x), i64(pixel_ms / 2), x, r.y}
			tl.hover_build = a.ui.build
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
	mark: Maybe(f64)
	if ms, ok := viewer_current_ms(a); ok && !viewer_previewing(a) {
		mark = timeline.abs_to_pos_snapped(a.track, ms)
	}
	free, held := !modal && tl.drag == .None, tl.drag == .Thumb
	if timeline_scrollbar(a, bar, "timeline.scrollbar", &tl.view, s, free, held, &tl.thumb_grab, mark) {
		tl.drag = .Thumb
	}
	if tl.drag == .Thumb && .Left not_in a.ui.mouse_down {
		tl.drag = .None
	}
}

// The share of the window one wheel notch pans.
@(private = "file")
TIMELINE_WHEEL_PAN :: 0.1

// timeline_wheel runs the wheel turned over `r` on view `v` of a track laid over `track`: it pans a tenth of
// the window per notch (down or right is later), and with Ctrl zooms about the time under the pointer. Either
// way the playback follow then leaves the window where the user put it. Both timelines use it.
timeline_wheel :: proc(a: ^App, r, track: Rect, v: ^timeline.View, s: timeline.Scale) {
	notches_y, notches_x := wheel_take(a, r)
	span := timeline.view_span(v^, s)
	if span <= 0 || (notches_y == 0 && notches_x == 0) {
		return
	}
	if .Control not_in a.ui.modifiers {
		timeline.view_pan(v, s, -f64(notches_y + notches_x) * span * TIMELINE_WHEEL_PAN)
		return
	}
	if notches_y != 0 {
		x := clamp(a.ui.wheel_pos.x, track.x, track.x + track.width) - track.x
		anchor := timeline.view_sec(v^, s, track.width, x)
		timeline.view_zoom(v, s, math.pow(timeline.WHEEL_ZOOM, f64(notches_y)), anchor)
		v.detached = true
	}
}

// timeline_time_at is the absolute time under window x, clamped to the track (spec-buffer-ui 4.5).
@(private = "file")
timeline_time_at :: proc(a: ^App, track: Rect, x: f32) -> i64 {
	sec := timeline.view_sec(a.timeline.view, timeline_scale(a), track.width, x - track.x)
	return timeline.pos_to_abs(a.track, clamp(sec, 0, a.track.total_secs))
}

// timeline_x is the window x of timeline position `sec` on the track as last laid out.
timeline_x :: proc(a: ^App, sec: f64) -> f32 {
	track := a.timeline.track
	return track.x + timeline.view_x(a.timeline.view, timeline_scale(a), track.width, sec)
}

// timeline_sec_at is the timeline position under window x on the track as last laid out, not clamped.
timeline_sec_at :: proc(a: ^App, x: f32) -> f64 {
	track := a.timeline.track
	return timeline.view_sec(a.timeline.view, timeline_scale(a), track.width, x - track.x)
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
	mark_in(a, timeline_time_at(a, tl.track, x))
	start := a.buf.range.in_ms
	viewer_seek_ms(a, start, true)
	tl.drag, tl.drag_ms = .Mark_End, start
	tl.mark_press_x, tl.mark_moved, tl.mark_start, tl.mark_owner = x, false, false, owner
}

// timeline_mark_end_input runs a held double click. Once the pointer moves the clip's end follows it out from
// the start the double click set (replacing any end it already had); pulled back past the start it becomes
// the start, as a dragged handle does (timeline.range_drag). The viewer scrubs along and seeks exactly on
// release.
@(private = "file")
timeline_mark_end_input :: proc(a: ^App, track: Rect) {
	tl := &a.timeline
	if .Left not_in a.ui.mouse_down {
		tl.drag = .None
		if tl.mark_moved {viewer_seek_ms(a, tl.drag_ms, true)}
		return
	}
	x := a.ui.pointer.x
	target := timeline_time_at(a, track, x)
	if !tl.mark_moved {
		if abs(x - tl.mark_press_x) <= dp(a, 4) {return}
		tl.mark_moved = true
	} else if target == tl.drag_ms {
		return
	}
	tl.mark_start = timeline.range_drag(&a.buf.range, tl.mark_start, target)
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
		viewer_seek_event(a, ms)
	}
}

// timeline_draw_ruler draws the major ticks' buffer-relative labels without tick lines and a line where each
// later session starts. Segment joins are not drawn: they are recording splits, not moments the user
// navigates by.
@(private = "file")
timeline_draw_ruler :: proc(a: ^App, track: Rect) {
	pal := palette(a)
	spacing := timeline.Tick_Spacing {
		label_gap = track.width / TIMELINE_TICKS_PER_VIEWPORT,
		min_step  = 1,
	}
	ticks := timeline.ticks(a.timeline.view, timeline_scale(a), track.width, spacing, context.temp_allocator)
	for tick in ticks {
		x := math.round(timeline_x(a, tick.sec))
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
		x := math.round(timeline_x(a, timeline.abs_to_pos_snapped(a.track, block.start_ms)))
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
	i := sessions_current(a)
	if i < 0 {
		return
	}
	session := a.sessions[i]
	lo := math.round(timeline_x(a, timeline.abs_to_pos_snapped(a.track, session.start_ms)))
	hi := math.round(timeline_x(a, timeline.abs_to_pos_snapped(a.track, session.end_ms)))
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
	r := a.buf.range
	set := r.has_in if start else r.has_out
	if !set || len(a.track.items) == 0 {
		return
	}
	ms := r.in_ms if start else r.out_ms
	return timeline_x(a, timeline.abs_to_pos_snapped(a.track, ms)), true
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
@(private = "file")
TIMELINE_GROUP_SPAN :: 3

// A marker pill is at least this wide, in DIPs, and a hovered single one grows by this factor.
@(private = "file")
TIMELINE_MARKER_MIN_W :: 19
@(private = "file")
TIMELINE_MARKER_HOVER_GROWTH :: 1.25

// The marker row's centre, as a share of the track's height from its top: below the ruler labels.
TIMELINE_MARKER_ROW :: 0.56

// timeline_draw_markers draws the events on the visible track that the filter shows, laid out by
// timeline_marker_layout. A single marker enlarges on hover with its tooltip and seeks five seconds before
// the event on click (E21); a group opens its popover on hover and seeks before its first event on click.
@(private = "file")
timeline_draw_markers :: proc(a: ^App, clip: Rect, track: Rect, modal: bool) {
	tl := &a.timeline
	scoped := services_track_events(a, a.buf.hidden_events)
	members := make([dynamic]Timeline_Member, 0, len(scoped), context.temp_allocator)
	ids := make([dynamic]string, 0, len(scoped), context.temp_allocator)
	for e in scoped {
		sec := timeline.abs_to_pos_snapped(a.track, e.timestamp_ms)
		x := timeline_x(a, sec)
		if x < track.x || x > track.x + track.width {
			continue
		}
		append(&members, Timeline_Member{e.timestamp_ms, sec, x, e.kind, e.label})
		append(&ids, e.id)
	}
	xs := make([]f32, len(members), context.temp_allocator)
	kinds := make([]events.Kind, len(members), context.temp_allocator)
	for m, i in members {
		xs[i], kinds[i] = m.x, m.kind
	}
	centre_y := track.y + track.height * TIMELINE_MARKER_ROW
	clusters, markers := timeline_marker_layout(a, xs, kinds, track.x, track.x + track.width, centre_y)

	clear(&tl.groups)
	open := -1
	hover: Id
	hovered_single := -1
	for c, k in clusters {
		group := members[c.first:][:c.count]
		if c.count == 1 {
			if id_of(ids[c.first]) == tl.hover_marker {
				// It takes the pointer before its neighbours, as it draws over them.
				hovered_single = k
				continue
			}
			timeline_single_marker(a, &markers[k], group[0], id_of(ids[c.first]), modal, &hover)
			continue
		}
		marker := &markers[k]
		key := id_of(ids[c.first], c.count)
		append(&tl.groups, Timeline_Group{key, marker.rect, c.count, group[0].ms, group[c.count - 1].ms})
		hit := interact(a, key, marker.rect, .Hand)
		if !modal {
			if hit.hovered && !popup_is_open(a, key) && (!popup_any_open(a) || timeline_group_open(a)) {
				tl.group_key, tl.group_hover_row = key, -1
				tl.popover_scroll = {}
				popup_open(a, key)
			}
			// Like a single marker: five seconds before the group's first event.
			timeline_marker_press(a, key, hit, group[0].ms)
		}
		if timeline_group_open(a) && key == tl.group_key {
			open = k
			tl.group_build = a.ui.build
			clear(&tl.group_members)
			append(&tl.group_members, ..group)
		}
		marker.hovered = hit.hovered || open == k
	}
	if hovered_single >= 0 {
		first := clusters[hovered_single].first
		timeline_single_marker(a, &markers[hovered_single], members[first], id_of(ids[first]), modal, &hover)
	}
	tl.hover_marker = hover
	layer_push(a, clip)
	timeline_marker_ticks(a, xs, kinds, clusters, track.y + track.height, open, tl.group_hover_row)
	timeline_markers_draw(a, markers)
	layer_pop(a)
	if timeline_group_open(a) && open < 0 {
		timeline_group_close(a)
	}
}

// timeline_single_marker runs an ungrouped event marker, enlarged while it was hovered last frame: its
// tooltip `<label> (<clock>)` and its presses (timeline_marker_press), which do not reach the track.
@(private = "file")
timeline_single_marker :: proc(
	a: ^App,
	marker: ^Timeline_Marker,
	m: Timeline_Member,
	id: Id,
	modal: bool,
	hover: ^Id,
) {
	if a.timeline.hover_marker == id {
		timeline_marker_hover(marker)
	}
	hit := interact(a, id, marker.rect, .Hand)
	if modal {
		return
	}
	if hit.hovered {
		hover^ = id
		tooltip_set(a, id, marker.rect, fmt.tprintf("%s (%s)", m.label, timeline_clock_text(m.ms)))
	}
	timeline_marker_press(a, id, hit, m.ms)
}

// timeline_marker_layout lays out markers of `kinds` at window xs (ascending) on a row centred at
// `centre_y`, kept between `lo` and `hi`. Only markers whose pills would overlap are grouped
// (timeline.cluster_markers): a group is one pill showing its strongest member's glyph and tag with a `+N`
// count. Both timelines lay their markers out with it. In the temp allocator.
timeline_marker_layout :: proc(
	a: ^App,
	xs: []f32,
	kinds: []events.Kind,
	lo, hi, centre_y: f32,
) -> (
	clusters: []timeline.Cluster,
	markers: []Timeline_Marker,
) {
	widths := make([]f32, len(xs), context.temp_allocator)
	widest := dp(a, TIMELINE_MARKER_MIN_W)
	for kind, i in kinds {
		widths[i] = timeline_marker_rect(a, xs[i], 0, events.kind_tier(kind), events.kind_tag(kind)).width
		widest = max(widest, widths[i])
	}
	badge_w := timeline_badge_width(a)
	gap := dp(a, 2)
	// A group pill is at most this wide; it bounds the span a group may cover and keeps pills in range.
	pill := widest + badge_w + gap
	span := TIMELINE_GROUP_SPAN * pill
	found := timeline.cluster_markers(xs, widths, gap, badge_w, span, lo + pill / 2, hi - pill / 2,
		context.temp_allocator)
	markers = make([]Timeline_Marker, len(found), context.temp_allocator)
	for c, k in found {
		lead := kinds[c.first]
		for kind in kinds[c.first:][:c.count] {
			if events.kind_tier(kind) > events.kind_tier(lead) {
				lead = kind
			}
		}
		m := Timeline_Marker {
			kind = lead,
			tier = events.kind_tier(lead),
			tag  = events.kind_tag(lead),
			more = c.count - 1,
		}
		m.rect = timeline_marker_rect(a, c.x, centre_y, m.tier, m.tag)
		if c.count > 1 {
			m.rect.width += badge_w
			m.rect.x = math.round(c.x - m.rect.width / 2)
		}
		markers[k] = m
	}
	return found[:], markers
}

// timeline_marker_ticks draws a tick up from `bottom` at each marker's real x: every kill in its event
// colour, so kills merged into a group pill still show where they happened, and every member of cluster
// `open` (-1 for none) in the accent, its member `lit` taller.
timeline_marker_ticks :: proc(
	a: ^App,
	xs: []f32,
	kinds: []events.Kind,
	clusters: []timeline.Cluster,
	bottom: f32,
	open := -1,
	lit := -1,
) {
	pal := palette(a)
	for c, k in clusters {
		opened := k == open
		for kind, i in kinds[c.first:][:c.count] {
			if !opened && !events.kind_is_kill(kind) {
				continue
			}
			bright := opened && i == lit
			tick_h := dp(a, 9) if bright else dp(a, 6)
			color := pal.accent if opened else event_color(a, kind)
			line_v(a, math.round(xs[c.first + i]), bottom - tick_h, bottom, color, dp(a, 2) if bright else dp(a, 1))
		}
	}
}

// timeline_marker_hover marks a marker hovered; a single one grows.
timeline_marker_hover :: proc(m: ^Timeline_Marker) {
	m.hovered = true
	if m.more == 0 {
		m.rect = timeline_scale_rect(m.rect, TIMELINE_MARKER_HOVER_GROWTH)
	}
}

// timeline_markers_draw draws the markers, hovered ones last, over their neighbours.
timeline_markers_draw :: proc(a: ^App, markers: []Timeline_Marker) {
	for m in markers {
		if !m.hovered {timeline_draw_marker(a, m)}
	}
	for m in markers {
		if m.hovered {timeline_draw_marker(a, m)}
	}
}

timeline_group_close :: proc(a: ^App) {
	tl := &a.timeline
	if timeline_group_open(a) {popup_close(a)}
	tl.group_key, tl.group_hover_row = 0, -1
	clear(&tl.popover_rows)
}

timeline_group_open :: proc(a: ^App) -> bool {
	return a.timeline.group_key != 0 && popup_is_open(a, a.timeline.group_key)
}

// timeline_popover_draw draws the open group's popover above the track, over every view: its events oldest
// first (at most eight rows, then it scrolls), each with its glyph, label and clock. Hovering a row lights
// its tick; clicking it seeks five seconds before the event and closes. The popover stays while the pointer
// is over the pill, the popover or the strip between them; a press elsewhere or Escape closes it.
timeline_popover_draw :: proc(a: ^App) {
	tl := &a.timeline
	clear(&tl.popover_rows)
	if !timeline_group_open(a) {
		return
	}
	if tl.group_build != a.ui.build {
		timeline_group_close(a)
		return
	}
	pill: Rect
	for g in tl.groups {
		if g.key == tl.group_key {pill = g.pill}
	}
	pal := palette(a)
	pad, row_h := dp(a, 5), dp(a, 24)
	rows := len(tl.group_members)
	width := dp(a, 250)
	height := pad * 2 + f32(min(rows, 8)) * row_h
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
	shown, ok := popup_begin_over(a, tl.group_key, panel)
	if !ok {
		timeline_group_close(a)
		return
	}
	defer popup_end(a)
	body := rect_inset(shown, pad, pad)
	scroll_id := id_of("timeline.popover.scroll")
	origin := scroll_begin(a, &tl.popover_scroll, body)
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
@(private = "file")
timeline_badge_width :: proc(a: ^App) -> f32 {
	return math.round(text_width(a, "+99", .Tiny) + dp(a, 8))
}

// timeline_marker_rect is a marker pill centred on x: icon plus the short tag, or icon only for "".
@(private = "file")
timeline_marker_rect :: proc(a: ^App, x, centre_y: f32, tier: events.Tier, tag: string) -> Rect {
	h, pad, icon := timeline_marker_metrics(a, tier)
	w := pad * 2 + icon
	if tag != "" {
		w += dp(a, 3) + text_width(a, tag, .Tiny)
	}
	w = max(w, dp(a, TIMELINE_MARKER_MIN_W))
	return {math.round(x - w / 2), math.round(centre_y - h / 2), w, h}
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
	fill(a, m.rect, color_mix(pal.surface_raised, color, 0.28), radius)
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
		fill(a, badge_r, color_mix(pal.surface, color, 0.15), ui.pill_radius(badge_r))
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
	x := math.round(timeline_x(a, viewer_position_secs(a)))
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
	fill(a, {math.round(x) - 0.5, top, 1, bottom - top}, color_alpha(pal.text, PLAYHEAD_LINE_ALPHA))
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
// is set: a 12 DIP resize zone each, dragging with a live keyframe scrub and an exact seek on release.
@(private = "file")
timeline_draw_handles :: proc(a: ^App, clip: Rect, track: Rect, modal: bool) {
	tl := &a.timeline
	pal := palette(a)
	layer_push(a, clip)
	defer layer_pop(a)
	half := dp(a, 6)
	whole := range_valid(a)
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
		color := color_mix(pal.accent, pal.text, 0.3) if active else pal.accent
		accent_bar(a, grip, color, ui.pill_radius(grip))
	}
}

// timeline_handle_input drags one handle through timeline.range_drag: the bound follows the pointer, kept
// MIN_CLIP_MS from the other, and dragged past the other it becomes that bound. Alt+drag on a whole range
// shifts both bounds by the pointer's travel (timeline.range_move). Either way the viewer scrubs along with
// the dragged edge and seeks exactly on release.
@(private = "file")
timeline_handle_input :: proc(a: ^App, track: Rect, kind: Timeline_Drag, hit: Interaction) {
	tl := &a.timeline
	if hit.pressed && tl.drag == .None {
		r := a.buf.range
		tl.drag = kind
		tl.drag_ms = r.in_ms if kind == .In_Handle else r.out_ms
		tl.move_range = .Alt in a.ui.modifiers && timeline.range_valid(r)
		tl.move_press_ms = timeline_time_at(a, track, hit.pos.x)
		tl.move_from = r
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
		first, last, _ := timeline.track_span(a.track)
		timeline.range_move(&a.buf.range, tl.move_from, target - tl.move_press_ms, first, last)
		target = a.buf.range.in_ms if kind == .In_Handle else a.buf.range.out_ms
	} else if target != tl.drag_ms {
		start := timeline.range_drag(&a.buf.range, kind == .In_Handle, target)
		tl.drag = .In_Handle if start else .Out_Handle
	}
	if target == tl.drag_ms {
		return
	}
	tl.drag_ms = target
	viewer_seek_ms(a, target, false)
}

// timeline_scrollbar draws the horizontal scrollbar `bar` of view `v` over scale `s`, named `name`: a thumb
// as wide as the window's share of the extent, which a press grabs (when `free`) and the pointer then drags
// (while `held`), a press beside it centring the thumb there; and an accent mark at timeline position
// `mark`. Returns true when a press grabbed the thumb, `grab` then holding where; the caller holds the drag
// until the button is up. Both timelines use it.
timeline_scrollbar :: proc(
	a: ^App,
	bar: Rect,
	name: string,
	v: ^timeline.View,
	s: timeline.Scale,
	free, held: bool,
	grab: ^f32,
	mark: Maybe(f64),
) -> (
	grabbed: bool,
) {
	pal := palette(a)
	min_size := dp(a, 16)
	offset, size, ok := timeline.view_thumb(v^, s, bar.width, min_size)
	if !ok {
		return false
	}
	thumb := Rect{bar.x + offset, bar.y + dp(a, 1), size, bar.height - dp(a, 2)}
	bar_hit := interact(a, id_of(name), bar)
	thumb_hit := interact(a, id_of(name, 1), thumb)
	if free && thumb_hit.pressed {
		grab^, grabbed = thumb_hit.pos.x - thumb.x, true
	} else if free && bar_hit.pressed {
		grab^, grabbed = size / 2, true
	}
	if held || grabbed {
		timeline.view_scroll_to(v, s, bar.width, size, a.ui.pointer.x - grab^ - bar.x)
		offset, _, _ = timeline.view_thumb(v^, s, bar.width, min_size)
		thumb.x = bar.x + offset
	}
	color := pal.muted if held || grabbed || thumb_hit.hovered else pal.faint
	fill(a, thumb, color, ui.pill_radius(thumb))
	if sec, has := mark.?; has {
		frac := clamp(sec / timeline.view_extent(v^, s), 0, 1)
		x := math.round(bar.x + f32(frac) * (bar.width - dp(a, 2)))
		accent_bar(a, {x, bar.y, dp(a, 2), bar.height}, pal.accent, dp(a, 1))
	}
	return
}

@(private = "file")
timeline_scale_rect :: proc(r: Rect, factor: f32) -> Rect {
	w, h := r.width * factor, r.height * factor
	return {r.x - (w - r.width) / 2, r.y - (h - r.height) / 2, w, h}
}
