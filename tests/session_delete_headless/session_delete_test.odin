#+build windows
package session_delete_headless_test

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"
import "clipmos:config"
import "clipmos:events"
import app "../../src"
import "../support/footage"
import "../support/harness"

// Deleting a session through the app and recorder must remove only that session: the owner deleted
// a short "Main Menu" block and lost the game he entered from the menu, and later deleted some games between
// menus and saw the menus around them merge into one. The buffer holds eight one-minute dummy segments (the
// probe fails on them, so their file times give their spans). In SPECS the menu block lies inside segment 4,
// and game B opens in the same segment with a GSI packet whose events share one timestamp, which is also the
// menu block's end.

@(private = "file")
SEGMENTS :: 8
@(private = "file")
SEGMENT_MS :: 60_000
@(private = "file")
BUFFER_AGE_MS :: 30 * 60 * 1000

// One event of the scenario, `at` ms after the buffer's start.
@(private = "file")
Spec :: struct {
	at:       i64,
	kind:     events.Kind,
	label:    string,
	map_name: string,
	mode:     string,
}

// Game A on de_dust2, a 30 s main menu inside segment 3 (180-240 s), then game B on de_cache opened by a
// packet whose session_change, round_start and kill share the ms that ends the menu block.
@(private = "file")
SPECS := [?]Spec {
	{5_000, .Session_Change, "de_dust2", "de_dust2", "competitive"},
	{30_000, .Kill, "AK-47", "de_dust2", "competitive"},
	{70_000, .Kill, "AK-47", "de_dust2", "competitive"},
	{130_000, .Headshot, "AK-47 HS", "de_dust2", "competitive"},
	{200_000, .Session_Change, events.MAIN_MENU_LABEL, "", ""},
	{230_000, .Session_Change, "de_cache", "de_cache", "competitive"},
	{230_000, .Round_Start, "Round start", "de_cache", "competitive"},
	{230_000, .Kill, "M4A1-S", "de_cache", "competitive"},
	{300_000, .Kill, "M4A1-S", "de_cache", "competitive"},
	{400_000, .Bomb_Defused, "Bomb defused", "de_cache", "competitive"},
	{470_000, .Kill, "AWP", "de_cache", "competitive"},
}

// Games between menus, as an evening in CS2 goes: de_dust2 (30-150 s) and de_mirage (200-300 s) with a menu
// before and after each, then the latest game, de_cache, from 330 s to the buffer's end.
@(private = "file")
MENU_SPECS := [?]Spec {
	{5_000, .Session_Change, events.MAIN_MENU_LABEL, "", ""},
	{30_000, .Session_Change, "de_dust2", "de_dust2", "competitive"},
	{90_000, .Kill, "AK-47", "de_dust2", "competitive"},
	{150_000, .Session_Change, events.MAIN_MENU_LABEL, "", ""},
	{200_000, .Session_Change, "de_mirage", "de_mirage", "competitive"},
	{250_000, .Kill, "AWP", "de_mirage", "competitive"},
	{300_000, .Session_Change, events.MAIN_MENU_LABEL, "", ""},
	{330_000, .Session_Change, "de_cache", "de_cache", "competitive"},
	{400_000, .Kill, "M4A1-S", "de_cache", "competitive"},
}

@(test)
deleting_a_session_keeps_its_neighbours :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {run(t, h, .One_By_One)})
}

// Deleting games A and B together (marked in the rail, one confirmation) leaves the menu between them.
@(test)
deleting_marked_sessions_keeps_the_unmarked :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {run(t, h, .Marked)})
}

// Deleting the games between menus leaves every menu its own session, and deleting the latest game leaves
// the menu before it ending where that game began.
@(test)
deleting_games_keeps_the_menus_around_them :: proc(t: ^testing.T) {
	harness.run(t, proc(t: ^testing.T, h: ^harness.Rig) {run(t, h, .Games_Between_Menus)})
}

@(private = "file")
Delete_Mode :: enum {
	One_By_One,
	Marked,
	Games_Between_Menus,
}

