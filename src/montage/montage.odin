// The montage model of Clipmos: the Clips track, an ordered gapless list of parts cut from the rolling
// buffer, each with its own speed, mute flag and audio gain; any number of audio tracks holding clips of
// audio library files placed freely in output time; and the montage-wide title and Clip Audio level. Parts
// hold absolute wall-clock times (Unix epoch milliseconds), never file references; the buffer segments
// covering them are resolved when the montage is previewed or exported. The montage's length is the Clips
// track's: audio past it is cut off. The package is pure apart from montage.json persistence, and is used
// from the UI thread only.
package montage

import "core:strings"

// An audio library file an audio clip plays.
Audio_Source :: struct {
	// Absolute path of the file in the audio library.
	path:       string,
	// The name shown to the user.
	filename:   string,
	// The file's name inside the audio library directory.
	serve_name: string,
}

Part :: struct {
	// Unique within the montage, across parts, audio clips and tracks; never reused, so a selection can
	// hold it safely.
	id:       u64,
	label:    string,
	start_ms: i64,
	end_ms:   i64,
	// The playback speed factor, kept in [SPEED_MIN, SPEED_MAX] by every setter.
	speed:    f64,
	// Silences the clip audio of this part only.
	muted:    bool,
	// The gain of this part's own audio, 0..PART_VOLUME_MAX, on top of the Clip Audio volume.
	volume:   f64,
}

// The montage. Every string in it (title, part labels, track names, audio sources) is owned by the montage
// and allocated with the allocator given to montage_init, which the parts array also carries.
Montage :: struct {
	parts:       [dynamic]Part,
	// The id the next new part, audio clip or track gets.
	next_id:     u64,
	title:       string,
	// The Clip Audio track's volume, 0..CLIP_VOLUME_MAX, and its mute, which silences every part.
	clip_volume: f64,
	clip_muted:  bool,
	// The audio tracks, top to bottom.
	tracks:      [dynamic]Audio_Track,
	// Moves on with every edit that changes something, and never back, so saving and the undo history can
	// tell a real edit from a no-op by comparing it with the revision they last saw.
	revision:    u64,
}

// Which end of a part or audio clip a trim moves.
Edge :: enum {
	Start,
	End,
}

// Every part's speed is kept in this range.
SPEED_MIN :: 0.1
SPEED_MAX :: 16

// Trimming never leaves a part shorter than this.
MIN_PART_MS :: 250

// A split must leave at least this much source time, about one frame, on both sides of the playhead.
SPLIT_MIN_MS :: 20

DEFAULT_TITLE :: "highlight"
DEFAULT_CLIP_VOLUME :: 1.0
CLIP_VOLUME_MAX :: 1.5
PART_VOLUME_MAX :: 2.0

// The id that stands for the Clip Audio track, which holds every part's own audio and has no Audio_Track;
// set_volume and set_muted take it.
CLIP_AUDIO_ID :: max(u64)

// Sets up an empty montage with the defaults. Every string the montage later holds is allocated with
// allocator.
montage_init :: proc(m: ^Montage, allocator := context.allocator) {
	m^ = Montage {
		parts       = make([dynamic]Part, allocator),
		next_id     = 1,
		title       = strings.clone(DEFAULT_TITLE, allocator),
		clip_volume = DEFAULT_CLIP_VOLUME,
		tracks      = make([dynamic]Audio_Track, allocator),
	}
}

// Frees everything the montage owns and leaves it zeroed.
montage_destroy :: proc(m: ^Montage) {
	allocator := m.parts.allocator
	for &part in m.parts {
		delete(part.label, allocator)
	}
	delete(m.parts)
	for &track in m.tracks {
		track_free(&track, allocator)
	}
	delete(m.tracks)
	delete(m.title, allocator)
	m^ = {}
}

// Returns a deep copy of m whose strings and arrays are allocated with allocator, for the undo history.
montage_clone :: proc(m: Montage, allocator := context.allocator) -> Montage {
	clone := m
	clone.parts = make([dynamic]Part, 0, len(m.parts), allocator)
	for part in m.parts {
		copied := part
		copied.label = strings.clone(part.label, allocator)
		append(&clone.parts, copied)
	}
	clone.title = strings.clone(m.title, allocator)
	clone.tracks = make([dynamic]Audio_Track, 0, len(m.tracks), allocator)
	for track in m.tracks {
		append(&clone.tracks, track_clone(track, allocator))
	}
	return clone
}

