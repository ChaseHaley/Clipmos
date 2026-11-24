package gsi

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "clipmos:events"
import "cosmos:host"

// Largest accepted request body (axum's default limit in the prototype) and header block.
MAX_BODY_BYTES :: 2_097_152
@(private)
MAX_HEADER_BYTES :: 16 * 1024
// A keep-alive connection idle this long is closed, so dead CS2 connections do not pin threads.
@(private)
IDLE_TIMEOUT :: 10 * time.Second

// What the top-bar pill shows. `bind_error` is the reason the server is not listening ("" when it is);
// `port` is the bound port (the requested one when binding failed); `last_packet_ms` is 0 before the first
// packet; `current_map`/`current_mode` come from the latest packet ("" = absent).
Status :: struct {
	listening:      bool,
	bind_error:     string,
	port:           int,
	last_packet_ms: i64,
	current_map:    string,
	current_mode:   string,
}

// What the server posts to the UI: each new event, and the status after every packet and at start.
// Strings are allocated with the context allocator that was current at server_start.
Message :: union {
	events.Event,
	Status,
}

// Frees a message the UI took from the inbox; call it with the same allocator the server used.
message_destroy :: proc(m: ^Message) {
	switch &v in m^ {
	case events.Event:
		events.event_destroy(&v)
	case Status:
		status_destroy(&v)
	}
	m^ = nil
}

// The GSI HTTP server: one listener thread on 127.0.0.1 and one thread per connection. The detector,
// window, status and connection list are guarded by `mutex`; messages go to the inbox, which wakes the UI.
Server :: struct {
	inbox:         host.Inbox(Message),
	mutex:         sync.Mutex,
	detector:      Detector,
	window_ms:     i64,
	status:        Status,
	listener:      net.TCP_Socket,
	listen_thread: ^thread.Thread,
	connections:   [dynamic]^Connection,
	stopping:      bool,
	allocator:     runtime.Allocator,
}

@(private)
Connection :: struct {
	server: ^Server,
	socket: net.TCP_Socket,
	thread: ^thread.Thread,
	done:   bool,
}

// How often a server whose port is taken tries to bind again.
@(private)
BIND_RETRY :: time.Second

// Starts listening on 127.0.0.1:`port` (0 picks a free port; Status.port reports the bound one) and posts
// the initial status. When the port is taken (say a closing Clipmos still holds it) it posts a status with
// `bind_error` set and keeps trying every BIND_RETRY, posting the listening status once it binds; CS2
// resends its state, so nothing after that is lost. Returns false only when the listener thread cannot
// start; server_stop must be called either way. Messages are allocated with the context allocator, which
// must be thread-safe.
@(require_results)
server_start :: proc(s: ^Server, port: int, window_secs: int, waker: host.Waker) -> bool {
	s.allocator = context.allocator
	host.inbox_init(&s.inbox, waker, s.allocator)
	s.connections = make([dynamic]^Connection, s.allocator)
	s.window_ms = window_ms_from_secs(window_secs)
	s.status.port = port
	_ = try_listen(s)
	s.listen_thread = thread.create_and_start_with_poly_data(s, listen_loop)
	return s.listen_thread != nil
}

// Binds the listener on the status port and posts the status: listening, or the bind error the first time
// binding fails. Returns whether it listens.
@(private)
try_listen :: proc(s: ^Server) -> bool {
	context.allocator = s.allocator
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	listener, listen_err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = s.status.port})
	if listen_err != nil {
		if s.status.bind_error == "" {
			s.status.bind_error = fmt.aprintf("Could not listen on 127.0.0.1:%d (%v)", s.status.port, listen_err)
			post_status(s)
		}
		return false
	}
	if s.stopping {
		net.close(listener)
		return false
	}
	if endpoint, err := net.bound_endpoint(listener); err == nil {
		s.status.port = endpoint.port
	}
	s.listener = listener
	delete(s.status.bind_error)
	s.status.bind_error = ""
	s.status.listening = true
	post_status(s)
	return true
}

server_inbox :: proc(s: ^Server) -> ^host.Inbox(Message) {
	return &s.inbox
}

// Changes the multikill window live; values below 3 s count as 3 s.
server_set_window :: proc(s: ^Server, window_secs: int) {
	sync.mutex_lock(&s.mutex)
	s.window_ms = window_ms_from_secs(window_secs)
	sync.mutex_unlock(&s.mutex)
}

// Closes the listener and every connection, joins all threads and frees everything, including messages
// still queued in the inbox. Safe on a server whose start failed; a no-op on one never started.
server_stop :: proc(s: ^Server) {
	if s.allocator.procedure == nil {return}
	context.allocator = s.allocator
	sync.mutex_lock(&s.mutex)
	sync.atomic_store(&s.stopping, true)
	if s.status.listening {net.close(s.listener)}
	sync.mutex_unlock(&s.mutex)
	if s.listen_thread != nil {
		thread.join(s.listen_thread)
		thread.destroy(s.listen_thread)
	}
	// The listener thread has ended, so the list no longer changes. Shutting a socket down wakes a
	// connection thread blocked in recv.
	for c in s.connections {
		if !sync.atomic_load(&c.done) {_ = net.shutdown(c.socket, .Both)}
	}
	for c in s.connections {connection_free(c)}
	delete(s.connections)
	detector_destroy(&s.detector)
	status_destroy(&s.status)
	host.inbox_destroy(&s.inbox, message_destroy)
	s^ = {}
}

