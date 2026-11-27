package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "clipmos:audiolib"
import "clipmos:buffer"
import "clipmos:export"
import "clipmos:montage"
import "clipmos:process"
import "clipmos:share"
import "cosmos:host"
import "cosmos:platform"

// How long an export waits for OBS to finalize the segment it needs before it gives up.
JOBS_FINALIZE_TIMEOUT_MS :: 20_000
// Progress closer than this to the last reported fraction is not posted, so ffmpeg's line rate does not
// flood the UI inbox.
JOBS_PROGRESS_STEP :: 0.005
JOBS_FINALIZING_STAGE :: "Finalizing recording..."
// How long a copy for the clipboard is kept once a newer copy is made; a paste still uploading it keeps its
// own handle, and every copy goes when Clipmos next starts.
JOBS_COPY_KEEP :: time.Hour

// Where an export goes: a new file in the clips folder, or a temporary copy put on the clipboard.
Export_Target :: enum {
	Save,
	Copy,
}

Job_Kind :: enum {
	None,
	Export_Clip,
	Export_Montage,
	Youtube_Import,
	// Downloading yt-dlp into the tools folder, and its self-update there.
	Ytdlp_Install,
	Ytdlp_Update,
}

/*
The one long job that may run at a time (an export, a YouTube import, or a yt-dlp download or update).
`busy` covers the wait for OBS to finalize a segment too; `fraction` (0..1) and `stage` (owned) report
progress; `cancel` is set by jobs_cancel; `target` is where a running export goes. The worker thread and
its queue live behind `worker`.
*/
Jobs :: struct {
	busy:               bool,
	kind:               Job_Kind,
	target:             Export_Target,
	fraction:           f64,
	stage:              string,
	cancel:             bool,
	worker:             ^Jobs_Worker,
	// The export waiting for its range to leave the segment OBS is still recording, since when, and
	// the scan time of the snapshot it was asked against.
	waiting:            bool,
	plan:               Jobs_Plan,
	wait_since_ms:      i64,
	wait_after_scan_ms: i64,
	batch:              [dynamic]Jobs_Message,
}

/*
What an export needs from the UI, captured when the user asks for it, so edits made while it waits for
OBS do not change what is exported. Strings, parts and audio clips (with their paths) are owned. It is
compressed at `compression`; a copy goes to the clipboard folder and must fit `limit_bytes` (0 = any
size).
*/
Jobs_Plan :: struct {
	kind:        Job_Kind,
	target:      Export_Target,
	parts:       [dynamic]export.Part,
	audio:       [dynamic]export.Audio_Clip,
	title:       string,
	clips_dir:   string,
	limit_bytes: i64,
	compression: export.Compression,
}

// A job handed to the worker; it owns everything in it.
Jobs_Request :: struct {
	plan:    Jobs_Plan,
	// The buffer segments at launch (a deep copy), for exports.
	summary: buffer.Summary,
	// The audio library folder and the URL, for YouTube imports; the tools folder yt-dlp lives in, for
	// yt-dlp installs and updates.
	dir:     string,
	url:     string,
}

Jobs_Progress :: struct {
	fraction: f64,
	stage:    string,
}

// A finished job: `message` is the error text, `filename` the saved clip or library item name, and `path`
// and `size` the exported file.
Jobs_Done :: struct {
	kind:      Job_Kind,
	target:    Export_Target,
	ok:        bool,
	cancelled: bool,
	message:   string,
	filename:  string,
	path:      string,
	size:      i64,
}

Jobs_Message :: union {
	Jobs_Progress,
	Jobs_Done,
}

// The worker thread: a queue guarded by `mutex`, and the inbox its progress and results go back through.
Jobs_Worker :: struct {
	thread:        ^thread.Thread,
	mutex:         sync.Mutex,
	cond:          sync.Cond,
	queue:         [dynamic]Jobs_Request,
	stop:          bool,
	// Read by the export / yt-dlp runner on the worker thread; set from the UI thread.
	cancel:        bool,
	inbox:         host.Inbox(Jobs_Message),
	last_fraction: f64,
	last_stage:    string,
}

