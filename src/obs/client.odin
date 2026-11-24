// A synchronous obs-websocket v5 client for Clipmos: it connects and identifies without event
// subscriptions, sends requests one at a time and waits for each reply, and keeps a polled Status of
// OBS's recording output. One thread (the recorder's) owns a Client; every call blocks that thread for
// at most the timeout it takes.
package obs

import "base:runtime"
import "core:crypto"
import "core:crypto/sha2"
import "core:encoding/base64"
import "core:encoding/json"
import "core:encoding/uuid"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "clipmos:websocket"

// What the app shows about OBS. The strings belong to the Client and stay valid until the next call
// that changes them.
Status :: struct {
	connected:        bool,
	recording:        bool,
	recording_paused: bool,
	// OBS's recording timecode as it reports it ("HH:MM:SS.mmm"), "" while disconnected.
	record_timecode:  string,
	// The human text of the last connect or request failure, cleared by a successful connect.
	last_error:       string,
}

// Whether the scene OBS outputs has something to record, as check_program_scene found it.
Scene_Check :: enum {
	// Not checked yet, or OBS is not connected.
	Unknown,
	// The scene holds at least one enabled video source.
	Ok,
	// The scene holds no enabled video source, so a recording would be black.
	Empty,
}

Error :: enum {
	None,
	// No connection exists; connect first.
	Not_Connected,
	// The TCP connection or the WebSocket upgrade failed.
	Connect,
	// OBS did not greet with Hello, or closed the connection before it did.
	Handshake,
	// OBS refused the Identify message, normally because the password is wrong.
	Auth,
	// OBS did not answer in time; the connection stays usable.
	Timeout,
	// OBS answered with a failed requestStatus.
	Request_Failed,
	// The connection broke; the client is now disconnected.
	Closed,
}

/*
One obs-websocket connection and the status polled through it. The zero value is a disconnected
client. Only `status` is meant to be read; the other fields belong to the package. The status strings
are allocated with `allocator`, which is the context allocator of the first call that needed it.
Release with client_destroy.
*/
Client :: struct {
	status:    Status,
	conn:      websocket.Conn,
	// Whether `conn` holds a connection: the client counts as connected from a successful Identify
	// until the connection breaks or client_disconnect runs.
	open:      bool,
	allocator: runtime.Allocator,
}

CONNECT_TIMEOUT :: 3 * time.Second
REQUEST_TIMEOUT :: 5 * time.Second

// The obs-websocket RPC version Clipmos speaks.
RPC_VERSION :: 1
// The timecode GetRecordStatus implies when OBS leaves it out.
DEFAULT_TIMECODE :: "00:00:00"
NOT_CONNECTED_TEXT :: "Not connected to OBS"

// obs-websocket v5 opcodes.
@(private)
OP_HELLO :: 0
@(private)
OP_IDENTIFY :: 1
@(private)
OP_IDENTIFIED :: 2
@(private)
OP_REQUEST :: 6
@(private)
OP_REQUEST_RESPONSE :: 7

// The length of base64(SHA-256(...)): 32 bytes encode to 44 characters with padding.
@(private)
AUTH_TEXT_LEN :: 44

@(private)
Identify_Data :: struct {
	rpcVersion:         int,
	// Zero subscribes to no events: Clipmos polls all state it needs.
	eventSubscriptions: int,
	authentication:     string `json:",omitempty"`,
}

@(private)
Identify :: struct {
	op: int,
	d:  Identify_Data,
}

@(private)
Set_Record_Directory :: struct {
	recordDirectory: string,
}

@(private)
Scene_Name :: struct {
	sceneName: string,
}

// The input kinds of OBS's audio-only capture sources (Windows, macOS and Linux), which never show video.
@(private)
AUDIO_INPUT_KINDS :: [?]string {
	"wasapi_input_capture",
	"wasapi_output_capture",
	"wasapi_process_output_capture",
	"coreaudio_input_capture",
	"coreaudio_output_capture",
	"sck_audio_capture",
	"pulse_input_capture",
	"pulse_output_capture",
	"alsa_input_capture",
	"jack_output_capture",
}

