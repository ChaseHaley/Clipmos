package main

// The Buffer view's actions (spec-buffer-ui 4.8, 4.9, 6.1). The dock's buttons, the keyboard shortcuts, the
// timeline menu and their tooltips all read BUFFER_ACTIONS and buffer_action_enabled, and act through
// buffer_action_run, so an action's label, key and preconditions exist once. The clip range they edit is a
// timeline.Range; the procs here only supply what the app knows (the buffer's end, the settings).

import "core:fmt"
import "cosmos:input"
import "clipmos:montage"
import "clipmos:timeline"

Buffer_Action :: enum {
	Play_Pause,
	Back_5s,
	Step_Back,
	Step_Forward,
	Forward_5s,
	Slower,
	Faster,
	Volume_Up,
	Volume_Down,
	Start_Clip,
	End_Clip,
	Clear_Range,
	Play_Clip,
	Bookmark,
	Add_To_Editor,
	Copy_Clip,
	Export_Clip,
	Zoom_In,
	Zoom_Out,
	Fit,
	Fit_Session,
	Fullscreen,
}

Key_Chord :: struct {
	key:       input.Key,
	modifiers: input.Modifiers,
}

/*
What a Buffer action shows and which keys run it. `label` is its button text, `menu` its timeline menu text
("" when the menu does not offer it), `tip` its tooltip before the key `hint`. `keys` lists the chords
shortcuts_frame runs it on (.Unidentified for none); Space and the frame keys are bound by their hold
machines in shortcuts_frame instead, so their rows carry only the hint.
*/
Buffer_Action_Info :: struct {
	label: string,
	menu:  string,
	glyph: Glyph,
	tip:   string,
	hint:  string,
	keys:  [3]Key_Chord,
}

@(rodata)
BUFFER_ACTIONS := [Buffer_Action]Buffer_Action_Info {
	.Play_Pause = {label = "Play", glyph = .Play, tip = "Play", hint = "Space", keys = {{key = .K}, {}, {}}},
	.Back_5s = {glyph = .Rewind, tip = "Back 5 seconds", hint = "Left", keys = {{key = .Arrow_Left}, {}, {}}},
	.Step_Back = {glyph = .Step_Back, tip = "Previous frame", hint = ","},
	.Step_Forward = {glyph = .Step_Forward, tip = "Next frame", hint = "."},
	.Forward_5s = {
		glyph = .Fast_Forward,
		tip = "Forward 5 seconds",
		hint = "Right",
		keys = {{key = .Arrow_Right}, {}, {}},
	},
	.Slower = {tip = "Slower", hint = "[", keys = {{key = .Bracket_Left}, {}, {}}},
	.Faster = {tip = "Faster", hint = "]", keys = {{key = .Bracket_Right}, {}, {}}},
	.Volume_Up = {tip = "Louder", hint = "Up", keys = {{key = .Arrow_Up}, {}, {}}},
	.Volume_Down = {tip = "Quieter", hint = "Down", keys = {{key = .Arrow_Down}, {}, {}}},
	.Start_Clip = {
		label = "Start clip",
		menu = "Start clip here",
		glyph = .Scissors,
		tip = "Start clip at the playhead",
		hint = "I",
		keys = {{key = .I}, {}, {}},
	},
	.End_Clip = {
		label = "End clip",
		menu = "End clip here",
		glyph = .Scissors,
		tip = "End clip at the playhead",
		hint = "O",
		keys = {{key = .O}, {}, {}},
	},
	.Clear_Range = {
		label = "Clear clip range",
		menu = "Clear clip range",
		glyph = .Close,
		tip = "Clear the clip range",
		hint = "X",
		keys = {{key = .X}, {}, {}},
	},
	.Play_Clip = {label = "Play clip", glyph = .Play, tip = "Play the clip range from its start"},
	.Bookmark = {
		label = "Bookmark",
		menu = "Add bookmark here",
		glyph = .Bookmark,
		tip = "Bookmark at the playhead",
		hint = "B",
		keys = {{key = .B}, {}, {}},
	},
	.Add_To_Editor = {
		label = "Add to Editor",
		menu = "Add selection to Editor",
		glyph = .Plus,
		tip = "Add the clip range to the Editor",
		hint = "M",
		keys = {{key = .M}, {}, {}},
	},
	.Copy_Clip = {
		label = "Copy clip",
		glyph = .Copy,
		tip = "Copy the clip to the clipboard",
		hint = "Ctrl+C",
		keys = {{.C, {.Control}}, {}, {}},
	},
	.Export_Clip = {
		label = "Export clip",
		glyph = .Scissors,
		tip = "Export the clip",
		hint = "Ctrl+S",
		keys = {{.S, {.Control}}, {}, {}},
	},
	.Zoom_In = {
		glyph = .Zoom_In,
		tip = "Zoom in",
		hint = "+",
		keys = {{key = .Equal}, {.Equal, {.Shift}}, {key = .Numpad_Add}},
	},
	.Zoom_Out = {
		glyph = .Zoom_Out,
		tip = "Zoom out",
		hint = "-",
		keys = {{key = .Minus}, {key = .Numpad_Subtract}, {}},
	},
	.Fit = {
		label = "Fit",
		tip = "Fit the whole buffer",
		hint = "0",
		keys = {{key = .Digit_0}, {key = .Numpad_0}, {}},
	},
	.Fit_Session = {
		label = "Session",
		tip = "Zoom to fit the current session",
		hint = "Shift+0",
		keys = {{.Digit_0, {.Shift}}, {}, {}},
	},
	.Fullscreen = {glyph = .Fullscreen, tip = "Fullscreen", hint = "F", keys = {{key = .F}, {key = .F11}, {}}},
}

