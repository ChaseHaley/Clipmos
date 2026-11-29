#+build windows
package audiolib

import "core:crypto/hash"
import "core:encoding/hex"
import "core:os"
import "core:strings"
import "core:time"
import "clipmos:process"

// The official latest Windows build of yt-dlp, and the checksum list published with it.
YTDLP_EXE_URL :: "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe"
YTDLP_SUMS_URL :: "https://github.com/yt-dlp/yt-dlp/releases/latest/download/SHA2-256SUMS"

// The file yt-dlp is installed as, and the name SHA2-256SUMS lists it under.
YTDLP_FILE :: "yt-dlp.exe"

// Where the yt-dlp that a YouTube import would run comes from.
Ytdlp_Location :: enum {
	// Neither beside clipmos.exe, nor in the tools folder, nor on PATH.
	Missing,
	// The copy ytdlp_install put in the tools folder, which ytdlp_update may replace.
	Managed,
	// A copy beside clipmos.exe or on PATH, which Clipmos leaves alone.
	Other,
}

// How long one download, or one self-update, may take before it is stopped.
@(private)
YTDLP_TIMEOUT :: 10 * time.Minute

// The progress a yt-dlp install reports once its checksum list is in, and once the download is.
@(private)
YTDLP_LISTED :: 0.05
@(private)
YTDLP_FETCHED :: 0.95

/*
Where the yt-dlp that `tools` resolves lives: in its tools folder, which downloads go to, elsewhere, or
nowhere. Searches PATH for a bare name, so it belongs on a user action rather than every frame. Its scratch
comes from context.allocator.
*/
ytdlp_locate :: proc(tools: ^process.Tools) -> Ytdlp_Location {
	path := process.tool_path(tools, .Yt_Dlp)
	defer delete(path)
	managed := join(tools.bin_dir, YTDLP_FILE, context.allocator)
	defer delete(managed)
	if strings.equal_fold(path, managed) {return .Managed}
	found, ok := process.find_on_path(path, context.allocator)
	delete(found)
	if ok {return .Other}
	return .Missing
}

/*
Downloads yt-dlp from exe_url into yt-dlp.exe in the tools folder of `tools`, creating the folder, after
checking it against the SHA-256 that the checksum list at sums_url gives for yt-dlp.exe. Both downloads
run Windows' own curl.exe, which also reads file:// URLs. The file is written as yt-dlp.exe.partial and
renamed into place only once verified, so a failed or cancelled install leaves any earlier copy as it
was and no partial file behind. Reports progress through `progress` (may be nil) and stops when `cancel`
(may be nil) becomes true; blocks, so it belongs on a worker thread. Call process.tools_refresh
afterwards so imports use the new copy.

The error's detail is allocated with `allocator`.
*/
@(require_results)
ytdlp_install :: proc(
	tools: ^process.Tools,
	exe_url, sums_url: string,
	progress: Progress_Proc,
	user: rawptr,
	cancel: ^bool,
	allocator := context.allocator,
) -> (
	err: Error,
) {
	if os_error := os.make_directory_all(tools.bin_dir); os_error != nil {
		return {failure = .File, os_error = os_error}
	}
	target := join(tools.bin_dir, YTDLP_FILE, context.allocator)
	defer delete(target)
	partial := strings.concatenate({target, ".partial"}, context.allocator)
	defer delete(partial)
	sums_path := join(tools.bin_dir, "SHA2-256SUMS.partial", context.allocator)
	defer delete(sums_path)
	defer {_ = os.remove(sums_path)}
	// Gone already once the install succeeds, since it was renamed into place.
	defer if os.exists(partial) {_ = os.remove(partial)}

	download := Download {
		progress = progress,
		user     = user,
	}
	report(&download, 0, "Checking the latest yt-dlp")
	if err = fetch(sums_url, sums_path, cancel, allocator); err.failure != .None {return}
	sums, read_err := os.read_entire_file(sums_path, context.allocator)
	defer delete(sums)
	if read_err != nil {return {failure = .File, os_error = read_err}}
	expected, listed := sha256sums_lookup(string(sums), YTDLP_FILE)
	if !listed {return {failure = .Not_Listed}}

	report(&download, YTDLP_LISTED, "Downloading yt-dlp")
	if err = fetch(exe_url, partial, cancel, allocator); err.failure != .None {return}
	report(&download, YTDLP_FETCHED, "Verifying yt-dlp")
	actual, hashed := file_sha256(partial, context.allocator)
	defer delete(actual)
	if !hashed || !strings.equal_fold(actual, expected) {return {failure = .Mismatch}}
	if os_error := os.rename(partial, target); os_error != nil {
		return {failure = .File, os_error = os_error}
	}
	report(&download, 1, "Installed")
	return {}
}

