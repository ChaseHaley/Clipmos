#+build windows
/*
The Clipmos audio library: the audio files a montage's audio clips can play. The library is nothing but
the files in the audio cache directory (%LOCALAPPDATA%\Clipmos\audio_cache), each named
"<uuid v4>_<name>", so it survives montages and restarts without an index. Tracks come in as copies of
local files or as MP3s that yt-dlp extracts from YouTube.

Every library proc takes the cache directory, creates it when it reads or writes the library, and
touches no file outside it. yt-dlp itself is not bundled: the procs in ytdlp.odin download and update
it in the tools folder of the process.Tools they are given, where ytdlp_locate looks for it.
*/
package audiolib

import "core:crypto"
import "core:encoding/uuid"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "clipmos:process"

/*
One file in the library. Every string is owned by the item and allocated with the allocator given to
the proc that returned it; item_destroy frees them.
*/
Item :: struct {
	// The file name inside the cache directory, "<uuid>_<name>"; it identifies the item.
	serve_name: string,
	// The name shown to the user: display_name of serve_name.
	filename:   string,
	// The full path of the file.
	path:       string,
	size:       i64,
	// The file's modification time in Unix epoch milliseconds; 0 when Windows reports none.
	added_ms:   i64,
}

/*
Called while a YouTube import runs, on the thread that runs it, with the overall fraction done
(0..1, never decreasing) and a short stage text for the UI.
*/
Progress_Proc :: #type proc(fraction: f64, stage: string, user: rawptr)

// Why a library or yt-dlp operation failed.
Failure :: enum {
	None,
	Cancelled,
	// import_youtube takes only http(s) URLs.
	Invalid_Url,
	// delete_item refuses empty names, names that could reach outside the library, and folders.
	Invalid_Name,
	// A file or folder could not be made, copied, read, renamed or removed: `os_error`.
	File,
	// The program (yt-dlp, or curl.exe for an install) did not run, or its output could not be read: `spawn`.
	Not_Run,
	Timed_Out,
	// The program exited with an error; `detail` is the last line it wrote.
	Program_Failed,
	// yt-dlp finished without leaving an audio file.
	No_Audio,
	// yt-dlp's checksum list has no entry for yt-dlp.exe.
	Not_Listed,
	// The downloaded yt-dlp does not match its published SHA-256.
	Mismatch,
}

// A failure and the values that say how. `detail` is allocated with the allocator the operation was given;
// free it with error_destroy.
Error :: struct {
	failure:  Failure,
	os_error: os.Error,
	spawn:    process.Error,
	detail:   string,
}

error_destroy :: proc(err: ^Error, allocator := context.allocator) {
	delete(err.detail, allocator)
	err^ = {}
}

// The length of the uuid prefix of every stored file name.
ID_LENGTH :: uuid.EXPECTED_LENGTH

// The name a local import gets when its source path has no file name.
DEFAULT_FILENAME :: "music.mp3"

// The share of a YouTube import's progress that the download takes; MP3 extraction takes the rest.
@(private)
DOWNLOAD_SHARE :: 0.9

// The yt-dlp output template after the uuid prefix: the title cut to 60 bytes, then the extension.
@(private)
TEMPLATE_SUFFIX :: "_%(title).60B.%(ext)s"

// How often, and how far apart, removing a leftover download file is tried, because the processes a
// cancelled yt-dlp started can still hold their files for a moment after the job is killed.
@(private)
REMOVE_ATTEMPTS :: 10
@(private)
REMOVE_RETRY :: 50 * time.Millisecond

// The name shown for serve_name: the part after the "<uuid>_" prefix, or the whole name without one.
display_name :: proc(serve_name: string) -> string {
	if len(serve_name) > ID_LENGTH + 1 && serve_name[ID_LENGTH] == '_' {
		return serve_name[ID_LENGTH + 1:]
	}
	return serve_name
}

// Frees the strings of an item that came from import_file or import_youtube.
item_destroy :: proc(item: Item, allocator := context.allocator) {
	delete(item.serve_name, allocator)
	delete(item.filename, allocator)
	delete(item.path, allocator)
}

