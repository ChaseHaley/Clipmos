package process

import "base:runtime"

/*
The start of every ffmpeg command line: the program at `ffmpeg`, no banner, only errors on stderr (so a
failed run's stderr is just the error), and no reading from stdin, which run leaves empty. Allocated with
`allocator`.
*/
ffmpeg_argv :: proc(ffmpeg: string, allocator: runtime.Allocator) -> [dynamic]string {
	argv := make([dynamic]string, 0, 32, allocator)
	append(&argv, ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin")
	return argv
}
