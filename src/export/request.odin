#+build windows
package export

import "core:strings"
import "clipmos:buffer"

/*
A clip of [start_ms, end_ms) of `segments` (borrowed) into `dir`: one part at 1x with its own sound, named
by the time it is saved ("clip"). The request's parts and dir are allocated with `allocator`; free them with
request_destroy.
*/
clip_request :: proc(
	segments: []buffer.Segment,
	start_ms, end_ms: i64,
	dir: string,
	allocator := context.allocator,
) -> Request {
	parts := make([]Part, 1, allocator)
	parts[0] = {start_ms = start_ms, end_ms = end_ms, speed = 1, volume = 1}
	return {segments = segments, parts = parts, fallback = "clip", dir = strings.clone(dir, allocator)}
}

// Frees what a request's builder allocated with `allocator`: its parts, audio clips with their paths,
// title and dir. The segments are borrowed.
request_destroy :: proc(req: ^Request, allocator := context.allocator) {
	delete(req.parts, allocator)
	for clip in req.audio {delete(clip.path, allocator)}
	delete(req.audio, allocator)
	delete(req.title, allocator)
	delete(req.dir, allocator)
	req^ = {}
}
