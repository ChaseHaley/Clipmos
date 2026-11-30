package mpv

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:log"
import "core:strings"
import win "core:sys/windows"
import "core:time"
import "cosmos:host"

// What a player makes of a file: Render draws its video on a Direct3D 11 device, Pictures decodes video only
// for player_request_picture, and Audio decodes no video at all.
Player_Kind :: enum {
	Render,
	Pictures,
	Audio,
}

// How a player decodes, where its sound goes and where it keeps compiled shaders.
Player_Options :: struct {
	kind:             Player_Kind,
	// mpv's hwdec: "d3d11va" decodes on the render device, which then needs render's Video option; "no"
	// decodes in software, as WARP needs. A Pictures player has no device to decode on, so its hwdec is
	// software or a copy mode such as "d3d11va-copy", which decodes on a device of mpv's own. Empty keeps
	// mpv's default.
	hwdec:            string,
	// mpv's ao, such as "wasapi", or "null" for silence. Empty keeps mpv's default.
	ao:               string,
	// The folder mpv keeps the shaders it compiles in. A player's first frame compiles them, which took
	// over 100 ms of the UI thread; from the cache it takes about 14. Empty keeps mpv's default.
	shader_cache_dir: string,
	// Seconds of sound mpv queues beyond the audio device's own buffer (its audio-buffer). 0 keeps mpv's
	// 0.2 s. See player_set_speed for why less helps a player whose speed changes while it plays.
	audio_buffer:     f64,
	// The loudest volume player_set_volume sends, in percent (mpv's volume-max); above 100 mpv amplifies.
	// 0 keeps mpv's 130.
	volume_max:       f64,
	// How many seconds before each step backward playback starts decoding again (mpv's
	// demuxer-backward-playback-step). It must reach back to a keyframe; mpv's 60 s default reads so much
	// high-resolution video that it overflows the demuxer queue and backward playback stalls. 0 keeps it.
	backward_step:    f64,
}

// A still picture player_request_picture brought: width x height premultiplied RGBA pixels, rows top first.
// `serial` counts the pictures, so a new one is told from the last.
Player_Picture :: struct {
	width, height: int,
	pixels:        [dynamic]u8,
	serial:        u64,
}

Error :: enum {
	None,
	// libmpv-2.dll is missing, incomplete or too old; `load` logged why.
	Library_Unavailable,
	Create_Failed,
	Option_Failed,
	Initialize_Failed,
	// mpv could not render on the device, as when its feature level is too low, or a Render player got none.
	Render_Context_Failed,
}

// What the player last heard from mpv, as of the last player_poll.
Player_State :: struct {
	// The position in the loaded file or EDL timeline, in seconds.
	time_pos:  f64,
	paused:    bool,
	// Playback reached the end; keep-open holds the last frame there.
	eof:       bool,
	// The last player_load is under way: mpv has neither loaded its file nor failed to.
	loading:   bool,
	// The file of the last player_load is loaded: between its File_Loaded and End_File events.
	loaded:    bool,
	// Why the last player_load failed, or Success.
	error:     Mpv_Error,
	// The picture at the position asked for is decoded, so rendering now shows it rather than what was there
	// before, and time_pos is that position: mpv's Playback_Restart came after the last player_load and the
	// last seek, and so did a report of the position (see player_busy).
	restarted:   bool,
	// The loaded file's first picture is decoded: restarted has held since player_load. Until then rendering
	// shows the blank between files.
	first_frame: bool,
	// The footage's frame rate as the file states it (mpv's container-fps); 0 when it states none.
	frame_rate:  f64,
}

