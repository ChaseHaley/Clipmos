package buffer

import "base:runtime"
import "core:encoding/json"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "clipmos:process"

/*
Remembers ffprobe durations of finished segments so a scan probes each file once. An entry is keyed by
file name and only matches while the file keeps the size and modified time it was probed at, so a file
that changes is probed again. A failed probe is remembered too, as a duration of 0, so a broken file is
not probed on every scan.

Owned by the recorder thread and not synchronised. The zero value is an empty cache; its memory comes
from the context.allocator of the first call that adds to it. Free it with cache_destroy.
*/
Probe_Cache :: struct {
	// Keyed by file name; the keys are owned by the cache.
	entries: map[string]Probe_Entry,
	// The folder the last scan listed, owned by the cache; cache_save drops entries whose file is gone
	// from it.
	dir:     string,
	// Whether the entries differ from what was last loaded or saved.
	changed: bool,
}

// What the cache knows about one file.
Probe_Entry :: struct {
	size:          i64,
	modified_ms:   i64,
	// 0 when ffprobe found no duration.
	duration_secs: f64,
}

// One entry as probe_cache.json stores it: the file is an array of these.
@(private)
Cache_Record :: struct {
	filename:      string,
	size_bytes:    i64,
	modified_ms:   i64,
	duration_secs: f64,
}

// How long one ffprobe run may take before it is killed and the probe counts as failed, so a file
// ffprobe chokes on cannot stall the recorder thread.
PROBE_TIMEOUT :: 30 * time.Second

/*
Adds the entries stored at `path` to the cache. A missing or unreadable file, or one that is not a JSON
array of entries, adds nothing; entries without a file name or with an invalid duration are skipped.
Loading does not count as a change.
*/
cache_load :: proc(c: ^Probe_Cache, path: string) {
	allocator := cache_allocator(c)
	data, read_err := os.read_entire_file(path, allocator)
	if read_err != nil {return}
	defer delete(data, allocator)
	records: []Cache_Record
	unmarshal_err := json.unmarshal(data, &records, allocator = allocator)
	defer {
		for record in records {delete(record.filename, allocator)}
		delete(records, allocator)
	}
	if unmarshal_err != nil {return}
	for record in records {
		duration := record.duration_secs
		if record.filename == "" || math.is_nan(duration) || math.is_inf(duration) || duration < 0 {continue}
		cache_store(
			c,
			record.filename,
			{size = record.size_bytes, modified_ms = record.modified_ms, duration_secs = duration},
		)
	}
}

/*
Writes the cache to `path` as a JSON array sorted by file name, first dropping the entries whose file
no longer exists in the folder the last scan listed. Nothing is written when nothing changed since the
last load or save. The file is written next to `path` and renamed over it, so a crash never leaves a
half-written cache; a failed write leaves the cache marked changed so the next save tries again.
*/
cache_save :: proc(c: ^Probe_Cache, path: string) {
	allocator := cache_allocator(c)
	if c.dir != "" {
		vanished := make([dynamic]string, allocator)
		defer delete(vanished)
		for filename in c.entries {
			file_path, join_err := os.join_path([]string{c.dir, filename}, allocator)
			if join_err != nil {continue}
			if !os.exists(file_path) {append(&vanished, filename)}
			delete(file_path, allocator)
		}
		for filename in vanished {
			delete_key(&c.entries, filename)
			delete(filename, allocator)
			c.changed = true
		}
	}
	if !c.changed {return}

	records := make([]Cache_Record, len(c.entries), allocator)
	defer delete(records, allocator)
	i := 0
	for filename, entry in c.entries {
		records[i] = {
			filename      = filename,
			size_bytes    = entry.size,
			modified_ms   = entry.modified_ms,
			duration_secs = entry.duration_secs,
		}
		i += 1
	}
	slice.sort_by(records, proc(a, b: Cache_Record) -> bool {return a.filename < b.filename})
	data, marshal_err := json.marshal(records, {pretty = true}, allocator)
	defer delete(data, allocator)
	if marshal_err != nil {return}

	temp_path := strings.concatenate({path, ".tmp"}, allocator)
	defer delete(temp_path, allocator)
	if os.write_entire_file(temp_path, data) != nil {
		_ = os.remove(temp_path)
		return
	}
	if os.rename(temp_path, path) != nil {
		_ = os.remove(temp_path)
		return
	}
	c.changed = false
}

