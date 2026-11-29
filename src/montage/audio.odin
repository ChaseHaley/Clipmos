package montage

import "core:fmt"
import "core:math"
import "core:strings"

// A stretch of an audio library file laid under the montage. It plays `length_secs` of the file from
// `in_secs`, starting `at_secs` into the montage's output time, without a speed of its own.
Audio_Clip :: struct {
	// Unique within the montage, like part and track ids.
	id:            u64,
	source:        Audio_Source,
	at_secs:       f64,
	in_secs:       f64,
	length_secs:   f64,
	// The file's duration once it is known, else 0; trims never reach past it.
	file_secs:     f64,
	// The clip's gain, 0..AUDIO_VOLUME_MAX, on top of its track's volume.
	volume:        f64,
	// Linear fades from silence at the clip's start and to silence at its end; together never longer than
	// the clip.
	fade_in_secs:  f64,
	fade_out_secs: f64,
}

// An audio track: clips ascending by at_secs that never overlap, a name, a mute and a volume.
Audio_Track :: struct {
	id:     u64,
	name:   string,
	muted:  bool,
	// The track's volume, 0..TRACK_VOLUME_MAX, applied to every clip on it.
	volume: f64,
	clips:  [dynamic]Audio_Clip,
}

AUDIO_VOLUME_MAX :: 2.0
TRACK_VOLUME_MAX :: 1.5
// Trimming never leaves an audio clip shorter than this, and a split leaves at least this on both sides.
MIN_AUDIO_SECS :: 0.1

audio_clip_end :: proc(c: Audio_Clip) -> f64 {
	return c.at_secs + c.length_secs
}

// Returns the clip's fade envelope at output time t: 0 outside the clip, rising linearly through the fade
// in and falling through the fade out, 1 between.
audio_fade_gain :: proc(c: Audio_Clip, t: f64) -> f64 {
	local := t - c.at_secs
	if local < 0 || local > c.length_secs {
		return 0
	}
	gain := 1.0
	if c.fade_in_secs > 0 && local < c.fade_in_secs {
		gain = local / c.fade_in_secs
	}
	left := c.length_secs - local
	if c.fade_out_secs > 0 && left < c.fade_out_secs {
		gain = min(gain, left / c.fade_out_secs)
	}
	return gain
}

// Returns the clip of the track playing at output time t: at_secs <= t < its end.
audio_clip_at :: proc(track: Audio_Track, t: f64) -> (index: int, ok: bool) {
	for c, i in track.clips {
		if c.at_secs <= t && t < audio_clip_end(c) {
			return i, true
		}
	}
	return -1, false
}

// Returns the first clip of the track starting after output time t.
audio_clip_after :: proc(track: Audio_Track, t: f64) -> (index: int, ok: bool) {
	for c, i in track.clips {
		if c.at_secs > t {
			return i, true
		}
	}
	return -1, false
}

find_track :: proc(m: Montage, id: u64) -> (index: int, ok: bool) {
	for track, i in m.tracks {
		if track.id == id {
			return i, true
		}
	}
	return -1, false
}

// Returns where the audio clip with the given id is: its track's index and its index on that track.
find_audio_clip :: proc(m: Montage, id: u64) -> (track, clip: int, ok: bool) {
	for t, ti in m.tracks {
		for c, ci in t.clips {
			if c.id == id {
				return ti, ci, true
			}
		}
	}
	return -1, -1, false
}

// Appends an empty audio track named "Audio <n>", with n the first number no track's name uses, and
// returns its id.
add_track :: proc(m: ^Montage) -> u64 {
	allocator := m.parts.allocator
	n := len(m.tracks) + 1
	for {
		name := fmt.tprintf("Audio %d", n)
		taken := false
		for track in m.tracks {
			if track.name == name {
				taken = true
				break
			}
		}
		if !taken {
			break
		}
		n += 1
	}
	track := Audio_Track {
		id     = take_id(m),
		name   = fmt.aprintf("Audio %d", n, allocator = allocator),
		volume = 1,
		clips  = make([dynamic]Audio_Clip, allocator),
	}
	append(&m.tracks, track)
	m.revision += 1
	return track.id
}

// Removes the track with the given id and every clip on it; false when there is none.
remove_track :: proc(m: ^Montage, id: u64) -> bool {
	index, ok := find_track(m^, id)
	if !ok {
		return false
	}
	track_free(&m.tracks[index], m.parts.allocator)
	ordered_remove(&m.tracks, index)
	m.revision += 1
	return true
}

// Moves the track with the given id delta places (negative = up), stopping at either end. Returns false
// when the track does not exist or cannot move.
move_track :: proc(m: ^Montage, id: u64, delta: int) -> bool {
	index, ok := find_track(m^, id)
	if !ok {
		return false
	}
	target := clamp(index + delta, 0, len(m.tracks) - 1)
	if target == index {
		return false
	}
	track := m.tracks[index]
	ordered_remove(&m.tracks, index)
	inject_at(&m.tracks, target, track)
	m.revision += 1
	return true
}