/*
Connects to obs-websocket at ws://host:port and identifies, dropping any connection the client had
first. `timeout` covers the TCP connect, the WebSocket upgrade and the Hello/Identify exchange. The
password is only used when OBS asks for authentication. On success last_error is cleared and the
recording status is refreshed (a failed refresh does not fail the connect).
*/
@(require_results)
client_connect :: proc(
	c: ^Client,
	host: string,
	port: int,
	password: string,
	timeout: time.Duration = CONNECT_TIMEOUT,
) -> Error {
	client_disconnect(c)
	deadline := time.tick_add(time.tick_now(), timeout)

	conn, dial_err := websocket.connect(host, port, "/", timeout, client_allocator(c))
	if dial_err != .None {
		err := Error.Timeout if dial_err == .Timeout else Error.Connect
		reason := websocket_error_text(dial_err)
		return fail(c, err, "Failed to connect to OBS at ws://%s:%d: %s", host, port, reason)
	}

	hello, hello_err := websocket.receive(&conn, time.tick_diff(time.tick_now(), deadline))
	defer delete(hello.data)
	switch hello_err {
	case .None:
	case .Timeout:
		websocket.destroy(&conn)
		return fail(c, .Timeout, "OBS at ws://%s:%d did not send Hello in time", host, port)
	case .Dial, .Handshake, .Protocol, .Too_Large, .Closed, .Io:
		websocket.destroy(&conn)
		return fail(c, .Handshake, "OBS closed connection before Hello")
	}
	hello_value, _ := json.parse_string(string(hello.data), .JSON, true)
	defer json.destroy_value(hello_value)
	hello_data, is_hello := message_data(hello_value, OP_HELLO)
	if !is_hello {
		websocket.destroy(&conn)
		return fail(c, .Handshake, "Unexpected OBS handshake message: %s", string(hello.data))
	}

	identify := Identify {
		op = OP_IDENTIFY,
		d = {rpcVersion = RPC_VERSION, eventSubscriptions = 0},
	}
	if authentication, has_authentication := hello_data["authentication"].(json.Object); has_authentication {
		challenge, _ := authentication["challenge"].(json.String)
		salt, _ := authentication["salt"].(json.String)
		identify.d.authentication = auth_response(password, salt, challenge)
	}
	defer delete(identify.d.authentication)
	identify_text, marshal_err := json.marshal(identify)
	defer delete(identify_text)
	if marshal_err != nil {
		websocket.destroy(&conn)
		return fail(c, .Handshake, "Could not build the OBS Identify message")
	}
	if websocket.send_text(&conn, string(identify_text)) != .None {
		websocket.destroy(&conn)
		return fail(c, .Handshake, "OBS connection closed")
	}

	identified, identified_err := websocket.receive(&conn, time.tick_diff(time.tick_now(), deadline))
	defer delete(identified.data)
	switch identified_err {
	case .None:
	case .Timeout:
		websocket.destroy(&conn)
		return fail(c, .Timeout, "OBS at ws://%s:%d did not confirm identification in time", host, port)
	case .Dial, .Handshake, .Protocol, .Too_Large, .Closed, .Io:
		websocket.destroy(&conn)
		return fail(c, .Auth, "OBS closed connection during authentication (check password)")
	}
	identified_value, _ := json.parse_string(string(identified.data), .JSON, true)
	defer json.destroy_value(identified_value)
	if _, is_identified := message_data(identified_value, OP_IDENTIFIED); !is_identified {
		websocket.destroy(&conn)
		return fail(c, .Auth, "OBS authentication failed: %s", string(identified.data))
	}

	c.conn = conn
	c.open = true
	c.status.connected = true
	set_string(c, &c.status.last_error, "")
	// The spec ignores a failed first refresh: the connection itself is up.
	_ = refresh_record_status(c)
	return .None
}

// Closes the connection gracefully, if there is one, and resets the status to disconnected.
// last_error is kept so the UI can still say why OBS went away.
client_disconnect :: proc(c: ^Client) {
	if c.open {
		websocket.close(&c.conn)
		websocket.destroy(&c.conn)
		c.open = false
	}
	reset_status(c)
}

// Disconnects and frees the status strings; the client is a zero value afterwards.
client_destroy :: proc(c: ^Client) {
	client_disconnect(c)
	delete(c.status.last_error, c.allocator)
	c^ = {}
}

// Whether a connection exists (it may still turn out broken on the next request).
client_connected :: proc(c: ^Client) -> bool {
	return c.open
}

