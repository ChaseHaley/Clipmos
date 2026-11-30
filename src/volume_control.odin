package main

// The volume control of the dock (the Buffer viewer's volume) and of the Editor's transport (its master
// volume): a speaker button that mutes and unmutes, with the level's slider beside it or, folded, in a popup
// above it. The wheel over any of it, and Up and Down, move the level VOLUME_STEP.

import "core:fmt"
import "core:math"
import "clipmos:config"

// How many percent one wheel notch or an Up or Down key moves a volume.
VOLUME_STEP :: 5

// The slider's width beside the speaker and in the popup, and the gap before the inline one, in DIPs.
@(private = "file")
VOLUME_SLIDER_W :: 80
@(private = "file")
VOLUME_POPUP_SLIDER_W :: 120
@(private = "file")
VOLUME_GAP :: 5

// The volume a control sets: the Buffer viewer's, or the Editor preview's master.
Volume_Of :: enum {
	Viewer,
	Editor_Master,
}

// A control's name in its tooltips and its controls: the speaker (which anchors the popup), the inline
// slider, and the popup's mute button and slider.
@(private = "file")
Volume_Names :: struct {
	name, speaker, slider, popup_mute, popup_slider: string,
}

@(private = "file")
VOLUME_NAMES :: [Volume_Of]Volume_Names {
	.Viewer = {"Volume", "dock.volume", "dock.volume_slider", "volume_popup.mute", "volume_popup.slider"},
	.Editor_Master = {
		"Master volume",
		"editor.master",
		"editor.master_slider",
		"editor.master_popup.mute",
		"editor.master_popup.slider",
	},
}

@(private = "file")
volume_names :: proc(of: Volume_Of) -> Volume_Names {
	names := VOLUME_NAMES
	return names[of]
}

// The level and mute settings of `of`, kept in the config so they last across runs. The Editor's master is a
// monitoring level for the preview only: it scales what its players play, never the montage's own volumes or
// the export.
@(private = "file")
VOLUME_SETTINGS :: [Volume_Of][2]config.Setting {
	.Viewer        = {.Buffer_Volume, .Buffer_Muted},
	.Editor_Master = {.Editor_Volume, .Editor_Muted},
}

volume_of :: proc(a: ^App, of: Volume_Of) -> Volume {
	settings := VOLUME_SETTINGS
	level, muted := settings[of][0], settings[of][1]
	return {clamp(config.number(&a.config, level)^, 0, 100), config.flag(&a.config, muted)^}
}

/*
Sets the level of `of`, clamped to 0-100; a level above 0 also unmutes. The players take it on their next
poll. In fullscreen the dock, which holds the viewer's control, comes out briefly to show its level, also when
it is already at the end it was pushed towards.
*/
volume_set_level :: proc(a: ^App, of: Volume_Of, level: int) {
	if of == .Viewer {fullscreen_flash(a, .Bottom)}
	v := volume_of(a, of)
	clamped := clamp(level, 0, 100)
	settings := VOLUME_SETTINGS
	if clamped != v.level {services_set_setting(a, settings[of][0], clamped)}
	if clamped > 0 && v.muted {services_set_setting(a, settings[of][1], false)}
}

// Mutes or unmutes `of`, as volume_set_level sets its level.
volume_set_muted :: proc(a: ^App, of: Volume_Of, muted: bool) {
	if of == .Viewer {fullscreen_flash(a, .Bottom)}
	if volume_of(a, of).muted == muted {return}
	settings := VOLUME_SETTINGS
	services_set_setting(a, settings[of][1], muted)
}

@(private = "file")
volume_level_of :: proc(a: ^App, of: Volume_Of) -> int {
	return volume_of(a, of).level
}

@(private = "file")
volume_muted_of :: proc(a: ^App, of: Volume_Of) -> bool {
	return volume_of(a, of).muted
}

@(private = "file")
volume_toggle_mute_of :: proc(a: ^App, of: Volume_Of) {
	volume_set_muted(a, of, !volume_muted_of(a, of))
}

// Moves the volume `steps` VOLUME_STEPs.
volume_nudge :: proc(a: ^App, of: Volume_Of, steps: int) {
	volume_set_level(a, of, volume_level_of(a, of) + steps * VOLUME_STEP)
}

// The room the inline slider takes beside the speaker.
volume_slider_room :: proc(a: ^App) -> f32 {
	return dp(a, VOLUME_GAP) + dp(a, VOLUME_SLIDER_W)
}

