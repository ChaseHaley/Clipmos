package main

import "clipmos:montage"

// How many montage edits undo can take back.
HISTORY_LIMIT :: 100

// The montage's undo history: deep copies of the montage before each committed edit (undo, oldest first),
// and of the states undone since the last edit (redo, most recently undone last). `base` is a copy of the
// montage as of the last commit, which becomes the undo step of the next one. An edit is pending while the
// montage's revision differs from the base's, and is committed once no mouse button is held and no text
// field has the keys, so a drag or a typed label is one step. `epoch` moves on with every undo and redo,
// which put another montage in place.
Montage_History :: struct {
	undo, redo: [dynamic]montage.Montage,
	base:       montage.Montage,
	epoch:      u64,
}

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
	if history_pending(a) && a.ui.mouse_down == {} && !text_focused(a) {history_commit(a)}
}

// Takes back the last edit, including one still pending; false when there is none.
history_undo :: proc(a: ^App) -> bool {
	h := &a.history
	if history_pending(a) {history_commit(a)}
	if len(h.undo) == 0 {return false}
	append(&h.redo, a.montage)
	history_restore(a, pop(&h.undo))
	return true
}

// Makes the last undone edit again; false when there is none.
history_redo :: proc(a: ^App) -> bool {
	h := &a.history
	if history_pending(a) || len(h.redo) == 0 {return false}
	append(&h.undo, a.montage)
	history_restore(a, pop(&h.redo))
	return true
}

// Records the length of the audio file at `path`, which its analysis just found, on the montage and on
// every state the history holds. It is a fact about the file rather than an edit: it is saved, but makes
// no undo step and does not join a pending one.
montage_learn_file_secs :: proc(a: ^App, path: string, secs: f64) {
	h := &a.history
	pending := history_pending(a)
	base_revision := h.base.revision
	montage.set_audio_file_secs(&a.montage, path, secs)
	montage.set_audio_file_secs(&h.base, path, secs)
	for &m in h.undo {montage.set_audio_file_secs(&m, path, secs)}
	for &m in h.redo {montage.set_audio_file_secs(&m, path, secs)}
	h.base.revision = base_revision if pending else a.montage.revision
}

@(private = "file")
history_pending :: proc(a: ^App) -> bool {
	return a.montage.revision != a.history.base.revision
}

// Records the montage as one step: what it was before the edit goes on the undo list, the redo list is
// dropped, and the base moves to now.
@(private = "file")
history_commit :: proc(a: ^App) {
	h := &a.history
	if len(h.undo) == HISTORY_LIMIT {
		montage.montage_destroy(&h.undo[0])
		ordered_remove(&h.undo, 0)
	}
	append(&h.undo, h.base)
	for &m in h.redo {montage.montage_destroy(&m)}
	clear(&h.redo)
	h.base = montage.montage_clone(a.montage)
}

// Puts `m` in place of the montage, which the caller has kept. It gets a revision past every earlier one,
// so it is saved like any edit, and the base follows it.
@(private = "file")
history_restore :: proc(a: ^App, m: montage.Montage) {
	h := &a.history
	revision := a.montage.revision
	a.montage = m
	a.montage.revision = revision + 1
	montage.montage_destroy(&h.base)
	h.base = montage.montage_clone(a.montage)
	h.epoch += 1
}
