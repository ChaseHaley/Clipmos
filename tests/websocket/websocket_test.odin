package websocket_test

import "core:net"
import "core:testing"
import "core:thread"
import "core:time"
import "clipmos:websocket"

// Every test talks to its own server on a loopback port the system picks, run on a thread of its own. The
// server thread never touches the testing.T: its script records what it saw in the Server, and the test
// checks that after joining the thread.

@(private = "file")
TIMEOUT :: 2 * time.Second

@(private = "file")
Script :: #type proc(s: ^Server, c: ^websocket.Conn)

@(private = "file")
Server :: struct {
	listener:   net.TCP_Socket,
	port:       int,
	script:     Script,
	thread:     ^thread.Thread,
	// What accept_handshake returned.
	handshake:  websocket.Error,
	// What the script recorded.
	failure:    string,
	error:      websocket.Error,
	close_code: u16,
	ok:         bool,
}

@(private = "file")
start_server :: proc(t: ^testing.T, s: ^Server, script: Script) -> bool {
	listener, listen_err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expectf(t, listen_err == nil, "listen failed: %v", listen_err) {
		return false
	}
	endpoint, endpoint_err := net.bound_endpoint(listener)
	if !testing.expectf(t, endpoint_err == nil, "no bound endpoint: %v", endpoint_err) {
		net.close(listener)
		return false
	}
	s.listener = listener
	s.port = endpoint.port
	s.script = script
	s.thread = thread.create_and_start_with_poly_data(s, serve)
	return true
}

@(private = "file")
serve :: proc(s: ^Server) {
	client, _, accept_err := net.accept_tcp(s.listener)
	if accept_err != nil {
		s.failure = "accept failed"
		return
	}
	conn: websocket.Conn
	conn, s.handshake = websocket.accept_handshake(client, TIMEOUT)
	if s.handshake != .None {
		return
	}
	defer websocket.destroy(&conn)
	s.script(s, &conn)
}

// Closing the listener first unblocks a server still waiting for a client that never came.
@(private = "file")
finish_server :: proc(t: ^testing.T, s: ^Server, handshake := websocket.Error.None) {
	net.close(s.listener)
	thread.join(s.thread)
	thread.destroy(s.thread)
	testing.expectf(t, s.failure == "", "server: %s", s.failure)
	testing.expect_value(t, s.handshake, handshake)
}

@(private = "file")
dial :: proc(t: ^testing.T, s: ^Server) -> (c: websocket.Conn, ok: bool) {
	err: websocket.Error
	c, err = websocket.connect("127.0.0.1", s.port, "/", TIMEOUT)
	return c, testing.expectf(t, err == .None, "connect failed: %v", err)
}

@(private = "file")
expect_message :: proc(
	t: ^testing.T,
	c: ^websocket.Conn,
	kind: websocket.Message_Kind,
	data: string,
	loc := #caller_location,
) -> bool {
	message, err := websocket.receive(c, TIMEOUT)
	defer delete(message.data)
	if !testing.expectf(t, err == .None, "receive failed: %v", err, loc = loc) {
		return false
	}
	kind_ok := testing.expect_value(t, message.kind, kind, loc = loc)
	data_ok := testing.expectf(
		t,
		string(message.data) == data,
		"received %d bytes, not the %d expected",
		len(message.data),
		len(data),
		loc = loc,
	)
	return kind_ok && data_ok
}

// Reads exactly len(buffer) bytes straight off the socket, bypassing the Conn.
@(private = "file")
read_raw :: proc(socket: net.TCP_Socket, buffer: []u8) -> bool {
	_ = net.set_option(socket, .Receive_Timeout, TIMEOUT)
	got := 0
	for got < len(buffer) {
		count, err := net.recv_tcp(socket, buffer[got:])
		if err != nil || count == 0 {
			return false
		}
		got += count
	}
	return true
}

@(private = "file")
send_raw :: proc(socket: net.TCP_Socket, bytes: []u8) -> bool {
	_, err := net.send_tcp(socket, bytes)
	return err == nil
}

// Echoes every message until receive fails, then records the error and the close code.
@(private = "file")
echo :: proc(s: ^Server, c: ^websocket.Conn) {
	for {
		message, err := websocket.receive(c, TIMEOUT)
		if err != .None {
			s.error = err
			s.close_code = c.close_code
			return
		}
		send_err: websocket.Error
		if message.kind == .Text {
			send_err = websocket.send_text(c, string(message.data))
		} else {
			send_err = websocket.send_binary(c, message.data)
		}
		delete(message.data)
		if send_err != .None {
			s.failure = "echo send failed"
			return
		}
	}
}

