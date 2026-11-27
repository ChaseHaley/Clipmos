// Timeline events for Clipmos: the CS2 moments the GSI detector reports and the user's bookmarks, the
// store that keeps them in events.json, and the session and round blocks the Buffer view derives from
// them. Everything here is pure data and file I/O; the store is owned by the UI thread.
package events

import "core:crypto"
import "core:encoding/uuid"
import "core:fmt"
import "core:strings"

// What happened. The order is the persistence and filter order only; KIND_NAMES holds the JSON names.
Kind :: enum {
	Multikill_5k,
	Multikill_4k,
	Multikill_3k,
	Multikill_2k,
	Knife_Kill,
	Zeus_Kill,
	Blind_Kill,
	Smoke_Kill,
	Mvp,
	Low_Hp_Clutch,
	High_Dmg,
	Headshot,
	Kill,
	Death,
	Bomb_Planted,
	Bomb_Defused,
	Bomb_Exploded,
	Round_Start,
	Round_End,
	Bookmark,
	Session_Change,
}

// The `kind` strings of events.json; they match the prototype's so its files load unchanged.
KIND_NAMES :: [Kind]string {
	.Multikill_5k   = "multikill_5k",
	.Multikill_4k   = "multikill_4k",
	.Multikill_3k   = "multikill_3k",
	.Multikill_2k   = "multikill_2k",
	.Knife_Kill     = "knife_kill",
	.Zeus_Kill      = "zeus_kill",
	.Blind_Kill     = "blind_kill",
	.Smoke_Kill     = "smoke_kill",
	.Mvp            = "mvp",
	.Low_Hp_Clutch  = "low_hp_clutch",
	.High_Dmg       = "high_dmg",
	.Headshot       = "headshot",
	.Kill           = "kill",
	.Death          = "death",
	.Bomb_Planted   = "bomb_planted",
	.Bomb_Defused   = "bomb_defused",
	.Bomb_Exploded  = "bomb_exploded",
	.Round_Start    = "round_start",
	.Round_End      = "round_end",
	.Bookmark       = "bookmark",
	.Session_Change = "session_change",
}

// How strongly a marker or list badge is styled.
Tier :: enum {
	Normal,
	Multikill,
	Ace,
}

// The `game` value of events the GSI detector emits and of bookmarks.
GAME_CS2 :: "CS2"
GAME_MANUAL :: "Manual"

// The label of the session marker the detector emits on returning to the main menu; it is what makes
// a session block a menu block.
MAIN_MENU_LABEL :: "Main Menu"

// The label a bookmark gets when the caller gives none.
BOOKMARK_LABEL :: "Bookmark"

// The labels of the detector's round_end events: the local player's team won or lost the round, or the
// packet did not say (older events say "Round Over").
ROUND_WON_LABEL :: "Round Won"
ROUND_LOST_LABEL :: "Round Lost"
ROUND_OVER_LABEL :: "Round Over"

// One timeline event. Every string is owned by whoever owns the event (see event_clone and
// event_destroy); the empty string stands for JSON null in map_name, mode and activity.
Event :: struct {
	// A hyphenated lower-case UUID v4.
	id:           string,
	// Unix epoch milliseconds, UTC.
	timestamp_ms: i64,
	kind:         Kind,
	label:        string,
	// GAME_CS2 or GAME_MANUAL.
	game:         string,
	map_name:     string,
	mode:         string,
	// CS2's `map.round` (rounds completed) when the event was emitted; -1 when unknown.
	round:        int,
	// CS2's `player.activity` ("playing", "menu", "textinput").
	activity:     string,
	// The kills a kill event stands for: 1 for a single kill, N for a chain of N. 0 for other kinds, and for
	// kill events recorded before kill chains, which store_migrate_kills rewrites.
	kills:        int,
}

// Looks up a kind by its events.json name.
kind_from_name :: proc(name: string) -> (kind: Kind, ok: bool) {
	names := KIND_NAMES
	for candidate in Kind {
		if names[candidate] == name {
			return candidate, true
		}
	}
	return {}, false
}

// The short badge text shown beside an event in the list and on its marker; "" when the kind has none.
kind_tag :: proc(k: Kind) -> string {
	#partial switch k {
	case .Multikill_5k:
		return "ACE"
	case .Multikill_4k:
		return "4K"
	case .Multikill_3k:
		return "3K"
	case .Multikill_2k:
		return "2K"
	case .Knife_Kill:
		return "KNIFE"
	case .Zeus_Kill:
		return "ZEUS"
	case .Blind_Kill:
		return "BLIND"
	case .Smoke_Kill:
		return "SMOKE"
	case .Mvp:
		return "MVP"
	case .Low_Hp_Clutch:
		return "LOW HP"
	case .High_Dmg:
		return "300+"
	}
	return ""
}

// How strongly an event of this kind is styled: aces strongest, then multikills and rare kills.
kind_tier :: proc(k: Kind) -> Tier {
	#partial switch k {
	case .Multikill_5k:
		return .Ace
	case .Multikill_4k, .Multikill_3k, .Multikill_2k, .Knife_Kill, .Zeus_Kill, .Blind_Kill, .Low_Hp_Clutch:
		return .Multikill
	}
	return .Normal
}

