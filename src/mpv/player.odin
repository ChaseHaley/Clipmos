package mpv

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:log"
import "core:strings"
import win "core:sys/windows"
import "cosmos:host"

// How a player decodes, where its sound goes and where it keeps compiled shaders.
Player_Options :: struct {
	// mpv's hwdec: "d3d11va" decodes on the render device, which then needs render's Video option; "no"
	// decodes in software, as WARP needs. Empty keeps mpv's default.
	hwdec:            string,
	// mpv's ao, such as "wasapi", or "null" for silence, as tests use. Empty keeps mpv's default.
	ao:               string,
	// The folder mpv keeps the shaders it compiles in. A player's first frame compiles them, which took
	// over 100 ms of the UI thread; from the cache it takes about 14. Empty keeps mpv's default.
	shader_cache_dir: string,
	// A player without a device decodes video anyway, for player_request_picture, rather than playing
	// audio only. Its hwdec must then be software or a copy mode such as "d3d11va-copy", which decodes on a
	// device of mpv's own.
	pictures:         bool,
	// Seconds of sound mpv queues beyond the audio device's own buffer (its audio-buffer). 0 keeps mpv's
	// 0.2 s. See player_set_speed for why less helps a player whose speed changes while it plays.
	audio_buffer:     f64,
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
	// mpv could not render on the device, as when its feature level is too low.
	Render_Context_Failed,
}

// What the player last heard from mpv, as of the last player_poll.
Player_State :: struct {
	// The position and the length of the loaded file or EDL timeline, in seconds.
	time_pos, duration: f64,
	paused:             bool,
	speed:              f64,
	// Playback reached the end; keep-open holds the last frame there.
	eof:                bool,
	// A seek is in progress.
	seeking:            bool,
	// The decoded video's size in pixels; zero without video.
	video_w, video_h:   int,
	// 0 to 100.
	volume:             f64,
	muted:              bool,
	// A file is loaded: between its File_Loaded and End_File events.
	loaded:             bool,
	// The loaded path or URL, owned by the player; empty when nothing is loaded.
	path:               string,
	// Why the last file stopped playing, or Success; a new file clears it.
	error:              Mpv_Error,
	// Playback (re)started since the last file began loading: the loaded file has decoded the frame to show
	// at its position, so rendering now shows its picture rather than the blank between files. A new file
	// clears it; Playback_Restart sets it, after a load as after every seek.
	restarted:          bool,
}

// One mpv instance and its Direct3D 11 render context. All its procedures run on the thread that renders
// Cosmos frames. mpv's callbacks hold the address of `waker`, so a Player stays at one address from
// player_create to player_destroy.
Player :: struct {
	handle:      ^Mpv_Handle,
	// Nil for an audio-only player.
	render:      ^Mpv_Render_Context,
	waker:       host.Waker,
	// Owns state.path.
	allocator:   runtime.Allocator,
	state:       Player_State,
	// The texture and size the last frame went to; a different one needs a frame even when none is due.
	target:      rawptr,
	target_size: [2]int,
	// player_load ran, so audio output may have started; see player_destroy.
	had_media:   bool,
	// The last picture player_request_picture brought; its pixels are owned with `allocator`.
	picture:     Player_Picture,
}

// The reply_userdata of player_request_picture's command; player_command's replies carry 0.
@(private)
PICTURE_REPLY :: 1

// The properties a player observes; each value is the reply_userdata of its Property_Change events.
@(private)
Observed :: enum u64 {
	Time_Pos = 1,
	Duration,
	Pause,
	Speed,
	Eof_Reached,
	Path,
	Width,
	Height,
	Seeking,
	Volume,
	Mute,
}

@(private)
Observed_Property :: struct {
	name:   cstring,
	format: Mpv_Format,
}

@(private)
observed_properties := [Observed]Observed_Property {
	.Time_Pos    = {"time-pos", .Double},
	.Duration    = {"duration", .Double},
	.Pause       = {"pause", .Flag},
	.Speed       = {"speed", .Double},
	.Eof_Reached = {"eof-reached", .Flag},
	.Path        = {"path", .String},
	.Width       = {"video-params/w", .Int64},
	.Height      = {"video-params/h", .Int64},
	.Seeking     = {"seeking", .Flag},
	.Volume      = {"volume", .Double},
	.Mute        = {"mute", .Flag},
}

