package main

import "core:fmt"
import "core:math"
import "cosmos:input"
import "clipmos:montage"

// The fade the menu's Fade in and Fade out give an audio clip, at most half the clip.
EDITOR_FADE_SECS :: 1.0

// What the Editor does to a part, an audio clip or a track, from its keys, its right-click menu, the
// inspector, the transport and the track headers.
Editor_Action :: enum {
	Split,
	Trim_Start,
	Trim_End,
	Duplicate,
	Delete,
	Move_Left,
	Move_Right,
	Mute,
	Unmute,
	Fade_In,
	Fade_Out,
	Remove_Fade_In,
	Remove_Fade_Out,
	Reset_Speed,
	Reset_Volume,
	Move_Up,
	Move_Down,
	Delete_Track,
	Undo,
	Redo,
}

Editor_Chord :: struct {
	key:       input.Key,
	modifiers: input.Modifiers,
}

// What an action acts on when run from its keys, the transport or the inspector (editor_act).
Editor_Target :: enum {
	// The selected part or audio clip.
	Selection,
	// The selected audio clip while the playhead is inside it, else the part under the playhead.
	Playhead,
	// Nothing: Undo and Redo.
	None,
}

// How an action shows, the keys that run it (`shortcut` names them in menus and tooltips; unused chords
// are zero), what it acts on, and whether it deletes something, which shows it in red.
Editor_Action_Info :: struct {
	label:    string,
	glyph:    Glyph,
	shortcut: string,
	keys:     [3]Editor_Chord,
	target:   Editor_Target,
	danger:   bool,
}

@(rodata)
editor_actions := [Editor_Action]Editor_Action_Info {
	.Split = {"Split at playhead", .Split, "S", {{key = .S}, {key = .B}, {}}, .Playhead, false},
	.Trim_Start = {"Trim start to playhead", .None, "Q", {{key = .Q}, {}, {}}, .Playhead, false},
	.Trim_End = {"Trim end to playhead", .None, "E", {{key = .E}, {}, {}}, .Playhead, false},
	.Duplicate = {"Duplicate", .Copy, "Ctrl+D", {{.D, {.Control}}, {}, {}}, .Selection, false},
	.Delete = {"Delete", .Trash, "Del", {{key = .Delete}, {key = .Backspace}, {key = .X}}, .Selection, true},
	.Move_Left = {"Move Left", .Left, "", {}, .Selection, false},
	.Move_Right = {"Move Right", .Right, "", {}, .Selection, false},
	.Mute = {"Mute", .Mute, "", {}, .Selection, false},
	.Unmute = {"Unmute", .Volume, "", {}, .Selection, false},
	.Fade_In = {"Fade in", .Up, "", {}, .Selection, false},
	.Fade_Out = {"Fade out", .Down, "", {}, .Selection, false},
	.Remove_Fade_In = {"Remove fade in", .Close, "", {}, .Selection, false},
	.Remove_Fade_Out = {"Remove fade out", .Close, "", {}, .Selection, false},
	.Reset_Speed = {"Reset speed", .Refresh, "", {}, .Selection, false},
	.Reset_Volume = {"Reset volume", .Refresh, "", {}, .Selection, false},
	.Move_Up = {"Move up", .Up, "", {}, .Selection, false},
	.Move_Down = {"Move down", .Down, "", {}, .Selection, false},
	.Delete_Track = {"Delete track", .Trash, "", {}, .Selection, true},
	.Undo = {"Undo", .None, "Ctrl+Z", {{.Z, {.Control}}, {}, {}}, .None, false},
	.Redo = {"Redo", .None, "Ctrl+Y", {{.Y, {.Control}}, {.Z, {.Control, .Shift}}, {}}, .None, false},
}

// An action's tooltip: its label, and its shortcut in brackets when it has one.
editor_action_tip :: proc(action: Editor_Action) -> string {
	info := editor_actions[action]
	if info.shortcut == "" {return info.label}
	return fmt.tprintf("%s (%s)", info.label, info.shortcut)
}

// The width of a `kind` button showing an action's label and glyph.
editor_action_width :: proc(a: ^App, action: Editor_Action, kind := Button_Kind.Normal) -> f32 {
	info := editor_actions[action]
	return button_width(a, info.label, info.glyph, kind)
}

// Runs the actions whose keys were pressed.
editor_action_keys :: proc(a: ^App) {
	for info, action in editor_actions {
		for chord in info.keys {
			if chord == {} || !key_pressed(a, chord.key, chord.modifiers) {continue}
			editor_act(a, action)
			break
		}
	}
}

// Runs `action` on its Editor_Target, as the keys, the transport and the inspector do.
editor_act :: proc(a: ^App, action: Editor_Action) {
	target: u64
	switch editor_actions[action].target {
	case .Selection:
		target = a.editor.selected
	case .Playhead:
		target = editor_playhead_target(a)
	case .None:
	}
	editor_act_on(a, action, target)
}

// The Playhead target: the selected audio clip while the playhead is inside it, else the part under the
// playhead; 0 when there is none.
@(private = "file")
editor_playhead_target :: proc(a: ^App) -> u64 {
	t := a.editor.out_secs
	ti, ci, found := montage.find_audio_clip(a.montage, a.editor.selected)
	if found {
		c := a.montage.tracks[ti].clips[ci]
		if c.at_secs < t && t < montage.audio_clip_end(c) {return c.id}
	}
	index, _ := montage.locate_out(a.montage, t)
	if index < 0 {return 0}
	return a.montage.parts[index].id
}

