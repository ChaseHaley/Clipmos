package main

import "core:time"
import "clipmos:audiolib"
import "clipmos:buffer"
import "clipmos:config"
import "clipmos:events"
import "clipmos:gsi"
import "clipmos:montage"
import "clipmos:recorder"
import "clipmos:timeline"
import "cosmos:font"
import "cosmos:glyphs"
import "cosmos:host"
import "cosmos:input"
import "cosmos:platform"
import "cosmos:render"
import "cosmos:ui"

// Which of the two workspaces fills the window below the topbar.
View_Mode :: enum {
	Buffer,
	Editor,
}

// A rectangle in physical pixels, in window coordinates.
Rect :: render.Rect

// How app_init starts Clipmos. The zero value of `paths` resolves the real per-user folders; tests pass
// config.paths_at with temporary folders and leave `services` off, so no recorder thread or GSI server runs.
App_Options :: struct {
	paths:     config.Paths,
	services:  bool,
	// Never shows the window, for diagnosis harnesses on the real Win32 platform that must not appear on
	// the user's desktop; it adds no tray icon either. The headless platform has no desktop to show it on.
	hidden:    bool,
	// Starts hidden in the tray, or minimized when there is no tray icon (`--minimized`).
	minimized: bool,
	// Every player plays to mpv's null audio output, so no sound reaches a device, as the tests need.
	silent:    bool,
}

// The whole application. The UI thread owns every field; the services' threads only reach it through their
// inboxes, which the UI thread drains each turn.
App :: struct {
	// Platform and rendering.
	desktop:          platform.Platform,
	window:           input.Window_Id,
	driver:           render.Driver,
	device:           ^render.Device,
	// The options the current device was made with: Video when mpv can decode on it.
	device_options:   render.Device_Options,
	surface:          host.Surface,
	list:             render.Draw_List,
	width, height:    i32,
	scale:            f32,
	run:              host.Run,
	clock:            host.Clock,
	// Built by accent_update for the accent style showing, `accent`; `accent_set` once it has been.
	theme:            ui.Theme,
	accent:           Accent_Style,
	accent_set:       bool,
	fonts:            ^font.System,
	cache:            glyphs.Cache,
	// The body text at 13 DIPs, which every Text_Kind derives from, and the monospaced family for
	// timecodes (the body family when no monospaced font is installed).
	text:             ui.Text,
	mono_family:      font.Family,
	// The semantic colours the views draw with, derived from `theme`.
	colors:           Palette,
	// Whether the window has something new to show; the loop draws only then or while animating.
	dirty:            bool,
	// The window was shown, once its first frame was on it (app_show).
	shown:            bool,
	// When the loop next draws without any other cause, so clocks and live lengths keep moving.
	heartbeat:        time.Tick,
	// Which stages of app_init completed, so app_destroy undoes exactly those: the data files loaded,
	// and every area's init ran.
	loaded:           bool,
	started:          bool,
	// Data.
	paths:            config.Paths,
	config:           config.Config,
	options:          App_Options,
	recorder_service: recorder.Service,
	recorder_running: bool,
	gsi_server:       gsi.Server,
	gsi_running:      bool,
	// The latest recorder snapshot, owned (a deep copy); valid when has_snapshot.
	snapshot:         recorder.Snapshot,
	has_snapshot:     bool,
	gsi_status:       gsi.Status,
	event_store:      events.Store,
	// Rebuilt by services_derive when the events or the buffer change.
	sessions:         [dynamic]events.Session_Block,
	// The sessions kept out of the rolling buffer (buffer.Kept, ids owned), saved in kept.json.
	kept:             [dynamic]buffer.Kept,
	// Rebuilt every frame from snapshot.buffer.segments and now_ms.
	track:            timeline.Track,
	// Newest first; refreshed by the services every 3 s and after an export.
	clips:            [dynamic]buffer.Clip,
	montage:          montage.Montage,
	// The montage's undo and redo (montage_history.odin).
	history:          Montage_History,
	library:          [dynamic]audiolib.Item,
	jobs:             Jobs,
	// The audio peaks the editor timeline draws (waveform_service.odin).
	waveforms:        Waveform_Service,
	services:         Services,
	obs_setup:        Obs_Setup,
	// The updater Update in the Clipmos menu runs (update.odin).
	update:           App_Update,
	// The wall clock at the start of the frame, in Unix milliseconds.
	now_ms:           i64,
	// UI.
	mode:             View_Mode,
	ui:               Ui,
	buf:              Buffer_State,
	viewer:           Viewer,
	timeline:         Timeline_View,
	thumbnail:        Timeline_Thumbnail, // timeline_thumbnail.odin
	menu:             Timeline_Menu,
	editor:           Editor,
	settings:         Settings_View,
	overlays:         Overlays,
	topbar:           Topbar,
	rails:            Rails,
	fullscreen:       Fullscreen,      // fullscreen.odin
	// The strip naming the event a jump key went to (event_ribbon.odin).
	event_ribbon:     Event_Ribbon,
	// The quality popup of the Copy and Export buttons, and the quality last exported at (Original each launch).
	export_quality:   Export_Quality,
	// The empty viewer's setup checklist: its cached disk checks and last layout.
	setup:            Setup_Checklist,
	// The system tray icon and whether the window is hidden in it (tray.odin).
	tray:             Tray,
	// The log file and the stability and performance measurements (telemetry.odin).
	telemetry:        Telemetry,
}

// Which list the lower half of the right rail shows.
Sidebar_Tab :: enum {
	Events,
	Clips,
}

// The Buffer view's shared selection: the rails, the viewer and the dock all read and write it.
Buffer_State :: struct {
	sidebar_tab:     Sidebar_Tab,
	// The event categories hidden on the timeline and in the Events list (event_filter.odin).
	hidden_events:   events.Hidden,
	// The sessions marked with Ctrl/Shift+click for deleting several at once, owned ids.
	marked_sessions: [dynamic]string,
	in_ms, out_ms:   i64,
	has_in, has_out: bool,
}