@(private)
window_ms_from_secs :: proc(secs: int) -> i64 {
	return i64(max(secs, 3)) * 1000
}

@(private)
status_destroy :: proc(st: ^Status) {
	delete(st.bind_error)
	delete(st.current_map)
	delete(st.current_mode)
	st^ = {}
}

@(private)
status_clone :: proc(st: Status) -> Status {
	cloned := st
	cloned.bind_error = strings.clone(st.bind_error)
	cloned.current_map = strings.clone(st.current_map)
	cloned.current_mode = strings.clone(st.current_mode)
	return cloned
}

// Posts a copy of the current status; dropped (and freed) if the inbox cannot take it.
@(private)
post_status :: proc(s: ^Server) {
	message: Message = status_clone(s.status)
	if host.inbox_push(&s.inbox, message) != nil {message_destroy(&message)}
}

@(private)
connection_free :: proc(c: ^Connection) {
	thread.join(c.thread)
	thread.destroy(c.thread)
	net.close(c.socket)
	free(c)
}

@(private)
listen_loop :: proc(s: ^Server) {
	context.allocator = s.allocator
	// Until the port is free: wait BIND_RETRY between tries, watching for a stop.
	for {
		sync.mutex_lock(&s.mutex)
		listening := s.status.listening
		sync.mutex_unlock(&s.mutex)
		if listening {break}
		for waited: time.Duration; waited < BIND_RETRY; waited += 100 * time.Millisecond {
			if sync.atomic_load(&s.stopping) {return}
			time.sleep(100 * time.Millisecond)
		}
		_ = try_listen(s)
	}
	for {
		client, _, err := net.accept_tcp(s.listener)
		if err != nil {
			if sync.atomic_load(&s.stopping) {return}
			// A failed accept (e.g. a client that reset before it was taken) is not fatal; pause so a
			// persistent failure cannot spin.
			time.sleep(50 * time.Millisecond)
			continue
		}
		_ = net.set_option(client, .Receive_Timeout, IDLE_TIMEOUT)
		_ = net.set_option(client, .TCP_Nodelay, true)

		sync.mutex_lock(&s.mutex)
		if s.stopping {
			sync.mutex_unlock(&s.mutex)
			net.close(client)
			return
		}
		// Reap connections that have finished so the list stays short.
		for i := len(s.connections) - 1; i >= 0; i -= 1 {
			if sync.atomic_load(&s.connections[i].done) {
				connection_free(s.connections[i])
				unordered_remove(&s.connections, i)
			}
		}
		c := new(Connection)
		c^ = {
			server = s,
			socket = client,
		}
		c.thread = thread.create_and_start_with_poly_data(c, connection_loop)
		append(&s.connections, c)
		sync.mutex_unlock(&s.mutex)
	}
}

// A request head that parsed; `status` is non-zero when it must be refused.
@(private)
Request :: struct {
	status:         int,
	content_length: int,
	keep_alive:     bool,
}

// Serves requests on one connection until the peer closes, idles out, asks to close, or sends something
// refused. The socket itself is closed by whoever frees the connection.
@(private)
connection_loop :: proc(c: ^Connection) {
	s := c.server
	context.allocator = s.allocator
	// Shutting down sends the peer its FIN now; the handle stays valid until the connection is freed.
	defer {
		_ = net.shutdown(c.socket, .Both)
		sync.atomic_store(&c.done, true)
	}
	pending := make([dynamic]u8, 0, 4096)
	defer delete(pending)
	for {
		head_end, head_ok := read_head(c.socket, &pending)
		if !head_ok {return}
		if head_end < 0 {
			send_status(c.socket, 431, close = true)
			return
		}
		request := parse_head(string(pending[:head_end]))
		if request.status != 0 {
			send_status(c.socket, request.status, close = true)
			return
		}
		body_start := head_end + 4
		if !read_until(c.socket, &pending, body_start + request.content_length) {return}
		status := handle_body(s, string(pending[body_start:body_start + request.content_length]))
		free_all(context.temp_allocator)
		if status != 200 {
			send_status(c.socket, status, close = true)
			return
		}
		if !send_status(c.socket, 200, close = false) {return}
		remove_range(&pending, 0, body_start + request.content_length)
		if !request.keep_alive {return}
	}
}

// Reads until `pending` holds a complete header block. Returns the index of its "\r\n\r\n", -1 when the
// block exceeds MAX_HEADER_BYTES, or ok = false when the connection ended first.
@(private)
read_head :: proc(socket: net.TCP_Socket, pending: ^[dynamic]u8) -> (head_end: int, ok: bool) {
	for {
		if i := strings.index(string(pending[:]), "\r\n\r\n"); i >= 0 {
			return (i <= MAX_HEADER_BYTES ? i : -1), true
		}
		if len(pending) > MAX_HEADER_BYTES {return -1, true}
		receive(socket, pending) or_return
	}
}