/*
Every regular file in dir, newest modification first (ties by name, so the order is stable). A
directory that cannot be read gives an empty list. The array and every item are allocated with
`allocator`; items_destroy frees them.
*/
list :: proc(dir: string, allocator := context.allocator) -> [dynamic]Item {
	items := make([dynamic]Item, allocator)
	ensure_dir(dir)
	infos, err := os.read_all_directory_by_path(dir, allocator)
	defer os.file_info_slice_delete(infos, allocator)
	if err != nil {return items}
	for info in infos {
		if info.type != .Regular {continue}
		append(&items, to_item(dir, strings.clone(info.name, allocator), info, allocator))
	}
	slice.sort_by(items[:], proc(a, b: Item) -> bool {
		if a.added_ms != b.added_ms {return a.added_ms > b.added_ms}
		return a.serve_name < b.serve_name
	})
	return items
}

// Frees a list and every item in it, with the allocator the list was made with.
items_destroy :: proc(items: ^[dynamic]Item) {
	for item in items^ {item_destroy(item, items.allocator)}
	delete(items^)
	items^ = {}
}

/*
Copies source_path into the library under a fresh "<uuid>_<file name>" name. On failure (File) the item
is empty. The item's strings are allocated with `allocator`.
*/
@(require_results)
import_file :: proc(dir, source_path: string, allocator := context.allocator) -> (item: Item, err: Error) {
	ensure_dir(dir)
	filename := os.base(source_path)
	if filename == "" || filename == "." || filename == ".." {filename = DEFAULT_FILENAME}

	id_buffer: [ID_LENGTH]u8
	id := new_id(id_buffer[:])
	serve_name := strings.concatenate({id, "_", filename}, allocator)
	path := join(dir, serve_name, allocator)

	info: os.File_Info
	os_error := os.copy_file(path, source_path)
	if os_error == nil {info, os_error = os.stat(path, allocator)}
	defer os.file_info_delete(info, allocator)
	if os_error != nil {
		// A copy that failed halfway must not show up in the library.
		_ = os.remove(path)
		delete(serve_name, allocator)
		delete(path, allocator)
		return {}, {failure = .File, os_error = os_error}
	}
	return to_item_at(serve_name, path, info, allocator), {}
}

/*
Downloads the audio of a YouTube video as an MP3 into the library with yt-dlp (see youtube_argv),
reporting progress through `progress` (may be nil) and stopping when `cancel` (may be nil) becomes
true. Blocks until yt-dlp ends, so it belongs on a worker thread.

Only http(s) URLs are accepted; is_youtube_url is the stricter check for the UI. On failure or cancel
the item is empty and every file the download left in dir is removed. The item's strings and the error
are allocated with `allocator`.
*/
@(require_results)
import_youtube :: proc(
	tools: ^process.Tools,
	dir, url: string,
	progress: Progress_Proc,
	user: rawptr,
	cancel: ^bool,
	allocator := context.allocator,
) -> (
	item: Item,
	err: Error,
) {
	trimmed := strings.trim_space(url)
	if !strings.has_prefix(trimmed, "http://") && !strings.has_prefix(trimmed, "https://") {
		return {}, {failure = .Invalid_Url}
	}
	ensure_dir(dir)

	id_buffer: [ID_LENGTH]u8
	id := new_id(id_buffer[:])
	argv := youtube_argv(tools, dir, trimmed, id, allocator)
	defer argv_destroy(argv, allocator)

	download := Download {
		progress = progress,
		user     = user,
	}
	report(&download, 0, "Starting yt-dlp")
	options := process.Run_Options {
		cancel  = cancel,
		on_line = on_download_line,
		user    = &download,
	}
	result, spawn := process.run(argv, options, allocator)
	defer delete(result.stdout, allocator)
	defer delete(result.stderr, allocator)

	err = run_error(result, spawn, allocator)
	if err.failure == .None {
		claimed: bool
		item, claimed = claim_download(dir, id, allocator)
		if !claimed {err.failure = .No_Audio}
	}
	if err.failure != .None {
		discard_download(dir, id)
		return {}, err
	}
	report(&download, 1, "Saved")
	return item, {}
}

