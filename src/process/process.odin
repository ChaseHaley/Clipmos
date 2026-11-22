#+build windows
// Child processes and the process list for Clipmos: ffprobe, ffmpeg and yt-dlp runs whose output the
// app reads, OBS launched to outlive the app, and the game processes auto-recording watches for.
// Windows only. Imported as `import "clipmos:process"`.
package process

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import w "core:sys/windows"
import "core:time"

Error :: enum {
	None,
	// The program is not on PATH, or the path given names no file.
	Not_Found,
	// Windows would not start the program, or the job that contains it.
	Start_Failed,
	// Reading the child's output, or the process list, failed.
	Io,
}

// How a detached program's first window shows.
Show :: enum {
	Normal,
	// Minimised without taking focus from the window the user is in.
	Minimized,
	Hidden,
}

// Called with each stdout line as it arrives, without its line ending. A line ends at "\n", "\r" or
// "\r\n", so progress written with a bare "\r" arrives line by line too. The string is only valid
// during the call.
Line_Proc :: #type proc(line: string, user: rawptr)

Run_Options :: struct {
	// The child's working directory; the app's own when empty.
	working_dir: string,
	// How long the child may run before it and every process it started are killed; none when zero.
	timeout:     time.Duration,
	// Set to true, from any thread, to kill the child and every process it started.
	cancel:      ^bool,
	on_line:     Line_Proc,
	user:        rawptr,
}

Run_Result :: struct {
	exit_code: int,
	// Everything the child wrote, as raw bytes; both are allocated with run's allocator.
	stdout:    string,
	stderr:    string,
	timed_out: bool,
	cancelled: bool,
}

// The exit code a killed process tree gets.
KILLED_EXIT_CODE :: 1

// PATHEXT when the environment has none.
@(private)
DEFAULT_PATHEXT :: ".COM;.EXE;.BAT;.CMD"

// The longest candidate path find_on_path tries, in UTF-8 bytes and in UTF-16 units.
@(private)
PATH_BYTES :: 4096

// How long run waits for the child before it checks the pipes, the timeout and the cancel flag again.
@(private)
POLL_MS :: 10

@(private)
PIPE_BYTES :: 64 * 1024

/*
Runs argv to completion with no console window and returns its exit code and output. argv[0] is
found as find_on_path finds it; the child inherits the app's environment and reads an empty stdin.
stdout and stderr are read together on the calling thread, which also calls options.on_line, so a
child that fills one pipe never stalls on it.

The child runs in a job object: a timeout or cancel kills it and everything it started, and so does
the child's own exit, since anything left behind would hold the pipes open. A killed run returns
the output read so far with timed_out or cancelled set. The result's strings are allocated with
`allocator`, as is the scratch run frees before it returns.
*/
@(require_results)
run :: proc(
	argv: []string,
	options: Run_Options,
	allocator: runtime.Allocator,
) -> (
	result: Run_Result,
	err: Error,
) {
	if len(argv) == 0 {return {}, .Start_Failed}
	program, found := find_on_path(argv[0], allocator)
	if !found {return {}, .Not_Found}
	defer delete(program, allocator)

	child: Child
	defer child_close(&child)
	child_start(&child, program, argv, options.working_dir, allocator) or_return

	out := Stream {
		read = child.stdout,
		data = make([dynamic]u8, allocator),
	}
	errors := Stream {
		read = child.stderr,
		data = make([dynamic]u8, allocator),
	}
	start := time.tick_now()
	exited, stopped := false, false
	for !exited || !out.eof || !errors.eof {
		out_moved, out_ok := pump(&out)
		errors_moved, errors_ok := pump(&errors)
		if !out_ok || !errors_ok {
			err = .Io
			break
		}
		if options.on_line != nil {emit_lines(&out, options.on_line, options.user)}
		if !stopped {
			if options.cancel != nil && sync.atomic_load(options.cancel) {
				result.cancelled, stopped = true, true
			} else if options.timeout > 0 && time.tick_since(start) >= options.timeout {
				result.timed_out, stopped = true, true
			}
			if stopped {TerminateJobObject(child.job, KILLED_EXIT_CODE)}
		}
		if out_moved || errors_moved {continue}
		if exited {
			// The tree is gone, so the pipes close once drained. After a stop, a pipe some process
			// outside the tree still holds is not waited for.
			if stopped {break}
			w.Sleep(1)
		} else if w.WaitForSingleObject(child.process, POLL_MS) == w.WAIT_OBJECT_0 {
			exited = true
			// Whatever the program left running would otherwise hold the pipes open.
			TerminateJobObject(child.job, KILLED_EXIT_CODE)
		}
	}
	code: w.DWORD
	if err == .None && !bool(w.GetExitCodeProcess(child.process, &code)) {err = .Io}
	if err != .None {
		delete(out.data)
		delete(errors.data)
		return {}, err
	}
	result.exit_code = int(code)
	result.stdout = string(out.data[:])
	result.stderr = string(errors.data[:])
	return result, .None
}

