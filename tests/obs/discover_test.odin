package obs_test

import "core:os"
import "core:strings"
import "core:testing"
import "clipmos:obs"

// These tests cover the pure parts of OBS discovery with made-up folders and temp dirs; nothing here reads
// the registry, the environment or a real OBS install.

@(private = "file")
candidates_free :: proc(candidates: ^[dynamic]string) {
	for c in candidates {delete(c)}
	delete(candidates^)
}

@(test)
candidates_are_ordered_and_deduplicated :: proc(t: ^testing.T) {
	install_dirs := []string{`C:\OBS\`, "c:/obs", "  ", `E:\Tools\obs-studio`}
	steam_libraries := []string{`D:\SteamLibrary`, `d:\steamlibrary\`}
	program_dirs := []string{`C:\Program Files`, `C:\PROGRAM FILES\`, `C:\Program Files (x86)`}
	candidates := obs.obs_exe_candidates(install_dirs, steam_libraries, program_dirs)
	defer candidates_free(&candidates)
	expected := []string {
		`C:\OBS\bin\64bit\obs64.exe`,
		`E:\Tools\obs-studio\bin\64bit\obs64.exe`,
		`D:\SteamLibrary\steamapps\common\OBS Studio\bin\64bit\obs64.exe`,
		`C:\Program Files\obs-studio\bin\64bit\obs64.exe`,
		`C:\Program Files (x86)\obs-studio\bin\64bit\obs64.exe`,
	}
	if !testing.expect_value(t, len(candidates), len(expected)) {return}
	for want, i in expected {
		testing.expect_value(t, candidates[i], want)
	}
}

@(test)
candidates_from_nothing_are_empty :: proc(t: ^testing.T) {
	candidates := obs.obs_exe_candidates(nil, nil, nil)
	defer candidates_free(&candidates)
	testing.expect_value(t, len(candidates), 0)
}

@(test)
first_existing_picks_the_first_real_file :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "clipmos_obs_discover_*", context.allocator)
	if !testing.expectf(t, err == nil, "could not create a temp dir: %v", err) {return}
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	// "missing" has no obs64.exe, "folder" has a directory in its place, "second" and "third" have the file.
	installs := []string{"missing", "folder", "second", "third"}
	install_dirs := make([dynamic]string, context.temp_allocator)
	for name in installs {
		append(&install_dirs, strings.concatenate({root, `\`, name}, context.temp_allocator))
	}
	folder_exe := strings.concatenate({install_dirs[1], `\bin\64bit\obs64.exe`}, context.temp_allocator)
	testing.expect(t, os.make_directory_all(folder_exe) == nil, "could not make the folder in obs64.exe's place")
	for dir in install_dirs[2:] {
		bin := strings.concatenate({dir, `\bin\64bit`}, context.temp_allocator)
		testing.expect(t, os.make_directory_all(bin) == nil, "could not make a bin folder")
		exe := strings.concatenate({bin, `\obs64.exe`}, context.temp_allocator)
		testing.expect(t, os.write_entire_file(exe, "fake") == nil, "could not write a fake obs64.exe")
	}

	candidates := obs.obs_exe_candidates(install_dirs[:], nil, nil)
	defer candidates_free(&candidates)
	found, ok := obs.first_existing(candidates[:])
	defer delete(found)
	if !testing.expect(t, ok, "no candidate was found") {return}
	testing.expect_value(t, found, candidates[2])

	none, none_ok := obs.first_existing(candidates[:2])
	testing.expect(t, !none_ok, "a missing file or a folder counted as OBS")
	testing.expect_value(t, none, "")
}

@(test)
uninstall_command_dir_finds_the_install_folder :: proc(t: ^testing.T) {
	Case :: struct {
		command, dir: string,
	}
	cases := []Case {
		{`"C:\Program Files\obs-studio\uninstall.exe"`, `C:\Program Files\obs-studio`},
		{`"C:\Program Files\obs-studio\uninstall.exe" /S`, `C:\Program Files\obs-studio`},
		{`C:\Program Files\obs-studio\uninstall.exe /S`, `C:\Program Files\obs-studio`},
		{`C:\Program Files\obs-studio\bin\64bit\obs64.exe`, `C:\Program Files\obs-studio`},
		{`C:\Program Files\obs-studio\bin\64bit\OBS64.EXE,0`, `C:\Program Files\obs-studio`},
		{`D:/Apps/OBS/Uninstall.exe`, `D:\Apps\OBS`},
		{"uninstall.exe", ""},
		{"", ""},
	}
	for c in cases {
		got := obs.uninstall_command_dir(c.command)
		testing.expectf(t, got == c.dir, "%q gave %q, not %q", c.command, got, c.dir)
	}
}
