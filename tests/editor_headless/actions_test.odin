#+build windows
package editor_headless_test

import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "clipmos:config"
import "clipmos:montage"
import app "../../src"

// Split, Duplicate and Delete from the Editor's actions are one undo step each, and Delete selects the
// part that took the deleted one's place. An action that changes nothing is no step and keeps what redo
// holds. Undo and redo walk the steps both ways, and the selection moves off a part an undo took away.
// Needs no footage.
@(test)
editor_actions_are_undo_steps :: proc(t: ^testing.T) {
	root, temp_error := os.make_directory_temp("", "clipmos-actions-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(root)
	defer {_ = os.remove_all(root)}
	// mpv's Direct3D 11 setup throws and catches C++ exceptions, which stop a test on its own thread, so the
	// app runs on a thread of its own (see tests/mpv_headless).
	worker := thread.create_and_start_with_poly_data2(t, root, run_actions, context)
	thread.join(worker)
	thread.destroy(worker)
}

@(private = "file")
run_actions :: proc(t: ^testing.T, root: string) {
	data, _ := os.join_path({root, "data"}, context.allocator)
	defer delete(data)
	videos, _ := os.join_path({root, "videos"}, context.allocator)
	defer delete(videos)
	a := new(app.App)
	defer free(a)
	options := app.App_Options {
		paths    = config.paths_at(data, videos),
		services = false,
		app_id   = app.TEST_APP_ID,
	}
	started := app.app_init(a, .Warp, options)
	defer app.app_destroy(a)
	if !testing.expect(t, started, "Clipmos did not start") {return}
	_ = montage.add_part(&a.montage, 10_000, 14_000, "A")
	b := montage.add_part(&a.montage, 20_000, 22_000, "B")
	a.mode = .Editor
	app.editor_enter(a)
	settle(a)

	a.editor.out_secs = 1
	app.editor_act(a, .Split, app.editor_playhead_target(a))
	settle(a)
	testing.expect_value(t, labels(a), "A (A),A (B),B")
	right := a.montage.parts[1].id
	testing.expect_value(t, a.editor.selected, right)

	app.editor_act(a, .Duplicate, a.editor.selected)
	settle(a)
	testing.expect_value(t, labels(a), "A (A),A (B),A (B) (copy),B")

	app.editor_act(a, .Delete, a.editor.selected)
	settle(a)
	testing.expect_value(t, labels(a), "A (A),A (B),B")
	testing.expect_value(t, a.editor.selected, b)

	app.editor_act(a, .Undo, 0)
	settle(a)
	testing.expect_value(t, labels(a), "A (A),A (B),A (B) (copy),B")

	// B already plays at 1x.
	app.editor_act(a, .Reset_Speed, b)
	settle(a)
	app.editor_act(a, .Redo, 0)
	settle(a)
	testing.expect_value(t, labels(a), "A (A),A (B),B")

	app.editor_act(a, .Undo, 0)
	app.editor_act(a, .Undo, 0)
	settle(a)
	testing.expect_value(t, labels(a), "A (A),A (B),B")
	app.editor_select(a, right)
	app.editor_act(a, .Undo, 0)
	settle(a)
	testing.expect_value(t, labels(a), "A,B")
	testing.expect_value(t, a.editor.selected, b)

	app.editor_act(a, .Redo, 0)
	settle(a)
	testing.expect_value(t, labels(a), "A (A),A (B),B")
}

// Runs two of the app's turns, which commit what the actions did to the undo history.
@(private = "file")
settle :: proc(a: ^app.App) {
	for _ in 0 ..< 2 {
		a.dirty = true
		app.app_tick(a)
		free_all(context.temp_allocator)
	}
}

// The parts' labels in order, joined by commas; frame scratch.
@(private = "file")
labels :: proc(a: ^app.App) -> string {
	names := make([]string, len(a.montage.parts), context.temp_allocator)
	for part, i in a.montage.parts {names[i] = part.label}
	return strings.join(names, ",", context.temp_allocator)
}
