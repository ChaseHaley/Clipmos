package main

import "core:fmt"
import "core:log"
import "core:math"
import "core:strings"
import "cosmos:host"
import "cosmos:render"
import "clipmos:montage"
import "clipmos:mpv"

// An audio track's player is re-seeked when it drifts further than this from where the output time maps to in
// its clip's file.
EDITOR_AUDIO_DRIFT :: 0.15
// An audio track's player is not re-seeked again sooner than this, so a slow seek does not pile up more
// seeks.
EDITOR_AUDIO_SEEK_GAP_MS :: 250
// An audio track's next clip is loaded and waits paused at its start once it begins within this many seconds
// of output time, so it starts on time at its boundary.
EDITOR_AUDIO_LEAD_SECS :: 1.5
// An audio track's player gets a new volume only when it moves further than this, so a fade does not send
// one every frame.
EDITOR_AUDIO_VOLUME_STEP :: 0.5
// The loudest volume the preview's players play at, mpv's volume-max: the larger of the Clip Audio
// volume times a part's gain and an audio track's volume times its clip's gain, all at their maxima.
EDITOR_VOLUME_MAX :: max(montage.CLIP_VOLUME_MAX * montage.PART_VOLUME_MAX,
	montage.TRACK_VOLUME_MAX * montage.AUDIO_VOLUME_MAX) * 100
// Playing from within this many seconds of the end starts again from the beginning (spec-montage 4.3).
EDITOR_RESTART_SECS :: 0.15
// How many video players the preview keeps: the one playing and the next parts, each loaded, at its start
// and paused ahead of its boundary. Two would do for parts longer than a load; the third covers very short
// parts, whose successor must be prerolled while the part before them still plays.
EDITOR_SLOTS :: 3
// A player counts as at a position when it is this close to it, in seconds of its edit list.
EDITOR_AT_TOLERANCE :: 0.03
// The playing part hands over to the next one once it is within this many frames of its end, with half a
// frame to spare for timestamps. Playing them out instead would wait on mpv's end-of-file handling, which
// holds the picture for a moment.
EDITOR_HANDOVER_FRAMES :: 2

// No parts and no URL when the part's footage was pruned; in the temp allocator.
Editor_Source :: struct {
	url:   string,
	parts: []Buffer_Part,
}

// One video player of the preview and the part it holds. Every part plays in a player of its own, from an
// edit list of just that part, so the next part can be loaded and decoded up to its first frame while the
// current one plays: the cut is then a swap of players, never a seek that decodes from the previous keyframe
// (OBS writes one only every few seconds, which stalled a single player at every part boundary).
Editor_Slot :: struct {
	player: mpv.Player,
	ok:     bool,
	// The montage part it holds, when held; url and parts (owned) are that part's edit list.
	held:   bool,
	part:   int,
	url:    string,
	parts:  [dynamic]Buffer_Part,
	// Where in the edit list the player was last sent, by its load or its last seek; it is there once mpv
	// is no longer busy.
	at:     f64,
	// The player is to start playing as soon as its load or seek is done.
	resume: bool,
	// The player has rendered once, so its renderer is set up.
	warm:   bool,
}

// Output time is the Editor playhead (Editor.out_secs).
Editor_Player :: struct {
	slots:                  [EDITOR_SLOTS]Editor_Slot,
	// The slot showing the part under the playhead, when there is one.
	active:                 int,
	has_active:             bool,
	video_ok, video_failed: bool,
	// The texture the active player renders into, and the preview box size drawn last.
	target:                 Video_Target,
	slot_size:              [2]int,
	// A scratch texture each player renders into once while it waits, off screen: a player's first render
	// sets up its renderer, which takes a few hundred milliseconds and must not happen at a cut.
	warm:                   Video_Target,
	// The montage revision the slots were matched against last poll, to notice edits.
	seen_revision:          u64,
	// Whether the user wants playback running; it survives loads, seeks and cuts.
	want_play:              bool,
	// A playhead drag is under way: playback position updates are ignored meanwhile.
	scrubbing:              bool,
	// A frame step is under way: the playhead follows the active player until it settles.
	stepping:               bool,
	// The audio tracks' players, keyed by track id; each is allocated on its own, as a player stays at one
	// address.
	audio:                  [dynamic]^Editor_Audio,
}