// Reads until `pending` holds at least `want` bytes; false when the connection ended first.
@(private)
read_until :: proc(socket: net.TCP_Socket, pending: ^[dynamic]u8, want: int) -> bool {
	for len(pending) < want {
		receive(socket, pending) or_return
	}
	return true
}

@(private)
receive :: proc(socket: net.TCP_Socket, pending: ^[dynamic]u8) -> bool {
	chunk: [16 * 1024]u8
	n, err := net.recv_tcp(socket, chunk[:])
	if err != nil || n <= 0 {return false}
	append(pending, ..chunk[:n])
	return true
}

// Checks the request line and headers: POST to "/" or "/gsi" (query ignored) with a Content-Length of at
// most MAX_BODY_BYTES and no chunked encoding.
@(private)
parse_head :: proc(head: string) -> (r: Request) {
	rest := head
	line, _ := strings.split_lines_iterator(&rest)
	parts := strings.fields(line, context.temp_allocator)
	if len(parts) != 3 || !strings.has_prefix(parts[2], "HTTP/1.") {
		r.status = 400
		return
	}
	path := parts[1]
	if q := strings.index_byte(path, '?'); q >= 0 {path = path[:q]}
	if path != "/" && path != "/gsi" {
		r.status = 404
		return
	}
	if parts[0] != "POST" {
		r.status = 405
		return
	}
	r.keep_alive = parts[2] != "HTTP/1.0"
	has_length := false
	for header in strings.split_lines_iterator(&rest) {
		colon := strings.index_byte(header, ':')
		if colon < 0 {continue}
		name := strings.trim_space(header[:colon])
		value := strings.trim_space(header[colon + 1:])
		switch {
		case strings.equal_fold(name, "Content-Length"):
			n, ok := strconv.parse_int(value, 10)
			if !ok || n < 0 {
				r.status = 400
				return
			}
			r.content_length = n
			has_length = true
		case strings.equal_fold(name, "Transfer-Encoding"):
			if strings.contains(strings.to_lower(value, context.temp_allocator), "chunked") {
				r.status = 501
				return
			}
		case strings.equal_fold(name, "Connection"):
			lower := strings.to_lower(value, context.temp_allocator)
			if strings.contains(lower, "close") {
				r.keep_alive = false
			} else if strings.contains(lower, "keep-alive") {
				r.keep_alive = true
			}
		}
	}
	switch {
	case !has_length:
		r.status = 411
	case r.content_length > MAX_BODY_BYTES:
		r.status = 413
	}
	return
}

// Runs one payload through the detector under the lock (taking the timestamp there, so events are
// monotonic across connections) and posts the events and the new status. Returns the HTTP status.
@(private)
handle_body :: proc(s: ^Server, body: string) -> int {
	payload, ok := payload_parse(body, context.temp_allocator)
	if !ok {return 400}
	if _, is_object := payload.(json.Object); !is_object {return 400}

	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	found := make([dynamic]events.Event, context.temp_allocator)
	detector_process(&s.detector, payload, now_ms, s.window_ms, &found, s.allocator)

	s.status.last_packet_ms = now_ms
	p := read_packet(payload)
	replace_string(&s.status.current_map, p.map_name.? or_else "")
	replace_string(&s.status.current_mode, p.mode.? or_else "")

	messages := make([dynamic]Message, 0, len(found) + 1, context.temp_allocator)
	for e in found {append(&messages, Message(e))}
	append(&messages, Message(status_clone(s.status)))
	// Pushing under the lock keeps the inbox in timestamp order across connections.
	if host.inbox_push(&s.inbox, ..messages[:]) != nil {
		for &m in messages {message_destroy(&m)}
	}
	return 200
}

@(private)
replace_string :: proc(field: ^string, value: string) {
	if field^ == value {return}
	delete(field^)
	field^ = strings.clone(value)
}

@(private)
send_status :: proc(socket: net.TCP_Socket, status: int, close: bool) -> bool {
	reason: string
	switch status {
	case 200:
		reason = "OK"
	case 400:
		reason = "Bad Request"
	case 404:
		reason = "Not Found"
	case 405:
		reason = "Method Not Allowed"
	case 411:
		reason = "Length Required"
	case 413:
		reason = "Payload Too Large"
	case 431:
		reason = "Request Header Fields Too Large"
	case:
		reason = "Not Implemented"
	}
	response := fmt.tprintf(
		"HTTP/1.1 %d %s\r\nContent-Length: 0\r\n%s\r\n",
		status,
		reason,
		close ? "Connection: close\r\n" : "",
	)
	data := transmute([]u8)response
	for len(data) > 0 {
		n, err := net.send_tcp(socket, data)
		if err != nil || n <= 0 {return false}
		data = data[n:]
	}
	return true
}