/*
Sends one request and waits for its response. `request_data` is the requestData JSON object text, or
"" for none. Returns the responseData JSON text allocated with `allocator`, or "" when OBS sent none.
Messages that are not this request's response are skipped. A broken connection disconnects the client
(.Closed); a timeout (.Timeout) leaves it connected, and a late reply is skipped by later requests.
*/
@(require_results)
client_request :: proc(
	c: ^Client,
	request_type, request_data: string,
	timeout: time.Duration = REQUEST_TIMEOUT,
	allocator := context.allocator,
) -> (
	response: string,
	err: Error,
) {
	data := request(c, request_type, request_data, timeout) or_return
	defer json.destroy_value(data)
	if _, is_null := data.(json.Null); is_null || data == nil {
		return "", .None
	}
	text, marshal_err := json.marshal(data, {}, allocator)
	if marshal_err != nil {
		return "", fail(c, .Request_Failed, "OBS request '%s' returned unreadable data", request_type)
	}
	return string(text), .None
}

/*
Polls GetRecordStatus into the status. Without a connection the status stays as it is and nothing is
sent; a failed request leaves the status unchanged (apart from a broken connection resetting it).
*/
@(require_results)
refresh_record_status :: proc(c: ^Client) -> Error {
	if !c.open {
		return .None
	}
	data := request(c, "GetRecordStatus", "", REQUEST_TIMEOUT) or_return
	defer json.destroy_value(data)
	fields, _ := data.(json.Object)
	active, _ := fields["outputActive"].(json.Boolean)
	paused, _ := fields["outputPaused"].(json.Boolean)
	timecode, has_timecode := fields["outputTimecode"].(json.String)
	if !has_timecode {
		timecode = DEFAULT_TIMECODE
	}
	c.status.connected = true
	c.status.recording = active
	c.status.recording_paused = paused
	set_string(c, &c.status.record_timecode, timecode)
	return .None
}

/*
Makes OBS record into `buffer_dir`; a no-op when it already records. The directory is created and sent
with SetRecordDirectory first; OBS rejects that while recording, so the directory only changes on a fresh
start, and such a rejection is not an error. Ends with a status refresh.
*/
@(require_results)
start_recording :: proc(c: ^Client, buffer_dir: string) -> Error {
	if !c.open {
		return fail(c, .Not_Connected, NOT_CONNECTED_TEXT)
	}
	// A directory OBS cannot use shows up as a failed StartRecord.
	_ = os.make_directory_all(buffer_dir)

	directory_text, marshal_err := json.marshal(Set_Record_Directory{recordDirectory = buffer_dir})
	defer delete(directory_text)
	if marshal_err != nil {
		return fail(c, .Request_Failed, "Could not build the OBS SetRecordDirectory request")
	}
	directory_data, directory_err := request(
		c,
		"SetRecordDirectory",
		string(directory_text),
		REQUEST_TIMEOUT,
		quiet_rejection = true,
	)
	json.destroy_value(directory_data)
	if directory_err != .None && directory_err != .Request_Failed {
		return directory_err
	}

	refresh_record_status(c) or_return
	if !c.status.recording {
		start_data := request(c, "StartRecord", "", REQUEST_TIMEOUT) or_return
		json.destroy_value(start_data)
	}
	return refresh_record_status(c)
}

// Stops OBS's recording; a no-op when it is not recording. Ends with a status refresh.
@(require_results)
stop_recording :: proc(c: ^Client) -> Error {
	if !c.open {
		return fail(c, .Not_Connected, NOT_CONNECTED_TEXT)
	}
	refresh_record_status(c) or_return
	if c.status.recording {
		stop_data := request(c, "StopRecord", "", REQUEST_TIMEOUT) or_return
		json.destroy_value(stop_data)
	}
	return refresh_record_status(c)
}

// Asks OBS to close the current recording file and continue in a new one. Fails when OBS's automatic
// file splitting is off or the obs-websocket version lacks the request.
@(require_results)
split_record_file :: proc(c: ^Client) -> Error {
	data := request(c, "SplitRecordFile", "", REQUEST_TIMEOUT) or_return
	json.destroy_value(data)
	return .None
}

