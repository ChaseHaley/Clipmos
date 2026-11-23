#+build windows
package process

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"

// The external programs Clipmos runs; each resolves through tool_path.
Tool :: enum {
	Ffmpeg,
	Ffprobe,
	Yt_Dlp,
}

// Each tool's bare program name, as PATH lookup finds it.
@(private)
TOOL_NAMES := [Tool]string {
	.Ffmpeg  = "ffmpeg",
	.Ffprobe = "ffprobe",
	.Yt_Dlp  = "yt-dlp",
}

// The resolved tool paths, filled once by resolve_tools.
@(private)
tools_once: sync.Once
@(private)
tool_paths: [Tool]string

/*
The argv[0] to run `tool` with. The first time any tool is asked for, every tool is resolved with
resolve_tool_in over the folder clipmos.exe runs from and then %LOCALAPPDATA%\Clipmos\bin (skipped
when LOCALAPPDATA is unset), so a copy dropped in either wins. A tool in neither stays its bare name,
which run then looks up on PATH as before. Safe to call from any thread; the path is owned by the
package for the life of the process and must not be freed.
*/
tool_path :: proc(tool: Tool) -> string {
	sync.once_do(&tools_once, resolve_tools)
	return tool_paths[tool]
}

/*
`<dir>\<name>.exe` for the first of `dirs` holding that file, else a copy of the bare `name` for PATH
lookup. Directories that do not exist are skipped. The result is allocated with `allocator`.
*/
resolve_tool_in :: proc(name: string, dirs: []string, allocator := context.allocator) -> string {
	file := strings.concatenate({name, ".exe"}, allocator)
	defer delete(file, allocator)
	for dir in dirs {
		path, err := os.join_path({dir, file}, allocator)
		if err != nil {continue}
		if os.is_file(path) {return path}
		delete(path, allocator)
	}
	return strings.clone(name, allocator)
}

// Fills tool_paths, allocating from the heap since the paths live as long as the process; the
// directory scratch is freed before it returns.
@(private)
resolve_tools :: proc() {
	allocator := runtime.heap_allocator()
	dirs := make([dynamic]string, allocator)
	defer {
		for dir in dirs {delete(dir, allocator)}
		delete(dirs)
	}
	if exe_dir, err := os.get_executable_directory(allocator); err == nil {append(&dirs, exe_dir)}
	local, found := os.lookup_env("LOCALAPPDATA", allocator)
	defer delete(local, allocator)
	if found && local != "" {
		if bin, err := os.join_path({local, "Clipmos", "bin"}, allocator); err == nil {append(&dirs, bin)}
	}
	for name, tool in TOOL_NAMES {tool_paths[tool] = resolve_tool_in(name, dirs[:], allocator)}
}
