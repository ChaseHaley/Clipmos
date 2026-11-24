// Clipmos plays video with libmpv: its client API drives playback and its render API draws each frame into
// a Direct3D 11 texture that Cosmos shows. Only a MinGW import library ships with the pinned build, which
// Odin's linker cannot use, so `load` opens libmpv-2.dll from the executable's directory at run time and
// fills `lib` with the entry points. Types mirror client.h and render.h of mpv 0.42 (client API 2.6), and
// render_d3d11.h, which that build does not ship.
package mpv

import "core:c"
import "core:dynlib"
import "core:log"
import "core:os"
import "core:reflect"
import "core:sync"

// The library's file name; the build copies it beside every executable that plays video.
LIBRARY_NAME :: "libmpv-2.dll"

// The oldest client API Clipmos runs on: 2.6 added the Direct3D 11 render API.
REQUIRED_API_VERSION :: (2 << 16) | 6

// MPV_RENDER_API_TYPE_D3D11, the value of the Api_Type render parameter.
RENDER_API_TYPE_D3D11 :: cstring("d3d11")

Mpv_Handle :: struct {}
Mpv_Render_Context :: struct {}

Mpv_Error :: enum c.int {
	Success               = 0,
	Event_Queue_Full      = -1,
	No_Memory             = -2,
	Uninitialized         = -3,
	Invalid_Parameter     = -4,
	Option_Not_Found      = -5,
	Option_Format         = -6,
	Option_Error          = -7,
	Property_Not_Found    = -8,
	Property_Format       = -9,
	Property_Unavailable  = -10,
	Property_Error        = -11,
	Command               = -12,
	Loading_Failed        = -13,
	Ao_Init_Failed        = -14,
	Vo_Init_Failed        = -15,
	Nothing_To_Play       = -16,
	Unknown_Format        = -17,
	Unsupported           = -18,
	Not_Implemented       = -19,
	Generic               = -20,
}

Mpv_Format :: enum c.int {
	None       = 0,
	String     = 1,
	Osd_String = 2,
	Flag       = 3,
	Int64      = 4,
	Double     = 5,
	Node       = 6,
	Node_Array = 7,
	Node_Map   = 8,
	Byte_Array = 9,
}

Mpv_Event_Id :: enum c.int {
	None               = 0,
	Shutdown           = 1,
	Log_Message        = 2,
	Get_Property_Reply = 3,
	Set_Property_Reply = 4,
	Command_Reply      = 5,
	Start_File         = 6,
	End_File           = 7,
	File_Loaded        = 8,
	Idle               = 11,
	Tick               = 14,
	Client_Message     = 16,
	Video_Reconfig     = 17,
	Audio_Reconfig     = 18,
	Seek               = 20,
	Playback_Restart   = 21,
	Property_Change    = 22,
	Queue_Overflow     = 24,
	Hook               = 25,
}

Mpv_Log_Level :: enum c.int {
	None  = 0,
	Fatal = 10,
	Error = 20,
	Warn  = 30,
	Info  = 40,
	V     = 50,
	Debug = 60,
	Trace = 70,
}

Mpv_End_File_Reason :: enum c.int {
	Eof      = 0,
	Stop     = 2,
	Quit     = 3,
	Error    = 4,
	Redirect = 5,
}

// What mpv_wait_event returns. It and its data stay valid until the next mpv_wait_event on the handle.
Mpv_Event :: struct {
	event_id:       Mpv_Event_Id,
	// An Mpv_Error for the reply events.
	error:          c.int,
	reply_userdata: u64,
	// An ^Mpv_Event_Property, ^Mpv_Event_End_File, ^Mpv_Event_Log_Message or ^Mpv_Event_Command, by
	// event_id.
	data:           rawptr,
}

Mpv_Event_Property :: struct {
	name:   cstring,
	// None when the property is unavailable; then data is nil.
	format: Mpv_Format,
	// Points at a c.int for Flag, i64 for Int64, f64 for Double and cstring for String.
	data:   rawptr,
}

Mpv_Event_End_File :: struct {
	reason:                      Mpv_End_File_Reason,
	// An Mpv_Error when reason is Error.
	error:                       c.int,
	playlist_entry_id:           i64,
	playlist_insert_id:          i64,
	playlist_insert_num_entries: c.int,
}