/*
Asks OBS which scene it outputs (GetCurrentProgramScene) and what that scene holds (GetSceneItemList),
and judges whether it can record anything: .Empty when no enabled item is a video source, where items of
an audio capture kind do not count (an item without a kind, such as a nested scene, does). `scene_name` is
allocated with `allocator`; on failure it is "" and `check` is .Unknown.
*/
@(require_results)
check_program_scene :: proc(
	c: ^Client,
	allocator := context.allocator,
) -> (
	scene_name: string,
	check: Scene_Check,
	err: Error,
) {
	scene_data := request(c, "GetCurrentProgramScene", "", REQUEST_TIMEOUT) or_return
	defer json.destroy_value(scene_data)
	scene_fields, _ := scene_data.(json.Object)
	// obs-websocket 5.5 added sceneName; older servers only send currentProgramSceneName.
	name, has_name := scene_fields["sceneName"].(json.String)
	if !has_name {
		name, _ = scene_fields["currentProgramSceneName"].(json.String)
	}
	items_text, marshal_err := json.marshal(Scene_Name{sceneName = name}, {}, context.temp_allocator)
	if marshal_err != nil {
		return "", .Unknown, fail(c, .Request_Failed, "Could not build the OBS GetSceneItemList request")
	}
	items_data := request(c, "GetSceneItemList", string(items_text), REQUEST_TIMEOUT) or_return
	defer json.destroy_value(items_data)
	items_fields, _ := items_data.(json.Object)
	items, _ := items_fields["sceneItems"].(json.Array)
	check = .Empty
	for item in items {
		fields, _ := item.(json.Object)
		if enabled, has_enabled := fields["sceneItemEnabled"].(json.Boolean); has_enabled && !enabled {
			continue
		}
		kind, _ := fields["inputKind"].(json.String)
		if is_audio_input_kind(kind) {
			continue
		}
		check = .Ok
		break
	}
	return strings.clone(name, allocator), check, .None
}

// Whether `kind` is one of OBS's audio-only capture input kinds, on any platform.
@(private, require_results)
is_audio_input_kind :: proc(kind: string) -> bool {
	for audio in AUDIO_INPUT_KINDS {
		if kind == audio {
			return true
		}
	}
	return false
}

/*
The obs-websocket v5 authentication string, allocated with `allocator`:
base64(sha256(base64(sha256(password + salt)) + challenge)), standard base64 with padding.
*/
auth_response :: proc(password, salt, challenge: string, allocator := context.allocator) -> string {
	secret_buffer: [AUTH_TEXT_LEN]u8
	secret := sha256_base64(password, salt, &secret_buffer)
	auth_buffer: [AUTH_TEXT_LEN]u8
	return strings.clone(sha256_base64(secret, challenge, &auth_buffer), allocator)
}

// base64(SHA-256(a + b)) written into `out`; the result points into `out`.
@(private, require_results)
sha256_base64 :: proc(a, b: string, out: ^[AUTH_TEXT_LEN]u8) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)a)
	sha2.update(&ctx, transmute([]u8)b)
	digest: [sha2.DIGEST_SIZE_256]u8
	sha2.final(&ctx, digest[:])
	// The buffer fits the encoding of a SHA-256 digest exactly, so encoding cannot fail.
	encoded, _ := base64.encode_into_buf(out[:], digest[:])
	return string(encoded)
}

