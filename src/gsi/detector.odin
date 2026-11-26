package gsi

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:encoding/uuid"
import "core:fmt"
import "core:strings"
import "clipmos:events"

// Where the local player was on the last packet: nowhere yet (app just started), the main menu, or a map.
@(private)
Location :: enum {
	Unknown,
	Main_Menu,
	On_Map,
}

// The detector remembers the last packet's counters and transitions so that each packet emits only what
// changed. Every counter starts absent: the first observation only baselines it, so starting the app in
// the middle of a match never replays old kills. The zero value is ready to use; the first
// detector_process call binds the detector to the context allocator, which owns its strings and the kill
// chain until detector_destroy.
Detector :: struct {
	round_kills:       Maybe(i64),
	round_killhs:      Maybe(i64),
	deaths:            Maybe(i64),
	mvps:              Maybe(i64),
	// The effective round phase ("warmup" while the map is in warmup) and the bomb state of the last
	// packet; absent is a value of its own.
	round_phase:       Maybe(string),
	bomb_state:        Maybe(string),
	location:          Location,
	location_map:      string,
	location_mode:     Maybe(string),
	// The current kill chain: its kills' timestamps, oldest first, and the id of the one event that stands
	// for it ("" before that event), a single kill that each chained kill replaces with the next multikill.
	recent_kill_times: [dynamic]i64,
	chain_id:          string,
	// The local player's latest round_totaldmg this round, so a player who dies before the round ends
	// still gets the 300+ DMG event when the round is over.
	round_damage:      i64,
	allocator:         runtime.Allocator,
}

// What one packet says, read once. Local-only values are absent (nil) when the packet describes another
// player, so spectating a teammate never produces their kills.
@(private)
Packet :: struct {
	map_name:     Maybe(string),
	mode:         Maybe(string),
	map_round:    Maybe(i64),
	map_phase:    Maybe(string),
	activity:     Maybe(string),
	phase:        Maybe(string),
	bomb:         Maybe(string),
	win_team:     Maybe(string),
	team:         Maybe(string),
	round_kills:  Maybe(i64),
	round_killhs: Maybe(i64),
	health:       Maybe(i64),
	deaths:       Maybe(i64),
	mvps:         Maybe(i64),
	totaldmg:     Maybe(i64),
	flashed:      i64,
	smoked:       i64,
	equip_value:  i64,
	weapon_name:  string,
	weapon_type:  string,
}

// Frees the detector's state and returns it to the zero value.
detector_destroy :: proc(d: ^Detector) {
	context.allocator = d.allocator
	if d.allocator.procedure != nil {
		maybe_delete(d.round_phase)
		maybe_delete(d.bomb_state)
		maybe_delete(d.location_mode)
		delete(d.location_map)
		delete(d.recent_kill_times)
		delete(d.chain_id)
	}
	d^ = {}
}

// Parses a GSI body the way the detector expects it: strict JSON, with integers kept as json.Integer
// so counters read exactly. The value is allocated with `allocator`; free it with json.destroy_value.
@(require_results)
payload_parse :: proc(body: string, allocator := context.allocator) -> (payload: json.Value, ok: bool) {
	value, err := json.parse_string(body, .JSON, parse_integers = true, allocator = allocator)
	if err != .None {
		json.destroy_value(value, allocator)
		return nil, false
	}
	return value, true
}

// Feeds one GSI payload (parsed with integers as json.Integer, see payload_parse) to the detector and
// appends the events it causes to `out`, in the order session, round (start/end, low HP, 300+ DMG), kill,
// death, MVP, bomb. The events of one packet share `now_ms`, except a multikill, which is timed at its
// first kill and reuses its chain's id to replace the chain's earlier event. `window_ms` is the multikill
// chain window (callers floor it at 3000). Event strings are allocated with `allocator`; free them with
// events.event_destroy.
detector_process :: proc(
	d: ^Detector,
	payload: json.Value,
	now_ms: i64,
	window_ms: i64,
	out: ^[dynamic]events.Event,
	allocator := context.allocator,
) {
	if d.allocator.procedure == nil {
		d.allocator = context.allocator
		d.recent_kill_times = make([dynamic]i64, d.allocator)
	}
	p := read_packet(payload)
	emitter := Emitter{out = out, packet = &p, now_ms = now_ms, allocator = allocator}

	detect_location(d, &emitter)
	detect_round_phase(d, &emitter)
	detect_kills(d, &emitter, window_ms)

	if curr, ok := p.deaths.?; ok {
		if prev, had := d.deaths.?; had && curr > prev {
			chain_reset(d)
			emit(&emitter, .Death, "Death")
		}
		d.deaths = curr
	}
	if curr, ok := p.mvps.?; ok {
		if prev, had := d.mvps.?; had && curr > prev {
			emit(&emitter, .Mvp, "Round MVP")
		}
		d.mvps = curr
	}
	if !maybe_equal(d.bomb_state, p.bomb) {
		switch p.bomb.? or_else "" {
		case "planted":
			emit(&emitter, .Bomb_Planted, "Bomb Planted")
		case "defused":
			emit(&emitter, .Bomb_Defused, "Bomb Defused")
		case "exploded":
			emit(&emitter, .Bomb_Exploded, "Bomb Exploded")
		}
		maybe_replace(d, &d.bomb_state, p.bomb)
	}
}