// One mpv instance and its Direct3D 11 render context. All its procedures run on the thread that renders
// Cosmos frames. mpv's callbacks hold the address of `waker`, so a Player stays at one address from
// player_create to player_destroy.
Player :: struct {
	handle:        ^Mpv_Handle,
	// Nil unless the player is a Render one.
	render:        ^Mpv_Render_Context,
	waker:         host.Waker,
	// Owns sent.hwdec.
	allocator:     runtime.Allocator,
	state:         Player_State,
	// The texture and size the last frame went to; a different one needs a frame even when none is due.
	target:        rawptr,
	target_size:   [2]int,
	// player_load ran, so audio output may have started; see player_destroy.
	had_media:     bool,
	// The last picture player_request_picture brought; its pixels are owned with `allocator`.
	// `picture_pending` while mpv has yet to answer the last request.
	picture:         Player_Picture,
	picture_pending: bool,
	// A seek asked for while the file loads, sent once it has loaded.
	queued_seek:     Maybe(Queued_Seek),
	// A frame step asked for while a load or a seek is on its way (1 forward, -1 back, 0 none): mpv drops a
	// step it gets then, so it waits for player_poll.
	queued_step:     int,
	volume_max:    f64,
	// The values the setters last sent, so a setter sends only a change and never waits for mpv's core.
	sent:          Player_Sent,
	// Loads and seeks carry a serial as their reply_userdata. Events before the reply to the last load's
	// loadfile belong to the file it replaces, and so do those before its Start_File; a Playback_Restart
	// before the reply to the last seek belongs to an earlier one.
	serial:        u64,
	load_serial:   u64,
	load_replied:  bool,
	file_started:  bool,
	seek_serial:   u64,
	seek_replied:  bool,
	// A Playback_Restart came, whose position player_poll asks for once every event before it is taken
	// (see player_ask_position), and the reply_userdata of that query; 0 when none is awaited.
	restart_heard:   bool,
	position_serial: u64,
	// When the restart awaited began: the last seek, or the loaded file's File_Loaded.
	restart_since: time.Tick,
	// When the player last started settling (see player_settling).
	settle_since:  time.Tick,
}

// The values a player's setters last sent; mpv's own defaults until then.
@(private)
Player_Sent :: struct {
	paused, muted, backward: bool,
	audio:                   bool,
	speed, volume:           f64,
	hwdec:                   string,
}

@(private)
Queued_Seek :: struct {
	seconds: f64,
	exact:   bool,
}

// The reply_userdata of player_request_picture's command; untracked commands' replies carry 0, and loads and
// seeks carry serials above it.
@(private)
PICTURE_REPLY :: 1

/*
Not every seek ends in a Playback_Restart of its own: callers saw frame steps and decoder changes go
unreported. A player waiting this long for one after a seek, or after its file loaded, counts as restarted,
so nothing waits on it for good. Decoding a 2 s keyframe interval of 1440p60 in software took up to a second.
*/
RESTART_TIMEOUT :: 2 * time.Second

// mpv sends no event when the frame of a landed seek, a frame step or a play change becomes due, so frames
// keep coming this long after one for it to show (player_settling).
SETTLE :: 600 * time.Millisecond

// The frame rate player_frame_secs assumes for footage whose file states none: OBS records the owner's
// games at 60 fps.
DEFAULT_FRAME_RATE :: 60

// The properties a player observes; each value is the reply_userdata of its Property_Change events.
@(private)
Observed :: enum u64 {
	Time_Pos = 1,
	Pause,
	Eof_Reached,
	Frame_Rate,
}

@(private)
Observed_Property :: struct {
	name:   cstring,
	format: Mpv_Format,
}

@(private)
OBSERVED_PROPERTIES :: [Observed]Observed_Property {
	.Time_Pos    = {"time-pos", .Double},
	.Pause       = {"pause", .Flag},
	.Eof_Reached = {"eof-reached", .Flag},
	.Frame_Rate  = {"container-fps", .Double},
}

