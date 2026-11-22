package montage

import "base:runtime"
import "core:encoding/json"
import "core:os"
import "core:strings"

// The shape of montage.json: every Montage field except the changed flag.
@(private = "file")
File :: struct {
	next_id:           u64,
	title:             string,
	clip_volume:       f64,
	music:             Music,
	music_volume:      f64,
	music_offset_secs: f64,
	parts:             []Part,
}

// Replaces the contents of the initialised montage m with the montage saved at path. A missing or
// unreadable file leaves m as it is. Loaded values are repaired rather than rejected: empty parts are
// dropped, missing or repeated ids get fresh ones, and speeds, volumes and the music offset are clamped.
// Whether a part's footage still exists is for the caller to check with part_covered.
montage_load :: proc(m: ^Montage, path: string) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil {
		return
	}
	file := File {
		title        = DEFAULT_TITLE,
		clip_volume  = DEFAULT_CLIP_VOLUME,
		music_volume = DEFAULT_MUSIC_VOLUME,
	}
	if json.unmarshal(data, &file, allocator = context.temp_allocator) != nil {
		return
	}

	allocator := m.parts.allocator
	montage_destroy(m)
	m^ = Montage {
		parts             = make([dynamic]Part, 0, len(file.parts), allocator),
		next_id           = max(file.next_id, 1),
		title             = strings.clone(file.title, allocator),
		clip_volume       = clamp_finite(file.clip_volume, 0, CLIP_VOLUME_MAX, DEFAULT_CLIP_VOLUME),
		music_volume      = clamp_finite(file.music_volume, 0, MUSIC_VOLUME_MAX, DEFAULT_MUSIC_VOLUME),
		music_offset_secs = file.music_offset_secs if file.music_offset_secs > 0 else 0,
	}
	if file.music.path != "" {
		m.music = Music {
			path       = strings.clone(file.music.path, allocator),
			filename   = strings.clone(file.music.filename, allocator),
			serve_name = strings.clone(file.music.serve_name, allocator),
		}
	}
	for part in file.parts {
		if part.id >= m.next_id {
			m.next_id = part.id + 1
		}
	}
	for part in file.parts {
		if part.end_ms <= part.start_ms {
			continue
		}
		loaded := part
		if _, taken := find_part(m^, loaded.id); taken || loaded.id == 0 {
			loaded.id = take_id(m)
		}
		loaded.label = strings.clone(part.label, allocator)
		loaded.speed = clamp_finite(part.speed, SPEED_MIN, SPEED_MAX, 1)
		append(&m.parts, loaded)
	}
}

// Writes the montage to path atomically (a temporary file renamed over the old one), creating the
// directory if needed, and clears m.changed on success.
@(require_results)
montage_save :: proc(m: ^Montage, path: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	file := File {
		next_id           = m.next_id,
		title             = m.title,
		clip_volume       = m.clip_volume,
		music             = m.music,
		music_volume      = m.music_volume,
		music_offset_secs = m.music_offset_secs,
		parts             = m.parts[:],
	}
	data, marshal_err := json.marshal(file, {pretty = true}, context.temp_allocator)
	if marshal_err != nil {
		return false
	}
	// The directory usually exists already, which make_directory_all reports as an error; a real failure
	// shows up when the file is written.
	_ = os.make_directory_all(os.dir(path))
	temp_path := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	if os.write_entire_file(temp_path, data) != nil {
		_ = os.remove(temp_path)
		return false
	}
	if os.rename(temp_path, path) != nil {
		_ = os.remove(temp_path)
		return false
	}
	m.changed = false
	return true
}