// An entry whose player could not be made stays, without a player, so the failure is logged once.
Editor_Audio :: struct {
	track_id: u64,
	player:   mpv.Player,
	ok:       bool,
	// The loaded file (owned), when it was last re-seeked and the volume last sent.
	url:      string,
	seek_ms:  i64,
	volume:   f64,
}

editor_player_destroy :: proc(a: ^App) {
	ep := &a.editor.player
	for &s in ep.slots {editor_slot_free(&s)}
	for au in ep.audio {editor_audio_free(au)}
	delete(ep.audio)
	video_target_release(a, &ep.target)
	video_target_release(a, &ep.warm)
	ep^ = {}
}

// Drops the video players and their texture, which belong to the lost device; the next poll makes them again
// on the new device and reloads the montage at the current playhead. The audio tracks' players have no device
// and stay.
editor_device_lost :: proc(a: ^App) {
	ep := &a.editor.player
	for &s in ep.slots {editor_slot_free(&s)}
	ep.has_active, ep.video_ok, ep.video_failed = false, false, false
	video_target_lost(&ep.target)
	video_target_lost(&ep.warm)
}

@(private = "file")
editor_slot_free :: proc(s: ^Editor_Slot) {
	if s.ok {mpv.player_destroy(&s.player)}
	delete(s.url)
	buffer_parts_free(&s.parts)
	delete(s.parts)
	s^ = {}
}

editor_wants_frames :: proc(a: ^App) -> bool {
	ep := &a.editor.player
	busy := ep.want_play || ep.scrubbing || ep.stepping
	for &s in ep.slots {
		if s.ok && mpv.player_busy(&s.player) {busy = true}
	}
	return a.mode == .Editor && busy
}

editor_playing :: proc(a: ^App) -> bool {
	return a.editor.player.want_play
}

editor_set_scrubbing :: proc(a: ^App, scrubbing: bool) {
	a.editor.player.scrubbing = scrubbing
}

editor_poll :: proc(a: ^App) {
	ep := &a.editor.player
	for &s in ep.slots {
		if s.ok {mpv.player_poll(&s.player)}
	}
	for au in ep.audio {
		if au.ok {mpv.player_poll(&au.player)}
	}
	if a.mode != .Editor {return}
	if len(a.montage.parts) == 0 {
		if ep.want_play {editor_set_playing(a, false)}
		a.editor.out_secs = 0
		editor_audio_sync(a)
		return
	}
	editor_player_ensure(a)
	if ep.video_ok {
		sources := editor_part_sources(a)
		editor_player_sync_source(a, sources)
		for &s in ep.slots {
			if s.ok && s.held {editor_slot_track(&s)}
		}
		editor_player_track(a, sources)
		editor_preroll(a, sources)
		editor_player_apply(a)
	}
	editor_audio_sync(a)
}

// Between frames, on the immediate context. Until a newly loaded part has its first frame it renders nothing,
// so the last frame stays up.
editor_render :: proc(a: ^App) {
	ep := &a.editor.player
	if a.mode != .Editor || !ep.video_ok || !ep.has_active || a.device == nil {return}
	if ep.slot_size.x < 1 || ep.slot_size.y < 1 {return}
	if !video_target_ensure(a, &ep.target, ep.slot_size, "Editor preview") {return}
	s := &ep.slots[ep.active]
	if !s.player.state.loaded || !s.player.state.first_frame {return}
	if mpv.player_render(&s.player, ep.target.texture, ep.slot_size.x, ep.slot_size.y) {
		ep.target.has_frame = true
	}
	editor_warm(a)
}

@(private = "file")
editor_warm :: proc(a: ^App) {
	ep := &a.editor.player
	for &s, i in ep.slots {
		if s.warm || i == ep.active || !editor_slot_ready(&s) {continue}
		if !video_target_ensure(a, &ep.warm, ep.slot_size, "Editor warm-up") {return}
		_ = mpv.player_render(&s.player, ep.warm.texture, ep.slot_size.x, ep.slot_size.y)
		s.warm = true
		return
	}
}

