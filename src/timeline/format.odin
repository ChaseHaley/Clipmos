package timeline

import "core:fmt"
import "core:math"
import win "core:sys/windows"

// UNIX_EPOCH_AS_FILETIME_MS is the Unix epoch in milliseconds since the FILETIME epoch (1601-01-01).
@(private)
UNIX_EPOCH_AS_FILETIME_MS :: 11_644_473_600_000

// format_clock writes the local wall-clock time of Unix epoch milliseconds `ms` as `HH:MM:SS` (24-hour,
// two digits each), or `HH:MM` without `seconds`, into `buf` and returns that slice of it. The conversion
// uses the Windows time zone settings including the daylight-saving rule in force on that date; if Windows
// cannot convert the time it falls back to UTC. `buf` needs at least 8 bytes; a shorter buffer yields the
// truncated text.
format_clock :: proc(ms: i64, buf: []u8, seconds := true) -> string {
	hour, minute, second := utc_time_of_day(ms)
	if ms > -UNIX_EPOCH_AS_FILETIME_MS {
		ticks := u64(ms + UNIX_EPOCH_AS_FILETIME_MS) * 10_000
		file_time := win.FILETIME {
			dwLowDateTime  = win.DWORD(ticks & 0xFFFF_FFFF),
			dwHighDateTime = win.DWORD(ticks >> 32),
		}
		utc, local: win.SYSTEMTIME
		converted := bool(win.FileTimeToSystemTime(&file_time, &utc))
		converted = converted && bool(win.SystemTimeToTzSpecificLocalTime(nil, &utc, &local))
		if converted {
			hour, minute, second = int(local.hour), int(local.minute), int(local.second)
		}
	}
	if !seconds {return fmt.bprintf(buf, "%02d:%02d", hour, minute)}
	return fmt.bprintf(buf, "%02d:%02d:%02d", hour, minute, second)
}

// format_duration writes `secs` floored to whole seconds as `m:ss`, or `h:mm:ss` from one hour up, into
// `buf` and returns that slice of it; with `tenths` it floors to tenths and appends them (`m:ss.t`).
// Negative and non-finite inputs format as `0:00`. `buf` needs at least 9 bytes for durations under 100
// hours; a shorter buffer yields the truncated text.
format_duration :: proc(secs: f64, buf: []u8, tenths := false) -> string {
	// The tenths lie a hair below their value when they are sums of float steps (3 * 0.1).
	scaled := 0
	if secs > 0 && !math.is_inf(secs) {
		scaled = int(math.floor(secs * 10 + 0.000_001)) if tenths else int(math.floor(secs))
	}
	total := scaled / 10 if tenths else scaled
	hours := total / 3600
	minutes := total % 3600 / 60
	seconds := total % 60
	if tenths && hours > 0 {
		return fmt.bprintf(buf, "%d:%02d:%02d.%d", hours, minutes, seconds, scaled % 10)
	}
	if tenths {
		return fmt.bprintf(buf, "%d:%02d.%d", minutes, seconds, scaled % 10)
	}
	if hours > 0 {
		return fmt.bprintf(buf, "%d:%02d:%02d", hours, minutes, seconds)
	}
	return fmt.bprintf(buf, "%d:%02d", minutes, seconds)
}

// utc_time_of_day splits Unix epoch milliseconds into the UTC hour, minute and second of its day, flooring
// so that times before the epoch land in the previous day.
@(private)
utc_time_of_day :: proc(ms: i64) -> (hour, minute, second: int) {
	day_ms :: 86_400_000
	of_day := int(((ms % day_ms) + day_ms) % day_ms / 1000)
	return of_day / 3600, of_day % 3600 / 60, of_day % 60
}
