package main

import "core:math"
import "core:slice"
import "core:strings"
import "clipmos:buffer"
import "clipmos:process"
import "clipmos:waveform"
import "cosmos:host"

// Where an audio file's analysis stands.
Waveform_File_State :: enum {
	Pending,
	Ready,
	// ffmpeg could not decode it; its columns are flat.
	Failed,
}

// An audio file's analysis: its peaks and exact duration once `state` is Ready.
Waveform_File :: struct {
	state: Waveform_File_State,
	peaks: waveform.Peaks,
	secs:  f64,
}

Waveform_Worker :: Worker(Waveform_Request, Waveform_Result)

/*
The audio peaks the editor timeline draws, analysed on a worker thread as they are first asked for: whole
audio files (keys owned), and buffer footage in chunks per segment file (keys and footage owned). The
worker takes the newest request first, so what the timeline shows now is decoded before what it showed a
moment ago. `runs` and `batch` are scratch kept between calls so asking every frame allocates nothing;
`pruned_scan_ms` is the snapshot the footage was last pruned against; ffmpeg runs as `tools` resolve it.
*/
Waveform_Service :: struct {
	worker:         ^Waveform_Worker,
	tools:          ^process.Tools,
	files:          map[string]Waveform_File,
	footage:        map[string]^waveform.Footage,
	runs:           [dynamic]waveform.Run,
	batch:          [dynamic]Waveform_Result,
	pruned_scan_ms: i64,
}

/*
One ffmpeg run for the worker: a whole audio file, or one run of chunks of a segment file, which OBS was
still writing (`active`) when it was asked for. `path` is owned.
*/
Waveform_Request :: struct {
	path:    string,
	footage: bool,
	run:     waveform.Run,
	active:  bool,
	tools:   ^process.Tools,
}

// What a request came to: its buckets (owned) and, for a whole file, how long it lasts.
Waveform_Result :: struct {
	request: Waveform_Request,
	buckets: []u8,
	secs:    f64,
	status:  waveform.Decode_Status,
}

// Starts the worker thread. Without it audio files show flat and footage silent.
waveform_init :: proc(a: ^App) {
	s := &a.waveforms
	s.tools = &a.tools
	s.files = make(map[string]Waveform_File)
	s.footage = make(map[string]^waveform.Footage)
	s.runs = make([dynamic]waveform.Run)
	s.batch = make([dynamic]Waveform_Result)
	s.worker = worker_create(
		Waveform_Request,
		Waveform_Result,
		waveform_run,
		waveform_request_destroy,
		waveform_result_destroy,
		.Lifo,
		host.waker_platform(&a.desktop),
	)
}

// Kills the running ffmpeg, joins the worker and frees everything.
waveform_destroy :: proc(a: ^App) {
	s := &a.waveforms
	worker_destroy(s.worker)
	for path, &file in s.files {
		delete(path)
		waveform.peaks_destroy(&file.peaks)
	}
	delete(s.files)
	for path, f in s.footage {
		delete(path)
		waveform.footage_destroy(f)
		free(f)
	}
	delete(s.footage)
	delete(s.runs)
	for &result in s.batch {waveform_result_destroy(&result)}
	delete(s.batch)
	s^ = {}
}

// An audio file whose duration its analysis just found; `path` is frame scratch.
Waveform_Duration :: struct {
	path: string,
	secs: f64,
}

// Drops the footage of segments that left the buffer when a new snapshot arrives, and takes the worker's
// results into the caches, redrawing when any arrived. Returns the audio files whose durations became known,
// in the temp allocator.
waveform_poll :: proc(a: ^App) -> []Waveform_Duration {
	s := &a.waveforms
	if snapshot := services_snapshot(a); snapshot != nil && snapshot.scanned_ms != s.pruned_scan_ms {
		s.pruned_scan_ms = snapshot.scanned_ms
		waveform_prune(s, services_segments(a))
	}
	if s.worker == nil || !worker_take(s.worker, &s.batch) {return nil}
	a.dirty = true
	now := services_now_ms(a)
	learned := make([dynamic]Waveform_Duration, 0, len(s.batch), context.temp_allocator)
	for &result in s.batch {
		if waveform_apply(s, &result, now) {
			path := strings.clone(result.request.path, context.temp_allocator)
			append(&learned, Waveform_Duration{path = path, secs = result.secs})
		}
		waveform_result_destroy(&result)
	}
	clear(&s.batch)
	return learned[:]
}

/*
Fills out[i] with the loudest peak (0..1, linear full scale) of column i, the columns splitting
[from_secs, to_secs) of the audio file at `path` evenly: 0 outside the file, -1 everywhere until it is
analysed, and 0 everywhere when it cannot be. Asks for the file's analysis on first use.
*/
waveform_file_columns :: proc(a: ^App, path: string, from_secs, to_secs: f64, out: []f32) {
	file := waveform_file(&a.waveforms, path)
	switch file.state {
	case .Pending:
		slice.fill(out, -1)
	case .Failed:
		slice.fill(out, 0)
	case .Ready:
		waveform.file_columns(out, from_secs, to_secs, file.peaks)
	}
}

