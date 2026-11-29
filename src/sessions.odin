package main

// The sessions the Buffer view lists, built from the events and the buffer span: which one is current,
// keeping one out of the rolling buffer, marking several and deleting them, and bookmarks.

import "core:fmt"
import "core:log"
import "core:slice"
import "core:strings"
import "clipmos:buffer"
import "clipmos:events"
import "clipmos:recorder"
import "clipmos:timeline"

// The index in a.sessions of the current session, the one owning the playhead's part of the buffer
// (events.session_at). The playhead is the remembered buffer position while previewing a clip. Without
// footage there is no playhead and the newest session is current. -1 only when there are no sessions.
services_current_session :: proc(a: ^App) -> int {
	ms, ok := viewer_current_ms(a)
	if !ok {return len(a.sessions) - 1}
	return events.session_at(a.sessions[:], ms)
}

/*
Deletes the sessions with the given ids (unknown ids are skipped): their events go at once, their footage
on the recorder thread. Adjacent sessions are deleted as one range, so footage lying across their shared
boundary goes too. Events are removed over [start_ms, end_ms), since the next block opens at a block's
end_ms with a packet whose events share that millisecond; a range ending with the last block takes every
later event with it. Only segments lying entirely within a range are deleted (buffer.delete_range), so
footage shared with a kept neighbour stays. A clip range with a bound inside a deleted range is cleared
(E18), and the marked sessions are unmarked.
*/
services_delete_sessions :: proc(a: ^App, ids: []string) {
	if !a.services.recorder_running {return}
	for run in services_session_runs(a, ids) {
		first, last := a.sessions[run[0]], a.sessions[run[1]]
		start_ms, end_ms := first.start_ms, last.end_ms
		events_end := end_ms
		if run[1] == len(a.sessions) - 1 {events_end = max(i64)}
		events.store_delete_range(&a.event_store, start_ms, events_end)
		for session in a.sessions[run[0]:run[1] + 1] {
			services_keep_session(a, session.id, false)
		}
		in_range :: proc(ms, lo, hi: i64) -> bool {return lo <= ms && ms < hi}
		if (a.buf.has_in && in_range(a.buf.in_ms, start_ms, events_end)) ||
		   (a.buf.has_out && in_range(a.buf.out_ms, start_ms, events_end)) {
			a.buf.has_in, a.buf.has_out = false, false
		}
		count := run[1] - run[0] + 1
		title := first.title if count == 1 else fmt.tprintf("%d sessions", count)
		a.services.deletes_pending += 1
		recorder.service_post(&a.services.recorder_service, recorder.Cmd_Delete_Range{start_ms, end_ms, title})
	}
	services_unmark_sessions(a)
	a.services.sessions_dirty = true
}

// Whether the session `id` is kept out of the rolling buffer.
services_session_kept :: proc(a: ^App, id: string) -> bool {
	for k in a.kept {
		if k.id == id {return true}
	}
	return false
}

/*
Keeps the session `id` out of the rolling buffer, or releases it: its footage and events are then spared
by pruning and Clear Buffer and its footage leaves the rolling total, until it is released or deleted.
Unknown sessions and unchanged states do nothing.
*/
services_keep_session :: proc(a: ^App, id: string, keep: bool) {
	for k, i in a.kept {
		if k.id != id {continue}
		if !keep {
			delete(k.id)
			ordered_remove(&a.kept, i)
			log.infof("released kept session %s", id)
			services_kept_changed(a)
		}
		return
	}
	if !keep {return}
	for session in a.sessions {
		if session.id != id {continue}
		append(&a.kept, buffer.Kept{strings.clone(id), session.start_ms, session.end_ms})
		log.infof("kept session %s (%s, %d s)", id, session.title, (session.end_ms - session.start_ms) / 1000)
		services_kept_changed(a)
		return
	}
}

// Saves the kept sessions and hands their ranges to the event store and the recorder.
@(private = "file")
services_kept_changed :: proc(a: ^App) {
	if !buffer.kept_save(a.kept[:], a.paths.kept_file) {
		notify(a, .Error, "Could not save the kept sessions")
	}
	events.store_set_kept(&a.event_store, services_kept_spans(a))
	if a.services.recorder_running {
		recorder.service_post(&a.services.recorder_service, recorder.Cmd_Set_Kept{a.kept[:]})
	}
}

// The kept sessions' [start_ms, end_ms) spans, allocated with the temp allocator.
services_kept_spans :: proc(a: ^App) -> [][2]i64 {
	spans := make([][2]i64, len(a.kept), context.temp_allocator)
	for k, i in a.kept {spans[i] = {k.start_ms, k.end_ms}}
	return spans
}

