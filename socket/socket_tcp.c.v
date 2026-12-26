module socket

pub const max_connection_size = 1024

// listen() backlog: the depth of the kernel's queue of established-but-not-yet-
// accepted connections. The kernel silently clamps this to
// /proc/sys/net/core/somaxconn, so we pass a large value and let the OS cap it —
// a small backlog drops SYNs during accept bursts (e.g. a benchmark ramping up
// hundreds of connections at once). rust-epoll, the reference epoll server, uses
// the same 65536.
pub const listen_backlog = 65536

$if !windows {
	#include <fcntl.h>
	#include <sys/socket.h>
	#include <netinet/in.h>
	// superset of previous
	#include <netinet/ip.h>
	#include <netinet/tcp.h> // TCP_NODELAY
	#include <arpa/inet.h> // inet_ntop
}

fn C.getpeername(fd int, addr voidptr, addrlen &u32) int
fn C.inet_ntop(af int, src voidptr, dst &char, size int) &char

$if linux {
	// accept4 sets the client socket non-blocking atomically, saving the two
	// fcntl() syscalls that set_blocking() would otherwise do per connection.
	fn C.accept4(sockfd int, address voidptr, addrlen voidptr, flags int) int
}

fn C.socket(socket_family int, socket_type int, protocol int) int

$if linux {
	fn C.bind(sockfd int, addr &C.sockaddr_in, addrlen u32) int
} $else {
	fn C.bind(sockfd int, addr voidptr, addrlen u32) int // Use voidptr for generic sockaddr
}

fn C.setsockopt(__fd int, __level int, __optname int, __optval voidptr, __optlen u32) int
fn C.listen(__fd int, __n int) int
fn C.perror(s &char)
fn C.close(fd int) int
fn C.shutdown(__fd int, __how int) int

$if linux {
	fn C.accept(sockfd int, address &C.sockaddr_in, addrlen &u32) int
} $else {
	fn C.accept(sockfd int, address voidptr, addrlen &u32) int // Use voidptr here too
}

fn C.htons(__hostshort u16) u16
fn C.ntohs(__netshort u16) u16
fn C.getsockname(fd int, addr voidptr, addrlen &u32) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.connect(sockfd int, addr &C.sockaddr_in, addrlen u32) int

// An IP socket address is defined as a combination of an IP
// interface address and a 16-bit port number.  The basic IP protocol
// does not supply port numbers, they are implemented by higher level
// protocols like udp(7) and tcp(7).  On raw sockets sin_port is set
// to the IP protocol.
//
// sin_addr is the raw network-order u32, not a `C.in_addr` wrapper struct:
// vlib/net declares `C.sockaddr_in.sin_addr u32`, and V unifies C struct
// declarations by name across modules, so any program importing both this
// module and `net` (the tests do) must agree on the field type. Same bytes
// either way - in_addr is a one-member struct.
struct C.sockaddr_in {
	// address family: AF_INET
	sin_family u16
	// port in network byte order
	sin_port u16
	// internet address, network byte order
	sin_addr u32
}

// Helper for client connections (for testing)
pub fn connect_to_server(port int) !int {
	println('[client] Creating client socket...')
	// The unix body lives in `$else`: comptime early-return alone doesn't stop
	// the checker, and on Windows C.socket/C.accept return u64 (SOCKET), so
	// the unix int-typed code must not be typechecked there.
	$if windows {
		return connect_to_server_on_windows(port)
	} $else {
		client_fd := C.socket(C.AF_INET, C.SOCK_STREAM, 0)
		if client_fd < 0 {
			println('[client] Failed to create client socket')
			return error('Failed to create client socket')
		}
		mut addr := C.sockaddr_in{
			sin_family: u16(C.AF_INET)
			sin_port:   C.htons(u16(port))
			sin_addr:   u32(C.INADDR_ANY) // 0.0.0.0
		}
		println('[client] Connecting to server on port ${port} (0.0.0.0)...')
		// Cast to voidptr for OS compatibility
		if C.connect(client_fd, voidptr(&addr), sizeof(addr)) < 0 {
			println('[client] Failed to connect to server')
			C.close(client_fd)
			return error('Failed to connect to server')
		}
		println('[client] Connected to server, fd=${client_fd}')
		return client_fd
	}
}