/*
Runs yt-dlp.exe -U in the tools folder of `tools`, yt-dlp's self-update, which fetches and checks the
latest release itself. Only the copy ytdlp_install manages should be updated this way; a copy on PATH
belongs to whoever put it there. Blocks, so it belongs on a worker thread, and stops when `cancel` (may be
nil) becomes true. `said` is yt-dlp's last word on success (such as "yt-dlp is up to date ..."); a
failure's detail is its last line on stderr, or on stdout when stderr is empty. Both are allocated with
`allocator`.
*/
@(require_results)
ytdlp_update :: proc(
	tools: ^process.Tools,
	cancel: ^bool,
	allocator := context.allocator,
) -> (
	said: string,
	err: Error,
) {
	exe := join(tools.bin_dir, YTDLP_FILE, context.allocator)
	defer delete(exe)
	argv := [?]string{exe, "-U"}
	result, spawn := process.run(argv[:], {timeout = YTDLP_TIMEOUT, cancel = cancel}, context.allocator)
	defer delete(result.stdout)
	defer delete(result.stderr)
	err = run_error(result, spawn, allocator)
	if err.failure == .Program_Failed && err.detail == "" {
		err.detail = strings.clone(last_line(result.stdout), allocator)
	}
	if err.failure != .None {return "", err}
	return strings.clone(last_line(result.stdout), allocator), {}
}

/*
The SHA-256 that a sha256sum-style list, such as yt-dlp's SHA2-256SUMS, gives for `name`: lines of
"<digest>  <name>", or "<digest> *<name>" for binary mode, with LF or CRLF endings. ok is false when no
line names it or its digest is not 64 hex digits. The digest is a slice of `text`, in its case.
*/
sha256sums_lookup :: proc(text, name: string) -> (digest: string, ok: bool) {
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		trimmed := strings.trim_space(line)
		space := strings.index_any(trimmed, " \t")
		if space < 0 {continue}
		file := strings.trim_left_space(trimmed[space:])
		if strings.trim_prefix(file, "*") != name {continue}
		digest = trimmed[:space]
		return digest, is_sha256_hex(digest)
	}
	return "", false
}

// Whether s is a SHA-256 digest written as 64 hex digits of either case.
@(private)
is_sha256_hex :: proc(s: string) -> bool {
	if len(s) != 64 {return false}
	for c in transmute([]u8)s {
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {return false}
	}
	return true
}

// The lower-case hex SHA-256 of the file at path, allocated with `allocator`; ok is false when it
// cannot be read.
@(private)
file_sha256 :: proc(path: string, allocator := context.allocator) -> (digest: string, ok: bool) {
	sum, err := hash.hash_file_by_name(.SHA256, path, false, context.allocator)
	defer delete(sum)
	if err != .None {return "", false}
	return string(hex.encode(sum, allocator)), true
}

/*
Downloads url to path with Windows' curl.exe, following redirects and failing on HTTP errors. A
failure's detail is allocated with `allocator`.
*/
@(private, require_results)
fetch :: proc(url, path: string, cancel: ^bool, allocator := context.allocator) -> Error {
	curl := curl_path(context.allocator)
	defer delete(curl)
	argv := [?]string{curl, "-L", "--fail", "--silent", "--show-error", "-o", path, url}
	result, spawn := process.run(argv[:], {timeout = YTDLP_TIMEOUT, cancel = cancel}, context.allocator)
	defer delete(result.stdout)
	defer delete(result.stderr)
	return run_error(result, spawn, allocator)
}

// %SystemRoot%\System32\curl.exe, which every supported Windows ships, or the bare name for PATH lookup
// when SystemRoot is unset. Allocated with `allocator`.
@(private)
curl_path :: proc(allocator := context.allocator) -> string {
	root, found := os.lookup_env("SystemRoot", allocator)
	defer delete(root, allocator)
	if !found || root == "" {return strings.clone("curl.exe", allocator)}
	path, _ := os.join_path({root, "System32", "curl.exe"}, allocator)
	return path
}