// Makes a player that renders on `d3d_device`, an ID3D11Device such as render.device_native_handles
// returns, and calls `waker` from mpv's threads whenever it has events or a frame, so the UI loop wakes
// and calls player_poll and player_render. A nil device makes an audio-only player, as for a montage's
// audio tracks: it decodes no video and player_render never renders; with options.pictures it decodes
// video but shows it only through player_request_picture. Loads libmpv first. On failure `p` is left empty.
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
	p.handle = lib.create()
	if p.handle == nil {return .Create_Failed}
	ok := false
	defer if !ok {player_destroy(p)}

	// libmpv draws only through the render API, never opens a window or reads keys, prints nothing and
	// holds the last frame at the end. video-timing-offset=0 keeps rendering from blocking the UI thread
	// until a frame's display time. An audio-only player selects no video track at all. Unless told which,
	// the renderer loads every hardware decoding interop mpv has when it starts, CUDA's among them, which
	// took 70 to 140 ms of the UI thread per player; d3d11va needs only its own and software decoding none.
	video := d3d_device != nil
	pictures := !video && options.pictures
	interop := ""
	switch options.hwdec {
	case "d3d11va":
		interop = "d3d11va"
	case "no", "d3d11va-copy":
		interop = "no"
	}
	settings := [?][2]string {
		{"vo", "libmpv" if video else "null"},
		{"vid", "" if video || pictures else "no"},
		{"hwdec", options.hwdec},
		{"gpu-hwdec-interop", interop},
		{"ao", options.ao},
		{"keep-open", "yes"},
		{"hr-seek", "yes"},
		// Backward playback (a held `,`) re-reads from this far back for each step. mpv's 60 s default reads
		// so much 1440p60 recording that it overflows the demuxer queue and backward playback stalls; the
		// owner's OBS recordings have a keyframe every 2 s, so 3 s reaches one.
		{"demuxer-backward-playback-step", "3"},
		{"idle", "yes"},
		{"osc", "no"},
		{"input-default-bindings", "no"},
		{"terminal", "no"},
		{"msg-level", "all=warn"},
		{"video-timing-offset", "0"},
		// Montage audio plays at up to 300% volume: the Clip Audio volume times a part's, or an audio clip's
		// gain times its track's volume.
		{"volume-max", "300"},
		{"gpu-shader-cache-dir", options.shader_cache_dir},
		{"audio-buffer", fmt.tprintf("%.3f", options.audio_buffer) if options.audio_buffer > 0 else ""},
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
	for property, which in observed_properties {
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
	delete(p.state.path, p.allocator)
	delete(p.picture.pixels)
	p^ = {}
}

// Plays `url`, a file path or an edl:// URL from edl_url, in place of whatever plays now. The pause state
// carries over, so a paused player shows the new file's first frame.
player_load :: proc(p: ^Player, url: string) {
	p.had_media = p.handle != nil
	player_command(p, "loadfile", url, "replace")
}

// Seeks to `seconds` from the start. Exact seeks decode up to that frame; inexact ones go to the nearest
// keyframe, which is fast enough to follow a dragged playhead.
player_seek :: proc(p: ^Player, seconds: f64, exact: bool) {
	target := fmt.tprintf("%.6f", max(seconds, 0))
	player_command(p, "seek", target, "absolute+exact" if exact else "absolute+keyframes")
}

player_set_pause :: proc(p: ^Player, paused: bool) {
	player_set_flag(p, "pause", paused)
}

player_toggle_pause :: proc(p: ^Player) {
	player_command(p, "cycle", "pause")
}

/*
Sets the playback speed, clamped to 0.1 to 16 (the montage preview plays parts at up to 16x), and reports
whether it changed. The sound already queued (audio-buffer plus the device's buffer) still plays at the
old speed, so the sound carries straight on, but mpv converts it to media time with the new speed
(playing_audio_pts in mpv's player/audio.c, mpv issue 13694), so the picture is off until that sound has
played: speeding up holds it, slowing down hurries it, by about the queue's length times the change. A
short options.audio_buffer keeps that to a few frames. While paused the queued sound waits for play;
player_refresh_seek drops it.
*/
player_set_speed :: proc(p: ^Player, speed: f64) -> (changed: bool) {
	if p.handle == nil {return false}
	target := clamp(speed, 0.1, 16)
	current: f64
	if Mpv_Error(lib.get_property(p.handle, "speed", .Double, &current)) == .Success && current == target {
		return false
	}
	player_set_double(p, "speed", target)
	return true
}

// Seeks exactly to the frame shown, which drops the sound mpv has queued; paused, the picture stays as it is.
// Playback_Restart (p.state.restarted) follows when it lands.
player_refresh_seek :: proc(p: ^Player) {
	player_command(p, "seek", "0", "relative+exact")
}

/*
Sets mpv's hwdec from now on, such as "no" for software or the options.hwdec the player was made with.
mpv makes a new decoder and seeks exactly to the frame shown, by its time in the current direction: change
it only while playing forward, as backward that time is negative and the seek lands at the start.
*/
player_set_hwdec :: proc(p: ^Player, hwdec: string) {
	if p.handle == nil {return}
	value := strings.clone_to_cstring(hwdec, context.temp_allocator)
	if err := Mpv_Error(lib.set_property_string(p.handle, "hwdec", value)); err != .Success {
		log.warnf("setting mpv's hwdec failed: %s", error_text(err))
	}
}

// Sets the volume in percent, clamped to 0 to 300, the players' volume-max; above 100 mpv amplifies.
player_set_volume :: proc(p: ^Player, volume: f64) {
	player_set_double(p, "volume", clamp(volume, 0, 300))
}

// Sets whether the loaded file starts over at its end instead of holding there.
player_set_loop :: proc(p: ^Player, looping: bool) {
	if p.handle == nil {return}
	err := Mpv_Error(lib.set_property_string(p.handle, "loop-file", "inf" if looping else "no"))
	if err != .Success {log.warnf("setting mpv's loop-file failed: %s", error_text(err))}
}

player_set_mute :: proc(p: ^Player, muted: bool) {
	player_set_flag(p, "mute", muted)
}

// Has a pictures player scale every decoded frame to fit width x height, its aspect kept, before
// player_request_picture takes it. The scaling is software's, on mpv's threads.
player_set_picture_size :: proc(p: ^Player, width, height: int) {
	if p.handle == nil {return}
	filter := fmt.tprintf("scale=w=%d:h=%d:force_original_aspect_ratio=decrease:flags=area", width, height)
	value := strings.clone_to_cstring(filter, context.temp_allocator)
	err := Mpv_Error(lib.set_property_string(p.handle, "vf", value))
	if err != .Success {log.warnf("setting mpv's vf to %s failed: %s", filter, error_text(err))}
}

// Asks a pictures player for the frame it shows now; player_poll puts it in p.picture when it comes.
// Commands run in order, so a seek queued after this does not change the picture.
player_request_picture :: proc(p: ^Player) {
	if p.handle == nil {return}
	argv := [?]cstring{"screenshot-raw", "video", "rgba", nil}
	if err := Mpv_Error(lib.command_async(p.handle, PICTURE_REPLY, raw_data(argv[:]))); err != .Success {
		log.warnf("asking mpv for a picture failed: %s", error_text(err))
	}
}

// Takes every event mpv has queued and updates p.state from them, without waiting.
player_poll :: proc(p: ^Player) {
	if p.handle == nil {return}
	for {
		event := lib.wait_event(p.handle, 0)
		#partial switch event.event_id {
		case .None:
			return
		case .Property_Change:
			player_property(p, Observed(event.reply_userdata), (^Mpv_Event_Property)(event.data))
		case .Start_File:
			p.state.error = .Success
			p.state.restarted = false
		case .Playback_Restart:
			p.state.restarted = true
		case .File_Loaded:
			p.state.loaded = true
		case .End_File:
			p.state.loaded = false
			end := (^Mpv_Event_End_File)(event.data)
			if end.reason == .Error {
				p.state.error = Mpv_Error(end.error)
				log.warnf("mpv stopped playing: %s", error_text(p.state.error))
			}
		case .Command_Reply:
			err := Mpv_Error(event.error)
			if err != .Success {
				log.warnf("an mpv command failed: %s", error_text(err))
			} else if event.reply_userdata == PICTURE_REPLY {
				player_take_picture(p, &(^Mpv_Event_Command)(event.data).result)
			}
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

// Tells mpv a frame it rendered reached the screen, which helps it pace playback. Call it after every
// present that showed one of its frames, or never.
player_report_swap :: proc(p: ^Player) {
	if p.render != nil {lib.render_context_report_swap(p.render)}
}

// mpv's wakeup and render update callback, on an mpv thread: it only wakes the UI loop.
@(private)
player_wake :: proc "c" (data: rawptr) {
	host.wake((^host.Waker)(data)^)
}

// Runs the mpv command `args`, such as "frame-step" or "frame-back-step", without waiting for it.
// Failures arrive later as Command_Reply events, which player_poll logs.
player_command :: proc(p: ^Player, args: ..string) {
	if p.handle == nil || len(args) == 0 {return}
	argv := make([]cstring, len(args) + 1, context.temp_allocator)
	for arg, i in args {argv[i] = strings.clone_to_cstring(arg, context.temp_allocator)}
	if err := Mpv_Error(lib.command_async(p.handle, 0, raw_data(argv))); err != .Success {
		log.warnf("queuing mpv's %s command failed: %s", args[0], error_text(err))
	}
}

@(private)
player_set_flag :: proc(p: ^Player, name: cstring, value: bool) {
	if p.handle == nil {return}
	flag: c.int = 1 if value else 0
	if err := Mpv_Error(lib.set_property(p.handle, name, .Flag, &flag)); err != .Success {
		log.warnf("setting mpv's %s failed: %s", name, error_text(err))
	}
}

@(private)
player_set_double :: proc(p: ^Player, name: cstring, value: f64) {
	if p.handle == nil {return}
	number := value
	if err := Mpv_Error(lib.set_property(p.handle, name, .Double, &number)); err != .Success {
		log.warnf("setting mpv's %s failed: %s", name, error_text(err))
	}
}

// Turns the audio track off, or back to mpv's choice, synchronously. Turned back on while a seek is in
// flight, it can land the picture on a later keyframe, so turn it on once seeks have landed.
player_set_audio :: proc(p: ^Player, on: bool) {
	if p.handle == nil {return}
	if err := Mpv_Error(lib.set_property_string(p.handle, "aid", "auto" if on else "no")); err != .Success {
		log.warnf("setting mpv's aid failed: %s", error_text(err))
	}
}

// Plays forward or backward from now on (mpv's play-direction).
player_set_backward :: proc(p: ^Player, backward: bool) {
	if p.handle == nil {return}
	value: cstring = "backward" if backward else "forward"
	if err := Mpv_Error(lib.set_property_string(p.handle, "play-direction", value)); err != .Success {
		log.warnf("setting mpv's play-direction failed: %s", error_text(err))
	}
}

// Records an observed property's new value; an unavailable property reads as zero, false or empty.
@(private)
player_property :: proc(p: ^Player, which: Observed, property: ^Mpv_Event_Property) {
	s := &p.state
	switch which {
	case .Time_Pos:
		s.time_pos = property_double(property)
	case .Duration:
		s.duration = property_double(property)
	case .Pause:
		s.paused = property_flag(property)
	case .Speed:
		s.speed = property_double(property)
	case .Eof_Reached:
		s.eof = property_flag(property)
	case .Path:
		delete(s.path, p.allocator)
		s.path = ""
		if property.format == .String {
			s.path = strings.clone(string((^cstring)(property.data)^), p.allocator)
		}
	case .Width:
		s.video_w = property_int(property)
	case .Height:
		s.video_h = property_int(property)
	case .Seeking:
		s.seeking = property_flag(property)
	case .Volume:
		s.volume = property_double(property)
	case .Mute:
		s.muted = property_flag(property)
	}
}

@(private)
property_double :: proc(property: ^Mpv_Event_Property) -> f64 {
	if property.format != .Double {return 0}
	return (^f64)(property.data)^
}

@(private)
property_flag :: proc(property: ^Mpv_Event_Property) -> bool {
	if property.format != .Flag {return false}
	return (^c.int)(property.data)^ != 0
}

@(private)
property_int :: proc(property: ^Mpv_Event_Property) -> int {
	if property.format != .Int64 {return 0}
	return int((^i64)(property.data)^)
}