// A location change emits a session marker: "Main Menu", or "{mode} · {map}" with "match" for a missing
// mode. The menu at start-up is marked too: Clipmos may start while the player sits in the menu between two
// games on the same map and mode, and without the marker the two games merge into one session. ESC,
// alt-tab, chat and the scoreboard keep the map, so they never emit one.
@(private)
detect_location :: proc(d: ^Detector, e: ^Emitter) {
	p := e.packet
	name, on_map := p.map_name.?
	loc: Location = on_map ? .On_Map : .Main_Menu
	changed := loc != d.location
	if !changed && on_map {
		changed = name != d.location_map || !maybe_equal(d.location_mode, p.mode)
	}
	if !changed {return}

	if loc == .On_Map {
		emit(e, .Session_Change, fmt.tprintf("%s · %s", p.mode.? or_else "match", name))
	} else {
		emit(e, .Session_Change, "Main Menu")
	}
	chain_reset(d)
	d.round_damage = 0
	d.location = loc
	delete(d.location_map, d.allocator)
	d.location_map = on_map ? strings.clone(name, d.allocator) : ""
	maybe_replace(d, &d.location_mode, on_map ? p.mode : nil)
}

// Round transitions. While the map is in warmup the effective phase is "warmup", so warmup never emits
// round_start/round_end (and so never makes round blocks), and the first real phase after warmup is a
// transition again.
@(private)
detect_round_phase :: proc(d: ^Detector, e: ^Emitter) {
	p := e.packet
	phase := p.phase
	if (p.map_phase.? or_else "") == "warmup" {
		phase = "warmup"
	}
	changed := !maybe_equal(d.round_phase, phase)
	phase_text := phase.? or_else ""
	if changed && (phase_text == "freezetime" || phase_text == "live") {
		chain_reset(d)
		d.round_damage = 0
	}
	if dmg, ok := p.totaldmg.?; ok {
		d.round_damage = dmg
	}
	if changed {
		switch phase_text {
		case "live":
			emit(e, .Round_Start, "Round Start")
		case "over":
			hp, has_hp := p.health.?
			team, has_team := p.team.?
			win, has_win := p.win_team.?
			label := events.ROUND_OVER_LABEL
			if has_team && has_win {
				label = events.ROUND_WON_LABEL if strings.equal_fold(team, win) else events.ROUND_LOST_LABEL
			}
			emit(e, .Round_End, label)
			if has_hp && has_team && has_win && hp > 0 && hp <= 15 && strings.equal_fold(team, win) {
				emit(e, .Low_Hp_Clutch, fmt.tprintf("Survived at %d HP!", hp))
			}
			if d.round_damage >= 300 {
				emit(e, .High_Dmg, fmt.tprintf("%d DMG Round", d.round_damage))
			}
		}
		maybe_replace(d, &d.round_phase, phase)
	}
}

