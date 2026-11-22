package mpv

import "core:fmt"
import "core:strings"

// One stretch of a source file on an EDL timeline: `length` seconds from `start` seconds into `path`.
Edl_Part :: struct {
	path:          string,
	start, length: f64,
}

// The edl:// URL that plays `parts` back to back as one seamless timeline, allocated with `allocator`;
// pass it to player_load. This is how the rolling buffer's segment files and a montage's parts play as
// one video. Every path is length-prefixed, so commas, semicolons and any UTF-8 in it are safe, and the
// no_chapters header keeps mpv from making a chapter at every part.
edl_url :: proc(parts: []Edl_Part, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "edl://!no_chapters;")
	for part in parts {
		fmt.sbprintf(&b, "%%%d%%%s,start=%.6f,length=%.6f;", len(part.path), part.path, part.start, part.length)
	}
	return strings.to_string(b)
}

// The part playing at `t` seconds into the timeline of `parts`, and how many seconds into that part `t`
// is; the source file's own time there is parts[index].start + offset. A time on the boundary between two
// parts belongs to the later one; times before the timeline map to its start and times past it to the
// last part's end. Without parts the index is -1.
edl_locate :: proc(parts: []Edl_Part, t: f64) -> (index: int, offset: f64) {
	if len(parts) == 0 {return -1, 0}
	begin: f64
	for part, i in parts {
		if t < begin + part.length {return i, max(t - begin, 0)}
		begin += part.length
	}
	last := len(parts) - 1
	return last, parts[last].length
}