// Setup and teardown for server sockets.

pub fn set_blocking(fd int, blocking bool) {
	$if windows {
		mut mode := u32(if blocking { 0 } else { 1 })
		if C.ioctlsocket(fd, C.FIONBIO, &mode) != 0 {
			eprintln(@LOCATION + ' ioctlsocket failed: ${C.WSAGetLastError()}')
		}
	} $else {
		flags := C.fcntl(fd, C.F_GETFL, 0)
		if flags == -1 {
			eprintln(@LOCATION)
			return
		}
		new_flags := if blocking { flags & ~C.O_NONBLOCK } else { flags | C.O_NONBLOCK }
		C.fcntl(fd, C.F_SETFL, new_flags)
	}
}

// set_tcp_nodelay disables Nagle's algorithm so small responses go out
// immediately instead of waiting to coalesce. Standard for request/response
// HTTP servers; the win shows on real networks (negligible on loopback).
pub fn set_tcp_nodelay(fd int) {
	// IPPROTO_TCP/TCP_NODELAY exist on every platform (winsock2.h on Windows).
	opt := 1
	C.setsockopt(fd, C.IPPROTO_TCP, C.TCP_NODELAY, &opt, sizeof(opt))
}

// set_nosigpipe stops send() to a dead peer from raising SIGPIPE on
// macOS/BSD, where there is no MSG_NOSIGNAL send flag — the suppression is a
// per-socket option instead. No-op elsewhere.
pub fn set_nosigpipe(fd int) {
	$if darwin {
		opt := 1
		C.setsockopt(fd, C.SOL_SOCKET, C.SO_NOSIGPIPE, &opt, sizeof(opt))
	}
}

// accept_client accepts a connection and returns a NON-BLOCKING client fd
// (or <0). On Linux this is a single accept4() syscall; elsewhere it falls
// back to accept() + fcntl (+ SO_NOSIGPIPE on darwin). On macOS and Windows a
// process the server starts does not inherit it; on Linux it does (vanilla#315).
pub fn accept_client(server_fd int) int {
	$if linux {
		return C.accept4(server_fd, C.NULL, C.NULL, C.SOCK_NONBLOCK)
	} $else $if windows {
		// Winsock SOCKET handles are 32-bit-significant, so the int fd
		// convention holds (INVALID_SOCKET truncates to -1). The accepted
		// socket is made NON-BLOCKING like on every other backend: overlapped
		// (IOCP) operations are asynchronous regardless of the mode, and the
		// mode makes the timeout sweep's synchronous courtesy 408 BEST-EFFORT —
		// against a full kernel send buffer it fails with WSAEWOULDBLOCK
		// instead of blocking the whole worker thread behind one stalled peer
		// (the epoll backend gets the same safety from O_NONBLOCK + EAGAIN).
		fd := C.accept(server_fd, C.NULL, C.NULL)
		if fd >= 0 {
			no_inherit(fd)
			set_blocking(fd, false)
		}
		return fd
	} $else {
		fd := C.accept(server_fd, C.NULL, C.NULL)
		if fd >= 0 {
			// A new socket has no other status flag to keep: no F_GETFL first.
			C.fcntl(fd, C.F_SETFL, C.O_NONBLOCK)
			C.fcntl(fd, C.F_SETFD, C.FD_CLOEXEC)
			set_nosigpipe(fd)
		}
		return fd
	}
}

