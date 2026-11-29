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
// The loudest volume the preview's players play at, mpv's volume-max: the Clip Audio volume at its maximum
// times a part's, or an audio clip's gain times its track's volume, reaches three times full scale.
EDITOR_VOLUME_MAX :: 300
// Playing from within this many seconds of the end starts again from the beginning (spec-montage 4.3).
EDITOR_RESTART_SECS :: 0.15
// How long after a frame step the playhead keeps following the video's position.
EDITOR_STEP_SETTLE_MS :: 500
// How many video players the preview keeps: the one playing and the next parts, each loaded, at its start
// and paused ahead of its boundary. Two would do for parts longer than a load; the third covers very short
// parts, whose successor must be prerolled while the part before them still plays.
EDITOR_SLOTS :: 3
// A player counts as at a position when it is this close to it, in seconds of its edit list.
EDITOR_AT_TOLERANCE :: 0.03
// The playing part hands over to the next one once it is this close to its end, in seconds of its footage:
// about the last two 60 fps frames. Playing them out instead would wait on mpv's end-of-file handling,
// which holds the picture for a moment.
EDITOR_HANDOVER_SECS :: 0.035

// A part's playable footage this poll: its edit list (no parts and no URL when its footage was pruned), in
// the temp allocator.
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

// The Editor preview: a ring of video players, one showing the part under the playhead and the others
// holding the next parts prerolled (see Editor_Slot), with each part's speed, mute flag and volume applied,
// and an audio-only player per audio track kept in step with the output time (see Editor_Audio). All are made
// on first use. Output time is the Editor playhead (Editor.out_secs).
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
	// The parts the slots were matched against last poll, to notice edits.
	parts_hash:             u64,
	// Whether the user wants playback running; it survives loads, seeks and cuts.
	want_play:              bool,
	// A playhead drag is under way: playback position updates are ignored meanwhile.
	scrubbing:              bool,
	// When the last frame step was asked for; 0 when none is settling.
	step_ms:                i64,
	// The audio tracks' players, keyed by track id; each is allocated on its own, as a player stays at one
	// address.
	audio:                  [dynamic]^Editor_Audio,
}

// The audio-only player of one audio track. It holds the track's clip under the playhead at the file position
// the output time maps to, or, shortly before the track's next clip begins, that clip waiting paused at its
// start. An entry whose player could not be made stays, without a player, so the failure is logged once.
Editor_Audio :: struct {
	track_id: u64,
	player:   mpv.Player,
	ok:       bool,
	// The loaded file (owned) and when it was last re-seeked.
	url:      string,
	seek_ms:  i64,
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
	ep.parts_hash = 0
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
	busy := ep.want_play || ep.scrubbing || ep.step_ms != 0
	for &s in ep.slots {
		if s.ok && mpv.player_busy(&s.player) {busy = true}
	}
	return a.mode == .Editor && busy
}

editor_playing :: proc(a: ^App) -> bool {
	return a.editor.player.want_play
}

// A playhead drag starts or ends: while it lasts, playback does not move the playhead.
editor_set_scrubbing :: proc(a: ^App, scrubbing: bool) {
	a.editor.player.scrubbing = scrubbing
}

// How many percent one wheel notch or Arrow Up/Down moves the master volume.
EDITOR_MASTER_STEP :: 5

// The Editor's master volume: a monitoring level for the preview only. It scales what the video players and
// the audio tracks' players play, never the montage's own volumes or the export.
@(private = "file")
editor_master_setting :: proc(a: ^App) -> Volume {
	return {&a.config.editor_volume, &a.config.editor_muted}
}

editor_master_volume :: proc(a: ^App) -> int {
	return volume_level(editor_master_setting(a))
}

editor_master_muted :: proc(a: ^App) -> bool {
	return a.config.editor_muted
}

// Sets the master volume (clamped to 0-100); a level above 0 also unmutes. The players get it at once and the
// config is saved shortly after the last change.
editor_set_master_volume :: proc(a: ^App, volume: int) {
	if volume_set_level(editor_master_setting(a), volume) {
		editor_master_apply(a)
		services_config_changed(a)
	}
}

editor_set_master_muted :: proc(a: ^App, muted: bool) {
	if volume_set_muted(editor_master_setting(a), muted) {
		editor_master_apply(a)
		services_config_changed(a)
	}
}

editor_toggle_master_mute :: proc(a: ^App) {
	editor_set_master_muted(a, !a.config.editor_muted)
}

