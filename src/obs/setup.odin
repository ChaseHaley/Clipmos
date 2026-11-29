#+build windows
// Writing OBS's own settings for Clipmos's one-click setup: the dedicated Clipmos profile, its recording
// encoder settings and scene collection, and the app settings it needs (the WebSocket settings writer sits
// beside its reader in websocket_config.odin). Everything here runs only while OBS is closed, since OBS
// rewrites its settings when it exits, and only touches the files named below, never the user's other
// profiles or collections.
package obs

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "vendor:directx/dxgi"
import "clipmos:fsx"
import "clipmos:process"

// What a setup step did.
Setup_Outcome :: enum {
	// The settings were written.
	Changed,
	// Everything was already as needed; nothing was written.
	Unchanged,
	// OBS runs, so nothing was written.
	Obs_Running,
	// Reading, parsing or writing failed; the step's message says which.
	Failed,
}

// Whether an OBS process runs; setup steps take one so tests can pretend either way.
Running_Check :: #type proc() -> bool

// The sentence a setup step reports when it refused because OBS runs, which rewrites its files when it exits.
OBS_RUNNING_TEXT :: "Close OBS, then click Set Up OBS again."

// One `key=value` line of an OBS ini file and the [section] it belongs in.
Ini_Entry :: struct {
	section, key, value: string,
}

/*
What the Clipmos profile and scene collection are made for: the folder OBS records into, the recording
encoder id (encoder_for_vendor) and quality, the canvas and output size in pixels and the Display Capture
monitor (a monitor device id OBS's monitor_capture accepts; "" leaves the choice to the user).
*/
Profile_Settings :: struct {
	buffer_dir:    string,
	encoder:       string,
	quality:       Recording_Quality,
	width, height: int,
	monitor_id:    string,
}

// How well the Clipmos profile records, against how much disk its rolling buffer takes. High is the
// default; the others trade detail in fast motion for smaller files.
Recording_Quality :: enum {
	High,
	Balanced,
	Compact,
}

// A recording quality as encoder settings: the constant quality level (CQP for the hardware encoders, CRF
// for x264; lower is better and larger) and the NVENC preset (p1 fastest to p7 best).
@(private = "file")
Quality_Level :: struct {
	quality:      int,
	nvenc_preset: string,
}

@(private = "file")
QUALITY_LEVELS := [Recording_Quality]Quality_Level {
	.High     = {16, "p6"},
	.Balanced = {23, "p5"},
	.Compact  = {26, "p5"},
}

/*
The seconds between keyframes in recordings. Clip export copies the video without re-encoding, so a clip
starts at the keyframe at or before its in point, and OBS splits a segment only at a keyframe; OBS's own
default (0, which the encoders take as 250 frames, over 4 s at 60 fps) would start clips seconds early.
*/
KEYFRAME_INTERVAL_SECS :: 1

// The video size used when the primary monitor cannot be measured.
DEFAULT_CANVAS_WIDTH :: 1920
DEFAULT_CANVAS_HEIGHT :: 1080

// The PCI vendor ids of the GPU makers OBS has hardware encoders for.
VENDOR_NVIDIA :: 0x10DE
VENDOR_AMD :: 0x1002
VENDOR_INTEL :: 0x8086

// The OBS 30.2+ H.264 encoder ids (obs-nvenc, obs-ffmpeg's texture AMF, obs-qsv11), and the software
// encoder every OBS build has.
ENCODER_NVENC :: "obs_nvenc_h264_tex"
ENCODER_AMF :: "h264_texture_amf"
ENCODER_QSV :: "obs_qsv11_v2"
ENCODER_X264 :: "obs_x264"

// EnumDisplayDevicesW's flag that returns the monitor's device interface name, the id OBS stores.
@(private = "file")
EDD_GET_DEVICE_INTERFACE_NAME :: 0x00000001

