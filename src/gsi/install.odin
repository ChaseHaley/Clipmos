package gsi

import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"

// The file name Clipmos installs, and the prototype's leftover that posts to the same port.
CFG_FILE_NAME :: "gamestate_integration_clipmos.cfg"
LEGACY_CFG_FILE_NAME :: "gamestate_integration_clipper.cfg"

@(private)
CS2_CFG_SUBPATH :: `steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg`

@(private)
NO_CFG_DIR_MESSAGE :: "Could not auto-detect CS2 cfg folder. Please check your Steam library path."

// The prototype's hard-coded cfg folders, tried after everything discovered from Steam.
@(private)
FALLBACK_CFG_DIRS :: [?]string {
	`C:\Program Files (x86)\Steam\steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg`,
	`C:\Program Files\Steam\steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg`,
	`D:\SteamLibrary\steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg`,
	`E:\SteamLibrary\steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg`,
}

// Default Steam install folders, tried after the registry ones.
@(private)
DEFAULT_STEAM_ROOTS :: [?]string{`C:\Program Files (x86)\Steam`, `C:\Program Files\Steam`}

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
// the prototype's hard-coded folders. Strings are allocated with `allocator`; free with
// candidates_destroy.
cfg_dir_candidates :: proc(steam_roots: []string, allocator := context.allocator) -> [dynamic]string {
	candidates := make([dynamic]string, allocator)
	for root in steam_roots {
		normal := normalize_dir(root)
		if normal == "" {continue}
		vdf_path := strings.concatenate({normal, `\steamapps\libraryfolders.vdf`}, context.temp_allocator)
		text, read_err := os.read_entire_file(vdf_path, context.temp_allocator)
		libraries: [dynamic]Library
		if read_err == nil {
			libraries, _ = parse_library_folders(string(text), context.temp_allocator)
		}
		for want_cs2 in ([2]bool{true, false}) {
			for library in libraries {
				if library.has_cs2 == want_cs2 {add_candidate(&candidates, library.path)}
			}
		}
		add_candidate(&candidates, normal)
	}
	for dir in FALLBACK_CFG_DIRS {
		add_unique(&candidates, dir)
	}
	return candidates
}

candidates_destroy :: proc(candidates: ^[dynamic]string) {
	for c in candidates {delete(c, candidates.allocator)}
	delete(candidates^)
	candidates^ = nil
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

// Steam install folders: the registry's (HKCU SteamPath, HKLM WOW6432Node and native InstallPath, with
// `/` turned into `\`) then the default folders, de-duplicated case-insensitively. Strings are allocated
// with `allocator`; free with candidates_destroy.
steam_roots :: proc(allocator := context.allocator) -> [dynamic]string {
	roots := make([dynamic]string, allocator)
	Registry_Value :: struct {
		key:     win.HKEY,
		sub_key: win.wstring,
		value:   win.wstring,
	}
	values := [?]Registry_Value {
		{win.HKEY_CURRENT_USER, win.L(`Software\Valve\Steam`), win.L("SteamPath")},
		{win.HKEY_LOCAL_MACHINE, win.L(`SOFTWARE\WOW6432Node\Valve\Steam`), win.L("InstallPath")},
		{win.HKEY_LOCAL_MACHINE, win.L(`SOFTWARE\Valve\Steam`), win.L("InstallPath")},
	}
	for v in values {
		if text, ok := registry_string(v.key, v.sub_key, v.value); ok {
			add_unique(&roots, normalize_dir(text))
		}
	}
	for root in DEFAULT_STEAM_ROOTS {
		add_unique(&roots, root)
	}
	return roots
}

// Writes the Clipmos cfg into the CS2 cfg folder found from Steam. `message` is the status text for the UI
// (the installed path, or the prototype's error strings), allocated with `allocator`.
@(require_results)
install_cs2_cfg :: proc(port: int, allocator := context.allocator) -> (message: string, ok: bool) {
	roots := steam_roots(context.temp_allocator)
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
	dir := normalize_dir(cfg_dir)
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

// A folder path with `/` turned into `\` and trailing separators and surrounding spaces removed, allocated
// with the temp allocator.
@(private)
normalize_dir :: proc(path: string) -> string {
	replaced, _ := strings.replace_all(strings.trim_space(path), "/", `\`, context.temp_allocator)
	return strings.trim_right(replaced, `\`)
}

@(private)
add_candidate :: proc(candidates: ^[dynamic]string, library: string) {
	dir := strings.concatenate(
		{normalize_dir(library), `\`, CS2_CFG_SUBPATH},
		context.temp_allocator,
	)
	add_unique(candidates, dir)
}

// Appends a copy of `path` (with the list's allocator) unless it is empty or already listed, ignoring case.
@(private)
add_unique :: proc(list: ^[dynamic]string, path: string) {
	if path == "" {return}
	for existing in list {
		if strings.equal_fold(existing, path) {return}
	}
	append(list, strings.clone(path, list.allocator))
}

// Reads a REG_SZ value; the text is allocated with the temp allocator.
@(private)
registry_string :: proc(key: win.HKEY, sub_key, value: win.wstring) -> (text: string, ok: bool) {
	size: win.DWORD
	if win.RegGetValueW(key, sub_key, value, win.RRF_RT_REG_SZ, nil, nil, &size) != 0 || size == 0 {
		return "", false
	}
	buffer := make([]u16, int(size / 2) + 1, context.temp_allocator)
	size = win.DWORD(len(buffer) * 2)
	if win.RegGetValueW(key, sub_key, value, win.RRF_RT_REG_SZ, nil, raw_data(buffer), &size) != 0 {
		return "", false
	}
	converted, err := win.wstring_to_utf8(win.wstring(raw_data(buffer)), -1, context.temp_allocator)
	return converted, err == nil && converted != ""
}
