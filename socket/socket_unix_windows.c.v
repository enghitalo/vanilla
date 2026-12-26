module socket

// AF_UNIX stream listeners on Windows (10 1803 and later): the counterpart of
// socket_unix_nix.c.v. The IOCP backend treats the returned fd exactly like a
// TCP listener. What is different here:
//   • who may connect is decided by the access rules of the folder the socket
//     file is in, and there is no peer_cred;
//   • every bind and connect goes through the file system, which takes
//     milliseconds.

#include <winsock2.h>
#include "@VMODROOT/core/libc_shim.h"

fn C._wremove(path &u16) i32

// max_unix_path is the longest socket path, in bytes: the smallest of the
// platforms' (see socket_unix_nix.c.v), so a path that fits here fits there.
pub const max_unix_path = 103

// UnixAddr is the sockaddr_un of <afunix.h>, which tcc's headers do not have.
struct UnixAddr {
mut:
	family u16
	path   [108]u8 // UTF-8, NUL-terminated
}

// unix_addr makes the address of `path`, or errors when it cannot fit.
fn unix_addr(path string) !UnixAddr {
	if path.len == 0 {
		return error('unix socket path is empty')
	}
	if path.len > max_unix_path {
		return error('unix socket path exceeds ${max_unix_path} bytes: ${path}')
	}
	mut a := UnixAddr{
		family: u16(C.AF_UNIX)
	}
	unsafe { vmemcpy(&a.path[0], path.str, path.len) }
	return a
}

// wsa_unix_error closes fd, if there is one, and returns an error that names
// the step and carries the WSA error as its code.
fn wsa_unix_error(fd int, step string, path string) IError {
	code := C.WSAGetLastError()
	if fd >= 0 {
		close_socket(fd)
	}
	return error_with_code('${step} unix:${path}: WSA error ${code}', code)
}

// unlink_socket_path removes a socket file, ignoring errors (the path may
// never have existed). Called before bind (a socket file left by a previous
// run would make it fail with WSAEADDRINUSE) and as the server stops.
pub fn unlink_socket_path(path string) {
	C._wremove(path.to_wide())
}

// create_unix_server_socket binds and listens on an AF_UNIX stream socket at
// `path`, and returns the listener. A socket file left at the path is removed
// first. The listener is blocking, as the TCP one: the accept loop blocks on
// it (create_server_socket_on_windows).
pub fn create_unix_server_socket(path string) !int {
	addr := unix_addr(path)!
	init_winsock()!
	server_fd := C.socket(C.AF_UNIX, C.SOCK_STREAM, 0)
	if server_fd < 0 {
		return wsa_unix_error(-1, 'socket', path)
	}
	no_inherit(server_fd)
	unlink_socket_path(path)
	println('[socket] Binding to unix:${path}')
	if C.bind(server_fd, voidptr(&addr), sizeof(UnixAddr)) == socket_error {
		return wsa_unix_error(server_fd, 'bind', path)
	}
	if C.listen(server_fd, listen_backlog) == socket_error {
		return wsa_unix_error(server_fd, 'listen', path)
	}
	return server_fd
}

// connect_to_unix_server opens a BLOCKING client connection to an AF_UNIX
// listener, for tests. The client dial for handlers is transport.dial_unix.
pub fn connect_to_unix_server(path string) !int {
	addr := unix_addr(path)!
	init_winsock()!
	client_fd := C.socket(C.AF_UNIX, C.SOCK_STREAM, 0)
	if client_fd < 0 {
		return wsa_unix_error(-1, 'socket', path)
	}
	if C.connect(client_fd, voidptr(&addr), sizeof(UnixAddr)) == socket_error {
		return wsa_unix_error(client_fd, 'connect', path)
	}
	return client_fd
}
