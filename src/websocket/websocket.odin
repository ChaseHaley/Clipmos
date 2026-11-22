// A small blocking RFC 6455 WebSocket client, with the minimal server side its tests and local tools need,
// for loopback services such as obs-websocket. A Conn belongs to one thread at a time: every call blocks
// that thread, and no call waits longer than the timeout it is given (sends excepted, which only wait for
// the kernel's send buffer).
package websocket

import "base:runtime"
import "core:crypto"
import "core:crypto/legacy/sha1"
import "core:encoding/base64"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

Error :: enum u8 {
	None,
	// The host could not be resolved or the TCP connection was refused or failed.
	Dial,
	// Nothing complete arrived before the timeout; the connection is unchanged and still usable.
	Timeout,
	// The peer's HTTP Upgrade request or response was malformed or did not agree to WebSocket.
	Handshake,
	// The peer broke the framing rules (or sent invalid UTF-8 text); the connection has been failed.
	Protocol,
	// A message was larger than MAX_MESSAGE_SIZE; the connection has been failed.
	Too_Large,
	// The connection is closed: after a close handshake, a TCP close by the peer, or a failure.
	Closed,
	// The socket failed or memory ran out; the connection has been dropped.
	Io,
}

// Messages larger than this fail the connection; obs-websocket messages are a few kilobytes.
MAX_MESSAGE_SIZE :: 16 * 1024 * 1024
// A handshake larger than this is not a WebSocket handshake worth parsing.
MAX_HANDSHAKE_SIZE :: 16 * 1024
// How long close waits for the peer's closing frame before dropping the TCP connection.
CLOSE_WAIT :: 1 * time.Second
DEFAULT_TIMEOUT :: 5 * time.Second
// The length of a Sec-WebSocket-Accept value: base64 of a 20-byte SHA-1 digest.
ACCEPT_KEY_LEN :: 28

// Close status codes from RFC 6455 section 7.4.1.
CLOSE_NORMAL :: 1000
CLOSE_GOING_AWAY :: 1001
CLOSE_PROTOCOL_ERROR :: 1002
// Reported, never sent: the peer's close frame carried no status code.
CLOSE_NO_STATUS :: 1005
// Reported, never sent: the connection ended without a close frame.
CLOSE_ABNORMAL :: 1006
CLOSE_INVALID_DATA :: 1007
CLOSE_TOO_LARGE :: 1009

// The GUID every handshake hashes into the accept key (RFC 6455 section 1.3).
@(private)
HANDSHAKE_GUID :: "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
// How many bytes one recv may append to the receive buffer.
@(private)
READ_CHUNK :: 64 * 1024
// The largest frame header: two bytes, a 64-bit length and a masking key.
@(private)
MAX_FRAME_HEADER :: 14

Opcode :: enum u8 {
	Continuation = 0x0,
	Text         = 0x1,
	Binary       = 0x2,
	Close        = 0x8,
	Ping         = 0x9,
	Pong         = 0xA,
}

// Which end of the connection a Conn is: clients mask every frame they send and servers mask none.
Role :: enum u8 {
	Client,
	Server,
}

State :: enum u8 {
	Open,
	// This end sent a close frame and is waiting for the peer's.
	Closing,
	Closed,
}

Message_Kind :: enum u8 {
	Text,
	Binary,
}

// One complete message. Text data is valid UTF-8. `data` belongs to the allocator given to receive.
Message :: struct {
	kind: Message_Kind,
	data: []u8,
}

// An open WebSocket connection, made by connect or accept_handshake and released with destroy. The fields
// are readable; only the package changes them. The buffers and close_reason use `allocator`.
Conn :: struct {
	socket:         net.TCP_Socket,
	role:           Role,
	state:          State,
	// The peer's close status (CLOSE_NO_STATUS, CLOSE_ABNORMAL, ...) once the connection has closed, or the
	// status this end sent when it failed the connection.
	close_code:     u16,
	// The peer's close reason, owned by the Conn.
	close_reason:   string,
	socket_open:    bool,
	close_sent:     bool,
	close_received: bool,
	// Received bytes not yet parsed start at rx_start; whole frames are parsed in place.
	rx:             [dynamic]u8,
	rx_start:       int,
	// The fragments of the message being reassembled.
	message:        [dynamic]u8,
	message_kind:   Message_Kind,
	in_fragment:    bool,
	// Scratch for outgoing frames, which are built whole so each goes out in one send.
	tx:             [dynamic]u8,
	allocator:      runtime.Allocator,
}

