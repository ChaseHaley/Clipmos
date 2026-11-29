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
sessions_current :: proc(a: ^App) -> int {
	ms, ok := viewer_current_ms(a)
	if !ok {return len(a.sessions) - 1}
	return events.session_at(a.sessions[:], ms)
}

/*
Deletes the sessions with the given ids (unknown ids are skipped): their events go at once, their footage
on the recorder thread (without a running recorder Clipmos sees no footage, so only the events go).
Adjacent sessions are deleted as one range, so footage lying across their shared boundary goes too. Events
are removed over [start_ms, end_ms), since the next block opens at a block's end_ms with a packet whose
events share that millisecond; a range ending with the last block takes every later event with it. Only
segments lying entirely within a range are deleted (buffer.delete_range), so footage shared with a kept
neighbour stays. A clip range with a bound inside a deleted range is cleared (E18), and the marked sessions
are unmarked.
*/
sessions_delete :: proc(a: ^App, ids: []string) {
	for run in sessions_runs(a, ids) {
		first, last := a.sessions[run[0]], a.sessions[run[1]]
		start_ms, end_ms := first.start_ms, last.end_ms
		events_end := end_ms
		if run[1] == len(a.sessions) - 1 {events_end = max(i64)}
		events.store_delete_range(&a.event_store, start_ms, events_end)
		for session in a.sessions[run[0]:run[1] + 1] {
			sessions_keep(a, session.id, false)
		}
		timeline.range_clear_if_touching(&a.buf.range, start_ms, events_end)
		if !services_recorder_running(a) {continue}
		count := run[1] - run[0] + 1
		title := first.title if count == 1 else fmt.tprintf("%d sessions", count)
		a.services.deletes_pending += 1
		recorder.service_post(&a.services.recorder_service, recorder.Cmd_Delete_Range{start_ms, end_ms, title})
	}
	sessions_unmark_all(a)
}

// Whether the session `id` is kept out of the rolling buffer.
sessions_is_kept :: proc(a: ^App, id: string) -> bool {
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
sessions_keep :: proc(a: ^App, id: string, keep: bool) {
	for k, i in a.kept {
		if k.id != id {continue}
		if !keep {
			delete(k.id)
			ordered_remove(&a.kept, i)
			log.infof("released kept session %s", id)
			sessions_kept_changed(a)
		}
		return
	}
	if !keep {return}
	for session in a.sessions {
		if session.id != id {continue}
		append(&a.kept, buffer.Kept{strings.clone(id), session.start_ms, session.end_ms})
		log.infof("kept session %s (%s, %d s)", id, session.title, (session.end_ms - session.start_ms) / 1000)
		sessions_kept_changed(a)
		return
	}
}

// Saves the kept sessions and hands their ranges to the event store and the recorder.
@(private = "file")
sessions_kept_changed :: proc(a: ^App) {
	if !buffer.kept_save(a.kept[:], a.paths.kept_file) {
		notify(a, .Error, "Could not save the kept sessions")
	}
	events.store_set_kept(&a.event_store, sessions_kept_spans(a))
	if services_recorder_running(a) {
		recorder.service_post(&a.services.recorder_service, recorder.Cmd_Set_Kept{a.kept[:]})
	}
}

// The kept sessions' [start_ms, end_ms) spans, allocated with the temp allocator.
sessions_kept_spans :: proc(a: ^App) -> [][2]i64 {
	spans := make([][2]i64, len(a.kept), context.temp_allocator)
	for k, i in a.kept {spans[i] = {k.start_ms, k.end_ms}}
	return spans
}

// The rolling buffer's footage, kept sessions left out, and the kept footage's length.
sessions_rolling_totals :: proc(a: ^App) -> (secs: f64, size: i64, kept_secs: f64) {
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
sessions_runs :: proc(a: ^App, ids: []string) -> [][2]int {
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
sessions_delete_prompt :: proc(a: ^App, ids: []string) -> string {
	runs := sessions_runs(a, ids)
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
	return fmt.tprintf(
		`Delete %s and %d buffered segment%s (%s)? (Saved clips are untouched.)`,
		what,
		count,
		count == 1 ? "" : "s",
		timeline_duration_text(secs),
	)
}

// Whether the session `id` is marked for a multi-session delete.
sessions_is_marked :: proc(a: ^App, id: string) -> bool {
	return slice.contains(a.session_marks[:], id)
}

// The ids of the marked sessions, in the order they were marked; borrowed until the marks change.
sessions_marked :: proc(a: ^App) -> []string {
	return a.session_marks[:]
}

// Marks or unmarks the session `id`; the marks own their ids.
sessions_mark :: proc(a: ^App, id: string, mark: bool) {
	for marked, i in a.session_marks {
		if marked != id {continue}
		if !mark {
			delete(marked)
			ordered_remove(&a.session_marks, i)
		}
		return
	}
	if mark {append(&a.session_marks, strings.clone(id))}
}

// Clears the marks; the array keeps its capacity.
sessions_unmark_all :: proc(a: ^App) {
	for id in a.session_marks {delete(id)}
	clear(&a.session_marks)
}

// Frees the sessions and their marks.
sessions_destroy :: proc(a: ^App) {
	events.sessions_destroy(&a.sessions)
	sessions_unmark_all(a)
	delete(a.session_marks)
	a.session_marks = nil
}

// Adds a bookmark at `ms` (buffer_action_ms). The bookmark carries the map CS2 reports now.
sessions_add_bookmark :: proc(a: ^App, ms: i64) {
	clock := timeline_clock_text(ms)
	map_name := services_gsi_status(a).current_map
	events.store_add_bookmark(&a.event_store, ms, fmt.tprintf("Bookmark @ %s", clock), map_name)
	notify(a, .Success, fmt.tprintf("Bookmarked %s", clock))
}

// The buffered footage's span, from the latest snapshot; zero and `has_buffer` false without footage.
Buffer_Span :: struct {
	oldest_ms, newest_ms: i64,
	has_buffer:           bool,
}

buffer_span :: proc(a: ^App) -> Buffer_Span {
	if len(services_segments(a)) == 0 {return {}}
	snapshot := services_snapshot(a)
	return {snapshot.buffer.oldest_ms, snapshot.buffer.newest_ms, true}
}

// What a.sessions is built from besides the clock: the event store's revision and the buffer span.
Sessions_Inputs :: struct {
	revision: u64,
	span:     Buffer_Span,
}

// Whether the events or the buffer span moved since a.sessions was built.
sessions_stale :: proc(a: ^App) -> bool {
	built, ok := a.services.sessions_built.?
	return !ok || built != Sessions_Inputs{a.event_store.revision, buffer_span(a)}
}

/*
Rebuilds a.sessions from the events and the buffer span; without footage the open session ends at `now`.
The current session follows from the playhead, so nothing points into the old list.
*/
sessions_rebuild :: proc(a: ^App, now: i64) {
	span := buffer_span(a)
	a.services.sessions_built = Sessions_Inputs{a.event_store.revision, span}
	newest := span.newest_ms if span.has_buffer else now
	events.sessions_destroy(&a.sessions)
	a.sessions = events.build_sessions(a.event_store.events[:], span.oldest_ms, newest, span.has_buffer)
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
	if moved {sessions_kept_changed(a)}
}