// Kills: one event per packet that raised the local round_kills. Kills at most window_ms apart form a
// chain, which a death, a new round or a new location also ends. The chain is one event: its first kill's
// single-kill event, replaced (same id, same time) by a 2K to ACE as more kills join. Kills of a round
// spread over several chains are a round's tally, not an event.
@(private)
detect_kills :: proc(d: ^Detector, e: ^Emitter, window_ms: i64) {
	p := e.packet
	defer {
		if k, ok := p.round_kills.?; ok {d.round_kills = k}
		if hs, ok := p.round_killhs.?; ok {d.round_killhs = hs}
	}
	curr_k, has_curr := p.round_kills.?
	prev_k, has_prev := d.round_kills.?
	if !has_curr || !has_prev {return}
	if curr_k <= prev_k {
		// Zero, or a drop to a non-zero count because the round's zero packet was missed: a new round.
		if curr_k == 0 || curr_k < prev_k {chain_reset(d)}
		return
	}

	is_hs := false
	if hs, ok := p.round_killhs.?; ok {
		if prev_hs, had := d.round_killhs.?; had && hs > prev_hs {
			is_hs = true
		}
	}
	if n := len(d.recent_kill_times); n > 0 && e.now_ms - d.recent_kill_times[n - 1] > window_ms {
		chain_reset(d)
	}
	for _ in 0 ..< min(curr_k - prev_k, 5) {
		append(&d.recent_kill_times, e.now_ms)
	}
	count := len(d.recent_kill_times)

	extras: [5]string
	extra_count := 0
	tag := pretty_weapon_tag(p.weapon_name, p.weapon_type, is_hs)
	if tag != "" {
		extras[extra_count] = tag
		extra_count += 1
	}
	if is_hs && tag != "Juan Deag" {
		extras[extra_count] = "HS"
		extra_count += 1
	}
	if p.flashed > 100 {
		extras[extra_count] = "Blind"
		extra_count += 1
	}
	if p.smoked > 80 {
		extras[extra_count] = "Smoke"
		extra_count += 1
	}
	if count >= 3 && p.equip_value < 2000 {
		extras[extra_count] = "Eco"
		extra_count += 1
	}
	suffix := ""
	if extra_count > 0 {
		suffix = fmt.tprintf(" (%s)", strings.join(extras[:extra_count], " · ", context.temp_allocator))
	}

	is_knife := strings.equal_fold(p.weapon_type, "Knife") || strings.contains(p.weapon_name, "knife")
	is_zeus := strings.contains(p.weapon_name, "taser")
	kind: events.Kind
	base: string
	switch {
	case count >= 5:
		// Only deathmatch and practice chains run past five kills; the label keeps the true count.
		kind, base = .Multikill_5k, fmt.tprintf("ACE! %dK", count)
	case count == 4:
		kind, base = .Multikill_4k, "4K Quadra"
	case count == 3:
		kind, base = .Multikill_3k, "3K Triple"
	case count == 2:
		kind, base = .Multikill_2k, "2K Double"
	case is_knife:
		kind, base = .Knife_Kill, "Knife Kill"
	case is_zeus:
		kind, base = .Zeus_Kill, "Zeus Kill"
	case p.flashed > 100:
		kind, base = .Blind_Kill, "Blind Kill"
	case p.smoked > 80:
		kind, base = .Smoke_Kill, "Smoke Kill"
	case is_hs:
		kind, base = .Headshot, "Headshot Kill"
	case:
		kind, base = .Kill, "Kill"
	}
	id := emit_at(e, kind, fmt.tprintf("%s%s", base, suffix), d.chain_id, d.recent_kill_times[0])
	if d.chain_id == "" {d.chain_id = strings.clone(id, d.allocator)}
}

// Ends the current kill chain, so the next kill starts a new one with its own event.
@(private)
chain_reset :: proc(d: ^Detector) {
	clear(&d.recent_kill_times)
	delete(d.chain_id, d.allocator)
	d.chain_id = ""
}

// Builds events for one packet: they share its map, mode, round and activity, and its timestamp unless
// emit_at is given another.
@(private)
Emitter :: struct {
	out:       ^[dynamic]events.Event,
	packet:    ^Packet,
	now_ms:    i64,
	allocator: runtime.Allocator,
}

// Appends an event at the packet's time with a fresh id; see emit_at.
@(private)
emit :: proc(e: ^Emitter, kind: events.Kind, label: string) {
	_ = emit_at(e, kind, label, "", e.now_ms)
}

// Appends an event at timestamp_ms whose strings (`id`, or a fresh UUIDv4 for "", `label` and the packet's
// context) are copies owned by the emitter's allocator. Returns the event's id, owned by the event.
@(private)
emit_at :: proc(e: ^Emitter, kind: events.Kind, label: string, id: string, timestamp_ms: i64) -> string {
	event_id: string
	if id != "" {
		event_id = strings.clone(id, e.allocator)
	} else {
		uid: uuid.Identifier
		{
			// The test runner installs a non-cryptographic generator, which uuid.generate_v4 refuses.
			context.random_generator = crypto.random_generator()
			uid = uuid.generate_v4()
		}
		event_id = uuid.to_string_allocated(uid, e.allocator)
	}
	p := e.packet
	append(
		e.out,
		events.Event {
			id = event_id,
			timestamp_ms = timestamp_ms,
			kind = kind,
			label = strings.clone(label, e.allocator),
			game = strings.clone(events.GAME_CS2, e.allocator),
			map_name = clone_or_empty(p.map_name, e.allocator),
			mode = clone_or_empty(p.mode, e.allocator),
			round = int(p.map_round.? or_else -1),
			activity = clone_or_empty(p.activity, e.allocator),
		},
	)
	return event_id
}

