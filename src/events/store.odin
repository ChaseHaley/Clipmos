package events

import "base:runtime"
import "core:encoding/json"
import "core:io"
import "core:os"
import "core:strings"
import "clipmos:fsx"

// The most events the store keeps outside kept ranges; adding beyond it drops the oldest of those.
STORE_CAP :: 2000

// Every timeline event, sorted by timestamp_ms (events with equal timestamps keep their insertion
// order), at most STORE_CAP of them outside the kept ranges. Owned and used by one thread, the UI thread.
Store :: struct {
	events:    [dynamic]Event,
	// Set by every change, cleared by a successful store_save; the UI saves (debounced) while it is set.
	changed:   bool,
	// events.json; set by store_load, owned by the store.
	path:      string,
	// The kept sessions' [start_ms, end_ms) spans (store_set_kept): their events survive pruning, Clear
	// Buffer and the cap. Not saved with the events.
	kept:      [dynamic][2]i64,
	// Owns events, every event string, path and kept.
	allocator: runtime.Allocator,
}

// Replaces the kept spans; their events are spared by store_prune_before, store_clear and the cap.
store_set_kept :: proc(s: ^Store, spans: [][2]i64) {
	if s.kept == nil {s.kept = make([dynamic][2]i64, store_allocator(s))}
	clear(&s.kept)
	append(&s.kept, ..spans)
}

// Whether `ms` lies in a kept span.
@(private)
in_kept :: proc(s: ^Store, ms: i64) -> bool {
	for span in s.kept {
		if span[0] <= ms && ms < span[1] {return true}
	}
	return false
}

// Loads the events of the JSON array at path into s, which must be zero or destroyed, and remembers path
// and the `kept` spans (see store_set_kept) for store_save. A missing, unreadable or unparsable file gives
// an empty store; elements that are not objects, have no numeric timestamp_ms or name an unknown kind are
// dropped; an element without an id gets a new one. The result is sorted and capped, and `changed` is
// false.
store_load :: proc(s: ^Store, path: string, kept: [][2]i64 = nil, allocator := context.allocator) {
	s^ = {
		events    = make([dynamic]Event, allocator),
		path      = strings.clone(path, allocator),
		kept      = make([dynamic][2]i64, allocator),
		allocator = allocator,
	}
	append(&s.kept, ..kept)

	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil {
		return
	}
	value, parse_err := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
	if parse_err != .None {
		return
	}
	array, is_array := value.(json.Array)
	if !is_array {
		return
	}
	for element in array {
		object, is_object := element.(json.Object)
		if !is_object {
			continue
		}
		e, ok := event_from_json(object)
		if !ok {
			continue
		}
		insert_sorted(s, event_clone(e, allocator))
	}
	enforce_cap(s)
	s.changed = false
}

