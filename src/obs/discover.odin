#+build windows
package obs

import "base:runtime"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "clipmos:process"
import "clipmos:winreg"

// The OBS executable's name and where it sits under an OBS install folder.
@(private)
OBS_EXE_NAME :: "obs64.exe"
@(private)
OBS_EXE_SUBPATH :: `\bin\64bit\obs64.exe`
// Where OBS sits under a Steam library and under a Program Files folder.
@(private)
OBS_STEAM_SUBPATH :: `\steamapps\common\OBS Studio`
@(private)
OBS_PROGRAM_SUBPATH :: `\obs-studio`
// Where the OBS installer puts obs64.exe by default.
DEFAULT_EXE_PATH :: `C:\Program Files` + OBS_PROGRAM_SUBPATH + OBS_EXE_SUBPATH
// The uninstall entry's key name and the start of its display name.
@(private)
OBS_UNINSTALL_NAME :: "OBS Studio"

// The environment variables naming the Program Files folders, both views.
@(private)
PROGRAM_DIR_VARS :: [?]string{"ProgramFiles", "ProgramFiles(x86)", "ProgramW6432"}

/*
Finds an installed OBS: the first obs64.exe that exists under the install folders OBS's uninstall entries
name, then under each of `steam_libraries` (Steam's OBS Studio), then under the Program Files folders, then
on PATH. Only reads the registry, the environment and the file system. `path` is allocated with
`allocator`.
*/
@(require_results)
find_obs_exe :: proc(steam_libraries: []string, allocator := context.allocator) -> (path: string, ok: bool) {
	install_dirs := uninstall_install_dirs(context.temp_allocator)
	program_dirs := make([dynamic]string, context.temp_allocator)
	for name in PROGRAM_DIR_VARS {
		if value, found := os.lookup_env(name, context.temp_allocator); found && value != "" {
			append(&program_dirs, value)
		}
	}
	candidates := obs_exe_candidates(install_dirs[:], steam_libraries, program_dirs[:], context.temp_allocator)
	if found, exists := first_existing(candidates[:], allocator); exists {return found, true}
	return process.find_on_path(OBS_EXE_NAME, allocator)
}

/*
Every obs64.exe path find_obs_exe tries before PATH, in order and de-duplicated case-insensitively:
`<dir>\bin\64bit\obs64.exe` for each install folder, `<lib>\steamapps\common\OBS Studio\bin\64bit\obs64.exe`
for each Steam library, then `<dir>\obs-studio\bin\64bit\obs64.exe` for each Program Files folder. Folders
have `/` turned into `\`, surrounding spaces and trailing separators removed; empty ones are skipped. The
list and its strings are allocated with `allocator`.
*/
obs_exe_candidates :: proc(
	install_dirs, steam_libraries, program_dirs: []string,
	allocator := context.allocator,
) -> [dynamic]string {
	candidates := make([dynamic]string, allocator)
	for dir in install_dirs {
		add_exe_candidate(&candidates, dir, "")
	}
	for library in steam_libraries {
		add_exe_candidate(&candidates, library, OBS_STEAM_SUBPATH)
	}
	for dir in program_dirs {
		add_exe_candidate(&candidates, dir, OBS_PROGRAM_SUBPATH)
	}
	return candidates
}

// The first of `candidates` that is an existing file, cloned with `allocator`.
@(require_results)
first_existing :: proc(candidates: []string, allocator := context.allocator) -> (path: string, ok: bool) {
	for candidate in candidates {
		if os.is_file(candidate) {return strings.clone(candidate, allocator), true}
	}
	return "", false
}