// How far the skip actions seek, in milliseconds.
SEEK_STEP_MS :: 5000

// The length of the range a Start clip opens on an empty range when the automatic clip end is on.
AUTO_CLIP_MS :: 30_000

// What an action on the clip range says when there is no range to act on.
RANGE_UNSET_TEXT :: "Set Start clip and End clip first"

// buffer_action_info is the action's row as it shows now: Play_Pause reads Pause while playing, Fullscreen
// Exit fullscreen while fullscreen, and Fit_Session names the session.
buffer_action_info :: proc(a: ^App, action: Buffer_Action) -> Buffer_Action_Info {
	info := BUFFER_ACTIONS[action]
	#partial switch action {
	case .Play_Pause:
		if viewer_playing(a) {info.label, info.glyph, info.tip = "Pause", .Pause, "Pause"}
	case .Fullscreen:
		if app_fullscreen(a) {info.glyph, info.tip = .Exit_Fullscreen, "Exit fullscreen"}
	case .Fit_Session:
		if i := services_current_session(a); i >= 0 {
			info.tip = fmt.tprintf(`Zoom to fit "%s"`, a.sessions[i].title)
		}
	}
	return info
}

// buffer_action_tip is the action's tooltip with its key, valid for this frame.
buffer_action_tip :: proc(a: ^App, action: Buffer_Action) -> string {
	info := buffer_action_info(a, action)
	if info.hint == "" {return info.tip}
	return fmt.tprintf("%s (%s)", info.tip, info.hint)
}

/*
Whether `action` can run now, at absolute time `at_ms` when given (the timeline menu's clicked time) and
otherwise at the playhead. Nothing runs under a modal; the transport needs footage, the clip range actions
a range, and Start/End clip a time to set.
*/
buffer_action_enabled :: proc(a: ^App, action: Buffer_Action, at_ms: Maybe(i64) = nil) -> bool {
	if modal_open(a) {return false}
	_, has_current := viewer_current_ms(a)
	valid := range_valid(a)
	view, scale := a.timeline.view, timeline_scale(a)
	switch action {
	case .Play_Pause, .Back_5s, .Step_Back, .Step_Forward, .Forward_5s:
		return has_current || viewer_previewing(a)
	case .Volume_Up, .Volume_Down:
		// The quality popup takes Up and Down while it is open.
		return !a.export_quality.open
	case .Start_Clip, .End_Clip:
		_, given := at_ms.?
		return given || has_current
	case .Clear_Range:
		return a.buf.range.has_in || a.buf.range.has_out
	case .Play_Clip:
		return has_current && valid
	case .Add_To_Editor:
		return valid
	case .Copy_Clip, .Export_Clip:
		return valid && !jobs_busy(a)
	case .Zoom_In:
		return timeline.view_can_zoom(view, scale, true)
	case .Zoom_Out, .Fit:
		return timeline.view_can_zoom(view, scale, false)
	case .Slower, .Faster, .Bookmark, .Fit_Session, .Fullscreen:
		return true
	}
	return false
}

