package events_test

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "clipmos:events"

// A scratch directory under the system temp folder, removed with its contents when the test ends.
@(private = "file")
temp_dir :: proc(t: ^testing.T) -> string {
	dir, err := os.make_directory_temp("", "clipmos_events_*", context.allocator)
	testing.expect(t, err == nil, "could not create the temp dir")
	testing.cleanup(t, proc(user: rawptr) {
		path := (^string)(user)
		_ = os.remove_all(path^)
		delete(path^)
		free(path)
	}, new_clone(dir))
	return dir
}

@(private = "file")
join :: proc(dir, name: string) -> string {
	return strings.concatenate({dir, "\\", name}, context.temp_allocator)
}

// An event whose strings are literals or temp-allocated; build_sessions and store_add never take them. A
// kill event stands for its kind's kills: one, or N for an NK multikill.
@(private = "file")
ev :: proc(ts: i64, kind: events.Kind, label := "", map_name := "", mode := "", round := -1) -> events.Event {
	kills := events.kind_kills(kind)
	return events.Event {
		id = fmt.tprintf("id-%d", ts),
		timestamp_ms = ts,
		kind = kind,
		label = label,
		game = events.GAME_CS2,
		map_name = map_name,
		mode = mode,
		round = round,
		kills = kills,
	}
}

// A kill event on de_mirage as builds before kill chains recorded it: without kills.
@(private = "file")
old_kill :: proc(ts: i64, kind: events.Kind, label: string) -> events.Event {
	e := ev(ts, kind, label, "de_mirage", "competitive", 0)
	e.kills = 0
	return e
}

@(private = "file")
marker :: proc(ts: i64, map_name, mode: string) -> events.Event {
	label := fmt.tprintf("%s · %s", mode == "" ? "match" : mode, map_name)
	return ev(ts, .Session_Change, label, map_name, mode, 0)
}

@(private = "file")
menu_marker :: proc(ts: i64) -> events.Event {
	e := ev(ts, .Session_Change, events.MAIN_MENU_LABEL)
	e.activity = "menu"
	return e
}

@(test)
kill_labels_share_kind_priority_and_tag_format :: proc(t: ^testing.T) {
	Case :: struct {
		count: int,
		tags:  []string,
		kind:  events.Kind,
		label: string,
	}
	cases := [?]Case {
		{1, {"HS", "Smoke", "Blind", "Zeus", "Knife"}, .Knife_Kill,
			"Knife Kill (HS · Smoke · Blind · Zeus · Knife)"},
		{1, {"HS", "Smoke", "Blind", "Zeus"}, .Zeus_Kill, "Zeus Kill (HS · Smoke · Blind · Zeus)"},
		{1, {"HS", "Smoke", "Blind"}, .Blind_Kill, "Blind Kill (HS · Smoke · Blind)"},
		{1, {"HS", "Smoke"}, .Smoke_Kill, "Smoke Kill (HS · Smoke)"},
		{1, {"Juan Deag"}, .Headshot, "Headshot Kill (Juan Deag)"},
		{1, nil, .Kill, "Kill"},
		{2, {"Knife", "HS"}, .Multikill_2k, "2K Double (Knife · HS)"},
		{7, {"Eco"}, .Multikill_5k, "ACE! 7K (Eco)"},
	}
	for c in cases {
		kind, label := events.kill_label(c.count, c.tags)
		testing.expect_value(t, kind, c.kind)
		testing.expect_value(t, label, c.label)
	}
}

@(test)
json_round_trip_keeps_fields_and_nulls :: proc(t: ^testing.T) {
	path := join(temp_dir(t), "events.json")

	store: events.Store
	events.store_load(&store, path)
	defer events.store_destroy(&store)
	testing.expect_value(t, len(store.events), 0)

	full := events.Event {
		id           = "0b9c6a1e-2f4d-4c8a-9e1f-3a5b7c9d1e2f",
		timestamp_ms = 1_763_800_030_000,
		kind         = .Multikill_3k,
		label        = "3K Triple (HS · \"Blind\")",
		game         = events.GAME_CS2,
		map_name     = "de_mirage",
		mode         = "competitive",
		round        = 4,
		activity     = "playing",
		kills        = 3,
	}
	sparse := events.Event {
		id           = "1c2d3e4f-5a6b-4c7d-8e9f-0a1b2c3d4e5f",
		timestamp_ms = 1_763_800_010_000,
		kind         = .Session_Change,
		label        = events.MAIN_MENU_LABEL,
		game         = events.GAME_CS2,
		round        = -1,
	}
	events.store_add(&store, full)
	events.store_add(&store, sparse)
	testing.expect(t, store.changed)
	testing.expect(t, events.store_save(&store))
	testing.expect(t, !store.changed)
	testing.expect(t, !os.exists(strings.concatenate({path, ".tmp"}, context.temp_allocator)))

	data, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil)
	text := string(data)
	testing.expect(t, strings.has_prefix(text, "[\n  {\n    \"id\": \"1c2d3e4f"), text)
	testing.expect(t, strings.contains(text, "\"map\": null,\n    \"mode\": null,\n    \"round\": null,\n"))
	testing.expect(t, strings.contains(text, "\"activity\": null\n  },"))
	testing.expect(t, strings.contains(text, "\"kind\": \"multikill_3k\""))
	testing.expect(t, strings.contains(text, "\"round\": 4,"))
	testing.expect(t, strings.contains(text, "\"activity\": \"playing\",\n    \"kills\": 3\n  }"))
	testing.expect(t, strings.contains(text, "\\\"Blind\\\""))

	loaded: events.Store
	events.store_load(&loaded, path)
	defer events.store_destroy(&loaded)
	testing.expect(t, !loaded.changed)
	if testing.expect_value(t, len(loaded.events), 2) {
		testing.expect_value(t, loaded.events[0], sparse)
		testing.expect_value(t, loaded.events[1], full)
	}
}