// Starts the worker thread, and deletes the copies an earlier run left for the clipboard. Without the
// worker every job reports that it could not start.
jobs_init :: proc(a: ^App) {
	j := &a.jobs
	j.batch = make([dynamic]Jobs_Message)
	share.prune(a.paths.clipboard_dir, time.now())
	w := new(Jobs_Worker)
	w.queue = make([dynamic]Jobs_Request)
	host.inbox_init(&w.inbox, host.waker_platform(&a.desktop))
	w.thread = thread.create(jobs_run)
	if w.thread == nil {
		jobs_worker_free(w)
		return
	}
	w.thread.data = w
	w.thread.init_context = context
	thread.start(w.thread)
	j.worker = w
}

// Cancels a running job, joins the worker and frees everything.
jobs_destroy :: proc(a: ^App) {
	j := &a.jobs
	if w := j.worker; w != nil {
		sync.atomic_store(&w.cancel, true)
		sync.mutex_lock(&w.mutex)
		w.stop = true
		sync.cond_signal(&w.cond)
		sync.mutex_unlock(&w.mutex)
		thread.join(w.thread)
		thread.destroy(w.thread)
		jobs_worker_free(w)
	}
	for &m in j.batch {jobs_message_destroy(&m)}
	delete(j.batch)
	jobs_plan_destroy(&j.plan)
	delete(j.stage)
	j^ = {}
}

/*
Takes the worker's progress and results, and starts a waiting export once a newer snapshot shows its
range no longer touches the segment OBS is recording (or fails it after 20 s).
*/
jobs_poll :: proc(a: ^App) {
	j := &a.jobs
	if j.waiting {
		now := services_now_ms(a)
		if a.has_snapshot && a.snapshot.scanned_ms > j.wait_after_scan_ms &&
		   !jobs_touches_active(j.plan.parts[:], services_segments(a), now) {
			j.waiting = false
			jobs_launch(a)
		} else if now - j.wait_since_ms > JOBS_FINALIZE_TIMEOUT_MS {
			j.waiting = false
			verb := jobs_verb(j.plan.target)
			jobs_plan_destroy(&j.plan)
			jobs_finish(a)
			notify(a, .Error, fmt.tprintf("%s failed: OBS did not finish the recording segment in time", verb))
		}
	}
	w := j.worker
	if w == nil || !host.inbox_pending(&w.inbox) {return}
	_ = host.inbox_take(&w.inbox, &j.batch)
	a.dirty = true
	for &m in j.batch {
		switch &v in m {
		case Jobs_Progress:
			j.fraction = v.fraction
			jobs_set_stage(a, v.stage)
		case Jobs_Done:
			jobs_done(a, v)
		}
		jobs_message_destroy(&m)
	}
	clear(&j.batch)
}

// Saves, or copies to the clipboard, the Buffer's clip range (E19) at `compression`, named by the time it is
// saved.
jobs_export_clip :: proc(a: ^App, target: Export_Target, compression: export.Compression) {
	if a.jobs.busy {return}
	if !range_valid(a) {
		notify(a, .Info, "Set Start clip & End clip first")
		return
	}
	plan := jobs_plan_make(a, .Export_Clip, target, "", compression)
	append(&plan.parts, jobs_clip_part(a))
	jobs_start(a, plan)
}

// Saves, or copies to the clipboard, the Editor's clips under its title at `compression`, with its audio
// tracks; clips whose footage left the buffer are skipped.
jobs_export_editor :: proc(a: ^App, target: Export_Target, compression: export.Compression) {
	if a.jobs.busy {return}
	if len(a.montage.parts) == 0 {
		notify(a, .Info, "Add clips to the Editor first")
		return
	}
	covered, skipped := jobs_editor_covered(a)
	if skipped == len(a.montage.parts) {
		verb := jobs_verb(target)
		notify(a, .Error, fmt.tprintf("%s failed: the Editor's footage is no longer in the buffer", verb))
		return
	}
	if skipped > 0 {
		notify(a, .Info, fmt.tprintf("Skipping %d Editor clip(s): footage pruned", skipped))
	}
	plan := jobs_plan_make(a, .Export_Montage, target, a.montage.title, compression)
	plan.parts = montage.to_export_parts(a.montage, covered)
	plan.audio = montage.to_export_audio(a.montage, covered)
	for &clip in plan.audio {clip.path = strings.clone(clip.path)}
	jobs_start(a, plan)
}

