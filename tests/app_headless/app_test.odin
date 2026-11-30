#+build windows
package app_headless_test

import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:strings"
import "core:slice"
import w "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"
import "clipmos:buffer"
import "clipmos:config"
import "clipmos:events"
import "clipmos:montage"
import "clipmos:mpv"
import "clipmos:recorder"
import "clipmos:timeline"
import "cosmos:host"
import "cosmos:input"
import "cosmos:platform"
import "cosmos:pixels"
import "cosmos:render"
import app "../../src"

// Clipmos on the headless platform and WARP, one scenario per view: each starts the app on temporary folders
// without the recorder or the GSI server, sets the scene through the app's own procedures, renders until the
// players have drawn, and writes a capture to build/test/captures/<name>.png for review. The scenarios with
// footage use three 4 s segments generated with ffmpeg; without ffmpeg only the empty ones run.

foreign import kernel32 "system:kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	SetFileTime :: proc(file: w.HANDLE, creation, last_access, last_write: ^w.FILETIME) -> w.BOOL ---
}

@(private = "file")
CAPTURES :: "build/test/captures"
// The generated segments: how many, how long, and how far before now the first begins.
@(private = "file")
SEGMENTS :: 3
@(private = "file")
SEGMENT_MS :: 4000
@(private = "file")
BUFFER_AGE_MS :: 10 * 60 * 1000

@(private = "file")
Scenario :: enum {
	Buffer_Empty,
	Buffer_Loaded,
	Timeline_Menu,
	Settings,
	Confirm,
	Editor,
	Editor_Drags,
	Zoomed,
	Fullscreen,
	Timeline_Dense,
	Session_Zoom,
	Event_Filter,
	Frame_Key_Hold,
	Timeline_Thumbnail,
	Event_Ribbon,
	Dock_Narrow,
	Clip_Marks,
}

@(private = "file")
SCENARIO_NAMES := [Scenario]string {
	.Buffer_Empty  = "buffer_empty",
	.Buffer_Loaded = "buffer_loaded",
	.Timeline_Menu = "timeline_menu",
	.Settings      = "settings",
	.Confirm       = "confirm",
	.Editor        = "editor",
	.Editor_Drags  = "editor_drags",
	.Zoomed        = "zoomed",
	.Fullscreen    = "fullscreen",
	.Timeline_Dense = "timeline_dense",
	.Session_Zoom  = "session_zoom",
	.Event_Filter  = "event_filter",
	.Frame_Key_Hold = "frame_key_hold",
	.Timeline_Thumbnail = "timeline_thumbnail",
	.Event_Ribbon  = "event_ribbon",
	.Dock_Narrow   = "dock_narrow",
	.Clip_Marks    = "clip_marks",
}

