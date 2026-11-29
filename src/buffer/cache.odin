package buffer

import "base:runtime"
import "core:encoding/json"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "clipmos:fsx"
import "clipmos:process"

/*
Remembers what ffprobe said about finished segments so a scan probes each file once. An entry is keyed by
file name and only matches while the file keeps the size and modified time it was probed at, so a file
that changes is probed again. A failed probe is remembered too, as a duration of 0, so a broken file is
not probed on every scan.

Owned by the recorder thread and not synchronised. Set it up with cache_init and free it with
cache_destroy.
*/
Probe_Cache :: struct {
	allocator: runtime.Allocator,
	// What runs ffprobe; not owned.
	tools:     ^process.Tools,
	// Keyed by file name; the keys are owned by the cache.
	entries:   map[string]Probe_Entry,
	// The folder the last scan listed, owned by the cache; cache_save drops entries whose file is gone
	// from it.
	dir:       string,
	// Whether the entries differ from what was last loaded or saved.
	changed:   bool,
}

@(private)
Probe_Entry :: struct {
	size:        i64,
	modified_ms: i64,
	info:        Media_Info,
}

// What ffprobe reports about a media file.
Media_Info :: struct {
	// The container's duration; 0 when ffprobe found none.
	duration_secs: f64,
	streams:       Streams,
}

// A media file's streams as ffprobe reports them.
Streams :: struct {
	// Whether ffprobe read the streams; everything else is unknown without it.
	known:              bool,
	has_audio:          bool,
	// The first video stream's picture size, frame rate as a fraction, and length; 0 when unknown.
	width, height:      int,
	rate_num, rate_den: int,
	video_secs:         f64,
}

// One entry as probe_cache.json stores it: the file is an array of these. A file written before the cache
// held streams has none, which leaves them unknown.
@(private)
Cache_Record :: struct {
	filename:      string,
	size_bytes:    i64,
	modified_ms:   i64,
	duration_secs: f64,
	streams:       Streams,
}

// How long one ffprobe run may take before it is killed and the probe counts as failed, so a file
// ffprobe chokes on cannot stall the recorder thread.
PROBE_TIMEOUT :: 30 * time.Second

// Sets up an empty cache that probes with `tools` and whose memory comes from `allocator`.
cache_init :: proc(c: ^Probe_Cache, tools: ^process.Tools, allocator := context.allocator) {
	c^ = Probe_Cache {
		allocator = allocator,
		tools     = tools,
		entries   = make(map[string]Probe_Entry, allocator),
	}
}

/*
Adds the entries stored at `path` to the cache. A missing or unreadable file, or one that is not a JSON
array of entries, adds nothing; entries without a file name or with an invalid duration are skipped.
Loading does not count as a change.
*/
cache_load :: proc(c: ^Probe_Cache, path: string) {
	data, read_err := os.read_entire_file(path, c.allocator)
	if read_err != nil {return}
	defer delete(data, c.allocator)
	records: []Cache_Record
	unmarshal_err := json.unmarshal(data, &records, allocator = c.allocator)
	defer {
		for record in records {delete(record.filename, c.allocator)}
		delete(records, c.allocator)
	}
	if unmarshal_err != nil {return}
	for record in records {
		duration := record.duration_secs
		if record.filename == "" || math.is_nan(duration) || math.is_inf(duration) || duration < 0 {continue}
		info := Media_Info {
			duration_secs = duration,
			streams       = record.streams,
		}
		cache_store(c, record.filename, {size = record.size_bytes, modified_ms = record.modified_ms, info = info})
	}
}

/*
Writes the cache to `path` as a JSON array sorted by file name, first dropping the entries whose file
no longer exists in the folder the last scan listed. Nothing is written when nothing changed since the
last load or save. The file is written with fsx.write_atomic, so a crash never leaves a half-written
cache; a failed write leaves the cache marked changed so the next save tries again.
*/
cache_save :: proc(c: ^Probe_Cache, path: string) {
	if c.dir != "" {
		vanished := make([dynamic]string, c.allocator)
		defer delete(vanished)
		for filename in c.entries {
			file_path, join_err := os.join_path([]string{c.dir, filename}, c.allocator)
			if join_err != nil {continue}
			if !os.exists(file_path) {append(&vanished, filename)}
			delete(file_path, c.allocator)
		}
		for filename in vanished {
			delete_key(&c.entries, filename)
			delete(filename, c.allocator)
			c.changed = true
		}
	}
	if !c.changed {return}

	records := make([]Cache_Record, len(c.entries), c.allocator)
	defer delete(records, c.allocator)
	i := 0
	for filename, entry in c.entries {
		records[i] = {
			filename      = filename,
			size_bytes    = entry.size,
			modified_ms   = entry.modified_ms,
			duration_secs = entry.info.duration_secs,
			streams       = entry.info.streams,
		}
		i += 1
	}
	slice.sort_by(records, proc(a, b: Cache_Record) -> bool {return a.filename < b.filename})
	data, marshal_err := json.marshal(records, {pretty = true}, c.allocator)
	defer delete(data, c.allocator)
	if marshal_err != nil {return}

	if ok, _ := fsx.write_atomic(path, data); !ok {return}
	c.changed = false
}