// Makes a player that calls `waker` from mpv's threads whenever it has events or a frame, so the UI loop
// wakes and calls player_poll and player_render. A Render player renders on `d3d_device`, an ID3D11Device
// such as render.device_native_handles returns; the other kinds take none. Loads libmpv first. On failure
// `p` is left empty.
@(require_results)
player_create :: proc(
	p: ^Player,
	d3d_device: rawptr,
	waker: host.Waker,
	options: Player_Options,
	allocator := context.allocator,
) -> Error {
	p^ = {waker = waker, allocator = allocator}
	p.picture.pixels.allocator = allocator
	if err := load(); err != nil {
		log.errorf("libmpv is unavailable: %v", err)
		return .Library_Unavailable
	}
	video := options.kind == .Render
	if video && d3d_device == nil {
		log.error("a rendering mpv player needs a device")
		return .Render_Context_Failed
	}
	p.handle = lib.create()
	if p.handle == nil {return .Create_Failed}
	ok := false
	defer if !ok {player_destroy(p)}

	// libmpv draws only through the render API, never opens a window or reads keys, prints nothing and
	// holds the last frame at the end. video-timing-offset=0 keeps rendering from blocking the UI thread
	// until a frame's display time. An Audio player selects no video track at all. Unless told which, the
	// renderer loads every hardware decoding interop mpv has when it starts, CUDA's among them, which took
	// 70 to 140 ms of the UI thread per player; d3d11va needs only its own and software decoding none.
	interop := ""
	switch options.hwdec {
	case "d3d11va":
		interop = "d3d11va"
	case "no", "d3d11va-copy":
		interop = "no"
	}
	p.volume_max = options.volume_max if options.volume_max > 0 else 130
	// Zero keeps mpv's own value.
	number :: proc(value: f64) -> string {return fmt.tprintf("%g", value) if value > 0 else ""}
	settings := [?][2]string {
		{"vo", "libmpv" if video else "null"},
		{"vid", "no" if options.kind == .Audio else ""},
		{"hwdec", options.hwdec},
		{"gpu-hwdec-interop", interop},
		{"ao", options.ao},
		{"keep-open", "yes"},
		{"hr-seek", "yes"},
		{"demuxer-backward-playback-step", number(options.backward_step)},
		{"idle", "yes"},
		{"osc", "no"},
		{"input-default-bindings", "no"},
		{"terminal", "no"},
		{"msg-level", "all=warn"},
		{"video-timing-offset", "0"},
		{"volume-max", number(options.volume_max)},
		{"gpu-shader-cache-dir", options.shader_cache_dir},
		{"audio-buffer", number(options.audio_buffer)},
	}
	for setting in settings {
		if setting[1] == "" {continue}
		name := strings.clone_to_cstring(setting[0], context.temp_allocator)
		value := strings.clone_to_cstring(setting[1], context.temp_allocator)
		err := Mpv_Error(lib.set_option_string(p.handle, name, value))
		// A build without Lua has no osc option, which only matters in that it is already off.
		if err == .Option_Not_Found {
			log.warnf("mpv has no %s option", setting[0])
		} else if err != .Success {
			log.errorf("setting mpv's %s to %s failed: %s", setting[0], setting[1], error_text(err))
			return .Option_Failed
		}
	}
	if err := Mpv_Error(lib.initialize(p.handle)); err != .Success {
		log.errorf("starting mpv failed: %s", error_text(err))
		return .Initialize_Failed
	}
	if err := Mpv_Error(lib.request_log_messages(p.handle, "warn")); err != .Success {
		log.warnf("asking for mpv's log failed: %s", error_text(err))
	}
	properties := OBSERVED_PROPERTIES
	for property, which in properties {
		err := Mpv_Error(lib.observe_property(p.handle, u64(which), property.name, property.format))
		if err != .Success {log.warnf("observing mpv's %s failed: %s", property.name, error_text(err))}
	}
	lib.set_wakeup_callback(p.handle, player_wake, &p.waker)
	if video {
		init := Mpv_D3D11_Init_Params{d3d_device}
		api := RENDER_API_TYPE_D3D11
		params := [?]Mpv_Render_Param{{.Api_Type, rawptr(api)}, {.D3d11_Init_Params, &init}, {}}
		err := Mpv_Error(lib.render_context_create(&p.render, p.handle, raw_data(params[:])))
		if err != .Success {
			log.errorf("making mpv's Direct3D 11 renderer failed: %s", error_text(err))
			p.render = nil
			return .Render_Context_Failed
		}
		lib.render_context_set_update_callback(p.render, player_wake, &p.waker)
	}
	p.sent = {
		audio  = true,
		speed  = 1,
		volume = 100,
		hwdec  = strings.clone(options.hwdec, allocator),
	}
	ok = true
	return .None
}