/*
The Clipmos scene collection, in OBS's scene collection format, with @NAME@ for its name and its scene's
(CLIPMOS_PROFILE), @MONITOR_ID@ for the Display Capture monitor id (a JSON string) and @WIDTH@ and @HEIGHT@
for the canvas size; fmt cannot fill it, since it reads the JSON's braces as its own. The one scene holds a
Display Capture (monitor_capture, which CS2's Trusted Mode allows where Game Capture is blocked) scaled to
fit the canvas; Desktop Audio and Mic are the collection's global audio devices on the system's default
devices.
*/
@(private = "file")
COLLECTION_TEMPLATE :: `{
    "name": "@NAME@",
    "current_scene": "@NAME@",
    "current_program_scene": "@NAME@",
    "current_transition": "Fade",
    "transition_duration": 300,
    "scene_order": [
        {
            "name": "@NAME@"
        }
    ],
    "sources": [
        {
            "name": "@NAME@",
            "id": "scene",
            "versioned_id": "scene",
            "settings": {
                "id_counter": 1,
                "custom_size": false,
                "items": [
                    {
                        "name": "Display Capture",
                        "id": 1,
                        "visible": true,
                        "locked": false,
                        "rot": 0.0,
                        "pos": {
                            "x": 0.0,
                            "y": 0.0
                        },
                        "scale": {
                            "x": 1.0,
                            "y": 1.0
                        },
                        "align": 5,
                        "bounds_type": 2,
                        "bounds_align": 0,
                        "bounds": {
                            "x": @WIDTH@.0,
                            "y": @HEIGHT@.0
                        }
                    }
                ]
            }
        },
        {
            "name": "Display Capture",
            "id": "monitor_capture",
            "versioned_id": "monitor_capture",
            "settings": {
                "monitor_id": @MONITOR_ID@,
                "capture_cursor": true
            }
        }
    ],
    "groups": [],
    "transitions": [],
    "quick_transitions": [],
    "saved_projectors": [],
    "modules": {},
    "DesktopAudioDevice1": {
        "name": "Desktop Audio",
        "id": "wasapi_output_capture",
        "versioned_id": "wasapi_output_capture",
        "settings": {
            "device_id": "default"
        }
    },
    "AuxAudioDevice1": {
        "name": "Mic/Aux",
        "id": "wasapi_input_capture",
        "versioned_id": "wasapi_input_capture",
        "settings": {
            "device_id": "default"
        }
    }
}
`

// Whether OBS runs; a failed process scan counts as not running.
obs_running :: proc() -> bool {
	names := OBS_PROCESS_NAMES
	_, found := process.any_running(names[:])
	return found
}

// %APPDATA%\obs-studio, OBS's settings folder, allocated with `allocator`. False when APPDATA is unset or
// empty. Nothing is created or checked on disk.
config_root :: proc(allocator := context.allocator) -> (root: string, ok: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	app_data, found := os.lookup_env("APPDATA", context.temp_allocator)
	if !found || app_data == "" {
		return "", false
	}
	joined, join_err := os.join_path({app_data, "obs-studio"}, allocator)
	if join_err != nil {
		return "", false
	}
	return joined, true
}

/*
Creates or updates the Clipmos profile and its recording encoder settings, creates the Clipmos scene
collection when it is missing, and sets the app settings set_app_settings names, all under OBS's settings
folder `root` (config_root in production, a temporary folder in tests). Refuses with .Obs_Running when
`is_running` reports OBS. The profile's basic.ini only has the keys profile_ini_entries names set (every
other key is kept), and its recordEncoder.json is Clipmos's (record_encoder_json); an existing Clipmos.json
is never replaced, so the user's edits to it survive. `message` is a static sentence, set for .Obs_Running
and .Failed.
*/
@(require_results)
setup_clipmos_profile :: proc(
	root: string,
	settings: Profile_Settings,
	is_running: Running_Check = obs_running,
) -> (
	outcome: Setup_Outcome,
	message: string,
) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if is_running() {
		return .Obs_Running, OBS_RUNNING_TEXT
	}
	profile_path := profile_ini_path(root, context.temp_allocator)
	entries := profile_ini_entries(settings, context.temp_allocator)
	profile_changed, profile_ok := merge_ini_file(profile_path, entries)
	if !profile_ok {
		return .Failed, "Could not write the Clipmos OBS profile."
	}
	encoder_path := record_encoder_path(root, context.temp_allocator)
	encoder_text := record_encoder_json(settings.encoder, settings.quality, context.temp_allocator)
	encoder_changed, encoder_ok := replace_file(encoder_path, encoder_text)
	if !encoder_ok {
		return .Failed, "Could not write the Clipmos OBS recording settings."
	}
	collection_path := collection_json_path(root, context.temp_allocator)
	collection_changed := false
	if !os.exists(collection_path) {
		text := scene_collection_json(settings, context.temp_allocator)
		if written, _ := fsx.write_atomic(collection_path, transmute([]u8)text); !written {
			return .Failed, "Could not write the Clipmos OBS scene collection."
		}
		collection_changed = true
	}
	app_changed, app_ok := set_app_settings(root)
	if !app_ok {
		return .Failed, "Could not change OBS's app settings."
	}
	if profile_changed || encoder_changed || collection_changed || app_changed {
		return .Changed, ""
	}
	return .Unchanged, ""
}