Mpv_Event_Log_Message :: struct {
	prefix:    cstring,
	level:     cstring,
	// Ends with a line break.
	text:      cstring,
	log_level: Mpv_Log_Level,
}

// A Command_Reply event's data: what the command returned, valid only as long as the event.
Mpv_Event_Command :: struct {
	result: Mpv_Node,
}

// One value of an mpv node tree; `u` holds the member `format` names.
Mpv_Node :: struct {
	u:      struct #raw_union {
		string: cstring,
		flag:   c.int,
		int64:  i64,
		double: f64,
		// For Node_Array and Node_Map.
		list:   ^Mpv_Node_List,
		ba:     ^Mpv_Byte_Array,
	},
	format: Mpv_Format,
}

Mpv_Node_List :: struct {
	num:    c.int,
	values: [^]Mpv_Node,
	// A Node_Map's keys, one per value; nil for a Node_Array.
	keys:   [^]cstring,
}

Mpv_Byte_Array :: struct {
	data: rawptr,
	size: c.size_t,
}

Mpv_Render_Param_Type :: enum c.int {
	Invalid                = 0,
	Api_Type               = 1,
	Opengl_Init_Params     = 2,
	Opengl_Fbo             = 3,
	Flip_Y                 = 4,
	Depth                  = 5,
	Icc_Profile            = 6,
	Ambient_Light          = 7,
	X11_Display            = 8,
	Wl_Display             = 9,
	Advanced_Control       = 10,
	Next_Frame_Info        = 11,
	Block_For_Target_Time  = 12,
	Skip_Rendering         = 13,
	Drm_Display            = 14,
	Drm_Draw_Surface_Size  = 15,
	Drm_Display_V2         = 16,
	Sw_Size                = 17,
	Sw_Format              = 18,
	Sw_Stride              = 19,
	Sw_Pointer             = 20,
	D3d11_Init_Params      = 21,
	D3d11_Fbo              = 22,
}

// One render parameter; parameter lists end with an Invalid one.
Mpv_Render_Param :: struct {
	type: Mpv_Render_Param_Type,
	data: rawptr,
}

Mpv_Render_Update_Flag :: enum u64 {
	// A new frame is due: render it.
	Frame = 0,
}
Mpv_Render_Update_Flags :: bit_set[Mpv_Render_Update_Flag;u64]

// The D3d11_Init_Params render parameter. mpv adds its own reference to the device.
Mpv_D3D11_Init_Params :: struct {
	// An ID3D11Device.
	device: rawptr,
}

// The D3d11_Fbo render parameter: the texture to render into, an ID3D11Texture2D on the device the render
// context was made with, bound as a render target, without mips, arrays or multisampling, not sRGB.
Mpv_D3D11_Fbo :: struct {
	tex: rawptr,
}

Mpv_Callback :: #type proc "c" (data: rawptr)

