#+build windows
package export

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import w "core:sys/windows"
import "core:time"

// 100 ns FILETIME ticks between 1601-01-01 and the Unix epoch.
@(private)
FILETIME_UNIX_EPOCH :: 116_444_736_000_000_000

/*
A title made safe for a file name: every character outside [A-Za-z0-9_-], non-ASCII letters and
spaces included, becomes one "_", then "_" is trimmed from both ends. An empty result gives
`fallback` ("clip" or "montage"). Allocated with `allocator`.
*/
safe_title :: proc(title, fallback: string, allocator := context.allocator) -> string {
	// First pass: where the kept run of mapped characters starts and ends.
	count, first, last := 0, -1, -1
	for r in title {
		if title_byte(r) != '_' {
			if first < 0 {first = count}
			last = count
		}
		count += 1
	}
	if first < 0 {return strings.clone(fallback, allocator)}
	out := make([]u8, last - first + 1, allocator)
	i := 0
	for r in title {
		if i >= first && i <= last {out[i - first] = title_byte(r)}
		i += 1
	}
	return string(out)
}

// The file-name character `r` becomes.
@(private)
title_byte :: proc(r: rune) -> u8 {
	switch r {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_':
		return u8(r)
	}
	return '_'
}

/*
The path of a new export in `clips_dir`: "<YYYYMMDD_HHMMSS>_<safe>.mp4" with `now` in local time,
and "_2", "_3", ... before ".mp4" while a file of that name exists, so two exports in the same
second never overwrite each other. Allocated with `allocator`.
*/
unique_output_path :: proc(
	clips_dir, safe: string,
	now: time.Time,
	allocator := context.allocator,
) -> string {
	buf: [32]u8
	stamp := local_stamp(buf[:], now)
	name_buf: [512]u8
	for n := 1; ; n += 1 {
		name: string
		if n == 1 {
			name = fmt.bprintf(name_buf[:], "%s_%s.mp4", stamp, safe)
		} else {
			name = fmt.bprintf(name_buf[:], "%s_%s_%d.mp4", stamp, safe, n)
		}
		path := join(clips_dir, name, allocator)
		if !os.exists(path) {return path}
		delete(path, allocator)
	}
}

// `now` as local "YYYYMMDD_HHMMSS" in `buf` (UTC if Windows cannot convert it).
@(private)
local_stamp :: proc(buf: []u8, now: time.Time) -> string {
	ticks := u64(time.time_to_unix_nano(now) / 100 + FILETIME_UNIX_EPOCH)
	file_time := w.FILETIME {
		dwLowDateTime  = w.DWORD(ticks & 0xFFFF_FFFF),
		dwHighDateTime = w.DWORD(ticks >> 32),
	}
	utc, local: w.SYSTEMTIME
	if !bool(w.FileTimeToSystemTime(&file_time, &utc)) {return fmt.bprintf(buf, "00000000_000000")}
	if !bool(w.SystemTimeToTzSpecificLocalTime(nil, &utc, &local)) {local = utc}
	return fmt.bprintf(
		buf,
		"%04d%02d%02d_%02d%02d%02d",
		local.year,
		local.month,
		local.day,
		local.hour,
		local.minute,
		local.second,
	)
}

// `dir` and `name` joined with one backslash; allocated with `allocator`.
@(private)
join :: proc(dir, name: string, allocator: runtime.Allocator) -> string {
	if dir == "" {return strings.clone(name, allocator)}
	last := dir[len(dir) - 1]
	if last == '\\' || last == '/' {return strings.concatenate({dir, name}, allocator)}
	return strings.concatenate({dir, `\`, name}, allocator)
}