// Hands a master volume change to every player now rather than at the next poll.
@(private = "file")
editor_master_apply :: proc(a: ^App) {
	ep := &a.editor.player
	if ep.video_ok {editor_player_apply(a)}
	for au in ep.audio {
		if !au.ok || au.url == "" {continue}
		track, found := montage.find_track(a.montage, au.track_id)
		if !found {continue}
		if _, _, volume, _, held := editor_audio_hold(a, a.montage.tracks[track]); held {
			mpv.player_set_volume(&au.player, volume)
		}
	}
}

// Whether the preview shows a frame of the part under the playhead.
editor_preview_ready :: proc(a: ^App) -> bool {
	ep := &a.editor.player
	return ep.has_active && ep.target.has_frame && editor_slot_ready(&ep.slots[ep.active])
}

// The montage part the preview's active player holds, or -1 when none does.
editor_active_part :: proc(a: ^App) -> int {
	ep := &a.editor.player
	if !ep.has_active || !ep.slots[ep.active].held {return -1}
	return ep.slots[ep.active].part
}

// Whether part `part` waits in a player of its own, loaded, at its start, paused and with its renderer set
// up, ready to take over at its boundary without a seek or a first-render delay.
editor_prerolled :: proc(a: ^App, part: int) -> bool {
	ep := &a.editor.player
	for &s, i in ep.slots {
		if ep.has_active && ep.active == i {continue}
		if !s.held || s.part != part || !s.warm || !editor_slot_ready(&s) {continue}
		if s.player.state.paused && abs(s.player.state.time_pos) <= EDITOR_AT_TOLERANCE {return true}
	}
	return false
}

// Takes the players' events, keeps the players in step with the montage and the buffer, moves the playhead
// with playback, cuts to the next part's prerolled player at each boundary, prerolls the parts after it,
// applies the part settings and keeps the audio tracks' players in step.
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

// Renders the active player's current frame into the preview texture, between frames on the immediate
// context. Until a newly loaded part has its first frame it renders nothing, so the last frame stays up.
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

// Renders one waiting player that never rendered into the scratch texture, so its renderer is ready before
// it takes over.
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

// Starts or stops playback. Starting at the end plays from the beginning; parts whose footage was pruned are
// skipped, with a notice.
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

// Moves the playhead to output time `out_secs` and shows the frame there (keyframe seeks follow a drag; exact
// ones land on the frame). A time inside a pruned part only moves the playhead while paused; during playback
// it jumps to the next part that still has footage, or stops at the end.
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

// Pauses and steps the video one frame forward or back; the playhead, the part settings and the audio follow
// where the step lands. Stepping past either end of a part shows the neighbouring part's first or last frame.
editor_step_frame :: proc(a: ^App, forward: bool) {
	e := &a.editor
	ep := &e.player
	if !ep.video_ok || !ep.has_active {return}
	editor_set_playing(a, false)
	ep.scrubbing = false
	ep.step_ms = a.now_ms
	s := &ep.slots[ep.active]
	if s.player.state.loading {return}
	sources := editor_part_sources(a)
	frame := 1.0 / 60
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
		at := max(buffer_parts_total(parts) - frame, 0)
		e.out_secs = editor_part_out(a, previous, parts, at)
		editor_activate(a, sources, previous, at, true, false)
		return
	}
	mpv.player_step(&s.player, forward)
}

// What the preview shows: the active player's picture, with its image key and size, while the part under
// the playhead still has footage.
editor_video_image :: proc(a: ^App) -> (key: u64, size: [2]int, ok: bool) {
	ep := &a.editor.player
	if !ep.video_ok || !ep.target.has_frame {return}
	index, _ := montage.locate_out(a.montage, a.editor.out_secs)
	if index < 0 || !montage.part_covered(a.montage.parts[index], services_segments(a)) {return}
	return ep.target.key, ep.target.size, true
}

// Draws the strict 16:9 preview inside `slot`: the video, the part badge and the pruned-footage notice.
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
		text(a, box, "Footage pruned", .Strong, pal.warning, .Center)
	}
}

// The options of the preview's players, which play up to EDITOR_VOLUME_MAX.
@(private = "file")
editor_player_options :: proc(a: ^App, kind: mpv.Player_Kind) -> mpv.Player_Options {
	options := playback_options(a, kind)
	options.volume_max = EDITOR_VOLUME_MAX
	return options
}

// Makes the video players on first use. Without the first player there is no preview; a ring short of
// players still plays, prerolling fewer parts.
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