editor_toggle_play :: proc(a: ^App) {
	ep := &a.editor.player
	if ep.want_play {
		editor_set_playing(a, false)
		return
	}
	if len(a.montage.parts) == 0 {return}
	segments := services_segments(a)
	pruned := 0
	for part in a.montage.parts {
		if !montage.part_covered(part, segments) {pruned += 1}
	}
	if pruned == len(a.montage.parts) {
		notify(a, .Error, "The footage of every part was pruned from the buffer")
		return
	}
	if pruned > 0 {
		notify(a, .Info, fmt.tprintf("Skipping %d part(s) whose footage was pruned", pruned))
	}
	start := a.editor.out_secs
	if start >= montage.total_out_secs(a.montage) - EDITOR_RESTART_SECS {start = 0}
	ep.want_play = true
	editor_seek(a, start, true)
}

editor_set_playing :: proc(a: ^App, playing: bool) {
	ep := &a.editor.player
	if playing {
		if !ep.want_play {editor_toggle_play(a)}
		return
	}
	ep.want_play = false
	for &s in ep.slots {
		if !s.ok {continue}
		mpv.player_set_pause(&s.player, true)
		s.resume = false
	}
	for au in ep.audio {
		if au.ok {mpv.player_set_pause(&au.player, true)}
	}
}

// A time inside a pruned part only moves the playhead while paused; during playback it jumps to the next part
// that still has footage, or stops at the end.
editor_seek :: proc(a: ^App, out_secs: f64, exact: bool) {
	e := &a.editor
	ep := &e.player
	total := montage.total_out_secs(a.montage)
	e.out_secs = clamp(out_secs, 0, total)
	if !ep.video_ok {return}
	sources := editor_part_sources(a)
	index, source_ms := montage.locate_out(a.montage, e.out_secs)
	if index < 0 {return}
	if sources[index].url == "" {
		if !ep.want_play {return}
		next := editor_next_covered(sources, index)
		if next < 0 {
			editor_set_playing(a, false)
			e.out_secs = total
			return
		}
		e.out_secs = editor_part_start_out(a, sources, next)
		editor_activate(a, sources, next, 0, exact, true)
		return
	}
	local, _ := buffer_parts_secs(sources[index].parts, source_ms)
	editor_activate(a, sources, index, local, exact, ep.want_play)
}

// A source frame of this part, not output time: callers working on the montage divide by its speed.
// Never borrow another part's rate; unloaded footage uses mpv's normal unknown-rate fallback.
editor_part_frame_secs :: proc(a: ^App, part: int) -> f64 {
	for &s in a.editor.player.slots {
		if s.ok && s.held && s.part == part && s.player.state.loaded {
			return mpv.player_frame_secs(&s.player)
		}
	}
	unloaded: mpv.Player
	return mpv.player_frame_secs(&unloaded)
}

// Stepping past either end of a part shows the neighbouring part's first or last frame.
editor_step_frame :: proc(a: ^App, forward: bool) {
	e := &a.editor
	ep := &e.player
	if !ep.video_ok || !ep.has_active {return}
	editor_set_playing(a, false)
	ep.scrubbing = false
	ep.stepping = true
	s := &ep.slots[ep.active]
	// A step asked for while a load or a seek is on its way waits for it in mpv, from where that lands.
	if mpv.player_busy(&s.player) {
		mpv.player_step(&s.player, forward)
		return
	}
	sources := editor_part_sources(a)
	frame := mpv.player_frame_secs(&s.player)
	if forward && (s.player.state.eof || buffer_parts_total(s.parts[:]) - s.player.state.time_pos < frame) {
		next := editor_next_covered(sources, s.part)
		if next < 0 {return}
		e.out_secs = editor_part_start_out(a, sources, next)
		editor_activate(a, sources, next, 0, true, false)
		return
	}
	if !forward && s.player.state.time_pos < frame / 2 {
		previous := editor_previous_covered(sources, s.part)
		if previous < 0 {return}
		parts := sources[previous].parts
		at := max(buffer_parts_total(parts) - editor_part_frame_secs(a, previous), 0)
		e.out_secs = editor_part_out(a, previous, parts, at)
		editor_activate(a, sources, previous, at, true, false)
		return
	}
	mpv.player_step(&s.player, forward)
}