@(test)
load_drops_unknown_kinds_and_tolerates_old_files :: proc(t: ^testing.T) {
	path := join(temp_dir(t), "events.json")
	text := `[
  {"id": "a", "timestamp_ms": 3000, "kind": "grenade_kill", "label": "?", "game": "CS2"},
  {"id": "b", "timestamp_ms": 2000, "kind": "kill", "label": "Kill", "game": "CS2", "map": "de_nuke"},
  {"timestamp_ms": 1000, "kind": "bookmark", "label": "Bookmark", "game": "Manual"},
  {"id": "c", "kind": "kill", "label": "no time"},
  42
]`
	testing.expect(t, os.write_entire_file(path, text) == nil)

	store: events.Store
	events.store_load(&store, path)
	defer events.store_destroy(&store)
	if !testing.expect_value(t, len(store.events), 2) {
		return
	}
	testing.expect_value(t, store.events[0].kind, events.Kind.Bookmark)
	testing.expect_value(t, len(store.events[0].id), 36)
	testing.expect_value(t, store.events[1].id, "b")
	testing.expect_value(t, store.events[1].map_name, "de_nuke")
	testing.expect_value(t, store.events[1].mode, "")
	testing.expect_value(t, store.events[1].round, -1)
	testing.expect_value(t, store.events[1].activity, "")
}

@(test)
load_of_corrupt_or_missing_file_is_empty :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	corrupt := join(dir, "corrupt.json")
	testing.expect(t, os.write_entire_file(corrupt, "[{\"id\": ") == nil)

	store: events.Store
	events.store_load(&store, corrupt)
	testing.expect_value(t, len(store.events), 0)
	events.store_destroy(&store)

	events.store_load(&store, join(dir, "missing.json"))
	testing.expect_value(t, len(store.events), 0)
	events.store_destroy(&store)
}

@(test)
store_keeps_order_and_caps_at_2000 :: proc(t: ^testing.T) {
	store: events.Store
	defer events.store_destroy(&store)

	events.store_add(&store, ev(500, .Kill))
	events.store_add(&store, ev(100, .Death))
	mvp := ev(500, .Mvp)
	mvp.id = "id-500-mvp"
	events.store_add(&store, mvp)
	testing.expect_value(t, store.events[0].kind, events.Kind.Death)
	testing.expect_value(t, store.events[1].kind, events.Kind.Kill)
	testing.expect_value(t, store.events[2].kind, events.Kind.Mvp)

	// An event with a stored id replaces it, as a kill chain's event grows into a multikill.
	events.store_add(&store, ev(500, .Multikill_2k, "2K Double"))
	testing.expect_value(t, len(store.events), 3)
	testing.expect_value(t, store.events[1].kind, events.Kind.Multikill_2k)
	testing.expect_value(t, store.events[1].label, "2K Double")
	testing.expect_value(t, store.events[2].kind, events.Kind.Mvp)

	events.store_clear(&store)
	for i in 0 ..< events.STORE_CAP + 5 {
		events.store_add(&store, ev(i64(1000 + i), .Kill))
	}
	testing.expect_value(t, len(store.events), events.STORE_CAP)
	testing.expect_value(t, store.events[0].timestamp_ms, 1005)
	testing.expect_value(t, store.events[events.STORE_CAP - 1].timestamp_ms, i64(1000 + events.STORE_CAP + 4))
}

