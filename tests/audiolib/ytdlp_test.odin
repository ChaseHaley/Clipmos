#+build windows
package audiolib_test

import "core:crypto/hash"
import "core:encoding/hex"
import "core:os"
import "core:strings"
import "core:testing"
import "clipmos:audiolib"
import "clipmos:process"

// What the fake yt-dlp.exe the install tests serve contains.
@(private = "file")
FAKE_EXE :: "not really yt-dlp"

// Makes a fresh temporary directory, allocated with context.allocator; scratch_remove cleans it up.
@(private = "file")
scratch_dir :: proc(t: ^testing.T) -> string {
	dir, err := os.make_directory_temp("", "clipmos_ytdlp_*", context.allocator)
	testing.expect_value(t, err, nil)
	return dir
}

@(private = "file")
scratch_remove :: proc(dir: string) {
	_ = os.remove_all(dir)
	delete(dir)
}

// dir\name, allocated with context.temp_allocator.
@(private = "file")
in_dir :: proc(dir, name: string) -> string {
	path, _ := os.join_path({dir, name}, context.temp_allocator)
	return path
}

@(private = "file")
put_file :: proc(t: ^testing.T, path, data: string) {
	testing.expect_value(t, os.write_entire_file(path, data), nil)
}

// How many entries dir holds.
@(private = "file")
entry_count :: proc(t: ^testing.T, dir: string) -> int {
	infos, err := os.read_all_directory_by_path(dir, context.allocator)
	defer os.file_info_slice_delete(infos, context.allocator)
	testing.expect_value(t, err, nil)
	return len(infos)
}

// The lower-case hex SHA-256 of data, allocated with context.temp_allocator.
@(private = "file")
sha256_hex :: proc(data: string) -> string {
	sum := hash.hash_string(.SHA256, data, context.temp_allocator)
	return string(hex.encode(sum, context.temp_allocator))
}