/*
Runs `action` when it is enabled, at `at_ms` when given and otherwise where buffer_action_ms says. The zoom
actions zoom about the playhead (about the window's centre when the playhead is outside it); the Fit actions
change only the view.
*/
buffer_action_run :: proc(a: ^App, action: Buffer_Action, at_ms: Maybe(i64) = nil) {
	if !buffer_action_enabled(a, action, at_ms) {return}
	switch action {
	case .Play_Pause:
		viewer_toggle_play(a)
	case .Back_5s:
		buffer_seek_by(a, -SEEK_STEP_MS)
	case .Forward_5s:
		buffer_seek_by(a, SEEK_STEP_MS)
	case .Step_Back:
		viewer_step_frame(a, false)
	case .Step_Forward:
		viewer_step_frame(a, true)
	case .Slower:
		buffer_step_speed(a, -1)
	case .Faster:
		buffer_step_speed(a, 1)
	case .Volume_Up:
		volume_nudge(a, 1)
	case .Volume_Down:
		volume_nudge(a, -1)
	case .Start_Clip:
		mark_in(a, buffer_action_ms(a, at_ms))
	case .End_Clip:
		mark_out(a, buffer_action_ms(a, at_ms))
	case .Clear_Range:
		clear_range(a)
	case .Play_Clip:
		viewer_play_clip(a)
	case .Bookmark:
		services_add_bookmark(a, buffer_action_ms(a, at_ms))
	case .Add_To_Editor:
		buffer_add_range_to_montage(a)
	case .Copy_Clip:
		export_quality_toggle(a, .Clip, .Copy)
	case .Export_Clip:
		export_quality_toggle(a, .Clip, .Save)
	case .Zoom_In:
		timeline_zoom(a, timeline.BUTTON_ZOOM, viewer_position_secs(a))
	case .Zoom_Out:
		timeline_zoom(a, 1 / timeline.BUTTON_ZOOM, viewer_position_secs(a))
	case .Fit:
		timeline_fit(a)
	case .Fit_Session:
		timeline_fit_session(a)
	case .Fullscreen:
		app_toggle_fullscreen(a)
	}
}

// buffer_action_ms is when an action acts: `at_ms` when given, else the playhead, else the buffer's newest
// moment, else now (E20).
buffer_action_ms :: proc(a: ^App, at_ms: Maybe(i64) = nil) -> i64 {
	if ms, ok := at_ms.?; ok {return ms}
	if ms, ok := viewer_current_ms(a); ok {return ms}
	if len(services_segments(a)) > 0 {return services_snapshot(a).buffer.newest_ms}
	return services_now_ms(a)
}

// mark_in sets the clip start (4.8, E5); on an empty range it also opens AUTO_CLIP_MS of it, up to the
// buffer's end, unless the user turned the automatic clip end off.
mark_in :: proc(a: ^App, ms: i64) {
	_, buffer_end, has_track := timeline.track_span(a.track)
	auto_len := i64(AUTO_CLIP_MS) if a.config.auto_clip_bounds && has_track else 0
	timeline.range_mark_in(&a.buf.range, ms, auto_len, buffer_end)
}

mark_out :: proc(a: ^App, ms: i64) {
	timeline.range_mark_out(&a.buf.range, ms)
}

clear_range :: proc(a: ^App) {
	timeline.range_clear(&a.buf.range)
}

range_valid :: proc(a: ^App) -> bool {
	return timeline.range_valid(a.buf.range)
}

// range_length_text is the clip range's length as `m:ss`, valid for this frame.
range_length_text :: proc(a: ^App) -> string {
	return timeline_duration_text(f64(timeline.range_duration_ms(a.buf.range)) / 1000)
}

// Seeks the buffer `delta_ms` from the playhead; in fullscreen the timeline comes out briefly to show where.
buffer_seek_by :: proc(a: ^App, delta_ms: i64) {
	if ms, ok := viewer_current_ms(a); ok {
		viewer_seek_ms(a, ms + delta_ms)
		fullscreen_flash(a, .Bottom)
	}
}

// Appends the valid clip range to the Editor as a part labelled by its start clock and length (spec-buffer-ui
// 5.1); the range stays set. In fullscreen the right rail comes out briefly to show it.
@(private = "file")
buffer_add_range_to_montage :: proc(a: ^App) {
	r := a.buf.range
	label := fmt.tprintf("%s (%s)", timeline_clock_text(r.in_ms), range_length_text(a))
	if montage.add_part(&a.montage, r.in_ms, r.out_ms, label) == 0 {
		return
	}
	fullscreen_flash(a, .Right)
	notify(a, .Success, "Added clip to Editor")
}

// Moves the playback speed one step through VIEWER_SPEEDS, from the one nearest the current speed.
@(private = "file")
buffer_step_speed :: proc(a: ^App, step: int) {
	speeds := VIEWER_SPEEDS
	current := viewer_speed(a)
	nearest := 0
	for speed, i in speeds {
		if abs(speed - current) < abs(speeds[nearest] - current) {nearest = i}
	}
	viewer_set_speed(a, speeds[clamp(nearest + step, 0, len(speeds) - 1)])
}
