package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "clipmos:audiolib"
import "clipmos:buffer"
import "clipmos:export"
import "clipmos:montage"
import "clipmos:process"
import "clipmos:share"
import "clipmos:timeline"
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

// What an export starts from: the Buffer's clip range or the Editor's clips.
Export_Source :: enum {
	Clip,
	Editor,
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
What the views show of the one long job that may run at a time (an export, a YouTube import, or a yt-dlp
download or update). `busy` covers the wait for OBS to finalize a segment too; `fraction` (0..1) and
`stage` report progress, and `target` is where a running export goes.
*/
Jobs_Status :: struct {
	busy:     bool,
	kind:     Job_Kind,
	target:   Export_Target,
	fraction: f64,
	stage:    string,
}

Jobs_Worker :: Worker(Jobs_Request, Jobs_Message)

/*
The jobs: their status (the stage owned), the worker, and the export waiting for its range to leave the
segment OBS is still recording, since when, and the scan time of the snapshot it was asked against.
*/
Jobs :: struct {
	status:             Jobs_Status,
	worker:             ^Jobs_Worker,
	waiting:            bool,
	pending:            Jobs_Export,
	wait_since_ms:      i64,
	wait_after_scan_ms: i64,
	batch:              [dynamic]Jobs_Message,
}

/*
An export captured when the user asks for it, so edits made while it waits for OBS do not change what is
exported; it owns its request (export.request_destroy) and, once launched, the buffer segments the request
reads (a deep copy), and runs ffmpeg as the app's `tools` resolve it.
*/
Jobs_Export :: struct {
	kind:    Job_Kind,
	target:  Export_Target,
	request: export.Request,
	output:  export.Output,
	summary: buffer.Summary,
	tools:   ^process.Tools,
}

// A YouTube import of `url` into the audio library folder `dir`, both owned, with the app's `tools`.
Jobs_Import :: struct {
	dir, url: string,
	tools:    ^process.Tools,
}

// A yt-dlp download (Ytdlp_Install) or self-update (Ytdlp_Update) in the tools folder `bin_dir`, owned.
Jobs_Ytdlp :: struct {
	kind:    Job_Kind,
	bin_dir: string,
}

// A job handed to the worker, which owns everything in it.
Jobs_Request :: union {
	Jobs_Export,
	Jobs_Import,
	Jobs_Ytdlp,
}

Jobs_Progress :: struct {
	fraction: f64,
	stage:    string,
}

/*
A finished job, owning its strings. An export's outcome is `result`; an import's or yt-dlp run's is
`failure`, with yt-dlp's own words after an update in `said`. An import's new library item is `filename`
and `serve_name`.
*/
Jobs_Done :: struct {
	kind:       Job_Kind,
	target:     Export_Target,
	result:     export.Result,
	failure:    audiolib.Error,
	said:       string,
	filename:   string,
	serve_name: string,
}

Jobs_Message :: union {
	Jobs_Progress,
	Jobs_Done,
}

// Starts the worker thread, and deletes the copies an earlier run left for the clipboard. Without the
// worker every job reports that it could not start.
jobs_init :: proc(a: ^App) {
	a.jobs.batch = make([dynamic]Jobs_Message)
	share.prune(a.paths.clipboard_dir, time.now())
	a.jobs.worker = worker_create(
		Jobs_Request,
		Jobs_Message,
		jobs_run,
		jobs_request_destroy,
		jobs_message_destroy,
		.Fifo,
		host.waker_platform(&a.desktop),
	)
}

// Cancels a running job, joins the worker and frees everything.
jobs_destroy :: proc(a: ^App) {
	j := &a.jobs
	worker_destroy(j.worker)
	for &m in j.batch {jobs_message_destroy(&m)}
	delete(j.batch)
	jobs_export_destroy(&j.pending)
	delete(j.status.stage)
	j^ = {}
}

// The running job as views show it; the stage is valid until the jobs next change.
jobs_status :: proc(a: ^App) -> Jobs_Status {
	return a.jobs.status
}

jobs_busy :: proc(a: ^App) -> bool {
	return a.jobs.status.busy
}

/*
Takes the worker's progress and results, and starts a waiting export once a newer snapshot shows its
range no longer touches the segment OBS is recording (or fails it after 20 s).
*/
jobs_poll :: proc(a: ^App) {
	j := &a.jobs
	if j.waiting {
		now := services_now_ms(a)
		if snapshot := services_snapshot(a); snapshot != nil && snapshot.scanned_ms > j.wait_after_scan_ms &&
		   !jobs_touches_active(j.pending.request, services_segments(a), now) {
			j.waiting = false
			jobs_launch(a)
		} else if now - j.wait_since_ms > JOBS_FINALIZE_TIMEOUT_MS {
			j.waiting = false
			verb := jobs_verb(j.pending.target)
			jobs_export_destroy(&j.pending)
			jobs_finish(a)
			notify(a, .Error, fmt.tprintf("%s failed: OBS did not finish the recording segment in time", verb))
		}
	}
	if j.worker == nil || !worker_take(j.worker, &j.batch) {return}
	a.dirty = true
	for &m in j.batch {
		switch &v in m {
		case Jobs_Progress:
			j.status.fraction = v.fraction
			jobs_set_stage(a, v.stage)
		case Jobs_Done:
			jobs_done(a, v)
		}
		jobs_message_destroy(&m)
	}
	clear(&j.batch)
}

// Saves, or copies to the clipboard, the Buffer's clip range `range` (E19) at `compression`, named by the
// time it is saved.
jobs_export_clip :: proc(
	a: ^App,
	target: Export_Target,
	compression: export.Compression,
	range: timeline.Range,
) {
	if jobs_busy(a) {return}
	if !timeline.range_valid(range) {
		notify(a, .Info, RANGE_UNSET_TEXT)
		return
	}
	request := export.clip_request(services_segments(a), range.in_ms, range.out_ms, jobs_dir(a, target))
	output := jobs_output(a, target, compression)
	jobs_start(a, {kind = .Export_Clip, target = target, request = request, output = output})
}

// Saves, or copies to the clipboard, the Editor's clips under its title at `compression`, with its audio
// tracks; clips whose footage left the buffer are skipped.
jobs_export_editor :: proc(a: ^App, target: Export_Target, compression: export.Compression) {
	if jobs_busy(a) {return}
	if len(a.montage.parts) == 0 {
		notify(a, .Info, "Add clips to the Editor first")
		return
	}
	request, skipped := jobs_montage_request(a.montage, services_segments(a), jobs_dir(a, target))
	if skipped == len(a.montage.parts) {
		export.request_destroy(&request)
		verb := jobs_verb(target)
		notify(a, .Error, fmt.tprintf("%s failed: the Editor's footage is no longer in the buffer", verb))
		return
	}
	if skipped > 0 {
		notify(a, .Info, fmt.tprintf("Skipping %d Editor clip(s): footage pruned", skipped))
	}
	output := jobs_output(a, target, compression)
	jobs_start(a, {kind = .Export_Montage, target = target, request = request, output = output})
}

/*
What an export of `source` (for a clip, of the clip range `range`) to `target` is expected to come to, per
compression; with nothing to export, nothing is expected.
*/
jobs_export_plans :: proc(
	a: ^App,
	source: Export_Source,
	target: Export_Target,
	range: timeline.Range,
) -> (
	plans: [export.Compression]export.Plan,
) {
	segments := services_segments(a)
	request := export.Request {
		segments = segments,
	}
	switch source {
	case .Clip:
		if timeline.range_valid(range) {
			request = export.clip_request(segments, range.in_ms, range.out_ms, "", context.temp_allocator)
		}
	case .Editor:
		request, _ = jobs_montage_request(a.montage, segments, "", context.temp_allocator)
	}
	for &p, c in plans {p = export.plan(request, jobs_output(a, target, c))}
	return
}

// How long the Editor's export plays (export.measure): its clips whose footage the buffer still holds.
jobs_editor_export_secs :: proc(a: ^App) -> f64 {
	segments := services_segments(a)
	parts, _, _ := jobs_montage_parts(a.montage, segments, context.temp_allocator)
	secs, _ := export.measure({segments = segments, parts = parts})
	return secs
}

/*
The montage `m` as an export of `segments` (borrowed) into `dir`, named after its title ("montage"), with the
parts whose footage `segments` still hold (montage.part_covered) at their speed and gain, the Clip Audio
mute applied, and the audio of the tracks that are not muted on the timeline of those parts: the spans of
parts left out are cut out of the clips and what follows moves up, and nothing reaches past the montage's
end. A clip cut in pieces keeps its fade in on its first piece and its fade out on its last; a piece's gain
is its clip's times its track's. `skipped` counts the parts left out. Allocated with `allocator`; free it
with export.request_destroy.
*/
jobs_montage_request :: proc(
	m: montage.Montage,
	segments: []buffer.Segment,
	dir: string,
	allocator := context.allocator,
) -> (
	req: export.Request,
	skipped: int,
) {
	parts: []export.Part
	covered: []bool
	parts, covered, skipped = jobs_montage_parts(m, segments, allocator)
	req = export.Request {
		segments = segments,
		parts    = parts,
		audio    = jobs_montage_audio(m, covered, allocator),
		title    = strings.clone(m.title, allocator),
		fallback = "montage",
		dir      = strings.clone(dir, allocator),
	}
	return req, skipped
}

/*
The parts of `m` whose footage `segments` hold, as export parts allocated with `allocator`; `covered` says
for every part of `m` whether it is kept (temp-allocated), and `skipped` counts those left out.
*/
@(private = "file")
jobs_montage_parts :: proc(
	m: montage.Montage,
	segments: []buffer.Segment,
	allocator: runtime.Allocator,
) -> (
	parts: []export.Part,
	covered: []bool,
	skipped: int,
) {
	covered = make([]bool, len(m.parts), context.temp_allocator)
	kept := make([dynamic]export.Part, 0, len(m.parts), allocator)
	for part, i in m.parts {
		covered[i] = montage.part_covered(part, segments)
		if !covered[i] {
			skipped += 1
			continue
		}
		append(
			&kept,
			export.Part {
				start_ms = part.start_ms,
				end_ms = part.end_ms,
				speed = part.speed,
				muted = part.muted || m.clip_muted,
				volume = montage.part_gain(m, part),
			},
		)
	}
	return kept[:], covered, skipped
}

// The audio clips jobs_montage_request lays under the parts `covered` keeps; the paths are cloned.
@(private = "file")
jobs_montage_audio :: proc(
	m: montage.Montage,
	covered: []bool,
	allocator: runtime.Allocator,
) -> []export.Audio_Clip {
	clips := make([dynamic]export.Audio_Clip, allocator)
	for track in m.tracks {
		if track.muted {continue}
		for c in track.clips {
			clip_end := montage.audio_clip_end(c)
			first := len(clips)
			span_start, exported_start: f64
			for part, i in m.parts {
				span_end := span_start + montage.part_out_secs(part)
				defer span_start = span_end
				if !covered[i] {continue}
				defer exported_start += span_end - span_start
				lo, hi := max(c.at_secs, span_start), min(clip_end, span_end)
				if hi <= lo {continue}
				piece := export.Audio_Clip {
					path          = c.source.path,
					at_secs       = exported_start + (lo - span_start),
					in_secs       = c.in_secs + (lo - c.at_secs),
					length_secs   = hi - lo,
					volume        = montage.audio_clip_gain(track, c),
					fade_in_secs  = c.fade_in_secs if lo == c.at_secs else 0,
					fade_out_secs = c.fade_out_secs if hi == clip_end else 0,
				}
				// Neighbouring covered parts leave the clip in one piece.
				if len(clips) > first {
					last := &clips[len(clips) - 1]
					if abs(last.at_secs + last.length_secs - piece.at_secs) < 0.000_000_001 &&
					   abs(last.in_secs + last.length_secs - piece.in_secs) < 0.000_000_001 {
						last.length_secs += piece.length_secs
						last.fade_out_secs = piece.fade_out_secs
						continue
					}
				}
				append(&clips, piece)
			}
			for &piece in clips[first:] {
				piece.fade_in_secs = min(piece.fade_in_secs, piece.length_secs)
				piece.fade_out_secs = min(piece.fade_out_secs, piece.length_secs - piece.fade_in_secs)
				piece.path = strings.clone(piece.path, allocator)
			}
		}
	}
	return clips[:]
}

// The most bytes a copy for the clipboard may take; 0 for any size.
jobs_copy_limit :: proc(a: ^App) -> i64 {
	return i64(a.config.copy_limit_mb) * 1_000_000
}

// Where an export to `target` goes: the clipboard folder or the clips folder.
@(private = "file")
jobs_dir :: proc(a: ^App, target: Export_Target) -> string {
	return a.paths.clipboard_dir if target == .Copy else a.config.clips_dir
}

// How an export to `target` comes out at `compression`: a copy within the copy limit.
@(private = "file")
jobs_output :: proc(a: ^App, target: Export_Target, compression: export.Compression) -> export.Output {
	return {compression = compression, limit_bytes = jobs_copy_limit(a) if target == .Copy else 0}
}

// Starts the export `e`, which the jobs take over. One reaching into the segment OBS is still writing first
// asks the recorder to split, then waits in jobs_poll for the finalized file.
@(private = "file")
jobs_start :: proc(a: ^App, e: Jobs_Export) {
	j := &a.jobs
	j.pending = e
	jobs_begin(a, e.kind, "")
	j.status.target = e.target
	now := services_now_ms(a)
	if a.services.recorder_running && jobs_touches_active(e.request, services_segments(a), now) {
		j.waiting = true
		j.wait_since_ms = now
		j.wait_after_scan_ms = services_snapshot(a).scanned_ms
		jobs_set_stage(a, JOBS_FINALIZING_STAGE)
		services_split_now(a)
		return
	}
	jobs_launch(a)
}

// Downloads a YouTube track's audio into the library on the worker; `url` is a YouTube URL.
jobs_import_youtube :: proc(a: ^App, url: string) {
	if jobs_busy(a) {return}
	jobs_begin(a, .Youtube_Import, "Downloading...")
	jobs_submit(
		a,
		Jobs_Import{dir = strings.clone(a.paths.audio_cache_dir), url = strings.clone(url), tools = &a.tools},
	)
}

// Downloads yt-dlp into the tools folder on the worker.
jobs_install_ytdlp :: proc(a: ^App) {
	jobs_start_ytdlp(a, .Ytdlp_Install, "Downloading yt-dlp...")
}

// Runs `yt-dlp -U` on the copy in the tools folder on the worker.
jobs_update_ytdlp :: proc(a: ^App) {
	jobs_start_ytdlp(a, .Ytdlp_Update, "Updating yt-dlp...")
}

// Cancels the running job: a waiting export stops at once, a running one when ffmpeg / yt-dlp is killed.
jobs_cancel :: proc(a: ^App) {
	j := &a.jobs
	if !j.status.busy {return}
	if j.waiting {
		j.waiting = false
		verb := jobs_verb(j.pending.target)
		jobs_export_destroy(&j.pending)
		jobs_finish(a)
		notify(a, .Info, fmt.tprintf("%s cancelled", verb))
		return
	}
	if j.worker != nil {worker_cancel(j.worker)}
}

// Marks a job of `kind` running from the start, at `stage`.
@(private = "file")
jobs_begin :: proc(a: ^App, kind: Job_Kind, stage: string) {
	s := &a.jobs.status
	s.busy = true
	s.kind = kind
	s.fraction = 0
	jobs_set_stage(a, stage)
}

// Hands the captured export with a copy of the current segments to the worker.
@(private = "file")
jobs_launch :: proc(a: ^App) {
	j := &a.jobs
	e := j.pending
	j.pending = {}
	if snapshot := services_snapshot(a); snapshot != nil {e.summary = buffer.summary_clone(snapshot.buffer)}
	// The builder borrowed the UI's snapshot, which a newer scan frees while the worker still reads it.
	e.request.segments = e.summary.segments[:]
	e.tools = &a.tools
	verb := e.target == .Copy ? "Copying" : "Exporting"
	jobs_set_stage(a, fmt.tprintf("%s clip", verb) if e.kind == .Export_Clip else verb)
	jobs_submit(a, e)
}

@(private = "file")
jobs_submit :: proc(a: ^App, request: Jobs_Request) {
	request := request
	if a.jobs.worker == nil {
		jobs_request_destroy(&request)
		jobs_finish(a)
		notify(a, .Error, "Could not start the background worker")
		return
	}
	worker_submit(a.jobs.worker, request)
}

@(private = "file")
jobs_start_ytdlp :: proc(a: ^App, kind: Job_Kind, stage: string) {
	if jobs_busy(a) {return}
	jobs_begin(a, kind, stage)
	jobs_submit(a, Jobs_Ytdlp{kind = kind, bin_dir = strings.clone(a.paths.tools_dir)})
}

// Applies a finished job: an export toasts its outcome, and a saved one shows the Clips tab with the new
// file while a copy goes on the clipboard; the audio library takes imports and yt-dlp runs.
@(private = "file")
jobs_done :: proc(a: ^App, done: Jobs_Done) {
	jobs_finish(a)
	switch done.kind {
	case .Export_Clip, .Export_Montage:
		r := done.result
		switch {
		case r.failure == .Cancelled:
			notify(a, .Info, fmt.tprintf("%s cancelled", jobs_verb(done.target)))
		case r.failure != .None:
			text := jobs_failure_text(r, done.kind == .Export_Montage)
			notify(a, .Error, fmt.tprintf("%s failed: %s", jobs_verb(done.target), text))
		case done.target == .Copy:
			jobs_copied(a, r.saved)
		case:
			notify(a, .Success, fmt.tprintf("Saved: %s", r.saved.filename))
			a.buf.sidebar_tab = .Clips
			services_refresh(a)
		}
	case .Youtube_Import, .Ytdlp_Install, .Ytdlp_Update:
		library_job_done(a, done)
	case .None:
	}
}

/*
Puts a finished copy on the clipboard as a file, so a paste in a chat app attaches it, and deletes the
copies made more than JOBS_COPY_KEEP ago. A copy the clipboard does not take is deleted at once.
*/
@(private = "file")
jobs_copied :: proc(a: ^App, saved: export.Saved) {
	share.prune(a.paths.clipboard_dir, time.time_add(time.now(), -JOBS_COPY_KEEP))
	owner := platform.window_native_handle(&a.desktop, a.window)
	if !share.set_clipboard_files(owner, {saved.path}) {
		_ = os.remove(saved.path)
		notify(a, .Error, "Copy failed: Windows did not take the file onto the clipboard")
		return
	}
	megabytes := f64(saved.size) / 1_000_000
	notify(a, .Success, fmt.tprintf("Copied to clipboard: %s (%.1f MB)", saved.filename, megabytes))
}

// Why an export failed, for "<verb> failed: <text>"; a montage names the part at fault. Temp-allocated.
@(private = "file")
jobs_failure_text :: proc(r: export.Result, montage: bool) -> string {
	switch r.failure {
	case .None, .Cancelled:
		return ""
	case .No_Parts:
		return "Add at least one clip to the Editor"
	case .Empty_Range, .No_Footage, .Active_Segment:
		reason: string
		#partial switch r.failure {
		case .Empty_Range:
			reason = "End time must be after start time"
		case .No_Footage:
			reason = "No recorded segments cover the selected time range"
		case:
			reason = "The range includes the segment OBS is still recording; finish that segment first"
		}
		return fmt.tprintf("Part %d: %s", r.part, reason) if montage else reason
	case .Unreadable:
		return fmt.tprintf("Could not read %s", r.detail)
	case .File:
		return fmt.tprintf("Could not write %s: %s", r.detail, os.error_string(r.os_error))
	case .Not_Started:
		return fmt.tprintf("Could not run ffmpeg: %s", jobs_spawn_text(r.spawn))
	case .Ffmpeg:
		steps := [export.Step]string {
			.Cut    = "Cutting",
			.Encode = "Encoding",
			.Join   = "Joining the parts",
			.Mix    = "Mixing the audio",
		}
		return fmt.tprintf("%s failed: %s", steps[r.step], r.detail)
	case .Too_Long:
		megabytes := r.limit_bytes / 1_000_000
		advice := "shorten it or raise the copy size limit in Settings" if r.limit_is_output else "shorten it"
		return fmt.tprintf("%.0f s of video cannot fit in %d MB; %s", r.secs, megabytes, advice)
	case .Too_Large:
		return fmt.tprintf("The video came out larger than %d MB", r.limit_bytes / 1_000_000)
	case .Out_Of_Memory:
		return "Out of memory"
	}
	return ""
}

