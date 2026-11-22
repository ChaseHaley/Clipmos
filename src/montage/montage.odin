// The montage model of Clipmos: an ordered list of parts cut from the rolling buffer, each with its own
// speed and mute flag, plus the montage-wide title, clip volume and background music. Parts hold absolute
// wall-clock times (Unix epoch milliseconds), never file references; the buffer segments covering them are
// resolved when the montage is previewed or exported. The package is pure apart from montage.json
// persistence, and is used from the UI thread only.
package montage

import "core:strings"

// The background music track picked from the audio library. An empty path means no music.
Music :: struct {
	// Absolute path of the file in the audio library.
	path:       string,
	// The name shown to the user.
	filename:   string,
	// The file's name inside the audio library directory.
	serve_name: string,
}

Part :: struct {
	// Unique within the montage; never reused, so a selection can hold it safely.
	id:       u64,
	label:    string,
	start_ms: i64,
	end_ms:   i64,
	// The playback speed factor; see part_speed for the clamped value preview and export use.
	speed:    f64,
	// Silences the clip audio of this part only.
	muted:    bool,
}

// The montage. Every string in it (title, music fields, part labels) is owned by the montage and allocated
// with the allocator given to montage_init, which the parts array also carries.
Montage :: struct {
	parts:             [dynamic]Part,
	// The id the next new part gets.
	next_id:           u64,
	title:             string,
	// The clip audio volume, 0..1.5.
	clip_volume:       f64,
	music:             Music,
	// The music volume, 0..1.
	music_volume:      f64,
	// How far into the music the montage starts, >= 0.
	music_offset_secs: f64,
	// Set by every edit and cleared by a successful montage_save, so the UI knows when to persist.
	changed:           bool,
}

// Which end of a part a trim moves.
Edge :: enum {
	Start,
	End,
}

// The quick speed chips of the Buffer view's montage queue.
SPEEDS :: [?]f64{0.5, 1, 2, 4, 8}

// Every part's speed is kept in this range, and preview and export clamp to it as well.
SPEED_MIN :: 0.1
SPEED_MAX :: 16

// Trimming never leaves a part shorter than this.
MIN_PART_MS :: 250

// A split must leave at least this much source time, about one frame, on both sides of the playhead.
SPLIT_MIN_MS :: 20

DEFAULT_TITLE :: "highlight"
DEFAULT_CLIP_VOLUME :: 1.0
DEFAULT_MUSIC_VOLUME :: 0.35
CLIP_VOLUME_MAX :: 1.5
MUSIC_VOLUME_MAX :: 1.0

// Sets up an empty montage with the defaults. Every string the montage later holds is allocated with
// allocator.
montage_init :: proc(m: ^Montage, allocator := context.allocator) {
	m^ = Montage {
		parts        = make([dynamic]Part, allocator),
		next_id      = 1,
		title        = strings.clone(DEFAULT_TITLE, allocator),
		clip_volume  = DEFAULT_CLIP_VOLUME,
		music_volume = DEFAULT_MUSIC_VOLUME,
	}
}

// Frees everything the montage owns and leaves it zeroed.
montage_destroy :: proc(m: ^Montage) {
	allocator := m.parts.allocator
	for &part in m.parts {
		delete(part.label, allocator)
	}
	delete(m.parts)
	delete(m.title, allocator)
	music_free(&m.music, allocator)
	m^ = {}
}

// Returns the speed preview and export use for p: its speed clamped to [SPEED_MIN, SPEED_MAX], or 1 when
// the stored value is not a number.
part_speed :: proc(p: Part) -> f64 {
	if p.speed != p.speed {
		return 1
	}
	return clamp(p.speed, SPEED_MIN, SPEED_MAX)
}

// Returns the index of the part with the given id.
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
	}
	append(&m.parts, part)
	m.changed = true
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
	m.changed = true
	return true
}

// Removes every part, keeping the title and audio settings.
clear_parts :: proc(m: ^Montage) {
	if len(m.parts) == 0 {
		return
	}
	for &part in m.parts {
		delete(part.label, m.parts.allocator)
	}
	clear(&m.parts)
	m.changed = true
}

