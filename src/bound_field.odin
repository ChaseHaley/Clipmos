package main

// A text field that shows a value of the montage. While it does not have the keys it shows the value as the
// montage has it now, so an undo, an edit made elsewhere or another selection shows at once; while it has
// them, what is being typed is never overwritten. `target` is the id of what the text was typed for, and
// `focused` whether the field had the keys when last drawn, which is how leaving it is noticed.
Bound_Field :: struct {
	field:   Field,
	target:  u64,
	focused: bool,
}

/*
Draws the field for `target`, the part, track or other thing whose value reads as `model`. Returns the
text to apply and the id of what it was typed for: with `live`, after every change; otherwise on Enter or
when the field loses the keys, after which it shows the montage's value again.
*/
bound_field :: proc(
	a: ^App,
	id: Id,
	r: Rect,
	b: ^Bound_Field,
	target: u64,
	model: string,
	placeholder: string,
	live := false,
) -> (
	typed: string,
	to: u64,
	commit: bool,
) {
	if b.target != target || (!b.focused && field_text(&b.field) != model) {
		field_set(&b.field, model)
		b.target = target
	}
	changed, submitted := text_field(a, id, r, &b.field, placeholder)
	focused := a.ui.focus == id
	left := b.focused && !focused
	b.focused = focused
	typed, to = field_text(&b.field), b.target
	if live {return typed, to, changed}
	commit = submitted || left
	if commit {b.target = 0}
	return
}

// Gives the field with `id` the keys, as a click on it would.
bound_field_focus :: proc(a: ^App, id: Id) {
	a.ui.focus = id
}

bound_field_destroy :: proc(b: ^Bound_Field) {
	field_destroy(&b.field)
	b^ = {}
}