// What an export starts from: the Buffer's clip range or the Editor's clips.
Export_Source :: enum {
	Clip,
	Editor,
}

// The bytes an export of `source` to `target` is expected to come out at, per compression (estimate_size),
// within the copy limit for a copy; zeros when there is nothing to export.
jobs_export_sizes :: proc(
	a: ^App,
	source: Export_Source,
	target: Export_Target,
) -> (
	sizes: [export.Compression]i64,
) {
	req := export.Montage_Request {
		segments = services_segments(a),
	}
	clip := [1]export.Part{jobs_clip_part(a)}
	switch source {
	case .Clip:
		if !range_valid(a) {return}
		req.parts = clip[:]
	case .Editor:
		covered, _ := jobs_editor_covered(a)
		req.parts = montage.to_export_parts(a.montage, covered, context.temp_allocator)[:]
	}
	limit := jobs_copy_limit(a) if target == .Copy else 0
	for c in export.Compression {sizes[c] = export.estimate_size(req, c, limit)}
	return
}

// The Buffer's clip range as an export part.
@(private = "file")
jobs_clip_part :: proc(a: ^App) -> export.Part {
	return {start_ms = a.buf.in_ms, end_ms = a.buf.out_ms, speed = 1, volume = 1}
}

// Which of the Editor's clips still have their footage in the buffer, temp-allocated, and how many do not.
@(private = "file")
jobs_editor_covered :: proc(a: ^App) -> (covered: []bool, skipped: int) {
	segments := services_segments(a)
	covered = make([]bool, len(a.montage.parts), context.temp_allocator)
	for part, i in a.montage.parts {
		covered[i] = montage.part_covered(part, segments)
		if !covered[i] {skipped += 1}
	}
	return
}

// The most bytes a copy for the clipboard may take.
@(private = "file")
jobs_copy_limit :: proc(a: ^App) -> i64 {
	return i64(a.config.copy_limit_mb) * 1_000_000
}

// A plan of `kind` for `target` at `compression`: into the clipboard folder within the copy limit, or into
// the clips folder.
@(private = "file")
jobs_plan_make :: proc(
	a: ^App,
	kind: Job_Kind,
	target: Export_Target,
	title: string,
	compression: export.Compression,
) -> Jobs_Plan {
	plan := Jobs_Plan {
		kind        = kind,
		target      = target,
		clips_dir   = strings.clone(target == .Copy ? a.paths.clipboard_dir : a.config.clips_dir),
		title       = strings.clone(title),
		compression = compression,
	}
	if target == .Copy {plan.limit_bytes = jobs_copy_limit(a)}
	return plan
}

// Starts the export `plan`, which the jobs take over. One reaching into the segment OBS is still writing
// first asks the recorder to split, then waits in jobs_poll for the finalized file.
@(private = "file")
jobs_start :: proc(a: ^App, plan: Jobs_Plan) {
	j := &a.jobs
	j.plan = plan
	j.busy = true
	j.kind = plan.kind
	j.target = plan.target
	j.fraction = 0
	j.cancel = false
	now := services_now_ms(a)
	if a.recorder_running && jobs_touches_active(plan.parts[:], services_segments(a), now) {
		j.waiting = true
		j.wait_since_ms = now
		j.wait_after_scan_ms = a.has_snapshot ? a.snapshot.scanned_ms : 0
		jobs_set_stage(a, JOBS_FINALIZING_STAGE)
		services_split_now(a)
		return
	}
	jobs_launch(a)
}

// Downloads a YouTube track's audio into the library on the worker.
jobs_import_youtube :: proc(a: ^App, url: string) {
	j := &a.jobs
	trimmed := strings.trim_space(url)
	if trimmed == "" {
		notify(a, .Info, "Paste a YouTube URL first")
		return
	}
	if j.busy {return}
	j.busy = true
	j.kind = .Youtube_Import
	j.fraction = 0
	j.cancel = false
	jobs_set_stage(a, "Downloading...")
	jobs_submit(
		a,
		Jobs_Request {
			plan = Jobs_Plan{kind = .Youtube_Import},
			dir = strings.clone(a.paths.audio_cache_dir),
			url = strings.clone(trimmed),
		},
	)
}

