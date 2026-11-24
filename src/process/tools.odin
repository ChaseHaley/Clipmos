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

// The resolved tool paths: filled once by resolve_tools, replaced by tool_refresh, read and written
// under tools_mutex.
@(private)
tools_once: sync.Once
@(private)
tools_mutex: sync.Mutex
@(private)
tool_paths: [Tool]string

/*
The argv[0] to run `tool` with. The first time any tool is asked for, every tool is resolved with
resolve_tool_in over the folder clipmos.exe runs from and then tool_bin_dir, so a copy dropped in
either wins. A tool in neither stays its bare name, which run then looks up on PATH as before. Safe
to call from any thread; the path is owned by the package for the life of the process and must not
be freed.
*/
tool_path :: proc(tool: Tool) -> string {
	sync.once_do(&tools_once, resolve_tools)
	sync.mutex_lock(&tools_mutex)
	defer sync.mutex_unlock(&tools_mutex)
	return tool_paths[tool]
}

/*
Resolves every tool again, as tool_path did the first time, so a tool that appeared since (such as a
yt-dlp just downloaded into tool_bin_dir) is used from now on. A path that changes keeps its old
string alive, since another thread may still hold it, so each change leaks one short string. Safe to
call from any thread.
*/
tool_refresh :: proc() {
	sync.once_do(&tools_once, resolve_tools)
	fresh := resolve_all(runtime.heap_allocator())
	sync.mutex_lock(&tools_mutex)
	defer sync.mutex_unlock(&tools_mutex)
	for path, tool in fresh {
		if path == tool_paths[tool] {
			delete(path, runtime.heap_allocator())
		} else {
			tool_paths[tool] = path
		}
	}
}

/*
%LOCALAPPDATA%\Clipmos\bin, the per-user folder tools are resolved from after the app's own folder and
downloaded into; ok is false when LOCALAPPDATA is unset or empty. Allocated with `allocator`.
*/
tool_bin_dir :: proc(allocator := context.allocator) -> (dir: string, ok: bool) {
	local, found := os.lookup_env("LOCALAPPDATA", allocator)
	defer delete(local, allocator)
	if !found || local == "" {return "", false}
	bin, err := os.join_path({local, "Clipmos", "bin"}, allocator)
	return bin, err == nil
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

// Fills tool_paths, allocating from the heap since the paths live as long as the process.
@(private)
resolve_tools :: proc() {
	tool_paths = resolve_all(runtime.heap_allocator())
}

// Every tool's path over the app's folder and then tool_bin_dir, allocated with `allocator`; the
// directory scratch is freed before it returns.
@(private)
resolve_all :: proc(allocator: runtime.Allocator) -> (paths: [Tool]string) {
	dirs := make([dynamic]string, allocator)
	defer {
		for dir in dirs {delete(dir, allocator)}
		delete(dirs)
	}
	if exe_dir, err := os.get_executable_directory(allocator); err == nil {append(&dirs, exe_dir)}
	if bin, ok := tool_bin_dir(allocator); ok {append(&dirs, bin)}
	for name, tool in TOOL_NAMES {paths[tool] = resolve_tool_in(name, dirs[:], allocator)}
	return paths
}
