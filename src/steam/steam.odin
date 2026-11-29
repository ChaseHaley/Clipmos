// Where Steam keeps its games: its install folders from the registry and the libraries each one's
// libraryfolders.vdf lists. Only reads the registry and the file system.
package steam

import "core:os"
import "core:strings"
import win "core:sys/windows"
import "clipmos:winreg"

// Default Steam install folders, tried after the registry ones.
@(private)
DEFAULT_ROOTS :: [?]string{`C:\Program Files (x86)\Steam`, `C:\Program Files\Steam`}

// Where a Steam root keeps the list of its libraries.
@(private)
VDF_SUBPATH :: `\steamapps\libraryfolders.vdf`

// Steam install folders: the registry's (HKCU SteamPath, HKLM WOW6432Node and native InstallPath, with
// `/` turned into `\`) then the default folders, de-duplicated case-insensitively. The list and its strings
// are allocated with `allocator`.
roots :: proc(allocator := context.allocator) -> [dynamic]string {
	found := make([dynamic]string, allocator)
	Registry_Value :: struct {
		key:     win.HKEY,
		sub_key: string,
		value:   string,
	}
	values := [?]Registry_Value {
		{win.HKEY_CURRENT_USER, `Software\Valve\Steam`, "SteamPath"},
		{win.HKEY_LOCAL_MACHINE, `SOFTWARE\WOW6432Node\Valve\Steam`, "InstallPath"},
		{win.HKEY_LOCAL_MACHINE, `SOFTWARE\Valve\Steam`, "InstallPath"},
	}
	for v in values {
		if text, ok := winreg.read_string(v.key, v.sub_key, v.value, context.temp_allocator); ok {
			add_unique(&found, normalize_dir(text))
		}
	}
	for root in DEFAULT_ROOTS {
		add_unique(&found, root)
	}
	return found
}

// The libraries `root\steamapps\libraryfolders.vdf` lists, in file order; none when it is missing or
// malformed. Allocated with `allocator`.
library_folders :: proc(root: string, allocator := context.allocator) -> [dynamic]Library {
	vdf_path := strings.concatenate({normalize_dir(root), VDF_SUBPATH}, context.temp_allocator)
	text, read_err := os.read_entire_file(vdf_path, context.temp_allocator)
	if read_err != nil {return make([dynamic]Library, allocator)}
	listed, parsed := parse_library_folders(string(text), allocator)
	if !parsed {return make([dynamic]Library, allocator)}
	return listed
}

// Every Steam library folder: each Steam root, then the libraries its libraryfolders.vdf lists. Allocated
// with `allocator`.
libraries :: proc(allocator := context.allocator) -> [dynamic]string {
	all := make([dynamic]string, allocator)
	for root in roots(context.temp_allocator) {
		append(&all, strings.clone(root, allocator))
		for library in library_folders(root, context.temp_allocator) {
			append(&all, strings.clone(library.path, allocator))
		}
	}
	return all
}

// A folder path with `/` turned into `\` and trailing separators and surrounding spaces removed, allocated
// with the temp allocator.
normalize_dir :: proc(path: string) -> string {
	replaced, _ := strings.replace_all(strings.trim_space(path), "/", `\`, context.temp_allocator)
	return strings.trim_right(replaced, `\`)
}

// Appends a copy of `path` (with the list's allocator) unless it is empty or already listed, ignoring case as
// Windows paths do.
add_unique :: proc(list: ^[dynamic]string, path: string) {
	if path == "" {return}
	for existing in list {
		if strings.equal_fold(existing, path) {return}
	}
	append(list, strings.clone(path, list.allocator))
}