editor_video_image :: proc(a: ^App) -> (key: u64, size: [2]int, ok: bool) {
	ep := &a.editor.player
	if !ep.video_ok || !ep.target.has_frame {return}
	index, _ := montage.locate_out(a.montage, a.editor.out_secs)
	if index < 0 || !montage.part_covered(a.montage.parts[index], services_segments(a)) {return}
	return ep.target.key, ep.target.size, true
}

editor_preview_draw :: proc(a: ^App, slot: Rect) {
	e := &a.editor
	ep := &e.player
	pal := palette(a)
	box := video_box(slot)
	ep.slot_size = {int(box.width), int(box.height)}
	radius := dp(a, ISLAND_RADIUS)
	glow(a, box, pal.scrim, radius, dp(a, 16))
	fill(a, box, pal.video_bg, radius)
	// A click on the picture plays or pauses, as on a video site.
	if interact(a, id_of("editor.preview"), box, .Hand).clicked {editor_toggle_play(a)}
	if key, _, shown := editor_video_image(a); shown {
		layer_push(a, box)
		_ = render.push_layer(&a.list, box, radius)
		_ = render.push_image(&a.list, {rect = box, uv = {0, 0, 1, 1}, key = key})
		layer_pop(a)
	}
	stroke(a, box, pal.border, radius, 1)
	layer_push(a, box)
	defer layer_pop(a)
	index, _ := montage.locate_out(a.montage, e.out_secs)
	if ep.video_failed {
		text(a, box, "Preview unavailable", .Body, pal.muted, .Center)
	} else if index >= 0 && !montage.part_covered(a.montage.parts[index], services_segments(a)) {
		text(a, box, FOOTAGE_PRUNED, .Strong, pal.warning, .Center)
	}
}

@(private = "file")
editor_player_options :: proc(a: ^App, kind: mpv.Player_Kind) -> mpv.Player_Options {
	options := playback_options(a, kind)
	options.volume_max = EDITOR_VOLUME_MAX
	return options
}

// Without the first player there is no preview; a ring short of players still plays, prerolling fewer parts.
@(private = "file")
editor_player_ensure :: proc(a: ^App) {
	ep := &a.editor.player
	if ep.video_ok || ep.video_failed || a.device == nil {return}
	ep.target.key, ep.warm.key = EDITOR_VIDEO_KEY, EDITOR_WARM_KEY
	native, _ := render.device_native_handles(a.device)
	options := editor_player_options(a, .Render)
	for &s, i in ep.slots {
		if err := mpv.player_create(&s.player, native, host.waker_platform(&a.desktop), options); err != .None {
			log.errorf("making Editor preview player %d failed: %v", i + 1, err)
			if i == 0 {
				ep.video_failed = true
				return
			}
			continue
		}
		s.ok = true
		mpv.player_set_pause(&s.player, true)
	}
	ep.video_ok = true
}

// Indexed like Montage.parts, in the temp allocator.
@(private = "file")
editor_part_sources :: proc(a: ^App) -> []Editor_Source {
	m := a.montage
	segments := services_segments(a)
	parts := make([][dynamic]Buffer_Part, len(m.parts), context.temp_allocator)
	for &list in parts {list = make([dynamic]Buffer_Part, context.temp_allocator)}
	for piece in montage.part_spans(m, segments, context.temp_allocator) {
		span := piece.span
		// The piece's start comes from its segment's start time, so gaps between segments inside a part keep
		// the output mapping exact.
		part := Buffer_Part {
			path      = span.segment.path,
			start_ms  = span.segment.start_ms + i64(math.round(span.in_secs * 1000)),
			file_secs = span.in_secs,
			length    = span.length_secs,
		}
		append(&parts[piece.part], part)
	}
	sources := make([]Editor_Source, len(m.parts), context.temp_allocator)
	for &source, i in sources {
		source.parts = parts[i][:]
		if len(source.parts) > 0 {source.url = buffer_edl_url(source.parts)}
	}
	return sources
}

