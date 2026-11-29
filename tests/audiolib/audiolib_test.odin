#+build windows
package audiolib_test

import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "clipmos:audiolib"
import "clipmos:process"

// A fixed uuid prefix for files the tests place as if a download had left them.
@(private = "file")
ID :: "0f8fad5b-d9cb-469f-a165-70867728950e"

// Makes a fresh temporary directory, allocated with context.allocator; remove_dir cleans it up.
@(private = "file")
make_dir :: proc(t: ^testing.T) -> string {
	dir, err := os.make_directory_temp("", "clipmos_audiolib_*", context.allocator)
	testing.expect_value(t, err, nil)
	return dir
}

@(private = "file")
remove_dir :: proc(dir: string) {
	_ = os.remove_all(dir)
	delete(dir)
}

// dir\name, allocated with context.temp_allocator.
@(private = "file")
path_in :: proc(dir, name: string) -> string {
	path, _ := os.join_path({dir, name}, context.temp_allocator)
	return path
}

@(private = "file")
write_file :: proc(t: ^testing.T, path, data: string) {
	testing.expect_value(t, os.write_entire_file(path, data), nil)
}

@(private = "file")
set_modified :: proc(t: ^testing.T, path: string, unix_secs: i64) {
	stamp := time.unix(unix_secs, 0)
	testing.expect_value(t, os.change_times(path, stamp, stamp), nil)
}

// The names of the regular files in dir, in directory order, allocated with context.temp_allocator.
@(private = "file")
names_in :: proc(t: ^testing.T, dir: string) -> []string {
	infos, err := os.read_all_directory_by_path(dir, context.allocator)
	defer os.file_info_slice_delete(infos, context.allocator)
	testing.expect_value(t, err, nil)
	names := make([dynamic]string, context.temp_allocator)
	for info in infos {append(&names, strings.clone(info.name, context.temp_allocator))}
	return names[:]
}