// The rolling buffer's footage, kept sessions left out, and the kept footage's length.
services_rolling_totals :: proc(a: ^App) -> (secs: f64, size: i64, kept_secs: f64) {
	snapshot := services_snapshot(a)
	if snapshot == nil {return}
	kept_size: i64
	kept_secs, kept_size = buffer.kept_totals(snapshot.buffer.segments[:], a.kept[:])
	secs = snapshot.buffer.total_duration_secs - kept_secs
	size = snapshot.buffer.total_size - kept_size
	return
}

/*
The runs of adjacent sessions among `ids`, each as the first and last index into a.sessions, oldest
first. Allocated with the temp allocator.
*/
services_session_runs :: proc(a: ^App, ids: []string) -> [][2]int {
	runs := make([dynamic][2]int, context.temp_allocator)
	for session, i in a.sessions {
		if !slice.contains(ids, session.id) {continue}
		if n := len(runs); n > 0 && runs[n - 1][1] == i - 1 {
			runs[n - 1][1] = i
		} else {
			append(&runs, [2]int{i, i})
		}
	}
	return runs[:]
}

/*
The confirmation text for deleting the sessions with the given ids: what it removes, counted with the
same rule the recorder deletes by. Allocated with the temp allocator.
*/
services_delete_sessions_prompt :: proc(a: ^App, ids: []string) -> string {
	runs := services_session_runs(a, ids)
	sessions, count := 0, 0
	secs: f64
	for run in runs {
		n, s := buffer.segments_in_range(
			services_segments(a),
			a.sessions[run[0]].start_ms,
			a.sessions[run[1]].end_ms,
		)
		sessions += run[1] - run[0] + 1
		count += n
		secs += s
	}
	what := fmt.tprintf("%d sessions", sessions)
	if sessions == 1 {what = fmt.tprintf(`session "%s"`, a.sessions[runs[0][0]].title)}
	if count == 0 {
		return fmt.tprintf(
			`Delete %s? Their footage is shared with other sessions, so only their events are removed. ` +
			`(Saved clips are untouched.)`,
			what,
		)
	}
	duration_buf: [16]u8
	return fmt.tprintf(
		`Delete %s and %d buffered segment%s (%s)? (Saved clips are untouched.)`,
		what,
		count,
		count == 1 ? "" : "s",
		timeline.format_duration(secs, duration_buf[:]),
	)
}

// Whether the session `id` is marked for a multi-session delete.
services_session_marked :: proc(a: ^App, id: string) -> bool {
	return slice.contains(a.buf.marked_sessions[:], id)
}

// Marks or unmarks the session `id`; the marks own their ids.
services_mark_session :: proc(a: ^App, id: string, mark: bool) {
	for marked, i in a.buf.marked_sessions {
		if marked != id {continue}
		if !mark {
			delete(marked)
			ordered_remove(&a.buf.marked_sessions, i)
		}
		return
	}
	if mark {append(&a.buf.marked_sessions, strings.clone(id))}
}

// Clears the marks; the array keeps its capacity.
services_unmark_sessions :: proc(a: ^App) {
	for id in a.buf.marked_sessions {delete(id)}
	clear(&a.buf.marked_sessions)
}

/*
Adds a bookmark at `ms`; a non-positive `ms` falls back to the playhead, then the newest footage, then
now (E20). The bookmark carries the map CS2 reports now.
*/
services_add_bookmark :: proc(a: ^App, ms: i64) {
	t := ms
	if t <= 0 {
		if current, ok := viewer_current_ms(a); ok {
			t = current
		} else if len(services_segments(a)) > 0 {
			t = services_snapshot(a).buffer.newest_ms
		} else {
			t = services_now_ms(a)
		}
	}
	clock_buf: [16]u8
	clock := timeline.format_clock(t, clock_buf[:])
	_ = events.store_add_bookmark(
		&a.event_store,
		t,
		fmt.tprintf("Bookmark @ %s", clock),
		a.services.gsi_status.current_map,
	)
	a.services.sessions_dirty = true
	notify(a, .Success, fmt.tprintf("Bookmarked %s", clock))
}

/*
Rebuilds a.sessions from the events and the buffer span. The current session follows from the playhead,
so nothing points into the old list.
*/
services_rebuild_sessions :: proc(a: ^App, now: i64) {
	a.services.sessions_dirty = false
	segments := services_segments(a)
	has_buffer := len(segments) > 0
	oldest, newest := i64(0), now
	if has_buffer {
		snapshot := services_snapshot(a)
		oldest, newest = snapshot.buffer.oldest_ms, snapshot.buffer.newest_ms
	}
	events.sessions_destroy(&a.sessions)
	a.sessions = events.build_sessions(a.event_store.events[:], oldest, newest, has_buffer)
	// A kept session's range follows the session while it is still being played.
	moved := false
	for &k in a.kept {
		for session in a.sessions {
			if session.id != k.id {continue}
			if session.start_ms != k.start_ms || session.end_ms != k.end_ms {
				k.start_ms, k.end_ms = session.start_ms, session.end_ms
				moved = true
			}
		}
	}
	if moved {services_kept_changed(a)}
}