// Writes the Sec-WebSocket-Accept value for a Sec-WebSocket-Key into `out` and returns it as a string
// that points into `out`: base64(SHA-1(key + HANDSHAKE_GUID)). SHA-1 is what RFC 6455 requires here.
@(require_results)
accept_key :: proc(key: string, out: ^[ACCEPT_KEY_LEN]u8) -> string {
	guid := HANDSHAKE_GUID
	ctx: sha1.Context
	sha1.init(&ctx)
	sha1.update(&ctx, transmute([]u8)key)
	sha1.update(&ctx, transmute([]u8)guid)
	digest: [sha1.DIGEST_SIZE]u8
	sha1.final(&ctx, digest[:])
	encoded, _ := base64.encode_into_buf(out[:], digest[:])
	return string(encoded)
}

// Opens a client connection to ws://host:port/path. `host` is an IP address or a host name without a
// port. The timeout covers the TCP connect and the whole handshake. On error nothing is left open.
@(require_results)
connect :: proc(
	host: string,
	port: int,
	path := "/",
	timeout: time.Duration = DEFAULT_TIMEOUT,
	allocator := context.allocator,
) -> (
	c: Conn,
	err: Error,
) {
	deadline := time.tick_add(time.tick_now(), timeout)

	endpoint: net.Endpoint
	if address := net.parse_address(host); address != nil {
		endpoint.address = address
	} else {
		ep4, ep6, resolve_err := net.resolve(host)
		if resolve_err != nil {
			return {}, .Dial
		}
		endpoint = ep4 if ep4.address != nil else ep6
		if endpoint.address == nil {
			return {}, .Dial
		}
	}
	endpoint.port = port

	socket := dial_with_timeout(endpoint, time.tick_diff(time.tick_now(), deadline)) or_return
	c = make_conn(socket, .Client, allocator)
	defer if err != .None {
		destroy(&c)
	}

	raw_key: [16]u8
	crypto.rand_bytes(raw_key[:])
	key_buffer: [24]u8
	key_bytes, _ := base64.encode_into_buf(key_buffer[:], raw_key[:])
	key := string(key_bytes)

	port_buffer: [20]u8
	port_text := strconv.write_int(port_buffer[:], i64(port), 10)
	// An IPv6 literal needs brackets in the Host header.
	open, close_bracket := "", ""
	if strings.contains_rune(host, ':') {
		open, close_bracket = "[", "]"
	}
	clear(&c.tx)
	request_ok := append_strings(
		&c.tx,
		"GET ", path, " HTTP/1.1\r\n",
		"Host: ", open, host, close_bracket, ":", port_text, "\r\n",
		"Upgrade: websocket\r\n",
		"Connection: Upgrade\r\n",
		"Sec-WebSocket-Key: ", key, "\r\n",
		"Sec-WebSocket-Version: 13\r\n",
		"\r\n",
	)
	if !request_ok {
		return c, .Io
	}
	send_all(&c, c.tx[:]) or_return

	head := read_handshake(&c, deadline) or_return
	status_line, _, fields := strings.partition(head, "\r\n")
	if !strings.has_prefix(status_line, "HTTP/1.1 101") || (len(status_line) > 12 && status_line[12] != ' ') {
		return c, .Handshake
	}
	upgrade, _ := header_value(fields, "Upgrade")
	connection, _ := header_value(fields, "Connection")
	accept, _ := header_value(fields, "Sec-WebSocket-Accept")
	expected_buffer: [ACCEPT_KEY_LEN]u8
	expected := accept_key(key, &expected_buffer)
	if !has_token(upgrade, "websocket") || !has_token(connection, "upgrade") || accept != expected {
		return c, .Handshake
	}
	return c, .None
}