// Why a program could not be run.
@(private = "file")
jobs_spawn_text :: proc(err: process.Error) -> string {
	switch err {
	case .None:
		return ""
	case .Not_Found:
		return "the program was not found on PATH"
	case .Start_Failed:
		return "Windows could not start it"
	case .Io:
		return "reading its output failed"
	}
	return ""
}

// "Copy" or "Export", for the messages about an export to `target`.
@(private = "file")
jobs_verb :: proc(target: Export_Target) -> string {
	return target == .Copy ? "Copy" : "Export"
}

@(private = "file")
jobs_finish :: proc(a: ^App) {
	a.jobs.status = {stage = a.jobs.status.stage}
	jobs_set_stage(a, "")
}

@(private = "file")
jobs_set_stage :: proc(a: ^App, stage: string) {
	s := &a.jobs.status
	if s.stage == stage {return}
	delete(s.stage)
	s.stage = strings.clone(stage)
}

// Whether any part of `request` reaches into the segment OBS is still writing, as long as it is at `now_ms`.
@(private = "file")
jobs_touches_active :: proc(request: export.Request, segments: []buffer.Segment, now_ms: i64) -> bool {
	for part in request.parts {
		if buffer.touches_active(segments, part.start_ms, part.end_ms, now_ms) {return true}
	}
	return false
}