@(test)
prune_clear_and_delete_range :: proc(t: ^testing.T) {
	store: events.Store
	defer events.store_destroy(&store)
	for ts in ([]i64{1000, 2000, 3000, 4000, 5000}) {
		events.store_add(&store, ev(ts, .Kill))
	}
	events.store_add_bookmark(&store, 1500, "")
	testing.expect_value(t, len(store.events), 6)

	store.changed = false
	revision := store.revision
	events.store_prune_before(&store, 500)
	testing.expect(t, !store.changed, "pruning nothing must not mark the store changed")
	testing.expect_value(t, store.revision, revision)

	// Bookmarks are pruned too; the cutoff itself is kept.
	events.store_prune_before(&store, 2000)
	testing.expect(t, store.changed)
	testing.expect(t, store.revision > revision, "pruning did not move the revision")
	testing.expect_value(t, len(store.events), 4)
	testing.expect_value(t, store.events[0].timestamp_ms, 2000)
	for e in store.events {
		testing.expect(t, e.kind != .Bookmark)
	}

	// Delete range is half-open: the end belongs to the next block, whose opening packet shares that ms.
	store.changed = false
	events.store_delete_range(&store, 6000, 9000)
	testing.expect(t, !store.changed)
	events.store_delete_range(&store, 3000, 4000)
	testing.expect(t, store.changed)
	if testing.expect_value(t, len(store.events), 3) {
		testing.expect_value(t, store.events[0].timestamp_ms, 2000)
		testing.expect_value(t, store.events[1].timestamp_ms, 4000)
	}
	// The last block passes max(i64) and takes everything after its start.
	events.store_delete_range(&store, 4000, max(i64))
	if testing.expect_value(t, len(store.events), 1) {
		testing.expect_value(t, store.events[0].timestamp_ms, 2000)
	}

	store.changed = false
	revision = store.revision
	events.store_clear(&store)
	testing.expect(t, store.changed)
	testing.expect(t, store.revision > revision, "clearing did not move the revision")
	testing.expect_value(t, len(store.events), 0)
}

@(test)
bookmarks_are_manual_with_uuid_v4 :: proc(t: ^testing.T) {
	store: events.Store
	defer events.store_destroy(&store)
	events.store_add_bookmark(&store, 7000, "Mark", "de_inferno")
	events.store_add_bookmark(&store, 8000, "Bookmark @ 12:00:00")

	b := store.events[0]
	id := b.id
	testing.expect(t, id != store.events[1].id)
	testing.expect_value(t, len(id), 36)
	testing.expect_value(t, id[14], '4')
	testing.expect(t, strings.contains_rune("89ab", rune(id[19])), id)
	testing.expect_value(t, id, strings.to_lower(id, context.temp_allocator))
	testing.expect_value(t, b.kind, events.Kind.Bookmark)
	testing.expect_value(t, b.label, "Mark")
	testing.expect_value(t, b.game, events.GAME_MANUAL)
	testing.expect_value(t, b.map_name, "de_inferno")
	testing.expect_value(t, b.mode, "")
	testing.expect_value(t, b.round, -1)
	testing.expect_value(t, store.events[1].label, "Bookmark @ 12:00:00")
}

// Every kind survives events.json.
@(test)
every_kind_round_trips_through_the_file :: proc(t: ^testing.T) {
	path := join(temp_dir(t), "events.json")
	store: events.Store
	events.store_load(&store, path)
	defer events.store_destroy(&store)
	for k in events.Kind {
		events.store_add(&store, ev(1000 * i64(k), k))
	}
	testing.expect(t, events.store_save(&store))
	loaded: events.Store
	events.store_load(&loaded, path)
	defer events.store_destroy(&loaded)
	if testing.expect_value(t, len(loaded.events), len(events.Kind)) {
		for e, i in loaded.events {
			testing.expect_value(t, e.kind, store.events[i].kind)
		}
	}
}

// Hiding a category hides exactly its kinds; session markers belong to none and never show.
@(test)
filter_hides_by_category :: proc(t: ^testing.T) {
	for k in events.Kind {
		category, has := events.kind_category(k)
		testing.expect_value(t, has, k != .Session_Change && k != .Session_End)
		testing.expect_value(t, events.filter_match(k, {}), has)
		for c in events.Category {
			testing.expectf(t, events.filter_match(k, {c}) == (has && c != category), "%v hiding %v", k, c)
			testing.expectf(t, events.filter_match(k, events.HIDE_ALL &~ {c}) == (has && c == category),
				"%v showing only %v", k, c)
		}
	}
	testing.expect(t, events.kind_is_kill(.Kill) && events.kind_is_kill(.Multikill_5k))
	testing.expect(t, !events.kind_is_kill(.Death) && !events.kind_is_kill(.Bomb_Planted))
}

// The hidden categories survive config.json's names, which ignore unknown entries.
@(test)
hidden_names_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for hidden in ([?]events.Hidden{{}, {.Kills}, {.Bomb, .Bookmarks, .Rounds}, events.HIDE_ALL}) {
		names := events.hidden_to_names(hidden, context.temp_allocator)
		testing.expect_value(t, events.hidden_from_names(names[:]), hidden)
	}
	testing.expect_value(t, events.hidden_from_names({"kills", "nonsense"}), events.Hidden{.Kills})
}