// The kind and label of a kill chain of count >= 2 kills; past five the label (temp-allocated) keeps the
// count.
multikill :: proc(count: int) -> (kind: Kind, label: string) {
	switch {
	case count >= 5:
		return .Multikill_5k, count == 5 ? "ACE! 5K" : fmt.tprintf("ACE! %dK", count)
	case count == 4:
		return .Multikill_4k, "4K Quadra"
	case count == 3:
		return .Multikill_3k, "3K Triple"
	}
	return .Multikill_2k, "2K Double"
}

// The groups of events the filter shows or hides, on the timeline and in the Events list alike.
Category :: enum {
	Multikills,
	Kills,
	Highlights,
	Deaths,
	Rounds,
	Bomb,
	Bookmarks,
}

// The categories the user hid; the empty set (the zero value) shows everything.
Hidden :: bit_set[Category]
// Every category hidden; `HIDE_ALL &~ {c}` shows only c.
HIDE_ALL :: Hidden{.Multikills, .Kills, .Highlights, .Deaths, .Rounds, .Bomb, .Bookmarks}

// The stable names config.json keeps hidden categories under.
CATEGORY_NAMES :: [Category]string {
	.Multikills = "multikills",
	.Kills      = "kills",
	.Highlights = "highlights",
	.Deaths     = "deaths",
	.Rounds     = "rounds",
	.Bomb       = "bomb",
	.Bookmarks  = "bookmarks",
}

// hidden_from_names is the set of categories named in `names`; unknown names are ignored.
hidden_from_names :: proc(names: []string) -> Hidden {
	hidden: Hidden
	for name in names {
		for known, c in CATEGORY_NAMES {
			if name == known {
				hidden += {c}
			}
		}
	}
	return hidden
}

// The kinds of the kill categories; KILL_KINDS also marks kills with a tick on the timeline.
MULTIKILL_KINDS :: bit_set[Kind]{.Multikill_5k, .Multikill_4k, .Multikill_3k, .Multikill_2k}
SINGLE_KILL_KINDS :: bit_set[Kind]{.Knife_Kill, .Zeus_Kill, .Blind_Kill, .Smoke_Kill, .Headshot, .Kill}
KILL_KINDS :: MULTIKILL_KINDS | SINGLE_KILL_KINDS

// The category of kind k; session markers have none, as they only delimit session blocks.
kind_category :: proc(k: Kind) -> (c: Category, ok: bool) {
	switch k {
	case .Multikill_5k, .Multikill_4k, .Multikill_3k, .Multikill_2k:
		return .Multikills, true
	case .Knife_Kill, .Zeus_Kill, .Blind_Kill, .Smoke_Kill, .Headshot, .Kill:
		return .Kills, true
	case .Mvp, .Low_Hp_Clutch, .High_Dmg:
		return .Highlights, true
	case .Death:
		return .Deaths, true
	case .Round_Start, .Round_End:
		return .Rounds, true
	case .Bomb_Planted, .Bomb_Defused, .Bomb_Exploded:
		return .Bomb, true
	case .Bookmark:
		return .Bookmarks, true
	case .Session_Change:
	}
	return {}, false
}

// Whether an event of kind k shows while the categories in `hidden` are hidden. Session markers never show.
filter_match :: proc(k: Kind, hidden: Hidden) -> bool {
	c, ok := kind_category(k)
	return ok && c not_in hidden
}

// The categories H and L pass over: the hidden ones and the ones the jump skips, unless that leaves no
// category showing, when only the hidden ones, so H and L fall back to every event the filter shows.
jump_hidden :: proc(hidden, skipped: Hidden) -> Hidden {
	both := hidden | skipped
	return hidden if both == HIDE_ALL else both
}

// A fresh hyphenated lower-case UUID v4, allocated with the given allocator. The bytes come from the
// system entropy source: uuid.generate_v4 requires a cryptographic generator, and the context's
// generator need not be one (the test runner installs a non-cryptographic one).
new_id :: proc(allocator := context.allocator) -> string {
	context.random_generator = crypto.random_generator()
	return uuid.to_string_allocated(uuid.generate_v4(), allocator)
}

// A deep copy of e whose strings are allocated with the given allocator.
event_clone :: proc(e: Event, allocator := context.allocator) -> Event {
	result := e
	result.id = strings.clone(e.id, allocator)
	result.label = strings.clone(e.label, allocator)
	result.game = strings.clone(e.game, allocator)
	result.map_name = strings.clone(e.map_name, allocator)
	result.mode = strings.clone(e.mode, allocator)
	result.activity = strings.clone(e.activity, allocator)
	return result
}

// Frees e's strings, which must have been allocated with the given allocator, and zeroes it.
event_destroy :: proc(e: ^Event, allocator := context.allocator) {
	delete(e.id, allocator)
	delete(e.label, allocator)
	delete(e.game, allocator)
	delete(e.map_name, allocator)
	delete(e.mode, allocator)
	delete(e.activity, allocator)
	e^ = {}
}