// `<root>\basic\profiles\Clipmos\basic.ini`, allocated with `allocator`.
profile_ini_path :: proc(root: string, allocator := context.allocator) -> string {
	path, _ := os.join_path({root, "basic", "profiles", CLIPMOS_PROFILE, "basic.ini"}, allocator)
	return path
}

// `<root>\basic\profiles\Clipmos\recordEncoder.json`, the profile's recording encoder settings, allocated
// with `allocator`.
record_encoder_path :: proc(root: string, allocator := context.allocator) -> string {
	path, _ := os.join_path({root, "basic", "profiles", CLIPMOS_PROFILE, "recordEncoder.json"}, allocator)
	return path
}

// `<root>\basic\scenes\Clipmos.json`, allocated with `allocator`.
collection_json_path :: proc(root: string, allocator := context.allocator) -> string {
	path, _ := os.join_path({root, "basic", "scenes", CLIPMOS_PROFILE + ".json"}, allocator)
	return path
}

/*
The basic.ini keys of the Clipmos profile: its name; Advanced output mode recording Hybrid MP4 into
`buffer_dir` (ini_escape'd) with `encoder`; file splitting on in Manual mode, because the recorder ends each
segment itself with SplitRecordFile on its own timer and OBS splitting by time or size as well would cut
segments twice; the canvas and output at `width` x `height`, at 60 fps. The slice, the folder's and the
numbers' text are allocated with `allocator`; the other strings are `settings`' and constants.
*/
profile_ini_entries :: proc(settings: Profile_Settings, allocator := context.allocator) -> []Ini_Entry {
	width := fmt.aprintf("%d", settings.width, allocator = allocator)
	height := fmt.aprintf("%d", settings.height, allocator = allocator)
	buffer_dir := ini_escape(settings.buffer_dir, allocator)
	entries := make([dynamic]Ini_Entry, 0, 16, allocator)
	append(
		&entries,
		Ini_Entry{"General", "Name", CLIPMOS_PROFILE},
		Ini_Entry{"Output", "Mode", "Advanced"},
		Ini_Entry{"AdvOut", "RecType", "Standard"},
		Ini_Entry{"AdvOut", "RecFilePath", buffer_dir},
		Ini_Entry{"AdvOut", "RecFormat2", "hybrid_mp4"},
		Ini_Entry{"AdvOut", "RecEncoder", settings.encoder},
		Ini_Entry{"AdvOut", "RecSplitFile", "true"},
		Ini_Entry{"AdvOut", "RecSplitFileType", "Manual"},
		Ini_Entry{"Video", "BaseCX", width},
		Ini_Entry{"Video", "BaseCY", height},
		Ini_Entry{"Video", "OutputCX", width},
		Ini_Entry{"Video", "OutputCY", height},
		Ini_Entry{"Video", "FPSType", "0"},
		Ini_Entry{"Video", "FPSCommon", "60"},
	)
	return entries[:]
}