// libmpv's entry points, which `load` fills. Each field's name is its C name without the mpv_ prefix.
Library :: struct {
	__handle: dynlib.Library,
	client_api_version: proc "c" () -> c.ulong,
	error_string: proc "c" (error: c.int) -> cstring,
	free: proc "c" (data: rawptr),
	create: proc "c" () -> ^Mpv_Handle,
	initialize: proc "c" (ctx: ^Mpv_Handle) -> c.int,
	destroy: proc "c" (ctx: ^Mpv_Handle),
	terminate_destroy: proc "c" (ctx: ^Mpv_Handle),
	set_option_string: proc "c" (ctx: ^Mpv_Handle, name, data: cstring) -> c.int,
	// args ends with nil.
	command: proc "c" (ctx: ^Mpv_Handle, args: [^]cstring) -> c.int,
	// mpv copies args; the reply is a Command_Reply event carrying reply_userdata.
	command_async: proc "c" (ctx: ^Mpv_Handle, reply_userdata: u64, args: [^]cstring) -> c.int,
	set_property: proc "c" (ctx: ^Mpv_Handle, name: cstring, format: Mpv_Format, data: rawptr) -> c.int,
	set_property_string: proc "c" (ctx: ^Mpv_Handle, name, data: cstring) -> c.int,
	// data points at a c.int for Flag, i64 for Int64, f64 for Double, or a cstring for String, which the
	// caller frees with `free`.
	get_property: proc "c" (ctx: ^Mpv_Handle, name: cstring, format: Mpv_Format, data: rawptr) -> c.int,
	// The result is freed with `free`.
	get_property_string: proc "c" (ctx: ^Mpv_Handle, name: cstring) -> cstring,
	observe_property: proc "c" (
		ctx: ^Mpv_Handle,
		reply_userdata: u64,
		name: cstring,
		format: Mpv_Format,
	) -> c.int,
	request_log_messages: proc "c" (ctx: ^Mpv_Handle, min_level: cstring) -> c.int,
	// Never returns nil; an event_id of None means the timeout passed without an event.
	wait_event: proc "c" (ctx: ^Mpv_Handle, timeout: f64) -> ^Mpv_Event,
	// The callback runs on an mpv thread and must not call mpv.
	set_wakeup_callback: proc "c" (ctx: ^Mpv_Handle, callback: Mpv_Callback, data: rawptr),
	render_context_create: proc "c" (
		res: ^^Mpv_Render_Context,
		mpv: ^Mpv_Handle,
		params: [^]Mpv_Render_Param,
	) -> c.int,
	render_context_render: proc "c" (ctx: ^Mpv_Render_Context, params: [^]Mpv_Render_Param) -> c.int,
	render_context_update: proc "c" (ctx: ^Mpv_Render_Context) -> Mpv_Render_Update_Flags,
	// The callback runs on an mpv thread and must not call mpv.
	render_context_set_update_callback: proc "c" (
		ctx: ^Mpv_Render_Context,
		callback: Mpv_Callback,
		data: rawptr,
	),
	render_context_report_swap: proc "c" (ctx: ^Mpv_Render_Context),
	render_context_free: proc "c" (ctx: ^Mpv_Render_Context),
}

// The library once `load` succeeded; every field is set then.
lib: Library

// Why `load` failed: nil when it succeeded.
Load_Error :: union {
	Missing_Library,
	Missing_Symbol,
	Too_Old,
}

// libmpv-2.dll is not beside the executable, or Windows could not load it.
Missing_Library :: struct {}

// The library lacks the entry point `name`, its C name without the mpv_ prefix.
Missing_Symbol :: struct {
	name: string,
}

// The library's client API is older than REQUIRED_API_VERSION.
Too_Old :: struct {
	major, minor: int,
}

@(private)
load_mutex: sync.Mutex

// Opens libmpv-2.dll from the executable's directory and fills `lib`; once it succeeded, later calls do
// nothing. Safe from any thread. On failure `lib` stays empty and the library is unloaded.
@(require_results)
load :: proc() -> Load_Error {
	sync.guard(&load_mutex)
	if lib.__handle != nil {return nil}
	directory, directory_error := os.get_executable_directory(context.temp_allocator)
	if directory_error != nil {
		log.errorf("finding the executable's directory failed: %v", directory_error)
		return Missing_Library{}
	}
	path, join_error := os.join_path({directory, LIBRARY_NAME}, context.temp_allocator)
	if join_error != nil {return Missing_Library{}}
	symbols: Library
	if _, ok := dynlib.initialize_symbols(&symbols, path, "mpv_"); !ok && symbols.__handle == nil {
		log.errorf("loading %s failed: %s", path, dynlib.last_error())
		return Missing_Library{}
	}
	// initialize_symbols skips entry points it cannot find, so check every one.
	for field in reflect.struct_fields_zipped(Library) {
		if field.name == "__handle" {continue}
		if (^rawptr)(uintptr(&symbols) + field.offset)^ == nil {
			_ = dynlib.unload_library(symbols.__handle)
			return Missing_Symbol{field.name}
		}
	}
	version := symbols.client_api_version()
	if version < REQUIRED_API_VERSION {
		_ = dynlib.unload_library(symbols.__handle)
		return Too_Old{int(version >> 16), int(version & 0xffff)}
	}
	lib = symbols
	return nil
}

// mpv's description of `error`, a static string.
error_text :: proc(error: Mpv_Error) -> string {
	return string(lib.error_string(c.int(error)))
}
