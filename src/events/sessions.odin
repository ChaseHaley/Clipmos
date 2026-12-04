package events

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"

// How far before the oldest buffered footage and after the newest an event still shows (bookmarks
// always show). The tail keeps events of the segment being recorded, whose end the scan only reports
// every few seconds.
VISIBLE_BEFORE_MS :: 5_000
VISIBLE_AFTER_MS :: 60_000

// How long a round block lasts past its round_end event when no later round_start ends it, so the
// kill feed and MVP moment stay inside the round.
ROUND_END_TAIL_MS :: 4_000

// The CS2 mode whose blocks never get rounds: deathmatch respawns without round phases.
DEATHMATCH_MODE :: "deathmatch"

// How long a game block lasts past its last event. A competitive game emits round events every couple of
// minutes, so a longer silence means the game is over even when no marker said so (Clipmos was not
// listening, or the menu went unseen); without the cap the block would swallow everything recorded after.
SESSION_IDLE_TAIL_MS :: 5 * 60_000

// The bomb's best moment in a round: a defuse outranks a plant.
Round_Bomb :: enum {
	None,
	Planted,
	Defused,
}

// The event kind a round's best moment stands for, whose glyph, colour and tag show it: its multikill once
// its kills reach two, else its bomb defuse or plant; `ok` is false when it has neither.
round_best_kind :: proc(round: Round_Block) -> (kind: Kind, ok: bool) {
	if round.kills >= 2 {return multikill_kind(round.kills), true}
	switch round.bomb {
	case .None:
		return {}, false
	case .Planted:
		return .Bomb_Planted, true
	case .Defused:
		return .Bomb_Defused, true
	}
	return {}, false
}

// One round of a session block: from its round_start to the next round_start (or round_end plus
// ROUND_END_TAIL_MS, or the session's end).
Round_Block :: struct {
	// 1-based; can repeat (a reconnect, a warmup restart), so the UI keys tiles by start_ms.
	round_num: int,
	start_ms:  i64,
	end_ms:    i64,
	bomb:      Round_Bomb,
	// The local player's kills in the round: the sum of its kill events' kills (one per kill chain).
	kills:     int,
	// Whether the local player's team won the round, from its round_end label.
	outcome:   Round_Outcome,
}

// A round's result for the local player; Unknown before the round ends or when the packet did not say.
Round_Outcome :: enum {
	Unknown,
	Won,
	Lost,
}

// One entry of the Buffer view's session list: a stretch on one map and mode, or in the main menu.
Session_Block :: struct {
	// The opening session_change event's id, or "auto-<map>-<ts>" for an implicit block. Allocated with
	// the sessions' allocator, as are title and subtitle.
	id:         string,
	// The map, or "Main Menu".
	title:      string,
	// The mode upper-cased, "CS2" without a mode, or "Lobby" in the menu.
	subtitle:   string,
	is_menu:    bool,
	start_ms:   i64,
	end_ms:     i64,
	rounds:     [dynamic]Round_Block,
	// True when the block has no rounds (menu, deathmatch, practice): the UI shows continuous mode.
	continuous: bool,
}

// Whether e shows on the timeline for a buffer spanning oldest_ms..newest_ms: bookmarks always do, other
// events within VISIBLE_BEFORE_MS before and VISIBLE_AFTER_MS after it, and every event when there is no
// buffer.
event_visible :: proc(e: Event, oldest_ms, newest_ms: i64, has_buffer: bool) -> bool {
	if !has_buffer || e.kind == .Bookmark {
		return true
	}
	return oldest_ms - VISIBLE_BEFORE_MS <= e.timestamp_ms && e.timestamp_ms <= newest_ms + VISIBLE_AFTER_MS
}

