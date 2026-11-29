/*
The rolling buffer: the recording segments OBS writes into the buffer folder, their durations, streams and
absolute times, which time ranges they cover, pruning them to the rolling length, deleting them on
request, and the saved clips listing. Scanning, probing and deleting run on the recorder thread; the rest
is plain data the UI may use too.

Times are Unix epoch milliseconds (UTC); durations are seconds.
*/
package buffer

import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// One recording file in the buffer folder.
Segment :: struct {
	filename, path:          string,
	size:                    i64,
	modified_ms, created_ms: i64,
	// The segment's place in real time: start_ms is the file's creation time and end_ms adds its duration.
	start_ms, end_ms:        i64,
	duration_secs:           f64,
	// The file OBS is still writing: never probed from the cache, pruned, deleted or exported.
	is_active:               bool,
	// What the probe cache knows of the file's streams; unknown for the active file.
	streams:                 Streams,
}

// The buffer folder's segments and their totals. Every string and the array come from one allocator.
Summary :: struct {
	segments:             [dynamic]Segment, // ascending (created_ms, filename)
	total_duration_secs:  f64,
	total_size:           i64,
	oldest_ms, newest_ms: i64, // valid when len(segments) > 0
}

// Files smaller than this are output OBS has only just created; they are ignored until they grow.
MIN_SEGMENT_BYTES :: 1024

// The newest file only counts as active while OBS has written to it this recently, so a recording OBS
// writes to another folder does not make the buffer's last file look live.
ACTIVE_WINDOW_MS :: 10_000

// The shortest duration a segment gets, so a just-created or unprobeable file still shows on the timeline.
MIN_DURATION_MS :: 1000

// The file extensions, compared without case, that count as video in the buffer and clips folders.
@(private, rodata)
video_extensions := [?]string{"mp4", "mkv", "ts", "mov", "webm"}

/*
Lists the buffer folder (creating it when missing) and works out every segment's duration and times.
Only direct children count: regular video files of at least MIN_SEGMENT_BYTES. The newest file is
active while OBS records and wrote it within ACTIVE_WINDOW_MS of now_ms; its duration is the wall clock
since its creation, never probed. Other files take their duration from the probe cache, probing and
caching a miss when `probe` is set, or else from their modified minus created time: a miss without
`probe`, or a failed probe. Each probe runs ffprobe, which took about a second per file on the owner's
machine. The cache remembers `dir` so cache_save can drop entries whose file is gone.

The summary is allocated with `allocator`, which also serves the scratch freed before it returns; free
the summary with summary_destroy.
*/
scan :: proc(
	dir: string,
	cache: ^Probe_Cache,
	obs_recording: bool,
	now_ms: i64,
	allocator := context.allocator,
	probe := true,
) -> Summary {
	summary := Summary {
		segments = make([dynamic]Segment, allocator),
	}
	_ = os.make_directory_all(dir)
	cache_set_dir(cache, dir)
	infos, err := os.read_all_directory_by_path(dir, allocator)
	defer os.file_info_slice_delete(infos, allocator)
	if err != nil {return summary}

	for info in infos {
		if !is_listed_file(info) {continue}
		path, join_err := os.join_path([]string{dir, info.name}, allocator)
		if join_err != nil {continue}
		// The directory listing can lag behind a file that is still being written, so the size and
		// times come from the file itself when it can be queried. A file another program holds open
		// without sharing cannot be, and keeps the listing's values so it stays in the buffer.
		current, stat_err := os.stat(path, allocator)
		// Only the full path is allocated; the sizes and times stay readable after it is freed.
		os.file_info_delete(current, allocator)
		if stat_err != nil {current = info}
		if current.size < MIN_SEGMENT_BYTES {
			delete(path, allocator)
			continue
		}
		modified_ms, created_ms := file_times_ms(current)
		append(
			&summary.segments,
			Segment {
				filename = strings.clone(info.name, allocator),
				path = path,
				size = current.size,
				modified_ms = modified_ms,
				created_ms = created_ms,
			},
		)
	}
	slice.sort_by(summary.segments[:], segment_less)

	count := len(summary.segments)
	for &segment, i in summary.segments {
		segment.is_active =
			obs_recording && i == count - 1 && now_ms - segment.modified_ms < ACTIVE_WINDOW_MS
		if segment.is_active {
			// The file OBS is writing holds no more footage than the time since it was created, and a growing
			// MP4 usually has no duration to read yet, so its length is the wall clock: probing it started
			// ffprobe on every tick while the game ran.
			segment.duration_secs = f64(max(now_ms - segment.created_ms, MIN_DURATION_MS)) / 1000
		} else {
			info, cached := cache_get(cache, segment.filename, segment.size, segment.modified_ms)
			if !cached && probe {info = cache_probe(cache, segment)}
			segment.streams = info.streams
			if info.duration_secs > 0 {
				segment.duration_secs = info.duration_secs
			} else {
				segment.duration_secs =
					f64(max(segment.modified_ms - segment.created_ms, MIN_DURATION_MS)) / 1000
			}
		}
		segment.start_ms = segment.created_ms
		segment.end_ms = segment.start_ms + i64(segment.duration_secs * 1000)
		summary.total_duration_secs += segment.duration_secs
		summary.total_size += segment.size
	}
	if count > 0 {
		summary.oldest_ms = summary.segments[0].start_ms
		summary.newest_ms = summary.segments[count - 1].end_ms
	}
	return summary
}