// The active part is reloaded at once after an edit, but when only its footage grew (the recording goes on)
// during playback, not before it reaches the end of what it loaded, so playback does not stutter. After a
// montage edit, an undo or a redo included, the part under the playhead is shown again.
@(private = "file")
editor_player_sync_source :: proc(a: ^App, sources: []Editor_Source) {
	ep := &a.editor.player
	parts_changed := a.montage.revision != ep.seen_revision
	ep.seen_revision = a.montage.revision
	for &s, i in ep.slots {
		if !s.ok || !s.held {continue}
		if s.part < len(sources) && sources[s.part].url == s.url {continue}
		active := ep.has_active && ep.active == i
		grown := s.part < len(sources) && sources[s.part].url != ""
		if active && grown && !parts_changed && ep.want_play && !s.player.state.eof {continue}
		s.held, s.resume = false, false
		mpv.player_set_pause(&s.player, true)
		if active {ep.has_active = false}
	}
	if parts_changed || !ep.has_active {editor_show_playhead(a, sources)}
}

@(private = "file")
editor_show_playhead :: proc(a: ^App, sources: []Editor_Source) {
	index, _ := montage.locate_out(a.montage, a.editor.out_secs)
	if index < 0 {return}
	if sources[index].url == "" && !a.editor.player.want_play {return}
	editor_seek(a, a.editor.out_secs, true)
}

@(private = "file")
editor_slot_track :: proc(s: ^Editor_Slot) {
	if s.resume && s.player.state.loaded && !mpv.player_busy(&s.player) {
		mpv.player_set_pause(&s.player, false)
		s.resume = false
	}
}

@(private = "file")
editor_player_track :: proc(a: ^App, sources: []Editor_Source) {
	e := &a.editor
	ep := &e.player
	if !ep.has_active {return}
	s := &ep.slots[ep.active]
	st := &s.player.state
	ready := editor_slot_ready(s)
	if ep.stepping && !ep.want_play {
		if !mpv.player_settling(&s.player) {
			ep.stepping = false
		} else if ready {
			e.out_secs = editor_slot_out(a, s, st.time_pos)
		}
		return
	}
	if !ep.want_play || ep.scrubbing || !ready || s.resume || s.part >= len(a.montage.parts) {return}
	e.out_secs = editor_slot_out(a, s, st.time_pos)
	handover := (EDITOR_HANDOVER_FRAMES + 0.5) * mpv.player_frame_secs(&s.player)
	if !st.eof && buffer_parts_total(s.parts[:]) - st.time_pos > handover {return}
	next := editor_next_covered(sources, s.part)
	if next < 0 {
		editor_set_playing(a, false)
		e.out_secs = montage.total_out_secs(a.montage)
		return
	}
	e.out_secs = editor_part_start_out(a, sources, next)
	editor_activate(a, sources, next, 0, true, true)
}

@(private = "file")
editor_preroll :: proc(a: ^App, sources: []Editor_Source) {
	ep := &a.editor.player
	if !ep.has_active {return}
	window: [EDITOR_SLOTS]int
	window[0] = ep.slots[ep.active].part
	count := 1
	for count < EDITOR_SLOTS {
		next := editor_next_covered(sources, window[count - 1])
		if next < 0 {break}
		window[count] = next
		count += 1
	}
	for k in 1 ..< count {
		part := window[k]
		held := false
		for &s, i in ep.slots {
			if !s.ok || !s.held || s.part != part || i == ep.active {continue}
			held = true
			if abs(editor_slot_at(&s)) > EDITOR_AT_TOLERANCE {editor_slot_seek(&s, 0, true)}
			break
		}
		if held {continue}
		victim := editor_slot_victim(a, window[:count])
		if victim < 0 {return}
		editor_slot_load(&ep.slots[victim], part, sources[part], 0)
	}
}

@(private = "file")
editor_activate :: proc(a: ^App, sources: []Editor_Source, part: int, local: f64, exact, play: bool) {
	ep := &a.editor.player
	if part < 0 || part >= len(sources) || sources[part].url == "" {return}
	index := -1
	for &s, i in ep.slots {
		if s.ok && s.held && s.part == part && s.url == sources[part].url {
			index = i
			break
		}
	}
	if index < 0 {
		index = editor_slot_victim(a, []int{part})
		if index < 0 {return}
		editor_slot_load(&ep.slots[index], part, sources[part], local)
	} else if s := &ep.slots[index]; abs(editor_slot_at(s) - local) > EDITOR_AT_TOLERANCE {
		editor_slot_seek(s, local, exact)
	}
	if ep.has_active && ep.active != index {
		old := &ep.slots[ep.active]
		mpv.player_set_pause(&old.player, true)
		old.resume = false
		mpv.player_retarget(&ep.slots[index].player)
	}
	ep.active, ep.has_active = index, true
	s := &ep.slots[index]
	if play && editor_slot_ready(s) {
		mpv.player_set_pause(&s.player, false)
		s.resume = false
	} else {
		mpv.player_set_pause(&s.player, true)
		s.resume = play
	}
}