/*
Fills out[i] with the loudest peak of column i, the columns splitting the buffer footage between the
Unix times from_ms and to_ms evenly: 0 where there is no footage, -1 where it is not analysed yet. Asks
for the chunks the range shows that are not analysed and not on their way.
*/
waveform_footage_columns :: proc(a: ^App, from_ms, to_ms: f64, out: []f32) {
	s := &a.waveforms
	slice.fill(out, 0)
	if len(out) == 0 || to_ms <= from_ms || s.worker == nil {return}
	now := services_now_ms(a)
	to := (to_ms - from_ms) / 1000
	segments := services_segments(a)
	// Every unknown span is marked before any peak is folded in, so a column shared by two segments shows
	// the analysed one.
	for segment in segments {
		view_from, view_to := i64(math.floor(from_ms)), i64(math.ceil(to_ms))
		if _, _, shown := buffer.overlap(segment, view_from, view_to, 0); !shown {continue}
		at := (f64(segment.start_ms) - from_ms) / 1000
		secs := f64(segment.end_ms - segment.start_ms) / 1000
		f := waveform_footage(s, segment.path)
		clear(&s.runs)
		waveform.footage_plan(f, 0, to, at, secs, now, &s.runs)
		for run in s.runs {
			worker_submit(
				s.worker,
				Waveform_Request {
					path = strings.clone(segment.path),
					footage = true,
					run = run,
					active = segment.is_active,
					tools = s.tools,
				},
			)
		}
		waveform.footage_mark_unknown(out, 0, to, at, secs, f)
	}
	for segment in segments {
		f, ok := s.footage[segment.path]
		if !ok {continue}
		waveform.footage_fold(out, 0, to, (f64(segment.start_ms) - from_ms) / 1000, f)
	}
}

// The duration of the audio file at `path`, once analysed; asks for its analysis on first use.
waveform_file_secs :: proc(a: ^App, path: string) -> (secs: f64, ok: bool) {
	file := waveform_file(&a.waveforms, path)
	return file.secs, file.state == .Ready
}

// The analysis of the audio file at `path`, asking the worker for it the first time; Failed when there is
// no worker.
@(private = "file")
waveform_file :: proc(s: ^Waveform_Service, path: string) -> ^Waveform_File {
	if file, ok := &s.files[path]; ok {return file}
	key := strings.clone(path)
	s.files[key] = {}
	file := &s.files[key]
	if s.worker == nil {
		file.state = .Failed
		return file
	}
	worker_submit(s.worker, Waveform_Request{path = strings.clone(path), tools = s.tools})
	return file
}

// The chunk cache of the segment file at `path`, made empty the first time.
@(private = "file")
waveform_footage :: proc(s: ^Waveform_Service, path: string) -> ^waveform.Footage {
	if f, ok := s.footage[path]; ok {return f}
	f := new(waveform.Footage)
	s.footage[strings.clone(path)] = f
	return f
}

// Stores one result; true when it made a whole file's duration known. A whole file's buckets move into its
// peaks, and a footage run ends in its chunks.
@(private = "file")
waveform_apply :: proc(s: ^Waveform_Service, result: ^Waveform_Result, now_ms: i64) -> (learned: bool) {
	request := result.request
	if !request.footage {
		file, ok := &s.files[request.path]
		if !ok {return false}
		switch result.status {
		case .Ok:
			file.peaks = waveform.peaks_make(result.buckets)
			result.buckets = nil
			file.secs = result.secs
			file.state = .Ready
			return true
		case .Failed:
			file.state = .Failed
		case .Cancelled:
		}
		return false
	}
	if f, ok := s.footage[request.path]; ok {
		waveform.footage_finish(f, request.run, result.buckets, result.status, request.active, now_ms)
	}
	return false
}

// Drops the chunk caches of segment files no longer among `segments`; results still on their way for
// them are ignored.
@(private = "file")
waveform_prune :: proc(s: ^Waveform_Service, segments: []buffer.Segment) {
	stale := make([dynamic]string, context.temp_allocator)
	outer: for path in s.footage {
		for segment in segments {
			if segment.path == path {continue outer}
		}
		append(&stale, path)
	}
	for path in stale {
		key, f := delete_key(&s.footage, path)
		waveform.footage_destroy(f)
		free(f)
		delete(key)
	}
}

// Decodes one request on the worker thread.
@(private = "file")
waveform_run :: proc(w: ^Waveform_Worker, request: ^Waveform_Request) {
	start, length: f64
	if request.footage {start, length = waveform.run_span(request.run)}
	result := Waveform_Result {
		request = request^,
	}
	result.buckets, result.secs, result.status = waveform.decode(
		request.tools,
		request.path,
		start,
		length,
		&w.cancel,
	)
	// The result takes the path over.
	request^ = {}
	worker_post(w, result)
}

@(private = "file")
waveform_request_destroy :: proc(request: ^Waveform_Request) {
	delete(request.path)
	request^ = {}
}

@(private = "file")
waveform_result_destroy :: proc(result: ^Waveform_Result) {
	delete(result.request.path)
	delete(result.buckets)
	result^ = {}
}
