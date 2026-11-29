package main

// Telemetry: Clipmos's log file and the measurements it keeps for finding stability and performance
// problems afterwards. Nothing leaves the machine: every line goes to <data>\logs\clipmos-YYYY-MM-DD.log
// (and the console), and logs older than TELEMETRY_KEEP_DAYS are deleted at start.
//
// What gets logged: the start (build, Windows version, folders, settings that shape behaviour) and the exit
// with uptime; every toast, so user-visible errors are on record; the GSI server's binding and its packet
// gaps; frames slower than TELEMETRY_SLOW_FRAME one by one; and every TELEMETRY_SUMMARY_EVERY a summary of
// frame times, memory, handles and the buffer and event counts. An unhandled exception writes its code and
// address before Windows ends the process.

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import w "core:sys/windows"
import "core:time"
import "cosmos:host"
import "clipmos:config"
import "clipmos:gsi"

// How long logs are kept, how often the summary is written, and the frame time logged as slow.
TELEMETRY_KEEP_DAYS :: 14
TELEMETRY_SUMMARY_EVERY :: 10 * time.Minute
TELEMETRY_SLOW_FRAME :: 100 * time.Millisecond
// A gap in GSI packets this long, while a game was being reported, is logged when packets resume.
TELEMETRY_GSI_GAP_MS :: 2 * 60_000

// The logger writing the log file, and the frame and summary measurements (reset by each summary).
Telemetry :: struct {
	logger:       log.Logger,
	started:      time.Tick,
	summary_at:   time.Tick,
	frame_ms:     [dynamic]f32,
	slow_frames:  int,
	total_frames: int,
}

// The log file and console the logger writes to. Global so the crash filter, which runs without a context,
// can still write; `mutex` keeps lines from different threads whole.
@(private = "file")
Log_Sink :: struct {
	mutex:   sync.Mutex,
	file:    ^os.File,
	console: bool,
}

@(private = "file")
log_sink: Log_Sink

foreign import kernel32 "system:kernel32.lib"

@(private = "file")
Process_Memory_Counters :: struct {
	cb:                         u32,
	PageFaultCount:             u32,
	PeakWorkingSetSize:         uint,
	WorkingSetSize:             uint,
	QuotaPeakPagedPoolUsage:    uint,
	QuotaPagedPoolUsage:        uint,
	QuotaPeakNonPagedPoolUsage: uint,
	QuotaNonPagedPoolUsage:     uint,
	PagefileUsage:              uint,
	PeakPagefileUsage:          uint,
}

@(private = "file", default_calling_convention = "system")
foreign kernel32 {
	K32GetProcessMemoryInfo :: proc(process: w.HANDLE, counters: ^Process_Memory_Counters, cb: u32) -> w.BOOL ---
	GetProcessHandleCount :: proc(process: w.HANDLE, count: ^u32) -> w.BOOL ---
}

/*
Opens today's log file in `paths.data_dir`\logs (deleting logs past TELEMETRY_KEEP_DAYS) and returns a logger
writing there, and to the console when `console` is set; installs the crash filter. Without a file (the
folder cannot be made) it logs to the console only.
*/
telemetry_logger :: proc(paths: config.Paths, console: bool) -> log.Logger {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	dir := strings.concatenate({paths.data_dir, `\logs`}, context.temp_allocator)
	_ = os.make_directory_all(dir)
	telemetry_prune_logs(dir)
	name := fmt.tprintf(`%s\clipmos-%s.log`, dir, telemetry_date(time.now()))
	// Unbuffered, so every line is on disk at once, as it must be for a crash or a reader with the file open.
	file, err := os.open(name, {.Write, .Create, .Append, .Unbuffered_IO})
	sync.mutex_lock(&log_sink.mutex)
	if err == nil {log_sink.file = file}
	log_sink.console = console
	sync.mutex_unlock(&log_sink.mutex)
	w.SetUnhandledExceptionFilter(telemetry_crash_filter)
	return log.Logger{telemetry_log_proc, nil, .Info, {}}
}

// Closes the log file; later lines go to the console only.
telemetry_close :: proc() {
	sync.mutex_lock(&log_sink.mutex)
	defer sync.mutex_unlock(&log_sink.mutex)
	if log_sink.file != nil {
		_ = os.close(log_sink.file)
		log_sink.file = nil
	}
}