/*
Starts argv and returns without waiting for it, for programs that outlive the app such as OBS, whose
obs64.exe needs its own bin directory as working_dir. argv[0] is found as find_on_path finds it.
The program leaves the app's job when the job allows it, so closing the app does not close it. Its
scratch comes from context.allocator and is freed before it returns.
*/
@(require_results)
start_detached :: proc(argv: []string, working_dir: string, show: Show) -> Error {
	if len(argv) == 0 {return .Start_Failed}
	program, found := find_on_path(argv[0], context.allocator)
	if !found {return .Not_Found}
	defer delete(program)
	startup := w.STARTUPINFOW {
		cb      = size_of(w.STARTUPINFOW),
		dwFlags = w.STARTF_USESHOWWINDOW,
	}
	switch show {
	case .Normal:
		startup.wShowWindow = w.WORD(w.SW_SHOWNORMAL)
	case .Minimized:
		startup.wShowWindow = w.WORD(w.SW_SHOWMINNOACTIVE)
	case .Hidden:
		startup.wShowWindow = w.WORD(w.SW_HIDE)
	}
	flags: w.DWORD = w.CREATE_NO_WINDOW | w.CREATE_NEW_PROCESS_GROUP
	info, ok, code := create_process(
		program,
		argv,
		working_dir,
		flags | w.CREATE_BREAKAWAY_FROM_JOB,
		false,
		&startup,
		context.allocator,
	)
	// A job that forbids breaking away refuses the start; the program then stays in it.
	if !ok && code == w.ERROR_ACCESS_DENIED {
		info, ok, _ = create_process(program, argv, working_dir, flags, false, &startup, context.allocator)
	}
	if !ok {return .Start_Failed}
	w.CloseHandle(info.hThread)
	w.CloseHandle(info.hProcess)
	return .None
}

// The lower-cased executable names (such as "cs2.exe") of every running process, one per process.
// The slice and every name are allocated with `allocator`.
@(require_results)
running_names :: proc(allocator: runtime.Allocator) -> (names: []string, err: Error) {
	it: Process_Iterator
	if !process_iterator_init(&it) {return nil, .Io}
	defer w.CloseHandle(it.snapshot)
	list := make([dynamic]string, allocator)
	for name in process_iterator_next(&it) {
		lower, alloc_err := strings.to_lower(name, allocator)
		if alloc_err != nil {
			for entry in list {delete(entry, allocator)}
			delete(list)
			return nil, .Io
		}
		append(&list, lower)
	}
	return list[:], .None
}

// The first running process whose executable name matches one of `names`, ignoring case. `found` is
// the matching element of `names`; nothing is allocated.
@(require_results)
any_running :: proc(names: []string) -> (found: string, ok: bool) {
	it: Process_Iterator
	if !process_iterator_init(&it) {return "", false}
	defer w.CloseHandle(it.snapshot)
	for running in process_iterator_next(&it) {
		for name in names {
			if strings.equal_fold(name, running) {return name, true}
		}
	}
	return "", false
}

/*
Finds a program the way a shell would: a bare name is looked up in each PATH directory, trying the
name as written when it has an extension and then with each PATHEXT extension appended. A name with
a directory in it, absolute or relative, is only checked where it points, with the same extensions.
The current directory is not searched. The path is allocated with `allocator`.
*/
@(require_results)
find_on_path :: proc(exe: string, allocator: runtime.Allocator) -> (path: string, ok: bool) {
	if exe == "" {return "", false}
	env_extensions, _ := os.lookup_env("PATHEXT", allocator)
	defer delete(env_extensions, allocator)
	extensions := env_extensions if env_extensions != "" else DEFAULT_PATHEXT
	if strings.contains_any(exe, `\/:`) {return probe("", exe, extensions, allocator)}
	env_path, _ := os.lookup_env("PATH", allocator)
	defer delete(env_path, allocator)
	rest := env_path
	for entry in strings.split_iterator(&rest, ";") {
		dir := strings.trim(entry, ` "`)
		if dir == "" {continue}
		path, ok = probe(dir, exe, extensions, allocator)
		if ok {return}
	}
	return "", false
}

