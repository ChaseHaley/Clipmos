package main

import "clipmos:montage"

// How many montage edits undo can take back.
HISTORY_LIMIT :: 100

// The montage's undo history: deep copies of the montage before each committed edit (undo, oldest first),
// and of the states undone since the last edit (redo, most recently undone last). `base` is a copy of the
// montage as of the last commit, which becomes the undo step of the next one. Every edit reports itself
// through montage_changed; it is committed once no mouse button is held and no text field has the keys,
// so a drag or a typed label is one step.
Montage_History :: struct {
	undo, redo: [dynamic]montage.Montage,
	base:       montage.Montage,
	pending:    bool,
}

// Starts the history at the loaded montage.
history_init :: proc(a: ^App) {
	h := &a.history
	h.undo = make([dynamic]montage.Montage)
	h.redo = make([dynamic]montage.Montage)
	h.base = montage.montage_clone(a.montage)
}

history_destroy :: proc(a: ^App) {
	h := &a.history
	for &m in h.undo {montage.montage_destroy(&m)}
	for &m in h.redo {montage.montage_destroy(&m)}
	delete(h.undo)
	delete(h.redo)
	montage.montage_destroy(&h.base)
	h^ = {}
}

// Commits a pending edit once the gesture that made it is over.
history_poll :: proc(a: ^App) {
	if a.history.pending && a.ui.mouse_down == {} && !text_focused(a) {history_commit(a)}
}

// Takes back the last edit, including one still pending; false when there is none.
history_undo :: proc(a: ^App) -> bool {
	h := &a.history
	if h.pending {history_commit(a)}
	if len(h.undo) == 0 {return false}
	append(&h.redo, a.montage)
	a.montage = pop(&h.undo)
	history_restored(a)
	return true
}

// Makes the last undone edit again; false when there is none.
history_redo :: proc(a: ^App) -> bool {
	h := &a.history
	if h.pending || len(h.redo) == 0 {return false}
	append(&h.undo, a.montage)
	a.montage = pop(&h.redo)
	history_restored(a)
	return true
}

// Records the montage as one step: what it was before the edit goes on the undo list, the redo list is
// dropped, and the base moves to now.
@(private = "file")
history_commit :: proc(a: ^App) {
	h := &a.history
	h.pending = false
	if len(h.undo) == HISTORY_LIMIT {
		montage.montage_destroy(&h.undo[0])
		ordered_remove(&h.undo, 0)
	}
	append(&h.undo, h.base)
	for &m in h.redo {montage.montage_destroy(&m)}
	clear(&h.redo)
	h.base = montage.montage_clone(a.montage)
}

// After undo or redo put another montage in place: the base follows it, it is saved like any edit, and the
// Editor's selection and fields catch up with it.
@(private = "file")
history_restored :: proc(a: ^App) {
	h := &a.history
	montage.montage_destroy(&h.base)
	h.base = montage.montage_clone(a.montage)
	a.montage.changed = true
	montage_save_soon(a)
	editor_montage_replaced(a)
}
