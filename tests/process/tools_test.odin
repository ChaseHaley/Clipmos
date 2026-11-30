#+build windows
package process_test

import "core:os"
import "core:testing"
import "clipmos:process"

// A scratch directory under the system temp folder holding directories `first` and `second`, removed
// with its contents when the test ends.
@(private = "file")
tool_dirs :: proc(t: ^testing.T) -> (root, first, second: string) {
	dir, err := os.make_directory_temp("", "clipmos_process_tools_*", context.allocator)
	testing.expect(t, err == nil, "could not create the temp dir")
	testing.cleanup(t, proc(user: rawptr) {
		path := (^string)(user)
		_ = os.remove_all(path^)
		delete(path^)
		free(path)
	}, new_clone(dir))
	first, _ = os.join_path({dir, "first"}, context.temp_allocator)
	second, _ = os.join_path({dir, "second"}, context.temp_allocator)
	testing.expect_value(t, os.make_directory(first), nil)
	testing.expect_value(t, os.make_directory(second), nil)
	return dir, first, second
}

// Places an empty `<dir>\<name>.exe` and returns its path.
@(private = "file")
place_tool :: proc(t: ^testing.T, dir, name: string) -> string {
	path, _ := os.join_path({dir, name}, context.temp_allocator)
	testing.expect_value(t, os.write_entire_file(path, ""), nil)
	return path
}

@(test)
resolve_tool_in_prefers_the_first_dir :: proc(t: ^testing.T) {
	_, first, second := tool_dirs(t)
	want := place_tool(t, first, "ffmpeg.exe")
	place_tool(t, second, "ffmpeg.exe")
	testing.expect_value(t, process.resolve_tool_in("ffmpeg", {first, second}, context.temp_allocator), want)
}

@(test)
resolve_tool_in_falls_through_to_the_second_dir :: proc(t: ^testing.T) {
	_, first, second := tool_dirs(t)
	place_tool(t, first, "ffmpeg.exe")
	want := place_tool(t, second, "ffprobe.exe")
	testing.expect_value(t, process.resolve_tool_in("ffprobe", {first, second}, context.temp_allocator), want)
}

@(test)
resolve_tool_in_keeps_the_bare_name_when_no_dir_has_it :: proc(t: ^testing.T) {
	_, first, second := tool_dirs(t)
	place_tool(t, first, "ffmpeg.exe")
	testing.expect_value(t, process.resolve_tool_in("yt-dlp", {first, second}, context.temp_allocator), "yt-dlp")
	testing.expect_value(t, process.resolve_tool_in("yt-dlp", {}, context.temp_allocator), "yt-dlp")
}

@(test)
resolve_tool_in_skips_missing_dirs :: proc(t: ^testing.T) {
	root, _, second := tool_dirs(t)
	missing, _ := os.join_path({root, "missing"}, context.temp_allocator)
	want := place_tool(t, second, "yt-dlp.exe")
	testing.expect_value(t, process.resolve_tool_in("yt-dlp", {missing, second}, context.temp_allocator), want)
}

@(test)
resolve_tool_in_ignores_a_directory_named_like_the_tool :: proc(t: ^testing.T) {
	_, first, second := tool_dirs(t)
	decoy, _ := os.join_path({first, "ffmpeg.exe"}, context.temp_allocator)
	testing.expect_value(t, os.make_directory(decoy), nil)
	want := place_tool(t, second, "ffmpeg.exe")
	testing.expect_value(t, process.resolve_tool_in("ffmpeg", {first, second}, context.temp_allocator), want)
}

@(test)
tool_in_bin_tracks_the_managed_copy :: proc(t: ^testing.T) {
	_, _, bin := tool_dirs(t)
	tools: process.Tools
	process.tools_init(&tools, bin)
	defer process.tools_destroy(&tools)
	want, _ := os.join_path({bin, "yt-dlp.exe"}, context.temp_allocator)
	target, managed := process.tool_in_bin(&tools, .Yt_Dlp, context.temp_allocator)
	testing.expect_value(t, target, want)
	testing.expect(t, !managed, "a missing tool is not the managed copy")

	place_tool(t, bin, "yt-dlp.exe")
	process.tools_refresh(&tools)
	target, managed = process.tool_in_bin(&tools, .Yt_Dlp, context.temp_allocator)
	resolved := process.tool_path(&tools, .Yt_Dlp, context.temp_allocator)
	testing.expect_value(t, target, want)
	testing.expect_value(t, managed, resolved == want)
	testing.expect_value(t, os.remove(want), nil)
	process.tools_refresh(&tools)
	_, managed = process.tool_in_bin(&tools, .Yt_Dlp, context.temp_allocator)
	testing.expect(t, !managed, "a removed tool is no longer managed")
}