// Writes one line: local time, level, thread, the text and where it was logged from.
@(private = "file")
telemetry_log_proc :: proc(
	data: rawptr,
	level: log.Level,
	text: string,
	options: log.Options,
	location := #caller_location,
) {
	label := "FATAL"
	switch {
	case level < .Info:
		label = "DEBUG"
	case level < .Warning:
		label = "INFO "
	case level < .Error:
		label = "WARN "
	case level < .Fatal:
		label = "ERROR"
	}
	file := location.file_path
	if i := strings.last_index_any(file, `\/`); i >= 0 {file = file[i + 1:]}
	line := fmt.tprintf(
		"%s %s [%d] %s  (%s:%d)\n",
		telemetry_clock(time.now()),
		label,
		os.get_current_thread_id(),
		text,
		file,
		location.line,
	)
	telemetry_write(line)
}

// Appends `line` to the log file and the console under the sink's lock.
@(private = "file")
telemetry_write :: proc(line: string) {
	sync.mutex_lock(&log_sink.mutex)
	defer sync.mutex_unlock(&log_sink.mutex)
	if log_sink.file != nil {_, _ = os.write_string(log_sink.file, line)}
	if log_sink.console {_, _ = os.write_string(os.stdout, line)}
}

// Records an unhandled exception's code and address, then lets Windows end the process as it would have.
@(private = "file")
telemetry_crash_filter :: proc "system" (info: ^w.EXCEPTION_POINTERS) -> w.LONG {
	context = runtime.default_context()
	code: w.DWORD
	address: rawptr
	if info != nil && info.ExceptionRecord != nil {
		code, address = info.ExceptionRecord.ExceptionCode, info.ExceptionRecord.ExceptionAddress
	}
	now := telemetry_clock(time.now())
	line := fmt.tprintf("%s CRASH unhandled exception 0x%08X at %p\n", now, code, address)
	telemetry_write(line)
	sync.mutex_lock(&log_sink.mutex)
	if log_sink.file != nil {_ = os.flush(log_sink.file)}
	sync.mutex_unlock(&log_sink.mutex)
	return w.EXCEPTION_CONTINUE_SEARCH
}

// Deletes clipmos-*.log files in `dir` older than TELEMETRY_KEEP_DAYS.
@(private = "file")
telemetry_prune_logs :: proc(dir: string) {
	infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {return}
	cutoff := time.time_add(time.now(), -TELEMETRY_KEEP_DAYS * 24 * time.Hour)
	for info in infos {
		if !strings.has_prefix(info.name, "clipmos-") || !strings.has_suffix(info.name, ".log") {continue}
		if time.diff(info.modification_time, cutoff) > 0 {_ = os.remove(info.fullpath)}
	}
}

// `t` in local time as YYYY-MM-DD, for the file name.
@(private = "file")
telemetry_date :: proc(t: time.Time) -> string {
	st := telemetry_local(t)
	return fmt.tprintf("%04d-%02d-%02d", st.year, st.month, st.day)
}

// `t` in local time as YYYY-MM-DD HH:MM:SS.mmm, for each line.
@(private = "file")
telemetry_clock :: proc(t: time.Time) -> string {
	st := telemetry_local(t)
	return fmt.tprintf(
		"%04d-%02d-%02d %02d:%02d:%02d.%03d",
		st.year,
		st.month,
		st.day,
		st.hour,
		st.minute,
		st.second,
		st.milliseconds,
	)
}

@(private = "file")
telemetry_local :: proc(t: time.Time) -> w.SYSTEMTIME {
	ticks := u64(time.to_unix_nanoseconds(t) / 100 + 116_444_736_000_000_000)
	utc := w.FILETIME{dwLowDateTime = w.DWORD(ticks & 0xFFFF_FFFF), dwHighDateTime = w.DWORD(ticks >> 32)}
	utc_st, local: w.SYSTEMTIME
	w.FileTimeToSystemTime(&utc, &utc_st)
	w.SystemTimeToTzSpecificLocalTime(nil, &utc_st, &local)
	return local
}

// Logs the start: the executable and its build time, the process, Windows' version, the folders and the
// settings that shape what Clipmos does; and starts the frame measurements.
telemetry_start :: proc(a: ^App) {
	t := &a.telemetry
	t.started = host.clock_now(&a.clock)
	t.summary_at = time.tick_add(t.started, TELEMETRY_SUMMARY_EVERY)
	t.frame_ms = make([dynamic]f32, 0, 4096)
	exe, _ := os.get_executable_path(context.temp_allocator)
	built := "unknown"
	if info, err := os.stat(exe, context.temp_allocator); err == nil {
		built = telemetry_clock(info.modification_time)
	}
	version := w.OSVERSIONINFOEXW{dwOSVersionInfoSize = size_of(w.OSVERSIONINFOEXW)}
	w.RtlGetVersion(&version)
	c := a.config
	log.infof(
		"Clipmos started: %s (built %s), pid %d, Windows %d.%d.%d, scale %.2f",
		exe,
		built,
		os.get_pid(),
		version.dwMajorVersion,
		version.dwMinorVersion,
		version.dwBuildNumber,
		a.scale,
	)
	log.infof("folders: data %s, buffer %s, clips %s", a.paths.data_dir, c.buffer_dir, c.clips_dir)
	log.infof(
		"settings: rolling %d min, segments %d s, auto-record %v, auto-launch OBS %v, GSI port %d, watched %v",
		c.rolling_minutes,
		c.segment_seconds,
		c.auto_record,
		c.auto_launch_obs,
		c.gsi_port,
		c.watched_games[:],
	)
}

