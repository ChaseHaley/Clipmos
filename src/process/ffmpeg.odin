package process

import "base:runtime"

/*
Only errors reach stderr, so a failed run's stderr is just the error, and ffmpeg never reads stdin, which
run leaves empty. Allocated with `allocator`.
*/
ffmpeg_argv :: proc(tools: ^Tools, allocator: runtime.Allocator) -> [dynamic]string {
	argv := make([dynamic]string, 0, 32, allocator)
	append(&argv, tool_path(tools, .Ffmpeg, allocator), "-hide_banner", "-loglevel", "error", "-nostdin")
	return argv
}