// Downloads yt-dlp into `bin_dir`, the tools folder, on the worker; when it succeeds the tools are
// resolved again so imports run it.
jobs_install_ytdlp :: proc(a: ^App, bin_dir: string) {
	jobs_start_ytdlp(a, .Ytdlp_Install, bin_dir, "Downloading yt-dlp...")
}

// Runs `yt-dlp -U` on the copy in `bin_dir`, the tools folder, on the worker.
jobs_update_ytdlp :: proc(a: ^App, bin_dir: string) {
	jobs_start_ytdlp(a, .Ytdlp_Update, bin_dir, "Updating yt-dlp...")
}

// Cancels the running job: a waiting export stops at once, a running one when ffmpeg / yt-dlp is killed.
jobs_cancel :: proc(a: ^App) {
	j := &a.jobs
	if !j.busy {return}
	j.cancel = true
	if j.waiting {
		j.waiting = false
		verb := jobs_verb(j.plan.target)
		jobs_plan_destroy(&j.plan)
		jobs_finish(a)
		notify(a, .Info, fmt.tprintf("%s cancelled", verb))
		return
	}
	if j.worker != nil {sync.atomic_store(&j.worker.cancel, true)}
}

jobs_busy :: proc(a: ^App) -> bool {
	return a.jobs.busy
}

// Hands the captured plan with a copy of the current segments to the worker.
@(private = "file")
jobs_launch :: proc(a: ^App) {
	j := &a.jobs
	request := Jobs_Request {
		plan = j.plan,
	}
	j.plan = {}
	if a.has_snapshot {request.summary = buffer.summary_clone(a.snapshot.buffer)}
	verb := request.plan.target == .Copy ? "Copying" : "Exporting"
	jobs_set_stage(a, fmt.tprintf("%s clip", verb) if request.plan.kind == .Export_Clip else verb)
	jobs_submit(a, request)
}

@(private = "file")
jobs_submit :: proc(a: ^App, request: Jobs_Request) {
	request := request
	w := a.jobs.worker
	if w == nil {
		jobs_request_destroy(&request)
		jobs_finish(a)
		notify(a, .Error, "Could not start the background worker")
		return
	}
	sync.atomic_store(&w.cancel, false)
	sync.mutex_lock(&w.mutex)
	append(&w.queue, request)
	sync.cond_signal(&w.cond)
	sync.mutex_unlock(&w.mutex)
}

@(private = "file")
jobs_start_ytdlp :: proc(a: ^App, kind: Job_Kind, bin_dir, stage: string) {
	j := &a.jobs
	if j.busy {return}
	j.busy = true
	j.kind = kind
	j.fraction = 0
	j.cancel = false
	jobs_set_stage(a, stage)
	jobs_submit(a, Jobs_Request{plan = Jobs_Plan{kind = kind}, dir = strings.clone(bin_dir)})
}

// Applies a finished job: toasts per spec, and after a saved export shows the Clips tab with the new file;
// a finished copy goes on the clipboard.
@(private = "file")
jobs_done :: proc(a: ^App, done: Jobs_Done) {
	jobs_finish(a)
	switch done.kind {
	case .Export_Clip, .Export_Montage:
		switch {
		case done.target == .Copy:
			jobs_copied(a, done)
		case done.ok:
			notify(a, .Success, fmt.tprintf("Saved: %s", done.filename))
			a.buf.sidebar_tab = .Clips
			services_refresh(a)
		case done.cancelled:
			notify(a, .Info, done.message)
		case:
			notify(a, .Error, fmt.tprintf("Export failed: %s", done.message))
		}
	case .Youtube_Import:
		if done.ok {
			audiolib.items_destroy(&a.library)
			a.library = audiolib.list(a.paths.audio_cache_dir)
			notify(a, .Success, fmt.tprintf("Saved to Audio Library: %s", done.filename))
		} else {
			notify(a, done.cancelled ? Notice_Kind.Info : Notice_Kind.Error, done.message)
			if !done.cancelled {library_youtube_failed(a)}
		}
	case .Ytdlp_Install:
		if done.ok {
			process.tool_refresh()
			notify(a, .Success, "yt-dlp is ready")
		} else {
			notify(a, done.cancelled ? Notice_Kind.Info : Notice_Kind.Error, done.message)
		}
	case .Ytdlp_Update:
		kind := Notice_Kind.Success
		if !done.ok {kind = done.cancelled ? Notice_Kind.Info : Notice_Kind.Error}
		notify(a, kind, done.message)
	case .None:
	}
}