// Writes the store to its path as a pretty-printed JSON array with fsx.write_atomic, so a crash
// mid-write never truncates the history. Clears `changed` on success; false when the store has no path
// or the write failed (the store keeps `changed` then).
@(require_results)
store_save :: proc(s: ^Store) -> bool {
	if s.path == "" {
		return false
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	text := store_to_json(s.events[:], context.temp_allocator)
	if ok, _ := fsx.write_atomic(s.path, transmute([]u8)text); !ok {
		return false
	}
	s.changed = false
	return true
}

// Adds a copy of e at its place in timestamp order (after events with the same timestamp), then drops the
// oldest events beyond STORE_CAP. An event with e's id is replaced instead, in place when the timestamp is
// the same: that is how the detector grows a kill into a multikill. The store clones e's strings, so the
// caller keeps owning e.
store_add :: proc(s: ^Store, e: Event) {
	allocator := store_allocator(s)
	s.changed = true
	for &old, i in s.events {
		if old.id != e.id {continue}
		in_place := old.timestamp_ms == e.timestamp_ms
		event_destroy(&old, allocator)
		if in_place {
			old = event_clone(e, allocator)
		} else {
			ordered_remove(&s.events, i)
			insert_sorted(s, event_clone(e, allocator))
		}
		return
	}
	insert_sorted(s, event_clone(e, allocator))
	enforce_cap(s)
}

// Adds a bookmark at timestamp_ms labelled label (BOOKMARK_LABEL when empty) on map_name (the map CS2
// reports now; "" when none). Returns the bookmark's new id, owned by the store: it stays valid until
// the event leaves the store, so clone it to keep it longer.
store_add_bookmark :: proc(s: ^Store, timestamp_ms: i64, label: string, map_name := "") -> string {
	allocator := store_allocator(s)
	e := Event {
		id           = new_id(allocator),
		timestamp_ms = timestamp_ms,
		kind         = .Bookmark,
		label        = strings.clone(label == "" ? BOOKMARK_LABEL : label, allocator),
		game         = strings.clone(GAME_MANUAL, allocator),
		map_name     = strings.clone(map_name, allocator),
		round        = -1,
	}
	insert_sorted(s, e)
	enforce_cap(s)
	s.changed = true
	return e.id
}

// Removes every event before ms (bookmarks too) outside the kept spans; called with the oldest rolling
// segment's start after pruning so the timeline never shows events older than the footage. Marks the
// store changed only when something was removed.
store_prune_before :: proc(s: ^Store, ms: i64) {
	remove_where(s, .Before, ms, 0)
}

// Removes every event outside the kept spans; called by Clear Buffer. Always marks the store changed so
// the file is rewritten.
store_clear :: proc(s: ^Store) {
	remove_where(s, .Unkept, 0, 0)
	s.changed = true
}

// Removes every event with start_ms <= timestamp_ms < end_ms; called by Delete Session with the block's
// span. The end is excluded because a block ends exactly where the next one opens: the next block's
// session_change, and every other event of the GSI packet that carried it, share that millisecond. Pass
// max(i64) as end_ms for the last block. Marks the store changed only when something was removed.
store_delete_range :: proc(s: ^Store, start_ms, end_ms: i64) {
	remove_where(s, .Range, start_ms, end_ms)
}

// Frees every event, the path and the array, and zeroes s.
store_destroy :: proc(s: ^Store) {
	allocator := store_allocator(s)
	for &e in s.events {
		event_destroy(&e, allocator)
	}
	delete(s.events)
	delete(s.kept)
	delete(s.path, allocator)
	s^ = {}
}

// The JSON text store_save writes for events, allocated with the given allocator: a pretty-printed
// array (two-space indent, as the prototype's serde_json wrote) of objects with the keys id,
// timestamp_ms, kind, label, game, map, mode, round, activity and, for kill events, kills, in that order.
// Empty map, mode and activity and a round of -1 are written as null.
store_to_json :: proc(events: []Event, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	if len(events) == 0 {
		strings.write_string(&b, "[]")
		return strings.to_string(b)
	}
	names := KIND_NAMES
	strings.write_string(&b, "[\n")
	for e, i in events {
		strings.write_string(&b, "  {\n")
		write_string_field(&b, "id", e.id, false)
		strings.write_string(&b, "    \"timestamp_ms\": ")
		strings.write_i64(&b, e.timestamp_ms)
		strings.write_string(&b, ",\n")
		write_string_field(&b, "kind", names[e.kind], false)
		write_string_field(&b, "label", e.label, false)
		write_string_field(&b, "game", e.game, false)
		write_string_field(&b, "map", e.map_name, true)
		write_string_field(&b, "mode", e.mode, true)
		strings.write_string(&b, "    \"round\": ")
		if e.round < 0 {
			strings.write_string(&b, "null")
		} else {
			strings.write_int(&b, e.round)
		}
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "    \"activity\": ")
		write_nullable(&b, e.activity)
		if e.kills > 0 {
			strings.write_string(&b, ",\n    \"kills\": ")
			strings.write_int(&b, e.kills)
		}
		strings.write_string(&b, i + 1 < len(events) ? "\n  },\n" : "\n  }\n")
	}
	strings.write_string(&b, "]")
	return strings.to_string(b)
}

// The allocator the store's memory comes from; a zero store (never loaded) uses the context allocator.
@(private)
store_allocator :: proc(s: ^Store) -> runtime.Allocator {
	if s.allocator.procedure == nil {
		s.allocator = context.allocator
	}
	return s.allocator
}