// Performs the server side of the opening handshake on an accepted socket: reads the client's Upgrade
// request and answers 101 with the matching accept key, or 400 when the request is not a WebSocket
// handshake. The Conn owns the socket from here on; on error the socket is closed.
@(require_results)
accept_handshake :: proc(
	socket: net.TCP_Socket,
	timeout: time.Duration = DEFAULT_TIMEOUT,
	allocator := context.allocator,
) -> (
	c: Conn,
	err: Error,
) {
	deadline := time.tick_add(time.tick_now(), timeout)
	c = make_conn(socket, .Server, allocator)
	_ = net.set_option(socket, .TCP_Nodelay, true)
	defer if err != .None {
		if err == .Handshake && c.socket_open {
			rejection := "HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
			_, _ = net.send_tcp(c.socket, transmute([]u8)rejection)
		}
		destroy(&c)
	}

	head := read_handshake(&c, deadline) or_return
	request_line, _, fields := strings.partition(head, "\r\n")
	if !strings.has_prefix(request_line, "GET ") || !strings.has_suffix(request_line, " HTTP/1.1") {
		return c, .Handshake
	}
	upgrade, _ := header_value(fields, "Upgrade")
	connection, _ := header_value(fields, "Connection")
	version, _ := header_value(fields, "Sec-WebSocket-Version")
	key, _ := header_value(fields, "Sec-WebSocket-Key")
	// A key is 16 random bytes in base64, which is always 24 characters.
	upgrading := has_token(upgrade, "websocket") && has_token(connection, "upgrade")
	if !upgrading || version != "13" || len(key) != 24 {
		return c, .Handshake
	}

	accept_buffer: [ACCEPT_KEY_LEN]u8
	accept := accept_key(key, &accept_buffer)
	clear(&c.tx)
	response_ok := append_strings(
		&c.tx,
		"HTTP/1.1 101 Switching Protocols\r\n",
		"Upgrade: websocket\r\n",
		"Connection: Upgrade\r\n",
		"Sec-WebSocket-Accept: ", accept, "\r\n",
		"\r\n",
	)
	if !response_ok {
		return c, .Io
	}
	send_all(&c, c.tx[:]) or_return
	return c, .None
}

@(require_results)
send_text :: proc(c: ^Conn, text: string) -> Error {
	return send_frame(c, .Text, transmute([]u8)text)
}

@(require_results)
send_binary :: proc(c: ^Conn, data: []u8) -> Error {
	return send_frame(c, .Binary, data)
}

// Sends one frame. send_text and send_binary cover whole messages; this is for fragmented messages (a Text
// or Binary frame with fin = false, then Continuation frames) and pings. Closing goes through close, so
// .Close is refused with .Protocol, as are control frames over 125 bytes or fragmented.
@(require_results)
send_frame :: proc(c: ^Conn, opcode: Opcode, payload: []u8, fin := true) -> Error {
	if c.state != .Open {
		return .Closed
	}
	is_control := u8(opcode) >= u8(Opcode.Close)
	if opcode == .Close || (is_control && (len(payload) > 125 || !fin)) {
		return .Protocol
	}
	return write_frame(c, opcode, payload, fin)
}

// Waits up to `timeout` for the next complete message; a timeout of zero or less only takes what has
// already arrived. Pings are answered and pongs dropped on the way. On .Timeout partial frames and fragments
// stay buffered and the connection is unchanged. A close frame from the peer is answered and reported as
// .Closed with close_code and close_reason set. The message data is allocated with `allocator`.
@(require_results)
receive :: proc(
	c: ^Conn,
	timeout: time.Duration,
	allocator := context.allocator,
) -> (
	message: Message,
	err: Error,
) {
	if c.state != .Open {
		return {}, .Closed
	}
	return next_message(c, time.tick_add(time.tick_now(), timeout), allocator, true)
}

// Starts the close handshake with `code`, waits up to CLOSE_WAIT for the peer's closing frame (dropping any
// messages that arrive first) and closes the socket. Safe to call on a connection that is already closed.
close :: proc(c: ^Conn, code: u16 = CLOSE_NORMAL) {
	if c.state == .Open {
		c.state = .Closing
		if write_close(c, code) == .None {
			deadline := time.tick_add(time.tick_now(), CLOSE_WAIT)
			for c.state == .Closing {
				if _, err := next_message(c, deadline, context.allocator, false); err != .None {
					break
				}
			}
		}
	}
	drop(c)
}

// Releases everything the Conn owns. A connection that is still open is dropped without a close
// handshake; call close first for a graceful end.
destroy :: proc(c: ^Conn) {
	drop(c)
	delete(c.rx)
	delete(c.message)
	delete(c.tx)
	delete(c.close_reason, c.allocator)
	c^ = {}
}

