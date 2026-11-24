package buffer

import "base:runtime"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "clipmos:fsx"

/*
A kept session: footage the user saved in the buffer to cut up later. Segments overlapping a kept range are
never pruned or cleared and do not count toward the rolling length; only deleting the session removes them.
`id` is the session's id, so the range can follow the session while it is still being played; it is
empty in the copies the recorder holds.
*/
Kept :: struct {
	id:               string,
	start_ms, end_ms: i64,
}

// Whether `segment` overlaps any kept range, and so must stay.
segment_kept :: proc(segment: Segment, kept: []Kept) -> bool {
	for k in kept {
		if segment.start_ms < k.end_ms && k.start_ms < segment.end_ms {return true}
	}
	return false
}

// The footage of `segments` overlapping a kept range: its length in seconds and its bytes.
kept_totals :: proc(segments: []Segment, kept: []Kept) -> (secs: f64, size: i64) {
	for segment in segments {
		if segment_kept(segment, kept) {
			secs += segment.duration_secs
			size += segment.size
		}
	}
	return
}

// Reads the kept sessions saved at `path` into `kept`, whose allocator owns the ids. A missing or unreadable
// file leaves it empty; entries without an id or with an empty range are dropped.
kept_load :: proc(kept: ^[dynamic]Kept, path: string) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil {return}
	file: []Kept
	if json.unmarshal(data, &file, allocator = context.temp_allocator) != nil {return}
	for k in file {
		if k.id == "" || k.end_ms <= k.start_ms {continue}
		append(kept, Kept{strings.clone(k.id, kept.allocator), k.start_ms, k.end_ms})
	}
}

// Writes the kept sessions to `path` with fsx.write_atomic.
@(require_results)
kept_save :: proc(kept: []Kept, path: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	data, marshal_err := json.marshal(kept, {pretty = true}, context.temp_allocator)
	if marshal_err != nil {return false}
	ok, _ := fsx.write_atomic(path, data)
	return ok
}

// Frees the ids and the array.
kept_destroy :: proc(kept: ^[dynamic]Kept) {
	for k in kept {delete(k.id, kept.allocator)}
	delete(kept^)
	kept^ = nil
}
