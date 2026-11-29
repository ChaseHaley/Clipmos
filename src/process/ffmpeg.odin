package process

import "base:runtime"

/*
The start of every ffmpeg command line: the ffmpeg `tools` resolves, no banner, only errors on stderr (so a
failed run's stderr is just the error), and no reading from stdin, which run leaves empty. Allocated with
`allocator`.
*/
ffmpeg_argv :: proc(tools: ^Tools, allocator: runtime.Allocator) -> [dynamic]string {
	argv := make([dynamic]string, 0, 32, allocator)
	append(&argv, tool_path(tools, .Ffmpeg, allocator), "-hide_banner", "-loglevel", "error", "-nostdin")
	return argv
}
