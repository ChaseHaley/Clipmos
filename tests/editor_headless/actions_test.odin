#+build windows
package editor_headless_test

import "core:strings"
import "core:testing"
import "clipmos:montage"
import app "../../src"
import "../support/harness"

// Split, Duplicate and Delete from the Editor's actions are one undo step each, and Delete selects the
// part that took the deleted one's place. An action that changes nothing is no step and keeps what redo
// holds. Undo and redo walk the steps both ways, and the selection moves off a part an undo took away.
// Needs no footage.
@(test)
editor_actions_are_undo_steps :: proc(t: ^testing.T) {
	harness.run(t, run_actions)
}

@(private = "file")
run_actions :: proc(t: ^testing.T, h: ^harness.Rig) {
	if !harness.start(h) {return}
	a := h.app
	_ = montage.add_part(&a.montage, 10_000, 14_000, "A")
	b := montage.add_part(&a.montage, 20_000, 22_000, "B")
	app.app_set_mode(a, .Editor)
	// Two of the app's turns commit what an action did to the undo history.
	harness.pump(h, 2)

	app.editor_seek(a, 1, true)
	app.editor_act(a, .Split)
	harness.pump(h, 2)
	testing.expect_value(t, labels(a), "A (A),A (B),B")
	right := a.montage.parts[1].id
	testing.expect_value(t, selected(a), right)

	app.editor_act(a, .Duplicate)
	harness.pump(h, 2)
	testing.expect_value(t, labels(a), "A (A),A (B),A (B) (copy),B")

	app.editor_act(a, .Delete)
	harness.pump(h, 2)
	testing.expect_value(t, labels(a), "A (A),A (B),B")
	testing.expect_value(t, selected(a), b)

	app.editor_act(a, .Undo)
	harness.pump(h, 2)
	testing.expect_value(t, labels(a), "A (A),A (B),A (B) (copy),B")

	// B already plays at 1x.
	app.editor_act_on(a, .Reset_Speed, b)
	harness.pump(h, 2)
	app.editor_act(a, .Redo)
	harness.pump(h, 2)
	testing.expect_value(t, labels(a), "A (A),A (B),B")

	app.editor_act(a, .Undo)
	app.editor_act(a, .Undo)
	harness.pump(h, 2)
	testing.expect_value(t, labels(a), "A (A),A (B),B")
	app.editor_select(a, right)
	app.editor_act(a, .Undo)
	harness.pump(h, 2)
	testing.expect_value(t, labels(a), "A,B")
	testing.expect_value(t, selected(a), b)

	app.editor_act(a, .Redo)
	harness.pump(h, 2)
	testing.expect_value(t, labels(a), "A (A),A (B),B")
}

// The parts' labels in order, joined by commas; frame scratch.
@(private = "file")
labels :: proc(a: ^app.App) -> string {
	names := make([]string, len(a.montage.parts), context.temp_allocator)
	for part, i in a.montage.parts {names[i] = part.label}
	return strings.join(names, ",", context.temp_allocator)
}

// The selected part's id, 0 without one.
@(private = "file")
selected :: proc(a: ^app.App) -> u64 {
	part, ok := app.editor_selected_part(a)
	return part.id if ok else 0
}