@(private)
clone_or_empty :: proc(s: Maybe(string), allocator: runtime.Allocator) -> string {
	value, ok := s.?
	return ok ? strings.clone(value, allocator) : ""
}

// Reads the fields the detector uses; local-only values stay absent when the packet is not about the local
// player (both steam ids present and different).
@(private)
read_packet :: proc(payload: json.Value) -> (p: Packet) {
	p.map_name = get_string(payload, "map", "name")
	p.mode = get_string(payload, "map", "mode")
	p.map_round = get_count(payload, "map", "round")
	p.map_phase = get_string(payload, "map", "phase")
	p.activity = get_string(payload, "player", "activity")
	p.phase = get_string(payload, "round", "phase")
	p.bomb = get_string(payload, "round", "bomb")
	p.win_team = get_string(payload, "round", "win_team")
	p.team = get_string(payload, "player", "team")
	p.equip_value = 9999

	is_local := true
	provider_id, has_provider := get_string(payload, "provider", "steamid").?
	player_id, has_player := get_string(payload, "player", "steamid").?
	if has_provider && has_player {
		is_local = provider_id == player_id
	}
	if !is_local {return}

	p.round_kills = get_count(payload, "player", "state", "round_kills")
	p.round_killhs = get_count(payload, "player", "state", "round_killhs")
	p.health = get_count(payload, "player", "state", "health")
	p.totaldmg = get_count(payload, "player", "state", "round_totaldmg")
	p.flashed = get_count(payload, "player", "state", "flashed").? or_else 0
	p.smoked = get_count(payload, "player", "state", "smoked").? or_else 0
	p.equip_value = get_count(payload, "player", "state", "equip_value").? or_else 9999
	p.deaths = get_count(payload, "player", "match_stats", "deaths")
	p.mvps = get_count(payload, "player", "match_stats", "mvps")
	p.weapon_name, p.weapon_type = active_weapon(payload)
	return
}

// The name and type of the first weapon whose state is "active" ("" when there is none, or for a missing
// field). JSON objects are unordered maps here, so ties resolve to the smallest key for determinism.
@(private)
active_weapon :: proc(payload: json.Value) -> (name, type: string) {
	weapons, ok := lookup(payload, "player", "weapons")
	if !ok {return}
	object, is_object := weapons.(json.Object)
	if !is_object {return}
	best_key := ""
	found := false
	for key, weapon in object {
		if (get_string(weapon, "state").? or_else "") != "active" {continue}
		if found && key >= best_key {continue}
		found = true
		best_key = key
		name = get_string(weapon, "name").? or_else ""
		type = get_string(weapon, "type").? or_else ""
	}
	return
}

@(private)
lookup :: proc(value: json.Value, keys: ..string) -> (found: json.Value, ok: bool) {
	current := value
	for key in keys {
		object, is_object := current.(json.Object)
		if !is_object {return nil, false}
		next, has_key := object[key]
		if !has_key {return nil, false}
		current = next
	}
	return current, true
}

@(private)
get_string :: proc(value: json.Value, keys: ..string) -> Maybe(string) {
	found, ok := lookup(value, ..keys)
	if !ok {return nil}
	text, is_string := found.(json.String)
	if !is_string {return nil}
	return text
}

// Only non-negative JSON integers count, as serde's as_u64 in the prototype.
@(private)
get_count :: proc(value: json.Value, keys: ..string) -> Maybe(i64) {
	found, ok := lookup(value, ..keys)
	if !ok {return nil}
	n, is_integer := found.(json.Integer)
	if !is_integer || n < 0 {return nil}
	return n
}

@(private)
maybe_equal :: proc(a, b: Maybe(string)) -> bool {
	x, has_x := a.?
	y, has_y := b.?
	return has_x == has_y && x == y
}

@(private)
maybe_delete :: proc(m: Maybe(string)) {
	if s, ok := m.?; ok {delete(s)}
}

// Replaces a detector-owned optional string with a copy of `value`.
@(private)
maybe_replace :: proc(d: ^Detector, field: ^Maybe(string), value: Maybe(string)) {
	if old, ok := field.?; ok {delete(old, d.allocator)}
	field^ = nil
	if s, ok := value.?; ok {field^ = strings.clone(s, d.allocator)}
}