set_track_muted :: proc(m: ^Montage, id: u64, muted: bool) {
	index, ok := find_track(m^, id)
	if ok && m.tracks[index].muted != muted {
		m.tracks[index].muted = muted
		m.revision += 1
	}
}

// Sets a track's volume, clamped to [0, TRACK_VOLUME_MAX]. A value that is not a number is ignored.
set_track_volume :: proc(m: ^Montage, id: u64, volume: f64) {
	index, ok := find_track(m^, id)
	if !ok {
		return
	}
	clamped := clamp_finite(volume, 0, TRACK_VOLUME_MAX, m.tracks[index].volume)
	if m.tracks[index].volume != clamped {
		m.tracks[index].volume = clamped
		m.revision += 1
	}
}

// Renames the track with the given id to a copy of `name`; a blank name keeps the old one.
set_track_name :: proc(m: ^Montage, id: u64, name: string) {
	index, ok := find_track(m^, id)
	trimmed := strings.trim_space(name)
	if !ok || trimmed == "" || m.tracks[index].name == trimmed {
		return
	}
	delete(m.tracks[index].name, m.parts.allocator)
	m.tracks[index].name = strings.clone(trimmed, m.parts.allocator)
	m.revision += 1
}

// Returns the start nearest to `at` (never below 0) at which a clip `length` long fits on the track
// without overlapping any clip but the one with id `exclude`. The space after the last clip is unbounded,
// so there always is one.
audio_free_at :: proc(track: Audio_Track, exclude: u64, at, length: f64) -> f64 {
	best := math.INF_F64
	gap_start := 0.0
	for c in track.clips {
		if c.id == exclude {
			continue
		}
		if c.at_secs - gap_start >= length {
			candidate := clamp(at, gap_start, c.at_secs - length)
			if abs(candidate - at) < abs(best - at) {
				best = candidate
			}
		}
		gap_start = max(gap_start, audio_clip_end(c))
	}
	candidate := max(at, gap_start)
	if abs(candidate - at) < abs(best - at) {
		best = candidate
	}
	return best
}

// Reports whether a clip `length` long fits at `at` on the track without overlapping any clip but the one
// with id `exclude`.
audio_fits :: proc(track: Audio_Track, exclude: u64, at, length: f64) -> bool {
	return at >= 0 && audio_free_at(track, exclude, at, length) == at
}

// Adds a clip of `source` (copied) to the track with id `track_id` at the free start nearest to `at`,
// playing `length` seconds of the file from `in_secs`, at full gain and without fades. `file_secs` is the
// file's duration when known, else 0, and bounds the length. Returns the clip's id, or 0 when there is no
// such track or the clip would be shorter than MIN_AUDIO_SECS.
add_audio_clip :: proc(
	m: ^Montage,
	track_id: u64,
	source: Audio_Source,
	at, in_secs, length, file_secs: f64,
) -> u64 {
	index, ok := find_track(m^, track_id)
	if !ok {
		return 0
	}
	from := max(in_secs, 0)
	playable := length
	if file_secs > 0 {
		playable = min(playable, file_secs - from)
	}
	if !(playable >= MIN_AUDIO_SECS) {
		return 0
	}
	allocator := m.parts.allocator
	c := Audio_Clip {
		id = take_id(m),
		source = source_clone(source, allocator),
		in_secs = from,
		length_secs = playable,
		file_secs = max(file_secs, 0),
		volume = 1,
	}
	track := &m.tracks[index]
	c.at_secs = audio_free_at(track^, 0, max(at, 0), playable)
	track_insert(track, c)
	m.revision += 1
	return c.id
}

// Adds a clip of `source` at `at` on the first track, top down, where it fits there, or else on a new
// track at the bottom; see add_audio_clip for the rest. Returns the clip's id, or 0 when it would be too
// short.
place_audio_clip :: proc(m: ^Montage, source: Audio_Source, at, length, file_secs: f64) -> u64 {
	playable := length
	if file_secs > 0 {
		playable = min(playable, file_secs)
	}
	if !(playable >= MIN_AUDIO_SECS) {
		return 0
	}
	start := max(at, 0)
	if index, found := track_with_room(m^, start, playable); found {
		return add_audio_clip(m, m.tracks[index].id, source, start, 0, playable, file_secs)
	}
	return add_audio_clip(m, add_track(m), source, start, 0, playable, file_secs)
}

// Returns the index of the first track, top down, where a clip `length` long fits at `at`; place_audio_clip
// puts a clip there.
track_with_room :: proc(m: Montage, at, length: f64) -> (index: int, found: bool) {
	for track, i in m.tracks {
		if audio_fits(track, 0, at, length) {return i, true}
	}
	return -1, false
}