// Frees the render context, then stops mpv. On the render thread, since freeing the context uses the
// device's immediate context.
player_destroy :: proc(p: ^Player) {
	if p.render != nil {lib.render_context_free(p.render)}
	if p.handle != nil {
		// Once mpv's WASAPI audio output has started, mpv_terminate_destroy releases one COM reference on
		// the calling thread that it never took. On the UI thread that is a reference to the single-threaded
		// apartment platform.init opened with OleInitialize, so a destroy or two would close it and break
		// OLE (drag and drop, RevokeDragDrop at exit). One CoInitializeEx here is exactly the reference mpv
		// releases, so it is never uninitialized; S_FALSE and RPC_E_CHANGED_MODE are as good as S_OK.
		if p.had_media {_ = win.CoInitializeEx(nil, .APARTMENTTHREADED)}
		lib.terminate_destroy(p.handle)
	}
	delete(p.sent.hwdec, p.allocator)
	delete(p.picture.pixels)
	p^ = {}
}

/*
Plays `url`, a file path or an edl:// URL from edl_url, in place of whatever plays now, from `start` seconds
without showing the start first. The pause state carries over, so a paused player shows the frame there.
state.loading holds until mpv has loaded the file or failed to; state.restarted follows once the frame at
`start` is decoded.
*/
player_load :: proc(p: ^Player, url: string, start: f64 = 0) {
	if p.handle == nil {return}
	p.had_media = true
	p.load_serial = player_next_serial(p)
	p.load_replied, p.file_started, p.seek_serial, p.queued_seek = false, false, 0, nil
	p.queued_step, p.restart_heard, p.position_serial = 0, false, 0
	s := &p.state
	s.loading, s.loaded, s.eof, s.error, s.restarted, s.first_frame = true, false, false, .Success, false, false
	start_option := fmt.tprintf("start=%.3f", max(start, 0))
	if err := player_send(p, p.load_serial, "loadfile", url, "replace", "-1", start_option); err != .Success {
		s.loading, s.error = false, err
	}
}

// Stops playing and unloads the file.
player_stop :: proc(p: ^Player) {
	if p.handle == nil {return}
	_ = player_send(p, 0, "stop")
	p.load_serial, p.load_replied, p.file_started, p.seek_serial, p.queued_seek = 0, false, false, 0, nil
	p.queued_step, p.restart_heard, p.position_serial = 0, false, 0
	s := &p.state
	s.loading, s.loaded, s.eof, s.restarted, s.first_frame = false, false, false, false, false
}

// Seeks to `seconds` from the start. Exact seeks decode up to that frame; inexact ones go to the nearest
// keyframe, which is fast enough to follow a dragged playhead. While a file loads, mpv cannot seek yet: the
// last seek asked for then follows once it has loaded.
player_seek :: proc(p: ^Player, seconds: f64, exact: bool) {
	if p.handle == nil {return}
	if p.state.loading {
		p.queued_seek = Queued_Seek{seconds, exact}
		return
	}
	target := fmt.tprintf("%.6f", max(seconds, 0))
	_ = player_send(p, player_mark_seek(p), "seek", target, "absolute+exact" if exact else "absolute+keyframes")
}

// Seeks exactly to the frame shown, which drops the sound mpv has queued; paused, the picture stays as it is.
// A file still loading has no sound queued yet, so then it does nothing.
player_refresh_seek :: proc(p: ^Player) {
	if p.handle == nil || p.state.loading {return}
	_ = player_send(p, player_mark_seek(p), "seek", "0", "relative+exact")
}