/*
Sends one request and waits for its response. Returns the responseData value (nil when absent), which
the caller destroys with json.destroy_value; it is allocated with context.allocator. With
`quiet_rejection` a failed requestStatus is returned without touching last_error.
*/
@(private, require_results)
request :: proc(
	c: ^Client,
	request_type, request_data: string,
	timeout: time.Duration,
	quiet_rejection := false,
) -> (
	data: json.Value,
	err: Error,
) {
	if !c.open {
		return nil, fail(c, .Not_Connected, NOT_CONNECTED_TEXT)
	}

	// generate_v4 requires a cryptographic generator, which a caller's context need not have.
	context.random_generator = crypto.random_generator()
	id_buffer: [uuid.EXPECTED_LENGTH]u8
	request_id := uuid.to_string_buffer(uuid.generate_v4(), id_buffer[:])
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, `{"op":6,"d":{"requestType":`)
	options: json.Marshal_Options
	if json.marshal_to_builder(&b, request_type, &options) != nil {
		return nil, fail(c, .Request_Failed, "Could not build the OBS request '%s'", request_type)
	}
	strings.write_string(&b, `,"requestId":"`)
	strings.write_string(&b, request_id)
	strings.write_string(&b, `"`)
	if request_data != "" {
		strings.write_string(&b, `,"requestData":`)
		strings.write_string(&b, request_data)
	}
	strings.write_string(&b, `}}`)

	if websocket.send_text(&c.conn, strings.to_string(b)) != .None {
		lose_connection(c)
		return nil, fail(c, .Closed, "OBS connection closed")
	}

	deadline := time.tick_add(time.tick_now(), timeout)
	for {
		message, receive_err := websocket.receive(&c.conn, time.tick_diff(time.tick_now(), deadline))
		switch receive_err {
		case .None:
		case .Timeout:
			return nil, fail(c, .Timeout, "OBS request '%s' timed out", request_type)
		case .Dial, .Handshake, .Protocol, .Too_Large, .Closed, .Io:
			lose_connection(c)
			return nil, fail(c, .Closed, "OBS request '%s' canceled", request_type)
		}
		value, _ := json.parse_string(string(message.data), .JSON, true)
		delete(message.data)
		defer json.destroy_value(value)

		response, is_response := message_data(value, OP_REQUEST_RESPONSE)
		response_id, _ := response["requestId"].(json.String)
		if is_response && response_id == request_id {
			request_status, _ := response["requestStatus"].(json.Object)
			succeeded, _ := request_status["result"].(json.Boolean)
			if !succeeded {
				code, _ := json_integer(request_status["code"])
				comment, has_comment := request_status["comment"].(json.String)
				if !has_comment {
					comment = "OBS request failed"
				}
				if quiet_rejection {
					return nil, .Request_Failed
				}
				return nil, fail(c, .Request_Failed, "OBS error %d: %s", code, comment)
			}
			return json.clone_value(response["responseData"]), .None
		}
		// Events and stale replies (to requests that timed out) are skipped, but not past the deadline.
		if time.tick_diff(time.tick_now(), deadline) <= 0 {
			return nil, fail(c, .Timeout, "OBS request '%s' timed out", request_type)
		}
	}
}

// The `d` object of an obs-websocket message whose `op` is `op`; false for anything else.
@(private, require_results)
message_data :: proc(value: json.Value, op: i64) -> (d: json.Object, ok: bool) {
	root, is_object := value.(json.Object)
	if !is_object {
		return nil, false
	}
	message_op, has_op := json_integer(root["op"])
	if !has_op || message_op != op {
		return nil, false
	}
	d, _ = root["d"].(json.Object)
	return d, true
}

// A JSON number as an integer, whichever way the parser stored it.
@(private, require_results)
json_integer :: proc(value: json.Value) -> (number: i64, ok: bool) {
	#partial switch v in value {
	case json.Integer:
		return v, true
	case json.Float:
		return i64(v), true
	}
	return 0, false
}

// Drops a broken connection without a close handshake and resets the status.
@(private)
lose_connection :: proc(c: ^Client) {
	websocket.destroy(&c.conn)
	c.open = false
	reset_status(c)
}

@(private)
reset_status :: proc(c: ^Client) {
	c.status.connected = false
	c.status.recording = false
	c.status.recording_paused = false
	set_string(c, &c.status.record_timecode, "")
}

// Records the failure text in last_error and returns `err`.
@(private)
fail :: proc(c: ^Client, err: Error, format: string, args: ..any) -> Error {
	allocator := client_allocator(c)
	delete(c.status.last_error, allocator)
	c.status.last_error = fmt.aprintf(format, ..args, allocator = allocator)
	return err
}

// Replaces a status string with a copy of `value` ("" allocates nothing).
@(private)
set_string :: proc(c: ^Client, field: ^string, value: string) {
	allocator := client_allocator(c)
	delete(field^, allocator)
	field^ = strings.clone(value, allocator) if value != "" else ""
}

@(private, require_results)
client_allocator :: proc(c: ^Client) -> runtime.Allocator {
	if c.allocator.procedure == nil {
		c.allocator = context.allocator
	}
	return c.allocator
}

@(private, require_results)
websocket_error_text :: proc(err: websocket.Error) -> string {
	switch err {
	case .None:
		return "no error"
	case .Dial:
		return "connection refused or host unreachable"
	case .Timeout:
		return "timed out"
	case .Handshake:
		return "not a WebSocket server"
	case .Protocol, .Too_Large, .Closed, .Io:
		return "connection failed"
	}
	return "connection failed"
}