@(private, require_results)
make_conn :: proc(socket: net.TCP_Socket, role: Role, allocator: runtime.Allocator) -> Conn {
	return Conn {
		socket = socket,
		role = role,
		socket_open = true,
		rx = make([dynamic]u8, allocator),
		message = make([dynamic]u8, allocator),
		tx = make([dynamic]u8, allocator),
		allocator = allocator,
	}
}

// The frame parser and message assembler behind receive and close. `deliver` false drops messages instead
// of copying them out, for close's wait.
@(private, require_results)
next_message :: proc(
	c: ^Conn,
	deadline: time.Tick,
	allocator: runtime.Allocator,
	deliver: bool,
) -> (
	message: Message,
	err: Error,
) {
	for c.state != .Closed {
		opcode, fin, payload, size, parse_err := parse_frame(c)
		if parse_err != .None {
			fail(c, CLOSE_TOO_LARGE if parse_err == .Too_Large else CLOSE_PROTOCOL_ERROR)
			return {}, parse_err
		}
		if size == 0 {
			fill(c, deadline) or_return
			continue
		}
		c.rx_start += size

		switch opcode {
		case .Text, .Binary:
			if c.in_fragment {
				fail(c, CLOSE_PROTOCOL_ERROR)
				return {}, .Protocol
			}
			clear(&c.message)
			c.message_kind = .Text if opcode == .Text else .Binary
			append_fragment(c, payload) or_return
			c.in_fragment = !fin
		case .Continuation:
			if !c.in_fragment {
				fail(c, CLOSE_PROTOCOL_ERROR)
				return {}, .Protocol
			}
			append_fragment(c, payload) or_return
			c.in_fragment = !fin
		case .Ping:
			// After this end sent its close frame nothing more may be sent, pongs included.
			if !c.close_sent {
				write_frame(c, .Pong, payload, true) or_return
			}
			continue
		case .Pong:
			continue
		case .Close:
			return {}, receive_close(c, payload)
		case:
			fail(c, CLOSE_PROTOCOL_ERROR)
			return {}, .Protocol
		}

		if c.in_fragment {
			continue
		}
		if c.message_kind == .Text && !utf8.valid_string(string(c.message[:])) {
			fail(c, CLOSE_INVALID_DATA)
			return {}, .Protocol
		}
		message.kind = c.message_kind
		if deliver {
			data, alloc_err := make([]u8, len(c.message), allocator)
			if alloc_err != nil {
				return {}, .Io
			}
			copy(data, c.message[:])
			message.data = data
		}
		clear(&c.message)
		return message, .None
	}
	return {}, .Closed
}

// Parses the frame at the start of the unparsed bytes and unmasks its payload in place. `size` is the
// frame's length in bytes, or 0 when the frame has not fully arrived yet. The payload points into rx and
// stays valid until the next fill.
@(private, require_results)
parse_frame :: proc(
	c: ^Conn,
) -> (
	opcode: Opcode,
	fin: bool,
	payload: []u8,
	size: int,
	err: Error,
) {
	data := c.rx[c.rx_start:]
	if len(data) < 2 {
		return
	}
	if data[0] & 0x70 != 0 {
		// No extension is negotiated, so the reserved bits must be clear.
		return .Continuation, false, nil, 0, .Protocol
	}
	fin = data[0] & 0x80 != 0
	opcode = Opcode(data[0] & 0x0F)
	masked := data[1] & 0x80 != 0
	// Clients must mask every frame and servers none (RFC 6455 section 5.1).
	if masked != (c.role == .Server) {
		return .Continuation, false, nil, 0, .Protocol
	}

	length := u64(data[1] & 0x7F)
	header := 2
	if length == 126 {
		if len(data) < 4 {
			return .Continuation, false, nil, 0, .None
		}
		length = u64(data[2]) << 8 | u64(data[3])
		header = 4
	} else if length == 127 {
		if len(data) < 10 {
			return .Continuation, false, nil, 0, .None
		}
		length = 0
		for i in 2 ..< 10 {
			length = length << 8 | u64(data[i])
		}
		if length >> 63 != 0 {
			return .Continuation, false, nil, 0, .Protocol
		}
		header = 10
	}
	if u8(opcode) >= u8(Opcode.Close) && (length > 125 || !fin) {
		return .Continuation, false, nil, 0, .Protocol
	}
	if length > MAX_MESSAGE_SIZE {
		return .Continuation, false, nil, 0, .Too_Large
	}

	mask: [4]u8
	if masked {
		if len(data) < header + 4 {
			return .Continuation, false, nil, 0, .None
		}
		copy(mask[:], data[header:header + 4])
		header += 4
	}
	total := header + int(length)
	if len(data) < total {
		return .Continuation, false, nil, 0, .None
	}
	payload = data[header:total]
	if masked {
		apply_mask(payload, mask)
	}
	return opcode, fin, payload, total, .None
}

