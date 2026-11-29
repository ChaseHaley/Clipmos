#+build windows
package startup_test

import "core:fmt"
import "core:math/rand"
import win "core:sys/windows"
import "core:testing"
import "clipmos:startup"
import "clipmos:winreg"

// The registry tests work in a throwaway key, HKCU\Software\ClipmosTest\<random>, which they delete after;
// they never open startup.RUN_KEY.

@(private = "file")
TEST_PARENT :: `Software\ClipmosTest`
@(private = "file")
EXE :: `C:\Users\Test User\AppData\Local\Programs\Clipmos\clipmos.exe`

foreign import advapi32 "system:Advapi32.lib"

@(private = "file", default_calling_convention = "system")
foreign advapi32 {
	RegDeleteTreeW :: proc(hKey: win.HKEY, lpSubKey: win.LPCWSTR) -> win.LSTATUS ---
	RegDeleteKeyW :: proc(hKey: win.HKEY, lpSubKey: win.LPCWSTR) -> win.LSTATUS ---
}

// A fresh key path under TEST_PARENT, in the temp allocator; nothing is created yet. The runner gives every
// test the same random seed, so the calling test's name keeps tests running side by side apart.
@(private = "file")
test_key :: proc(loc := #caller_location) -> string {
	return fmt.tprintf(`%s\%s-%x`, TEST_PARENT, loc.procedure, rand.uint64())
}

// Deletes the test key with everything in it, then TEST_PARENT unless another test still holds a key there
// (Windows refuses to delete a key with subkeys).
@(private = "file")
test_key_delete :: proc(t: ^testing.T, key: string) {
	hkcu := win.HKEY_CURRENT_USER
	status := RegDeleteTreeW(hkcu, win.utf8_to_wstring(key, context.temp_allocator))
	gone := status == 0 || status == win.LSTATUS(win.ERROR_FILE_NOT_FOUND)
	testing.expectf(t, gone, "deleting the test key failed: %d", status)
	_ = RegDeleteKeyW(hkcu, win.utf8_to_wstring(TEST_PARENT, context.temp_allocator))
	_, still := winreg.subkey_names(hkcu, key, context.temp_allocator)
	testing.expect(t, !still, "the test key is still there")
}

@(test)
command_line_quotes_the_path_and_starts_minimized :: proc(t: ^testing.T) {
	command := startup.command_line(EXE, context.temp_allocator)
	testing.expect_value(t, command, `"` + EXE + `" --minimized`)
	testing.expect_value(t, startup.command_program(command), EXE)
	testing.expect_value(t, startup.command_program(`  "C:\a b\c.exe"  `), `C:\a b\c.exe`)
	unquoted := `C:\tools\clipmos.exe --minimized`
	testing.expect_value(t, startup.command_program(unquoted), `C:\tools\clipmos.exe`)
	testing.expect_value(t, startup.command_program(`"C:\unterminated`), `C:\unterminated`)
	testing.expect_value(t, startup.command_program(""), "")
}

@(test)
enable_writes_the_run_value_and_disable_deletes_it :: proc(t: ^testing.T) {
	key := test_key()
	defer test_key_delete(t, key)

	testing.expect(t, !startup.is_enabled(key, EXE), "a missing key reads as enabled")
	testing.expect(t, startup.disable(key), "disabling a missing value failed")

	if !testing.expect(t, startup.enable(key, EXE), "enabling failed") {return}
	value, found := winreg.read_string(win.HKEY_CURRENT_USER, key, startup.VALUE_NAME, context.temp_allocator)
	testing.expect(t, found, "the Run value was not written")
	testing.expect_value(t, value, `"` + EXE + `" --minimized`)
	testing.expect(t, startup.is_enabled(key, EXE), "the written value does not read as enabled")
	// Windows paths ignore case.
	upper := `C:\USERS\TEST USER\APPDATA\LOCAL\PROGRAMS\CLIPMOS\CLIPMOS.EXE`
	testing.expect(t, startup.is_enabled(key, upper), "the path comparison is case-sensitive")

	testing.expect(t, startup.disable(key), "disabling failed")
	_, found = winreg.read_string(win.HKEY_CURRENT_USER, key, startup.VALUE_NAME, context.temp_allocator)
	testing.expect(t, !found, "the Run value is still there")
	testing.expect(t, !startup.is_enabled(key, EXE), "a deleted value reads as enabled")
	testing.expect(t, startup.disable(key), "disabling twice failed")
}

@(test)
a_value_for_another_exe_is_not_enabled_for_this_one :: proc(t: ^testing.T) {
	key := test_key()
	defer test_key_delete(t, key)

	stale := `"D:\old\Clipmos\clipmos.exe" --minimized`
	if !testing.expect(t, winreg.write_string(win.HKEY_CURRENT_USER, key, startup.VALUE_NAME, stale)) {return}
	testing.expect(t, !startup.is_enabled(key, EXE), "a value for another exe reads as enabled")
	old := `D:\old\Clipmos\clipmos.exe`
	testing.expect(t, startup.is_enabled(key, old), "the stale exe does not match itself")

	// Enabling replaces it with this exe.
	if !testing.expect(t, startup.enable(key, EXE), "enabling failed") {return}
	testing.expect(t, startup.is_enabled(key, EXE), "enabling did not take over the value")
	testing.expect(t, !startup.is_enabled(key, old), "the old exe still matches")
}

@(test)
parse_args_reads_minimized_and_the_folders :: proc(t: ^testing.T) {
	args, ok := startup.parse_args({})
	testing.expect(t, ok)
	testing.expect_value(t, args, startup.Args{})

	args, ok = startup.parse_args({"--minimized"})
	testing.expect(t, ok)
	testing.expect_value(t, args, startup.Args{minimized = true})

	args, ok = startup.parse_args({`--data-dir=C:\d`, "--minimized", `--videos-dir=C:\v`, "--unknown"})
	testing.expect(t, ok)
	testing.expect_value(t, args, startup.Args{data_dir = `C:\d`, videos_dir = `C:\v`, minimized = true})

	// The folders go together; a flag that only starts like --minimized is not it.
	args, ok = startup.parse_args({`--data-dir=C:\d`, "--minimized"})
	testing.expect(t, !ok)
	args, ok = startup.parse_args({`--videos-dir=C:\v`})
	testing.expect(t, !ok)
	args, ok = startup.parse_args({"--minimized=false", "-minimized"})
	testing.expect(t, ok)
	testing.expect_value(t, args.minimized, false)
}

@(test)
restart_argv_keeps_the_folders_and_drops_minimized :: proc(t: ^testing.T) {
	plain := startup.restart_argv(EXE, startup.Args{minimized = true}, context.temp_allocator)
	testing.expect_value(t, len(plain), 1)
	testing.expect_value(t, plain[0], EXE)

	started := startup.Args{data_dir = `C:\dev data`, videos_dir = `C:\dev videos`, minimized = true}
	argv := startup.restart_argv(EXE, started, context.temp_allocator)
	if !testing.expect_value(t, len(argv), 3) {return}
	testing.expect_value(t, argv[0], EXE)
	again, ok := startup.parse_args(argv[1:])
	testing.expect(t, ok)
	testing.expect_value(t, again, startup.Args{data_dir = started.data_dir, videos_dir = started.videos_dir})
}