// How a program run went: no failure when it exited cleanly. A failure's detail is the last line the
// program wrote to stderr, allocated with `allocator`.
@(private)
run_error :: proc(result: process.Run_Result, spawn: process.Error, allocator := context.allocator) -> Error {
	switch {
	case spawn != .None:
		return {failure = .Not_Run, spawn = spawn}
	case result.cancelled:
		return {failure = .Cancelled}
	case result.timed_out:
		return {failure = .Timed_Out}
	case result.exit_code != 0:
		return {failure = .Program_Failed, detail = strings.clone(last_line(result.stderr), allocator)}
	}
	return {}
}

/*
The exact yt-dlp command for a YouTube import, with yt-dlp as `tools` resolves it: extract the audio as
MP3, one video only, ASCII file names, one progress line per update, written to dir as
"<id>_<title cut to 60 bytes>.<ext>". When `tools` finds ffmpeg in a folder rather than leaving it to PATH,
that folder is passed with --ffmpeg-location, since yt-dlp does not search Clipmos's folders. The slice and
every string in it are allocated with `allocator`; argv_destroy frees them.
*/
youtube_argv :: proc(
	tools: ^process.Tools,
	dir, url, id: string,
	allocator := context.allocator,
) -> []string {
	ytdlp := process.tool_path(tools, .Yt_Dlp, allocator)
	defer delete(ytdlp, allocator)
	fixed := [?]string {
		ytdlp,
		"-x",
		"--audio-format",
		"mp3",
		"--no-playlist",
		"--restrict-filenames",
		"--newline",
	}
	name := strings.concatenate({id, TEMPLATE_SUFFIX}, allocator)
	defer delete(name, allocator)
	ffmpeg := process.tool_path(tools, .Ffmpeg, allocator)
	defer delete(ffmpeg, allocator)
	located := strings.contains_any(ffmpeg, `\/`)

	argv := make([]string, len(fixed) + (located ? 2 : 0) + 3, allocator)
	n := 0
	for arg in fixed {
		argv[n] = strings.clone(arg, allocator)
		n += 1
	}
	if located {
		argv[n] = strings.clone("--ffmpeg-location", allocator)
		argv[n + 1] = strings.clone(os.dir(ffmpeg), allocator)
		n += 2
	}
	argv[n] = strings.clone("-o", allocator)
	argv[n + 1] = join(dir, name, allocator)
	argv[n + 2] = strings.clone(url, allocator)
	return argv
}

// Frees what youtube_argv returned.
argv_destroy :: proc(argv: []string, allocator := context.allocator) {
	for arg in argv {delete(arg, allocator)}
	delete(argv, allocator)
}

/*
The download fraction (0..1) in a yt-dlp progress line such as "[download]  42.5% of 3.20MiB at
1.00MiB/s ETA 00:02"; ok is false for every other line, including "[download] Destination: ...".
*/
parse_progress :: proc(line: string) -> (fraction: f64, ok: bool) {
	tag :: "[download]"
	if !strings.has_prefix(line, tag) {return}
	rest := strings.trim_left_space(line[len(tag):])
	percent := strings.index_byte(rest, '%')
	if percent <= 0 {return}
	value := strconv.parse_f64(rest[:percent]) or_return
	// NaN compares unequal to itself and is no progress.
	if value != value {return}
	return clamp(value / 100, 0, 1), true
}