// Every part's edit list this poll, indexed like Montage.parts, in the temp allocator.
@(private = "file")
editor_part_sources :: proc(a: ^App) -> []Editor_Source {
	m := a.montage
	segments := services_segments(a)
	parts := make([][dynamic]Buffer_Part, len(m.parts), context.temp_allocator)
	for &list in parts {list = make([dynamic]Buffer_Part, context.temp_allocator)}
	for piece in montage.source_ranges(m, segments, context.temp_allocator) {
		// The piece's start comes from its segment's start time, so gaps between segments inside a part keep
		// the output mapping exact.
		start_ms := m.parts[piece.part].start_ms
		for segment in segments {
			if segment.path == piece.path {
				start_ms = segment.start_ms + i64(math.round(piece.start_secs * 1000))
				break
			}
		}
		part := Buffer_Part {
			path      = piece.path,
			start_ms  = start_ms,
			file_secs = piece.start_secs,
			length    = piece.length_secs,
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

// Releases players whose part changed under them (edited, reordered, its footage grew or was pruned). The
// active part is reloaded at once after an edit, but when only its footage grew (the recording goes on)
// during playback, not before it reaches the end of what it loaded, so playback does not stutter. After an
// edit the part under the playhead is shown again.
@(private = "file")
editor_player_sync_source :: proc(a: ^App, sources: []Editor_Source) {
	ep := &a.editor.player
	hash := editor_parts_hash(a.montage)
	parts_changed := hash != ep.parts_hash
	ep.parts_hash = hash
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

// Shows the part under the playhead in a player, unless that part was pruned while paused.
@(private = "file")
editor_show_playhead :: proc(a: ^App, sources: []Editor_Source) {
	index, _ := montage.locate_out(a.montage, a.editor.out_secs)
	if index < 0 {return}
	if sources[index].url == "" && !a.editor.player.want_play {return}
	editor_seek(a, a.editor.out_secs, true)
}

// Starts a slot that is to resume once its load or seek is done.
@(private = "file")
editor_slot_track :: proc(s: ^Editor_Slot) {
	if s.resume && s.player.state.loaded && !mpv.player_busy(&s.player) {
		mpv.player_set_pause(&s.player, false)
		s.resume = false
	}
}

// Follows the active player: the playhead moves with it, and when its part ends, the next part's player
// takes over (or playback stops at the end of the montage).
@(private = "file")
editor_player_track :: proc(a: ^App, sources: []Editor_Source) {
	e := &a.editor
	ep := &e.player
	if !ep.has_active {return}
	s := &ep.slots[ep.active]
	st := &s.player.state
	ready := editor_slot_ready(s)
	if ep.step_ms != 0 && !ep.want_play {
		// A frame step is under way: follow where it lands until it settles.
		if a.now_ms - ep.step_ms > EDITOR_STEP_SETTLE_MS {
			ep.step_ms = 0
		} else if ready {
			e.out_secs = editor_slot_out(a, s, st.time_pos)
		}
		return
	}
	if !ep.want_play || ep.scrubbing || !ready || s.resume || s.part >= len(a.montage.parts) {return}
	e.out_secs = editor_slot_out(a, s, st.time_pos)
	if !st.eof && buffer_parts_total(s.parts[:]) - st.time_pos > EDITOR_HANDOVER_SECS {return}
	next := editor_next_covered(sources, s.part)
	if next < 0 {
		editor_set_playing(a, false)
		e.out_secs = montage.total_out_secs(a.montage)
		return
	}
	e.out_secs = editor_part_start_out(a, sources, next)
	editor_activate(a, sources, next, 0, true, true)
}

// Keeps the parts after the active one loaded, at their starts and paused, in the other players.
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

// Shows part `part` at `local` seconds of its edit list in a player, playing or paused: the player already
// holding it when there is one (seeking it only when it is elsewhere), else a free one, which loads it.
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

// Where in its edit list the slot's player is, or is headed while a load or seek is on its way.
@(private = "file")
editor_slot_at :: proc(s: ^Editor_Slot) -> f64 {
	if mpv.player_busy(&s.player) {return s.at}
	return s.player.state.time_pos
}

// Whether the slot shows the decoded frame at its position: loaded, nothing on its way.
@(private = "file")
editor_slot_ready :: proc(s: ^Editor_Slot) -> bool {
	return s.ok && s.held && s.player.state.loaded && !mpv.player_busy(&s.player)
}

// Maps a position in a slot's edit list onto output time.
@(private = "file")
editor_slot_out :: proc(a: ^App, s: ^Editor_Slot, t: f64) -> f64 {
	if s.part >= len(a.montage.parts) {return a.editor.out_secs}
	return editor_part_out(a, s.part, s.parts[:], t)
}

// Maps `t` seconds into the edit list `parts` of montage part `part` onto output time.
@(private = "file")
editor_part_out :: proc(a: ^App, part: int, parts: []Buffer_Part, t: f64) -> f64 {
	start := montage.out_of_part(a.montage, part)
	if len(parts) == 0 {return start}
	p := a.montage.parts[part]
	return start + f64(buffer_parts_ms(parts, t) - p.start_ms) / 1000 / montage.part_speed(p)
}

// The output time at which a covered part's footage starts.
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

// Sends every held player the speed, mute flag and volume of its part (the Clip Audio volume times the part's
// and the master volume; muted with the part or the Clip Audio track), so a prerolled part already plays at
// its own settings when it takes over. The players send only what changed.
@(private = "file")
editor_player_apply :: proc(a: ^App) {
	ep := &a.editor.player
	for &s in ep.slots {
		if !s.ok || !s.held || s.part >= len(a.montage.parts) {continue}
		part := a.montage.parts[s.part]
		mpv.player_set_speed(&s.player, montage.part_speed(part))
		mpv.player_set_volume(&s.player, a.montage.clip_volume * part.volume * 100 * editor_master_gain(a))
		mpv.player_set_mute(&s.player, part.muted || a.montage.clip_muted)
	}
}

// The factor the preview's volumes are multiplied by: 0 when muted.
editor_master_gain :: proc(a: ^App) -> f64 {
	return volume_gain(editor_master_setting(a))
}

// Whether the active player is really playing: wanted, loaded, not seeking, not waiting to resume.
@(private = "file")
editor_video_running :: proc(a: ^App) -> bool {
	ep := &a.editor.player
	if !ep.want_play || ep.scrubbing || !ep.has_active {return false}
	s := &ep.slots[ep.active]
	return editor_slot_ready(s) && !s.resume
}

// Keeps one audio-only player per audio track in step with the output time (see Editor_Audio): loaded
// with the file it is to hold, re-seeked on drift, at its volume, and playing only while the video really
// plays and its clip is under the playhead. Players are made once their track first has something to hold
// and dropped with their track; tracks with nothing to hold are paused. Leaving the Editor pauses them all
// through editor_set_playing.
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
		}
		if abs(p.sent.volume - volume) > EDITOR_AUDIO_VOLUME_STEP {mpv.player_set_volume(p, volume)}
		mpv.player_set_pause(p, !(play && running))
		if !p.state.loaded || mpv.player_busy(p) {continue}
		drifted := abs(p.state.time_pos - file_secs) > EDITOR_AUDIO_DRIFT
		if drifted && a.now_ms - au.seek_ms >= EDITOR_AUDIO_SEEK_GAP_MS {
			mpv.player_seek(p, file_secs, true)
			au.seek_ms = a.now_ms
		}
	}
}

// What an audio track's player is to hold at the playhead: the file of the clip under it, at the position the
// output time maps to and set to play, or the file of the next clip when that begins within
// EDITOR_AUDIO_LEAD_SECS, at the clip's start and paused; with the mpv volume for either. Not held when the
// track is muted or has neither, nor at or past the end of the montage.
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
	gain := montage.audio_fade_gain(clip, out if play else clip.at_secs)
	volume = clip.volume * track.volume * gain * 100 * editor_master_gain(a)
	return clip.source.path, file_secs, volume, play, true
}