// Derives the session list from the visible events (see event_visible) in timestamp order.
// oldest_ms/newest_ms are the buffer's span when has_buffer; otherwise oldest_ms is ignored and newest_ms
// must be the current time. Open blocks and rounds end at newest_ms.
// - A session_change opens a block titled by its map with the upper-cased mode as subtitle ("CS2"
//   without one), or "Main Menu"/"Lobby" when its label is MAIN_MENU_LABEL. A marker with the same title
//   and subtitle as the current block (an alt-tab duplicate) extends it; otherwise it closes the current
//   block at its timestamp. Re-entering a map after the menu therefore makes a new block.
// - An event on a map before any block (its marker left the buffer) opens an implicit block starting at
//   the buffer's oldest footage (the event's time without a buffer, or after a session_end).
// - An event whose map or mode differs from the current block's (its session_change was lost, or left
//   the store) closes that block and opens an implicit one at its time, so one game's events never
//   extend another game's or the menu's block. Bookmarks never do: they carry the map of when they
//   were made, not of where they were placed.
// - Other events feed the current block's rounds; events before any block without a map belong to none.
// - A session_end closes the current block at its timestamp, and events belong to none until a marker or
//   an event on a map opens the next block. Delete Session leaves one where the deleted sessions began, so
//   the blocks on either side stay apart: the menus before and after a deleted game never merge into one,
//   and the block before a deleted last session does not run on over its footage.
// - Rounds never form in menu blocks or from deathmatch events: round_start opens round map.round + 1
//   (the count + 1 when unknown) and ends the previous round; round_end ends the last round
//   ROUND_END_TAIL_MS later; kill events add their kills to the round's tally, and bomb plants and defuses
//   raise its bomb (round_best_kind).
// Warmup makes no rounds because the detector emits no round phase events during warmup.
// Everything is allocated with the given allocator; free it with sessions_destroy.
build_sessions :: proc(
	events: []Event,
	oldest_ms, newest_ms: i64,
	has_buffer: bool,
	allocator := context.allocator,
) -> [dynamic]Session_Block {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = context.temp_allocator == allocator)

	visible := make([dynamic]Event, 0, len(events), context.temp_allocator)
	for e in events {
		if event_visible(e, oldest_ms, newest_ms, has_buffer) {
			append(&visible, e)
		}
	}
	slice.stable_sort_by(visible[:], proc(a, b: Event) -> bool {return a.timestamp_ms < b.timestamp_ms})

	oldest := has_buffer ? oldest_ms : 0
	newest := newest_ms
	sessions := make([dynamic]Session_Block, allocator)
	// Whether the last block takes the next events; a session_end closes it.
	open := false
	// A session_end came before any block, so the first block's footage does not reach back past it.
	ended := false
	for e in visible {
		current: ^Session_Block
		if open {
			current = &sessions[len(sessions) - 1]
		}
		if e.kind == .Session_End {
			if current != nil {current.end_ms = e.timestamp_ms}
			open, ended = false, true
			continue
		}
		if e.kind == .Session_Change {
			is_menu := e.label == MAIN_MENU_LABEL
			title, subtitle: string
			if is_menu {
				title, subtitle = MAIN_MENU_LABEL, "Lobby"
			} else {
				title = e.map_name != "" ? e.map_name : e.label
				subtitle = mode_subtitle(e.mode, context.temp_allocator)
			}
			if current != nil && current.title == title && current.subtitle == subtitle {
				current.end_ms = newest
				continue
			}
			if current != nil {
				current.end_ms = e.timestamp_ms
			}
			append(
				&sessions,
				Session_Block {
					id = strings.clone(e.id, allocator),
					title = strings.clone(title, allocator),
					subtitle = strings.clone(subtitle, allocator),
					is_menu = is_menu,
					start_ms = e.timestamp_ms,
					end_ms = newest,
					rounds = make([dynamic]Round_Block, allocator),
				},
			)
			open = true
			continue
		}
		if current != nil && e.kind != .Bookmark && e.map_name != "" && !block_is_on(current^, e) {
			current.end_ms = e.timestamp_ms
			current = nil
		}
		if current == nil {
			if e.map_name == "" {
				continue
			}
			// Only the first block reaches back to the oldest footage; a later one starts at its event.
			start := e.timestamp_ms
			if len(sessions) == 0 && !ended && oldest != 0 {start = oldest}
			append(
				&sessions,
				Session_Block {
					id = fmt.aprintf("auto-%s-%d", e.map_name, e.timestamp_ms, allocator = allocator),
					title = strings.clone(e.map_name, allocator),
					subtitle = mode_subtitle(e.mode, allocator),
					start_ms = start,
					end_ms = newest,
					rounds = make([dynamic]Round_Block, allocator),
				},
			)
			open = true
			current = &sessions[len(sessions) - 1]
		}
		feed_round(current, e, newest)
	}
	for &block in sessions {
		if !block.is_menu {cap_idle_tail(&block, visible[:])}
		block.continuous = len(block.rounds) == 0
	}
	return sessions
}

