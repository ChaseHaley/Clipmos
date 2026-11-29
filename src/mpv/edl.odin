package mpv

import "core:fmt"
import "core:strings"

// One stretch of a source file on an EDL timeline: `length` seconds from `start` seconds into `path`.
Edl_Part :: struct {
	path:          string,
	start, length: f64,
}

// The edl:// URL that plays `parts` back to back as one seamless timeline, allocated with `allocator`;
// pass it to player_load. Every path is length-prefixed, so commas, semicolons and any UTF-8 in it are safe,
// and the no_chapters header keeps mpv from making a chapter at every part.
edl_url :: proc(parts: []Edl_Part, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "edl://!no_chapters;")
	for part in parts {
		fmt.sbprintf(&b, "%%%d%%%s,start=%.6f,length=%.6f;", len(part.path), part.path, part.start, part.length)
	}
	return strings.to_string(b)
}
