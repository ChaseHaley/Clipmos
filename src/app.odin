package main

import "core:time"
import "clipmos:buffer"
import "clipmos:config"
import "clipmos:events"
import "clipmos:montage"
import "clipmos:process"
import "clipmos:timeline"
import "cosmos:font"
import "cosmos:glyphs"
import "cosmos:host"
import "cosmos:input"
import "cosmos:platform"
import "cosmos:render"
import "cosmos:ui"

View_Mode :: enum {
	Buffer,
	Editor,
}

// A rectangle in physical pixels, in window coordinates.
Rect :: render.Rect

// The zero value of `paths` resolves the real per-user folders; tests pass config.paths_at with temporary
// folders and leave `services` off, so no recorder thread or GSI server runs.
App_Options :: struct {
	paths:       config.Paths,
	services:    bool,
	// The single-instance id: APP_ID, or TEST_APP_ID for a test.
	app_id:      string,
	// Starts hidden in the tray, or minimized when there is no tray icon (`--minimized`).
	minimized:   bool,
	// Every player plays to mpv's null audio output, so no sound reaches a device, as the tests need.
	silent:      bool,
	// What the setup checklist's disk checks find, read in their place, so a test never sees the machine's
	// own OBS and FFmpeg; nil reads the disk.
	setup_probe: ^Setup_Probe,
}

// The UI thread owns every field; the services' threads only reach it through their inboxes, which the UI
// thread drains each turn.
App :: struct {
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
	look:             Look,
	glass:            Glass_State,
	fonts:            ^font.System,
	cache:            glyphs.Cache,
	// The body text at 13 DIPs, which every Text_Kind derives from.
	text:             ui.Text,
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
	paths:            config.Paths,
	// Where ffmpeg, ffprobe and yt-dlp run from; the threads running them read it through a pointer.
	tools:            process.Tools,
	config:           config.Config,
	options:          App_Options,
	event_store:      events.Store,
	sessions:         Sessions,
	// The track follows recorder snapshots and advances its live end on each tick.
	track:            timeline.Track,
	// Newest first; refreshed by the services every 3 s and after an export.
	clips:            [dynamic]buffer.Clip,
	montage:          montage.Montage,
	history:          Montage_History,
	jobs:             Jobs,
	waveforms:        Waveform_Service,
	services:         Services,
	obs_setup:        Obs_Setup,
	update:           App_Update,
	// The wall clock at the start of the tick, in Unix milliseconds.
	now_ms:           i64,
	mode:             View_Mode,
	ui:               Ui,
	clip_range:       timeline.Range,
	viewer:           Viewer,
	timeline:         Timeline_View,
	thumbnail:        Timeline_Thumbnail,
	menu:             Timeline_Menu,
	editor:           Editor,
	settings:         Settings_View,
	overlays:         Overlays,
	topbar:           Topbar,
	left_rail:        Left_Rail,
	right_rail:       Right_Rail,
	fullscreen:       Fullscreen,
	// The strip naming the event a jump key went to.
	event_ribbon:     Event_Ribbon,
	// The quality popup of the Copy and Export buttons, and the quality last exported at (Original each launch).
	export_quality:   Export_Quality,
	setup:            Setup_Checklist,
	tray:             Tray,
	telemetry:        Telemetry,
}
