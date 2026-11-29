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
TOOL_NAMES :: [Tool]string {
	.Ffmpeg  = "ffmpeg",
	.Ffprobe = "ffprobe",
	.Yt_Dlp  = "yt-dlp",
}

/*
Where each tool runs from: the first of the folder clipmos.exe runs from and `bin_dir` (the per-user tools
folder downloads go to) that holds it, so a copy dropped in either wins; a tool in neither stays its bare
name, which run looks up on PATH. tools_refresh resolves them again while other threads read them with
tool_path, so `paths` is only touched under `mutex`. Must not move once made.
*/
Tools :: struct {
	mutex:     sync.Mutex,
	paths:     [Tool]string,
	bin_dir:   string,
	allocator: runtime.Allocator,
}

// Resolves every tool over the app's folder and `bin_dir`, which is copied.
tools_init :: proc(t: ^Tools, bin_dir: string, allocator := context.allocator) {
	t.allocator = allocator
	t.bin_dir = strings.clone(bin_dir, allocator)
	t.paths = resolve_all(bin_dir, allocator)
}

// Frees the paths. Accepts Tools never made.
tools_destroy :: proc(t: ^Tools) {
	if t.allocator.procedure != nil {
		for path in t.paths {delete(path, t.allocator)}
		delete(t.bin_dir, t.allocator)
	}
	t^ = {}
}

// Resolves every tool again, so a tool that appeared since (such as a yt-dlp just downloaded into the tools
// folder) is used from now on.
tools_refresh :: proc(t: ^Tools) {
	fresh := resolve_all(t.bin_dir, t.allocator)
	sync.mutex_lock(&t.mutex)
	stale := t.paths
	t.paths = fresh
	sync.mutex_unlock(&t.mutex)
	for path in stale {delete(path, t.allocator)}
}

// The argv[0] to run `tool` with, allocated with `allocator`. Safe to call from any thread.
tool_path :: proc(t: ^Tools, tool: Tool, allocator := context.allocator) -> string {
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	return strings.clone(t.paths[tool], allocator)
}

/*
`<dir>\<name>.exe` for the first of `dirs` holding that file, else a copy of the bare `name` for PATH
lookup. Directories that are empty or do not exist are skipped. The result is allocated with `allocator`.
*/
resolve_tool_in :: proc(name: string, dirs: []string, allocator := context.allocator) -> string {
	file := strings.concatenate({name, ".exe"}, allocator)
	defer delete(file, allocator)
	for dir in dirs {
		if dir == "" {continue}
		path, err := os.join_path({dir, file}, allocator)
		if err != nil {continue}
		if os.is_file(path) {return path}
		delete(path, allocator)
	}
	return strings.clone(name, allocator)
}

@(private)
resolve_all :: proc(bin_dir: string, allocator: runtime.Allocator) -> (paths: [Tool]string) {
	// A folder that cannot be found is "", which resolve_tool_in skips.
	exe_dir, _ := os.get_executable_directory(allocator)
	defer delete(exe_dir, allocator)
	names := TOOL_NAMES
	for name, tool in names {paths[tool] = resolve_tool_in(name, {exe_dir, bin_dir}, allocator)}
	return paths
}