// The audio-only player of the audio track with id `track_id`, or nil while it has none.
editor_audio_player :: proc(a: ^App, track_id: u64) -> ^mpv.Player {
	au := editor_audio_find(&a.editor.player, track_id)
	if au == nil || !au.ok {return nil}
	return &au.player
}

@(private = "file")
editor_audio_find :: proc(ep: ^Editor_Player, track_id: u64) -> ^Editor_Audio {
	for au in ep.audio {
		if au.track_id == track_id {return au}
	}
	return nil
}

// Adds the entry of the audio track with id `track_id` and makes its player, paused. When the player cannot
// be made, the entry stays without one.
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

// A hash of everything about the parts that the players and the output mapping depend on, in order.
@(private = "file")
editor_parts_hash :: proc(m: montage.Montage) -> u64 {
	h := u64(14695981039346656037)
	mix :: proc(h: ^u64, v: u64) {
		for i in 0 ..< 8 {
			h^ = (h^ ~ ((v >> (u64(i) * 8)) & 0xff)) * 1099511628211
		}
	}
	mix(&h, u64(len(m.parts)))
	for part in m.parts {
		mix(&h, part.id)
		mix(&h, u64(part.start_ms))
		mix(&h, u64(part.end_ms))
		mix(&h, transmute(u64)montage.part_speed(part))
	}
	return h
}
