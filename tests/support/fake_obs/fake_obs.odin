/*
A fake obs-websocket v5 server for tests: it listens on a loopback port the system picks and serves one
connection at a time on its own thread, accepting reconnections until stop. It speaks Hello (with an
authentication challenge when a password is set, closing with 4009 on a wrong answer), Identified, and
the requests Clipmos uses, with OBS's recording rules: SetRecordDirectory is refused while recording,
StopRecord answers with an outputPath, and any other request type fails. GetCurrentProgramScene and
GetSceneItemList describe one program scene, by default "Scene" holding an enabled Display Capture, which
set_scene replaces. Every field is guarded by the mutex; tests use the procedures, never the fields.
*/
package fake_obs

import "base:runtime"
import "core:crypto/sha2"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "clipmos:websocket"

// The salt and challenge the server's Hello offers when it has a password.
SALT :: "lM1GncleQOaCu9lT1yeUZhFYnqhsLLP1G5lAGo3ixaI="
CHALLENGE :: "+IxH4CnCiqpX1rM9scsNynZzbOe4KhDeYcTNS3PDaeY="

// The requestStatus codes the server answers with (obs-websocket's RequestStatus values).
CODE_SUCCESS :: 100
CODE_UNKNOWN_REQUEST_TYPE :: 204
CODE_MISSING_REQUEST_FIELD :: 300
CODE_OUTPUT_RUNNING :: 500
CODE_OUTPUT_NOT_RUNNING :: 501
CODE_RESOURCE_NOT_FOUND :: 600
CODE_REQUEST_PROCESSING_FAILED :: 702

// The comments that go with the failures tests are likely to check.
SPLIT_UNSUPPORTED_COMMENT :: "Automatic file splitting is not enabled."
START_FAILED_COMMENT :: "Recording failed to start."

// The obs-websocket close code for a failed authentication.
CLOSE_AUTHENTICATION_FAILED :: 4009
// The close code for a request before Identify.
CLOSE_NOT_IDENTIFIED :: 4007

// How long a connection's handshake may take, and how often the serving loop looks at the flags.
@(private)
IO_TIMEOUT :: 2 * time.Second
@(private)
POLL_INTERVAL :: 20 * time.Millisecond
// How long drop_connection waits for the serving thread to drop the connection.
@(private)
DROP_WAIT :: 5 * time.Second

// The zero value is ready for start. All memory uses the context allocator of the start call.
Server :: struct {
	mutex:             sync.Mutex,
	listener:          net.TCP_Socket,
	thread:            ^thread.Thread,
	allocator:         runtime.Allocator,
	password:          string,
	split_unsupported: bool,
	start_failures:    int,
	stopping:          bool,
	// A connection is being served, and drop_connection asked to drop it.
	serving:           bool,
	drop_requested:    bool,
	is_recording:      bool,
	directory:         string,
	files_written:     int,
	log:               [dynamic]string,
	accepted:          int,
	port:              int,
	// How long request responses are held back, to make clients time out.
	reply_delay:       time.Duration,
	// The program scene and its items, owned.
	scene_name:        string,
	scene_items:       [dynamic]Scene_Item,
}

// One item of the fake's program scene: its source name, its input kind ("" for a source without one,
// such as a nested scene) and whether it is shown.
Scene_Item :: struct {
	name, kind: string,
	enabled:    bool,
}

@(private)
Request_Status :: struct {
	result:  bool,
	code:    int,
	comment: string `json:",omitempty"`,
}

@(private)
Record_Status_Data :: struct {
	outputActive:   bool,
	outputPaused:   bool,
	outputTimecode: string,
	outputDuration: int,
	outputBytes:    int,
}

@(private)
Stop_Record_Data :: struct {
	outputPath: string,
}

@(private)
Response_Payload :: union {
	Record_Status_Data,
	Stop_Record_Data,
	Program_Scene_Data,
	Scene_Item_List_Data,
}

@(private)
Program_Scene_Data :: struct {
	sceneName:               string,
	currentProgramSceneName: string,
}

@(private)
Scene_Item_Data :: struct {
	sceneItemId:      int,
	sourceName:       string,
	inputKind:        string `json:",omitempty"`,
	sceneItemEnabled: bool,
}

@(private)
Scene_Item_List_Data :: struct {
	sceneItems: []Scene_Item_Data,
}

@(private)
Response_Data :: struct {
	requestType:   string,
	requestId:     string,
	requestStatus: Request_Status,
	responseData:  Response_Payload `json:",omitempty"`,
}