@(private)
block_is_on :: proc(block: Session_Block, e: Event) -> bool {
	if block.is_menu || block.title != e.map_name {return false}
	return block.subtitle == mode_subtitle(e.mode, context.temp_allocator)
}

@(private)
cap_idle_tail :: proc(block: ^Session_Block, visible: []Event) {
	last := block.start_ms
	for e in visible {
		if e.timestamp_ms >= block.end_ms {break}
		if e.timestamp_ms >= block.start_ms {last = e.timestamp_ms}
	}
	block.end_ms = min(block.end_ms, last + SESSION_IDLE_TAIL_MS)
	for &round in block.rounds {
		round.end_ms = min(round.end_ms, block.end_ms)
	}
}

// The index of the session that owns time ms: the one whose [start_ms, end_ms) holds it, else the nearest
// one, so a gap between games belongs to the closer side (the earlier on a tie). -1 when there are none.
session_at :: proc(sessions: []Session_Block, ms: i64) -> int {
	nearest, nearest_gap := -1, max(i64)
	for session, i in sessions {
		if session.start_ms <= ms && ms < session.end_ms {return i}
		gap := session.start_ms - ms if ms < session.start_ms else ms - session.end_ms
		if gap < nearest_gap {nearest, nearest_gap = i, gap}
	}
	return nearest
}

sessions_destroy :: proc(s: ^[dynamic]Session_Block) {
	allocator := s.allocator
	for &block in s^ {
		delete(block.id, allocator)
		delete(block.title, allocator)
		delete(block.subtitle, allocator)
		delete(block.rounds)
	}
	delete(s^)
	s^ = nil
}

@(private)
mode_subtitle :: proc(mode: string, allocator: runtime.Allocator) -> string {
	if mode == "" {
		return strings.clone("CS2", allocator)
	}
	return strings.to_upper(mode, allocator)
}

@(private)
feed_round :: proc(block: ^Session_Block, e: Event, newest_ms: i64) {
	if block.is_menu || e.mode == DEATHMATCH_MODE {
		return
	}
	if e.kind == .Round_Start {
		number := e.round >= 0 ? e.round + 1 : len(block.rounds) + 1
		if len(block.rounds) > 0 {
			block.rounds[len(block.rounds) - 1].end_ms = e.timestamp_ms
		}
		append(&block.rounds, Round_Block{round_num = number, start_ms = e.timestamp_ms, end_ms = newest_ms})
		return
	}
	if len(block.rounds) == 0 {
		return
	}
	round := &block.rounds[len(block.rounds) - 1]
	#partial switch e.kind {
	case .Round_End:
		round.end_ms = e.timestamp_ms + ROUND_END_TAIL_MS
		switch e.label {
		case ROUND_WON_LABEL:
			round.outcome = .Won
		case ROUND_LOST_LABEL:
			round.outcome = .Lost
		}
	case .Bomb_Defused:
		round.bomb = .Defused
	case .Bomb_Planted:
		round.bomb = max(round.bomb, Round_Bomb.Planted)
	case:
		if kind_is_kill(e.kind) {round.kills += e.kills}
	}
}