@(private = "file")
run :: proc(t: ^testing.T, h: ^harness.Rig, mode: Delete_Mode) {
	// The recorder runs, but never reaches for OBS or a game: auto-record and auto-launch are off, OBS's
	// port is one nothing listens on, and the GSI server takes any free port.
	options := harness.options(h)
	options.services = true
	c := config.config_default(options.paths, context.temp_allocator)
	c.auto_record = false
	c.auto_launch_obs = false
	c.obs_port = 1
	c.gsi_port = 0
	// No startup GSI installer may inspect or write the owner's Steam installation.
	clear(&c.watched_games)
	_ = os.make_directory_all(options.paths.data_dir)
	_, saved := config.config_save(c, options.paths)
	base := footage.now_ms() - BUFFER_AGE_MS
	if !testing.expect(t, saved, "could not write config.json") || !make_segments(t, c.buffer_dir, base) {
		config.paths_destroy(&options.paths)
		return
	}
	// The dummy segments are not playable, and the buffer player logs errors on them; the Editor view,
	// entered before the first turn takes in the recorder's scan, keeps it suspended, while sessions and
	// deletes work the same in either view.
	if !harness.start_with(h, options, turns = 0) {return}
	a := h.app
	app.app_set_mode(a, .Editor)

	specs := MENU_SPECS[:] if mode == .Games_Between_Menus else SPECS[:]
	for spec, i in specs {
		e := events.Event {
			id           = fmt.tprintf("event-%d", i),
			timestamp_ms = base + spec.at,
			kind         = spec.kind,
			label        = spec.label,
			game         = events.GAME_CS2,
			map_name     = spec.map_name,
			mode         = spec.mode,
			round        = -1,
			activity     = spec.map_name == "" ? "menu" : "playing",
		}
		events.store_add(&a.event_store, e)
	}
	app.services_refresh(a)
	sessions := 6 if mode == .Games_Between_Menus else 3
	have_buffer :: proc(a: ^app.App, sessions: ^int) -> bool {
		return len(app.services_segments(a)) == SEGMENTS && len(a.sessions.blocks) == sessions^
	}
	// The first scan runs ffprobe on every dummy file (it fails, and the file times are used), which takes
	// a while.
	arrived := harness.wait_with(h, &sessions, have_buffer)
	if !testing.expectf(t, arrived, "the buffer scan and %d sessions never arrived", sessions) {
		log_state(a, base)
		return
	}

	menu :: events.MAIN_MENU_LABEL
	switch mode {
	case .Marked:
		// Game A's range ends where the menu starts, game B's runs to the buffer's end; segment 1 starts
		// before A's first event and segment 4 holds the menu, so only those stay. The two games are two
		// runs, each its own delete.
		if !delete_sessions(h, {"de_dust2", "de_cache"}, 2, {1, 4}) {return}
		expect_sessions(t, a, {menu})
		expect_events(t, a, specs, {{0, 200_000}, {230_000, max(i64)}})
	case .Games_Between_Menus:
		// The two games are marked together, as the owner marked his oldest games: two runs, each going with
		// only the segment lying wholly inside it (2, 60-120 s, and 5, 240-300 s).
		if !delete_sessions(h, {"de_dust2", "de_mirage"}, 2, {1, 3, 4, 6, 7, 8}) {return}
		expect_sessions(t, a, {menu, menu, menu, "de_cache"})
		expect_events(t, a, specs, {{30_000, 150_000}, {200_000, 300_000}})
		// The latest game takes its events and its segments 7 and 8 (360-480 s) with it, but not the menu
		// before it, which still ends where de_cache began.
		if !delete_sessions(h, {"de_cache"}, 1, {1, 3, 4, 6}) {return}
		expect_sessions(t, a, {menu, menu, menu})
		if len(a.sessions.blocks) == 3 {testing.expect_value(t, a.sessions.blocks[2].end_ms, base + 330_000)}
		expect_events(t, a, specs, {{30_000, 150_000}, {200_000, 300_000}, {330_000, max(i64)}})
	case .One_By_One:
		// The menu lies inside segment 4 (180-240 s) together with game B's start, so no file may go, and
		// game B keeps its opening packet.
		if !delete_sessions(h, {menu}, 1, {1, 2, 3, 4, 5, 6, 7, 8}) {return}
		expect_sessions(t, a, {"de_dust2", "de_cache"})
		expect_events(t, a, specs, {{200_000, 230_000}})

		// Game A ends where the deleted menu began: its events go, and only the segments lying wholly inside
		// it (2 and 3; segment 1 starts before A's first event, segment 4 holds the menu's span).
		if !delete_sessions(h, {"de_dust2"}, 1, {1, 4, 5, 6, 7, 8}) {return}
		expect_sessions(t, a, {"de_cache"})
		expect_events(t, a, specs, {{0, 230_000}})
	}
}

