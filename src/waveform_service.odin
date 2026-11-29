package main

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "clipmos:buffer"
import "clipmos:waveform"
import "cosmos:host"

// How often waveform_poll drops the footage analysis of segments that left the buffer.
WAVEFORM_PRUNE_MS :: 30_000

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

/*
The audio peaks the editor timeline draws, analysed on a worker thread as they are first asked for: whole
audio files (keys owned), and buffer footage in chunks per segment file (keys and footage owned). `runs`
and `batch` are scratch kept between calls so asking every frame allocates nothing.
*/
Waveform_Service :: struct {
	worker:    ^Waveform_Worker,
	files:     map[string]Waveform_File,
	footage:   map[string]^waveform.Footage,
	runs:      [dynamic]waveform.Run,
	batch:     [dynamic]Waveform_Result,
	pruned_ms: i64,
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
}

// What a request came to: its buckets (owned) and, for a whole file, how long it lasts.
Waveform_Result :: struct {
	request: Waveform_Request,
	buckets: []u8,
	secs:    f64,
	status:  waveform.Decode_Status,
}

/*
The worker thread: a queue guarded by `mutex`, taken newest first so what the timeline shows now is
decoded before what it showed a moment ago, and the inbox results go back through. `cancel` kills the
running ffmpeg when the service is destroyed.
*/
Waveform_Worker :: struct {
	thread: ^thread.Thread,
	mutex:  sync.Mutex,
	cond:   sync.Cond,
	queue:  [dynamic]Waveform_Request,
	stop:   bool,
	cancel: bool,
	inbox:  host.Inbox(Waveform_Result),
}

// Starts the worker thread. Without it audio files show flat and footage silent.
waveform_init :: proc(a: ^App) {
	s := &a.waveforms
	s.files = make(map[string]Waveform_File)
	s.footage = make(map[string]^waveform.Footage)
	s.runs = make([dynamic]waveform.Run)
	s.batch = make([dynamic]Waveform_Result)
	w := new(Waveform_Worker)
	w.queue = make([dynamic]Waveform_Request)
	host.inbox_init(&w.inbox, host.waker_platform(&a.desktop))
	w.thread = thread.create(waveform_run)
	if w.thread == nil {
		waveform_worker_free(w)
		return
	}
	w.thread.data = w
	w.thread.init_context = context
	thread.start(w.thread)
	s.worker = w
}

// Kills the running ffmpeg, joins the worker and frees everything.
waveform_destroy :: proc(a: ^App) {
	s := &a.waveforms
	if w := s.worker; w != nil {
		sync.atomic_store(&w.cancel, true)
		sync.mutex_lock(&w.mutex)
		w.stop = true
		sync.cond_signal(&w.cond)
		sync.mutex_unlock(&w.mutex)
		thread.join(w.thread)
		thread.destroy(w.thread)
		waveform_worker_free(w)
	}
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

// Takes the worker's results into the caches, redrawing when any arrived, and now and then drops the
// footage of segments that left the buffer. Returns the audio files whose durations became known, in the
// temp allocator.
waveform_poll :: proc(a: ^App) -> []Waveform_Duration {
	s := &a.waveforms
	now := services_now_ms(a)
	if now - s.pruned_ms >= WAVEFORM_PRUNE_MS {
		s.pruned_ms = now
		waveform_prune(s, services_segments(a))
	}
	w := s.worker
	if w == nil || !host.inbox_pending(&w.inbox) {return nil}
	_ = host.inbox_take(&w.inbox, &s.batch)
	a.dirty = true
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
		at := (f64(segment.start_ms) - from_ms) / 1000
		secs := f64(segment.end_ms - segment.start_ms) / 1000
		if at >= to || at + secs <= 0 {continue}
		f := waveform_footage(s, segment.path)
		clear(&s.runs)
		waveform.footage_plan(f, 0, to, at, secs, now, &s.runs)
		waveform_submit_runs(s, segment.path, segment.is_active)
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
	request := Waveform_Request {
		path = strings.clone(path),
	}
	sync.mutex_lock(&s.worker.mutex)
	append(&s.worker.queue, request)
	sync.cond_signal(&s.worker.cond)
	sync.mutex_unlock(&s.worker.mutex)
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

// Hands the worker one request per run in `s.runs`, for the segment file at `path`.
@(private = "file")
waveform_submit_runs :: proc(s: ^Waveform_Service, path: string, active: bool) {
	if len(s.runs) == 0 {return}
	w := s.worker
	sync.mutex_lock(&w.mutex)
	for run in s.runs {
		append(&w.queue, Waveform_Request{path = strings.clone(path), footage = true, run = run, active = active})
	}
	sync.cond_signal(&w.cond)
	sync.mutex_unlock(&w.mutex)
}

/*
Stores one result; true when it made a whole file's duration known. A whole file's buckets move into its
peaks. A footage run is final once OBS no longer writes its segment; a failed run of a finished segment
counts as silence, since decoding it again would fail again, while one of the segment OBS is writing is
tried again later.
*/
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
	f, ok := s.footage[request.path]
	if !ok {return false}
	switch {
	case result.status == .Ok:
		waveform.footage_store(f, request.run, result.buckets, !request.active, now_ms)
	case result.status == .Failed && !request.active:
		waveform.footage_store(f, request.run, nil, true, now_ms)
	case:
		waveform.footage_fail(f, request.run, now_ms)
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

// The worker thread: decodes one queued request at a time, newest first, until told to stop.
@(private = "file")
waveform_run :: proc(t: ^thread.Thread) {
	w := (^Waveform_Worker)(t.data)
	// The worker gets its own scratch arena so it never shares the UI thread's temp allocator.
	temp: runtime.Default_Temp_Allocator
	runtime.default_temp_allocator_init(&temp, 4 * runtime.Kilobyte, runtime.heap_allocator())
	defer runtime.default_temp_allocator_destroy(&temp)
	context.temp_allocator = runtime.default_temp_allocator(&temp)

	for {
		sync.mutex_lock(&w.mutex)
		for len(w.queue) == 0 && !w.stop {sync.cond_wait(&w.cond, &w.mutex)}
		if w.stop {
			sync.mutex_unlock(&w.mutex)
			return
		}
		request := pop(&w.queue)
		sync.mutex_unlock(&w.mutex)

		start, length: f64
		if request.footage {start, length = waveform.run_span(request.run)}
		result := Waveform_Result {
			request = request,
		}
		result.buckets, result.secs, result.status = waveform.decode(request.path, start, length, &w.cancel)
		if host.inbox_push(&w.inbox, result) != nil {waveform_result_destroy(&result)}
		free_all(context.temp_allocator)
	}
}

@(private = "file")
waveform_result_destroy :: proc(result: ^Waveform_Result) {
	delete(result.request.path)
	delete(result.buckets)
	result^ = {}
}

@(private = "file")
waveform_worker_free :: proc(w: ^Waveform_Worker) {
	for request in w.queue {delete(request.path)}
	delete(w.queue)
	host.inbox_destroy(&w.inbox, waveform_result_destroy)
	free(w)
}