// Reads whatever the socket has, waiting no later than `deadline`. On .Timeout nothing changes.
@(private, require_results)
fill :: proc(c: ^Conn, deadline: time.Tick) -> Error {
	if !c.socket_open {
		return .Closed
	}
	ready, ok := wait_readable(c.socket, time.tick_diff(time.tick_now(), deadline))
	if !ok {
		drop(c)
		return .Io
	}
	if !ready {
		return .Timeout
	}

	// Parsed frames are gone; move the unparsed tail to the front before reading more.
	if c.rx_start > 0 {
		remaining := len(c.rx) - c.rx_start
		copy(c.rx[:remaining], c.rx[c.rx_start:])
		_ = resize(&c.rx, remaining)
		c.rx_start = 0
	}
	old_len := len(c.rx)
	if non_zero_resize(&c.rx, old_len + READ_CHUNK) != nil {
		drop(c)
		return .Io
	}
	count, recv_err := net.recv_tcp(c.socket, c.rx[old_len:])
	_ = resize(&c.rx, old_len + max(count, 0))
	if recv_err != nil {
		drop(c)
		return .Io
	}
	if count == 0 {
		// The peer closed TCP without finishing the close handshake.
		if !c.close_received {
			c.close_code = CLOSE_ABNORMAL
		}
		drop(c)
		return .Closed
	}
	return .None
}

// Reads up to the blank line that ends an HTTP head and returns the head without it. The bytes after it are
// already frames and stay buffered. The head points into rx and stays valid until the next fill.
@(private, require_results)
read_handshake :: proc(c: ^Conn, deadline: time.Tick) -> (head: string, err: Error) {
	for {
		data := string(c.rx[c.rx_start:])
		if end := strings.index(data, "\r\n\r\n"); end >= 0 {
			c.rx_start += end + 4
			return data[:end], .None
		}
		if len(data) > MAX_HANDSHAKE_SIZE {
			return "", .Handshake
		}
		switch fill(c, deadline) {
		case .None:
		case .Timeout:
			return "", .Timeout
		case .Io:
			return "", .Io
		case .Dial, .Handshake, .Protocol, .Too_Large, .Closed:
			return "", .Handshake
		}
	}
}

@(private, require_results)
append_fragment :: proc(c: ^Conn, payload: []u8) -> Error {
	if len(c.message) + len(payload) > MAX_MESSAGE_SIZE {
		fail(c, CLOSE_TOO_LARGE)
		return .Too_Large
	}
	if _, alloc_err := append(&c.message, ..payload); alloc_err != nil {
		drop(c)
		return .Io
	}
	return .None
}

// Handles the peer's close frame: records its status, answers with the same status unless this end already
// sent its own close frame, and closes the socket since both frames have now been exchanged.
@(private, require_results)
receive_close :: proc(c: ^Conn, payload: []u8) -> Error {
	code: u16 = CLOSE_NO_STATUS
	reason := ""
	if len(payload) == 1 {
		fail(c, CLOSE_PROTOCOL_ERROR)
		return .Protocol
	}
	if len(payload) >= 2 {
		code = u16(payload[0]) << 8 | u16(payload[1])
		reason = string(payload[2:])
		if !valid_close_code(code) || !utf8.valid_string(reason) {
			fail(c, CLOSE_PROTOCOL_ERROR)
			return .Protocol
		}
	}
	c.close_received = true
	c.close_code = code
	delete(c.close_reason, c.allocator)
	// The reason is informational; losing it to an allocation failure is not worth failing the close for.
	c.close_reason, _ = strings.clone(reason, c.allocator)
	if !c.close_sent {
		c.close_sent = true
		_ = write_frame(c, .Close, payload[:min(len(payload), 2)], true)
	}
	drop(c)
	return .Closed
}

