#+build windows
package process_test

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import w "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"
import "clipmos:process"

// Every child here is cmd.exe or a program it starts, all without a console window.
@(private = "file")
destroy :: proc(result: process.Run_Result) {
	delete(result.stdout)
	delete(result.stderr)
}

// Splits a command line the way every C-runtime program does, skipping the program name.
@(private = "file")
split_command_line :: proc(t: ^testing.T, line: string) -> []string {
	wide := w.utf8_to_wstring(line, context.temp_allocator)
	count: i32
	args := w.CommandLineToArgvW(wide, &count)
	if !testing.expect(t, args != nil, "CommandLineToArgvW failed") {return nil}
	defer w.LocalFree(rawptr(args))
	result := make([]string, count - 1, context.temp_allocator)
	for i in 1 ..< int(count) {
		decoded, err := w.wstring_to_utf8(args[i], -1, context.temp_allocator)
		testing.expect(t, err == nil, "an argument did not decode")
		result[i - 1] = decoded
	}
	return result
}

@(test)
quoting_round_trips_through_command_line_to_argv :: proc(t: ^testing.T) {
	vectors := []string {
		"",
		"plain",
		"two words",
		"tab\there",
		"new\nline",
		`say "hi"`,
		`"`,
		`""`,
		`a\"b`,
		`a\\"b`,
		`back\slash`,
		`two\\backslashes`,
		`trailing\`,
		`trailing\\`,
		`C:\Program Files\obs-studio\bin\64bit\`,
		`\\server\share\clip one.mp4`,
		"ünïcode 日本 🎮",
		"ünïcode",
		`-progress pipe:1`,
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "prog")
	for vector in vectors {
		quoted := process.quote_arg(vector, context.temp_allocator)
		strings.write_byte(&b, ' ')
		strings.write_string(&b, quoted)
	}
	split := split_command_line(t, strings.to_string(b))
	if !testing.expect_value(t, len(split), len(vectors)) {return}
	for vector, i in vectors {
		testing.expectf(t, split[i] == vector, "argument %d: got %q, expected %q", i, split[i], vector)
	}
}

@(test)
quoting_leaves_plain_arguments_alone :: proc(t: ^testing.T) {
	testing.expect_value(t, process.quote_arg("-hide_banner", context.temp_allocator), "-hide_banner")
	testing.expect_value(t, process.quote_arg(`C:\clips\a.mp4`, context.temp_allocator), `C:\clips\a.mp4`)
	testing.expect_value(t, process.quote_arg("", context.temp_allocator), `""`)
	testing.expect_value(t, process.quote_arg(`a b\`, context.temp_allocator), `"a b\\"`)
	testing.expect_value(t, process.quote_arg(`a\"b`, context.temp_allocator), `"a\\\"b"`)
}

@(test)
run_passes_a_unicode_argument_through :: proc(t: ^testing.T) {
	ARGUMENT :: "ünïcode-日本-🎮"
	// cmd /u writes its echo as UTF-16, so the output does not depend on the console code page.
	result, err := process.run({"cmd.exe", "/u", "/c", "echo", ARGUMENT}, {}, context.allocator)
	defer destroy(result)
	if !testing.expect_value(t, err, process.Error.None) {return}
	testing.expect_value(t, result.exit_code, 0)
	if !testing.expect(t, len(result.stdout) % 2 == 0, "UTF-16 output has an odd length") {return}
	units := slice.reinterpret([]u16, transmute([]u8)result.stdout)
	text, decode_err := w.utf16_to_utf8(units, context.temp_allocator)
	testing.expect(t, decode_err == nil, "the output did not decode")
	testing.expect_value(t, text, ARGUMENT + "\r\n")
}

@(test)
run_captures_stdout_stderr_and_the_exit_code :: proc(t: ^testing.T) {
	result, err := process.run(
		{"cmd.exe", "/c", "echo out& echo err 1>&2& exit /b 3"},
		{},
		context.allocator,
	)
	defer destroy(result)
	if !testing.expect_value(t, err, process.Error.None) {return}
	testing.expect_value(t, result.exit_code, 3)
	testing.expect_value(t, result.stdout, "out\r\n")
	testing.expect_value(t, strings.trim_space(result.stderr), "err")
	testing.expect(t, !result.timed_out && !result.cancelled)
}

@(test)
run_reads_large_output_on_both_pipes :: proc(t: ^testing.T) {
	LINES :: 17000
	LINE :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	// Over 1 MiB on each pipe: a reader that drained only one would leave the child blocked on the other.
	command := "for /L %i in (1,1,17000) do @(echo " + LINE + "& echo " + LINE + " 1>&2)"
	result, err := process.run({"cmd.exe", "/c", command}, {}, context.allocator)
	defer destroy(result)
	if !testing.expect_value(t, err, process.Error.None) {return}
	testing.expect_value(t, result.exit_code, 0)
	testing.expect_value(t, len(result.stdout), LINES * (len(LINE) + 2))
	testing.expect_value(t, strings.count(result.stdout, LINE + "\r\n"), LINES)
	testing.expect_value(t, strings.count(result.stderr, "\r\n"), LINES)
}

@(test)
run_kills_the_tree_at_the_timeout :: proc(t: ^testing.T) {
	start := time.tick_now()
	result, err := process.run(
		{"cmd.exe", "/c", "ping -n 30 127.0.0.1 >nul"},
		{timeout = time.Second},
		context.allocator,
	)
	defer destroy(result)
	elapsed := time.tick_since(start)
	if !testing.expect_value(t, err, process.Error.None) {return}
	testing.expect(t, result.timed_out, "the run did not time out")
	testing.expect(t, !result.cancelled)
	testing.expect_value(t, result.exit_code, process.KILLED_EXIT_CODE)
	testing.expectf(t, elapsed < 2 * time.Second, "the run took %v after a 1 s timeout", elapsed)
}

@(test)
run_kills_the_tree_when_cancelled :: proc(t: ^testing.T) {
	cancel := false
	canceller := thread.create_and_start_with_poly_data(&cancel, proc(flag: ^bool) {
		time.sleep(300 * time.Millisecond)
		sync.atomic_store(flag, true)
	})
	start := time.tick_now()
	result, err := process.run(
		{"cmd.exe", "/c", "ping -n 30 127.0.0.1 >nul"},
		{cancel = &cancel},
		context.allocator,
	)
	defer destroy(result)
	elapsed := time.tick_since(start)
	thread.join(canceller)
	thread.destroy(canceller)
	if !testing.expect_value(t, err, process.Error.None) {return}
	testing.expect(t, result.cancelled, "the run was not cancelled")
	testing.expect(t, !result.timed_out)
	testing.expectf(t, elapsed < 2 * time.Second, "the run took %v to cancel", elapsed)
}

@(private = "file")
collect_line :: proc(line: string, user: rawptr) {
	lines := (^[dynamic]string)(user)
	append(lines, strings.clone(line))
}

@(test)
run_hands_stdout_lines_over_in_order :: proc(t: ^testing.T) {
	lines: [dynamic]string
	defer {
		for line in lines {delete(line)}
		delete(lines)
	}
	// The last line has no line ending; it arrives once the output ends.
	result, err := process.run(
		{"cmd.exe", "/c", "(for /L %i in (1,1,200) do @echo line %i)& <nul set /p=tail"},
		{on_line = collect_line, user = &lines},
		context.allocator,
	)
	defer destroy(result)
	if !testing.expect_value(t, err, process.Error.None) {return}
	if !testing.expect_value(t, len(lines), 201) {return}
	for i in 0 ..< 200 {
		expected := fmt.tprintf("line %d", i + 1)
		testing.expectf(t, lines[i] == expected, "line %d: got %q, expected %q", i, lines[i], expected)
	}
	testing.expect_value(t, lines[200], "tail")
}

@(test)
run_starts_in_the_working_directory :: proc(t: ^testing.T) {
	cmd, found := process.find_on_path("cmd", context.allocator)
	defer delete(cmd)
	if !testing.expect(t, found, "cmd is not on PATH") {return}
	dir := filepath.dir(cmd)
	result, err := process.run({"cmd.exe", "/c", "cd"}, {working_dir = dir}, context.allocator)
	defer destroy(result)
	if !testing.expect_value(t, err, process.Error.None) {return}
	working := strings.trim_space(result.stdout)
	testing.expectf(t, strings.equal_fold(working, dir), "cd printed %q, expected %q", working, dir)
}

@(test)
run_reports_a_missing_program :: proc(t: ^testing.T) {
	result, err := process.run({"clipmos-no-such-program"}, {}, context.allocator)
	defer destroy(result)
	testing.expect_value(t, err, process.Error.Not_Found)
}

@(test)
find_on_path_resolves_names_and_paths :: proc(t: ^testing.T) {
	cmd, found := process.find_on_path("cmd", context.allocator)
	defer delete(cmd)
	if !testing.expect(t, found, "cmd is not on PATH") {return}
	lower := strings.to_lower(cmd, context.temp_allocator)
	testing.expectf(t, strings.has_suffix(lower, `\cmd.exe`), "cmd resolved to %q", cmd)
	testing.expectf(t, filepath.is_abs(cmd), "cmd resolved to the relative %q", cmd)

	again, found_again := process.find_on_path(cmd, context.allocator)
	defer delete(again)
	testing.expect(t, found_again, "an absolute path did not resolve")
	testing.expect_value(t, again, cmd)

	missing, found_missing := process.find_on_path("clipmos-no-such-program", context.allocator)
	defer delete(missing)
	testing.expect(t, !found_missing)
}

@(test)
running_names_include_this_test :: proc(t: ^testing.T) {
	executable, path_err := os.get_executable_path(context.allocator)
	defer delete(executable)
	if !testing.expect(t, path_err == nil, "the test's own path is unknown") {return}
	own := strings.to_lower(filepath.base(executable), context.temp_allocator)

	names, err := process.running_names(context.allocator)
	defer {
		for name in names {delete(name)}
		delete(names)
	}
	if !testing.expect_value(t, err, process.Error.None) {return}
	testing.expectf(t, slice.contains(names, own), "%q is not among %d running names", own, len(names))

	upper := strings.to_upper(own, context.temp_allocator)
	found, ok := process.any_running({"clipmos-no-such-program.exe", upper})
	testing.expect(t, ok, "any_running missed this test")
	testing.expect_value(t, found, upper)
	_, ok_missing := process.any_running({"clipmos-no-such-program.exe"})
	testing.expect(t, !ok_missing)
}