/*
Puts a finished copy on the clipboard as a file, so a paste in a chat app attaches it, and deletes the
copies made more than JOBS_COPY_KEEP ago. A copy the clipboard does not take is deleted at once.
*/
@(private = "file")
jobs_copied :: proc(a: ^App, done: Jobs_Done) {
	switch {
	case done.ok:
		share.prune(a.paths.clipboard_dir, time.time_add(time.now(), -JOBS_COPY_KEEP))
		owner := platform.window_native_handle(&a.desktop, a.window)
		if !share.set_clipboard_files(owner, {done.path}) {
			_ = os.remove(done.path)
			notify(a, .Error, "Copy failed: Windows did not take the file onto the clipboard")
			return
		}
		megabytes := f64(done.size) / 1_000_000
		notify(a, .Success, fmt.tprintf("Copied to clipboard: %s (%.1f MB)", done.filename, megabytes))
	case done.cancelled:
		notify(a, .Info, "Copy cancelled")
	case:
		notify(a, .Error, fmt.tprintf("Copy failed: %s", done.message))
	}
}

// "Copy" or "Export", for the messages about an export to `target`.
@(private = "file")
jobs_verb :: proc(target: Export_Target) -> string {
	return target == .Copy ? "Copy" : "Export"
}

// Marks the jobs idle.
@(private = "file")
jobs_finish :: proc(a: ^App) {
	j := &a.jobs
	j.busy = false
	j.kind = .None
	j.fraction = 0
	j.cancel = false
	jobs_set_stage(a, "")
}

@(private = "file")
jobs_set_stage :: proc(a: ^App, stage: string) {
	if a.jobs.stage == stage {return}
	delete(a.jobs.stage)
	a.jobs.stage = strings.clone(stage)
}

/*
Whether any part overlaps the segment OBS is still writing; that segment's end follows the wall clock,
since the last scan only knows how far it had grown then.
*/
@(private = "file")
jobs_touches_active :: proc(parts: []export.Part, segments: []buffer.Segment, now_ms: i64) -> bool {
	for segment in segments {
		if !segment.is_active {continue}
		end := max(segment.end_ms, now_ms)
		for part in parts {
			if part.end_ms > segment.start_ms && part.start_ms < end {return true}
		}
	}
	return false
}

// The worker thread: runs one queued request at a time until told to stop.
@(private = "file")
jobs_run :: proc(t: ^thread.Thread) {
	w := (^Jobs_Worker)(t.data)
	// The worker gets its own scratch arena so it never shares the UI thread's temp allocator.
	temp: runtime.Default_Temp_Allocator
	runtime.default_temp_allocator_init(&temp, 64 * runtime.Kilobyte, runtime.heap_allocator())
	defer runtime.default_temp_allocator_destroy(&temp)
	context.temp_allocator = runtime.default_temp_allocator(&temp)

	for {
		sync.mutex_lock(&w.mutex)
		for len(w.queue) == 0 && !w.stop {sync.cond_wait(&w.cond, &w.mutex)}
		if w.stop {
			sync.mutex_unlock(&w.mutex)
			return
		}
		request := pop_front(&w.queue)
		sync.mutex_unlock(&w.mutex)

		w.last_fraction = -1
		delete(w.last_stage)
		w.last_stage = ""
		done := jobs_execute(w, &request)
		jobs_request_destroy(&request)
		message: Jobs_Message = done
		if host.inbox_push(&w.inbox, message) != nil {jobs_message_destroy(&message)}
		free_all(context.temp_allocator)
	}
}