// A round's best shows as its multikill once it has two kills, else as its bomb defuse or plant.
@(test)
round_best_maps_to_kinds :: proc(t: ^testing.T) {
	Case :: struct {
		kills: int,
		bomb:  events.Round_Bomb,
		want:  Maybe(events.Kind),
	}
	cases := [?]Case {
		{0, .None, nil},
		{1, .Planted, events.Kind.Bomb_Planted},
		{1, .Defused, events.Kind.Bomb_Defused},
		{2, .Defused, events.Kind.Multikill_2k},
		{4, .None, events.Kind.Multikill_4k},
		{7, .Planted, events.Kind.Multikill_5k},
	}
	for c in cases {
		kind, ok := events.round_best_kind({kills = c.kills, bomb = c.bomb})
		want, has := c.want.?
		testing.expectf(t, ok == has && (!ok || kind == want), "%v: %v %v, want %v", c, kind, ok, c.want)
	}
}

// H and L go to the shown categories the jump keeps, and to every shown one when it keeps none of them.
@(test)
jump_keeps_shown_categories_or_falls_back :: proc(t: ^testing.T) {
	// The timeline shows kills, multikills, deaths and rounds; H and L keep kills and multikills.
	hidden := events.Hidden{.Highlights, .Bomb, .Bookmarks}
	skipped := events.HIDE_ALL &~ {.Kills, .Multikills}
	testing.expect_value(t, events.jump_hidden(hidden, skipped), skipped)
	// Kills alone shown of the kept ones: only kills.
	testing.expect_value(t, events.jump_hidden(hidden | {.Multikills}, skipped), events.HIDE_ALL &~ {.Kills})
	// Neither shown: every shown category, deaths and rounds.
	no_kills := hidden | {.Kills, .Multikills}
	testing.expect_value(t, events.jump_hidden(no_kills, skipped), no_kills)
	// Nothing skipped: the filter alone.
	testing.expect_value(t, events.jump_hidden(hidden, {}), hidden)
}

@(test)
sessions_competitive_match_rounds_and_best_tags :: proc(t: ^testing.T) {
	m, c := "de_mirage", "competitive"
	input := []events.Event {
		// Given out of order: build_sessions sorts.
		ev(13_000, .Multikill_3k, "", m, c, 1),
		marker(1000, m, c),
		ev(2000, .Round_Start, "", m, c, 0),
		ev(3000, .Kill, "", m, c, 0),
		ev(3500, .Bomb_Planted, "", m, c, 0),
		ev(4000, .Multikill_2k, "", m, c, 0),
		ev(6000, .Round_End, "", m, c, 0),
		ev(12_000, .Round_Start, "", m, c, 1),
		ev(14_000, .Kill, "", m, c, 1),
		ev(15_000, .Bomb_Defused, "", m, c, 1),
		ev(16_000, .Round_End, "", m, c, 2),
		ev(20_000, .Round_Start, "", m, c, 2),
		ev(21_000, .Bomb_Planted, "", m, c, 2),
		ev(22_000, .Bomb_Defused, "", m, c, 2),
		ev(23_000, .Round_End, events.ROUND_WON_LABEL, m, c, 3),
	}
	sessions := events.build_sessions(input, 500, 30_000, true)
	defer events.sessions_destroy(&sessions)

	if !testing.expect_value(t, len(sessions), 1) {
		return
	}
	s := sessions[0]
	testing.expect_value(t, s.id, "id-1000")
	testing.expect_value(t, s.title, m)
	testing.expect_value(t, s.subtitle, "COMPETITIVE")
	testing.expect(t, !s.is_menu)
	testing.expect(t, !s.continuous)
	testing.expect_value(t, s.start_ms, 1000)
	testing.expect_value(t, s.end_ms, 30_000)
	if !testing.expect_value(t, len(s.rounds), 3) {
		return
	}
	// A lone kill and a double tally a 3K, which outranks the plant before them.
	testing.expect_value(t, s.rounds[0], events.Round_Block{1, 2000, 12_000, .Planted, 3, .Unknown})
	best, _ := events.round_best_kind(s.rounds[0])
	testing.expect_value(t, best, events.Kind.Multikill_3k)
	testing.expect_value(t, s.rounds[1], events.Round_Block{2, 12_000, 20_000, .Defused, 4, .Unknown})
	// Its round_end says the round was won; its defuse outranks its plant.
	testing.expect_value(t, s.rounds[2], events.Round_Block{3, 20_000, 27_000, .Defused, 0, .Won})
	best, _ = events.round_best_kind(s.rounds[2])
	testing.expect_value(t, best, events.Kind.Bomb_Defused)
}

@(test)
sessions_round_numbers_fall_back_to_count :: proc(t: ^testing.T) {
	input := []events.Event {
		marker(1000, "de_nuke", "casual"),
		ev(2000, .Round_Start, "", "de_nuke", "casual"),
		ev(3000, .Multikill_3k, "", "de_nuke", "casual"),
		ev(4000, .Multikill_2k, "", "de_nuke", "casual"),
		ev(5000, .Round_Start, "", "de_nuke", "casual"),
	}
	sessions := events.build_sessions(input, 0, 9000, false)
	defer events.sessions_destroy(&sessions)
	if testing.expect_value(t, len(sessions), 1) && testing.expect_value(t, len(sessions[0].rounds), 2) {
		testing.expect_value(t, sessions[0].rounds[0], events.Round_Block{1, 2000, 5000, .None, 5, .Unknown})
		testing.expect_value(t, sessions[0].rounds[1], events.Round_Block{2, 5000, 9000, .None, 0, .Unknown})
	}
}