// The worker's progress throttle for the request it runs.
@(private = "file")
Jobs_Run :: struct {
	worker:        ^Jobs_Worker,
	last_fraction: f64,
	last_stage:    string,
}

// Runs one request on the worker thread and posts its outcome.
@(private = "file")
jobs_run :: proc(w: ^Jobs_Worker, request: ^Jobs_Request) {
	run := Jobs_Run {
		worker        = w,
		last_fraction = -1,
	}
	defer delete(run.last_stage)
	done: Jobs_Done
	switch &r in request {
	case Jobs_Export:
		result := export.run(r.tools, r.request, r.output, jobs_progress, &run, &w.cancel)
		done = Jobs_Done {
			kind   = r.kind,
			target = r.target,
			result = result,
		}
	case Jobs_Import:
		item, failure := audiolib.import_youtube(r.tools, r.dir, r.url, jobs_progress, &run, &w.cancel)
		done = Jobs_Done {
			kind       = .Youtube_Import,
			failure    = failure,
			filename   = item.filename,
			serve_name = item.serve_name,
		}
		delete(item.path)
	case Jobs_Ytdlp:
		done.kind = r.kind
		if r.kind == .Ytdlp_Install {
			exe, sums := audiolib.YTDLP_EXE_URL, audiolib.YTDLP_SUMS_URL
			done.failure = audiolib.ytdlp_install(r.bin_dir, exe, sums, jobs_progress, &run, &w.cancel)
		} else {
			done.said, done.failure = audiolib.ytdlp_update(r.bin_dir, &w.cancel)
		}
	}
	worker_post(w, Jobs_Message(done))
}