@(private)
Response :: struct {
	op: int,
	d:  Response_Data,
}

/*
Starts listening on 127.0.0.1 and serving on a new thread. An empty password means OBS's
authentication is off. Returns the port to connect to; false when the listener could not be opened.
*/
@(require_results)
start :: proc(s: ^Server, password: string) -> (port: int, ok: bool) {
	s.allocator = context.allocator
	listener, listen_err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if listen_err != nil {
		return 0, false
	}
	endpoint, endpoint_err := net.bound_endpoint(listener)
	if endpoint_err != nil {
		net.close(listener)
		return 0, false
	}
	s.listener = listener
	s.password = strings.clone(password, s.allocator)
	s.log = make([dynamic]string, s.allocator)
	s.port = endpoint.port
	s.scene_items = make([dynamic]Scene_Item, s.allocator)
	set_scene(s, "Scene", {{name = "Display Capture", kind = "monitor_capture", enabled = true}})
	s.thread = thread.create_and_start_with_poly_data(s, serve)
	return endpoint.port, true
}

// Drops any connection, stops the thread and frees everything; the Server is a zero value afterwards.
stop :: proc(s: ^Server) {
	sync.mutex_lock(&s.mutex)
	s.stopping = true
	sync.mutex_unlock(&s.mutex)
	// Closing the listener wakes a thread blocked in accept.
	net.close(s.listener)
	if s.thread != nil {
		thread.join(s.thread)
		thread.destroy(s.thread)
	}
	delete(s.password, s.allocator)
	delete(s.directory, s.allocator)
	clear_scene(s)
	delete(s.scene_items)
	for entry in s.log {
		delete(entry, s.allocator)
	}
	delete(s.log)
	s^ = {}
}

// Whether SplitRecordFile succeeds (the default) or fails like OBS with automatic splitting off.
set_split_supported :: proc(s: ^Server, supported: bool) {
	sync.guard(&s.mutex)
	s.split_unsupported = !supported
}

// Makes the next `count` StartRecord requests fail with CODE_REQUEST_PROCESSING_FAILED.
set_start_fails :: proc(s: ^Server, count: int) {
	sync.guard(&s.mutex)
	s.start_failures = count
}

// Holds every request response back by `delay` from now on (zero answers at once). The delay is read
// when a request arrives, so changing it does not affect a response already being held.
set_reply_delay :: proc(s: ^Server, delay: time.Duration) {
	sync.guard(&s.mutex)
	s.reply_delay = delay
}

// Makes `name` the program scene, holding `items` (copied).
set_scene :: proc(s: ^Server, name: string, items: []Scene_Item) {
	sync.guard(&s.mutex)
	clear_scene(s)
	s.scene_name = strings.clone(name, s.allocator)
	for item in items {
		append(
			&s.scene_items,
			Scene_Item {
				name = strings.clone(item.name, s.allocator),
				kind = strings.clone(item.kind, s.allocator),
				enabled = item.enabled,
			},
		)
	}
}

// Frees the scene's strings and empties its item list; the caller holds the mutex.
@(private)
clear_scene :: proc(s: ^Server) {
	delete(s.scene_name, s.allocator)
	s.scene_name = ""
	for item in s.scene_items {
		delete(item.name, s.allocator)
		delete(item.kind, s.allocator)
	}
	clear(&s.scene_items)
}

// Drops the current connection without a close handshake, as a crashing OBS would, and returns once
// it is gone. Does nothing without a connection. The recording state survives, as in OBS.
drop_connection :: proc(s: ^Server) {
	sync.mutex_lock(&s.mutex)
	if !s.serving {
		sync.mutex_unlock(&s.mutex)
		return
	}
	s.drop_requested = true
	sync.mutex_unlock(&s.mutex)
	deadline := time.tick_add(time.tick_now(), DROP_WAIT)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		sync.mutex_lock(&s.mutex)
		dropped := !s.drop_requested
		sync.mutex_unlock(&s.mutex)
		if dropped {
			return
		}
		time.sleep(POLL_INTERVAL / 4)
	}
}

recording :: proc(s: ^Server) -> bool {
	sync.guard(&s.mutex)
	return s.is_recording
}

// The directory the last accepted SetRecordDirectory set, allocated with `allocator`.
record_directory :: proc(s: ^Server, allocator := context.allocator) -> string {
	sync.guard(&s.mutex)
	return strings.clone(s.directory, allocator)
}