// Runs one request on the worker thread and returns its outcome (strings owned by the message).
@(private = "file")
jobs_execute :: proc(w: ^Jobs_Worker, request: ^Jobs_Request) -> Jobs_Done {
	plan := &request.plan
	done := Jobs_Done {
		kind   = plan.kind,
		target = plan.target,
	}
	switch plan.kind {
	case .Export_Clip, .Export_Montage:
		segments := request.summary.segments[:]
		result: export.Result
		switch {
		case plan.target == .Copy:
			// A clip is copied as a one-part montage that keeps its own sound and has no audio clips.
			clip := plan.kind == .Export_Clip
			req := export.Montage_Request {
				segments  = segments,
				parts     = plan.parts[:],
				title     = plan.title,
				clips_dir = plan.clips_dir,
				audio     = plan.audio[:],
			}
			options := export.Montage_Options {
				compression = plan.compression,
				fallback    = clip ? "clip" : "montage",
			}
			result = export.export_share(req, plan.limit_bytes, options, jobs_progress, w, &w.cancel)
		case plan.kind == .Export_Clip:
			req := export.Clip_Request {
				segments  = segments,
				start_ms  = plan.parts[0].start_ms,
				end_ms    = plan.parts[0].end_ms,
				title     = plan.title,
				clips_dir = plan.clips_dir,
			}
			result = export.export_clip_with(req, {compression = plan.compression}, jobs_progress, w, &w.cancel)
		case:
			req := export.Montage_Request {
				segments  = segments,
				parts     = plan.parts[:],
				title     = plan.title,
				clips_dir = plan.clips_dir,
				audio     = plan.audio[:],
			}
			options := export.Montage_Options {
				compression = plan.compression,
			}
			result = export.export_montage_with(req, options, jobs_progress, w, &w.cancel)
		}
		done.ok, done.cancelled = result.ok, result.cancelled
		done.message = strings.clone(result.message)
		done.filename = strings.clone(result.saved.filename)
		done.path = strings.clone(result.saved.path)
		done.size = result.saved.size
		export.result_destroy(&result)
	case .Youtube_Import:
		item, message, ok := audiolib.import_youtube(request.dir, request.url, jobs_progress, w, &w.cancel)
		done.ok = ok
		done.cancelled = !ok && sync.atomic_load(&w.cancel)
		done.message = message
		done.filename = strings.clone(item.filename)
		audiolib.item_destroy(item)
	case .Ytdlp_Install:
		exe_url, sums_url := audiolib.YTDLP_EXE_URL, audiolib.YTDLP_SUMS_URL
		done.message, done.ok = audiolib.ytdlp_install(request.dir, exe_url, sums_url, jobs_progress, w, &w.cancel)
		done.cancelled = !done.ok && sync.atomic_load(&w.cancel)
	case .Ytdlp_Update:
		done.message, done.ok = audiolib.ytdlp_update(request.dir, &w.cancel)
		done.cancelled = !done.ok && sync.atomic_load(&w.cancel)
	case .None:
	}
	return done
}

// Progress from export / yt-dlp, on the worker thread; posted when it moved enough or the stage changed.
@(private = "file")
jobs_progress :: proc(fraction: f64, stage: string, user: rawptr) {
	w := (^Jobs_Worker)(user)
	if stage == w.last_stage && fraction - w.last_fraction < JOBS_PROGRESS_STEP {return}
	w.last_fraction = fraction
	// The stage text is only valid during the call, so the worker keeps its own copy to compare with.
	if stage != w.last_stage {
		delete(w.last_stage)
		w.last_stage = strings.clone(stage)
	}
	message: Jobs_Message = Jobs_Progress {
		fraction = fraction,
		stage    = strings.clone(stage),
	}
	if host.inbox_push(&w.inbox, message) != nil {jobs_message_destroy(&message)}
}

@(private = "file")
jobs_message_destroy :: proc(m: ^Jobs_Message) {
	switch &v in m^ {
	case Jobs_Progress:
		delete(v.stage)
	case Jobs_Done:
		delete(v.message)
		delete(v.filename)
		delete(v.path)
	}
	m^ = nil
}

@(private = "file")
jobs_plan_destroy :: proc(plan: ^Jobs_Plan) {
	delete(plan.parts)
	for clip in plan.audio {delete(clip.path)}
	delete(plan.audio)
	delete(plan.title)
	delete(plan.clips_dir)
	plan^ = {}
}

@(private = "file")
jobs_request_destroy :: proc(request: ^Jobs_Request) {
	jobs_plan_destroy(&request.plan)
	buffer.summary_destroy(&request.summary)
	delete(request.dir)
	delete(request.url)
}

@(private = "file")
jobs_worker_free :: proc(w: ^Jobs_Worker) {
	for &request in w.queue {jobs_request_destroy(&request)}
	delete(w.queue)
	delete(w.last_stage)
	host.inbox_destroy(&w.inbox, jobs_message_destroy)
	free(w)
}