// Progress from export / yt-dlp, on the worker thread; posted when it moved enough or the stage changed.
@(private = "file")
jobs_progress :: proc(fraction: f64, stage: string, user: rawptr) {
	run := (^Jobs_Run)(user)
	if stage == run.last_stage && fraction - run.last_fraction < JOBS_PROGRESS_STEP {return}
	run.last_fraction = fraction
	// The stage text is only valid during the call, so the run keeps its own copy to compare with.
	if stage != run.last_stage {
		delete(run.last_stage)
		run.last_stage = strings.clone(stage)
	}
	worker_post(run.worker, Jobs_Message(Jobs_Progress{fraction = fraction, stage = strings.clone(stage)}))
}

@(private = "file")
jobs_message_destroy :: proc(m: ^Jobs_Message) {
	switch &v in m^ {
	case Jobs_Progress:
		delete(v.stage)
	case Jobs_Done:
		export.result_destroy(&v.result)
		audiolib.error_destroy(&v.failure)
		delete(v.said)
		delete(v.filename)
		delete(v.serve_name)
	}
	m^ = nil
}

@(private = "file")
jobs_export_destroy :: proc(e: ^Jobs_Export) {
	export.request_destroy(&e.request)
	buffer.summary_destroy(&e.summary)
	e^ = {}
}

@(private = "file")
jobs_request_destroy :: proc(request: ^Jobs_Request) {
	switch &r in request {
	case Jobs_Export:
		jobs_export_destroy(&r)
	case Jobs_Import:
		delete(r.dir)
		delete(r.url)
	case Jobs_Ytdlp:
		delete(r.bin_dir)
	}
	request^ = nil
}