// The file `name` names in `dir` (or as written when dir is empty), as written when it has an
// extension and then with each of `extensions` appended; allocated with `allocator`.
@(private, require_results)
probe :: proc(dir, name, extensions: string, allocator: runtime.Allocator) -> (path: string, ok: bool) {
	if strings.last_index_byte(name, '.') > strings.last_index_any(name, `\/`) {
		path, ok = probe_file(dir, name, "", allocator)
		if ok {return}
	}
	rest := extensions
	for extension in strings.split_iterator(&rest, ";") {
		if extension == "" {continue}
		path, ok = probe_file(dir, name, extension, allocator)
		if ok {return}
	}
	return "", false
}

// Whether dir, name and extension joined name an existing file; its path is allocated with `allocator`.
@(private, require_results)
probe_file :: proc(dir, name, extension: string, allocator: runtime.Allocator) -> (path: string, ok: bool) {
	buffer: [PATH_BYTES]u8
	parts := [4]string{dir, "", name, extension}
	if dir != "" && !strings.has_suffix(dir, `\`) && !strings.has_suffix(dir, "/") {parts[1] = `\`}
	length := 0
	for part in parts {
		if length + len(part) > len(buffer) {return "", false}
		copy(buffer[length:], part)
		length += len(part)
	}
	candidate := string(buffer[:length])
	wide: [PATH_BYTES]u16
	wide_candidate := w.utf8_to_wstring(wide[:], candidate)
	if wide_candidate == nil {return "", false}
	attributes := w.GetFileAttributesW(wide_candidate)
	if attributes == w.INVALID_FILE_ATTRIBUTES || attributes & w.FILE_ATTRIBUTE_DIRECTORY != 0 {
		return "", false
	}
	cloned, err := strings.clone(candidate, allocator)
	if err != nil {return "", false}
	return cloned, true
}

/*
Quotes one argument so CommandLineToArgvW, and the C runtime every program here parses its command
line with, reads it back unchanged. An argument without whitespace or quotes stays as it is; any
other is wrapped in quotes, with each embedded quote escaped and the backslashes before a quote, or
before the closing quote, doubled. The result is allocated with `allocator`.
*/
@(require_results)
quote_arg :: proc(arg: string, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(0, len(arg) + 2, allocator)
	quote_into(&b, arg)
	return strings.to_string(b)
}

@(private)
quote_into :: proc(b: ^strings.Builder, arg: string) {
	if arg != "" && !strings.contains_any(arg, " \t\n\v\"") {
		strings.write_string(b, arg)
		return
	}
	strings.write_byte(b, '"')
	backslashes := 0
	for i in 0 ..< len(arg) {
		c := arg[i]
		if c == '\\' {
			backslashes += 1
			continue
		}
		// Backslashes are literal unless a quote follows them.
		count := backslashes * 2 + 1 if c == '"' else backslashes
		for _ in 0 ..< count {strings.write_byte(b, '\\')}
		strings.write_byte(b, c)
		backslashes = 0
	}
	for _ in 0 ..< backslashes * 2 {strings.write_byte(b, '\\')}
	strings.write_byte(b, '"')
}

// The command line for argv, every element quoted; allocated with `allocator`.
@(private)
command_line :: proc(argv: []string, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	for arg, i in argv {
		if i > 0 {strings.write_byte(&b, ' ')}
		quote_into(&b, arg)
	}
	return strings.to_string(b)
}

// A run's child: the job holding its process tree, the process and the read ends of its pipes.
@(private)
Child :: struct {
	job, process:   w.HANDLE,
	stdout, stderr: w.HANDLE,
}

@(private)
child_close :: proc(child: ^Child) {
	if child.stdout != nil {w.CloseHandle(child.stdout)}
	if child.stderr != nil {w.CloseHandle(child.stderr)}
	if child.process != nil {w.CloseHandle(child.process)}
	// The job kills whatever is still in it when its last handle closes.
	if child.job != nil {w.CloseHandle(child.job)}
}

/*
Starts the run's child suspended, puts it in a new job and only then lets it run, so nothing it
starts escapes the job. The child inherits exactly its pipe ends and stdin: a handle list keeps it
from inheriting the pipes of runs other threads start at the same moment, which would hold those
open past their own child's exit.
*/
@(private, require_results)
child_start :: proc(
	child: ^Child,
	program: string,
	argv: []string,
	working_dir: string,
	allocator: runtime.Allocator,
) -> Error {
	inheritable := w.SECURITY_ATTRIBUTES {
		nLength        = size_of(w.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	out_write, errors_write, input: w.HANDLE
	defer if out_write != nil {w.CloseHandle(out_write)}
	defer if errors_write != nil {w.CloseHandle(errors_write)}
	defer if input != nil {w.CloseHandle(input)}
	if !pipe(&child.stdout, &out_write, &inheritable) {return .Io}
	if !pipe(&child.stderr, &errors_write, &inheritable) {return .Io}
	input = w.CreateFileW(
		w.L("NUL"),
		w.GENERIC_READ,
		w.FILE_SHARE_READ | w.FILE_SHARE_WRITE,
		&inheritable,
		w.OPEN_EXISTING,
		0,
		nil,
	)
	if input == w.INVALID_HANDLE_VALUE {
		input = nil
		return .Io
	}

	child.job = CreateJobObjectW(nil, nil)
	if child.job == nil {return .Start_Failed}
	limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION_DATA
	limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	limits_size: w.DWORD = size_of(limits)
	if !bool(SetInformationJobObject(child.job, JOB_OBJECT_EXTENDED_LIMIT_INFORMATION, &limits, limits_size)) {
		return .Start_Failed
	}

	list_size: w.SIZE_T
	InitializeProcThreadAttributeList(nil, 1, 0, &list_size)
	list, alloc_err := mem.alloc_bytes(int(list_size), allocator = allocator)
	if alloc_err != nil {return .Start_Failed}
	defer mem.free_bytes(list, allocator)
	if !bool(InitializeProcThreadAttributeList(raw_data(list), 1, 0, &list_size)) {return .Start_Failed}
	defer DeleteProcThreadAttributeList(raw_data(list))
	handles := [3]w.HANDLE{input, out_write, errors_write}
	if !bool(UpdateProcThreadAttribute(
		raw_data(list),
		0,
		PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
		&handles,
		size_of(handles),
		nil,
		nil,
	)) {
		return .Start_Failed
	}

	startup := STARTUPINFOEXW {
		lpAttributeList = raw_data(list),
	}
	startup.StartupInfo.cb = size_of(STARTUPINFOEXW)
	startup.StartupInfo.dwFlags = w.STARTF_USESTDHANDLES
	startup.StartupInfo.hStdInput = input
	startup.StartupInfo.hStdOutput = out_write
	startup.StartupInfo.hStdError = errors_write
	flags: w.DWORD = w.CREATE_NO_WINDOW | w.CREATE_SUSPENDED | w.EXTENDED_STARTUPINFO_PRESENT
	info, ok, _ := create_process(program, argv, working_dir, flags, true, &startup.StartupInfo, allocator)
	if !ok {return .Start_Failed}
	child.process = info.hProcess
	defer w.CloseHandle(info.hThread)
	assigned := bool(AssignProcessToJobObject(child.job, info.hProcess))
	if !assigned || w.ResumeThread(info.hThread) == max(w.DWORD) {
		w.TerminateProcess(info.hProcess, KILLED_EXIT_CODE)
		return .Start_Failed
	}
	return .None
}

// Creates an anonymous pipe whose write end the child inherits and whose read end the app keeps.
@(private, require_results)
pipe :: proc(read, write: ^w.HANDLE, inheritable: ^w.SECURITY_ATTRIBUTES) -> bool {
	if !bool(w.CreatePipe(read, write, inheritable, PIPE_BYTES)) {return false}
	return bool(w.SetHandleInformation(read^, w.HANDLE_FLAG_INHERIT, 0))
}

/*
Starts program with argv's command line. On failure `code` is the Win32 error, read before the
scratch is freed. The wide strings are allocated with `allocator` and freed before it returns.
*/
@(private, require_results)
create_process :: proc(
	program: string,
	argv: []string,
	working_dir: string,
	flags: w.DWORD,
	inherit_handles: bool,
	startup: ^w.STARTUPINFOW,
	allocator: runtime.Allocator,
) -> (
	info: w.PROCESS_INFORMATION,
	ok: bool,
	code: w.DWORD,
) {
	line := command_line(argv, allocator)
	defer delete(line, allocator)
	program_wide := w.utf8_to_wstring(program, allocator)
	defer delete(program_wide, allocator)
	line_wide := w.utf8_to_wstring(line, allocator)
	defer delete(line_wide, allocator)
	dir_wide: w.wstring
	if working_dir != "" {dir_wide = w.utf8_to_wstring(working_dir, allocator)}
	defer delete(dir_wide, allocator)
	if program_wide == nil || line_wide == nil || (working_dir != "" && dir_wide == nil) {
		return {}, false, w.ERROR_INVALID_PARAMETER
	}
	ok = bool(w.CreateProcessW(
		program_wide,
		line_wide,
		nil,
		nil,
		w.BOOL(inherit_handles),
		flags,
		nil,
		dir_wide,
		startup,
		&info,
	))
	if !ok {return {}, false, w.GetLastError()}
	return info, true, 0
}

// One of the child's output pipes and everything read from it. line_start and scanned track the
// stdout lines handed to on_line; after_cr remembers a "\r" whose "\n" may arrive in the next read.
@(private)
Stream :: struct {
	read:       w.HANDLE,
	data:       [dynamic]u8,
	eof:        bool,
	line_start: int,
	scanned:    int,
	after_cr:   bool,
}

// Reads whatever the pipe holds without blocking; `moved` is whether anything was read.
@(private, require_results)
pump :: proc(s: ^Stream) -> (moved: bool, ok: bool) {
	if s.eof {return false, true}
	available: u32
	if !bool(w.PeekNamedPipe(s.read, nil, 0, nil, &available, nil)) {
		// Every writer has closed the pipe and it is drained.
		if w.GetLastError() == w.ERROR_BROKEN_PIPE {
			s.eof = true
			return false, true
		}
		return false, false
	}
	if available == 0 {return false, true}
	count := min(available, PIPE_BYTES)
	old := len(s.data)
	if resize(&s.data, old + int(count)) != nil {return false, false}
	read: u32
	read_ok := bool(w.ReadFile(s.read, &s.data[old], count, &read, nil))
	resize(&s.data, old + int(read))
	return read > 0, read_ok
}

// Hands on_line every complete stdout line not handed over yet, and the last unterminated one at
// the end of the output.
@(private)
emit_lines :: proc(s: ^Stream, on_line: Line_Proc, user: rawptr) {
	for s.scanned < len(s.data) {
		c := s.data[s.scanned]
		s.scanned += 1
		if s.after_cr {
			s.after_cr = false
			if c == '\n' {
				s.line_start = s.scanned
				continue
			}
		}
		if c == '\n' || c == '\r' {
			on_line(string(s.data[s.line_start:s.scanned - 1]), user)
			s.line_start = s.scanned
			s.after_cr = c == '\r'
		}
	}
	if s.eof && s.line_start < len(s.data) {
		on_line(string(s.data[s.line_start:]), user)
		s.line_start = len(s.data)
	}
}

// Walks a snapshot of the running processes; `name` holds the current entry's executable name.
@(private)
Process_Iterator :: struct {
	snapshot: w.HANDLE,
	entry:    w.PROCESSENTRY32W,
	started:  bool,
	name:     [w.MAX_PATH * 4]u8,
}

@(private, require_results)
process_iterator_init :: proc(it: ^Process_Iterator) -> bool {
	it.snapshot = w.CreateToolhelp32Snapshot(w.TH32CS_SNAPPROCESS, 0)
	if it.snapshot == w.INVALID_HANDLE_VALUE {return false}
	it.entry.dwSize = size_of(w.PROCESSENTRY32W)
	return true
}

// The next process's executable name, valid until the next call.
@(private, require_results)
process_iterator_next :: proc(it: ^Process_Iterator) -> (name: string, ok: bool) {
	if it.started {
		ok = bool(w.Process32NextW(it.snapshot, &it.entry))
	} else {
		it.started = true
		ok = bool(w.Process32FirstW(it.snapshot, &it.entry))
	}
	if !ok {return "", false}
	return w.utf16_to_utf8(it.name[:], it.entry.szExeFile[:]), true
}
