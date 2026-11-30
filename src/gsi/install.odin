package gsi

import "core:fmt"
import "core:os"
import "core:strings"
import "clipmos:fsx"
import "clipmos:steam"

// The file name Clipmos installs, and the prototype's leftover that posts to the same port.
CFG_FILE_NAME :: "gamestate_integration_clipmos.cfg"
LEGACY_CFG_FILE_NAME :: "gamestate_integration_clipper.cfg"

// CS2's executable, Steam app id, and cfg folder under a Steam library.
CS2_EXE :: "cs2.exe"
CS2_APP_ID :: 730
@(private)
CS2_CFG_SUBPATH :: `steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg`

@(private)
NO_CFG_DIR_MESSAGE :: "Could not auto-detect CS2 cfg folder. Please check your Steam library path."

// The prototype's guessed Steam libraries, tried after everything discovered from Steam (whose default
// install folders steam.roots already lists).
@(private)
FALLBACK_LIBRARIES :: [?]string{`D:\SteamLibrary`, `E:\SteamLibrary`}

// The exact cfg text CS2 reads at launch: LF line endings, 4-space indents, trailing newline.
cfg_file_contents :: proc(port: int, allocator := context.allocator) -> string {
	return fmt.aprintf(
		"\"Clipmos CS2 GSI v1\"\n" +
		"{{\n" +
		"    \"uri\" \"http://127.0.0.1:%d/gsi\"\n" +
		"    \"timeout\" \"5.0\"\n" +
		"    \"buffer\" \"0.1\"\n" +
		"    \"throttle\" \"0.1\"\n" +
		"    \"heartbeat\" \"30.0\"\n" +
		"    \"data\"\n" +
		"    {{\n" +
		"        \"provider\" \"1\"\n" +
		"        \"map\" \"1\"\n" +
		"        \"round\" \"1\"\n" +
		"        \"player_id\" \"1\"\n" +
		"        \"player_state\" \"1\"\n" +
		"        \"player_weapons\" \"1\"\n" +
		"        \"player_match_stats\" \"1\"\n" +
		"    }}\n" +
		"}}\n",
		port,
		allocator = allocator,
	)
}

// Every cfg folder candidate, in the order they are tried and de-duplicated case-insensitively: for each
// Steam root, its libraries that have CS2 (file order), its other libraries, then the root itself; then
// the prototype's guessed libraries. The list and its strings are allocated with `allocator`.
cfg_dir_candidates :: proc(steam_roots: []string, allocator := context.allocator) -> [dynamic]string {
	candidates := make([dynamic]string, allocator)
	for root in steam_roots {
		normal := fsx.normalize_dir(root)
		if normal == "" {continue}
		libraries := steam.library_folders(normal, context.temp_allocator)
		for want_cs2 in ([2]bool{true, false}) {
			for library in libraries {
				if steam.has_app(library, CS2_APP_ID) == want_cs2 {add_candidate(&candidates, library.path)}
			}
		}
		add_candidate(&candidates, normal)
	}
	for library in FALLBACK_LIBRARIES {
		add_candidate(&candidates, library)
	}
	return candidates
}

// The first candidate cfg folder that exists (see cfg_dir_candidates). Only reads the file system under the
// given roots and the fallback folders. `dir` is allocated with `allocator`.
@(require_results)
find_cs2_cfg_dir :: proc(steam_roots: []string, allocator := context.allocator) -> (dir: string, ok: bool) {
	candidates := cfg_dir_candidates(steam_roots, context.temp_allocator)
	for candidate in candidates {
		if os.is_dir(candidate) {
			return strings.clone(candidate, allocator), true
		}
	}
	return "", false
}

// Writes the Clipmos cfg into the CS2 cfg folder found from Steam. `message` is the status text for the UI
// (the installed path, or the prototype's error strings), allocated with `allocator`.
@(require_results)
install_cs2_cfg :: proc(port: int, allocator := context.allocator) -> (message: string, ok: bool) {
	roots := steam.roots(context.temp_allocator)
	dir, found := find_cs2_cfg_dir(roots[:], context.temp_allocator)
	if !found {
		return strings.clone(NO_CFG_DIR_MESSAGE, allocator), false
	}
	return install_cs2_cfg_into(dir, port, allocator)
}

// Writes (always overwriting) `<cfg_dir>\gamestate_integration_clipmos.cfg`, then deletes the prototype's
// leftover gamestate_integration_clipper.cfg in the same folder, which posts to the same port and would make
// CS2 send every update twice. `message` is allocated with `allocator`.
@(require_results)
install_cs2_cfg_into :: proc(
	cfg_dir: string,
	port: int,
	allocator := context.allocator,
) -> (
	message: string,
	ok: bool,
) {
	dir := fsx.normalize_dir(cfg_dir)
	path := strings.concatenate({dir, `\`, CFG_FILE_NAME}, context.temp_allocator)
	contents := cfg_file_contents(port, context.temp_allocator)
	if err := os.write_entire_file(path, contents); err != nil {
		return fmt.aprintf("Failed to write GSI config: %s", os.error_string(err), allocator = allocator), false
	}
	legacy := strings.concatenate({dir, `\`, LEGACY_CFG_FILE_NAME}, context.temp_allocator)
	if !os.exists(legacy) {
		return fmt.aprintf("Installed CS2 GSI config: %s", path, allocator = allocator), true
	}
	if err := os.remove(legacy); err != nil {
		return fmt.aprintf(
				"Installed CS2 GSI config: %s (could not remove the old %s: %s; delete it or CS2 sends every " +
				"event twice)",
				path,
				LEGACY_CFG_FILE_NAME,
				os.error_string(err),
				allocator = allocator,
			),
			true
	}
	return fmt.aprintf(
			"Installed CS2 GSI config: %s (removed the old %s)",
			path,
			LEGACY_CFG_FILE_NAME,
			allocator = allocator,
		),
		true
}

@(private)
add_candidate :: proc(candidates: ^[dynamic]string, library: string) {
	dir := strings.concatenate(
		{fsx.normalize_dir(library), `\`, CS2_CFG_SUBPATH},
		context.temp_allocator,
	)
	fsx.add_unique(candidates, dir)
}