/*
`value` as OBS writes an ini value: a backslash doubled, and a carriage return and a line feed as `\r` and
`\n`, since OBS reads those three escapes back (so a lone `\n`, as in `C:\Users\nick`, would become a line
break). Allocated with `allocator`.
*/
@(private = "file")
ini_escape :: proc(value: string, allocator := context.allocator) -> string {
	b := strings.builder_make(0, len(value) + 8, allocator)
	for i in 0 ..< len(value) {
		switch value[i] {
		case '\\':
			strings.write_string(&b, `\\`)
		case '\r':
			strings.write_string(&b, `\r`)
		case '\n':
			strings.write_string(&b, `\n`)
		case:
			strings.write_byte(&b, value[i])
		}
	}
	return strings.to_string(b)
}

// The Clipmos scene collection's JSON for `settings` (COLLECTION_TEMPLATE), allocated with `allocator`.
scene_collection_json :: proc(settings: Profile_Settings, allocator := context.allocator) -> string {
	monitor_id, _ := json.marshal(settings.monitor_id, {}, context.temp_allocator)
	width := fmt.tprintf("%d", settings.width)
	height := fmt.tprintf("%d", settings.height)
	text, _ := strings.replace_all(COLLECTION_TEMPLATE, "@NAME@", CLIPMOS_PROFILE, context.temp_allocator)
	text, _ = strings.replace_all(text, "@WIDTH@", width, context.temp_allocator)
	text, _ = strings.replace_all(text, "@HEIGHT@", height, context.temp_allocator)
	// The template always holds the monitor placeholder, so this replacement allocates the result.
	text, _ = strings.replace_all(text, "@MONITOR_ID@", string(monitor_id), allocator)
	return text
}