/*
Moves the finished download with prefix id into the library: picks the extracted MP3 (any other
finished file when there is none) and removes every other file with that prefix, such as an
intermediate .webm. ok is false when no finished file exists. The item's strings are allocated with
`allocator`.
*/
@(require_results)
claim_download :: proc(dir, id: string, allocator := context.allocator) -> (item: Item, ok: bool) {
	infos, err := os.read_all_directory_by_path(dir, allocator)
	defer os.file_info_slice_delete(infos, allocator)
	if err != nil {return}

	chosen := -1
	for info, i in infos {
		if !is_download(info, id) || is_partial(info.name) {continue}
		if is_mp3(info.name) && !(chosen >= 0 && is_mp3(infos[chosen].name)) {
			chosen = i
		} else if chosen < 0 {
			chosen = i
		}
	}
	if chosen < 0 {return}
	for info, i in infos {
		if i != chosen && is_download(info, id) {remove_retrying(info.fullpath)}
	}
	return to_item(dir, strings.clone(infos[chosen].name, allocator), infos[chosen], allocator), true
}

// Removes every file a download with prefix id left in dir: partial (.part, .ytdl, .temp.*) or not.
discard_download :: proc(dir, id: string) {
	infos, err := os.read_all_directory_by_path(dir, context.allocator)
	defer os.file_info_slice_delete(infos, context.allocator)
	if err != nil {return}
	for info in infos {
		if is_download(info, id) {remove_retrying(info.fullpath)}
	}
}

/*
Removes dir\serve_name. Names with "/", "\", ":" or "..", and empty names, are rejected (Invalid_Name)
so nothing outside dir can be reached; so is a name that is a directory. A missing file is fine.
*/
@(require_results)
delete_item :: proc(dir, serve_name: string) -> Error {
	if serve_name == "" || strings.contains_any(serve_name, `/\:`) || strings.contains(serve_name, "..") {
		return {failure = .Invalid_Name}
	}
	path := join(dir, serve_name, context.allocator)
	defer delete(path)
	if os.is_directory(path) {return {failure = .Invalid_Name}}
	if !os.exists(path) {return {}}
	if os_error := os.remove(path); os_error != nil {return {failure = .File, os_error = os_error}}
	return {}
}

/*
Whether url is an http(s) link to one YouTube video: youtube.com (www., m., music.) /watch?v=<id>,
/shorts/<id> or /live/<id>, or youtu.be/<id>. Surrounding spaces are ignored; links with user info
("user@host") are not accepted, so the host cannot be disguised.
*/
is_youtube_url :: proc(url: string) -> bool {
	rest := strings.trim_space(url)
	scheme_end := strings.index(rest, "://")
	if scheme_end < 0 {return false}
	scheme := rest[:scheme_end]
	if !strings.equal_fold(scheme, "https") && !strings.equal_fold(scheme, "http") {return false}
	rest = rest[scheme_end + len("://"):]

	host_end := strings.index_any(rest, "/?#")
	if host_end < 0 {host_end = len(rest)}
	host, tail := rest[:host_end], rest[host_end:]
	if strings.contains_rune(host, '@') {return false}
	if colon := strings.index_byte(host, ':'); colon >= 0 {host = host[:colon]}

	path_end := strings.index_any(tail, "?#")
	if path_end < 0 {path_end = len(tail)}
	path := tail[:path_end]

	if strings.equal_fold(host, "youtu.be") {return path_id(path, "/")}
	youtube_hosts := [?]string{"youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com"}
	for youtube_host in youtube_hosts {
		if !strings.equal_fold(host, youtube_host) {continue}
		if path == "/watch" || path == "/watch/" {return has_video_param(tail[path_end:])}
		return path_id(path, "/shorts/") || path_id(path, "/live/")
	}
	return false
}

// Whether path is prefix followed by a non-empty id with no further path segment.
@(private)
path_id :: proc(path, prefix: string) -> bool {
	if !strings.has_prefix(path, prefix) {return false}
	id := strings.trim_suffix(path[len(prefix):], "/")
	return id != "" && !strings.contains_rune(id, '/')
}

// Whether a "?query#fragment" tail has a non-empty v parameter.
@(private)
has_video_param :: proc(tail: string) -> bool {
	if !strings.has_prefix(tail, "?") {return false}
	query := tail[1:]
	if fragment := strings.index_byte(query, '#'); fragment >= 0 {query = query[:fragment]}
	for param in strings.split_iterator(&query, "&") {
		if strings.has_prefix(param, "v=") && len(param) > len("v=") {return true}
	}
	return false
}