// peer_addr returns the remote IPv4 address of a connected socket as text (e.g.
// "203.0.113.7"), or '' on error. It ALLOCATES that string on every call, so it
// does not belong on a request-serving path: handlers use peer_ipv4, which
// returns the same address as a u32 and allocates nothing.
pub fn peer_addr(fd int) string {
	// One body for every platform: ws2_32 exports getpeername and inet_ntop
	// with the same shapes the unix headers declare.
	mut a := C.sockaddr_in{}
	mut l := u32(sizeof(a))
	if C.getpeername(fd, voidptr(&a), &l) != 0 {
		return ''
	}
	// Family guard: on an AF_UNIX socket the bytes at sin_addr are path data,
	// not an IPv4 address — there is no peer IP to report.
	if int(a.sin_family) != C.AF_INET {
		return ''
	}
	mut buf := [46]u8{} // INET6_ADDRSTRLEN
	if C.inet_ntop(C.AF_INET, voidptr(&a.sin_addr), &char(&buf[0]), 46) == 0 {
		return ''
	}
	return unsafe { cstring_to_vstring(&char(&buf[0])) }
}

// peer_ipv4 returns the remote IPv4 address of a connected socket as a
// host-order u32 (127.0.0.1 is 0x7f000001), or none when the peer has no IPv4
// address: a getpeername failure, an AF_UNIX peer, or a plain IPv6 peer. An
// IPv4-mapped IPv6 peer (::ffff:a.b.c.d, how a dual-stack listener sees an
// IPv4 client) yields its IPv4 address. Call it from a handler only when you
// need the client IP (rate limiting, IP blocks, proxy trust): one getpeername
// syscall, no allocation, and the handler contract stays intact.
//
// One body for every platform: the IPv4 address sits at byte 4 of a
// sockaddr_in and the IPv6 one at byte 8 of a sockaddr_in6 on Linux, macOS and
// Windows alike, and the family is read through the C struct, which knows
// where each platform keeps it.
@[direct_array_access]
pub fn peer_ipv4(fd int) ?u32 {
	// Room for a sockaddr_in6 (28 bytes), 8-byte aligned. A longer address
	// (AF_UNIX) comes back truncated, or as an error on Windows: either way it
	// is not IPv4.
	mut a := [4]u64{}
	mut l := u32(sizeof(a))
	if C.getpeername(fd, voidptr(&a[0]), &l) != 0 {
		return none
	}
	family := int(unsafe { &C.sockaddr_in(voidptr(&a[0])) }.sin_family)
	b := unsafe { &u8(&a[0]) }
	mut at := 4 // sockaddr_in.sin_addr
	// One unsafe block, not `unsafe { x } != y`: V emits that comparison
	// without parentheses around x.
	unsafe {
		if family == C.AF_INET6 {
			// sin6_addr at byte 8 is ::ffff:a.b.c.d only as ten zero bytes,
			// two 0xff, then the IPv4 address.
			if a[1] != 0 || b[16] != 0 || b[17] != 0 || b[18] != 0xff || b[19] != 0xff {
				return none
			}
			at = 20
		} else if family != C.AF_INET {
			return none
		}
		return u32(b[at]) << 24 | u32(b[at + 1]) << 16 | u32(b[at + 2]) << 8 | u32(b[at + 3])
	}
}

// shutdown_write half-closes a socket (SHUT_WR / SD_SEND = 1 on every platform):
// our side stops sending, the peer reads EOF, but the socket still RECEIVES —
// how a client says "request done, still waiting for the response" (RFC 9112
// §9.6 tests exercise exactly this against the server).
pub fn shutdown_write(fd int) {
	C.shutdown(fd, 1)
}

