package montage

import "base:runtime"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "clipmos:fsx"

// The montage.json format this package writes. Version 1 files, without a version, had no audio tracks and
// no part gain, and one looping music file instead. Version 2 sources also stored absolute paths.
@(private = "file")
FILE_VERSION :: 3

// The shape of montage.json: every Montage field except the revision.
@(private = "file")
File :: struct {
	version:     int,
	next_id:     u64,
	title:       string,
	clip_volume: f64,
	clip_muted:  bool,
	parts:       []Part,
	tracks:      []Audio_Track,
}

@(private = "file")
Legacy_Source :: struct {
	serve_name, path, filename: string,
}

@(private = "file")
Legacy_Audio :: struct {
	music:             Legacy_Source,
	music_volume:      f64,
	music_offset_secs: f64,
	tracks:            []struct {
		clips: []struct {source: Legacy_Source},
	},
}

@(private = "file")
legacy_source :: proc(source: Legacy_Source) -> Audio_Source {
	if source.serve_name != "" {return {serve_name = source.serve_name}}
	name := source.path if source.path != "" else source.filename
	return {serve_name = os.base(name)} if name != "" else Audio_Source{}
}

// The music volume of version 1 files that do not say.
@(private = "file")
LEGACY_MUSIC_VOLUME :: 0.35

// Replaces the contents of the initialised montage m with the montage saved at path. A missing or
// unreadable file leaves m as it is. Loaded values are repaired rather than rejected: empty parts and
// clips are dropped, missing or repeated ids get fresh ones, speeds, volumes and fades are clamped, and
// overlapping clips on a track move to the nearest free place. A version 1 file's music becomes a clip on
// an audio track named "Music", from its offset to the end of the montage. Whether a part's footage still
// exists is for the caller to check with part_covered.
montage_load :: proc(m: ^Montage, path: string) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil {
		return
	}
	file := File {
		title       = DEFAULT_TITLE,
		clip_volume = DEFAULT_CLIP_VOLUME,
	}
	if json.unmarshal(data, &file, allocator = context.temp_allocator) != nil {
		return
	}
	legacy := Legacy_Audio {
		music_volume = LEGACY_MUSIC_VOLUME,
	}
	if file.version < 3 {
		if json.unmarshal(data, &legacy, allocator = context.temp_allocator) != nil {return}
		for &track, ti in file.tracks {
			for &clip, ci in track.clips {
				clip.source = legacy_source(legacy.tracks[ti].clips[ci].source)
			}
		}
	}

	allocator := m.parts.allocator
	montage_destroy(m)
	m^ = Montage {
		parts       = make([dynamic]Part, 0, len(file.parts), allocator),
		next_id     = max(file.next_id, 1),
		title       = strings.clone(file.title, allocator),
		clip_volume = clamp_finite(file.clip_volume, 0, CLIP_VOLUME_MAX, DEFAULT_CLIP_VOLUME),
		clip_muted  = file.clip_muted,
		tracks      = make([dynamic]Audio_Track, 0, len(file.tracks), allocator),
	}
	// Fresh ids start past every id in the file, so none repeats one still to be loaded.
	for part in file.parts {
		m.next_id = max(m.next_id, part.id + 1)
	}
	for track in file.tracks {
		m.next_id = max(m.next_id, track.id + 1)
		for c in track.clips {
			m.next_id = max(m.next_id, c.id + 1)
		}
	}
	taken := make(map[u64]bool, context.temp_allocator)
	fresh :: proc(m: ^Montage, taken: ^map[u64]bool, id: u64) -> u64 {
		result := id
		if result == 0 || result in taken {
			result = take_id(m)
		}
		taken[result] = true
		return result
	}

	for part in file.parts {
		if part.end_ms <= part.start_ms {
			continue
		}
		loaded := part
		loaded.id = fresh(m, &taken, part.id)
		loaded.label = strings.clone(part.label, allocator)
		loaded.speed = clamp_finite(part.speed, SPEED_MIN, SPEED_MAX, 1)
		loaded.volume = 1 if file.version < 2 else clamp_finite(part.volume, 0, PART_VOLUME_MAX, 1)
		append(&m.parts, loaded)
	}
	for track in file.tracks {
		loaded := Audio_Track {
			id     = fresh(m, &taken, track.id),
			name   = strings.clone(track.name, allocator),
			muted  = track.muted,
			volume = clamp_finite(track.volume, 0, TRACK_VOLUME_MAX, 1),
			clips  = make([dynamic]Audio_Clip, 0, len(track.clips), allocator),
		}
		for c in track.clips {
			if !(c.length_secs >= MIN_AUDIO_SECS) || c.source.serve_name == "" {
				continue
			}
			clip := c
			clip.id = fresh(m, &taken, c.id)
			clip.source = source_clone(c.source, allocator)
			clip.in_secs = non_negative(c.in_secs)
			clip.file_secs = non_negative(c.file_secs)
			clip.volume = clamp_finite(c.volume, 0, AUDIO_VOLUME_MAX, 1)
			clip.fade_in_secs = clamp_finite(c.fade_in_secs, 0, c.length_secs, 0)
			clip.fade_out_secs = clamp_finite(c.fade_out_secs, 0, c.length_secs, 0)
			fades_fit(&clip)
			clip.at_secs = audio_free_at(loaded, 0, non_negative(c.at_secs), c.length_secs)
			track_insert(&loaded, clip)
		}
		append(&m.tracks, loaded)
	}
	music := legacy_source(legacy.music)
	if file.version < 2 && music.serve_name != "" {
		length := max(total_out_secs(m^), MIN_AUDIO_SECS)
		track := Audio_Track {
			id     = take_id(m),
			name   = strings.clone("Music", allocator),
			volume = 1,
			clips  = make([dynamic]Audio_Clip, 0, 1, allocator),
		}
		append(
			&track.clips,
			Audio_Clip {
				id = take_id(m),
				source = source_clone(music, allocator),
				in_secs = non_negative(legacy.music_offset_secs),
				length_secs = length,
				volume = clamp_finite(legacy.music_volume, 0, AUDIO_VOLUME_MAX, LEGACY_MUSIC_VOLUME),
			},
		)
		append(&m.tracks, track)
	}
}

// Values that are not numbers give 0 too.
@(private = "file")
non_negative :: proc(v: f64) -> f64 {
	return v if v > 0 else 0
}

@(require_results)
montage_save :: proc(m: Montage, path: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	file := File {
		version     = FILE_VERSION,
		next_id     = m.next_id,
		title       = m.title,
		clip_volume = m.clip_volume,
		clip_muted  = m.clip_muted,
		parts       = m.parts[:],
		tracks      = m.tracks[:],
	}
	data, marshal_err := json.marshal(file, {pretty = true}, context.temp_allocator)
	if marshal_err != nil {
		return false
	}
	ok, _ := fsx.write_atomic(path, data)
	return ok
}