// Logs the exit with the uptime and the last summary, and frees the measurements.
telemetry_stop :: proc(a: ^App) {
	t := &a.telemetry
	if t.frame_ms == nil {return}
	telemetry_summary(a)
	uptime := time.tick_diff(t.started, host.clock_now(&a.clock))
	log.infof("Clipmos exiting after %v, %d frames drawn", uptime, t.total_frames)
	delete(t.frame_ms)
	t.frame_ms = nil
}

// Records one drawn frame's time, logging it when it was slow, and writes the summary when it is due.
telemetry_frame :: proc(a: ^App, took: time.Duration) {
	t := &a.telemetry
	if t.frame_ms == nil {return}
	ms := f32(time.duration_milliseconds(took))
	append(&t.frame_ms, ms)
	t.total_frames += 1
	if took >= TELEMETRY_SLOW_FRAME {
		t.slow_frames += 1
		log.warnf("slow frame: %.0f ms in the %v view (playing %v)", ms, a.mode, viewer_playing(a))
	}
	if time.tick_diff(t.summary_at, host.clock_now(&a.clock)) >= 0 {telemetry_summary(a)}
}

// Writes the summary since the last one: frame times (count, median, 95th percentile, worst, slow ones),
// the process's memory and handles, and the buffer, event and session counts; then starts the next period.
@(private = "file")
telemetry_summary :: proc(a: ^App) {
	t := &a.telemetry
	t.summary_at = time.tick_add(host.clock_now(&a.clock), TELEMETRY_SUMMARY_EVERY)
	frames := t.frame_ms[:]
	p50, p95, worst: f32
	if len(frames) > 0 {
		slice.sort(frames)
		p50, p95, worst = frames[len(frames) / 2], frames[len(frames) * 95 / 100], frames[len(frames) - 1]
	}
	counters := Process_Memory_Counters{cb = size_of(Process_Memory_Counters)}
	process := w.GetCurrentProcess()
	_ = K32GetProcessMemoryInfo(process, &counters, counters.cb)
	handles: u32
	_ = GetProcessHandleCount(process, &handles)
	segments := len(services_segments(a))
	snapshot := services_snapshot(a)
	gb := f64(snapshot.buffer.total_size) / 1e9 if snapshot != nil else 0
	log.infof(
		"summary: %d frames (median %.1f ms, p95 %.1f ms, worst %.0f ms, %d slow); memory %d MB (peak %d MB), " +
		"private %d MB, %d handles; buffer %d segments %.1f GB; %d events, %d sessions, %d kept",
		len(frames),
		p50,
		p95,
		worst,
		t.slow_frames,
		counters.WorkingSetSize / 1_000_000,
		counters.PeakWorkingSetSize / 1_000_000,
		counters.PagefileUsage / 1_000_000,
		handles,
		segments,
		gb,
		len(a.event_store.events),
		len(a.sessions),
		len(a.kept),
	)
	clear(&t.frame_ms)
	t.slow_frames = 0
}

// Logs what changed in the GSI server's status: binding (or failing to), and packets resuming after a gap
// of TELEMETRY_GSI_GAP_MS or more, or arriving for the first time.
telemetry_gsi_status :: proc(old, new: gsi.Status) {
	if new.listening && !old.listening {log.infof("GSI listening on 127.0.0.1:%d", new.port)}
	if new.bind_error != "" && new.bind_error != old.bind_error {log.errorf("GSI: %s", new.bind_error)}
	if new.last_packet_ms > 0 && old.last_packet_ms == 0 {
		log.infof("GSI: first packet (map %q, mode %q)", new.current_map, new.current_mode)
	} else if old.last_packet_ms > 0 && new.last_packet_ms - old.last_packet_ms >= TELEMETRY_GSI_GAP_MS {
		gap := f64(new.last_packet_ms - old.last_packet_ms) / 60_000
		log.warnf("GSI: packets resumed after %.1f min without any (map %q)", gap, new.current_map)
	}
}