// Moves the part with the given id delta places (negative = earlier), stopping at either end of the list.
// Returns false when the part does not exist or cannot move.
move_part :: proc(m: ^Montage, id: u64, delta: int) -> bool {
	index, ok := find_part(m^, id)
	if !ok {
		return false
	}
	target := clamp(index + delta, 0, len(m.parts) - 1)
	if target == index {
		return false
	}
	part := m.parts[index]
	ordered_remove(&m.parts, index)
	inject_at(&m.parts, target, part)
	m.changed = true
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
	m.changed = true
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
		m.changed = true
	}
}

set_muted :: proc(m: ^Montage, id: u64, muted: bool) {
	index, ok := find_part(m^, id)
	if ok && m.parts[index].muted != muted {
		m.parts[index].muted = muted
		m.changed = true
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
	m.changed = true
}

// Splits the part under the output-time playhead out_sec into two parts that together cover exactly the
// same source time: the left labelled "<label> (A)" and the right "<label> (B)", both with new ids and the
// original speed and mute flag. Refuses (false) when there are no parts or when either side would be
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
	m.changed = true
	return true
}

// Moves one edge of a part by delta_ms, keeping it inside [min_ms, max_ms] (the caller's footage limits)
// and the part at least MIN_PART_MS long. An edge never moves against the direction of delta_ms, so a part
// already outside the limits is not dragged further by a clamp. Nothing changes when the limits leave no
// room for the edge.
trim :: proc(m: ^Montage, id: u64, edge: Edge, delta_ms: i64, min_ms, max_ms: i64) {
	index, ok := find_part(m^, id)
	if !ok || delta_ms == 0 {
		return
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
		return
	}
	moved := clamp(old + delta_ms, lo, hi)
	if (delta_ms > 0 && moved <= old) || (delta_ms < 0 && moved >= old) {
		return
	}
	switch edge {
	case .Start:
		part.start_ms = moved
	case .End:
		part.end_ms = moved
	}
	m.changed = true
}

// Replaces the title with a copy of title.
set_title :: proc(m: ^Montage, title: string) {
	if m.title == title {
		return
	}
	delete(m.title, m.parts.allocator)
	m.title = strings.clone(title, m.parts.allocator)
	m.changed = true
}

// Sets the clip audio volume, clamped to [0, CLIP_VOLUME_MAX].
set_clip_volume :: proc(m: ^Montage, volume: f64) {
	clamped := clamp_finite(volume, 0, CLIP_VOLUME_MAX, m.clip_volume)
	if clamped != m.clip_volume {
		m.clip_volume = clamped
		m.changed = true
	}
}

// Picks music (copied) and restarts it from its beginning, as every library pick does.
set_music :: proc(m: ^Montage, music: Music) {
	allocator := m.parts.allocator
	music_free(&m.music, allocator)
	m.music = Music {
		path       = strings.clone(music.path, allocator),
		filename   = strings.clone(music.filename, allocator),
		serve_name = strings.clone(music.serve_name, allocator),
	}
	m.music_offset_secs = 0
	m.changed = true
}

// Removes the music. The offset is kept; the next pick resets it.
clear_music :: proc(m: ^Montage) {
	if m.music == (Music{}) {
		return
	}
	music_free(&m.music, m.parts.allocator)
	m.changed = true
}

has_music :: proc(m: Montage) -> bool {
	return m.music.path != ""
}

// Sets the music volume, clamped to [0, MUSIC_VOLUME_MAX].
set_music_volume :: proc(m: ^Montage, volume: f64) {
	clamped := clamp_finite(volume, 0, MUSIC_VOLUME_MAX, m.music_volume)
	if clamped != m.music_volume {
		m.music_volume = clamped
		m.changed = true
	}
}

// Sets how far into the music the montage starts; negative values become 0.
set_music_offset :: proc(m: ^Montage, secs: f64) {
	if secs != secs {
		return
	}
	clamped := max(secs, 0)
	if clamped != m.music_offset_secs {
		m.music_offset_secs = clamped
		m.changed = true
	}
}

@(private)
take_id :: proc(m: ^Montage) -> u64 {
	id := max(m.next_id, 1)
	m.next_id = id + 1
	return id
}

@(private)
music_free :: proc(music: ^Music, allocator := context.allocator) {
	delete(music.path, allocator)
	delete(music.filename, allocator)
	delete(music.serve_name, allocator)
	music^ = {}
}

// Clamps value into [lo, hi]; a value that is not a number yields fallback.
@(private)
clamp_finite :: proc(value, lo, hi, fallback: f64) -> f64 {
	if value != value {
		return fallback
	}
	return clamp(value, lo, hi)
}