// The state a YouTube import's line callback reports progress through.
@(private)
Download :: struct {
	progress: Progress_Proc,
	user:     rawptr,
	fraction: f64,
}

@(private)
on_download_line :: proc(line: string, user: rawptr) {
	download := (^Download)(user)
	if fraction, ok := parse_progress(line); ok {
		report(download, fraction * DOWNLOAD_SHARE, "Downloading")
	} else if strings.has_prefix(line, "[ExtractAudio]") {
		report(download, DOWNLOAD_SHARE, "Converting to MP3")
	}
}

// Reports progress, never going backwards: yt-dlp restarts at 0% for each file it downloads.
@(private)
report :: proc(download: ^Download, fraction: f64, stage: string) {
	if download.progress == nil {return}
	download.fraction = max(download.fraction, fraction)
	download.progress(download.fraction, stage, download.user)
}

// The last non-empty line of text, trimmed, or all of text trimmed when it has none.
@(private)
last_line :: proc(text: string) -> string {
	rest := text
	last := ""
	for line in strings.split_lines_iterator(&rest) {
		if trimmed := strings.trim_space(line); trimmed != "" {last = trimmed}
	}
	return last if last != "" else strings.trim_space(text)
}

// Whether info is a regular file of the download with prefix id.
@(private)
is_download :: proc(info: os.File_Info, id: string) -> bool {
	return info.type == .Regular && strings.has_prefix(info.name, id)
}

// Whether name is a file yt-dlp or ffmpeg is still writing or has not finished.
@(private)
is_partial :: proc(name: string) -> bool {
	lower := strings.to_lower(name, context.allocator)
	defer delete(lower)
	if strings.has_suffix(lower, ".part") || strings.has_suffix(lower, ".ytdl") {return true}
	return strings.contains(lower, ".part-frag") || strings.contains(lower, ".temp.")
}

@(private)
is_mp3 :: proc(name: string) -> bool {
	return len(name) >= 4 && strings.equal_fold(name[len(name) - 4:], ".mp3")
}

/*
Removes path, retrying for a moment while another process still holds it. Leftovers that cannot be
removed are left alone: they are visible in the library and can be deleted from there.
*/
@(private)
remove_retrying :: proc(path: string) {
	for _ in 0 ..< REMOVE_ATTEMPTS {
		if os.remove(path) == nil || !os.exists(path) {return}
		time.sleep(REMOVE_RETRY)
	}
}

// Creates dir; a failure shows up as the error of the operation that follows.
@(private)
ensure_dir :: proc(dir: string) {
	_ = os.make_directory_all(dir)
}

// dir\name, allocated with `allocator`.
@(private)
join :: proc(dir, name: string, allocator := context.allocator) -> string {
	path, _ := os.join_path({dir, name}, allocator)
	return path
}

// The item for info, a file in dir; it takes ownership of serve_name, allocated with `allocator`.
@(private)
to_item :: proc(dir, serve_name: string, info: os.File_Info, allocator := context.allocator) -> Item {
	return to_item_at(serve_name, join(dir, serve_name, allocator), info, allocator)
}

// The item for info; it takes ownership of serve_name and path, allocated with `allocator`.
@(private)
to_item_at :: proc(serve_name, path: string, info: os.File_Info, allocator := context.allocator) -> Item {
	return Item {
		serve_name = serve_name,
		filename = strings.clone(display_name(serve_name), allocator),
		path = path,
		size = info.size,
		added_ms = time.time_to_unix_nano(info.modification_time) / i64(time.Millisecond),
	}
}

/*
A fresh uuid v4 written into buffer (at least ID_LENGTH bytes). The generator is the system entropy
source, because uuid.generate_v4 requires a cryptographic generator and the context's default may not
be one.
*/
@(private)
new_id :: proc(buffer: []u8) -> string {
	context.random_generator = crypto.random_generator()
	return uuid.to_string(uuid.generate_v4(), buffer)
}
