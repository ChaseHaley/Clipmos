package main

import "core:fmt"
import "core:os"
import "core:strings"
import "clipmos:process"
import "cosmos:host"
import "cosmos:platform"

/*
Update in the Clipmos menu (WORK-683). update.ps1, installed beside clipmos.exe, installs the latest release
over the running Clipmos, which keeps running its old files; once it reports a newer build installed, Clipmos
asks to restart into it. A build that is not installed has no update.ps1 beside it and does not update.
*/
App_Update :: struct {
	// The updater while it runs; nil otherwise.
	run: ^platform.Program_Run,
	// The updater's log, owned, whose last line is the message it leaves for the user.
	log: string,
	// The question that asks to restart into an installed build.
	restart: Confirm_Id,
}

// The release this build is, such as 0.2.0, which build.ps1 passes for a clean checkout of a release tag;
// empty for any other build.
CLIPMOS_VERSION :: #config(CLIPMOS_VERSION, "")

// update.ps1's exit codes; any other is a failure.
@(private = "file")
UPDATE_INSTALLED :: 0
@(private = "file")
UPDATE_CURRENT :: 3
@(private = "file")
UPDATE_SCRIPT :: "update.ps1"
@(private = "file")
UPDATE_LOG :: "update.log"

// Starts the updater beside the executable, unless one runs already; its result comes to update_poll.
update_start :: proc(a: ^App) {
	u := &a.update
	if u.run != nil {
		notify(a, .Info, "Clipmos is already updating")
		return
	}
	exe, exe_err := os.get_executable_path(context.temp_allocator)
	if exe_err != nil {
		notify(a, .Error, "Could not find Clipmos's folder to update it")
		return
	}
	directory := os.dir(exe)
	script, _ := os.join_path({directory, UPDATE_SCRIPT}, context.temp_allocator)
	if !os.exists(script) {
		notify(a, .Info, "Only an installed Clipmos updates itself")
		return
	}
	system_root, found := os.lookup_env("SystemRoot", context.temp_allocator)
	logs, _ := os.join_path({a.paths.data_dir, "logs"}, context.temp_allocator)
	if !found || os.make_directory_all(logs) != nil {
		notify(a, .Error, "Could not start the update")
		return
	}
	log_path, _ := os.join_path({logs, UPDATE_LOG}, context.allocator)
	// Windows PowerShell by path, so no other powershell.exe is found first. Its default policy refuses every
	// script file, so this one run bypasses it; the user's policy is unchanged.
	powershell, _ := os.join_path(
		{system_root, "System32", "WindowsPowerShell", "v1.0", "powershell.exe"},
		context.temp_allocator,
	)
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, powershell, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script)
	append(&argv, "-Log", log_path)
	if CLIPMOS_VERSION != "" {append(&argv, "-RunningVersion", CLIPMOS_VERSION)}
	line := strings.builder_make(context.temp_allocator)
	for arg, i in argv {
		if i > 0 {strings.write_byte(&line, ' ')}
		strings.write_string(&line, process.quote_arg(arg, context.temp_allocator))
	}
	// Not a child of Clipmos's: quitting Clipmos mid-update leaves the installer to finish or roll back.
	run := platform.program_run_start(&a.desktop, strings.to_string(line), directory)
	if run == nil {
		delete(log_path)
		notify(a, .Error, "Could not start the update")
		return
	}
	u^ = {run = run, log = log_path}
	notify(a, .Info, "Updating Clipmos…")
}

// Whether the updater runs, so the menu can say so.
update_running :: proc(a: ^App) -> bool {
	return a.update.run != nil
}

/*
Acts on the updater's result once it exits; a finished updater wakes the loop itself. A newer build installed
asks to restart into it, unless another question is open, which is kept and the toast says it instead. Then
restarts when that question is answered yes.
*/
update_poll :: proc(a: ^App) {
	u := &a.update
	if _, accepted := confirm_answer(a, &u.restart); accepted {host.restart(&a.run)}
	if u.run == nil {return}
	code, finished := platform.program_run_finished(u.run)
	if !finished {return}
	message := update_message(u.log)
	update_destroy(a)
	a.dirty = true
	switch code {
	case UPDATE_INSTALLED:
		if confirm_asking(a) {
			notify(a, .Success, fmt.tprintf("%s Restart Clipmos to use it.", message))
			return
		}
		question := fmt.tprintf("%s Restart Clipmos now to use it?", message)
		u.restart = confirm_open(a, question, "Restart", destructive = false)
	case UPDATE_CURRENT:
		notify(a, .Info, message)
	case:
		notify(a, .Error, fmt.tprintf("Could not update Clipmos: %s", message))
	}
}

// Stops waiting on a running updater, which finishes on its own, and frees the log path.
update_destroy :: proc(a: ^App) {
	u := &a.update
	if u.run != nil {platform.program_run_destroy(u.run)}
	delete(u.log)
	u^ = {}
}

// The last line the updater wrote to its log; temporary.
@(private = "file")
update_message :: proc(log_path: string) -> string {
	data, err := os.read_entire_file(log_path, context.temp_allocator)
	if err == nil {
		lines := strings.split_lines(strings.trim_space(string(data)), context.temp_allocator)
		if len(lines) > 0 && lines[len(lines) - 1] != "" {return strings.trim_space(lines[len(lines) - 1])}
	}
	return fmt.tprintf("the updater left no message in %s", log_path)
}
