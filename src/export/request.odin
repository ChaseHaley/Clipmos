#+build windows
package export

import "base:runtime"
import "core:strings"
import "clipmos:buffer"
import "clipmos:montage"

/*
A clip of [start_ms, end_ms) into `dir`: one part at 1x with its own sound, named by the time it is saved
("clip"). The request's parts and dir are allocated with `allocator`; free them with request_destroy. Its
segments are for the caller to set.
*/
clip_request :: proc(start_ms, end_ms: i64, dir: string, allocator := context.allocator) -> Request {
	parts := make([]Part, 1, allocator)
	parts[0] = {start_ms = start_ms, end_ms = end_ms, speed = 1, volume = 1}
	return {parts = parts, fallback = "clip", dir = strings.clone(dir, allocator)}
}

/*
The montage `m` into `dir`, named after its title ("montage"), with the parts whose footage `segments` still
hold (montage.part_covered) at their resolved speed and gain, the Clip Audio mute applied, and the audio of
the tracks that are not muted on the timeline of those parts: the spans of parts left out are cut out of
the clips and what follows moves up, and nothing reaches past the montage's end. A clip cut in pieces keeps
its fade in on its first piece and its fade out on its last; a piece's gain is its clip's times its
track's. `skipped` counts the parts left out. Everything in the request is allocated with `allocator`; free
it with request_destroy. Its segments are for the caller to set.
*/
montage_request :: proc(
	m: montage.Montage,
	segments: []buffer.Segment,
	dir: string,
	allocator := context.allocator,
) -> (
	req: Request,
	skipped: int,
) {
	covered := make([]bool, len(m.parts), context.temp_allocator)
	parts := make([dynamic]Part, 0, len(m.parts), allocator)
	for part, i in m.parts {
		covered[i] = montage.part_covered(part, segments)
		if !covered[i] {
			skipped += 1
			continue
		}
		append(
			&parts,
			Part {
				start_ms = part.start_ms,
				end_ms = part.end_ms,
				speed = montage.part_speed(part),
				muted = part.muted || m.clip_muted,
				volume = montage.part_gain(m, part),
			},
		)
	}
	req = Request {
		parts    = parts[:],
		audio    = montage_audio(m, covered, allocator),
		title    = strings.clone(m.title, allocator),
		fallback = "montage",
		dir      = strings.clone(dir, allocator),
	}
	return req, skipped
}

// Frees what clip_request or montage_request allocated with `allocator`.
request_destroy :: proc(req: ^Request, allocator := context.allocator) {
	delete(req.parts, allocator)
	for clip in req.audio {delete(clip.path, allocator)}
	delete(req.audio, allocator)
	delete(req.title, allocator)
	delete(req.dir, allocator)
	req^ = {}
}

// The audio clips montage_request lays under the parts `covered` keeps; the paths are cloned.
@(private)
montage_audio :: proc(m: montage.Montage, covered: []bool, allocator: runtime.Allocator) -> []Audio_Clip {
	clips := make([dynamic]Audio_Clip, allocator)
	for track in m.tracks {
		if track.muted {continue}
		for c in track.clips {
			clip_end := montage.audio_clip_end(c)
			first := len(clips)
			span_start, exported_start: f64
			for part, i in m.parts {
				span_end := span_start + montage.part_out_secs(part)
				defer span_start = span_end
				if !covered[i] {continue}
				defer exported_start += span_end - span_start
				lo, hi := max(c.at_secs, span_start), min(clip_end, span_end)
				if hi <= lo {continue}
				piece := Audio_Clip {
					path          = c.source.path,
					at_secs       = exported_start + (lo - span_start),
					in_secs       = c.in_secs + (lo - c.at_secs),
					length_secs   = hi - lo,
					volume        = montage.audio_clip_gain(track, c),
					fade_in_secs  = c.fade_in_secs if lo == c.at_secs else 0,
					fade_out_secs = c.fade_out_secs if hi == clip_end else 0,
				}
				// Neighbouring covered parts leave the clip in one piece.
				if len(clips) > first {
					last := &clips[len(clips) - 1]
					if abs(last.at_secs + last.length_secs - piece.at_secs) < 0.000_000_001 &&
					   abs(last.in_secs + last.length_secs - piece.in_secs) < 0.000_000_001 {
						last.length_secs += piece.length_secs
						last.fade_out_secs = piece.fade_out_secs
						continue
					}
				}
				append(&clips, piece)
			}
			for &piece in clips[first:] {
				piece.fade_in_secs = min(piece.fade_in_secs, piece.length_secs)
				piece.fade_out_secs = min(piece.fade_out_secs, piece.length_secs - piece.fade_in_secs)
				piece.path = strings.clone(piece.path, allocator)
			}
		}
	}
	return clips[:]
}