// Moves the audio clip with the given id onto the track with id `track_id`, at the free start nearest to
// `at`. Returns false when either does not exist or the clip stays where it was.
move_audio_clip :: proc(m: ^Montage, id: u64, track_id: u64, at: f64) -> bool {
	ti, ci, ok := find_audio_clip(m^, id)
	target, found := find_track(m^, track_id)
	if !ok || !found {
		return false
	}
	c := m.tracks[ti].clips[ci]
	free_at := audio_free_at(m.tracks[target], id, max(at, 0), c.length_secs)
	if target == ti && free_at == c.at_secs {
		return false
	}
	ordered_remove(&m.tracks[ti].clips, ci)
	c.at_secs = free_at
	track_insert(&m.tracks[target], c)
	m.revision += 1
	return true
}

// Moves one edge of the audio clip with the given id to output time `to`, as far as the clip's
// neighbours, the start of the montage, the file (from its beginning to file_secs, when known) and
// MIN_AUDIO_SECS allow. Moving the start moves the clip's in point with it, so the audio under the rest of
// the clip stays where it was. Fades shorten to fit.
trim_audio_clip :: proc(m: ^Montage, id: u64, edge: Edge, to: f64) {
	ti, ci, ok := find_audio_clip(m^, id)
	if !ok || to != to {
		return
	}
	track := &m.tracks[ti]
	c := &track.clips[ci]
	end := audio_clip_end(c^)
	switch edge {
	case .Start:
		lo := max(0, c.at_secs - c.in_secs)
		if ci > 0 {
			lo = max(lo, audio_clip_end(track.clips[ci - 1]))
		}
		hi := end - MIN_AUDIO_SECS
		if lo > hi {
			return
		}
		moved := clamp(to, lo, hi)
		if moved == c.at_secs {
			return
		}
		c.in_secs += moved - c.at_secs
		c.length_secs = end - moved
		c.at_secs = moved
	case .End:
		hi := math.INF_F64
		if ci + 1 < len(track.clips) {
			hi = track.clips[ci + 1].at_secs
		}
		if c.file_secs > 0 {
			hi = min(hi, c.at_secs + c.file_secs - c.in_secs)
		}
		lo := c.at_secs + MIN_AUDIO_SECS
		if lo > hi {
			return
		}
		moved := clamp(to, lo, hi)
		if moved == end {
			return
		}
		c.length_secs = moved - c.at_secs
	}
	fades_fit(c)
	m.revision += 1
}

// Splits the audio clip with the given id at output time t into two clips playing the same audio: the
// left keeps the id and the fade in, the right gets a new id and the fade out. Refuses (returns 0) when
// either side would be shorter than MIN_AUDIO_SECS; otherwise returns the right half's id.
split_audio_clip :: proc(m: ^Montage, id: u64, t: f64) -> u64 {
	ti, ci, ok := find_audio_clip(m^, id)
	if !ok {
		return 0
	}
	track := &m.tracks[ti]
	left := &track.clips[ci]
	if t - left.at_secs < MIN_AUDIO_SECS || audio_clip_end(left^) - t < MIN_AUDIO_SECS {
		return 0
	}
	right := left^
	right.id = take_id(m)
	right.source = source_clone(left.source, m.parts.allocator)
	right.at_secs = t
	right.in_secs = left.in_secs + (t - left.at_secs)
	right.length_secs = audio_clip_end(left^) - t
	right.fade_in_secs = 0
	left.length_secs = t - left.at_secs
	left.fade_out_secs = 0
	fades_fit(left)
	fades_fit(&right)
	inject_at(&track.clips, ci + 1, right)
	m.revision += 1
	return right.id
}

// Removes the audio clip with the given id; false when there is none. Its track stays.
remove_audio_clip :: proc(m: ^Montage, id: u64) -> bool {
	ti, ci, ok := find_audio_clip(m^, id)
	if !ok {
		return false
	}
	source_free(&m.tracks[ti].clips[ci].source, m.parts.allocator)
	ordered_remove(&m.tracks[ti].clips, ci)
	m.revision += 1
	return true
}

// Copies the audio clip with the given id to the free start nearest to its end on its own track, and
// returns the copy's id, or 0 when there is no such clip.
duplicate_audio_clip :: proc(m: ^Montage, id: u64) -> u64 {
	ti, ci, ok := find_audio_clip(m^, id)
	if !ok {
		return 0
	}
	track := &m.tracks[ti]
	c := track.clips[ci]
	c.id = take_id(m)
	c.source = source_clone(c.source, m.parts.allocator)
	c.at_secs = audio_free_at(track^, 0, audio_clip_end(c), c.length_secs)
	track_insert(track, c)
	m.revision += 1
	return c.id
}