@(test)
sessions_main_menu_between_two_maps :: proc(t: ^testing.T) {
	input := []events.Event {
		marker(1000, "de_mirage", "competitive"),
		menu_marker(5000),
		// Round events in the menu never form rounds.
		ev(6000, .Round_Start, "", "", "", 0),
		marker(9000, "de_ancient", "casual"),
	}
	sessions := events.build_sessions(input, 0, 20_000, true)
	defer events.sessions_destroy(&sessions)
	if !testing.expect_value(t, len(sessions), 3) {
		return
	}
	testing.expect_value(t, sessions[0].title, "de_mirage")
	testing.expect_value(t, sessions[0].end_ms, 5000)
	menu := sessions[1]
	testing.expect(t, menu.is_menu)
	testing.expect(t, menu.continuous)
	testing.expect_value(t, menu.title, "Main Menu")
	testing.expect_value(t, menu.subtitle, "Lobby")
	testing.expect_value(t, menu.start_ms, 5000)
	testing.expect_value(t, menu.end_ms, 9000)
	testing.expect_value(t, len(menu.rounds), 0)
	testing.expect_value(t, sessions[2].title, "de_ancient")
	testing.expect_value(t, sessions[2].subtitle, "CASUAL")
	testing.expect_value(t, sessions[2].start_ms, 9000)
	testing.expect_value(t, sessions[2].end_ms, 20_000)
}

// A game block ends SESSION_IDLE_TAIL_MS after its last event when nothing closed it (Clipmos missed the
// next game's marker), so it cannot swallow later footage; a menu block is not cut.
@(test)
sessions_end_after_an_idle_tail :: proc(t: ^testing.T) {
	tail :: events.SESSION_IDLE_TAIL_MS
	input := []events.Event {
		marker(1000, "de_ancient", "competitive"),
		ev(2000, .Round_Start, "", "de_ancient", "competitive", 0),
		ev(3000, .Kill, "", "de_ancient", "competitive", 0),
		menu_marker(3000 + 2 * tail),
	}
	sessions := events.build_sessions(input, 0, 3000 + 6 * tail, true)
	defer events.sessions_destroy(&sessions)
	if !testing.expect_value(t, len(sessions), 2) {return}
	testing.expect_value(t, sessions[0].end_ms, 3000 + tail)
	if testing.expect_value(t, len(sessions[0].rounds), 1) {
		testing.expect_value(t, sessions[0].rounds[0].end_ms, 3000 + tail)
	}
	testing.expect_value(t, sessions[1].end_ms, 3000 + 6 * tail)
}

// Every time in the buffer belongs to a session: the one holding it, else the nearer one across a gap.
@(test)
session_at_owns_gaps_by_the_nearer_session :: proc(t: ^testing.T) {
	tail :: events.SESSION_IDLE_TAIL_MS
	input := []events.Event {
		marker(1000, "de_ancient", "competitive"),
		ev(3000, .Kill, "", "de_ancient", "competitive", 0),
		menu_marker(3000 + 4 * tail),
	}
	sessions := events.build_sessions(input, 0, 3000 + 6 * tail, true)
	defer events.sessions_destroy(&sessions)
	// de_ancient ends one idle tail after its kill, leaving a gap of three tails before the menu.
	if !testing.expect_value(t, len(sessions), 2) {return}
	testing.expect_value(t, sessions[0].end_ms, 3000 + tail)
	testing.expect_value(t, events.session_at(sessions[:], 0), 0)
	testing.expect_value(t, events.session_at(sessions[:], 2000), 0)
	testing.expect_value(t, events.session_at(sessions[:], 3000 + tail), 0)
	testing.expect_value(t, events.session_at(sessions[:], 3000 + 2 * tail), 0)
	testing.expect_value(t, events.session_at(sessions[:], 3000 + 2 * tail + tail / 2), 0)
	testing.expect_value(t, events.session_at(sessions[:], 3000 + 3 * tail), 1)
	testing.expect_value(t, events.session_at(sessions[:], 3000 + 4 * tail), 1)
	testing.expect_value(t, events.session_at(sessions[:], 3000 + 7 * tail), 1)
	testing.expect_value(t, events.session_at(nil, 2000), -1)
}