// Every view renders and changes pixels; the captures are left for review.
@(test)
app_renders_every_view :: proc(t: ^testing.T) {
	root, temp_error := os.make_directory_temp("", "clipmos-app-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(root)
	defer {_ = os.remove_all(root)}
	media, _ := os.join_path({root, "media"}, context.allocator)
	defer delete(media)
	base := time.time_to_unix_nano(time.now()) / i64(time.Millisecond) - BUFFER_AGE_MS
	have_media := make_segments(t, media, base)
	if !have_media {log.info("ffmpeg is unavailable: only the scenarios without footage run")}
	if !testing.expect_value(t, os.make_directory_all(CAPTURES), nil) {return}
	// mpv's Direct3D 11 setup throws and catches C++ exceptions; the test runner stops a test at the first
	// one raised on its own thread, so the app runs on a thread of its own (see tests/mpv_headless).
	worker := thread.create_and_start_with_poly_data4(t, root, media, have_media, run_all, context)
	thread.join(worker)
	thread.destroy(worker)
}

@(private = "file")
run_all :: proc(t: ^testing.T, root, media: string, have_media: bool) {
	for scenario in Scenario {
		if !have_media && scenario != .Buffer_Empty && scenario != .Settings && scenario != .Confirm {continue}
		run_scenario(t, root, media, scenario)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
run_scenario :: proc(t: ^testing.T, root, media: string, scenario: Scenario) {
	name := SCENARIO_NAMES[scenario]
	dir, _ := os.join_path({root, name}, context.temp_allocator)
	data, _ := os.join_path({dir, "data"}, context.temp_allocator)
	videos, _ := os.join_path({dir, "videos"}, context.temp_allocator)
	a := new(app.App)
	defer free(a)
	options := app.App_Options {
		paths    = config.paths_at(data, videos),
		services = false,
		silent   = true,
		app_id   = app.TEST_APP_ID,
	}
	started := app.app_init(a, .Warp, options)
	defer app.app_destroy(a)
	if !testing.expectf(t, started, "%s: Clipmos did not start", name) {return}
	pump(a, 3, nil)
	switch scenario {
	case .Buffer_Empty:
		// A message too long for one line wraps on its card rather than eliding. It is posted with the app's
		// logger, as the main loop does.
		{
			context.logger = a.telemetry.logger
			app.notify(
				a,
				.Error,
				"OBS error: could not connect to ws://127.0.0.1:4455 because the connection was refused by the " +
				"remote host; check that OBS is running, that its WebSocket server is enabled in Tools, and " +
				"that the port and password in Clipmos Settings match the ones OBS shows there.",
			)
		}
		// The log file has the start and the error toast.
		logs, _ := os.join_path({a.paths.data_dir, "logs"}, context.temp_allocator)
		infos, dir_err := os.read_all_directory_by_path(logs, context.temp_allocator)
		text: string
		for info in infos {
			bytes, read_err := os.read_entire_file(info.fullpath, context.temp_allocator)
			text = string(bytes)
			if read_err != nil {log.warnf("%s: reading %s: %v", name, info.fullpath, read_err)}
		}
		started_line := strings.contains(text, "Clipmos started")
		testing.expectf(t, started_line, "%s: no start line in %s (%d files, %v)", name, logs, len(infos), dir_err)
		logged := strings.contains(text, "toast (error): OBS error")
		testing.expectf(t, logged, "%s: the error toast is not in the log:\n%s", name, text)
	case .Settings:
		app.settings_open(a)
		settings_typing(t, a, name)
	case .Confirm:
		// Escape declines a question and Enter accepts one; the capture shows a third one asking.
		message :=
			"Delete all completed segments and events in your rolling buffer? (Saved clips are untouched.)"
		answers := [?]struct {
			key:      input.Key,
			accepted: bool,
		}{{.Escape, false}, {.Enter, true}}
		for want in answers {
			question := app.confirm_open(a, message, "Clear Buffer", destructive = true)
			testing.expectf(t, app.modal_open(a), "%s: the question is not modal", name)
			app.app_event(a, input.Key_Event{window = a.window, key = want.key, pressed = true})
			pump(a, 2, nil)
			answered, accepted := app.confirm_answer(a, &question)
			testing.expectf(t, answered && accepted == want.accepted, "%s: %v answered %v", name, want.key, accepted)
			testing.expectf(t, !app.modal_open(a), "%s: the answered question is still modal", name)
		}
		_ = app.confirm_open(a, message, "Clear Buffer", destructive = true)
	case .Buffer_Loaded, .Timeline_Menu, .Zoomed, .Fullscreen, .Timeline_Dense, .Session_Zoom, .Event_Filter,
	     .Frame_Key_Hold, .Timeline_Thumbnail, .Event_Ribbon, .Dock_Narrow, .Clip_Marks:
		if !load_scene(t, a, media) {return}
		// A frame lays the snapshot's segments out on the track, which seeks resolve against.
		pump(a, 2, nil)
		segments := app.services_segments(a)
		app.viewer_seek_ms(a, segments[1].start_ms + 1500)
		if !testing.expectf(t, pump(a, 600, viewer_shows), "%s: the viewer showed no frame", name) {return}
		at, known := app.viewer_current_ms(a)
		testing.expectf(
			t,
			known && at >= segments[1].start_ms && at < segments[2].start_ms,
			"%s: the playhead is at %v, not in segment 2",
			name,
			at,
		)
		switch scenario {
		case .Timeline_Menu:
			target := segments[1].start_ms + 2000
			app.timeline_menu_open(a, {f32(a.width) / 2, f32(a.height) - 120 * a.scale}, target)
		case .Zoomed:
			app.timeline_zoom(a, 6, app.viewer_position_secs(a))
		case .Buffer_Loaded:
			windowed_cursor(t, a, name)
			app.notify(a, .Success, "Added clip to Editor")
		case .Fullscreen:
			app.app_toggle_fullscreen(a)
			testing.expectf(t, app.app_fullscreen(a), "%s: fullscreen did not turn on", name)
			pump(a, 3, nil)
			// Paused, with the pointer resting over the middle of the video and no panel out, the cursor
			// hides after the idle time; the loop is woken for it.
			app.viewer_set_playing(a, false)
			middle := [2]i32{a.width / 2, a.height / 2}
			app.app_event(a, input.Mouse_Move_Event{window = a.window, x = middle.x, y = middle.y})
			pump(a, 40, nil)
			_, wakes := app.viewer_cursor_deadline(a)
			testing.expectf(t, wakes, "%s: nothing wakes the loop to hide the cursor", name)
			hidden :: proc(a: ^app.App) -> bool {return a.ui.cursor == .Hidden}
			testing.expectf(t, pump(a, 400, hidden), "%s: the resting cursor did not hide while paused", name)
			fullscreen_panels(t, a, name)
		case .Timeline_Dense:
			dense_hover(t, a, name)
		case .Session_Zoom:
			session_zoom(t, a, name)
		case .Event_Filter:
			// Show all turns everything off from all shown, and back on.
			app.event_filter_toggle_all(a)
			hidden_all := len(app.scoped_events(a)) == 0
			testing.expectf(t, hidden_all, "%s: Show all did not hide every event", name)
			app.event_filter_toggle_all(a)
			testing.expectf(t, len(app.scoped_events(a)) > 0, "%s: Show all did not show them again", name)
			// Rounds hidden from both the timeline and the Events list, with the topbar's Filter popup open.
			app.event_filter_toggle(a, .Rounds)
			filter := app.id_of("topbar.filter")
			app.popup_open(a, filter)
			pump(a, 3, nil)
			testing.expectf(t, app.popup_is_open(a, filter), "%s: the filter popup closed", name)
			for e in app.scoped_events(a) {
				testing.expectf(t, e.kind != .Round_Start && e.kind != .Round_End, "%s: a round event shows", name)
			}
		case .Frame_Key_Hold:
			frame_key_hold(t, a, name)
			event_jumps(t, a, name)
		case .Timeline_Thumbnail:
			timeline_thumbnail(t, a, name)
		case .Event_Ribbon:
			event_ribbon(t, a, name)
		case .Dock_Narrow:
			buffer_exports_clip(t, a, name)
			// The smallest window, where the dock's controls row folds the most.
			min_w, min_h := i32(f32(app.WINDOW_MIN_WIDTH) * a.scale), i32(f32(app.WINDOW_MIN_HEIGHT) * a.scale)
			app.app_event(a, platform.Resize_Event{window = a.window, width = min_w, height = min_h})
		case .Clip_Marks:
			clip_marks(t, a, name)
			play_clip(t, a, name)
			copy_too_large(t, a, name)
			// The capture shows the quality popup over the dock, with each quality's expected size.
			app.export_quality_toggle(a, .Clip, .Save)
			pump(a, 3, nil)
			plans := a.export_quality.plans
			testing.expectf(t, app.export_quality_showing(a, .Clip, .Save), "%s: the quality popup closed", name)
			testing.expectf(t, plans[.Original].expected_bytes > 0, "%s: the clip's plans are %v", name, plans)
		case .Buffer_Empty, .Settings, .Confirm, .Editor, .Editor_Drags:
		}
	case .Editor, .Editor_Drags:
		if !load_scene(t, a, media) {return}
		app.app_set_mode(a, .Editor)
		if !testing.expectf(t, pump(a, 600, editor_shows), "%s: the editor showed no frame", name) {return}
		if scenario == .Editor {
			editor_tracks(t, a, name)
		} else {
			editor_drags(t, a, name)
		}
	}
	pump(a, 10, nil)
	capture(t, a, name)
}

// The time the next mouse event editor_drags sends carries, a second after the last, so two presses on
// one control are never taken for a double click.
@(private = "file")
drag_clock: i64

// Sends a left-button drag from `from` to `to` in eight moves with `modifiers` held, turning the app's
// loop after each event, and releases it unless `hold`.
@(private = "file")
drag :: proc(a: ^app.App, from, to: [2]f32, modifiers: input.Modifiers = {}, hold := false) {
	clock :: proc() -> i64 {
		drag_clock += 1_000_000_000
		return drag_clock
	}
	at :: proc(p: [2]f32) -> [2]i32 {return {i32(math.round(p.x)), i32(math.round(p.y))}}
	start := at(from)
	app.app_event(a, input.Mouse_Move_Event{window = a.window, x = start.x, y = start.y, modifiers = modifiers})
	pump(a, 1, nil)
	press := input.Mouse_Button_Event {
		window    = a.window,
		button    = .Left,
		pressed   = true,
		x         = start.x,
		y         = start.y,
		modifiers = modifiers,
		time_ns   = clock(),
	}
	app.app_event(a, press)
	pump(a, 2, nil)
	for i in 1 ..= 8 {
		p := at(from + (to - from) * f32(i) / 8)
		move := input.Mouse_Move_Event {
			window    = a.window,
			x         = p.x,
			y         = p.y,
			buttons   = {.Left},
			modifiers = modifiers,
			time_ns   = clock(),
		}
		app.app_event(a, move)
		pump(a, 1, nil)
	}
	if hold {return}
	end := at(to)
	release := press
	release.pressed, release.x, release.y, release.time_ns = false, end.x, end.y, clock()
	app.app_event(a, release)
	pump(a, 3, nil)
}

// Presses and releases `key` with `modifiers` held.
@(private = "file")
tap :: proc(a: ^app.App, key: input.Key, modifiers: input.Modifiers = {}) {
	app.app_event(a, input.Key_Event{window = a.window, key = key, modifiers = modifiers, pressed = true})
	pump(a, 2, nil)
	app.app_event(a, input.Key_Event{window = a.window, key = key, modifiers = modifiers, pressed = false})
	pump(a, 2, nil)
}

// The Editor's timeline by mouse and keys, as a user drives it: a part dragged before the other reorders
// the Clips track (captured mid-drag as editor_drags_reorder) and Ctrl+Z takes that back; a part's end
// dragged left trims it; an audio clip dragged right moves along its track, and dragged onto the row below
// the last track gets a track of its own; Ctrl+Z and Ctrl+Y step through those edits. Alt keeps the drags
// from snapping, so where they land follows the pointer alone.
@(private = "file")
editor_drags :: proc(t: ^testing.T, a: ^app.App, name: string) {
	segments := app.services_segments(a)
	_ = os.make_directory_all(a.paths.audio_cache_dir)
	cached, _ := os.join_path({a.paths.audio_cache_dir, "s1.mp4"}, context.temp_allocator)
	if !testing.expect_value(t, os.copy_file(cached, segments[0].path), nil) {return}
	song := montage.Audio_Source{serve_name = "s1.mp4"}
	track := montage.add_track(&a.montage)
	_ = montage.add_audio_clip(&a.montage, track, song, 0.5, 0, 1, 0)
	pump(a, 5, nil)
	tl := &a.editor.timeline
	lanes := tl.lanes
	gap := app.dp(a, app.EDITOR_LANE_GAP)
	clips_y := lanes.y + app.dp(a, app.EDITOR_LANE_VIDEO_H) / 2
	track_y := lanes.y + app.dp(a, app.EDITOR_LANE_VIDEO_H) + gap + app.dp(a, app.EDITOR_LANE_AUDIO_H) + gap +
		app.dp(a, app.EDITOR_LANE_AUDIO_H) / 2
	add_y := track_y + app.dp(a, app.EDITOR_LANE_AUDIO_H) / 2 + gap + app.dp(a, app.EDITOR_ADD_ROW_H) / 2
	x :: proc(a: ^app.App, secs: f64) -> f32 {
		return app.editor_x(&a.editor.timeline, a.editor.timeline.lanes, secs)
	}
	labels :: proc(a: ^app.App) -> string {
		names := make([]string, len(a.montage.parts), context.temp_allocator)
		for part, i in a.montage.parts {names[i] = part.label}
		return strings.join(names, ",", context.temp_allocator)
	}
	testing.expectf(t, labels(a) == "Round 1,3K", "%s: the parts start as %s", name, labels(a))

	// A click on Round 1's headshot marker, 2.2 s into its footage and so 1.2 s into the montage, puts the
	// playhead on the headshot.
	marker_y := lanes.y + app.dp(a, app.EDITOR_LANE_VIDEO_H) - app.dp(a, 19)
	drag(a, {x(a, 1.2), marker_y}, {x(a, 1.2), marker_y})
	playhead := a.editor.out_secs
	testing.expectf(t, abs(playhead - 1.2) < 0.02, "%s: the marker click left the playhead at %.3f", name,
		playhead)

	// The 3K part (2 s to 5 s) dragged by its middle to the very start drops before Round 1.
	drag(a, {x(a, 3.5), clips_y}, {x(a, 0.6), clips_y}, {.Alt}, hold = true)
	capture(t, a, fmt.tprintf("%s_reorder", name))
	release := input.Mouse_Button_Event{window = a.window, button = .Left, x = i32(x(a, 0.6)), y = i32(clips_y)}
	app.app_event(a, release)
	pump(a, 5, nil)
	testing.expectf(t, labels(a) == "3K,Round 1", "%s: after the reorder the parts are %s", name, labels(a))
	tap(a, .Z, {.Control})
	testing.expectf(t, labels(a) == "Round 1,3K", "%s: Ctrl+Z left the parts as %s", name, labels(a))

	// Round 1's end (at 2 s) dragged half a second left trims half a second of its footage.
	end_before := a.montage.parts[0].end_ms
	edge := x(a, 2) - 1
	drag(a, {edge, clips_y}, {edge - f32(0.5 * app.editor_px_per_sec(tl)), clips_y}, {.Alt})
	trimmed := end_before - a.montage.parts[0].end_ms
	testing.expectf(t, abs(trimmed - 500) <= 20, "%s: the end trim took %d ms off, not 500", name, trimmed)

	// The audio clip (0.5 s to 1.5 s) dragged one second right starts at 1.5 s.
	drag(a, {x(a, 1), track_y}, {x(a, 2), track_y}, {.Alt})
	clip := a.montage.tracks[0].clips[0]
	testing.expectf(t, abs(clip.at_secs - 1.5) < 0.02, "%s: the moved clip starts at %.3f", name, clip.at_secs)
	// Dragged onto the row below the last track, it gets a new track.
	drag(a, {x(a, 2), track_y}, {x(a, 2), add_y}, {.Alt})
	tracks := a.montage.tracks[:]
	moved := len(tracks) == 2 && len(tracks[0].clips) == 0 && len(tracks[1].clips) == 1
	testing.expectf(t, moved, "%s: the clip did not move to a new track (%d tracks)", name, len(tracks))
	tap(a, .Z, {.Control})
	testing.expectf(t, len(a.montage.tracks[0].clips) == 1, "%s: Ctrl+Z did not bring the clip back", name)
	tap(a, .Y, {.Control})
	testing.expectf(t, len(a.montage.tracks) == 2, "%s: Ctrl+Y did not make the new track again", name)
}

// The audio file editor_tracks lays on the timeline.
@(private = "file")
tracks_music: string

// The Editor with two audio tracks under the montage: a pulsing tone with fades in and out, selected, and
// a short stretch of it on a second track. The capture waits for the waveforms of the tone and of the
// footage, and the tone's clip learns the file's length without changing its own.
@(private = "file")
editor_tracks :: proc(t: ^testing.T, a: ^app.App, name: string) {
	// In the app's data folder, which outlives the scenario's frames; pump frees the temp allocator every
	// frame.
	_ = os.make_directory_all(a.paths.audio_cache_dir)
	tracks_music = fmt.aprintf("%s/pulse.m4a", a.paths.audio_cache_dir)
	defer delete(tracks_music)
	state, stdout, stderr, exec_error := os.process_exec(
		{
			command = {
				"ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
				"-f", "lavfi", "-i", "aevalsrc=0.8*sin(2*PI*220*t)*abs(sin(PI*t)):s=48000:d=8",
				"-c:a", "aac", tracks_music,
			},
		},
		context.allocator,
	)
	delete(stdout)
	defer delete(stderr)
	made := exec_error == nil && state.exit_code == 0
	if !testing.expectf(t, made, "%s: ffmpeg failed: %s", name, string(stderr)) {return}
	source := montage.Audio_Source{serve_name = "pulse.m4a"}
	music := montage.add_track(&a.montage)
	clip := montage.add_audio_clip(&a.montage, music, source, 0.5, 0, 4, 0)
	montage.set_audio_fades(&a.montage, clip, 1, 1.5)
	hits := montage.add_track(&a.montage)
	_ = montage.add_audio_clip(&a.montage, hits, source, 2, 1, 1.2, 0)
	app.editor_select(a, clip)
	analysed :: proc(a: ^app.App) -> bool {
		secs, ok := app.waveform_file_secs(a, tracks_music)
		if !ok || a.montage.tracks[0].clips[0].file_secs != secs {return false}
		part := a.montage.parts[0]
		peaks: [8]f32
		app.waveform_footage_columns(a, f64(part.start_ms), f64(part.end_ms), peaks[:])
		for v in peaks {
			if v <= 0 {return false}
		}
		return true
	}
	testing.expectf(t, pump(a, 2000, analysed), "%s: the waveforms were never analysed", name)
	c := a.montage.tracks[0].clips[0]
	testing.expectf(t, abs(c.file_secs - 8) < 0.1 && c.length_secs == 4, "%s: the tone's clip is %v", name, c)
}

// The event filter survives a restart: what was hidden at exit is hidden at the next start, and showing
// everything again is kept too.
@(test)
event_filter_survives_restart :: proc(t: ^testing.T) {
	root, temp_error := os.make_directory_temp("", "clipmos-filter-*", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {return}
	defer delete(root)
	defer {_ = os.remove_all(root)}
	// mpv and Direct3D setup may throw and catch C++ exceptions, so the app runs on a thread of its own.
	worker := thread.create_and_start_with_poly_data2(t, root, filter_restarts, context)
	thread.join(worker)
	thread.destroy(worker)
}

@(private = "file")
filter_restarts :: proc(t: ^testing.T, root: string) {
	data, _ := os.join_path({root, "data"}, context.allocator)
	defer delete(data)
	videos, _ := os.join_path({root, "videos"}, context.allocator)
	defer delete(videos)
	// Each run starts Clipmos on the same folders, expects `want` hidden, changes the filter and exits.
	Run :: struct {
		want:   events.Hidden,
		change: proc(a: ^app.App),
	}
	runs := [?]Run {
		{{}, proc(a: ^app.App) {app.event_filter_chip_click(a, .Kills)}},
		{events.HIDE_ALL &~ {.Kills}, proc(a: ^app.App) {app.event_filter_toggle(a, .Rounds)}},
		{events.HIDE_ALL &~ {.Kills, .Rounds}, proc(a: ^app.App) {app.event_filter_toggle_all(a)}},
		{{}, nil},
	}
	for run, i in runs {
		a := new(app.App)
		options := app.App_Options {
			paths    = config.paths_at(data, videos),
			services = false,
			silent   = true,
			app_id   = app.TEST_APP_ID,
		}
		started := app.app_init(a, .Warp, options)
		if testing.expectf(t, started, "run %d: Clipmos did not start", i) {
			hidden := app.event_filter_hidden(a)
			testing.expectf(t, hidden == run.want, "run %d: hidden %v, want %v", i, hidden, run.want)
			if run.change != nil {run.change(a)}
		}
		app.app_destroy(a)
		free(a)
		free_all(context.temp_allocator)
	}
}

// Ctrl+S in the Buffer opens the quality popup with each quality's expected size, and Enter exports the clip
// range alone at the highlighted Original, though the Editor holds clips: the Editor exports its own.
@(private = "file")
buffer_exports_clip :: proc(t: ^testing.T, a: ^app.App, name: string) {
	tap(a, .S, {.Control})
	opened := app.export_quality_showing(a, .Clip, .Save)
	if !testing.expectf(t, opened, "%s: Ctrl+S did not open the quality popup", name) {return}
	plans := a.export_quality.plans
	testing.expectf(t, plans[.Original].expected_bytes > 0, "%s: the clip's plans are %v", name, plans)
	tap(a, .Enter)
	closed := !app.export_quality_showing(a, .Clip, .Save)
	testing.expectf(t, closed, "%s: Enter left the quality popup open", name)
	idle :: proc(a: ^app.App) -> bool {return !app.jobs_busy(a)}
	if !testing.expectf(t, pump(a, 3000, idle), "%s: the export never finished", name) {return}
	files, _ := os.read_all_directory_by_path(a.config.clips_dir, context.temp_allocator)
	saved := len(files) == 1 && strings.has_suffix(files[0].name, "_clip.mp4")
	testing.expectf(t, saved, "%s: the clips folder holds %v", name, files)
}

// The time on the Buffer timeline under window x, as a press there finds it.
@(private = "file")
track_time_at :: proc(a: ^app.App, x: f32) -> i64 {
	tl := &a.timeline
	sec := timeline.view_sec(tl.view, app.timeline_scale(a), tl.track.width, x - tl.track.x)
	return timeline.pos_to_abs(a.track, clamp(sec, 0, a.track.total_secs))
}

// The window x of absolute time `ms` on the Buffer timeline.
@(private = "file")
track_x :: proc(a: ^app.App, ms: i64) -> f32 {
	return math.round(app.timeline_x(a, timeline.abs_to_pos_snapped(a.track, ms)))
}

// Double-clicks at `from` and, unless `to` is `from`, holds the second press and drags it to `to` in eight
// moves before releasing.
@(private = "file")
double_click_drag :: proc(a: ^app.App, from, to: [2]f32) {
	at :: proc(p: [2]f32) -> [2]i32 {return {i32(math.round(p.x)), i32(math.round(p.y))}}
	start := at(from)
	app.app_event(a, input.Mouse_Move_Event{window = a.window, x = start.x, y = start.y})
	pump(a, 1, nil)
	// A second after any earlier press, so the first press does not join an earlier click.
	drag_clock += 1_000_000_000
	for pressed in ([?]bool{true, false, true}) {
		drag_clock += 50_000_000
		button := input.Mouse_Button_Event {
			window  = a.window,
			button  = .Left,
			pressed = pressed,
			x       = start.x,
			y       = start.y,
			time_ns = drag_clock,
		}
		app.app_event(a, button)
		pump(a, 2, nil)
	}
	end := start
	if to != from {
		for i in 1 ..= 8 {
			end = at(from + (to - from) * f32(i) / 8)
			drag_clock += 50_000_000
			move := input.Mouse_Move_Event {
				window  = a.window,
				x       = end.x,
				y       = end.y,
				buttons = {.Left},
				time_ns = drag_clock,
			}
			app.app_event(a, move)
			pump(a, 1, nil)
		}
	}
	drag_clock += 50_000_000
	release := input.Mouse_Button_Event {
		window  = a.window,
		button  = .Left,
		x       = end.x,
		y       = end.y,
		time_ns = drag_clock,
	}
	app.app_event(a, release)
	pump(a, 3, nil)
}

/*
A double click on the timeline starts a clip there: with automatic clip bounds off the start shows alone
(captured as <name>_start) and its handle drags; with them on it opens the default end. A double click on
an event marker starts the clip under the pointer, not before the event, and leaves the playhead there.
Dragging on from the double click pulls the end out to the pointer, and back past the start it becomes the
start.
*/
@(private = "file")
clip_marks :: proc(t: ^testing.T, a: ^app.App, name: string) {
	defer a.config.auto_clip_bounds = true
	segments := app.services_segments(a)
	base := segments[0].start_ms
	track := a.timeline.track
	// Low on the track, under the event markers.
	y := track.y + track.height - 3

	a.config.auto_clip_bounds = false
	timeline.range_clear(&a.buf.range)
	x := track_x(a, base + 6500)
	double_click_drag(a, {x, y}, {x, y})
	b := a.buf.range
	want := track_time_at(a, x)
	lone := b.has_in && !b.has_out && b.in_ms == want
	testing.expectf(t, lone, "%s: the double click left in %v %v, out %v %v; want in %v", name, b.has_in, b.in_ms,
		b.has_out, b.out_ms, want)
	capture(t, a, fmt.tprintf("%s_start", name))
	moved_x := track_x(a, base + 8000)
	drag(a, {x, y}, {moved_x, y})
	// A press right after a handle's release is swallowed.
	pump(a, 10, nil)
	b = a.buf.range
	want = track_time_at(a, moved_x)
	testing.expectf(t, b.has_in && !b.has_out && b.in_ms == want, "%s: the lone start went to %v, not %v", name,
		b.in_ms, want)

	// Inside round 1 (3.5 s to 7 s), the clip gets the default end, not the round's.
	a.config.auto_clip_bounds = true
	timeline.range_clear(&a.buf.range)
	x = track_x(a, base + 4500)
	double_click_drag(a, {x, y}, {x, y})
	b = a.buf.range
	buffer_end := segments[len(segments) - 1].end_ms
	want = track_time_at(a, x)
	opened := b.has_in && b.in_ms == want && b.has_out && b.out_ms == buffer_end
	testing.expectf(t, opened, "%s: the double click made %v-%v, want %v to the buffer's end %v", name, b.in_ms,
		b.out_ms, want, buffer_end)

	// On the ACE marker, a little right of the event's time.
	timeline.range_clear(&a.buf.range)
	x = track_x(a, base + 9500) + 4
	marker_y := track.y + track.height * app.TIMELINE_MARKER_ROW
	double_click_drag(a, {x, marker_y}, {x, marker_y})
	b = a.buf.range
	want = track_time_at(a, x)
	at, _ := app.viewer_current_ms(a)
	on_marker := b.has_in && b.in_ms == want && abs(at - want) <= 5
	testing.expectf(t, on_marker, "%s: a marker double click started the clip at %v, the playhead at %v, not %v",
		name, b.in_ms, at, want)

	// Held, the double click's drag pulls the end out to the pointer.
	timeline.range_clear(&a.buf.range)
	x = track_x(a, base + 2000)
	end_x := track_x(a, base + 5000)
	double_click_drag(a, {x, y}, {end_x, y})
	b = a.buf.range
	want_in, want_out := track_time_at(a, x), track_time_at(a, end_x)
	pulled := b.has_in && b.has_out && b.in_ms == want_in && b.out_ms == want_out
	testing.expectf(t, pulled, "%s: the double-click drag made %v-%v, want %v-%v", name, b.in_ms, b.out_ms,
		want_in, want_out)

	// Back past the start, the pointer drives the start and the double click's time ends the clip.
	timeline.range_clear(&a.buf.range)
	x = track_x(a, base + 6000)
	back_x := track_x(a, base + 3000)
	double_click_drag(a, {x, y}, {back_x, y})
	b = a.buf.range
	want_in, want_out = track_time_at(a, back_x), track_time_at(a, x)
	swapped := b.has_in && b.has_out && b.in_ms == want_in && b.out_ms == want_out
	testing.expectf(t, swapped, "%s: dragged back, the clip is %v-%v, want %v-%v", name, b.in_ms, b.out_ms,
		want_in, want_out)
}

// Play clip plays the clip range from its start and pauses at its end.
@(private = "file")
play_clip :: proc(t: ^testing.T, a: ^app.App, name: string) {
	segments := app.services_segments(a)
	start := segments[1].start_ms + 500
	timeline.range_clear(&a.buf.range)
	app.mark_in(a, start)
	timeline.range_mark_out(&a.buf.range, start + 1000)
	app.viewer_play_clip(a)
	testing.expectf(t, app.viewer_playing(a), "%s: Play clip did not play", name)
	paused :: proc(a: ^app.App) -> bool {return !app.viewer_playing(a)}
	if !testing.expectf(t, pump(a, 600, paused), "%s: the clip played on past its end", name) {return}
	at, _ := app.viewer_current_ms(a)
	out := a.buf.range.out_ms
	at_end := at >= out && at < out + 500
	testing.expectf(t, at_end, "%s: Play clip paused at %v, not at the clip's end %v", name, at, out)
}

// Windowed, the cursor resting on the video hides after the Hide Cursor delay and comes back when it moves.
// Resting on the timeline, or with the setting at Off, it stays.
@(private = "file")
windowed_cursor :: proc(t: ^testing.T, a: ^app.App, name: string) {
	hidden :: proc(a: ^app.App) -> bool {return a.ui.cursor == .Hidden}
	move :: proc(a: ^app.App, at: [2]f32) {
		app.app_event(a, input.Mouse_Move_Event{window = a.window, x = i32(at.x), y = i32(at.y)})
	}
	app.viewer_set_playing(a, false)
	defer a.config.cursor_hide_ms = config.SETTINGS[.Cursor_Hide_Ms].number
	a.config.cursor_hide_ms = 250
	box := app.viewer_box(a)
	video := [2]f32{box.x + box.width / 2, box.y + box.height / 2}
	move(a, video)
	if !testing.expectf(t, pump(a, 400, hidden), "%s: the cursor resting on the video did not hide", name) {return}
	move(a, video + {4, 0})
	pump(a, 1, nil)
	testing.expectf(t, !hidden(a), "%s: moving did not bring the cursor back", name)
	track := a.timeline.track
	move(a, {track.x + track.width / 2, track.y + track.height / 2})
	testing.expectf(t, !pump(a, 60, hidden), "%s: the cursor hid on the timeline", name)
	a.config.cursor_hide_ms = 0
	move(a, video)
	testing.expectf(t, !pump(a, 60, hidden), "%s: the cursor hid with the setting off", name)
}

// Ends the de_dust2 session at a menu marker 8 s in and fits the timeline to it, as clicking its card does:
// with the playhead in it, de_dust2 is the current session, the dock offers Session and the timeline tints it.
@(private = "file")
session_zoom :: proc(t: ^testing.T, a: ^app.App, name: string) {
	base := app.services_segments(a)[0].start_ms
	menu := events.Event {
		id           = "menu",
		timestamp_ms = base + 8000,
		kind         = .Session_Change,
		label        = events.MAIN_MENU_LABEL,
		game         = "CS2",
		round        = -1,
		activity     = "menu",
	}
	events.store_add(&a.event_store, menu)
	pump(a, 3, nil)
	current := app.sessions_current(a)
	ends := current >= 0 && a.sessions[current].title == "de_dust2" && a.sessions[current].end_ms == base + 8000
	if !testing.expectf(t, ends, "%s: de_dust2 does not end at the menu", name) {
		return
	}
	app.timeline_fit_session(a)
	testing.expectf(t, a.timeline.view.zoom > 1.3, "%s: zoom %v did not fit the session", name, a.timeline.view.zoom)
	// The capture shows the whole buffer: every session's events, de_dust2 tinted as current.
	app.timeline_fit(a)
}

// Ctrl+Right or L and Ctrl+Left or H step through the timeline's events one at a time from the playhead,
// each landing before its event, even where events sit closer together than the lead-in and a lead-in
// clamps to the buffer's start.
@(private = "file")
event_jumps :: proc(t: ^testing.T, a: ^app.App, name: string) {
	if _, grouped := dense_group(t, a, name, 300); !grouped {return}
	app.viewer_set_playing(a, false)
	first_ms, last_ms, _ := timeline.track_span(a.track)
	// Not frame scratch: the pumps below free that. With no category skipped, H and L stop at every time of
	// a listed event on the track.
	times := make([dynamic]i64)
	defer delete(times)
	for e in app.scoped_events(a) {
		at := e.timestamp_ms
		if at < first_ms || at > last_ms || slice.contains(times[:], at) {continue}
		append(&times, at)
	}
	if !testing.expectf(t, len(times) >= 6, "%s: only %d events to step through", name, len(times)) {return}
	jump :: proc(a: ^app.App, key: input.Key, modifiers: input.Modifiers) {
		app.app_event(a, input.Key_Event{window = a.window, key = key, modifiers = modifiers, pressed = true})
		pump(a, 3, nil)
		app.app_event(a, input.Key_Event{window = a.window, key = key, modifiers = modifiers, pressed = false})
		pump(a, 2, nil)
	}
	app.viewer_seek_ms(a, times[0] - 1)
	pump(a, 3, nil)
	// Ctrl+Right for the first three, L for the next three.
	for want, i in times[:6] {
		if i < 3 {jump(a, .Arrow_Right, {.Control})} else {jump(a, .L, {})}
		at, _ := app.viewer_current_ms(a)
		landed := a.viewer.event_ms == want && at <= want && at >= want - app.EVENT_PREROLL_MS
		testing.expectf(t, landed, "%s: jump %d landed at %d for event %d, want before %d", name, i, at, a.viewer.event_ms, want)
	}
	jump(a, .Arrow_Left, {.Control})
	testing.expectf(t, a.viewer.event_ms == times[4], "%s: Ctrl+Left went to %d, want %d", name, a.viewer.event_ms, times[4])
	jump(a, .H, {})
	testing.expectf(t, a.viewer.event_ms == times[3], "%s: H went to %d, want %d", name, a.viewer.event_ms, times[3])
}

// L from just after round 3's start jumps before its ACE and the ribbon names it: at the bottom of the video
// in the window, then at the bottom of the screen in fullscreen with the dock hidden. The windowed one is
// captured as <name>_windowed.
@(private = "file")
event_ribbon :: proc(t: ^testing.T, a: ^app.App, name: string) {
	app.viewer_set_playing(a, false)
	base := app.services_segments(a)[0].start_ms
	app.viewer_seek_ms(a, base + 7600)
	pump(a, 3, nil)
	app.app_event(a, input.Key_Event{window = a.window, key = .L, pressed = true})
	pump(a, 3, nil)
	app.app_event(a, input.Key_Event{window = a.window, key = .L, pressed = false})
	// mpv draws the seeked frame within a few hundred milliseconds.
	pump(a, 60, nil)
	ribbon := a.event_ribbon.rect
	shown := a.viewer.event_ms == base + 9500 && ribbon.height > 0
	if !testing.expectf(t, shown, "%s: no ribbon for the ACE", name) {return}
	box := app.viewer_box(a)
	video_bottom := box.y + box.height
	inside := ribbon.y >= box.y && ribbon.y + ribbon.height <= video_bottom
	low := ribbon.y + ribbon.height >= video_bottom - 40 * a.scale
	testing.expectf(t, inside && low, "%s: ribbon %v is not at the bottom of the video %v", name, ribbon, box)
	capture(t, a, fmt.tprintf("%s_windowed", name))

	a.config.fullscreen_dock_pinned = false
	app.app_toggle_fullscreen(a)
	middle := [2]i32{a.width / 2, a.height / 2}
	app.app_event(a, input.Mouse_Move_Event{window = a.window, x = middle.x, y = middle.y})
	pump(a, 30, nil)
	ribbon = a.event_ribbon.rect
	bottom := ribbon.height > 0 && ribbon.y + ribbon.height >= f32(a.height) - 40 * a.scale
	testing.expectf(t, bottom, "%s: fullscreen ribbon %v is not at the bottom of %d", name, ribbon, a.height)
}

// Where frame_key_hold's hold started.
@(private = "file")
hold_start_ms: i64

// Holds `,`: past the hold delay the viewer plays backward at the configured 25 %, and releasing it pauses
// where it got to.
@(private = "file")
frame_key_hold :: proc(t: ^testing.T, a: ^app.App, name: string) {
	start, _ := app.viewer_current_ms(a)
	hold_start_ms = start
	app.app_event(a, input.Key_Event{window = a.window, key = .Comma, pressed = true})
	pump(a, 10, nil)
	app.app_event(a, input.Key_Event{window = a.window, key = .Comma, pressed = true, repeat = true})
	playing :: proc(a: ^app.App) -> bool {return app.viewer_frame_key_playing(a)}
	if !testing.expectf(t, pump(a, 100, playing), "%s: holding , did not start playing", name) {return}
	// mpv turns round before it plays backward, decoding again from a keyframe up to 3 s back, which took
	// 1.5 s under load; the key stays down until the playhead went clearly past a single frame step (1/30 s).
	went_back :: proc(a: ^app.App) -> bool {
		at, _ := app.viewer_current_ms(a)
		return hold_start_ms - at > 80
	}
	testing.expectf(t, pump(a, 500, went_back), "%s: holding , did not play backward", name)
	app.app_event(a, input.Key_Event{window = a.window, key = .Comma, pressed = false})
	pump(a, 10, nil)
	testing.expectf(t, !app.viewer_frame_key_playing(a), "%s: releasing , did not stop", name)
	stopped, _ := app.viewer_current_ms(a)
	back := start - stopped
	testing.expectf(t, back > 80 && back < 1500, "%s: moved back %d ms", name, back)
	// The hold plays without the audio track, which comes back once mpv has turned round, leaving the frame.
	audio_back :: proc(a: ^app.App) -> bool {
		id: i64
		track := mpv.lib.get_property(a.viewer.player.handle, "current-tracks/audio/id", .Int64, &id)
		return mpv.Mpv_Error(track) == .Success
	}
	testing.expectf(t, pump(a, 100, audio_back), "%s: the sound did not come back after the hold", name)
	pump(a, 30, nil)
	after, _ := app.viewer_current_ms(a)
	testing.expectf(t, after == stopped, "%s: still moving after release (%d -> %d)", name, stopped, after)

	// Holding Space plays at 2x while held and pauses again on release; a tap toggles play.
	space :: proc(a: ^app.App, pressed: bool) {
		app.app_event(a, input.Key_Event{window = a.window, key = .Space, pressed = pressed})
	}
	space(a, true)
	// mpv reports the new speed a poll or two after it is set.
	fast :: proc(a: ^app.App) -> bool {return app.viewer_playing(a) && viewer_speed(a) == 2}
	if !testing.expectf(t, pump(a, 100, fast), "%s: holding Space did not play at 2x", name) {return}
	testing.expectf(t, app.viewer_playing(a), "%s: holding Space is not playing", name)
	space(a, false)
	pump(a, 20, nil)
	testing.expectf(t, !app.viewer_playing(a), "%s: releasing Space did not pause again", name)
	testing.expect_value(t, viewer_speed(a), 1)
	space(a, true)
	pump(a, 2, nil)
	space(a, false)
	pump(a, 2, nil)
	testing.expectf(t, app.viewer_playing(a), "%s: tapping Space did not play", name)
	app.viewer_set_playing(a, false)

	// A click on the track only seeks: it never sets the clip, though it lands in a round.
	round: events.Round_Block
	for session in a.sessions {
		if len(session.rounds) > 1 {round = session.rounds[1]}
	}
	if !testing.expectf(t, round.end_ms > round.start_ms, "%s: no second round", name) {return}
	tl := a.timeline
	mid := (round.start_ms + round.end_ms) / 2
	sec := timeline.abs_to_pos_snapped(a.track, mid)
	x := app.timeline_x(a, sec)
	y := tl.track.y + tl.track.height * 0.15
	timeline.range_clear(&a.buf.range)
	for pressed in ([2]bool{true, false}) {
		drag_clock += 1_000_000_000
		e := input.Mouse_Button_Event {
			window  = a.window,
			button  = .Left,
			pressed = pressed,
			x       = i32(x),
			y       = i32(y),
			time_ns = drag_clock,
		}
		app.app_event(a, e)
		pump(a, 2, nil)
	}
	unset := !a.buf.range.has_in && !a.buf.range.has_out
	testing.expectf(t, unset, "%s: a track click set the clip", name)
}

// Adds a run of ten events within 2.7 s beside the scene's isolated ones, then hovers their marker group at
// 1x so its popover shows in the capture.
@(private = "file")
dense_hover :: proc(t: ^testing.T, a: ^app.App, name: string) {
	group, grouped := dense_group(t, a, name, 300)
	if !grouped {return}
	at := [2]f32{group.pill.x + group.pill.width / 2, group.pill.y + group.pill.height / 2}
	app.app_event(a, input.Mouse_Move_Event{window = a.window, x = i32(at.x), y = i32(at.y)})
	pump(a, 3, nil)
	members := len(a.timeline.group_members)
	listed := members >= 5 && len(popover_rows(a)) == members
	if !testing.expectf(t, listed, "%s: the popover did not list the dense run (%d events)", name, members) {
		return
	}
	first_ms := a.timeline.group_members[0].ms

	// A click on the pill seeks before its first event, as a single marker does; the popover stays while
	// the pointer rests on the pill.
	for pressed in ([2]bool{true, false}) {
		click := input.Mouse_Button_Event {
			window  = a.window,
			button  = .Left,
			pressed = pressed,
			x       = i32(at.x),
			y       = i32(at.y),
		}
		app.app_event(a, click)
		pump(a, 2, nil)
	}
	pump(a, 3, nil)
	at_ms, _ := app.viewer_current_ms(a)
	after := at_ms > first_ms
	testing.expectf(t, !after, "%s: the click left the playhead at %d, after %d", name, at_ms, first_ms)
	testing.expectf(t, len(popover_rows(a)) == members, "%s: the popover closed", name)
}

// Adds a dense run of events `step_ms` apart to the timeline, fitted to the whole buffer, and returns the
// marker group nearest the run's middle.
@(private = "file")
dense_group :: proc(t: ^testing.T, a: ^app.App, name: string, step_ms: i64) -> (group: app.Timeline_Group, ok: bool) {
	base := app.services_segments(a)[0].start_ms
	kinds := [?]events.Kind {
		.Kill, .Headshot, .Kill, .Multikill_3k, .Kill, .Death, .Kill, .Headshot, .Mvp, .Kill,
	}
	for kind, i in kinds {
		e := events.Event {
			id           = fmt.tprintf("dense-%d", i),
			timestamp_ms = base + 1000 + i64(i) * step_ms,
			kind         = kind,
			label        = fmt.tprintf("Dense event %d", i + 1),
			game         = "CS2",
			map_name     = "de_dust2",
			mode         = "competitive",
			round        = 0,
			activity     = "playing",
		}
		events.store_add(&a.event_store, e)
	}
	app.timeline_fit(a)
	pump(a, 5, nil)
	middle_ms := base + 1000 + i64(len(kinds) - 1) * step_ms / 2
	x := app.timeline_x(a, timeline.abs_to_pos_snapped(a.track, middle_ms))
	nearest := max(f32)
	for g in a.timeline.groups {
		if d := abs(g.pill.x + g.pill.width / 2 - x); d < nearest {
			group, ok, nearest = g, true, d
		}
	}
	ok = testing.expectf(t, ok, "%s: the dense run is not grouped", name)
	return
}

// The rows of the group popover as drawn last frame, top to bottom. Frame scratch.
@(private = "file")
popover_rows :: proc(a: ^app.App) -> []app.Rect {
	rows := make([dynamic]app.Rect, context.temp_allocator)
	for i := 0; ; i += 1 {
		found := false
		for g in a.ui.regions {
			if g.id == app.id_of("timeline.popover.row", i) {
				append(&rows, g.rect)
				found = true
				break
			}
		}
		if !found {return rows[:]}
	}
}

// Fullscreen panels come out while the pointer is in the area they cover and go as soon as it leaves; the
// dock stays while the pointer is on a group popover above it; a pinned dock stays with the video fitted
// above it, and the resting cursor still hides over the video. Each panel, fully out, is captured as
// <name>_left, <name>_right and <name>_dock.
@(private = "file")
fullscreen_panels :: proc(t: ^testing.T, a: ^app.App, name: string) {
	move :: proc(a: ^app.App, x, y: f32) {
		app.app_event(a, input.Mouse_Move_Event{window = a.window, x = i32(x), y = i32(y)})
		pump(a, 3, nil)
	}
	settled :: proc(a: ^app.App) -> bool {
		for slide in a.fullscreen.slide {
			if slide.value != 0 && slide.value != 1 {return false}
		}
		return true
	}
	w, h := f32(a.width), f32(a.height)
	dock_top := app.fullscreen_panel_area(a, .Bottom).y
	only :: proc(panel: app.Fullscreen_Panel) -> (shown: [app.Fullscreen_Panel]bool) {
		shown[panel] = true
		return
	}
	// Well inside the rail's width, not just at the edge.
	move(a, 150 * a.scale, h / 2)
	shown := a.fullscreen.shown
	testing.expectf(t, shown == only(.Left), "%s: inside the left rail's area, panels %v", name, shown)
	pump(a, 100, settled)
	capture(t, a, fmt.tprintf("%s_left", name))
	move(a, w - 150 * a.scale, h / 2)
	shown = a.fullscreen.shown
	testing.expectf(t, shown == only(.Right), "%s: inside the right rail's area, panels %v", name, shown)
	pump(a, 100, settled)
	capture(t, a, fmt.tprintf("%s_right", name))
	// The bottom-left corner is the dock's area: the rail goes at once.
	move(a, 2, h - 2)
	shown = a.fullscreen.shown
	testing.expectf(t, shown == only(.Bottom), "%s: in the bottom corner, panels %v", name, shown)
	pump(a, 100, settled)
	capture(t, a, fmt.tprintf("%s_dock", name))
	move(a, w / 2, h / 2)
	testing.expectf(t, a.fullscreen.shown == {}, "%s: over the video, panels %v", name, a.fullscreen.shown)

	// A volume key brings the dock out for the Settings' duration, here its 1 s minimum rather than the 3 s
	// default.
	defer a.config.fullscreen_flash_ms = config.SETTINGS[.Fullscreen_Flash_Ms].number
	a.config.fullscreen_flash_ms = config.SETTINGS[.Fullscreen_Flash_Ms].min
	flashed := time.tick_now()
	tap(a, .Arrow_Up)
	shown = a.fullscreen.shown
	testing.expectf(t, shown == only(.Bottom), "%s: after a volume key, panels %v", name, shown)
	gone :: proc(a: ^app.App) -> bool {return !a.fullscreen.shown[.Bottom]}
	testing.expectf(t, pump(a, 300, gone), "%s: the dock a volume key brought out stayed", name)
	lasted := time.tick_since(flashed)
	in_time := lasted >= 900 * time.Millisecond && lasted < 2500 * time.Millisecond
	testing.expectf(t, in_time, "%s: a volume key showed the dock for %v, not 1 s", name, lasted)
	// The pointer entering the flashed dock ends the flash: the dock stays while it is there, and goes as
	// soon as it leaves.
	tap(a, .Arrow_Down)
	move(a, w / 2, h - 2)
	pump(a, 120, nil)
	testing.expectf(t, a.fullscreen.shown[.Bottom], "%s: the dock hid under the pointer", name)
	move(a, w / 2, h / 2)
	testing.expectf(t, a.fullscreen.shown == {}, "%s: leaving the dock, panels %v", name, a.fullscreen.shown)
	// Add to Editor brings the right rail out.
	app.buffer_action_run(a, .Add_To_Editor)
	pump(a, 1, nil)
	shown = a.fullscreen.shown
	testing.expectf(t, shown == only(.Right), "%s: after Add to Editor, panels %v", name, shown)
	testing.expectf(t, pump(a, 300, proc(a: ^app.App) -> bool {return a.fullscreen.shown == {}}),
		"%s: the right rail Add to Editor brought out stayed", name)

	// Over a group pill, then up onto its popover above the dock: the dock stays.
	// The fullscreen track is wider, so the run is closer together to group.
	move(a, w / 2, h - 2)
	group, grouped := dense_group(t, a, name, 50)
	if !grouped {return}
	move(a, group.pill.x + group.pill.width / 2, group.pill.y + group.pill.height / 2)
	rows := popover_rows(a)
	if !testing.expectf(t, len(rows) > 0, "%s: the popover did not open", name) {return}
	row := rows[0]
	testing.expectf(t, row.y + row.height / 2 < dock_top, "%s: the popover's first row is on the dock", name)
	move(a, row.x + row.width / 2, row.y + row.height / 2)
	testing.expectf(t, len(popover_rows(a)) > 0, "%s: the popover closed on its way up", name)
	shown = a.fullscreen.shown
	testing.expectf(t, shown == only(.Bottom), "%s: on the open popover, panels %v", name, shown)

	// Pinned, the dock stays over the video's resting pointer, the video ends above it and the cursor hides.
	app.fullscreen_toggle_pin(a)
	move(a, w / 2, h / 4)
	testing.expectf(t, a.fullscreen.shown[.Bottom], "%s: the pinned dock hid", name)
	box := app.viewer_box(a)
	testing.expectf(t, box.y + box.height <= dock_top, "%s: the video %v runs under the dock at %v", name, box, dock_top)
	hidden :: proc(a: ^app.App) -> bool {return a.ui.cursor == .Hidden}
	testing.expectf(t, pump(a, 400, hidden), "%s: the resting cursor did not hide with the dock pinned", name)
}

// The thumbnail picture serial timeline_thumbnail waits to see pass.
@(private = "file")
thumbnail_serial: u64

// Hovering the bare track, above the markers, shows the thumbnail of the hovered time once the pointer
// rests, exact to a 30 fps frame, and moving along the track brings it to the new time; the playhead stays.
// The picture comes as pixels fitting the thumbnail. The capture shows the second one.
@(private = "file")
timeline_thumbnail :: proc(t: ^testing.T, a: ^app.App, name: string) {
	playhead, _ := app.viewer_current_ms(a)
	tl := a.timeline
	y := tl.track.y + 3 * a.scale
	for share in ([2]f32{0.2, 0.8}) {
		x := math.round(tl.track.x + tl.track.width * share)
		sec := timeline.view_sec(tl.view, app.timeline_scale(a), tl.track.width, x - tl.track.x)
		want := timeline.pos_to_abs(a.track, sec)
		app.app_event(a, input.Mouse_Move_Event{window = a.window, x = i32(x), y = i32(y)})
		exact :: proc(a: ^app.App) -> bool {
			hover, hovered := app.timeline_hover(a)
			th := &a.thumbnail
			return hovered && th.exact && th.pictured && !th.player.state.loading && th.sought_ms == hover.ms
		}
		if !testing.expectf(t, pump(a, 600, exact), "%s: no exact thumbnail at %.1f", name, share) {return}
		th := &a.thumbnail
		// The exact frame's picture arrives a few turns after it is asked for.
		thumbnail_serial = th.player.picture.serial
		arrived :: proc(a: ^app.App) -> bool {return a.thumbnail.player.picture.serial > thumbnail_serial}
		if !testing.expectf(t, pump(a, 200, arrived), "%s: no picture at %.1f", name, share) {return}
		hover, _ := app.timeline_hover(a)
		testing.expectf(t, hover.ms == want, "%s: hovered %d, want %d", name, hover.ms, want)
		secs, _ := app.buffer_parts_secs(th.parts[:], want)
		got := th.player.state.time_pos
		testing.expectf(t, abs(got - secs) <= 0.034, "%s: the thumbnail is at %.3f s, want %.3f s", name, got, secs)
		picture := th.player.picture
		fits := picture.width <= th.size.x && picture.height <= th.size.y &&
			(picture.width == th.size.x || picture.height == th.size.y)
		testing.expectf(t, fits, "%s: a %dx%d picture for a %v thumbnail", name, picture.width, picture.height, th.size)
		testing.expectf(t, len(picture.pixels) == picture.width * picture.height * 4, "%s: picture size", name)
	}
	at, _ := app.viewer_current_ms(a)
	testing.expectf(t, at == playhead, "%s: hovering moved the playhead from %d to %d", name, playhead, at)
	// The pictures' images leave the viewer's picture alone: uploading one after mpv had drawn blanked it.
	app.app_frame(a)
	surface := host.surface_get(a.surface)
	if !testing.expectf(t, surface != nil, "%s: no surface", name) {return}
	bgra, err := render.surface_read_pixels(a.device, surface, context.temp_allocator)
	if !testing.expectf(t, err == .None, "%s: reading the frame failed: %v", name, err) {return}
	box := app.viewer_box(a)
	lit := 0
	for row in 1 ..< 8 {
		for column in 1 ..< 8 {
			x := int(box.x + box.width * f32(column) / 8)
			y := int(box.y + box.height * f32(row) / 8)
			i := (y * int(a.width) + x) * 4
			if int(bgra[i]) + int(bgra[i + 1]) + int(bgra[i + 2]) > 150 {lit += 1}
		}
	}
	testing.expectf(t, lit > 10, "%s: the viewer went dark under the thumbnail (%d of 49 points lit)", name, lit)
}

// The settings form takes typing: a click focuses the clipboard limit field, Ctrl+A selects it, and keys
// typed before the next frame land in order, a Backspace among them. The form scrolls under the wheel while
// its Save button stays inside the window; it is scrolled back to the top for the capture.
@(private = "file")
settings_typing :: proc(t: ^testing.T, a: ^app.App, name: string) {
	pump(a, 3, nil)
	region :: proc(a: ^app.App, key: string) -> (r: app.Rect, found: bool) {
		for g in a.ui.regions {
			if g.id == app.id_of(key) {return g.rect, true}
		}
		return
	}
	limit, found := region(a, "settings.copy_limit")
	if !testing.expectf(t, found, "%s: the clipboard limit field was not drawn", name) {return}
	at := [2]i32{i32(limit.x + limit.width / 2), i32(limit.y + limit.height / 2)}
	for pressed in ([2]bool{true, false}) {
		click := input.Mouse_Button_Event{window = a.window, button = .Left, pressed = pressed, x = at.x, y = at.y}
		app.app_event(a, click)
		pump(a, 1, nil)
	}
	app.app_event(a, input.Key_Event{window = a.window, key = .A, modifiers = {.Control}, pressed = true})
	keys := [?]struct {
		key:  input.Key,
		text: string,
	}{{.Digit_4, "4"}, {.Digit_4, "4"}, {.Digit_5, "5"}, {.Digit_7, "7"}, {.Backspace, ""}, {.Digit_6, "6"}}
	for k in keys {app.app_event(a, input.Key_Event{window = a.window, key = k.key, pressed = true, text = k.text})}
	pump(a, 2, nil)
	typed := app.field_text(&a.settings.text[.Copy_Limit_Mb])
	testing.expectf(t, typed == "4456", "%s: the clipboard limit field holds %q after typing 4456", name, typed)

	s := &a.settings.scroll
	testing.expectf(t, s.content > limit.height * 10, "%s: the form is %.0f px tall", name, s.content)
	wheel :: proc(a: ^app.App, at: [2]i32, notches: f32) {
		app.app_event(a, input.Mouse_Wheel_Event{window = a.window, x = at.x, y = at.y, delta_y = notches})
		pump(a, 2, nil)
	}
	wheel(a, at, -20)
	testing.expectf(t, s.offset > 0, "%s: the wheel did not scroll the form", name)
	save, shown := region(a, "settings.save")
	inside := shown && save.y >= 0 && save.y + save.height <= f32(a.height)
	testing.expectf(t, inside, "%s: Save Settings is at %v, outside the window", name, save)
	wheel(a, at, 20)
	testing.expectf(t, s.offset == 0, "%s: the form did not scroll back to the top", name)
}

// Gives the app `frames` turns of its loop, a frame each, stopping early once `done` holds; reports whether it
// did (always true without `done`).
@(private = "file")
pump :: proc(a: ^app.App, frames: int, done: proc(a: ^app.App) -> bool) -> bool {
	for _ in 0 ..< frames {
		a.dirty = true
		app.app_tick(a)
		free_all(context.temp_allocator)
		if done != nil && done(a) {return true}
		time.sleep(10 * time.Millisecond)
	}
	return done == nil
}

@(private = "file")
viewer_shows :: proc(a: ^app.App) -> bool {
	return a.viewer.target.has_frame && !a.viewer.player.state.loading
}

// The speed mpv plays the viewer at now.
@(private = "file")
viewer_speed :: proc(a: ^app.App) -> f64 {
	speed: f64
	_ = mpv.lib.get_property(a.viewer.player.handle, "speed", .Double, &speed)
	return speed
}

@(private = "file")
editor_shows :: proc(a: ^app.App) -> bool {
	_, _, ok := app.editor_video_image(a)
	return ok
}

// Renders one more frame, checks that it is not one flat colour and writes it as a PNG capture.
@(private = "file")
capture :: proc(t: ^testing.T, a: ^app.App, name: string) {
	app.app_frame(a)
	surface := host.surface_get(a.surface)
	if !testing.expectf(t, surface != nil, "%s: no surface", name) {return}
	bgra, err := render.surface_read_pixels(a.device, surface, context.allocator)
	defer delete(bgra)
	if !testing.expectf(t, err == .None, "%s: reading the frame failed: %v", name, err) {return}
	uniform := true
	for i := 4; i + 4 <= len(bgra); i += 4 {
		if bgra[i] != bgra[0] || bgra[i + 1] != bgra[1] || bgra[i + 2] != bgra[2] {
			uniform = false
			break
		}
	}
	testing.expectf(t, !uniform, "%s: the frame is one flat colour", name)
	img, image_error := pixels.image_from_bgra(bgra, int(a.width), {0, 0, int(a.width), int(a.height)})
	if !testing.expectf(t, image_error == .None, "%s: converting the frame failed", name) {return}
	defer pixels.image_destroy(&img)
	path := fmt.tprintf("%s/%s.png", CAPTURES, name)
	testing.expectf(t, pixels.png_write(path, img) == .None, "%s: writing %s failed", name, path)
}

// Fills the app with the generated buffer and a CS2 session over it: three rounds with kills, a 3K, an ace, a
// plant and a bookmark; selects the session, marks a 3 s range and queues two montage parts.
@(private = "file")
load_scene :: proc(t: ^testing.T, a: ^app.App, media: string) -> bool {
	cache: buffer.Probe_Cache
	buffer.cache_init(&cache, &a.tools)
	now := time.time_to_unix_nano(time.now()) / i64(time.Millisecond)
	summary := buffer.scan(media, &cache, false, now)
	buffer.cache_destroy(&cache)
	if !testing.expectf(t, len(summary.segments) == SEGMENTS, "scanned %d segments", len(summary.segments)) {
		buffer.summary_destroy(&summary)
		return false
	}
	a.services.snapshot = recorder.Snapshot{buffer = summary, scanned_ms = now}
	base := summary.oldest_ms
	Spec :: struct {
		at:    i64,
		kind:  events.Kind,
		label: string,
		round: int,
		kills: int,
	}
	specs := [?]Spec {
		{200, .Session_Change, "de_dust2", -1, 0},
		{500, .Round_Start, "Round start", 0, 0},
		{1500, .Kill, "AK-47", 0, 1},
		{2200, .Headshot, "AK-47 HS", 0, 1},
		{3000, .Round_End, events.ROUND_WON_LABEL, 0, 0},
		{3500, .Round_Start, "Round start", 1, 0},
		{4500, .Kill, "M4A1-S", 1, 1},
		{5000, .Multikill_3k, "3K", 1, 3},
		{6000, .Bomb_Planted, "Bomb planted", 1, 0},
		{7000, .Round_End, events.ROUND_LOST_LABEL, 1, 0},
		{7500, .Round_Start, "Round start", 2, 0},
		{9500, .Multikill_5k, "ACE", 2, 5},
		{10500, .Round_End, events.ROUND_WON_LABEL, 2, 0},
		{11000, .Bookmark, "Bookmark", -1, 0},
	}
	for spec, i in specs {
		e := events.Event {
			id           = fmt.tprintf("event-%d", i),
			timestamp_ms = base + spec.at,
			kind         = spec.kind,
			label        = spec.label,
			game         = "CS2",
			map_name     = "de_dust2",
			mode         = "competitive",
			round        = spec.round,
			activity     = "playing",
			kills        = spec.kills,
		}
		events.store_add(&a.event_store, e)
	}
	// services_poll rebuilds the sessions after the store changed, as after a GSI event.
	app.services_poll(a)
	dust2 := false
	for session in a.sessions {
		if session.title == "de_dust2" {dust2 = true}
	}
	testing.expect(t, dust2, "no de_dust2 session was derived")
	app.mark_in(a, base + 4000)
	timeline.range_mark_out(&a.buf.range, base + 7000)
	_ = montage.add_part(&a.montage, base + 1000, base + 3000, "Round 1")
	_ = montage.add_part(&a.montage, base + 5000, base + 8000, "3K")
	return true
}

// Writes SEGMENTS test-pattern segments with a tone into `dir`, each created SEGMENT_MS after the last from
// `base`, as OBS's split recording would leave them. False when ffmpeg cannot run.
@(private = "file")
make_segments :: proc(t: ^testing.T, dir: string, base: i64) -> bool {
	if os.make_directory_all(dir) != nil {return false}
	for i in 0 ..< SEGMENTS {
		path := fmt.tprintf("%s/segment_%d.mp4", dir, i + 1)
		source := "testsrc2=size=320x180:rate=30"
		tone := fmt.tprintf("sine=frequency=%d:sample_rate=48000", 330 + 110 * i)
		state, stdout, stderr, exec_error := os.process_exec(
			{
				command = {
					"ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
					"-f", "lavfi", "-i", source,
					"-f", "lavfi", "-i", tone,
					"-t", "4", "-pix_fmt", "yuv420p", "-c:v", "libx264", "-c:a", "aac", path,
				},
			},
			context.allocator,
		)
		delete(stdout)
		defer delete(stderr)
		if exec_error != nil {return false}
		if !testing.expectf(t, state.exit_code == 0, "ffmpeg failed: %s", string(stderr)) {return false}
		created := base + i64(i) * SEGMENT_MS
		if !set_times(t, path, created, created + SEGMENT_MS) {return false}
	}
	return true
}

// A Win32 file time for Unix milliseconds.
@(private = "file")
file_time :: proc(ms: i64) -> w.FILETIME {
	ticks := u64(ms + 11_644_473_600_000) * 10_000
	return {dwLowDateTime = w.DWORD(ticks & 0xFFFF_FFFF), dwHighDateTime = w.DWORD(ticks >> 32)}
}

// Sets a file's creation and modified times, in Unix milliseconds.
@(private = "file")
set_times :: proc(t: ^testing.T, path: string, created_ms, modified_ms: i64) -> bool {
	handle := w.CreateFileW(
		w.utf8_to_wstring(path, context.temp_allocator),
		w.FILE_WRITE_ATTRIBUTES,
		w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE,
		nil,
		w.OPEN_EXISTING,
		w.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	if !testing.expectf(t, handle != w.INVALID_HANDLE_VALUE, "could not open %s", path) {return false}
	defer w.CloseHandle(handle)
	creation, last_write := file_time(created_ms), file_time(modified_ms)
	return testing.expectf(t, bool(SetFileTime(handle, &creation, nil, &last_write)), "could not time %s", path)
}

// In the Copy popup a quality whose copy cannot fit the clipboard limit is greyed out (captured as
// <name>_copy): Enter on it copies nothing, and Down skips to the next quality that fits. The test footage
// fits any limit, so the plans are set by hand; nothing is copied, so the clipboard is left alone.
@(private = "file")
copy_too_large :: proc(t: ^testing.T, a: ^app.App, name: string) {
	app.export_quality_toggle(a, .Clip, .Copy)
	q := &a.export_quality
	limit := i64(500_000_000)
	q.plans = {
		.Original = {expected_bytes = 460_000_000, limit_bytes = limit},
		.Smaller = {expected_bytes = 460_000_000, limit_bytes = limit},
		.Compact = {expected_bytes = 200_000_000, limit_bytes = limit, fits = true},
		.Discord = {expected_bytes = 48_500_000, limit_bytes = 50_000_000, fits = true},
	}
	q.highlight = .Original
	pump(a, 3, nil)
	tap(a, .Enter)
	refused := app.export_quality_showing(a, .Clip, .Copy) && !app.jobs_busy(a)
	job := app.jobs_status(a).kind
	testing.expectf(t, refused, "%s: Enter on a quality too long to copy started a %v job", name, job)
	tap(a, .Arrow_Down)
	testing.expectf(t, q.highlight == .Compact, "%s: Down went to %v, not the Compact that fits", name, q.highlight)
	capture(t, a, fmt.tprintf("%s_copy", name))
	tap(a, .Escape)
	closed := !app.export_quality_showing(a, .Clip, .Copy)
	testing.expectf(t, closed, "%s: Escape left the Copy popup open", name)
}
