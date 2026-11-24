package buffer

import "core:os"

/*
Deletes the oldest segments until the buffer's rolling footage is at most `rolling_minutes` (at least 1).
Footage overlapping a `kept` range neither counts nor goes. Otherwise segments are only ever deleted from
the front, so the rolling footage never gets a hole: pruning stops at the first unkept segment that is
within the cap, active, the newest, or cannot be deleted (an export or the player may hold it open).
Returns the start of the oldest unkept segment left, which the caller prunes timeline events before
(sparing kept ranges); `has` is false when the buffer is empty.
*/
prune :: proc(
	dir: string,
	rolling_minutes: int,
	cache: ^Probe_Cache,
	obs_recording: bool,
	now_ms: i64,
	kept: []Kept = nil,
) -> (
	oldest_ms: i64,
	has: bool,
) {
	summary := scan(dir, cache, obs_recording, now_ms)
	defer summary_destroy(&summary)
	count := len(summary.segments)
	if count == 0 {return 0, false}
	max_secs := f64(max(rolling_minutes, 1) * 60)
	kept_secs, _ := kept_totals(summary.segments[:], kept)
	remaining := summary.total_duration_secs - kept_secs

	// The newest segment is never deleted, so the walk covers only the ones before it.
	for segment in summary.segments[:count - 1] {
		if segment_kept(segment, kept) {continue}
		if remaining <= max_secs || segment.is_active || os.remove(segment.path) != nil {
			return segment.start_ms, true
		}
		remaining -= segment.duration_secs
	}
	return summary.segments[count - 1].start_ms, true
}

// Deletes every segment except the active one and those overlapping a `kept` range, and returns how many
// files were deleted. A file that cannot be deleted is skipped.
clear :: proc(
	dir: string,
	cache: ^Probe_Cache,
	obs_recording: bool,
	now_ms: i64,
	kept: []Kept = nil,
) -> (
	deleted: int,
) {
	summary := scan(dir, cache, obs_recording, now_ms)
	defer summary_destroy(&summary)
	for segment in summary.segments {
		if segment.is_active || segment_kept(segment, kept) {continue}
		if os.remove(segment.path) == nil {deleted += 1}
	}
	return deleted
}

// How far a segment may reach past either end of a deleted range and still go with it: segment times
// come from file times and probed durations, which are off from the session's event times by a little.
RANGE_SLACK_MS :: 2000

/*
Deletes the segments segment_in_range accepts for [start_ms, end_ms] and returns how many files were
deleted. A segment that reaches further into a neighbouring session holds that session's footage too,
so it is kept. A file that cannot be deleted is skipped.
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
		if segment_in_range(segment, start_ms, end_ms) && os.remove(segment.path) == nil {deleted += 1}
	}
	return deleted
}

// How many of `segments` delete_range would delete for [start_ms, end_ms], and their footage in seconds,
// so the UI can say what a delete removes before it asks.
segments_in_range :: proc(segments: []Segment, start_ms, end_ms: i64) -> (count: int, secs: f64) {
	for segment in segments {
		if segment_in_range(segment, start_ms, end_ms) {
			count += 1
			secs += segment.duration_secs
		}
	}
	return
}

// Whether a delete of [start_ms, end_ms] takes `segment`: it is not active and lies entirely within the
// range widened by RANGE_SLACK_MS on both sides.
segment_in_range :: proc(segment: Segment, start_ms, end_ms: i64) -> bool {
	if segment.is_active {return false}
	return start_ms - RANGE_SLACK_MS <= segment.start_ms && segment.end_ms <= end_ms + RANGE_SLACK_MS
}
