package websocket

import "core:net"
import win "core:sys/windows"
import "core:time"

// The Winsock parts that core:net does not offer: a connect that gives up after a timeout and a wait for
// readable data that leaves the socket untouched when nothing arrives. Winsock leaves a socket in an
// indeterminate state after an SO_RCVTIMEO timeout, so receive timeouts poll before every recv instead.

// Connects a blocking TCP socket to the endpoint, giving up with .Timeout once the timeout has passed. The
// connect runs non-blocking and is polled for writability; the socket is blocking again when it returns.
@(private, require_results)
dial_with_timeout :: proc(
	endpoint: net.Endpoint,
	timeout: time.Duration,
) -> (
	socket: net.TCP_Socket,
	err: Error,
) {
	created, create_err := net.create_socket(net.family_from_endpoint(endpoint), .TCP)
	if create_err != nil {
		return {}, .Dial
	}
	socket = created.(net.TCP_Socket)
	defer if err != .None {
		net.close(socket)
	}
	if net.set_blocking(socket, false) != nil {
		return socket, .Dial
	}

	address := endpoint_to_sockaddr(endpoint)
	if win.connect(win.SOCKET(socket), &address, size_of(address)) == win.SOCKET_ERROR {
		if win.WSAGetLastError() != win.WSAEWOULDBLOCK {
			return socket, .Dial
		}
		poll := win.WSA_POLLFD {
			fd     = win.SOCKET(socket),
			events = win.POLLWRNORM,
		}
		ready := win.WSAPoll(&poll, 1, poll_milliseconds(timeout))
		if ready == 0 {
			return socket, .Timeout
		}
		if ready < 0 || poll.revents & (win.POLLERR | win.POLLHUP) != 0 {
			return socket, .Dial
		}
		// A refused connect can still report writable; SO_ERROR holds the real outcome.
		socket_error: i32
		length := i32(size_of(socket_error))
		status := win.getsockopt(
			win.SOCKET(socket),
			win.SOL_SOCKET,
			win.SO_ERROR,
			([^]win.c_char)(&socket_error),
			&length,
		)
		if status == win.SOCKET_ERROR || socket_error != 0 {
			return socket, .Dial
		}
	}

	if net.set_blocking(socket, true) != nil {
		return socket, .Dial
	}
	// Small frames go out at once; the option is an optimisation, so a failure is not an error.
	_ = net.set_option(socket, .TCP_Nodelay, true)
	return socket, .None
}

// Waits until the socket has data to read or the peer closed it. `ready` is false when the timeout passed
// first; `ok` is false when the poll itself failed. A timeout of zero or less only checks.
@(private, require_results)
wait_readable :: proc(socket: net.TCP_Socket, timeout: time.Duration) -> (ready: bool, ok: bool) {
	poll := win.WSA_POLLFD {
		fd     = win.SOCKET(socket),
		events = win.POLLRDNORM,
	}
	count := win.WSAPoll(&poll, 1, poll_milliseconds(timeout))
	if count < 0 {
		return false, false
	}
	return count > 0, true
}

// Rounds a timeout up to whole milliseconds, so a sub-millisecond remainder still waits instead of spinning.
@(private, require_results)
poll_milliseconds :: proc(timeout: time.Duration) -> i32 {
	if timeout <= 0 {
		return 0
	}
	milliseconds := (timeout + time.Millisecond - 1) / time.Millisecond
	return i32(min(milliseconds, time.Duration(max(i32))))
}

@(private, require_results)
endpoint_to_sockaddr :: proc(endpoint: net.Endpoint) -> (address: win.SOCKADDR_STORAGE_LH) {
	switch ip in endpoint.address {
	case net.IP4_Address:
		(^win.sockaddr_in)(&address)^ = win.sockaddr_in {
			sin_family = u16(win.AF_INET),
			sin_port   = u16be(endpoint.port),
			sin_addr   = transmute(win.in_addr)ip,
		}
	case net.IP6_Address:
		(^win.sockaddr_in6)(&address)^ = win.sockaddr_in6 {
			sin6_family = u16(win.AF_INET6),
			sin6_port   = u16be(endpoint.port),
			sin6_addr   = transmute(win.in6_addr)ip,
		}
	}
	return
}