// Frees everything the cache owns and leaves it empty.
cache_destroy :: proc(c: ^Probe_Cache) {
	allocator := c.entries.allocator
	for filename in c.entries {delete(filename, allocator)}
	delete(c.entries)
	delete(c.dir, allocator)
	c^ = {}
}

/*
The cached duration of `filename` while it still has this size and modified time; 0 for a remembered
failed probe. `ok` is false when the cache knows nothing about the file as it is now.
*/
cache_get :: proc(c: ^Probe_Cache, filename: string, size, modified_ms: i64) -> (secs: f64, ok: bool) {
	entry, found := c.entries[filename]
	if !found || entry.size != size || entry.modified_ms != modified_ms {return 0, false}
	return entry.duration_secs, true
}

// Remembers `secs` (0 for a failed probe) as the duration of `filename` at this size and modified time,
// replacing whatever the cache knew about the file.
cache_put :: proc(c: ^Probe_Cache, filename: string, size, modified_ms: i64, secs: f64) {
	cache_store(c, filename, {size = size, modified_ms = modified_ms, duration_secs = secs})
	c.changed = true
}

/*
The container duration ffprobe reports for `path`. Fails when ffprobe cannot be run, exits non-zero,
runs past PROBE_TIMEOUT, or prints anything but a finite positive number (an MKV without a duration
prints "N/A"). Scratch comes from context.allocator and is freed before it returns.
*/
probe_duration :: proc(path: string) -> (secs: f64, ok: bool) {
	argv := []string {
		"ffprobe",
		"-v",
		"error",
		"-show_entries",
		"format=duration",
		"-of",
		"default=noprint_wrappers=1:nokey=1",
		path,
	}
	result, err := process.run(argv, {timeout = PROBE_TIMEOUT}, context.allocator)
	if err != .None {return 0, false}
	defer {
		delete(result.stdout)
		delete(result.stderr)
	}
	if result.exit_code != 0 || result.timed_out {return 0, false}
	secs, ok = strconv.parse_f64(strings.trim_space(result.stdout))
	if !ok || math.is_nan(secs) || math.is_inf(secs) || secs <= 0 {return 0, false}
	return secs, true
}

// A finished segment's duration from the cache, probing and caching it on a miss; 0 when the probe
// failed.
@(private)
cache_get_or_probe :: proc(c: ^Probe_Cache, segment: Segment) -> f64 {
	if secs, ok := cache_get(c, segment.filename, segment.size, segment.modified_ms); ok {return secs}
	secs, _ := probe_duration(segment.path)
	cache_put(c, segment.filename, segment.size, segment.modified_ms, secs)
	return secs
}

// Records the folder a scan listed, which cache_save checks entries against.
@(private)
cache_set_dir :: proc(c: ^Probe_Cache, dir: string) {
	if c.dir == dir {return}
	allocator := cache_allocator(c)
	delete(c.dir, allocator)
	c.dir = strings.clone(dir, allocator)
}

// Sets an entry without marking the cache changed, cloning the key for a file it did not know. Out of
// memory, the entry is simply not remembered.
@(private)
cache_store :: proc(c: ^Probe_Cache, filename: string, entry: Probe_Entry) {
	allocator := cache_allocator(c)
	key_ptr, value_ptr, just_inserted, err := map_entry(&c.entries, filename)
	if err != nil {return}
	if just_inserted {key_ptr^ = strings.clone(filename, allocator)}
	value_ptr^ = entry
}

// The allocator the cache's memory comes from, fixed to context.allocator on first use.
@(private)
cache_allocator :: proc(c: ^Probe_Cache) -> runtime.Allocator {
	if c.entries.allocator.procedure == nil {c.entries = make(map[string]Probe_Entry, context.allocator)}
	return c.entries.allocator
}