// Sets an audio clip's gain, clamped to [0, AUDIO_VOLUME_MAX]. A value that is not a number is ignored.
set_audio_clip_volume :: proc(m: ^Montage, id: u64, volume: f64) {
	ti, ci, ok := find_audio_clip(m^, id)
	if !ok {
		return
	}
	c := &m.tracks[ti].clips[ci]
	clamped := clamp_finite(volume, 0, AUDIO_VOLUME_MAX, c.volume)
	if c.volume != clamped {
		c.volume = clamped
		m.revision += 1
	}
}

// Sets an audio clip's fades. Each is kept within the clip, the fade in first; values that are not
// numbers keep the fade as it was.
set_audio_fades :: proc(m: ^Montage, id: u64, fade_in, fade_out: f64) {
	ti, ci, ok := find_audio_clip(m^, id)
	if !ok {
		return
	}
	c := &m.tracks[ti].clips[ci]
	before_in, before_out := c.fade_in_secs, c.fade_out_secs
	c.fade_in_secs = clamp_finite(fade_in, 0, c.length_secs, c.fade_in_secs)
	c.fade_out_secs = clamp_finite(fade_out, 0, c.length_secs, c.fade_out_secs)
	fades_fit(c)
	if c.fade_in_secs != before_in || c.fade_out_secs != before_out {
		m.revision += 1
	}
}

// Records the duration of the audio file at `path` on every clip playing it, shortening clips that ran
// past its end. Clips starting at or after the end keep MIN_AUDIO_SECS of the file's end.
set_audio_file_secs :: proc(m: ^Montage, path: string, secs: f64) {
	if !(secs > 0) {
		return
	}
	for &track in m.tracks {
		for &c in track.clips {
			if c.source.path != path || c.file_secs == secs {
				continue
			}
			c.file_secs = secs
			if c.in_secs > secs - MIN_AUDIO_SECS {
				c.in_secs = max(0, secs - MIN_AUDIO_SECS)
			}
			c.length_secs = min(c.length_secs, secs - c.in_secs)
			fades_fit(&c)
			m.revision += 1
		}
	}
}

// Reports whether any audio clip plays the library file `serve_name`.
uses_audio_source :: proc(m: Montage, serve_name: string) -> bool {
	for track in m.tracks {
		for c in track.clips {
			if c.source.serve_name == serve_name {
				return true
			}
		}
	}
	return false
}

// Removes every audio clip playing the library file `serve_name`, as when it leaves the library.
remove_audio_source :: proc(m: ^Montage, serve_name: string) {
	for &track in m.tracks {
		for i := len(track.clips) - 1; i >= 0; i -= 1 {
			if track.clips[i].source.serve_name != serve_name {
				continue
			}
			source_free(&track.clips[i].source, m.parts.allocator)
			ordered_remove(&track.clips, i)
			m.revision += 1
		}
	}
}

// Inserts c into the track's clips in at_secs order.
@(private)
track_insert :: proc(track: ^Audio_Track, c: Audio_Clip) {
	index := len(track.clips)
	for existing, i in track.clips {
		if existing.at_secs > c.at_secs {
			index = i
			break
		}
	}
	inject_at(&track.clips, index, c)
}

// Shortens the clip's fades to fit it: each within the clip, the fade out within what the fade in leaves.
@(private)
fades_fit :: proc(c: ^Audio_Clip) {
	c.fade_in_secs = clamp(c.fade_in_secs, 0, c.length_secs)
	c.fade_out_secs = clamp(c.fade_out_secs, 0, c.length_secs - c.fade_in_secs)
}

@(private)
source_clone :: proc(s: Audio_Source, allocator := context.allocator) -> Audio_Source {
	return Audio_Source {
		path = strings.clone(s.path, allocator),
		filename = strings.clone(s.filename, allocator),
		serve_name = strings.clone(s.serve_name, allocator),
	}
}

@(private)
source_free :: proc(s: ^Audio_Source, allocator := context.allocator) {
	delete(s.path, allocator)
	delete(s.filename, allocator)
	delete(s.serve_name, allocator)
	s^ = {}
}

@(private)
track_clone :: proc(track: Audio_Track, allocator := context.allocator) -> Audio_Track {
	clone := track
	clone.name = strings.clone(track.name, allocator)
	clone.clips = make([dynamic]Audio_Clip, 0, len(track.clips), allocator)
	for c in track.clips {
		copied := c
		copied.source = source_clone(c.source, allocator)
		append(&clone.clips, copied)
	}
	return clone
}

@(private)
track_free :: proc(track: ^Audio_Track, allocator := context.allocator) {
	for &c in track.clips {
		source_free(&c.source, allocator)
	}
	delete(track.clips)
	delete(track.name, allocator)
	track^ = {}
}