// A deep copy of `s`, allocated with `allocator`; free it with summary_destroy.
summary_clone :: proc(s: Summary, allocator := context.allocator) -> Summary {
	clone := s
	clone.segments = make([dynamic]Segment, 0, len(s.segments), allocator)
	for segment in s.segments {
		copied := segment
		copied.filename = strings.clone(segment.filename, allocator)
		copied.path = strings.clone(segment.path, allocator)
		append(&clone.segments, copied)
	}
	return clone
}

summary_destroy :: proc(s: ^Summary) {
	allocator := s.segments.allocator
	for segment in s.segments {
		delete(segment.filename, allocator)
		delete(segment.path, allocator)
	}
	delete(s.segments)
	s^ = {}
}

// Drops segment `i`, whose file is gone, from `s` and its totals.
@(private)
summary_remove :: proc(s: ^Summary, i: int) {
	allocator := s.segments.allocator
	segment := s.segments[i]
	delete(segment.filename, allocator)
	delete(segment.path, allocator)
	ordered_remove(&s.segments, i)
	s.total_duration_secs -= segment.duration_secs
	s.total_size -= segment.size
	s.oldest_ms, s.newest_ms = 0, 0
	if count := len(s.segments); count > 0 {
		s.oldest_ms = s.segments[0].start_ms
		s.newest_ms = s.segments[count - 1].end_ms
	}
}

// Whether a directory entry is a video file to list. The listing cannot tell the type of a file another
// program holds open without sharing (an export or the player may) and reports it as undetermined;
// such a file still counts, so it neither vanishes from the buffer nor lets pruning skip past it.
@(private)
is_listed_file :: proc(info: os.File_Info) -> bool {
	return (info.type == .Regular || info.type == .Undetermined) && is_video_name(info.name)
}

// Whether a file name ends in one of the video extensions. A name that is only an extension, such as
// ".mp4", has none.
@(private)
is_video_name :: proc(name: string) -> bool {
	dot := strings.last_index_byte(name, '.')
	if dot <= 0 {return false}
	extension := name[dot + 1:]
	for video in video_extensions {
		if strings.equal_fold(extension, video) {return true}
	}
	return false
}

// A file's modified time and creation time in Unix milliseconds. A missing modified time is 0 and a
// missing creation time falls back to the modified time.
@(private)
file_times_ms :: proc(info: os.File_Info) -> (modified_ms, created_ms: i64) {
	modified_ms = time_ms(info.modification_time)
	created_ms = time_ms(info.creation_time)
	if created_ms <= 0 {created_ms = modified_ms}
	return
}

// Unix milliseconds for a file time; 0 when the file system gave none (a time at or before the epoch).
@(private)
time_ms :: proc(t: time.Time) -> i64 {
	ms := time.to_unix_nanoseconds(t) / 1_000_000
	return ms if ms > 0 else 0
}

@(private)
segment_less :: proc(a, b: Segment) -> bool {
	if a.created_ms != b.created_ms {return a.created_ms < b.created_ms}
	return a.filename < b.filename
}