// local_port returns the local port a bound socket actually holds — the kernel's
// answer, not the requested one — or -1 on error. This is how `port: 0`
// (ephemeral bind) is resolved to a real port. One body for every platform:
// ws2_32 exports getsockname and ntohs with the same shapes the unix headers
// declare (same convention as peer_addr above).
pub fn local_port(fd int) int {
	mut a := C.sockaddr_in{}
	mut l := u32(sizeof(a))
	if C.getsockname(fd, voidptr(&a), &l) != 0 {
		return -1
	}
	// Family guard: an AF_UNIX listener has no port — the bytes at sin_port
	// would be the first two path characters.
	if int(a.sin_family) != C.AF_INET {
		return -1
	}
	return int(C.ntohs(a.sin_port))
}

pub fn close_socket(fd int) {
	$if windows {
		C.closesocket(fd)
	} $else {
		C.close(fd)
	}
}

// shutdown_socket stops a listening socket and closes it. On Linux/Unix it first
// calls shutdown(SHUT_RDWR): unlike close(), that terminates an io_uring multishot
// accept armed on the socket (the ring holds its own file reference, so close()
// alone would not cancel the accept). For a listener that no thread accepts on
// any more (Listeners.close). SHUT_RDWR is 2 on every platform.
pub fn shutdown_socket(fd int) {
	$if !windows {
		C.shutdown(fd, 2) // SHUT_RDWR
	}
	close_socket(fd)
}

// create_server_socket opens a non-blocking TCP listener on 0.0.0.0:`port`.
// A failed step (socket, setsockopt, bind, listen: EADDRINUSE, EACCES,
// EMFILE…) closes the fd and returns an error carrying errno as its code, so
// new_server hands it to the caller instead of ending the process.
pub fn create_server_socket(port int) !int {
	// Unix body in `$else` — see connect_to_server for why.
	$if windows {
		return create_server_socket_on_windows(port)
	} $else {
		server_fd := C.socket(C.AF_INET, C.SOCK_STREAM, 0)
		if server_fd < 0 {
			return listen_error(-1, 'socket', port)
		}

		set_blocking(server_fd, false)

		opt := 1
		// On Linux, also set SO_REUSEPORT for load balancing between threads
		$if linux {
			// On Linux/other Unix, use SO_REUSEPORT for socket sharding/load balancing
			// SO_REUSEPORT allows multiple workers to bind() and accept() independently
			if C.setsockopt(server_fd, C.SOL_SOCKET, C.SO_REUSEPORT, &opt, sizeof(opt)) < 0 {
				return listen_error(server_fd, 'setsockopt SO_REUSEPORT', port)
			}

			eprintln('[socket] SO_REUSEPORT enabled for load balancing')
		} $else {
			C.fcntl(server_fd, C.F_SETFD, C.FD_CLOEXEC) // see accept_client
			if C.setsockopt(server_fd, C.SOL_SOCKET, C.SO_REUSEADDR, &opt, sizeof(opt)) < 0 {
				return listen_error(server_fd, 'setsockopt SO_REUSEADDR', port)
			}
		}

		// Bind to INADDR_ANY (0.0.0.0)
		println('[socket] Binding to 0.0.0.0:${port}')
		server_addr := C.sockaddr_in{
			sin_family: u16(C.AF_INET)
			sin_port:   C.htons(u16(port))
			sin_addr:   u32(C.INADDR_ANY) // 0.0.0.0
		}

		// Cast to voidptr to fix the type mismatch
		if C.bind(server_fd, voidptr(&server_addr), sizeof(server_addr)) < 0 {
			return listen_error(server_fd, 'bind', port)
		}

		if C.listen(server_fd, listen_backlog) < 0 {
			return listen_error(server_fd, 'listen', port)
		}

		return server_fd
	}
}

// listen_error closes `fd` (if open) and returns the failed `step` as an
// error: errno's text in the message, errno itself as the code. errno is read
// first, before close() can overwrite it.
fn listen_error(fd int, step string, port int) IError {
	code := C.errno
	if fd >= 0 {
		close_socket(fd)
	}
	return error_with_code('${step} 0.0.0.0:${port}: ${unsafe { cstring_to_vstring(C.strerror(code)) }}',
		code)
}