// The test run puts the pinned ffmpeg beside the test executable, so the bundled-ffmpeg arguments are
// expected there; a run without it expects yt-dlp to find ffmpeg on PATH.
@(test)
youtube_argv_is_exact :: proc(t: ^testing.T) {
	tools: process.Tools
	process.tools_init(&tools, "")
	defer process.tools_destroy(&tools)
	argv := audiolib.youtube_argv(&tools, `C:\cache\audio_cache`, "https://youtu.be/abc", ID)
	defer audiolib.argv_destroy(argv)
	expected := make([dynamic]string, context.temp_allocator)
	append(
		&expected,
		process.tool_path(&tools, .Yt_Dlp, context.temp_allocator),
		"-x",
		"--audio-format",
		"mp3",
		"--no-playlist",
		"--restrict-filenames",
		"--newline",
	)
	ffmpeg := process.tool_path(&tools, .Ffmpeg, context.temp_allocator)
	if strings.contains_any(ffmpeg, `\/`) {append(&expected, "--ffmpeg-location", os.dir(ffmpeg))}
	append(&expected, "-o", `C:\cache\audio_cache\` + ID + "_%(title).60B.%(ext)s", "https://youtu.be/abc")
	if !testing.expect_value(t, len(argv), len(expected)) {return}
	for arg, i in expected {testing.expect_value(t, argv[i], arg)}
}

@(test)
is_youtube_url_accepts_video_links_only :: proc(t: ^testing.T) {
	accepted := [?]string {
		"https://www.youtube.com/watch?v=dQw4w9WgXcQ",
		"https://youtube.com/watch?v=dQw4w9WgXcQ&t=42s",
		"http://m.youtube.com/watch?feature=share&v=dQw4w9WgXcQ",
		"  HTTPS://WWW.YOUTUBE.COM/watch?v=dQw4w9WgXcQ  ",
		"https://youtu.be/dQw4w9WgXcQ",
		"https://youtu.be/dQw4w9WgXcQ?si=abc",
		"https://music.youtube.com/watch?v=dQw4w9WgXcQ&list=RDAMVM",
		"https://www.youtube.com/shorts/dQw4w9WgXcQ",
		"https://www.youtube.com:443/watch?v=dQw4w9WgXcQ",
	}
	for url in accepted {testing.expectf(t, audiolib.is_youtube_url(url), "%q should be accepted", url)}

	rejected := [?]string {
		"",
		"youtube.com/watch?v=dQw4w9WgXcQ",
		"ftp://www.youtube.com/watch?v=dQw4w9WgXcQ",
		"https://www.youtube.com/",
		"https://www.youtube.com/watch",
		"https://www.youtube.com/watch?v=",
		"https://www.youtube.com/watch?list=PL123",
		"https://www.youtube.com/playlist?list=PL123",
		"https://youtu.be/",
		"https://vimeo.com/123456",
		"https://notyoutube.com/watch?v=dQw4w9WgXcQ",
		"https://youtube.com.evil.example/watch?v=dQw4w9WgXcQ",
		"https://evil.example/youtube.com/watch?v=dQw4w9WgXcQ",
		"https://www.youtube.com@evil.example/watch?v=dQw4w9WgXcQ",
	}
	for url in rejected {testing.expectf(t, !audiolib.is_youtube_url(url), "%q should be rejected", url)}
}

@(test)
parse_progress_reads_download_percentages :: proc(t: ^testing.T) {
	Case :: struct {
		line:     string,
		fraction: f64,
		ok:       bool,
	}
	cases := [?]Case {
		{"[download]  42.5% of    3.20MiB at    1.00MiB/s ETA 00:02", 0.425, true},
		{"[download]   0.0% of ~  3.20MiB at  Unknown B/s ETA Unknown", 0, true},
		{"[download] 100% of    3.20MiB in 00:00:01 at 2.80MiB/s", 1, true},
		{"[download] 100.0% of 3.20MiB", 1, true},
		{"[download] Destination: C:\\cache\\x_title.webm", 0, false},
		{"[download]  Unknown% of 3.20MiB", 0, false},
		{"[ExtractAudio] Destination: C:\\cache\\x_title.mp3", 0, false},
		{"42.5%", 0, false},
		{"", 0, false},
	}
	for c in cases {
		fraction, ok := audiolib.parse_progress(c.line)
		testing.expectf(t, ok == c.ok, "%q: ok %v, expected %v", c.line, ok, c.ok)
		testing.expectf(t, abs(fraction - c.fraction) < 1e-9, "%q: %v, expected %v", c.line, fraction, c.fraction)
	}
}

@(test)
display_name_strips_the_uuid_prefix :: proc(t: ^testing.T) {
	testing.expect_value(t, audiolib.display_name(ID + "_song.mp3"), "song.mp3")
	testing.expect_value(t, audiolib.display_name(ID + "_"), ID + "_")
	testing.expect_value(t, audiolib.display_name(ID + "-song.mp3"), ID + "-song.mp3")
	testing.expect_value(t, audiolib.display_name("song.mp3"), "song.mp3")
}

@(test)
import_file_copies_and_lists_newest_first :: proc(t: ^testing.T) {
	cache := make_dir(t)
	defer remove_dir(cache)
	sources := make_dir(t)
	defer remove_dir(sources)

	first_source := path_in(sources, "first song.mp3")
	unicode_source := path_in(sources, "Résumé — 曲.flac")
	write_file(t, first_source, "first audio")
	write_file(t, unicode_source, "unicode audio")

	first, first_message, first_ok := audiolib.import_file(cache, first_source)
	defer audiolib.item_destroy(first)
	testing.expect(t, first_ok, first_message)
	unicode, unicode_message, unicode_ok := audiolib.import_file(cache, unicode_source)
	defer audiolib.item_destroy(unicode)
	testing.expect(t, unicode_ok, unicode_message)

	testing.expect_value(t, first.filename, "first song.mp3")
	testing.expect_value(t, unicode.filename, "Résumé — 曲.flac")
	testing.expect_value(t, len(first.serve_name), audiolib.ID_LENGTH + 1 + len("first song.mp3"))
	testing.expect_value(t, first.serve_name[audiolib.ID_LENGTH], '_')
	testing.expect(t, first.serve_name != unicode.serve_name, "each import gets a fresh uuid")
	testing.expect_value(t, first.path, path_in(cache, first.serve_name))
	testing.expect_value(t, first.size, i64(len("first audio")))

	// The copy is a copy: the source stays and the library file has the same bytes.
	testing.expect(t, os.exists(first_source), "the source file stays")
	data, err := os.read_entire_file(unicode.path, context.allocator)
	defer delete(data)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, string(data), "unicode audio")

	// A file dropped into the cache without a prefix is listed under its whole name.
	write_file(t, path_in(cache, "dropped.wav"), "dropped")
	testing.expect_value(t, os.make_directory(path_in(cache, "subdir")), nil)

	set_modified(t, first.path, 1_700_000_300)
	set_modified(t, unicode.path, 1_700_000_100)
	set_modified(t, path_in(cache, "dropped.wav"), 1_700_000_200)

	items := audiolib.list(cache)
	defer audiolib.items_destroy(&items)
	if !testing.expect_value(t, len(items), 3) {return}
	testing.expect_value(t, items[0].serve_name, first.serve_name)
	testing.expect_value(t, items[0].filename, "first song.mp3")
	testing.expect_value(t, items[0].added_ms, 1_700_000_300_000)
	testing.expect_value(t, items[1].serve_name, "dropped.wav")
	testing.expect_value(t, items[1].filename, "dropped.wav")
	testing.expect_value(t, items[2].serve_name, unicode.serve_name)
	testing.expect_value(t, items[2].filename, "Résumé — 曲.flac")
	testing.expect_value(t, items[2].path, unicode.path)
	testing.expect_value(t, items[2].size, i64(len("unicode audio")))
}

@(test)
import_file_reports_a_missing_source :: proc(t: ^testing.T) {
	cache := make_dir(t)
	defer remove_dir(cache)

	item, message, ok := audiolib.import_file(cache, path_in(cache, "missing.mp3"))
	defer audiolib.item_destroy(item)
	defer delete(message)
	testing.expect(t, !ok, "a missing source fails")
	testing.expectf(t, strings.has_prefix(message, "Failed to stage audio file: "), "message %q", message)
	testing.expect_value(t, len(names_in(t, cache)), 0)
}

@(test)
list_creates_a_missing_directory :: proc(t: ^testing.T) {
	root := make_dir(t)
	defer remove_dir(root)
	cache := path_in(root, "audio_cache")

	items := audiolib.list(cache)
	defer audiolib.items_destroy(&items)
	testing.expect_value(t, len(items), 0)
	testing.expect(t, os.is_directory(cache), "list creates the cache directory")
}

@(test)
delete_item_removes_only_files_in_the_cache :: proc(t: ^testing.T) {
	root := make_dir(t)
	defer remove_dir(root)
	cache := path_in(root, "audio_cache")
	testing.expect_value(t, os.make_directory(cache), nil)
	outside := path_in(root, "outside.mp3")
	write_file(t, outside, "keep me")
	inside := ID + "_song.mp3"
	write_file(t, path_in(cache, inside), "song")
	testing.expect_value(t, os.make_directory(path_in(cache, "folder")), nil)

	message, ok := audiolib.delete_item(cache, inside)
	testing.expect(t, ok, message)
	testing.expect(t, !os.exists(path_in(cache, inside)), "the item is removed")

	message, ok = audiolib.delete_item(cache, inside)
	testing.expect(t, ok, "deleting a missing item is fine")

	invalid := [?]string {
		"",
		".",
		"..",
		`..\outside.mp3`,
		"../outside.mp3",
		`sub\..\..\outside.mp3`,
		path_in(root, "outside.mp3"),
		"C:outside.mp3",
		"folder",
	}
	for name in invalid {
		message, ok = audiolib.delete_item(cache, name)
		testing.expectf(t, !ok, "%q must be rejected", name)
		testing.expect_value(t, message, "Invalid filename")
	}
	testing.expect(t, os.exists(outside), "nothing outside the cache is removed")
	testing.expect(t, os.is_directory(path_in(cache, "folder")), "directories are never removed")
}

@(test)
import_youtube_rejects_non_http_urls :: proc(t: ^testing.T) {
	cache := make_dir(t)
	defer remove_dir(cache)

	urls := [?]string{"", "   ", "www.youtube.com/watch?v=x", "file:///C:/x.mp3"}
	for url in urls {
		item, message, ok := audiolib.import_youtube(nil, cache, url, nil, nil, nil)
		testing.expect(t, !ok, "only http(s) URLs are accepted")
		testing.expect_value(t, message, "Please enter a valid http(s) YouTube URL")
		testing.expect_value(t, item.serve_name, "")
		delete(message)
	}
	testing.expect_value(t, len(names_in(t, cache)), 0)
}

@(test)
claim_download_keeps_the_mp3_and_removes_leftovers :: proc(t: ^testing.T) {
	cache := make_dir(t)
	defer remove_dir(cache)
	other := "11111111-2222-4333-8444-555555555555_Other_Song.mp3"
	files := [?]string {
		ID + "_My_Song.mp3",
		ID + "_My_Song.webm",
		ID + "_My_Song.temp.mp3",
		ID + "_My_Song.webm.part",
		ID + "_My_Song.webm.ytdl",
		other,
	}
	for name in files {
		write_file(t, path_in(cache, name), name)
	}

	item, ok := audiolib.claim_download(cache, ID)
	defer audiolib.item_destroy(item)
	testing.expect(t, ok, "the mp3 is found")
	testing.expect_value(t, item.serve_name, ID + "_My_Song.mp3")
	testing.expect_value(t, item.filename, "My_Song.mp3")
	testing.expect_value(t, item.path, path_in(cache, ID + "_My_Song.mp3"))

	names := names_in(t, cache)
	testing.expect_value(t, len(names), 2)
	for name in names {
		testing.expectf(t, name == item.serve_name || name == other, "%q should have been removed", name)
	}
}

@(test)
claim_download_without_a_finished_file_fails :: proc(t: ^testing.T) {
	cache := make_dir(t)
	defer remove_dir(cache)
	write_file(t, path_in(cache, ID + "_My_Song.webm.part"), "partial")

	item, ok := audiolib.claim_download(cache, ID)
	defer audiolib.item_destroy(item)
	testing.expect(t, !ok, "a partial file is not a finished download")
}

@(test)
discard_download_removes_every_file_of_the_download :: proc(t: ^testing.T) {
	cache := make_dir(t)
	defer remove_dir(cache)
	other := "11111111-2222-4333-8444-555555555555_Other_Song.mp3"
	files := [?]string{ID + "_My_Song.webm.part", ID + "_My_Song.webm.ytdl", ID + "_My_Song.mp3", other}
	for name in files {
		write_file(t, path_in(cache, name), name)
	}

	audiolib.discard_download(cache, ID)
	names := names_in(t, cache)
	if !testing.expect_value(t, len(names), 1) {return}
	testing.expect_value(t, names[0], other)
}
