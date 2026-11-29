#+build windows
package session_delete_headless_test

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import w "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"
import "clipmos:config"
import "clipmos:events"
import app "../../src"

// Deleting a session through the app's real path (services_delete_session, the recorder thread, its
// Deleted_Range reply) must remove only that session: the owner deleted a short "Main Menu" block and lost
// the game he entered from the menu. The buffer is eight one-minute dummy segments (the probe fails on them,
// so their file times give their spans); the menu block lies inside segment 4, and game B opens in the same
// segment with a GSI packet whose events share one timestamp, which is also the menu block's end.

foreign import kernel32 "system:kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	SetFileTime :: proc(file: w.HANDLE, creation, last_access, last_write: ^w.FILETIME) -> w.BOOL ---
}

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

@(test)
deleting_a_session_keeps_its_neighbours :: proc(t: ^testing.T) {
	in_app_thread(t, .One_By_One)
}

// Deleting games A and B together (marked in the rail, one confirmation) leaves the menu between them.
@(test)
deleting_marked_sessions_keeps_the_unmarked :: proc(t: ^testing.T) {
	in_app_thread(t, .Marked)
}

@(private = "file")
Delete_Mode :: enum {
	One_By_One,
	Marked,
}

@(private = "file")
in_app_thread :: proc(t: ^testing.T, mode: Delete_Mode) {
	root, temp_error := os.make_directory_temp("", "clipmos-session-delete-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(root)
	defer {_ = os.remove_all(root)}
	// The app runs on a thread of its own, as in tests/app_headless (render setup may raise C++ exceptions).
	worker := thread.create_and_start_with_poly_data3(t, root, mode, run, context)
	thread.join(worker)
	thread.destroy(worker)
}

@(private = "file")
run :: proc(t: ^testing.T, root: string, mode: Delete_Mode) {
	data, _ := os.join_path({root, "data"}, context.allocator)
	defer delete(data)
	videos, _ := os.join_path({root, "videos"}, context.allocator)
	defer delete(videos)
	paths := config.paths_at(data, videos)

	// The recorder runs, but never reaches for OBS or a game: auto-record and auto-launch are off, OBS's
	// port is one nothing listens on, and the GSI server takes any free port.
	c := config.config_default(paths)
	c.auto_record = false
	c.auto_launch_obs = false
	c.obs_port = 1
	c.gsi_port = 0
	_ = os.make_directory_all(data)
	_, saved := config.config_save(c, paths)
	if !testing.expect(t, saved, "could not write config.json") {return}

	base := time.time_to_unix_nano(time.now()) / i64(time.Millisecond) - BUFFER_AGE_MS
	if !make_segments(t, c.buffer_dir, base) {return}
	config.config_destroy(&c)

	a := new(app.App)
	defer free(a)
	started := app.app_init(a, .Warp, {paths = paths, services = true, silent = true, app_id = app.TEST_APP_ID})
	defer app.app_destroy(a)
	if !testing.expect(t, started, "Clipmos did not start") {return}
	// The dummy segments are not playable, and the buffer player logs errors on them; the Editor view
	// keeps it suspended, while sessions and deletes work the same in either view.
	app.app_set_mode(a, .Editor)

	for spec, i in SPECS {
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
	a.services.sessions_dirty = true
	app.services_refresh(a)
	have_buffer :: proc(a: ^app.App) -> bool {
		return app.services_snapshot(a) != nil && len(app.services_snapshot(a).buffer.segments) == SEGMENTS && len(a.sessions) == 3
	}
	// The first scan runs ffprobe on every dummy file (it fails, and the file times are used), which takes
	// a while, so the wait is generous.
	if !testing.expect(t, pump(a, 4000, have_buffer), "the buffer scan and three sessions never arrived") {
		log_state(t, a, base)
		return
	}

	if mode == .Marked {
		// Game A's range ends where the menu starts, game B's runs to the buffer's end; segment 1 starts
		// before A's first event and segment 4 holds the menu, so only those stay.
		if !delete_sessions(t, a, {"de_dust2", "de_cache"}) {return}
		expect_sessions(t, a, {events.MAIN_MENU_LABEL})
		expect_events(t, a, {{0, 200_000}, {230_000, max(i64)}})
		expect_segments(t, a, {1, 4})
		return
	}

	// The menu lies inside segment 4 (180-240 s) together with game B's start, so no file may go, and
	// game B keeps its opening packet.
	if !delete_sessions(t, a, {events.MAIN_MENU_LABEL}) {return}
	expect_sessions(t, a, {"de_dust2", "de_cache"})
	expect_events(t, a, {{200_000, 230_000}})
	expect_segments(t, a, {1, 2, 3, 4, 5, 6, 7, 8})

	// Game A now runs to game B's start: its events go, and only the segments lying wholly inside it
	// (2 and 3; segment 1 starts before A's first event, segment 4 holds B's start).
	if !delete_sessions(t, a, {"de_dust2"}) {return}
	expect_sessions(t, a, {"de_cache"})
	expect_events(t, a, {{0, 230_000}})
	expect_segments(t, a, {1, 4, 5, 6, 7, 8})
}

// Deletes the sessions titled `titles` in one go through the app's path and waits for the recorder's
// replies and the rescan after them.
@(private = "file")
delete_sessions :: proc(t: ^testing.T, a: ^app.App, titles: []string) -> bool {
	ids := make([dynamic]string, context.temp_allocator)
	for session in a.sessions {
		if slice.contains(titles, session.title) {append(&ids, session.id)}
	}
	if !testing.expectf(t, len(ids) == len(titles), "sessions %v were not all derived", titles) {return false}
	app.sessions_delete(a, ids[:])
	answered :: proc(a: ^app.App) -> bool {return a.services.deletes_pending == 0 && !a.services.sessions_dirty}
	if !testing.expectf(t, pump(a, 4000, answered), "the recorder never answered deleting %v", titles) {
		return false
	}
	// The reply's rescan snapshot was posted right behind it; a few more turns take it in.
	_ = pump(a, 20, nil)
	return true
}

@(private = "file")
expect_sessions :: proc(t: ^testing.T, a: ^app.App, want: []string, loc := #caller_location) {
	titles := make([dynamic]string, context.temp_allocator)
	for session in a.sessions {append(&titles, session.title)}
	testing.expectf(t, slice.equal(titles[:], want), "sessions: %v, want %v", titles, want, loc = loc)
}

// Every scenario event outside the `gone_ranges` [from, to) (offsets from the buffer start) is still stored.
@(private = "file")
expect_events :: proc(t: ^testing.T, a: ^app.App, gone_ranges: [][2]i64, loc := #caller_location) {
	for spec, i in SPECS {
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

// The buffer holds exactly the numbered segments `want`.
@(private = "file")
expect_segments :: proc(t: ^testing.T, a: ^app.App, want: []int, loc := #caller_location) {
	have := make([dynamic]int, context.temp_allocator)
	if app.services_snapshot(a) != nil {
		for segment in app.services_snapshot(a).buffer.segments {
			digits := strings.trim_suffix(strings.trim_prefix(segment.filename, "segment_"), ".mp4")
			n, _ := strconv.parse_int(digits)
			append(&have, n)
		}
	}
	testing.expectf(t, slice.equal(have[:], want), "segments: %v, want %v", have, want, loc = loc)
}

@(private = "file")
log_state :: proc(t: ^testing.T, a: ^app.App, base: i64) {
	b := strings.builder_make(context.temp_allocator)
	for session in a.sessions {
		fmt.sbprintf(&b, "\n  session %q %d..%d s", session.title, (session.start_ms - base) / 1000, (session.end_ms - base) / 1000)
	}
	if app.services_snapshot(a) != nil {
		for segment in app.services_snapshot(a).buffer.segments {
			fmt.sbprintf(&b, "\n  segment %s %d..%d s", segment.filename, (segment.start_ms - base) / 1000, (segment.end_ms - base) / 1000)
		}
	}
	fmt.println("state:", strings.to_string(b))
}

// Gives the app up to `frames` turns of its loop, stopping once `done` holds; reports whether it did.
@(private = "file")
pump :: proc(a: ^app.App, frames: int, done: proc(a: ^app.App) -> bool) -> bool {
	for _ in 0 ..< frames {
		a.dirty = true
		app.app_tick(a)
		free_all(context.temp_allocator)
		if done != nil && done(a) {return true}
		time.sleep(10 * time.Millisecond)
	}
	return done == nil
}

// Writes SEGMENTS dummy segments, back to back from `base`, with their creation and modified times set.
@(private = "file")
make_segments :: proc(t: ^testing.T, dir: string, base: i64) -> bool {
	if !testing.expect_value(t, os.make_directory_all(dir), nil) {return false}
	payload := make([]u8, 4096, context.temp_allocator)
	for i in 0 ..< SEGMENTS {
		path := fmt.tprintf("%s/segment_%d.mp4", dir, i + 1)
		if !testing.expect_value(t, os.write_entire_file(path, payload), nil) {return false}
		created := base + i64(i) * SEGMENT_MS
		if !set_times(t, path, created, created + SEGMENT_MS) {return false}
	}
	return true
}

@(private = "file")
file_time :: proc(ms: i64) -> w.FILETIME {
	ticks := u64(ms + 11_644_473_600_000) * 10_000
	return {dwLowDateTime = w.DWORD(ticks & 0xFFFF_FFFF), dwHighDateTime = w.DWORD(ticks >> 32)}
}

@(private = "file")
set_times :: proc(t: ^testing.T, path: string, created_ms, modified_ms: i64) -> bool {
	handle := w.CreateFileW(
		w.utf8_to_wstring(path, context.temp_allocator),
		w.FILE_WRITE_ATTRIBUTES,
		w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE,
		nil,
		w.OPEN_EXISTING,
		w.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	if !testing.expectf(t, handle != w.INVALID_HANDLE_VALUE, "could not open %s", path) {return false}
	defer w.CloseHandle(handle)
	creation, last_write := file_time(created_ms), file_time(modified_ms)
	return testing.expectf(t, bool(SetFileTime(handle, &creation, nil, &last_write)), "could not time %s", path)
}