@(test)
sessions_deathmatch_is_continuous :: proc(t: ^testing.T) {
	d, dm := "de_dust2", "deathmatch"
	input := []events.Event {
		marker(1000, d, dm),
		ev(2000, .Round_Start, "", d, dm, 0),
		ev(3000, .Multikill_3k, "", d, dm, 0),
		ev(4000, .Round_End, "", d, dm, 0),
	}
	sessions := events.build_sessions(input, 0, 10_000, true)
	defer events.sessions_destroy(&sessions)
	if testing.expect_value(t, len(sessions), 1) {
		testing.expect_value(t, sessions[0].subtitle, "DEATHMATCH")
		testing.expect_value(t, len(sessions[0].rounds), 0)
		testing.expect(t, sessions[0].continuous)
	}
}

@(test)
sessions_same_map_after_menu_is_a_new_block :: proc(t: ^testing.T) {
	input := []events.Event {
		marker(1000, "de_mirage", "competitive"),
		menu_marker(5000),
		marker(9000, "de_mirage", "competitive"),
		// An alt-tab duplicate of the current block merges into it.
		marker(10_000, "de_mirage", "competitive"),
	}
	sessions := events.build_sessions(input, 0, 20_000, true)
	defer events.sessions_destroy(&sessions)
	if testing.expect_value(t, len(sessions), 3) {
		testing.expect_value(t, sessions[0].id, "id-1000")
		testing.expect_value(t, sessions[2].id, "id-9000")
		testing.expect_value(t, sessions[2].start_ms, 9000)
		testing.expect_value(t, sessions[2].end_ms, 20_000)
	}
}

/*
Delete Session leaves a session_end where the deleted sessions began. The menus before and after a deleted
game stay two menus, though the second menu's marker would otherwise read as a duplicate of the first; the
menu before a deleted last game ends where that game began instead of running on to the buffer's end; and a
game still played after its session was deleted gets a new block from its next event.
*/
@(test)
sessions_end_keeps_the_blocks_around_a_deleted_one_apart :: proc(t: ^testing.T) {
	input := []events.Event {
		menu_marker(1000),
		ev(3000, .Session_End),
		menu_marker(5000),
		ev(7000, .Session_End),
		ev(9000, .Kill, "", "de_mirage", "competitive"),
	}
	sessions := events.build_sessions(input, 500, 20_000, true)
	defer events.sessions_destroy(&sessions)
	if testing.expect_value(t, len(sessions), 3) {
		testing.expect_value(t, sessions[0].id, "id-1000")
		testing.expect_value(t, sessions[0].end_ms, 3000)
		testing.expect_value(t, sessions[1].id, "id-5000")
		testing.expect_value(t, sessions[1].start_ms, 5000)
		testing.expect_value(t, sessions[1].end_ms, 7000)
		testing.expect_value(t, sessions[2].id, "auto-de_mirage-9000")
		testing.expect_value(t, sessions[2].start_ms, 9000)
		testing.expect_value(t, sessions[2].end_ms, 20_000)
	}

	// After a deleted first session, the implicit block of the game after it starts at its event instead of
	// taking the deleted session's footage left at the buffer's start.
	after_first := []events.Event{ev(1000, .Session_End), ev(4000, .Kill, "", "de_nuke", "competitive")}
	first := events.build_sessions(after_first, 500, 20_000, true)
	defer events.sessions_destroy(&first)
	if testing.expect_value(t, len(first), 1) {
		testing.expect_value(t, first[0].start_ms, 4000)
	}
}

@(test)
sessions_implicit_block_before_any_marker :: proc(t: ^testing.T) {
	input := []events.Event {
		// No map and no block yet: belongs to no block.
		events.Event{id = "bm", timestamp_ms = 1500, kind = .Bookmark, label = "Bookmark", round = -1},
		ev(2000, .Round_Start, "", "de_nuke", "", 3),
		ev(2500, .Multikill_2k, "", "de_nuke", "", 3),
	}
	sessions := events.build_sessions(input, 1000, 9000, true)
	if testing.expect_value(t, len(sessions), 1) {
		s := sessions[0]
		testing.expect_value(t, s.id, "auto-de_nuke-2000")
		testing.expect_value(t, s.title, "de_nuke")
		testing.expect_value(t, s.subtitle, "CS2")
		testing.expect_value(t, s.start_ms, 1000)
		testing.expect_value(t, s.end_ms, 9000)
		if testing.expect_value(t, len(s.rounds), 1) {
			testing.expect_value(t, s.rounds[0], events.Round_Block{4, 2000, 9000, .None, 2, .Unknown})
		}
	}
	events.sessions_destroy(&sessions)

	// Without a buffer the implicit block starts at its first event.
	sessions = events.build_sessions(input, 0, 9000, false)
	if testing.expect_value(t, len(sessions), 1) {
		testing.expect_value(t, sessions[0].start_ms, 2000)
	}
	events.sessions_destroy(&sessions)
}

