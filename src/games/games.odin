// The watched games list as the Settings panel edits it: the comma-separated text of the Watched Game
// Executables field, the running apps worth offering for it and the common games offered before they run.
// Pure text work; listing the running apps is clipmos:process's. Imported as `import "clipmos:games"`.
package games

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// A common game the picker offers by name, with the executable auto-recording watches for.
Preset :: struct {
	title, exe: string,
}

PRESETS :: [?]Preset {
	{"Counter-Strike 2", "cs2.exe"},
	{"VALORANT", "VALORANT-Win64-Shipping.exe"},
	{"Fortnite", "FortniteClient-Win64-Shipping.exe"},
	{"Overwatch 2", "Overwatch.exe"},
	{"Rocket League", "RocketLeague.exe"},
}

// The lower-cased executables never offered from the running apps: Clipmos itself and the Windows shell,
// input and overlay helpers that own windows without being apps a user plays.
@(private = "file")
IGNORED :: [?]string {
	"clipmos.exe",
	"explorer.exe",
	"applicationframehost.exe",
	"textinputhost.exe",
	"systemsettings.exe",
	"shellexperiencehost.exe",
	"shellhost.exe",
	"searchhost.exe",
	"searchapp.exe",
	"startmenuexperiencehost.exe",
	"lockapp.exe",
	"taskmgr.exe",
	"dwm.exe",
	"ctfmon.exe",
	"sihost.exe",
	"rundll32.exe",
	"dllhost.exe",
	"conhost.exe",
	"widgets.exe",
	"gamebar.exe",
	"gamebarftserver.exe",
	"phoneexperiencehost.exe",
	"securityhealthsystray.exe",
	"msedgewebview2.exe",
	"nvidia overlay.exe",
	"nvidia share.exe",
	"nvcontainer.exe",
}

/*
The running executables worth offering for the watched games: `running` without Clipmos, the Windows
helpers in IGNORED, the names in `ignored` (OBS's, in the app), empty names and the games `watched_text`
already lists, with case-insensitive duplicates dropped (the first spelling stays), sorted ignoring case. The
names are borrowed from `running`; the slice is allocated with `allocator`.
*/
@(require_results)
running_choices :: proc(
	running: []string,
	watched_text: string,
	ignored: []string,
	allocator: runtime.Allocator,
) -> []string {
	always_ignored := IGNORED
	list := make([dynamic]string, 0, len(running), allocator)
	outer: for name in running {
		if name == "" || is_watched(watched_text, name) {continue}
		for skip in always_ignored {
			if strings.equal_fold(skip, name) {continue outer}
		}
		for skip in ignored {
			if strings.equal_fold(skip, name) {continue outer}
		}
		for kept in list {
			if strings.equal_fold(kept, name) {continue outer}
		}
		append(&list, name)
	}
	slice.sort_by(list[:], less_fold)
	return list[:]
}

// The PRESETS `watched_text` does not list yet, in their order; allocated with `allocator`.
@(require_results)
preset_choices :: proc(watched_text: string, allocator: runtime.Allocator) -> []Preset {
	presets := PRESETS
	list := make([dynamic]Preset, 0, len(presets), allocator)
	for preset in presets {
		if !is_watched(watched_text, preset.exe) {append(&list, preset)}
	}
	return list[:]
}

// Whether the comma-separated `watched_text` lists `exe`, ignoring case and the spaces around each entry.
is_watched :: proc(watched_text, exe: string) -> bool {
	wanted := strings.trim_space(exe)
	rest := watched_text
	for entry in strings.split_iterator(&rest, ",") {
		if strings.equal_fold(strings.trim_space(entry), wanted) {return true}
	}
	return false
}

// Whether the watched games list names `exe`, ignoring case.
watches :: proc(watched: []string, exe: string) -> bool {
	for name in watched {
		if strings.equal_fold(name, exe) {return true}
	}
	return false
}

// The watched games as the field shows them: the names joined by ", ", allocated with `allocator`.
@(require_results)
watched_format :: proc(watched: []string, allocator: runtime.Allocator) -> string {
	return strings.join(watched, ", ", allocator)
}

// The names the comma-separated `watched_text` lists, trimmed, empty ones dropped. The names are borrowed
// from `watched_text`; the slice is allocated with `allocator`.
@(require_results)
watched_parse :: proc(watched_text: string, allocator: runtime.Allocator) -> []string {
	list := make([dynamic]string, allocator)
	rest := watched_text
	for entry in strings.split_iterator(&rest, ",") {
		if name := strings.trim_space(entry); name != "" {append(&list, name)}
	}
	return list[:]
}

/*
The watched games text with `exe` added after a ", ": spaces and stray commas at the end of `text` go first,
and empty text becomes `exe` alone. Text that already lists `exe` (ignoring case and spaces) comes back as
it was. The result is allocated with `allocator`.
*/
@(require_results)
watched_append :: proc(text, exe: string, allocator: runtime.Allocator) -> string {
	name := strings.trim_space(exe)
	if name == "" || is_watched(text, name) {return strings.clone(text, allocator)}
	base := strings.trim_right(strings.trim_space(text), ", \t")
	if base == "" {return strings.clone(name, allocator)}
	return strings.concatenate({base, ", ", name}, allocator)
}

// Orders names ignoring case rune by rune; names equal but for case keep a fixed order.
@(private = "file")
less_fold :: proc(a, b: string) -> bool {
	x, y := a, b
	for len(x) > 0 && len(y) > 0 {
		rx, nx := utf8.decode_rune_in_string(x)
		ry, ny := utf8.decode_rune_in_string(y)
		lx, ly := unicode.to_lower(rx), unicode.to_lower(ry)
		if lx != ly {return lx < ly}
		x, y = x[nx:], y[ny:]
	}
	if len(x) != len(y) {return len(x) < len(y)}
	return a < b
}