// Runs `action` on the part, audio clip or track with id `target`, or on the Clip Audio track
// (montage.CLIP_AUDIO_ID); Undo and Redo take none.
editor_act_on :: proc(a: ^App, action: Editor_Action, target: u64) {
	m := &a.montage
	switch action {
	case .Undo:
		if !history_undo(a) {notify(a, .Info, "Nothing to undo")}
	case .Redo:
		if !history_redo(a) {notify(a, .Info, "Nothing to redo")}
	case .Split:
		editor_split(a, target)
	case .Trim_Start:
		editor_trim_to_playhead(a, target, .Start)
	case .Trim_End:
		editor_trim_to_playhead(a, target, .End)
	case .Duplicate:
		copy := montage.duplicate_part(m, target)
		if copy == 0 {copy = montage.duplicate_audio_clip(m, target)}
		if copy != 0 {editor_select(a, copy)}
	case .Delete:
		editor_delete(a, target)
	case .Move_Left:
		_ = montage.move_part(m, target, -1)
	case .Move_Right:
		_ = montage.move_part(m, target, 1)
	case .Mute, .Unmute:
		montage.set_muted(m, target, action == .Mute)
	case .Fade_In, .Fade_Out, .Remove_Fade_In, .Remove_Fade_Out:
		ti, ci, ok := montage.find_audio_clip(m^, target)
		if !ok {break}
		c := m.tracks[ti].clips[ci]
		fade_in, fade_out := c.fade_in_secs, c.fade_out_secs
		#partial switch action {
		case .Fade_In:
			fade_in = min(EDITOR_FADE_SECS, c.length_secs / 2)
		case .Fade_Out:
			fade_out = min(EDITOR_FADE_SECS, c.length_secs / 2)
		case .Remove_Fade_In:
			fade_in = 0
		case .Remove_Fade_Out:
			fade_out = 0
		}
		montage.set_audio_fades(m, target, fade_in, fade_out)
	case .Reset_Speed:
		editor_set_speed(a, target, 1)
	case .Reset_Volume:
		montage.set_volume(m, target, 1)
	case .Move_Up:
		_ = montage.move_track(m, target, -1)
	case .Move_Down:
		_ = montage.move_track(m, target, 1)
	case .Delete_Track:
		_ = montage.remove_track(m, target)
	}
	editor_sync(a)
}

// Sets a part's speed rounded to two decimals; montage.set_speed keeps it in range.
editor_set_speed :: proc(a: ^App, id: u64, speed: f64) {
	montage.set_speed(&a.montage, id, math.round(speed * 100) / 100)
}

// Moves one edge of a part by delta_ms, never past the footage the buffer holds; true when it moved.
editor_trim_part :: proc(a: ^App, id: u64, edge: montage.Edge, delta_ms: i64) -> bool {
	index, ok := montage.find_part(a.montage, id)
	if !ok {return false}
	lo_ms, hi_ms := editor_footage_limits(a, a.montage.parts[index])
	return montage.trim(&a.montage, id, edge, delta_ms, lo_ms, hi_ms)
}

// Splits the part or audio clip with id `id` at the playhead and selects the right half; a notice says what
// to do when the playhead is not inside it, off its edges.
@(private = "file")
editor_split :: proc(a: ^App, id: u64) {
	if id == 0 {return}
	t := a.editor.out_secs
	if _, _, audio := montage.find_audio_clip(a.montage, id); audio {
		if right := montage.split_audio_clip(&a.montage, id, t); right != 0 {
			editor_select(a, right)
			return
		}
	} else if index, found := montage.find_part(a.montage, id); found {
		under, _ := montage.locate_out(a.montage, t)
		if under == index && montage.split_at(&a.montage, t) {
			editor_select(a, a.montage.parts[index + 1].id)
			return
		}
	}
	notify(a, .Info, "Move the playhead inside the clip (off its edges) to split it")
}

// Trims the start (or end) of the audio clip or part with id `id` to the playhead, which must be inside it.
// A part's track closes up behind the cut, so the playhead then shows the frame after it.
@(private = "file")
editor_trim_to_playhead :: proc(a: ^App, id: u64, edge: montage.Edge) {
	t := a.editor.out_secs
	if _, _, audio := montage.find_audio_clip(a.montage, id); audio {
		montage.trim_audio_clip(&a.montage, id, edge, t)
		return
	}
	index, at_ms := montage.locate_out(a.montage, t)
	if index < 0 || a.montage.parts[index].id != id {return}
	part := a.montage.parts[index]
	if !editor_trim_part(a, id, edge, at_ms - (part.start_ms if edge == .Start else part.end_ms)) {return}
	editor_select(a, id)
	editor_seek(a, montage.out_of_part(a.montage, index) if edge == .Start else t, true)
}

// Removes the part or audio clip with id `id`. A part's track closes up and the part that took its place
// is selected next.
@(private = "file")
editor_delete :: proc(a: ^App, id: u64) {
	if index, found := montage.find_part(a.montage, id); found {
		_ = montage.remove_part(&a.montage, id)
		editor_select_part_at(a, index)
	} else {
		_ = montage.remove_audio_clip(&a.montage, id)
	}
}
