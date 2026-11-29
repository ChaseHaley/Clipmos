// Timeline events for Clipmos: the CS2 moments the GSI detector reports and the user's bookmarks, the
// store that keeps them in events.json, and the session and round blocks the Buffer view derives from
// them. Everything here is pure data and file I/O; the store is owned by the UI thread.
package events

import "core:crypto"
import "core:encoding/uuid"
import "core:fmt"
import "core:strings"

// What happened. The order is the persistence and filter order only; KIND_INFO holds the JSON names.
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

// How strongly a marker or list badge is styled.
Tier :: enum {
	Normal,
	Multikill,
	Ace,
}

/*
Everything fixed about a kind: `name` is its `kind` string in events.json (the prototype's, so its files load
unchanged); `tag` the short badge text beside it in the list and on its marker ("" for none); `tier` how
strongly it is styled; `category` the filter group it belongs to, none for session markers, which only
delimit session blocks; `kills` the kills it stands for: 1 for a single kill, 2 to 5 for a multikill (an ACE
stands for five or more), 0 for every other kind.
*/
Kind_Info :: struct {
	name:     string,
	tag:      string,
	tier:     Tier,
	category: Maybe(Category),
	kills:    int,
}

@(rodata)
KIND_INFO := [Kind]Kind_Info {
	.Multikill_5k   = {"multikill_5k", "ACE", .Ace, .Multikills, 5},
	.Multikill_4k   = {"multikill_4k", "4K", .Multikill, .Multikills, 4},
	.Multikill_3k   = {"multikill_3k", "3K", .Multikill, .Multikills, 3},
	.Multikill_2k   = {"multikill_2k", "2K", .Multikill, .Multikills, 2},
	.Knife_Kill     = {"knife_kill", "KNIFE", .Multikill, .Kills, 1},
	.Zeus_Kill      = {"zeus_kill", "ZEUS", .Multikill, .Kills, 1},
	.Blind_Kill     = {"blind_kill", "BLIND", .Multikill, .Kills, 1},
	.Smoke_Kill     = {"smoke_kill", "SMOKE", .Multikill, .Kills, 1},
	.Mvp            = {"mvp", "MVP", .Normal, .Highlights, 0},
	.Low_Hp_Clutch  = {"low_hp_clutch", "LOW HP", .Multikill, .Highlights, 0},
	.High_Dmg       = {"high_dmg", "300+", .Normal, .Highlights, 0},
	.Headshot       = {"headshot", "", .Normal, .Kills, 1},
	.Kill           = {"kill", "", .Normal, .Kills, 1},
	.Death          = {"death", "", .Normal, .Deaths, 0},
	.Bomb_Planted   = {"bomb_planted", "", .Normal, .Bomb, 0},
	.Bomb_Defused   = {"bomb_defused", "", .Normal, .Bomb, 0},
	.Bomb_Exploded  = {"bomb_exploded", "", .Normal, .Bomb, 0},
	.Round_Start    = {"round_start", "", .Normal, .Rounds, 0},
	.Round_End      = {"round_end", "", .Normal, .Rounds, 0},
	.Bookmark       = {"bookmark", "", .Normal, .Bookmarks, 0},
	.Session_Change = {"session_change", "", .Normal, nil, 0},
}

// The `game` value of events the GSI detector emits and of bookmarks.
GAME_CS2 :: "CS2"
GAME_MANUAL :: "Manual"

// The label of the session marker the detector emits on returning to the main menu; it is what makes
// a session block a menu block.
MAIN_MENU_LABEL :: "Main Menu"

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

kind_from_name :: proc(name: string) -> (kind: Kind, ok: bool) {
	for info, candidate in KIND_INFO {
		if info.name == name {
			return candidate, true
		}
	}
	return {}, false
}

kind_name :: proc(k: Kind) -> string {
	return KIND_INFO[k].name
}

kind_tag :: proc(k: Kind) -> string {
	return KIND_INFO[k].tag
}

kind_tier :: proc(k: Kind) -> Tier {
	return KIND_INFO[k].tier
}

// The category of kind k; session markers have none.
kind_category :: proc(k: Kind) -> (c: Category, ok: bool) {
	return KIND_INFO[k].category.?
}

// The kills an event of kind k stands for at least (Kind_Info.kills).
kind_kills :: proc(k: Kind) -> int {
	return KIND_INFO[k].kills
}

// Whether k is a kill: a single kill or a multikill. Kills get a tick on the timeline and count toward a
// round's best.
kind_is_kill :: proc(k: Kind) -> bool {
	return KIND_INFO[k].kills > 0
}

// The multikill kind of `count` >= 2 kills: 2K to 4K, or ACE from five on.
multikill_kind :: proc(count: int) -> Kind {
	tier := clamp(count, 2, 5)
	for info, k in KIND_INFO {
		if info.kills == tier {return k}
	}
	unreachable()
}

// The kind and label of a kill chain of count >= 2 kills; past five the label (temp-allocated) keeps the
// count.
multikill :: proc(count: int) -> (kind: Kind, label: string) {
	labels := [6]string{2 = "2K Double", 3 = "3K Triple", 4 = "4K Quadra", 5 = "ACE! 5K"}
	kind = multikill_kind(count)
	label = fmt.tprintf("ACE! %dK", count) if count > 5 else labels[kind_kills(kind)]
	return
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
HIDE_ALL :: ~Hidden{}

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

// hidden_to_names lists the names of the categories in `hidden`, in category order; the strings are
// CATEGORY_NAMES' own, the array is allocated with `allocator`.
hidden_to_names :: proc(hidden: Hidden, allocator := context.allocator) -> [dynamic]string {
	names := make([dynamic]string, 0, card(hidden), allocator)
	category_names := CATEGORY_NAMES
	for c in hidden {
		append(&names, category_names[c])
	}
	return names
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