// The requestType of every request received, in order, allocated with `allocator`; free with log_destroy.
request_log :: proc(s: ^Server, allocator := context.allocator) -> []string {
	sync.guard(&s.mutex)
	log := make([]string, len(s.log), allocator)
	for entry, i in s.log {
		log[i] = strings.clone(entry, allocator)
	}
	return log
}

log_destroy :: proc(log: []string, allocator := context.allocator) {
	for entry in log {
		delete(entry, allocator)
	}
	delete(log, allocator)
}

// The loopback port the server listens on, as start returned it.
listen_port :: proc(s: ^Server) -> int {
	sync.guard(&s.mutex)
	return s.port
}

// How many WebSocket connections the server has accepted so far.
connections :: proc(s: ^Server) -> int {
	sync.guard(&s.mutex)
	return s.accepted
}

// The accept loop, run on the server thread until the listener closes.
@(private)
serve :: proc(s: ^Server) {
	context.allocator = s.allocator
	for {
		client, _, accept_err := net.accept_tcp(s.listener)
		if accept_err != nil {
			return
		}
		sync.mutex_lock(&s.mutex)
		stopping := s.stopping
		sync.mutex_unlock(&s.mutex)
		if stopping {
			net.close(client)
			return
		}
		conn, handshake_err := websocket.accept_handshake(client, IO_TIMEOUT)
		if handshake_err != .None {
			continue
		}
		sync.mutex_lock(&s.mutex)
		s.accepted += 1
		s.serving = true
		sync.mutex_unlock(&s.mutex)

		session(s, &conn)
		websocket.destroy(&conn)

		sync.mutex_lock(&s.mutex)
		s.serving = false
		s.drop_requested = false
		sync.mutex_unlock(&s.mutex)
	}
}

// Serves one connection until the client leaves, the connection is dropped or the server stops.
@(private)
session :: proc(s: ^Server, conn: ^websocket.Conn) {
	sync.mutex_lock(&s.mutex)
	has_password := s.password != ""
	sync.mutex_unlock(&s.mutex)
	hello := `{"op":0,"d":{"obsWebSocketVersion":"5.5.0","rpcVersion":1}}`
	if has_password {
		hello = `{"op":0,"d":{"obsWebSocketVersion":"5.5.0","rpcVersion":1,"authentication":` +
			`{"challenge":"` + CHALLENGE + `","salt":"` + SALT + `"}}}`
	}
	if websocket.send_text(conn, hello) != .None {
		return
	}

	identified := false
	for {
		message, receive_err := websocket.receive(conn, POLL_INTERVAL)
		sync.mutex_lock(&s.mutex)
		leave := s.drop_requested || s.stopping
		sync.mutex_unlock(&s.mutex)
		if leave {
			delete(message.data)
			return
		}
		if receive_err == .Timeout {
			continue
		}
		if receive_err != .None {
			return
		}
		was_identified := identified
		reply, close_code := handle_message(s, string(message.data), &identified)
		delete(message.data)
		if was_identified && reply != "" {
			sync.mutex_lock(&s.mutex)
			delay := s.reply_delay
			sync.mutex_unlock(&s.mutex)
			time.sleep(delay)
		}
		if close_code != 0 {
			delete(reply)
			websocket.close(conn, close_code)
			return
		}
		if reply != "" {
			send_err := websocket.send_text(conn, reply)
			delete(reply)
			if send_err != .None {
				return
			}
		}
	}
}

// Answers one client message: the reply text to send ("" for none, otherwise allocated), or a close code.
@(private)
handle_message :: proc(s: ^Server, text: string, identified: ^bool) -> (reply: string, close_code: u16) {
	value, _ := json.parse_string(text, .JSON, true)
	defer json.destroy_value(value)
	root, _ := value.(json.Object)
	op, _ := root["op"].(json.Integer)
	d, _ := root["d"].(json.Object)

	switch op {
	case 1:
		sync.mutex_lock(&s.mutex)
		password := strings.clone(s.password)
		sync.mutex_unlock(&s.mutex)
		defer delete(password)
		if password != "" {
			answer, _ := d["authentication"].(json.String)
			if !authentication_matches(password, answer) {
				return "", CLOSE_AUTHENTICATION_FAILED
			}
		}
		identified^ = true
		return strings.clone(`{"op":2,"d":{"negotiatedRpcVersion":1}}`), 0
	case 6:
		if !identified^ {
			return "", CLOSE_NOT_IDENTIFIED
		}
		request_type, _ := d["requestType"].(json.String)
		request_id, _ := d["requestId"].(json.String)
		request_data, _ := d["requestData"].(json.Object)
		return answer_request(s, request_type, request_id, request_data), 0
	}
	return "", 0
}