// The gain preview and export give p's own audio: its volume times the Clip Audio volume, both kept within
// their limits by every setter.
part_gain :: proc(m: Montage, p: Part) -> f64 {
	return m.clip_volume * p.volume
}

// The gain preview and export give audio clip c on `track`, before its fades: its volume times its track's.
audio_clip_gain :: proc(track: Audio_Track, c: Audio_Clip) -> f64 {
	return c.volume * track.volume
}

find_part :: proc(m: Montage, id: u64) -> (index: int, ok: bool) {
	for part, i in m.parts {
		if part.id == id {
			return i, true
		}
	}
	return -1, false
}

// Appends a 1x unmuted part covering [start_ms, end_ms) and returns its id, or 0 (no part added) when the
// range is empty. The label is copied.
add_part :: proc(m: ^Montage, start_ms, end_ms: i64, label: string) -> u64 {
	if end_ms <= start_ms {
		return 0
	}
	part := Part {
		id       = take_id(m),
		label    = strings.clone(label, m.parts.allocator),
		start_ms = start_ms,
		end_ms   = end_ms,
		speed    = 1,
		volume   = 1,
	}
	append(&m.parts, part)
	m.revision += 1
	return part.id
}

// Removes the part with the given id; false when there is none.
remove_part :: proc(m: ^Montage, id: u64) -> bool {
	index, ok := find_part(m^, id)
	if !ok {
		return false
	}
	delete(m.parts[index].label, m.parts.allocator)
	ordered_remove(&m.parts, index)
	m.revision += 1
	return true
}

// Removes every part, keeping the title and the audio tracks.
clear_parts :: proc(m: ^Montage) {
	if len(m.parts) == 0 {
		return
	}
	for &part in m.parts {
		delete(part.label, m.parts.allocator)
	}
	clear(&m.parts)
	m.revision += 1
}

// Moves the part with the given id delta places (negative = earlier), stopping at either end of the list.
// Returns false when the part does not exist or cannot move.
move_part :: proc(m: ^Montage, id: u64, delta: int) -> bool {
	index, ok := find_part(m^, id)
	if !ok {
		return false
	}
	return move_part_to(m, id, index + delta)
}

// Moves the part with the given id to position `target` in the list (clamped to the list), the parts in
// between closing up behind it. Returns false when the part does not exist or is already there.
move_part_to :: proc(m: ^Montage, id: u64, target: int) -> bool {
	index, ok := find_part(m^, id)
	if !ok {
		return false
	}
	to := clamp(target, 0, len(m.parts) - 1)
	if to == index {
		return false
	}
	part := m.parts[index]
	ordered_remove(&m.parts, index)
	inject_at(&m.parts, to, part)
	m.revision += 1
	return true
}

// Inserts a copy of the part with the given id directly after it, labelled "<label> (copy)", and returns
// the copy's id, or 0 when the part does not exist.
duplicate_part :: proc(m: ^Montage, id: u64) -> u64 {
	index, ok := find_part(m^, id)
	if !ok {
		return 0
	}
	duplicate := m.parts[index]
	duplicate.id = take_id(m)
	duplicate.label = strings.concatenate({duplicate.label, " (copy)"}, m.parts.allocator)
	inject_at(&m.parts, index + 1, duplicate)
	m.revision += 1
	return duplicate.id
}

// Sets a part's speed, clamped to [SPEED_MIN, SPEED_MAX]. A value that is not a number is ignored.
set_speed :: proc(m: ^Montage, id: u64, speed: f64) {
	index, ok := find_part(m^, id)
	if !ok || speed != speed {
		return
	}
	clamped := clamp(speed, SPEED_MIN, SPEED_MAX)
	if m.parts[index].speed != clamped {
		m.parts[index].speed = clamped
		m.revision += 1
	}
}

/*
Mutes or unmutes the part or audio track with id `id`, or the Clip Audio track (every part's own audio)
for CLIP_AUDIO_ID. Audio clips have no mute of their own.
*/
set_muted :: proc(m: ^Montage, id: u64, muted: bool) {
	flag: ^bool
	if id == CLIP_AUDIO_ID {
		flag = &m.clip_muted
	} else if part, is_part := find_part(m^, id); is_part {
		flag = &m.parts[part].muted
	} else if track, is_track := find_track(m^, id); is_track {
		flag = &m.tracks[track].muted
	}
	if flag != nil && flag^ != muted {
		flag^ = muted
		m.revision += 1
	}
}