/*
Draws the speaker button of `of` off the left of `row` (as tall as the row) and, unless `folded` or out of
room, the inline slider after it. The button mutes and unmutes; folded, it opens and closes the popup
instead, which unfolding closes.
*/
volume_control_draw :: proc(a: ^App, of: Volume_Of, row: ^Rect, folded: bool) {
	names := volume_names(of)
	h := row.height
	if h > row.width {return}
	speaker := id_of(names.speaker)
	icon_r := cut_left(row, h)
	tip := "Unmute" if volume_muted_of(a, of) else "Mute"
	if folded {tip = fmt.tprintf("%s (%s)", names.name, volume_keys(of))}
	open := popup_is_open(a, speaker)
	if icon_button(a, speaker, icon_r, volume_glyph(a, of), tip, true, .Normal, folded && open) {
		if folded {popup_toggle(a, speaker)} else {volume_toggle_mute_of(a, of)}
	}
	volume_wheel(a, of, icon_r)
	if !folded && open {popup_close(a)}
	if folded || volume_slider_room(a) > row.width {return}
	_ = cut_left(row, dp(a, VOLUME_GAP))
	volume_slider(a, of, id_of(names.slider), cut_left(row, dp(a, VOLUME_SLIDER_W)))
}

// The keys that move the level of `of`, for its tooltip.
@(private = "file")
volume_keys :: proc(of: Volume_Of) -> string {
	switch of {
	case .Viewer:
		actions := &BUFFER_ACTIONS
		return fmt.tprintf("%s / %s", actions[.Volume_Up].hint, actions[.Volume_Down].hint)
	case .Editor_Master:
		return "Up / Down"
	}
	return ""
}

/*
Draws the open volume popup of `of` over everything, above its speaker button: a mute toggle, the slider and
the level. Up and Down move the level while it is open.
*/
volume_popup_draw :: proc(a: ^App, of: Volume_Of) {
	names := volume_names(of)
	pad, h, gap := dp(a, 6), dp(a, 24), dp(a, 6)
	level_w := text_width(a, "100%", .Small)
	width := pad * 2 + h + gap + dp(a, VOLUME_POPUP_SLIDER_W) + dp(a, 8) + level_w
	panel, open := popup_begin(a, id_of(names.speaker), {width, pad * 2 + h}, .Above, pill = true)
	if !open {return}
	defer popup_end(a)
	row := rect_inset(panel, pad, pad)
	tip := "Unmute" if volume_muted_of(a, of) else "Mute"
	if icon_button(a, id_of(names.popup_mute), cut_left(&row, h), volume_glyph(a, of), tip) {
		volume_toggle_mute_of(a, of)
	}
	_ = cut_left(&row, gap)
	level := fmt.tprintf("%d%%", volume_level_of(a, of))
	text(a, cut_right(&row, level_w), level, .Small, palette(a).muted, .Right)
	_ = cut_right(&row, dp(a, 8))
	volume_slider(a, of, id_of(names.popup_slider), row)
	volume_wheel(a, of, panel)
	if key_pressed(a, .Arrow_Up) {volume_nudge(a, of, 1)}
	if key_pressed(a, .Arrow_Down) {volume_nudge(a, of, -1)}
}

// The speaker for the level of `of`: muted or silent shows the muted speaker.
@(private = "file")
volume_glyph :: proc(a: ^App, of: Volume_Of) -> Glyph {
	return .Mute if volume_muted_of(a, of) || volume_level_of(a, of) == 0 else .Volume
}

// A 0-100 slider for the level of `of` in `r`, with the level in its tooltip.
@(private = "file")
volume_slider :: proc(a: ^App, of: Volume_Of, id: Id, r: Rect) {
	value := f64(volume_level_of(a, of))
	if slider(a, id, r, &value, 0, 100, 1) {volume_set_level(a, of, int(math.round(value)))}
	tooltip_set(a, id, r, fmt.tprintf("%s %d%%", volume_names(of).name, volume_level_of(a, of)))
	volume_wheel(a, of, r)
}

// The wheel turned over `r` moves the level of `of`.
@(private = "file")
volume_wheel :: proc(a: ^App, of: Volume_Of, r: Rect) {
	if notches, _ := wheel_take(a, r); notches != 0 {volume_nudge(a, of, int(math.round(notches)))}
}