// Receives once and records the error, for frames the server must reject.
@(private = "file")
expect_rejection :: proc(s: ^Server, c: ^websocket.Conn) {
	message, err := websocket.receive(c, TIMEOUT)
	delete(message.data)
	s.error = err
	s.close_code = c.close_code
}

@(private = "file")
pattern :: proc(size: int) -> []u8 {
	data := make([]u8, size)
	for i in 0 ..< size {
		data[i] = u8(i % 251)
	}
	return data
}

@(test)
accept_key_matches_rfc_vector :: proc(t: ^testing.T) {
	buffer: [websocket.ACCEPT_KEY_LEN]u8
	key := websocket.accept_key("dGhlIHNhbXBsZSBub25jZQ==", &buffer)
	testing.expect_value(t, key, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
}

@(private = "file")
echo_client :: proc(t: ^testing.T, s: ^Server) {
	c, ok := dial(t, s)
	defer websocket.destroy(&c)
	if !ok {
		return
	}
	testing.expect_value(t, websocket.send_text(&c, "hello"), websocket.Error.None)
	expect_message(t, &c, .Text, "hello")
	binary := []u8{0, 1, 2, 255}
	testing.expect_value(t, websocket.send_binary(&c, binary), websocket.Error.None)
	expect_message(t, &c, .Binary, string(binary))

	websocket.close(&c)
	testing.expect_value(t, c.state, websocket.State.Closed)
	testing.expect(t, c.close_received, "the server never answered the close")
	testing.expect_value(t, c.close_code, u16(websocket.CLOSE_NORMAL))
}

@(test)
echoes_text_and_binary_then_closes :: proc(t: ^testing.T) {
	s: Server
	if !start_server(t, &s, echo) {
		return
	}
	echo_client(t, &s)
	finish_server(t, &s)
	testing.expect_value(t, s.error, websocket.Error.Closed)
	testing.expect_value(t, s.close_code, u16(websocket.CLOSE_NORMAL))
}

@(private = "file")
lengths_client :: proc(t: ^testing.T, s: ^Server) {
	c, ok := dial(t, s)
	defer websocket.destroy(&c)
	if !ok {
		return
	}
	// Each side of the 7-bit, 16-bit and 64-bit length encodings.
	for size in ([]int{0, 125, 126, 65535, 65536, 70000}) {
		data := pattern(size)
		defer delete(data)
		testing.expect_value(t, websocket.send_binary(&c, data), websocket.Error.None)
		expect_message(t, &c, .Binary, string(data))
	}
	websocket.close(&c)
}

@(test)
echoes_messages_of_every_length_encoding :: proc(t: ^testing.T) {
	s: Server
	if !start_server(t, &s, echo) {
		return
	}
	lengths_client(t, &s)
	finish_server(t, &s)
	testing.expect_value(t, s.error, websocket.Error.Closed)
}

@(private = "file")
send_long_frames :: proc(s: ^Server, c: ^websocket.Conn) {
	short := pattern(300)
	defer delete(short)
	long := pattern(70000)
	defer delete(long)
	s.ok = websocket.send_binary(c, short) == .None && websocket.send_binary(c, long) == .None
}

@(private = "file")
wire_client :: proc(t: ^testing.T, s: ^Server) {
	c, ok := dial(t, s)
	defer websocket.destroy(&c)
	if !ok {
		return
	}
	// Server frames are unmasked: a 16-bit length for 300 bytes, a 64-bit one for 70000 (0x11170).
	wire := make([]u8, 4 + 300 + 10 + 70000)
	defer delete(wire)
	// Frames that arrived together with the handshake response are already in the Conn's buffer.
	buffered := copy(wire, c.rx[c.rx_start:])
	if !testing.expect(t, read_raw(c.socket, wire[buffered:]), "the frames did not arrive") {
		return
	}
	short := pattern(300)
	defer delete(short)
	long := pattern(70000)
	defer delete(long)
	short_header := []u8{0x82, 126, 0x01, 0x2C}
	testing.expect_value(t, string(wire[:4]), string(short_header))
	testing.expect(t, string(wire[4:304]) == string(short), "the 300-byte payload differs")
	long_header := []u8{0x82, 127, 0, 0, 0, 0, 0, 0x01, 0x11, 0x70}
	testing.expect_value(t, string(wire[304:314]), string(long_header))
	testing.expect(t, string(wire[314:]) == string(long), "the 70000-byte payload differs")
}

@(test)
encodes_16_and_64_bit_lengths_on_the_wire :: proc(t: ^testing.T) {
	s: Server
	if !start_server(t, &s, send_long_frames) {
		return
	}
	wire_client(t, &s)
	finish_server(t, &s)
	testing.expect(t, s.ok, "the server could not send")
}

@(private = "file")
send_fragments :: proc(s: ^Server, c: ^websocket.Conn) {
	parts := [?]string{"Hel", "p", "lo, ", "world"}
	s.ok =
		websocket.send_frame(c, .Text, transmute([]u8)parts[0], false) == .None &&
		// Control frames may arrive between the fragments of a message.
		websocket.send_frame(c, .Ping, transmute([]u8)parts[1]) == .None &&
		websocket.send_frame(c, .Continuation, transmute([]u8)parts[2], false) == .None &&
		websocket.send_frame(c, .Continuation, transmute([]u8)parts[3]) == .None
	echo(s, c)
}

@(private = "file")
fragments_client :: proc(t: ^testing.T, s: ^Server) {
	c, ok := dial(t, s)
	defer websocket.destroy(&c)
	if !ok {
		return
	}
	expect_message(t, &c, .Text, "Hello, world")
	testing.expect_value(t, websocket.send_frame(&c, .Binary, []u8{1, 2}, false), websocket.Error.None)
	testing.expect_value(t, websocket.send_frame(&c, .Continuation, []u8{3}), websocket.Error.None)
	joined := []u8{1, 2, 3}
	expect_message(t, &c, .Binary, string(joined))
	websocket.close(&c)
}

@(test)
reassembles_fragmented_messages :: proc(t: ^testing.T) {
	s: Server
	if !start_server(t, &s, send_fragments) {
		return
	}
	fragments_client(t, &s)
	finish_server(t, &s)
	testing.expect(t, s.ok, "the server could not send the fragments")
	testing.expect_value(t, s.error, websocket.Error.Closed)
}

// Pings, then reads the client's pong straight off the socket, since receive drops pongs.
@(private = "file")
ping_and_check_pong :: proc(s: ^Server, c: ^websocket.Conn) {
	ping := "abc"
	if websocket.send_frame(c, .Ping, transmute([]u8)ping) != .None {
		s.failure = "ping send failed"
		return
	}
	// FIN + pong, masked + length 3, the masking key, then the masked payload.
	pong: [9]u8
	if !read_raw(c.socket, pong[:]) {
		s.failure = "no pong arrived"
		return
	}
	payload: [3]u8
	for i in 0 ..< 3 {
		payload[i] = pong[6 + i] ~ pong[2 + i]
	}
	s.ok = pong[0] == 0x8A && pong[1] == 0x83 && string(payload[:]) == ping
	if websocket.send_text(c, "done") != .None {
		s.failure = "send failed"
		return
	}
	echo(s, c)
}

@(private = "file")
ping_client :: proc(t: ^testing.T, s: ^Server) {
	c, ok := dial(t, s)
	defer websocket.destroy(&c)
	if !ok {
		return
	}
	expect_message(t, &c, .Text, "done")
	websocket.close(&c)
}

@(test)
answers_pings_with_matching_pongs :: proc(t: ^testing.T) {
	s: Server
	if !start_server(t, &s, ping_and_check_pong) {
		return
	}
	ping_client(t, &s)
	finish_server(t, &s)
	testing.expect(t, s.ok, "the pong did not match the ping")
}

@(private = "file")
close_first :: proc(s: ^Server, c: ^websocket.Conn) {
	websocket.close(c, websocket.CLOSE_GOING_AWAY)
	s.ok = c.close_received
	s.close_code = c.close_code
}

@(private = "file")
closed_client :: proc(t: ^testing.T, s: ^Server) {
	c, ok := dial(t, s)
	defer websocket.destroy(&c)
	if !ok {
		return
	}
	_, err := websocket.receive(&c, TIMEOUT)
	testing.expect_value(t, err, websocket.Error.Closed)
	testing.expect_value(t, c.close_code, u16(websocket.CLOSE_GOING_AWAY))
	testing.expect_value(t, c.state, websocket.State.Closed)
	_, again := websocket.receive(&c, TIMEOUT)
	testing.expect_value(t, again, websocket.Error.Closed)
	testing.expect_value(t, websocket.send_text(&c, "late"), websocket.Error.Closed)
}

@(test)
completes_a_close_started_by_the_peer :: proc(t: ^testing.T) {
	s: Server
	if !start_server(t, &s, close_first) {
		return
	}
	closed_client(t, &s)
	finish_server(t, &s)
	testing.expect(t, s.ok, "the client never answered the close")
	testing.expect_value(t, s.close_code, u16(websocket.CLOSE_GOING_AWAY))
}

// Sends half a frame, waits for the client to time out on it, then sends the rest.
@(private = "file")
send_split_frame :: proc(s: ^Server, c: ^websocket.Conn) {
	if !send_raw(c.socket, []u8{0x81, 0x05, 'h', 'e'}) {
		s.failure = "first half not sent"
		return
	}
	message, err := websocket.receive(c, TIMEOUT)
	signalled := err == .None && string(message.data) == "timed out"
	delete(message.data)
	if !signalled {
		s.failure = "the client did not report its timeout"
		return
	}
	if !send_raw(c.socket, []u8{'l', 'l', 'o'}) || websocket.send_text(c, "next") != .None {
		s.failure = "second half not sent"
		return
	}
	echo(s, c)
}

@(private = "file")
timeout_client :: proc(t: ^testing.T, s: ^Server) {
	c, ok := dial(t, s)
	defer websocket.destroy(&c)
	if !ok {
		return
	}
	_, polled := websocket.receive(&c, 0)
	testing.expect_value(t, polled, websocket.Error.Timeout)
	_, waited := websocket.receive(&c, 200 * time.Millisecond)
	testing.expect_value(t, waited, websocket.Error.Timeout)
	testing.expect_value(t, c.state, websocket.State.Open)

	testing.expect_value(t, websocket.send_text(&c, "timed out"), websocket.Error.None)
	expect_message(t, &c, .Text, "hello")
	expect_message(t, &c, .Text, "next")
	websocket.close(&c)
}

@(test)
receive_timeout_keeps_the_connection_usable :: proc(t: ^testing.T) {
	s: Server
	if !start_server(t, &s, send_split_frame) {
		return
	}
	timeout_client(t, &s)
	finish_server(t, &s)
	testing.expect_value(t, s.error, websocket.Error.Closed)
}

// Sends raw frame bytes from the client and expects the server to fail the connection with `code`.
@(private = "file")
rejection_client :: proc(t: ^testing.T, s: ^Server, frame: []u8, code: u16) {
	c, ok := dial(t, s)
	defer websocket.destroy(&c)
	if !ok {
		return
	}
	testing.expect(t, send_raw(c.socket, frame), "the frame was not sent")
	_, err := websocket.receive(&c, TIMEOUT)
	testing.expect_value(t, err, websocket.Error.Closed)
	testing.expect_value(t, c.close_code, code)
}

@(test)
server_rejects_unmasked_client_frames :: proc(t: ^testing.T) {
	s: Server
	if !start_server(t, &s, expect_rejection) {
		return
	}
	rejection_client(t, &s, []u8{0x81, 0x02, 'h', 'i'}, websocket.CLOSE_PROTOCOL_ERROR)
	finish_server(t, &s)
	testing.expect_value(t, s.error, websocket.Error.Protocol)
	testing.expect_value(t, s.close_code, u16(websocket.CLOSE_PROTOCOL_ERROR))
}

@(test)
server_rejects_invalid_utf8_text :: proc(t: ^testing.T) {
	s: Server
	if !start_server(t, &s, expect_rejection) {
		return
	}
	// Masked with an all-zero key, so the payload goes out as written: a truncated two-byte sequence.
	rejection_client(t, &s, []u8{0x81, 0x82, 0, 0, 0, 0, 0xC3, 0x28}, websocket.CLOSE_INVALID_DATA)
	finish_server(t, &s)
	testing.expect_value(t, s.error, websocket.Error.Protocol)
	testing.expect_value(t, s.close_code, u16(websocket.CLOSE_INVALID_DATA))
}

@(test)
server_rejects_oversized_messages :: proc(t: ^testing.T) {
	s: Server
	if !start_server(t, &s, expect_rejection) {
		return
	}
	// Only the header of a 32 MiB binary frame; the size alone is enough to refuse it.
	header := []u8{0x82, 0xFF, 0, 0, 0, 0, 0x02, 0, 0, 0, 0, 0, 0, 0}
	rejection_client(t, &s, header, websocket.CLOSE_TOO_LARGE)
	finish_server(t, &s)
	testing.expect_value(t, s.error, websocket.Error.Too_Large)
	testing.expect_value(t, s.close_code, u16(websocket.CLOSE_TOO_LARGE))
}

@(private = "file")
plain_http_client :: proc(t: ^testing.T, s: ^Server) {
	socket, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = s.port})
	if !testing.expectf(t, dial_err == nil, "dial failed: %v", dial_err) {
		return
	}
	defer net.close(socket)
	request := "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
	testing.expect(t, send_raw(socket, transmute([]u8)request), "the request was not sent")
	status: [12]u8
	testing.expect(t, read_raw(socket, status[:]), "no response arrived")
	testing.expect_value(t, string(status[:]), "HTTP/1.1 400")
}

@(test)
server_refuses_plain_http_requests :: proc(t: ^testing.T) {
	s: Server
	if !start_server(t, &s, echo) {
		return
	}
	plain_http_client(t, &s)
	finish_server(t, &s, .Handshake)
}