// A game whose session_change is missing (lost, or deleted with the block before it) still gets its own
// block: its events never extend the menu's or another game's block, so deleting that block cannot take
// the game with it. A bookmark carrying another map does not split a block.
@(test)
sessions_events_on_another_map_open_a_block :: proc(t: ^testing.T) {
	input := []events.Event {
		marker(1000, "de_dust2", "competitive"),
		ev(2000, .Kill, "", "de_dust2", "competitive"),
		ev(2500, .Bookmark, "Bookmark", "de_cache", "competitive"),
		menu_marker(5000),
		ev(9000, .Round_Start, "", "de_cache", "competitive", 0),
		ev(9000, .Kill, "", "de_cache", "competitive", 0),
		ev(12_000, .Kill, "", "de_cache", "casual", 0),
	}
	sessions := events.build_sessions(input, 0, 20_000, true)
	defer events.sessions_destroy(&sessions)
	if !testing.expect_value(t, len(sessions), 4) {return}
	testing.expect_value(t, sessions[0].title, "de_dust2")
	testing.expect_value(t, sessions[0].end_ms, 5000)
	testing.expect(t, sessions[1].is_menu)
	testing.expect_value(t, sessions[1].end_ms, 9000)
	testing.expect_value(t, sessions[2].id, "auto-de_cache-9000")
	testing.expect_value(t, sessions[2].subtitle, "COMPETITIVE")
	testing.expect_value(t, sessions[2].start_ms, 9000)
	testing.expect_value(t, sessions[2].end_ms, 12_000)
	testing.expect_value(t, len(sessions[2].rounds), 1)
	// A mode change on the same map is a new game too.
	testing.expect_value(t, sessions[3].subtitle, "CASUAL")
	testing.expect_value(t, sessions[3].start_ms, 12_000)
	testing.expect_value(t, sessions[3].end_ms, 20_000)
}

@(test)
visible_window_keeps_bookmarks_outside_the_buffer :: proc(t: ^testing.T) {
	oldest, newest: i64 = 100_000, 200_000
	bookmark := ev(10_000, .Bookmark, "Bookmark", "de_mirage")
	testing.expect(t, events.event_visible(bookmark, oldest, newest, true))
	testing.expect(t, !events.event_visible(ev(10_000, .Kill), oldest, newest, true))
	testing.expect(t, events.event_visible(ev(95_000, .Kill), oldest, newest, true))
	testing.expect(t, !events.event_visible(ev(94_999, .Kill), oldest, newest, true))
	testing.expect(t, events.event_visible(ev(260_000, .Kill), oldest, newest, true))
	testing.expect(t, !events.event_visible(ev(260_001, .Kill), oldest, newest, true))
	testing.expect(t, events.event_visible(ev(10_000, .Kill), oldest, newest, false))

	// A marker that left the window opens no block; the old bookmark on a map still makes one.
	input := []events.Event {
		marker(9000, "de_mirage", "competitive"),
		bookmark,
		ev(150_000, .Kill, "", "de_mirage"),
	}
	sessions := events.build_sessions(input, oldest, newest, true)
	defer events.sessions_destroy(&sessions)
	if testing.expect_value(t, len(sessions), 1) {
		testing.expect_value(t, sessions[0].id, "auto-de_mirage-10000")
		testing.expect_value(t, sessions[0].start_ms, oldest)
		testing.expect_value(t, sessions[0].end_ms, newest)
	}
}

@(test)
kept_spans_survive_prune_clear_and_cap :: proc(t: ^testing.T) {
	store: events.Store
	defer events.store_destroy(&store)
	kept := [][2]i64{{100, 200}}
	events.store_set_kept(&store, kept)
	for ts in ([]i64{50, 100, 150, 200, 250}) {events.store_add(&store, ev(ts, .Kill))}

	// Pruning keeps the kept span's events (its end belongs to the next session).
	events.store_prune_before(&store, 300)
	if testing.expect_value(t, len(store.events), 2) {
		testing.expect_value(t, store.events[0].timestamp_ms, 100)
		testing.expect_value(t, store.events[1].timestamp_ms, 150)
	}

	// The cap counts and drops only events outside kept spans.
	for i in 0 ..< events.STORE_CAP + 3 {events.store_add(&store, ev(1000 + i64(i), .Kill))}
	testing.expect_value(t, len(store.events), events.STORE_CAP + 2)
	testing.expect_value(t, store.events[0].timestamp_ms, 100)
	testing.expect_value(t, store.events[2].timestamp_ms, 1003)

	// Clear Buffer leaves them; deleting the session's range removes them.
	events.store_clear(&store)
	testing.expect_value(t, len(store.events), 2)
	events.store_delete_range(&store, 100, 200)
	testing.expect_value(t, len(store.events), 0)
}

// What a migrated kill event should be.
@(private = "file")
Migrated :: struct {
	ts:    i64,
	kind:  events.Kind,
	label: string,
	kills: int,
}

