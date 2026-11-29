package events

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"

// Rewrites the kill events recorded before kill chains (kill kinds with kills == 0) into the form the
// detector emits now, so their rounds tally right and their multikills are rapid ones. Those events are one
// per kill packet: a single-kill kind, or a 2K to ACE when the round's or the chain's count reached that
// tier. Replayed in time order, each stands for one kill, or for the kills its tier adds to the round's
// count so far. Kills at most window_ms apart form a chain (the current setting: the one in force then is
// unknown), which a death, a round_start or a change of map or mode ends. A chain becomes its first event,
// keeping its id and time, with the chain's kind, label and kills; its other events go. Events that already
// carry kills stay as they are and end any chain, so running it again changes nothing. Marks the store
// changed when it rewrote anything.
store_migrate_kills :: proc(s: ^Store, window_ms: i64) {
	allocator := store_allocator(s)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	drop := make([]bool, len(s.events), context.temp_allocator)
	chain := Old_Kill_Chain {
		members = make([dynamic]int, context.temp_allocator),
	}
	round_kills := 0
	map_name, mode: string
	migrated := false
	for i in 0 ..< len(s.events) {
		e := s.events[i]
		if e.kind == .Bookmark {continue}
		if e.kind == .Session_Change || e.map_name != map_name || e.mode != mode {
			old_chain_close(s, &chain, drop)
			round_kills = 0
			map_name, mode = e.map_name, e.mode
		}
		#partial switch e.kind {
		case .Round_Start:
			old_chain_close(s, &chain, drop)
			round_kills = 0
		case .Death:
			old_chain_close(s, &chain, drop)
		}
		if !kind_is_kill(e.kind) {continue}
		if e.kills > 0 {
			old_chain_close(s, &chain, drop)
			round_kills += e.kills
			continue
		}
		migrated = true
		if len(chain.members) > 0 && e.timestamp_ms - chain.last_ms > window_ms {
			old_chain_close(s, &chain, drop)
		}
		tier := 0
		#partial switch e.kind {
		case .Multikill_5k:
			tier = 5
		case .Multikill_4k:
			tier = 4
		case .Multikill_3k:
			tier = 3
		case .Multikill_2k:
			tier = 2
		}
		added := max(1, tier - max(chain.kills, round_kills))
		append(&chain.members, i)
		chain.kills += added
		chain.last_ms = e.timestamp_ms
		round_kills += added
	}
	old_chain_close(s, &chain, drop)
	if !migrated {return}

	n := 0
	for &e, i in s.events {
		if drop[i] {
			event_destroy(&e, allocator)
			continue
		}
		s.events[n] = e
		n += 1
	}
	resize(&s.events, n)
	s.changed = true
}

// The old kill events of one chain, as store_migrate_kills gathers them.
@(private = "file")
Old_Kill_Chain :: struct {
	// Indices into the store's events, oldest first.
	members: [dynamic]int,
	kills:   int,
	last_ms: i64,
}

// Rewrites the chain's first event to stand for the whole chain, marks the others in `drop`, and empties
// the chain.
@(private = "file")
old_chain_close :: proc(s: ^Store, chain: ^Old_Kill_Chain, drop: []bool) {
	if len(chain.members) == 0 {return}
	defer {
		clear(&chain.members)
		chain.kills = 0
	}
	first := &s.events[chain.members[0]]
	if c, _ := kind_category(first.kind); chain.kills == 1 && c == .Kills {
		first.kills = 1
		return
	}
	// The newest event's tags describe the chain's last kill, as the detector's label does.
	extras := old_label_extras(s.events[chain.members[len(chain.members) - 1]].label, chain.kills)
	kind: Kind
	base: string
	if chain.kills >= 2 {
		kind, base = multikill(chain.kills)
	} else {
		kind, base = single_kill_from_tags(extras)
	}
	label := base
	if len(extras) > 0 {
		label = fmt.tprintf("%s (%s)", base, strings.join(extras, " · ", context.temp_allocator))
	}
	allocator := store_allocator(s)
	delete(first.label, allocator)
	first.label = strings.clone(label, allocator)
	first.kind = kind
	first.kills = chain.kills
	for i in chain.members[1:] {drop[i] = true}
}

// The tags in an old kill label's parentheses ("2K Double (AWP · Rapid)"), temp-allocated, without the
// Rapid tag, and without Eco for a chain under three kills, as the detector tags only those.
@(private = "file")
old_label_extras :: proc(label: string, kills: int) -> []string {
	open := strings.index(label, " (")
	if open < 0 || !strings.has_suffix(label, ")") {return nil}
	inner := label[open + 2:len(label) - 1]
	extras := make([dynamic]string, context.temp_allocator)
	for tag in strings.split_iterator(&inner, " · ") {
		if tag == "Rapid" || (tag == "Eco" && kills < 3) {continue}
		append(&extras, tag)
	}
	return extras[:]
}

// The single-kill kind and label base for a kill with these tags, in the detector's order.
@(private = "file")
single_kill_from_tags :: proc(extras: []string) -> (Kind, string) {
	switch {
	case slice.contains(extras, "Knife"):
		return .Knife_Kill, "Knife Kill"
	case slice.contains(extras, "Zeus"):
		return .Zeus_Kill, "Zeus Kill"
	case slice.contains(extras, "Blind"):
		return .Blind_Kill, "Blind Kill"
	case slice.contains(extras, "Smoke"):
		return .Smoke_Kill, "Smoke Kill"
	case slice.contains(extras, "HS"), slice.contains(extras, "Juan Deag"):
		return .Headshot, "Headshot Kill"
	}
	return .Kill, "Kill"
}