// Shows the next or the previous frame and pauses there. Stepping back is an exact seek; stepping forward
// plays one frame, which mpv does not report, so state.restarted stays as it was. While a load or a seek is
// on its way the step waits for it, the last one asked for counting; playing drops it.
player_step :: proc(p: ^Player, forward: bool) {
	if p.handle == nil {return}
	p.queued_step = 1 if forward else -1
	player_send_step(p)
}

/*
Whether a load, a seek or a frame step is still on its way: the position reported is the one before it,
and the picture shown may be too. A player whose file loaded but which hears no Playback_Restart for
RESTART_TIMEOUT counts as restarted (see RESTART_TIMEOUT), so this ends; player_poll notices, so keep
polling while it holds.
*/
player_busy :: proc(p: ^Player) -> bool {
	return player_in_flight(p) || p.queued_step != 0
}

// Whether frames should keep coming for the picture to catch up: the player is busy, or a seek landed, a
// frame step went out or play started or stopped less than SETTLE ago.
player_settling :: proc(p: ^Player) -> bool {
	return player_busy(p) || time.tick_since(p.settle_since) < SETTLE
}

// How long one frame of the loaded footage lasts, in seconds; DEFAULT_FRAME_RATE's when its file states no
// frame rate.
player_frame_secs :: proc(p: ^Player) -> f64 {
	rate := p.state.frame_rate
	return 1 / (rate if rate > 0 else DEFAULT_FRAME_RATE)
}

// Pauses or plays; playing drops a frame step still waiting (player_step).
player_set_pause :: proc(p: ^Player, paused: bool) {
	if p.handle == nil {return}
	if !paused {p.queued_step = 0}
	// keep-open pauses at the end of the file on its own, so the state mpv reports counts too.
	if p.sent.paused == paused && p.state.paused == paused {return}
	p.sent.paused = paused
	player_set(p, "pause", "yes" if paused else "no")
	p.settle_since = time.tick_now()
}

/*
Sets the playback speed and reports whether it changed. The sound already queued (audio-buffer plus the
device's buffer) still plays at the old speed, so the sound carries straight on, but mpv converts it to
media time with the new speed (playing_audio_pts in mpv's player/audio.c, mpv issue 13694), so the picture
is off until that sound has played: speeding up holds it, slowing down hurries it, by about the queue's
length times the change. A short options.audio_buffer keeps that to a few frames. While paused the queued
sound waits for play; player_refresh_seek drops it.
*/
player_set_speed :: proc(p: ^Player, speed: f64) -> (changed: bool) {
	if p.handle == nil || p.sent.speed == speed {return false}
	p.sent.speed = speed
	player_set(p, "speed", fmt.tprintf("%.6f", speed))
	return true
}

// Sets the volume in percent, clamped to 0 to options.volume_max.
player_set_volume :: proc(p: ^Player, volume: f64) {
	level := clamp(volume, 0, p.volume_max)
	if p.handle == nil || p.sent.volume == level {return}
	p.sent.volume = level
	player_set(p, "volume", fmt.tprintf("%.2f", level))
}

player_set_mute :: proc(p: ^Player, muted: bool) {
	if p.handle == nil || p.sent.muted == muted {return}
	p.sent.muted = muted
	player_set(p, "mute", "yes" if muted else "no")
}

/*
Sets mpv's hwdec from now on, such as "no" for software or the options.hwdec the player was made with.
mpv makes a new decoder and seeks exactly to the frame shown, by its time in the current direction: change
it only while playing forward, as backward that time is negative and the seek lands at the start.
*/
player_set_hwdec :: proc(p: ^Player, hwdec: string) {
	if p.handle == nil || p.sent.hwdec == hwdec {return}
	delete(p.sent.hwdec, p.allocator)
	p.sent.hwdec = strings.clone(hwdec, p.allocator)
	player_set(p, "hwdec", hwdec, seeks = true)
}