// A file:// URL for a local path that curl.exe reads, allocated with context.temp_allocator.
@(private = "file")
file_url :: proc(path: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "file:///")
	for c in transmute([]u8)path {
		switch c {
		case '\\':
			strings.write_byte(&b, '/')
		case ' ':
			strings.write_string(&b, "%20")
		case '%':
			strings.write_string(&b, "%25")
		case '#':
			strings.write_string(&b, "%23")
		case:
			strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

/*
A release folder under root serving FAKE_EXE as yt-dlp.exe and a SHA2-256SUMS whose yt-dlp.exe line
carries `digest`, as file:// URLs, and the bin folder to install into, which does not exist yet. All
allocated with context.temp_allocator.
*/
@(private = "file")
fake_release :: proc(t: ^testing.T, root, digest: string) -> (exe_url, sums_url, bin: string) {
	release := in_dir(root, "release")
	testing.expect_value(t, os.make_directory(release), nil)
	exe := in_dir(release, "yt-dlp.exe")
	put_file(t, exe, FAKE_EXE)
	sums := in_dir(release, "SHA2-256SUMS")
	listing := strings.concatenate(
		{sha256_hex("other"), "  yt-dlp\r\n", digest, "  yt-dlp.exe\r\n"},
		context.temp_allocator,
	)
	put_file(t, sums, listing)
	return file_url(exe), file_url(sums), in_dir(root, "bin")
}

@(test)
sha256sums_lookup_finds_the_named_file :: proc(t: ^testing.T) {
	a := strings.repeat("a", 64, context.temp_allocator)
	b := strings.repeat("B", 64, context.temp_allocator)
	text := strings.concatenate(
		{a, "  yt-dlp\n", b, " *yt-dlp.exe\r\n", "short  yt-dlp_x86.exe\n", "\n"},
		context.temp_allocator,
	)
	digest, ok := audiolib.sha256sums_lookup(text, "yt-dlp.exe")
	testing.expect(t, ok)
	testing.expect_value(t, digest, b)
	digest, ok = audiolib.sha256sums_lookup(text, "yt-dlp")
	testing.expect(t, ok)
	testing.expect_value(t, digest, a)
	_, ok = audiolib.sha256sums_lookup(text, "yt-dlp_x86.exe")
	testing.expect(t, !ok, "a digest that is not 64 hex digits is refused")
	_, ok = audiolib.sha256sums_lookup(text, "yt-dlp_arm64.exe")
	testing.expect(t, !ok, "a name the list lacks is not found")
	_, ok = audiolib.sha256sums_lookup("", "yt-dlp.exe")
	testing.expect(t, !ok)
}

@(test)
ytdlp_install_places_a_verified_download :: proc(t: ^testing.T) {
	root := scratch_dir(t)
	defer scratch_remove(root)
	// The published digest's case does not matter.
	digest := strings.to_upper(sha256_hex(FAKE_EXE), context.temp_allocator)
	exe_url, sums_url, bin := fake_release(t, root, digest)

	install := audiolib.ytdlp_install(bin, exe_url, sums_url, nil, nil, nil)
	defer audiolib.error_destroy(&install)
	testing.expectf(t, install.failure == .None, "install failed: %v", install)
	data, err := os.read_entire_file(in_dir(bin, "yt-dlp.exe"), context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, string(data), FAKE_EXE)
	testing.expect_value(t, entry_count(t, bin), 1)
}

@(test)
ytdlp_install_refuses_a_mismatched_download :: proc(t: ^testing.T) {
	root := scratch_dir(t)
	defer scratch_remove(root)
	exe_url, sums_url, bin := fake_release(t, root, sha256_hex("something else"))
	testing.expect_value(t, os.make_directory(bin), nil)
	installed := in_dir(bin, "yt-dlp.exe")
	put_file(t, installed, "old")

	install := audiolib.ytdlp_install(bin, exe_url, sums_url, nil, nil, nil)
	defer audiolib.error_destroy(&install)
	testing.expect_value(t, install.failure, audiolib.Failure.Mismatch)
	data, err := os.read_entire_file(installed, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, string(data), "old")
	testing.expect_value(t, entry_count(t, bin), 1)
}

@(test)
ytdlp_install_reports_a_failed_download :: proc(t: ^testing.T) {
	root := scratch_dir(t)
	defer scratch_remove(root)
	exe_url, _, bin := fake_release(t, root, sha256_hex(FAKE_EXE))
	missing := file_url(in_dir(root, "missing"))

	install := audiolib.ytdlp_install(bin, exe_url, missing, nil, nil, nil)
	defer audiolib.error_destroy(&install)
	testing.expect_value(t, install.failure, audiolib.Failure.Program_Failed)
	testing.expect(t, install.detail != "", "the failure carries curl's reason")
	testing.expect_value(t, entry_count(t, bin), 0)
}

/*
Points LOCALAPPDATA at a scratch folder, so process.tool_bin_dir is its Clipmos\bin, and checks that a
yt-dlp appearing there is used only once the tools are resolved again. LOCALAPPDATA and the tool paths
are put back before the test ends.
*/
@(test)
ytdlp_locate_finds_a_download_after_refresh :: proc(t: ^testing.T) {
	root := scratch_dir(t)
	defer scratch_remove(root)
	saved, had := os.lookup_env("LOCALAPPDATA", context.allocator)
	defer delete(saved)
	defer {
		if had {_ = os.set_env("LOCALAPPDATA", saved)} else {_ = os.unset_env("LOCALAPPDATA")}
		process.tool_refresh()
	}
	testing.expect_value(t, os.set_env("LOCALAPPDATA", root), nil)
	process.tool_refresh()
	bin, ok := process.tool_bin_dir(context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, bin, in_dir(in_dir(root, "Clipmos"), "bin"))
	before := audiolib.ytdlp_locate(bin)
	testing.expect(t, before != .Managed)

	testing.expect_value(t, os.make_directory_all(bin), nil)
	exe := in_dir(bin, "yt-dlp.exe")
	put_file(t, exe, FAKE_EXE)
	testing.expect_value(t, audiolib.ytdlp_locate(bin), before)
	process.tool_refresh()
	testing.expect_value(t, process.tool_path(.Yt_Dlp), exe)
	testing.expect_value(t, audiolib.ytdlp_locate(bin), audiolib.Ytdlp_Location.Managed)
}