// Codes a peer may send in a close frame (RFC 6455 section 7.4).
@(private, require_results)
valid_close_code :: proc(code: u16) -> bool {
	switch code {
	case 1000 ..= 1003, 1007 ..= 1014, 3000 ..= 4999:
		return true
	}
	return false
}

@(private, require_results)
write_close :: proc(c: ^Conn, code: u16) -> Error {
	c.close_sent = true
	body := [2]u8{u8(code >> 8), u8(code)}
	return write_frame(c, .Close, body[:], true)
}

// Fails the connection after a protocol violation: sends a close frame with `code` if none went out yet
// and drops the socket without waiting for an answer.
@(private)
fail :: proc(c: ^Conn, code: u16) {
	if c.socket_open && !c.close_sent {
		_ = write_close(c, code)
	}
	c.close_code = code
	drop(c)
}

// Closes the socket without any handshake and marks the connection closed.
@(private)
drop :: proc(c: ^Conn) {
	if c.socket_open {
		_ = net.shutdown(c.socket, .Both)
		net.close(c.socket)
		c.socket_open = false
	}
	c.state = .Closed
}

// Builds a frame in tx and sends it. Client frames are masked with a fresh random key.
@(private, require_results)
write_frame :: proc(c: ^Conn, opcode: Opcode, payload: []u8, fin: bool) -> Error {
	if !c.socket_open {
		return .Closed
	}
	header: [MAX_FRAME_HEADER]u8
	header[0] = u8(opcode) | (0x80 if fin else 0)
	mask_bit: u8 = 0x80 if c.role == .Client else 0
	length := len(payload)
	header_len := 2
	switch {
	case length < 126:
		header[1] = mask_bit | u8(length)
	case length <= 0xFFFF:
		header[1] = mask_bit | 126
		header[2] = u8(length >> 8)
		header[3] = u8(length)
		header_len = 4
	case:
		header[1] = mask_bit | 127
		for i in 0 ..< 8 {
			header[2 + i] = u8(u64(length) >> uint(56 - 8 * i))
		}
		header_len = 10
	}
	mask: [4]u8
	if c.role == .Client {
		crypto.rand_bytes(mask[:])
		copy(header[header_len:], mask[:])
		header_len += 4
	}

	if non_zero_resize(&c.tx, header_len + length) != nil {
		return .Io
	}
	copy(c.tx[:header_len], header[:header_len])
	copy(c.tx[header_len:], payload)
	if c.role == .Client {
		apply_mask(c.tx[header_len:], mask)
	}
	return send_all(c, c.tx[:])
}

@(private, require_results)
send_all :: proc(c: ^Conn, data: []u8) -> Error {
	if _, send_err := net.send_tcp(c.socket, data); send_err != nil {
		drop(c)
		return .Io
	}
	return .None
}

@(private)
apply_mask :: proc(data: []u8, mask: [4]u8) {
	for i in 0 ..< len(data) {
		data[i] ~= mask[i & 3]
	}
}

@(private, require_results)
append_strings :: proc(buffer: ^[dynamic]u8, parts: ..string) -> bool {
	for part in parts {
		if _, alloc_err := append(buffer, part); alloc_err != nil {
			return false
		}
	}
	return true
}

// Finds a header in the lines after the start line; names compare case-insensitively.
@(private, require_results)
header_value :: proc(fields: string, name: string) -> (value: string, found: bool) {
	rest := fields
	for line in strings.split_iterator(&rest, "\r\n") {
		colon := strings.index_byte(line, ':')
		if colon >= 0 && strings.equal_fold(strings.trim_space(line[:colon]), name) {
			return strings.trim_space(line[colon + 1:]), true
		}
	}
	return "", false
}

// Whether a comma-separated header value lists `token`, case-insensitively.
@(private, require_results)
has_token :: proc(value: string, token: string) -> bool {
	rest := value
	for item in strings.split_iterator(&rest, ",") {
		if strings.equal_fold(strings.trim_space(item), token) {
			return true
		}
	}
	return false
}