// A player to take a part: a free one, else one holding a part outside `keep`; never the active one while
// another exists. -1 when every player holds a part in `keep`.
@(private = "file")
editor_slot_victim :: proc(a: ^App, keep: []int) -> int {
	ep := &a.editor.player
	fallback := -1
	for &s, i in ep.slots {
		if !s.ok {continue}
		if ep.has_active && ep.active == i {
			if len(keep) == 1 && s.held && s.part != keep[0] {fallback = i}
			continue
		}
		if !s.held {return i}
		kept := false
		for part in keep {
			if s.part == part {kept = true}
		}
		if !kept {return i}
	}
	return fallback
}

@(private = "file")
editor_slot_load :: proc(s: ^Editor_Slot, part: int, source: Editor_Source, at: f64) {
	delete(s.url)
	s.url = strings.clone(source.url)
	buffer_parts_take(&s.parts, source.parts)
	s.held, s.part, s.at, s.resume = true, part, at, false
	// Loading happens paused, so the part shows its frame at once and plays only when it takes over.
	mpv.player_set_pause(&s.player, true)
	mpv.player_load(&s.player, s.url, at)
}

@(private = "file")
editor_slot_seek :: proc(s: ^Editor_Slot, at: f64, exact: bool) {
	mpv.player_seek(&s.player, at, exact)
	s.at = at
}

@(private = "file")
editor_slot_at :: proc(s: ^Editor_Slot) -> f64 {
	if mpv.player_busy(&s.player) {return s.at}
	return s.player.state.time_pos
}

@(private = "file")
editor_slot_ready :: proc(s: ^Editor_Slot) -> bool {
	return s.ok && s.held && s.player.state.loaded && !mpv.player_busy(&s.player)
}

@(private = "file")
editor_slot_out :: proc(a: ^App, s: ^Editor_Slot, t: f64) -> f64 {
	if s.part >= len(a.montage.parts) {return a.editor.out_secs}
	return editor_part_out(a, s.part, s.parts[:], t)
}

@(private = "file")
editor_part_out :: proc(a: ^App, part: int, parts: []Buffer_Part, t: f64) -> f64 {
	start := montage.out_of_part(a.montage, part)
	if len(parts) == 0 {return start}
	return start + montage.part_offset_at(a.montage.parts[part], f64(buffer_parts_ms(parts, t)))
}

@(private = "file")
editor_part_start_out :: proc(a: ^App, sources: []Editor_Source, part: int) -> f64 {
	return editor_part_out(a, part, sources[part].parts, 0)
}

@(private = "file")
editor_next_covered :: proc(sources: []Editor_Source, part: int) -> int {
	for i in part + 1 ..< len(sources) {
		if sources[i].url != "" {return i}
	}
	return -1
}

@(private = "file")
editor_previous_covered :: proc(sources: []Editor_Source, part: int) -> int {
	for i := part - 1; i >= 0; i -= 1 {
		if sources[i].url != "" {return i}
	}
	return -1
}

// Every held player gets its part's settings, so a prerolled part already plays at them when it takes over.
// The players send only what changed.
@(private = "file")
editor_player_apply :: proc(a: ^App) {
	ep := &a.editor.player
	for &s in ep.slots {
		if !s.ok || !s.held || s.part >= len(a.montage.parts) {continue}
		part := a.montage.parts[s.part]
		mpv.player_set_speed(&s.player, part.speed)
		mpv.player_set_volume(&s.player, montage.part_gain(a.montage, part) * 100 * editor_master_gain(a))
		mpv.player_set_mute(&s.player, part.muted || a.montage.clip_muted)
	}
}