cache_destroy :: proc(c: ^Probe_Cache) {
	for filename in c.entries {delete(filename, c.allocator)}
	delete(c.entries)
	delete(c.dir, c.allocator)
	c^ = {}
}

/*
What the cache knows about `filename` while it still has this size and modified time; a duration of 0 for
a remembered failed probe. `ok` is false when the cache knows nothing about the file as it is now.
*/
cache_get :: proc(c: ^Probe_Cache, filename: string, size, modified_ms: i64) -> (info: Media_Info, ok: bool) {
	entry, found := c.entries[filename]
	if !found || entry.size != size || entry.modified_ms != modified_ms {return {}, false}
	return entry.info, true
}

// Remembers `info` as what `filename` holds at this size and modified time, replacing whatever the cache
// knew about the file.
cache_put :: proc(c: ^Probe_Cache, filename: string, size, modified_ms: i64, info: Media_Info) {
	cache_store(c, filename, {size = size, modified_ms = modified_ms, info = info})
	c.changed = true
}

/*
Probes `path` with the ffprobe `tools` resolves: the container's duration and the streams. Fails when
ffprobe cannot be run, exits non-zero, runs past PROBE_TIMEOUT or is cancelled through `cancel`. A duration
that is not a finite positive number (an MKV without one prints "N/A") is 0. Scratch comes from
context.allocator and is freed before it returns.
*/
probe :: proc(tools: ^process.Tools, path: string, cancel: ^bool = nil) -> (info: Media_Info, ok: bool) {
	ffprobe := process.tool_path(tools, .Ffprobe)
	defer delete(ffprobe)
	argv := []string {
		ffprobe,
		"-v",
		"error",
		"-show_entries",
		"format=duration:stream=codec_type,r_frame_rate,width,height,duration",
		"-of",
		"default",
		path,
	}
	result, err := process.run(argv, {timeout = PROBE_TIMEOUT, cancel = cancel}, context.allocator)
	if err != .None {return {}, false}
	defer {
		delete(result.stdout)
		delete(result.stderr)
	}
	if result.exit_code != 0 || result.timed_out || result.cancelled {return {}, false}
	info.streams.known = true
	section := ""
	video := false
	text := result.stdout
	for line in strings.split_lines_iterator(&text) {
		trimmed := strings.trim_space(line)
		if strings.has_prefix(trimmed, "[") {
			section = trimmed
			video = false
			continue
		}
		key, _, value := strings.partition(trimmed, "=")
		if section == "[FORMAT]" {
			if key == "duration" {info.duration_secs = finite_secs(value)}
			continue
		}
		s := &info.streams
		switch key {
		case "codec_type":
			// Only the first video stream counts.
			video = value == "video" && s.rate_den == 0 && s.width == 0
			if value == "audio" {s.has_audio = true}
		case "r_frame_rate":
			num, _, den := strings.partition(value, "/")
			n, n_ok := strconv.parse_int(num)
			d, d_ok := strconv.parse_int(den)
			if video && n_ok && d_ok && n > 0 && d > 0 {s.rate_num, s.rate_den = n, d}
		case "width":
			if video {s.width, _ = strconv.parse_int(value)}
		case "height":
			if video {s.height, _ = strconv.parse_int(value)}
		case "duration":
			if video {s.video_secs = finite_secs(value)}
		}
	}
	return info, true
}

// `text` as seconds when it is a finite positive number, else 0.
@(private)
finite_secs :: proc(text: string) -> f64 {
	secs, ok := strconv.parse_f64(text)
	if !ok || math.is_nan(secs) || math.is_inf(secs) || secs <= 0 {return 0}
	return secs
}

// Probes a finished segment the cache lacks and caches what it found; a failed probe as nothing.
@(private)
cache_probe :: proc(c: ^Probe_Cache, segment: Segment) -> Media_Info {
	info, _ := probe(c.tools, segment.path)
	cache_put(c, segment.filename, segment.size, segment.modified_ms, info)
	return info
}

// Records the folder a scan listed, which cache_save checks entries against.
@(private)
cache_set_dir :: proc(c: ^Probe_Cache, dir: string) {
	if c.dir == dir {return}
	delete(c.dir, c.allocator)
	c.dir = strings.clone(dir, c.allocator)
}

// Sets an entry without marking the cache changed, cloning the key for a file it did not know. Out of
// memory, the entry is simply not remembered.
@(private)
cache_store :: proc(c: ^Probe_Cache, filename: string, entry: Probe_Entry) {
	key_ptr, value_ptr, just_inserted, err := map_entry(&c.entries, filename)
	if err != nil {return}
	if just_inserted {key_ptr^ = strings.clone(filename, c.allocator)}
	value_ptr^ = entry
}