// Turns the audio track off, or back to mpv's choice. Turned back on while a seek is in flight, it can land
// the picture on a later keyframe, so turn it on once seeks have landed.
player_set_audio :: proc(p: ^Player, on: bool) {
	if p.handle == nil || p.sent.audio == on {return}
	p.sent.audio = on
	player_set(p, "aid", "auto" if on else "no")
}

// Plays forward or backward from now on (mpv's play-direction); turning round seeks to the frame shown.
player_set_backward :: proc(p: ^Player, backward: bool) {
	if p.handle == nil || p.sent.backward == backward {return}
	p.sent.backward = backward
	player_set(p, "play-direction", "backward" if backward else "forward", seeks = true)
}

// Has a Pictures player scale every decoded frame to fit width x height, its aspect kept, before
// player_request_picture takes it. The scaling is software's, on mpv's threads.
player_set_picture_size :: proc(p: ^Player, width, height: int) {
	if p.handle == nil {return}
	filter := fmt.tprintf("scale=w=%d:h=%d:force_original_aspect_ratio=decrease:flags=area", width, height)
	player_set(p, "vf", filter)
}

// Asks a Pictures player for the frame it shows now; player_poll puts it in p.picture when it comes.
// Commands run in order, so a seek queued after this does not change the picture.
player_request_picture :: proc(p: ^Player) {
	if p.handle == nil {return}
	p.picture_pending = player_send(p, PICTURE_REPLY, "screenshot-raw", "video", "rgba") == .Success
}

// Takes every event mpv has queued and updates p.state from them, without waiting.
player_poll :: proc(p: ^Player) {
	if p.handle == nil {return}
	for {
		event := lib.wait_event(p.handle, 0)
		#partial switch event.event_id {
		case .None:
			if p.restart_heard {
				p.restart_heard = false
				player_ask_position(p)
			}
			if p.state.loaded && !p.state.restarted && time.tick_since(p.restart_since) >= RESTART_TIMEOUT {
				log.debugf("mpv reported no restart within %v; taking it as restarted", RESTART_TIMEOUT)
				player_restarted(p)
			}
			player_send_step(p)
			return
		case .Property_Change:
			player_property(p, Observed(event.reply_userdata), (^Mpv_Event_Property)(event.data))
		case .Start_File:
			if p.load_replied {p.file_started = true}
		case .File_Loaded:
			if p.file_started && p.state.loading {
				p.state.loading, p.state.loaded = false, true
				p.restart_since = time.tick_now()
				if queued, ok := p.queued_seek.?; ok {
					p.queued_seek = nil
					player_seek(p, queued.seconds, queued.exact)
				}
			}
		case .Playback_Restart:
			if p.state.loaded && (p.seek_serial == 0 || p.seek_replied) {p.restart_heard = true}
		case .Get_Property_Reply:
			if event.reply_userdata != 0 && event.reply_userdata == p.position_serial {
				player_position_reply(p, Mpv_Error(event.error), (^Mpv_Event_Property)(event.data))
			}
		case .End_File:
			if !p.file_started {continue}
			end := (^Mpv_Event_End_File)(event.data)
			if end.reason == .Error {
				err := Mpv_Error(end.error)
				log.warnf("mpv stopped playing: %s", error_text(err))
				if p.state.loading {p.state.error = err}
			}
			p.state.loading, p.state.loaded = false, false
		case .Command_Reply:
			player_reply(p, event.reply_userdata, Mpv_Error(event.error), (^Mpv_Event_Command)(event.data))
		case .Log_Message:
			message := (^Mpv_Event_Log_Message)(event.data)
			text := strings.trim_right_space(string(message.text))
			if message.log_level <= .Error {
				log.errorf("mpv %s: %s", message.prefix, text)
			} else {
				log.warnf("mpv %s: %s", message.prefix, text)
			}
		}
	}
}