/*
Sets the gain of the part, audio clip or audio track with id `id`, or of the Clip Audio track for
CLIP_AUDIO_ID, clamped to [0, the limit for that kind]. A value that is not a number is ignored.
*/
set_volume :: proc(m: ^Montage, id: u64, volume: f64) {
	gain: ^f64
	hi: f64
	if id == CLIP_AUDIO_ID {
		gain, hi = &m.clip_volume, CLIP_VOLUME_MAX
	} else if part, is_part := find_part(m^, id); is_part {
		gain, hi = &m.parts[part].volume, PART_VOLUME_MAX
	} else if ti, ci, is_clip := find_audio_clip(m^, id); is_clip {
		gain, hi = &m.tracks[ti].clips[ci].volume, AUDIO_VOLUME_MAX
	} else if track, is_track := find_track(m^, id); is_track {
		gain, hi = &m.tracks[track].volume, TRACK_VOLUME_MAX
	}
	if gain == nil {
		return
	}
	clamped := clamp_finite(volume, 0, hi, gain^)
	if gain^ != clamped {
		gain^ = clamped
		m.revision += 1
	}
}

// Replaces a part's label with a copy of label.
set_label :: proc(m: ^Montage, id: u64, label: string) {
	index, ok := find_part(m^, id)
	if !ok || m.parts[index].label == label {
		return
	}
	delete(m.parts[index].label, m.parts.allocator)
	m.parts[index].label = strings.clone(label, m.parts.allocator)
	m.revision += 1
}

// Splits the part under the output-time playhead out_sec into two parts that together cover exactly the
// same source time: the left labelled "<label> (A)" and the right "<label> (B)", both with new ids and the
// original speed, mute flag and gain. Refuses (false) when there are no parts or when either side would be
// shorter than SPLIT_MIN_MS of source time. The right half is the part after the left one in the list.
split_at :: proc(m: ^Montage, out_sec: f64) -> bool {
	index, at_ms := locate_out(m^, out_sec)
	if index < 0 {
		return false
	}
	part := m.parts[index]
	if at_ms - part.start_ms < SPLIT_MIN_MS || part.end_ms - at_ms < SPLIT_MIN_MS {
		return false
	}
	allocator := m.parts.allocator
	left := part
	left.id = take_id(m)
	left.label = strings.concatenate({part.label, " (A)"}, allocator)
	left.end_ms = at_ms
	right := part
	right.id = take_id(m)
	right.label = strings.concatenate({part.label, " (B)"}, allocator)
	right.start_ms = at_ms
	delete(part.label, allocator)
	m.parts[index] = left
	inject_at(&m.parts, index + 1, right)
	m.revision += 1
	return true
}

// Moves one edge of a part by delta_ms, keeping it inside [min_ms, max_ms] (the caller's footage limits)
// and the part at least MIN_PART_MS long. An edge never moves against the direction of delta_ms, so a part
// already outside the limits is not dragged further by a clamp. Nothing changes when the limits leave no
// room for the edge. Returns whether the edge moved.
trim :: proc(m: ^Montage, id: u64, edge: Edge, delta_ms: i64, min_ms, max_ms: i64) -> bool {
	index, ok := find_part(m^, id)
	if !ok || delta_ms == 0 {
		return false
	}
	part := &m.parts[index]
	old, lo, hi: i64
	switch edge {
	case .Start:
		old, lo, hi = part.start_ms, min_ms, part.end_ms - MIN_PART_MS
	case .End:
		old, lo, hi = part.end_ms, part.start_ms + MIN_PART_MS, max_ms
	}
	if lo > hi {
		return false
	}
	moved := clamp(old + delta_ms, lo, hi)
	if (delta_ms > 0 && moved <= old) || (delta_ms < 0 && moved >= old) {
		return false
	}
	switch edge {
	case .Start:
		part.start_ms = moved
	case .End:
		part.end_ms = moved
	}
	m.revision += 1
	return true
}

// Replaces the title with a copy of title.
set_title :: proc(m: ^Montage, title: string) {
	if m.title == title {
		return
	}
	delete(m.title, m.parts.allocator)
	m.title = strings.clone(title, m.parts.allocator)
	m.revision += 1
}

// Ids count up from 1, so none ever reaches CLIP_AUDIO_ID.
@(private)
take_id :: proc(m: ^Montage) -> u64 {
	id := max(m.next_id, 1)
	m.next_id = id + 1
	return id
}

// Clamps value into [lo, hi]; a value that is not a number yields fallback.
@(private)
clamp_finite :: proc(value, lo, hi, fallback: f64) -> f64 {
	if value != value {
		return fallback
	}
	return clamp(value, lo, hi)
}
