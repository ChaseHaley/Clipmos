package buffer

import "core:os"

/*
Deletes the oldest segments until the buffer holds at most `rolling_minutes` (at least 1) of footage.
Segments are only ever deleted from the front, so the buffer never gets a hole: pruning stops at the
first segment that is within the cap, active, the newest, or cannot be deleted (an export or the player
may hold it open). Returns the start of the oldest segment left, which the caller prunes timeline events
before; `has` is false when the buffer is empty.
*/
prune :: proc(
	dir: string,
	rolling_minutes: int,
	cache: ^Probe_Cache,
	obs_recording: bool,
	now_ms: i64,
) -> (
	oldest_ms: i64,
	has: bool,
) {
	summary := scan(dir, cache, obs_recording, now_ms)
	defer summary_destroy(&summary)
	count := len(summary.segments)
	if count == 0 {return 0, false}
	max_secs := f64(max(rolling_minutes, 1) * 60)
	if summary.total_duration_secs <= max_secs || count <= 1 {return summary.oldest_ms, true}

	remaining := summary.total_duration_secs
	// The newest segment is never deleted, so the walk covers only the ones before it.
	for segment in summary.segments[:count - 1] {
		if remaining <= max_secs || segment.is_active || os.remove(segment.path) != nil {
			return segment.start_ms, true
		}
		remaining -= segment.duration_secs
	}
	return summary.segments[count - 1].start_ms, true
}

// Deletes every segment except the active one and returns how many files were deleted. A file that
// cannot be deleted is skipped.
clear :: proc(dir: string, cache: ^Probe_Cache, obs_recording: bool, now_ms: i64) -> (deleted: int) {
	summary := scan(dir, cache, obs_recording, now_ms)
	defer summary_destroy(&summary)
	for segment in summary.segments {
		if !segment.is_active && os.remove(segment.path) == nil {deleted += 1}
	}
	return deleted
}

/*
Deletes the segments whose midpoint lies in [start_ms, end_ms], bounds included, except the active one,
and returns how many files were deleted. A file that cannot be deleted is skipped.
*/
delete_range :: proc(
	dir: string,
	cache: ^Probe_Cache,
	obs_recording: bool,
	start_ms, end_ms, now_ms: i64,
) -> (
	deleted: int,
) {
	summary := scan(dir, cache, obs_recording, now_ms)
	defer summary_destroy(&summary)
	for segment in summary.segments {
		if segment.is_active {continue}
		mid := segment.start_ms + (segment.end_ms - segment.start_ms) / 2
		if start_ms <= mid && mid <= end_ms && os.remove(segment.path) == nil {deleted += 1}
	}
	return deleted
}