// Renders the current frame into `texture`, an ID3D11Texture2D of width x height pixels from
// render.image_target, when mpv has a new one due or the texture is not the one the last frame went to,
// and returns whether it rendered. Call it on the thread that renders Cosmos frames, between frames.
player_render :: proc(p: ^Player, texture: rawptr, width, height: int) -> bool {
	if p.render == nil || texture == nil || width < 1 || height < 1 {return false}
	flags := lib.render_context_update(p.render)
	retarget := texture != p.target || p.target_size != [2]int{width, height}
	if .Frame not_in flags && !retarget {return false}
	fbo := Mpv_D3D11_Fbo{texture}
	params := [?]Mpv_Render_Param{{.D3d11_Fbo, &fbo}, {}}
	if err := Mpv_Error(lib.render_context_render(p.render, raw_data(params[:]))); err != .Success {
		log.errorf("mpv could not render: %s", error_text(err))
		return false
	}
	p.target, p.target_size = texture, {width, height}
	return true
}

// Makes the next player_render draw even without a new frame due, as when another player drew into its
// texture since.
player_retarget :: proc(p: ^Player) {
	p.target = nil
}

// Handles the reply to a command sent with reply_userdata `id`.
@(private)
player_reply :: proc(p: ^Player, id: u64, err: Mpv_Error, command: ^Mpv_Event_Command) {
	if err != .Success {log.warnf("an mpv command failed: %s", error_text(err))}
	switch {
	case id == PICTURE_REPLY:
		p.picture_pending = false
		if err == .Success {player_take_picture(p, &command.result)}
	case id == 0:
	case id == p.load_serial:
		p.load_replied = true
		if err != .Success {p.state.loading, p.state.error = false, err}
	case id == p.seek_serial:
		p.seek_replied = true
		// A seek mpv refused brings no Playback_Restart.
		if err != .Success && p.state.loaded {player_restarted(p)}
	}
}

/*
mpv queues Playback_Restart as it happens, but an observed property's new value only once its core reads
the property, later in its loop; wait_event hands out the queued events first and the property changes
after (mpv_wait_event in mpv's player/client.c). So a time_pos read before the seek can still come after
the restart, and right after it time_pos can be the position from before the seek. The restart therefore
counts once mpv has answered a query for the position, sent when wait_event has nothing left, so the answer
comes after every older value. A position that did not change brings no Property_Change at all, so waiting
for one would not do.
*/
@(private)
player_ask_position :: proc(p: ^Player) {
	p.position_serial = player_next_serial(p)
	err := Mpv_Error(lib.get_property_async(p.handle, p.position_serial, "time-pos", .Double))
	if err != .Success {
		log.warnf("asking mpv for the position failed: %s", error_text(err))
		p.position_serial = 0
		player_restarted(p)
	}
}

@(private)
player_position_reply :: proc(p: ^Player, err: Mpv_Error, property: ^Mpv_Event_Property) {
	p.position_serial = 0
	if err == .Success && property.format == .Double {p.state.time_pos = (^f64)(property.data)^}
	player_restarted(p)
}

@(private)
player_restarted :: proc(p: ^Player) {
	p.state.restarted, p.state.first_frame = true, true
	p.settle_since = time.tick_now()
}

@(private)
player_in_flight :: proc(p: ^Player) -> bool {
	return p.state.loading || (p.state.loaded && !p.state.restarted)
}

// Sends the queued frame step once nothing is in flight that would make mpv drop it.
@(private)
player_send_step :: proc(p: ^Player) {
	if p.queued_step == 0 || player_in_flight(p) {return}
	forward := p.queued_step > 0
	p.queued_step = 0
	if forward {
		_ = player_send(p, 0, "frame-step")
	} else {
		_ = player_send(p, player_mark_seek(p), "frame-back-step")
	}
	p.settle_since = time.tick_now()
}

