package main

import "clipmos:events"

// The theme colour an event kind is drawn in: plain kills, multikills rising with size, rare kills between
// the two, the bomb, rounds and deaths muted, and bookmarks, kept apart so markers stay readable.
@(private = "file")
Event_Ink :: enum {
	Warning,
	Danger,
	Hot,
	Event_Accent,
	Rare,
	Info,
	Bomb,
	Success,
	Muted,
	Text,
}

@(private = "file")
Event_Style :: struct {
	glyph: Glyph,
	ink:   Event_Ink,
}

// Each kind's icon (spec-buffer-ui 4.4 table) and colour. Smoke kills are styled with the other rare kills,
// matching their tier.
@(private = "file", rodata)
EVENT_STYLES := [events.Kind]Event_Style {
	.Multikill_5k   = {.Crown, .Warning},
	.Multikill_4k   = {.Flame, .Danger},
	.Multikill_3k   = {.Flame, .Hot},
	.Multikill_2k   = {.Bolt, .Event_Accent},
	.Knife_Kill     = {.Swords, .Rare},
	.Zeus_Kill      = {.Bolt, .Rare},
	.Blind_Kill     = {.Eye_Off, .Rare},
	.Smoke_Kill     = {.Fog, .Rare},
	.Mvp            = {.Star, .Warning},
	.Low_Hp_Clutch  = {.Heart_Pulse, .Rare},
	.High_Dmg       = {.Sparkles, .Rare},
	.Headshot       = {.Crosshair, .Info},
	.Kill           = {.Target, .Info},
	.Death          = {.Skull, .Muted},
	.Bomb_Planted   = {.Bomb, .Bomb},
	.Bomb_Defused   = {.Shield_Check, .Success},
	.Bomb_Exploded  = {.Flame, .Bomb},
	.Round_Start    = {.Flag, .Muted},
	.Round_End      = {.Check_Circle, .Muted},
	.Bookmark       = {.Bookmark, .Text},
	.Session_Change = {.Circle, .Muted},
	.Session_End    = {.Circle, .Muted},
}

event_glyph :: proc(k: events.Kind) -> Glyph {
	return EVENT_STYLES[k].glyph
}

event_color :: proc(a: ^App, k: events.Kind) -> [4]f32 {
	pal := palette(a)
	switch EVENT_STYLES[k].ink {
	case .Warning:
		return pal.warning
	case .Danger:
		return pal.danger
	case .Hot:
		return color_mix(pal.event_accent, pal.danger, 0.5)
	case .Event_Accent:
		return pal.event_accent
	case .Rare:
		return color_mix(pal.info, pal.event_accent, 0.5)
	case .Info:
		return pal.info
	case .Bomb:
		return color_mix(pal.warning, pal.danger, 0.5)
	case .Success:
		return pal.success
	case .Muted:
		return pal.muted
	case .Text:
		return pal.text
	}
	return pal.muted
}
