package obs

import "core:fmt"
import "core:os"
import "core:strings"
import "clipmos:process"

// The name of the OBS profile and of the scene collection Clipmos sets up and launches OBS with.
CLIPMOS_PROFILE :: "Clipmos"

// OBS Studio's process image names: the 64- and the 32-bit build.
OBS_PROCESS_NAMES :: [?]string{"obs64.exe", "obs32.exe"}

/*
Starts OBS minimised to the tray with its WebSocket server on `port`, without waiting for it, and with
`use_clipmos_profile` in the Clipmos profile and scene collection (see launch_argv). OBS runs in its own bin
directory, where it finds its data and locale files. `message` says what happened (the error text on
failure) and is allocated with context.allocator; the caller deletes it.
*/
@(require_results)
launch_obs :: proc(exe_path: string, port: int, use_clipmos_profile: bool) -> (message: string, ok: bool) {
	if !os.is_file(exe_path) {
		return fmt.aprintf("OBS executable not found at: %s", exe_path), false
	}
	working_dir := os.dir(exe_path)
	if working_dir == "" {
		working_dir = "."
	}
	argv := launch_argv(exe_path, port, use_clipmos_profile, context.temp_allocator)
	if err := process.start_detached(argv, working_dir, .Minimized); err != .None {
		return fmt.aprintf("Failed to launch OBS: %s", launch_error_text(err)), false
	}
	return strings.clone("OBS launched"), true
}

/*
The command line launch_obs starts OBS with: minimised to the tray, without the unclean-shutdown prompt,
with the WebSocket server on `port`, and with `use_clipmos_profile` also `--profile Clipmos --collection
Clipmos` (process quotes each element). OBS only reads these flags when it starts, so an OBS that already
runs keeps its profile. The slice and the port text are allocated with `allocator`; the other elements
are `exe_path` and constants.
*/
launch_argv :: proc(
	exe_path: string,
	port: int,
	use_clipmos_profile: bool,
	allocator := context.allocator,
) -> []string {
	argv := make([dynamic]string, 0, 9, allocator)
	port_text := fmt.aprintf("%d", port, allocator = allocator)
	append(&argv, exe_path, "--minimize-to-tray", "--disable-shutdown-check", "--websocket_port", port_text)
	if use_clipmos_profile {
		append(&argv, "--profile", CLIPMOS_PROFILE, "--collection", CLIPMOS_PROFILE)
	}
	return argv[:]
}

// Whether a process image name is OBS Studio's, ignoring case.
is_obs_process :: proc(name: string) -> bool {
	names := OBS_PROCESS_NAMES
	for obs_name in names {
		if strings.equal_fold(name, obs_name) {return true}
	}
	return false
}

@(private, require_results)
launch_error_text :: proc(err: process.Error) -> string {
	switch err {
	case .None:
		return "no error"
	case .Not_Found:
		return "the executable could not be found"
	case .Start_Failed:
		return "Windows refused to start it"
	case .Io:
		return "an I/O error occurred"
	}
	return "unknown error"
}
