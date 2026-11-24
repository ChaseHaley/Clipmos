#+build windows
// How Clipmos starts: its command line, and Start with Windows, the per-user Run value that launches it
// hidden when the user signs in. The Run calls take the key path under HKEY_CURRENT_USER, so tests work in a
// throwaway key and never in RUN_KEY.
package startup

import "core:strings"
import win "core:sys/windows"
import "clipmos:winreg"

// The per-user key Windows reads the programs to start at sign-in from.
RUN_KEY :: `Software\Microsoft\Windows\CurrentVersion\Run`
// The Run value Clipmos owns; tools/uninstall.ps1 removes it too.
VALUE_NAME :: "Clipmos"
// The flag the Run value starts Clipmos with, so it comes up hidden in the tray.
MINIMIZED_FLAG :: "--minimized"

/*
The command line the Run value holds for `exe`: the path in quotes, so one with spaces stays one argument,
then the minimized flag. Allocated with `allocator`.
*/
command_line :: proc(exe: string, allocator := context.allocator) -> string {
	return strings.concatenate({`"`, exe, `" `, MINIMIZED_FLAG}, allocator)
}

/*
The program a Run command line starts: the text inside its leading quotes, or up to its first space when it
is not quoted. A slice of `command`.
*/
command_program :: proc(command: string) -> string {
	trimmed := strings.trim_space(command)
	if strings.has_prefix(trimmed, `"`) {
		rest := trimmed[1:]
		end := strings.index_byte(rest, '"')
		return end < 0 ? rest : rest[:end]
	}
	end := strings.index_byte(trimmed, ' ')
	return end < 0 ? trimmed : trimmed[:end]
}

/*
Whether `HKCU\key_path` holds the Clipmos value and it starts `exe` (paths compared ignoring case). A value
left by Clipmos at another path, as an older install or a moved build, does not count.
*/
is_enabled :: proc(key_path, exe: string) -> bool {
	command, found := winreg.read_string(win.HKEY_CURRENT_USER, key_path, VALUE_NAME, context.temp_allocator)
	return found && strings.equal_fold(command_program(command), exe)
}

/*
Writes the Clipmos value of `HKCU\key_path` to start `exe` minimized, replacing any value there; the key is
created when missing. False when Windows refuses.
*/
@(require_results)
enable :: proc(key_path, exe: string) -> bool {
	return winreg.write_string(
		win.HKEY_CURRENT_USER,
		key_path,
		VALUE_NAME,
		command_line(exe, context.temp_allocator),
	)
}

// Deletes the Clipmos value of `HKCU\key_path`. True when it is gone, including when it was never there.
@(require_results)
disable :: proc(key_path: string) -> bool {
	return winreg.delete_value(win.HKEY_CURRENT_USER, key_path, VALUE_NAME)
}

// What Clipmos's command line asks for. The folders are slices of the arguments; "" when not given.
Args :: struct {
	// The development overrides that point Clipmos at folders of its own, so a test run never touches the
	// user's data. They go together.
	data_dir, videos_dir: string,
	// Start hidden in the tray, or minimized when there is none, as the Run value does at sign-in.
	minimized:            bool,
}

/*
Reads `--data-dir=<dir>`, `--videos-dir=<dir>` and `--minimized` from `args`, the arguments after the
program name; anything else is ignored. False when only one of the two folders is given.
*/
@(require_results)
parse_args :: proc(args: []string) -> (parsed: Args, ok: bool) {
	for arg in args {
		switch {
		case strings.has_prefix(arg, "--data-dir="):
			parsed.data_dir = arg[len("--data-dir="):]
		case strings.has_prefix(arg, "--videos-dir="):
			parsed.videos_dir = arg[len("--videos-dir="):]
		case arg == MINIMIZED_FLAG:
			parsed.minimized = true
		}
	}
	return parsed, (parsed.data_dir == "") == (parsed.videos_dir == "")
}

/*
The arguments that start `exe` again as Clipmos was started with `args`: its folders kept, so a development
run stays on its own data, and without the minimized flag, since a restart is asked for from the window.
The slice and the flags are allocated with `allocator`; `exe` is borrowed.
*/
restart_argv :: proc(exe: string, args: Args, allocator := context.allocator) -> []string {
	argv := make([dynamic]string, 0, 3, allocator)
	append(&argv, exe)
	if args.data_dir != "" {
		append(
			&argv,
			strings.concatenate({"--data-dir=", args.data_dir}, allocator),
			strings.concatenate({"--videos-dir=", args.videos_dir}, allocator),
		)
	}
	return argv[:]
}