/*
Deletes the sessions titled `titles` in one go through the app's path and waits for the recorder's
`replies` (its toasts) and for the buffer to hold exactly the numbered segments `segments`.
*/
@(private = "file")
delete_sessions :: proc(h: ^harness.Rig, titles: []string, replies: int, segments: []int) -> bool {
	t, a := h.t, h.app
	ids := make([dynamic]string, context.temp_allocator)
	for session in a.sessions.blocks {
		if slice.contains(titles, session.title) {append(&ids, session.id)}
	}
	if !testing.expectf(t, len(ids) == len(titles), "sessions %v were not all derived", titles) {return false}
	Want :: struct {
		h:        ^harness.Rig,
		toasts:   int,
		segments: []int,
	}
	want := Want{h, harness.logged(h, DELETED_TOAST) + replies, segments}
	app.sessions_delete(a, ids[:])
	answered :: proc(a: ^app.App, want: ^Want) -> bool {
		replied := harness.logged(want.h, DELETED_TOAST) >= want.toasts
		return replied && slice.equal(segment_numbers(a), want.segments)
	}
	done := harness.wait_with(h, &want, answered)
	if testing.expectf(t, done, "deleting %v: the buffer holds %v, not %v", titles, segment_numbers(a), segments) {
		return true
	}
	log_state(a, 0)
	return false
}

// The toast the recorder answers each delete with.
@(private = "file")
DELETED_TOAST :: `toast: Deleted "`

@(private = "file")
expect_sessions :: proc(t: ^testing.T, a: ^app.App, want: []string, loc := #caller_location) {
	titles := make([dynamic]string, context.temp_allocator)
	for session in a.sessions.blocks {append(&titles, session.title)}
	testing.expectf(t, slice.equal(titles[:], want), "sessions: %v, want %v", titles, want, loc = loc)
}

// Every event of `specs` outside the `gone_ranges` [from, to) (offsets from the buffer start) is still stored.
@(private = "file")
expect_events :: proc(
	t: ^testing.T,
	a: ^app.App,
	specs: []Spec,
	gone_ranges: [][2]i64,
	loc := #caller_location,
) {
	for spec, i in specs {
		gone := false
		for r in gone_ranges {gone = gone || (r[0] <= spec.at && spec.at < r[1])}
		id := fmt.tprintf("event-%d", i)
		found := false
		for e in a.event_store.events {
			if e.id == id {found = true}
		}
		testing.expectf(
			t,
			found != gone,
			"%s (%v %s at +%d s): stored %v, want %v",
			id,
			spec.kind,
			spec.label,
			spec.at / 1000,
			found,
			!gone,
			loc = loc,
		)
	}
}

// The numbers of the segments the buffer holds; frame scratch.
@(private = "file")
segment_numbers :: proc(a: ^app.App) -> []int {
	have := make([dynamic]int, context.temp_allocator)
	for segment in app.services_segments(a) {
		digits := strings.trim_suffix(strings.trim_prefix(segment.filename, "segment_"), ".mp4")
		n, _ := strconv.parse_int(digits)
		append(&have, n)
	}
	return have[:]
}

@(private = "file")
log_state :: proc(a: ^app.App, base: i64) {
	b := strings.builder_make(context.temp_allocator)
	for session in a.sessions.blocks {
		fmt.sbprintf(&b, "\n  session %q %d..%d s", session.title, (session.start_ms - base) / 1000,
			(session.end_ms - base) / 1000)
	}
	for segment in app.services_segments(a) {
		fmt.sbprintf(&b, "\n  segment %s %d..%d s", segment.filename, (segment.start_ms - base) / 1000,
			(segment.end_ms - base) / 1000)
	}
	fmt.println("state:", strings.to_string(b))
}

// Writes SEGMENTS dummy segments, back to back from `base`, with their creation and modified times set.
@(private = "file")
make_segments :: proc(t: ^testing.T, dir: string, base: i64) -> bool {
	if !testing.expect_value(t, os.make_directory_all(dir), nil) {return false}
	payload := make([]u8, 4096, context.temp_allocator)
	for i in 0 ..< SEGMENTS {
		path := footage.segment_path(dir, i)
		if !testing.expect_value(t, os.write_entire_file(path, payload), nil) {return false}
		created := base + i64(i) * SEGMENT_MS
		if !footage.set_times(t, path, created, created + SEGMENT_MS) {return false}
	}
	return true
}