// Inserts e, whose strings the store now owns, after every event with a timestamp <= e's.
@(private)
insert_sorted :: proc(s: ^Store, e: Event) {
	if s.events.allocator.procedure == nil {
		s.events = make([dynamic]Event, store_allocator(s))
	}
	low, high := 0, len(s.events)
	for low < high {
		middle := low + (high - low) / 2
		if s.events[middle].timestamp_ms <= e.timestamp_ms {
			low = middle + 1
		} else {
			high = middle
		}
	}
	inject_at(&s.events, low, e)
}

// Drops the oldest events outside the kept spans while more than STORE_CAP of those remain.
@(private)
enforce_cap :: proc(s: ^Store) {
	unkept := 0
	for e in s.events {
		if !in_kept(s, e.timestamp_ms) {unkept += 1}
	}
	if unkept <= STORE_CAP {return}
	excess := unkept - STORE_CAP
	allocator := store_allocator(s)
	n := 0
	for &e in s.events {
		if excess > 0 && !in_kept(s, e.timestamp_ms) {
			event_destroy(&e, allocator)
			excess -= 1
			continue
		}
		s.events[n] = e
		n += 1
	}
	resize(&s.events, n)
}

// Which events remove_where removes.
@(private)
Removal :: enum {
	// Those before start_ms, outside the kept spans.
	Before,
	// Those in [start_ms, end_ms), kept or not.
	Range,
	// Every one outside the kept spans.
	Unkept,
}

// Removes the events `removal` picks, keeping the order of the rest, and marks the store changed when
// any went.
@(private)
remove_where :: proc(s: ^Store, removal: Removal, start_ms, end_ms: i64) {
	allocator := store_allocator(s)
	n := 0
	for &e in s.events {
		doomed: bool
		switch removal {
		case .Before:
			doomed = e.timestamp_ms < start_ms && !in_kept(s, e.timestamp_ms)
		case .Range:
			doomed = start_ms <= e.timestamp_ms && e.timestamp_ms < end_ms
		case .Unkept:
			doomed = !in_kept(s, e.timestamp_ms)
		}
		if doomed {
			event_destroy(&e, allocator)
			continue
		}
		s.events[n] = e
		n += 1
	}
	if n != len(s.events) {
		resize(&s.events, n)
		s.changed = true
	}
}

// Reads one events.json element. The strings point into object; the caller clones them.
@(private)
event_from_json :: proc(object: json.Object) -> (e: Event, ok: bool) {
	kind_name, has_kind := object["kind"].(json.String)
	if !has_kind {
		return {}, false
	}
	e.kind = kind_from_name(kind_name) or_return
	#partial switch timestamp in object["timestamp_ms"] {
	case json.Integer:
		e.timestamp_ms = timestamp
	case json.Float:
		e.timestamp_ms = i64(timestamp)
	case:
		return {}, false
	}
	e.id = object["id"].(json.String) or_else ""
	if e.id == "" {
		e.id = new_id(context.temp_allocator)
	}
	e.label = object["label"].(json.String) or_else ""
	e.game = object["game"].(json.String) or_else ""
	e.map_name = object["map"].(json.String) or_else ""
	e.mode = object["mode"].(json.String) or_else ""
	e.activity = object["activity"].(json.String) or_else ""
	e.round = -1
	if kills, is_count := object["kills"].(json.Integer); is_count && kills > 0 {
		e.kills = int(kills)
	}
	#partial switch round in object["round"] {
	case json.Integer:
		if round >= 0 {
			e.round = int(round)
		}
	case json.Float:
		if round >= 0 {
			e.round = int(round)
		}
	}
	return e, true
}

// Writes `    "key": "value",\n`, with null for an empty value when nullable.
@(private)
write_string_field :: proc(b: ^strings.Builder, key, value: string, nullable: bool) {
	strings.write_string(b, "    \"")
	strings.write_string(b, key)
	strings.write_string(b, "\": ")
	if nullable {
		write_nullable(b, value)
	} else {
		write_json_string(b, value)
	}
	strings.write_string(b, ",\n")
}

// Writes value as a JSON string, or null when it is empty.
@(private)
write_nullable :: proc(b: ^strings.Builder, value: string) {
	if value == "" {
		strings.write_string(b, "null")
	} else {
		write_json_string(b, value)
	}
}

// Writes value as a quoted, escaped JSON string.
@(private)
write_json_string :: proc(b: ^strings.Builder, value: string) {
	_, _ = io.write_quoted_string(strings.to_writer(b), value, '"', nil, true)
}