@(private = "file")
editor_master_gain :: proc(a: ^App) -> f64 {
	return volume_gain(volume_of(a, .Editor_Master))
}

@(private = "file")
editor_video_running :: proc(a: ^App) -> bool {
	ep := &a.editor.player
	if !ep.want_play || ep.scrubbing || !ep.has_active {return false}
	s := &ep.slots[ep.active]
	return editor_slot_ready(s) && !s.resume
}

// Leaving the Editor pauses the audio players through editor_set_playing, as this runs only in the Editor.
@(private = "file")
editor_audio_sync :: proc(a: ^App) {
	ep := &a.editor.player
	for i := len(ep.audio) - 1; i >= 0; i -= 1 {
		if _, found := montage.find_track(a.montage, ep.audio[i].track_id); found {continue}
		editor_audio_free(ep.audio[i])
		ordered_remove(&ep.audio, i)
	}
	running := editor_video_running(a)
	for track in a.montage.tracks {
		au := editor_audio_find(ep, track.id)
		path, file_secs, volume, play, held := editor_audio_hold(a, track)
		if !held {
			if au != nil && au.ok {mpv.player_set_pause(&au.player, true)}
			continue
		}
		if au == nil {au = editor_audio_make(a, track.id)}
		if !au.ok {continue}
		p := &au.player
		if au.url != path {
			delete(au.url)
			au.url = strings.clone(path)
			mpv.player_load(p, au.url, file_secs)
			au.seek_ms = 0
			mpv.player_set_volume(p, volume)
			au.volume = volume
		} else if abs(au.volume - volume) > EDITOR_AUDIO_VOLUME_STEP {
			mpv.player_set_volume(p, volume)
			au.volume = volume
		}
		mpv.player_set_pause(p, !(play && running))
		if !p.state.loaded || mpv.player_busy(p) {continue}
		drifted := abs(p.state.time_pos - file_secs) > EDITOR_AUDIO_DRIFT
		if drifted && a.now_ms - au.seek_ms >= EDITOR_AUDIO_SEEK_GAP_MS {
			mpv.player_seek(p, file_secs, true)
			au.seek_ms = a.now_ms
		}
	}
}

@(private = "file")
editor_audio_hold :: proc(
	a: ^App,
	track: montage.Audio_Track,
) -> (
	path: string,
	file_secs, volume: f64,
	play, held: bool,
) {
	out := a.editor.out_secs
	total := montage.total_out_secs(a.montage)
	if track.muted || out >= total {return}
	clip: montage.Audio_Clip
	if i, at := montage.audio_clip_at(track, out); at {
		clip, play = track.clips[i], true
		file_secs = clip.in_secs + (out - clip.at_secs)
	} else if j, after := montage.audio_clip_after(track, out); after {
		clip = track.clips[j]
		if clip.at_secs - out > EDITOR_AUDIO_LEAD_SECS || clip.at_secs >= total {return}
		file_secs = clip.in_secs
	} else {
		return
	}
	fade := montage.audio_fade_gain(clip, out if play else clip.at_secs)
	volume = montage.audio_clip_gain(track, clip) * fade * 100 * editor_master_gain(a)
	return library_audio_path(a, clip.source.serve_name), file_secs, volume, play, true
}

@(private = "file")
editor_audio_find :: proc(ep: ^Editor_Player, track_id: u64) -> ^Editor_Audio {
	for au in ep.audio {
		if au.track_id == track_id {return au}
	}
	return nil
}

@(private = "file")
editor_audio_make :: proc(a: ^App, track_id: u64) -> ^Editor_Audio {
	au := new(Editor_Audio)
	au.track_id = track_id
	append(&a.editor.player.audio, au)
	options := editor_player_options(a, .Audio)
	if err := mpv.player_create(&au.player, nil, host.waker_platform(&a.desktop), options); err != .None {
		log.errorf("making the player of audio track %d failed: %v", track_id, err)
		return au
	}
	au.ok = true
	mpv.player_set_pause(&au.player, true)
	return au
}

@(private = "file")
editor_audio_free :: proc(au: ^Editor_Audio) {
	if au.ok {mpv.player_destroy(&au.player)}
	delete(au.url)
	free(au)
}
