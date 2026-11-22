package obs

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "clipmos:process"

/*
Starts OBS minimised to the tray with its WebSocket server on `port`, without waiting for it. OBS runs
in its own bin directory, where it finds its data and locale files. `message` says what happened (the
error text on failure) and is allocated with context.allocator; the caller deletes it.
*/
@(require_results)
launch_obs :: proc(exe_path: string, port: int) -> (message: string, ok: bool) {
	if !os.is_file(exe_path) {
		return fmt.aprintf("OBS executable not found at: %s", exe_path), false
	}
	working_dir := os.dir(exe_path)
	if working_dir == "" {
		working_dir = "."
	}
	port_buffer: [20]u8
	port_text := strconv.write_int(port_buffer[:], i64(port), 10)
	argv := []string{exe_path, "--minimize-to-tray", "--disable-shutdown-check", "--websocket_port", port_text}
	if err := process.start_detached(argv, working_dir, .Minimized); err != .None {
		return fmt.aprintf("Failed to launch OBS: %s", launch_error_text(err)), false
	}
	return strings.clone("OBS launched"), true
}

// Whether a lower-case process image name is OBS Studio's (64- or 32-bit build).
is_obs_process :: proc(lower_name: string) -> bool {
	return lower_name == "obs64.exe" || lower_name == "obs32.exe"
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