/*
The recording encoder settings (the profile's recordEncoder.json) for `encoder` at `quality`: constant
quality (CRF for x264, CQP for the hardware encoders; QUALITY_LEVELS), NVENC's preset, and a keyframe
every KEYFRAME_INTERVAL_SECS. Every other setting stays at the encoder's default. Allocated with
`allocator`.
*/
record_encoder_json :: proc(
	encoder: string,
	quality: Recording_Quality,
	allocator := context.allocator,
) -> string {
	level := QUALITY_LEVELS[quality]
	b := strings.builder_make(allocator)
	if encoder == ENCODER_X264 {
		strings.write_string(&b, `{"rate_control":"CRF","crf":`)
	} else {
		strings.write_string(&b, `{"rate_control":"CQP","cqp":`)
	}
	strings.write_int(&b, level.quality)
	if encoder == ENCODER_NVENC {
		strings.write_string(&b, `,"preset":"`)
		strings.write_string(&b, level.nvenc_preset)
		strings.write_byte(&b, '"')
	}
	strings.write_string(&b, `,"keyint_sec":`)
	strings.write_int(&b, KEYFRAME_INTERVAL_SECS)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

/*
Sets the OBS app settings the Clipmos profile needs, keeping every other key: the tray icon on ([BasicWindow]
SysTrayEnabled=true), since Clipmos starts OBS minimised to the tray, and [General] FirstRun=true, which
OBS sets after its first start, when it opens the Auto-Configuration Wizard; the wizard would switch the
Clipmos profile to Simple output. Each of `<root>\user.ini` (OBS 31 and later) and `<root>\global.ini`
(older OBS, which OBS 31 copies to user.ini on its first start) that exists gets them; when neither exists
OBS has never run, and user.ini is created. `changed` tells whether a file was written; false `ok` means a
write failed.
*/
@(require_results)
set_app_settings :: proc(root: string) -> (changed: bool, ok: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	entries := []Ini_Entry{{"General", "FirstRun", "true"}, {"BasicWindow", "SysTrayEnabled", "true"}}
	user_ini, _ := os.join_path({root, "user.ini"}, context.temp_allocator)
	if !has_run(root) {
		return merge_ini_file(user_ini, entries)
	}
	global_ini, _ := os.join_path({root, "global.ini"}, context.temp_allocator)
	for path in ([]string{user_ini, global_ini}) {
		if !os.is_file(path) {
			continue
		}
		file_changed, file_ok := merge_ini_file(path, entries)
		if !file_ok {
			return changed, false
		}
		changed ||= file_changed
	}
	return changed, true
}

// Whether OBS has ever run with its settings folder at `root`: its user.ini (OBS 31 and later) or
// global.ini (older OBS) exists. An OBS that never ran has no profile or scenes of the user's to keep.
has_run :: proc(root: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	user_ini, _ := os.join_path({root, "user.ini"}, context.temp_allocator)
	global_ini, _ := os.join_path({root, "global.ini"}, context.temp_allocator)
	return os.is_file(user_ini) || os.is_file(global_ini)
}

/*
Applies `entries` to the ini file at `path` with ini_merge, creating the file (and its folders) when it is
missing, and writes it atomically only when its text changes. False `ok` when the file exists but cannot
be read, or cannot be written.
*/
@(require_results)
merge_ini_file :: proc(path: string, entries: []Ini_Entry) -> (changed: bool, ok: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	old := ""
	if os.exists(path) {
		data, read_err := os.read_entire_file(path, context.temp_allocator)
		if read_err != nil {
			return false, false
		}
		old = string(data)
	}
	merged := ini_merge(old, entries, context.temp_allocator)
	if merged == old {
		return false, true
	}
	written, _ := fsx.write_atomic(path, transmute([]u8)merged)
	return written, written
}

/*
Writes `text` to the file at `path` atomically, creating its folders, unless the file already holds
exactly `text`. False `ok` when the file exists but cannot be read, or cannot be written.
*/
@(require_results)
replace_file :: proc(path, text: string) -> (changed: bool, ok: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if os.exists(path) {
		data, read_err := os.read_entire_file(path, context.temp_allocator)
		if read_err != nil {
			return false, false
		}
		if string(data) == text {
			return false, true
		}
	}
	written, _ := fsx.write_atomic(path, transmute([]u8)text)
	return written, written
}

/*
`text`, an ini file, with every entry of `entries` set: a `key=value` line already in the entry's section
(keys and sections compare exactly, as OBS's do) gets the entry's value, a missing key is added after the
last line of its section, and a missing section is appended with its keys, in entry order. Every other
line, comment and blank line is kept as it was, with a leading UTF-8 byte order mark and the file's line
ending (CRLF when it has any, else LF); the result ends with a line ending. Allocated with `allocator`.
*/
ini_merge :: proc(text: string, entries: []Ini_Entry, allocator := context.allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	BOM :: "\xef\xbb\xbf"
	body := strings.trim_prefix(text, BOM)
	newline := "\r\n" if strings.contains(body, "\r\n") else "\n"
	done := make([]bool, len(entries), context.temp_allocator)
	lines := make([dynamic]string, context.temp_allocator)

	section := ""
	// Where keys missing from `section` go: after its last non-blank line.
	section_end := 0
	rest := body
	for raw in strings.split_lines_iterator(&rest) {
		line := raw
		trimmed := strings.trim_space(line)
		if strings.has_prefix(trimmed, "[") && strings.has_suffix(trimmed, "]") {
			ini_insert_missing(&lines, section_end, section, entries, done)
			section = trimmed[1:len(trimmed) - 1]
			append(&lines, line)
			section_end = len(lines)
			continue
		}
		is_comment := strings.has_prefix(trimmed, ";") || strings.has_prefix(trimmed, "#")
		if eq := strings.index_byte(line, '='); eq > 0 && !is_comment {
			key := strings.trim_space(line[:eq])
			for entry, i in entries {
				if entry.section == section && entry.key == key {
					line = strings.concatenate({key, "=", entry.value}, context.temp_allocator)
					done[i] = true
					break
				}
			}
		}
		append(&lines, line)
		if trimmed != "" {
			section_end = len(lines)
		}
	}
	ini_insert_missing(&lines, section_end, section, entries, done)

	for entry, i in entries {
		if done[i] {
			continue
		}
		if len(lines) > 0 && lines[len(lines) - 1] != "" {
			append(&lines, "")
		}
		append(&lines, strings.concatenate({"[", entry.section, "]"}, context.temp_allocator))
		ini_insert_missing(&lines, len(lines), entry.section, entries, done)
	}

	b := strings.builder_make(allocator)
	if len(body) < len(text) {
		strings.write_string(&b, BOM)
	}
	for line in lines {
		strings.write_string(&b, line)
		strings.write_string(&b, newline)
	}
	return strings.to_string(b)
}

// Inserts at `at` a `key=value` line for each entry of `section` that is not done yet, marking it done.
@(private = "file")
ini_insert_missing :: proc(
	lines: ^[dynamic]string,
	at: int,
	section: string,
	entries: []Ini_Entry,
	done: []bool,
) {
	at := at
	for entry, i in entries {
		if done[i] || entry.section != section {
			continue
		}
		inject_at(lines, at, strings.concatenate({entry.key, "=", entry.value}, context.temp_allocator))
		at += 1
		done[i] = true
	}
}

/*
The Clipmos profile settings for this machine at `quality`: `buffer_dir`, the hardware H.264 encoder of the
first hardware graphics adapter (encoder_for_vendor), and the primary monitor's size and device id (1920 x
1080 and no monitor when it cannot be read). `buffer_dir` and `monitor_id` are allocated with `allocator`.
*/
detect_profile_settings :: proc(
	buffer_dir: string,
	quality: Recording_Quality,
	allocator := context.allocator,
) -> Profile_Settings {
	settings := Profile_Settings {
		buffer_dir = strings.clone(buffer_dir, allocator),
		encoder    = primary_adapter_encoder(),
		quality    = quality,
		width      = DEFAULT_CANVAS_WIDTH,
		height     = DEFAULT_CANVAS_HEIGHT,
	}
	monitor := win.MonitorFromPoint({0, 0}, .MONITOR_DEFAULTTOPRIMARY)
	info := win.MONITORINFOEXW{}
	info.cbSize = size_of(info)
	if monitor == nil || !win.GetMonitorInfoW(monitor, (^win.MONITORINFO)(&info)) {
		return settings
	}
	width := int(info.rcMonitor.right - info.rcMonitor.left)
	height := int(info.rcMonitor.bottom - info.rcMonitor.top)
	if width > 0 && height > 0 {
		settings.width, settings.height = width, height
	}
	device := win.DISPLAY_DEVICEW{}
	device.cb = size_of(device)
	device_name := win.wstring(raw_data(info.szDevice[:]))
	found := win.EnumDisplayDevicesW(device_name, 0, &device, EDD_GET_DEVICE_INTERFACE_NAME)
	if found && device.DeviceID[0] != 0 {
		settings.monitor_id, _ = win.utf16_to_utf8(device.DeviceID[:], allocator)
	} else {
		// OBS also accepts the GDI device name (\\.\DISPLAY1) when the interface name is unavailable.
		settings.monitor_id, _ = win.utf16_to_utf8(info.szDevice[:], allocator)
	}
	return settings
}

// Frees the strings detect_profile_settings allocated, with context.allocator, and clears `settings`.
profile_settings_destroy :: proc(settings: ^Profile_Settings) {
	delete(settings.buffer_dir)
	delete(settings.monitor_id)
	settings^ = {}
}

// OBS's hardware H.264 encoder for a GPU of PCI vendor `vendor_id`: NVENC, AMF or Quick Sync, else x264.
encoder_for_vendor :: proc(vendor_id: u32) -> string {
	switch vendor_id {
	case VENDOR_NVIDIA:
		return ENCODER_NVENC
	case VENDOR_AMD:
		return ENCODER_AMF
	case VENDOR_INTEL:
		return ENCODER_QSV
	}
	return ENCODER_X264
}

// The encoder for the first graphics adapter DXGI lists that is not a software one (the one Windows
// renders the desktop with first), or x264 when there is none.
@(private = "file")
primary_adapter_encoder :: proc() -> string {
	factory: ^dxgi.IFactory1
	if dxgi.CreateDXGIFactory1(dxgi.IFactory1_UUID, (^rawptr)(&factory)) < 0 {
		return ENCODER_X264
	}
	defer factory->Release()
	adapter: ^dxgi.IAdapter1
	for index: u32 = 0; factory->EnumAdapters1(index, &adapter) >= 0; index += 1 {
		desc: dxgi.ADAPTER_DESC1
		desc_result := adapter->GetDesc1(&desc)
		adapter->Release()
		if desc_result >= 0 && .SOFTWARE not_in desc.Flags {
			return encoder_for_vendor(desc.VendorId)
		}
	}
	return ENCODER_X264
}