// Copies the RGBA image screenshot-raw returned into p.picture: a map of w, h, stride, format and data.
// Video is opaque, so its RGBA is premultiplied as it is.
@(private)
player_take_picture :: proc(p: ^Player, result: ^Mpv_Node) {
	if result.format != .Node_Map || result.u.list == nil {return}
	list := result.u.list
	width, height, stride: i64
	format: string
	data: ^Mpv_Byte_Array
	for i in 0 ..< int(list.num) {
		value := &list.values[i]
		switch string(list.keys[i]) {
		case "w":
			if value.format == .Int64 {width = value.u.int64}
		case "h":
			if value.format == .Int64 {height = value.u.int64}
		case "stride":
			if value.format == .Int64 {stride = value.u.int64}
		case "format":
			if value.format == .String {format = string(value.u.string)}
		case "data":
			if value.format == .Byte_Array {data = value.u.ba}
		}
	}
	row := int(width) * 4
	if format != "rgba" || width < 1 || height < 1 || data == nil || int(stride) < row ||
	   int(data.size) < int(stride) * int(height - 1) + row {
		log.warnf("mpv's picture is not the RGBA image asked for: %dx%d %s", width, height, format)
		return
	}
	resize(&p.picture.pixels, row * int(height))
	source := ([^]u8)(data.data)
	for y in 0 ..< int(height) {
		copy(p.picture.pixels[y * row:][:row], source[y * int(stride):][:row])
	}
	p.picture.width, p.picture.height = int(width), int(height)
	p.picture.serial += 1
}

// mpv's wakeup and render update callback, on an mpv thread: it only wakes the UI loop.
@(private)
player_wake :: proc "c" (data: rawptr) {
	host.wake((^host.Waker)(data)^)
}

@(private)
player_next_serial :: proc(p: ^Player) -> u64 {
	p.serial = max(p.serial, PICTURE_REPLY) + 1
	return p.serial
}

// Notes a seek about to be sent: the restart that follows its reply is the one it brings.
@(private)
player_mark_seek :: proc(p: ^Player) -> u64 {
	p.seek_serial, p.seek_replied = player_next_serial(p), false
	p.restart_heard, p.position_serial = false, 0
	p.state.restarted = false
	p.restart_since = time.tick_now()
	return p.seek_serial
}

// Sets the property `name` to `value` without waiting for mpv's core, which is busy while a player loads or
// plays: setting a property synchronously blocked the UI thread for tens of milliseconds. `seeks` marks a
// property whose change makes mpv seek to the frame shown, when a file is loaded.
@(private)
player_set :: proc(p: ^Player, name, value: string, seeks := false) {
	reply := player_mark_seek(p) if seeks && p.state.loaded else 0
	_ = player_send(p, reply, "set", name, value)
}

// Queues the mpv command `args` without waiting for it, its reply tagged `reply`. A failure to queue is
// returned; one to run arrives later as a Command_Reply event, which player_poll logs.
@(private)
player_send :: proc(p: ^Player, reply: u64, args: ..string) -> Mpv_Error {
	argv := make([]cstring, len(args) + 1, context.temp_allocator)
	for arg, i in args {argv[i] = strings.clone_to_cstring(arg, context.temp_allocator)}
	err := Mpv_Error(lib.command_async(p.handle, reply, raw_data(argv)))
	if err != .Success {log.warnf("queuing mpv's %s command failed: %s", args[0], error_text(err))}
	return err
}

// Records an observed property's new value; an unavailable property reads as zero or false.
@(private)
player_property :: proc(p: ^Player, which: Observed, property: ^Mpv_Event_Property) {
	switch which {
	case .Time_Pos:
		p.state.time_pos = property.format == .Double ? (^f64)(property.data)^ : 0
	case .Pause:
		p.state.paused = property_flag(property)
	case .Eof_Reached:
		p.state.eof = property_flag(property)
	case .Frame_Rate:
		p.state.frame_rate = property.format == .Double ? (^f64)(property.data)^ : 0
	}
}

@(private)
property_flag :: proc(property: ^Mpv_Event_Property) -> bool {
	if property.format != .Flag {return false}
	return (^c.int)(property.data)^ != 0
}