/*
The install folder an uninstall entry's command or icon value points into: the folder of the program it
names, with a surrounding quote pair or trailing arguments (after `.exe`) and an icon index (`,0`) removed,
and with a trailing `\bin\64bit` dropped, since OBS's icon is its executable. "" when the value names no
folder. The result is a view into `command` or allocated with the temp allocator.
*/
uninstall_command_dir :: proc(command: string) -> string {
	program := strings.trim_space(command)
	if strings.has_prefix(program, `"`) {
		program = program[1:]
		if end := strings.index_byte(program, '"'); end >= 0 {program = program[:end]}
	} else if end := index_fold(program, ".exe"); end >= 0 {
		program = program[:end + len(".exe")]
	} else if comma := strings.last_index_byte(program, ','); comma >= 0 {
		program = program[:comma]
	}
	program, _ = strings.replace_all(program, "/", `\`, context.temp_allocator)
	slash := strings.last_index_byte(program, '\\')
	if slash <= 0 {return ""}
	dir := program[:slash]
	if has_suffix_fold(dir, `\bin\64bit`) {dir = dir[:len(dir) - len(`\bin\64bit`)]}
	return dir
}

// Install folders of every OBS Studio uninstall entry, in the Windows Uninstall lists machine-wide (both
// views) then per user: InstallLocation, or when it is missing, the folders UninstallString and DisplayIcon
// point into. Allocated with `allocator`.
@(private)
uninstall_install_dirs :: proc(allocator: runtime.Allocator) -> [dynamic]string {
	Uninstall_Key :: struct {
		root: win.HKEY,
		path: string,
	}
	keys := [?]Uninstall_Key {
		{win.HKEY_LOCAL_MACHINE, `SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall`},
		{win.HKEY_LOCAL_MACHINE, `SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall`},
		{win.HKEY_CURRENT_USER, `SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall`},
	}
	dirs := make([dynamic]string, allocator)
	for key in keys {
		names, listed := winreg.subkey_names(key.root, key.path, context.temp_allocator)
		if !listed {continue}
		for name in names {
			entry := strings.concatenate({key.path, `\`, name}, context.temp_allocator)
			if !strings.equal_fold(name, OBS_UNINSTALL_NAME) {
				display, _ := winreg.read_string(key.root, entry, "DisplayName", context.temp_allocator)
				if !has_prefix_fold(display, OBS_UNINSTALL_NAME) {continue}
			}
			location, located := winreg.read_string(key.root, entry, "InstallLocation", context.temp_allocator)
			if located {
				append(&dirs, strings.clone(location, allocator))
				continue
			}
			for value in ([?]string{"UninstallString", "DisplayIcon"}) {
				command, found := winreg.read_string(key.root, entry, value, context.temp_allocator)
				if !found {continue}
				if dir := uninstall_command_dir(command); dir != "" {
					append(&dirs, strings.clone(dir, allocator))
				}
			}
		}
	}
	return dirs
}

// Appends `<dir><sub_path>\bin\64bit\obs64.exe` (with the list's allocator) unless `dir` is empty after
// normalising or the path is already listed, ignoring case.
@(private)
add_exe_candidate :: proc(candidates: ^[dynamic]string, dir, sub_path: string) {
	replaced, _ := strings.replace_all(strings.trim_space(dir), "/", `\`, context.temp_allocator)
	normal := strings.trim_right(replaced, `\`)
	if normal == "" {return}
	path := strings.concatenate({normal, sub_path, OBS_EXE_SUBPATH}, context.temp_allocator)
	for existing in candidates {
		if strings.equal_fold(existing, path) {return}
	}
	append(candidates, strings.clone(path, candidates.allocator))
}

@(private)
has_prefix_fold :: proc(s, prefix: string) -> bool {
	return len(s) >= len(prefix) && strings.equal_fold(s[:len(prefix)], prefix)
}

@(private)
has_suffix_fold :: proc(s, suffix: string) -> bool {
	return len(s) >= len(suffix) && strings.equal_fold(s[len(s) - len(suffix):], suffix)
}

// The byte index of the first case-insensitive match of the ASCII `pattern` in `s`, or -1.
@(private)
index_fold :: proc(s, pattern: string) -> int {
	for i in 0 ..= len(s) - len(pattern) {
		if strings.equal_fold(s[i:][:len(pattern)], pattern) {return i}
	}
	return -1
}