// Applies one request to the fake OBS state and builds the op 7 response, allocated.
@(private)
answer_request :: proc(s: ^Server, request_type, request_id: string, data: json.Object) -> string {
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	append(&s.log, strings.clone(request_type))

	response := Response {
		op = 7,
		d = {
			requestType = request_type,
			requestId = request_id,
			requestStatus = {result = true, code = CODE_SUCCESS},
		},
	}
	output_path: string
	defer delete(output_path)
	items: []Scene_Item_Data
	defer delete(items)
	status := &response.d.requestStatus
	switch request_type {
	case "GetRecordStatus":
		response.d.responseData = Record_Status_Data {
			outputActive = s.is_recording,
			outputTimecode = "00:00:00.000",
		}
	case "SetRecordDirectory":
		directory, has_directory := data["recordDirectory"].(json.String)
		switch {
		case !has_directory:
			status^ = {false, CODE_MISSING_REQUEST_FIELD, "Your request is missing the `recordDirectory` field."}
		case s.is_recording:
			status^ = {false, CODE_OUTPUT_RUNNING, "You cannot change the record directory while recording."}
		case:
			delete(s.directory)
			s.directory = strings.clone(directory)
		}
	case "StartRecord":
		switch {
		case s.is_recording:
			status^ = {false, CODE_OUTPUT_RUNNING, "The record output is already running."}
		case s.start_failures > 0:
			s.start_failures -= 1
			status^ = {false, CODE_REQUEST_PROCESSING_FAILED, START_FAILED_COMMENT}
		case:
			s.is_recording = true
		}
	case "StopRecord":
		if !s.is_recording {
			status^ = {false, CODE_OUTPUT_NOT_RUNNING, "The record output is not running."}
		} else {
			s.is_recording = false
			s.files_written += 1
			output_path = fmt.aprintf("%s\\clipmos_fake_%d.mkv", s.directory, s.files_written)
			response.d.responseData = Stop_Record_Data{outputPath = output_path}
		}
	case "GetCurrentProgramScene":
		response.d.responseData = Program_Scene_Data {
			sceneName               = s.scene_name,
			currentProgramSceneName = s.scene_name,
		}
	case "GetSceneItemList":
		scene, has_scene := data["sceneName"].(json.String)
		switch {
		case !has_scene:
			status^ = {false, CODE_MISSING_REQUEST_FIELD, "Your request is missing the `sceneName` field."}
		case scene != s.scene_name:
			status^ = {false, CODE_RESOURCE_NOT_FOUND, "No source was found by the name of `sceneName`."}
		case:
			items = make([]Scene_Item_Data, len(s.scene_items))
			for item, i in s.scene_items {
				items[i] = {
					sceneItemId      = i + 1,
					sourceName       = item.name,
					inputKind        = item.kind,
					sceneItemEnabled = item.enabled,
				}
			}
			response.d.responseData = Scene_Item_List_Data{sceneItems = items}
		}
	case "SplitRecordFile":
		switch {
		case !s.is_recording:
			status^ = {false, CODE_OUTPUT_NOT_RUNNING, "The record output is not running."}
		case s.split_unsupported:
			status^ = {false, CODE_REQUEST_PROCESSING_FAILED, SPLIT_UNSUPPORTED_COMMENT}
		case:
			s.files_written += 1
		}
	case:
		status^ = {false, CODE_UNKNOWN_REQUEST_TYPE, "Your request type is not valid."}
	}

	text, marshal_err := json.marshal(response)
	if marshal_err != nil {
		delete(text)
		return ""
	}
	return string(text)
}

// Whether `answer` is the authentication string for `password`, computed straight from the obs-websocket
// formula: base64(sha256(base64(sha256(password + salt)) + challenge)).
@(private)
authentication_matches :: proc(password, answer: string) -> bool {
	secret_buffer: [44]u8
	secret := hash_base64(password, SALT, &secret_buffer)
	auth_buffer: [44]u8
	return hash_base64(secret, CHALLENGE, &auth_buffer) == answer
}

@(private)
hash_base64 :: proc(a, b: string, out: ^[44]u8) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)a)
	sha2.update(&ctx, transmute([]u8)b)
	digest: [sha2.DIGEST_SIZE_256]u8
	sha2.final(&ctx, digest[:])
	encoded, _ := base64.encode_into_buf(out[:], digest[:])
	return string(encoded)
}