// Checks the store's kill events against `want`, in order.
@(private = "file")
expect_kills :: proc(t: ^testing.T, store: ^events.Store, want: []Migrated, loc := #caller_location) {
	got := make([dynamic]Migrated, context.temp_allocator)
	for e in store.events {
		if events.kind_is_kill(e.kind) {append(&got, Migrated{e.timestamp_ms, e.kind, e.label, e.kills})}
	}
	if !testing.expectf(t, len(got) == len(want), "got %v, want %v", got[:], want, loc = loc) {return}
	for w, i in want {
		testing.expect_value(t, got[i], w, loc = loc)
	}
}

// A competitive match as builds before kill chains recorded it: one event per kill packet, the round's
// count deciding the tier.
@(test)
migrate_turns_old_round_multikills_into_chains :: proc(t: ^testing.T) {
	m, c := "de_mirage", "competitive"
	store: events.Store
	defer events.store_destroy(&store)
	input := []events.Event {
		marker(1000, m, c),
		ev(2000, .Round_Start, "", m, c, 0),
		// A lone kill, then three quick ones the round's count made a 2K, 3K and 4K.
		old_kill(10_000, .Kill, "Kill"),
		old_kill(30_000, .Multikill_2k, "2K Double (AWP)"),
		old_kill(35_000, .Multikill_3k, "3K Triple (HS)"),
		old_kill(40_000, .Multikill_4k, "4K Quadra (Eco · Rapid)"),
		ev(50_000, .Round_End, events.ROUND_WON_LABEL, m, c, 1),
		ev(60_000, .Round_Start, "", m, c, 1),
		// Two kills in one packet, a death, and a kill the round's count made a 3K.
		old_kill(70_000, .Multikill_2k, "2K Double (Zeus · Rapid)"),
		ev(71_000, .Death, "", m, c, 1),
		old_kill(80_000, .Multikill_3k, "3K Triple (AWP · HS)"),
		ev(95_000, .Round_End, events.ROUND_LOST_LABEL, m, c, 2),
	}
	for e in input {events.store_add(&store, e)}
	store.changed = false

	events.store_migrate_kills(&store, 12_000)
	testing.expect(t, store.changed)
	want := []Migrated {
		{10_000, .Kill, "Kill", 1},
		{30_000, .Multikill_3k, "3K Triple (Eco)", 3},
		{70_000, .Multikill_2k, "2K Double (Zeus)", 2},
		{80_000, .Headshot, "Headshot Kill (AWP · HS)", 1},
	}
	expect_kills(t, &store, want)
	testing.expect_value(t, len(store.events), len(input) - 2)
	for e in store.events {
		if e.timestamp_ms == 30_000 {testing.expect_value(t, e.id, "id-30000")}
	}

	sessions := events.build_sessions(store.events[:], 0, 100_000, false)
	defer events.sessions_destroy(&sessions)
	if testing.expect_value(t, len(sessions), 1) && testing.expect_value(t, len(sessions[0].rounds), 2) {
		kind, _ := events.round_best_kind(sessions[0].rounds[0])
		testing.expect_value(t, kind, events.Kind.Multikill_4k)
		testing.expect_value(t, sessions[0].rounds[0].kills, 4)
		kind, _ = events.round_best_kind(sessions[0].rounds[1])
		testing.expect_value(t, kind, events.Kind.Multikill_3k)
		testing.expect_value(t, sessions[0].rounds[1].kills, 3)
	}

	// Migrated events carry their kills, so a second run changes nothing.
	store.changed = false
	events.store_migrate_kills(&store, 12_000)
	testing.expect(t, !store.changed)
	expect_kills(t, &store, want)
}

// A practice server's streak, where the old builds announced each tier once and made later kills plain.
@(test)
migrate_merges_an_old_streak_and_keeps_new_events :: proc(t: ^testing.T) {
	m, c := "de_mirage", "competitive"
	store: events.Store
	defer events.store_destroy(&store)
	events.store_add(&store, marker(0, m, c))
	events.store_add(&store, ev(500, .Round_Start, "", m, c, 0))
	labels := [?]string{"Kill", "2K Double", "3K Triple", "4K Quadra", "ACE! 5K", "Kill", "Kill"}
	kinds := [?]events.Kind{.Kill, .Multikill_2k, .Multikill_3k, .Multikill_4k, .Multikill_5k, .Kill, .Kill}
	for label, i in labels {
		events.store_add(&store, old_kill(i64(i + 1) * 3000, kinds[i], label))
	}
	events.store_add(&store, ev(22_000, .Death, "", m, c, 0))
	// An event from a build with kill chains stays, and an old kill right after it is a chain of its own.
	events.store_add(&store, ev(30_000, .Multikill_2k, "2K Double", m, c, 0))
	events.store_add(&store, old_kill(31_000, .Headshot, "Headshot Kill (Juan Deag)"))

	events.store_migrate_kills(&store, 12_000)
	expect_kills(
		t,
		&store,
		{
			{3000, .Multikill_5k, "ACE! 7K", 7},
			{30_000, .Multikill_2k, "2K Double", 2},
			{31_000, .Headshot, "Headshot Kill (Juan Deag)", 1},
		},
	)
}
