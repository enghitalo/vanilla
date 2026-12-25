module main

// What a pool thread wakes the worker with (offload.v), on Windows: a request
// parks on a socket there, never on a pipe, so the two ends are a pair of
// connected sockets (wake_windows.h).
import transport

#include "@VMODROOT/examples/auth/src/wake_windows.h"
#include "@VMODROOT/core/libc_shim.h"

fn C.auth_socket_pair(fds &i32) int
fn C.vanilla_send(fd int, buf voidptr, n u64, flags int) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int

// new_wake returns the end to watch and the end to write to; none when they
// cannot be made.
fn new_wake() ?(int, int) {
	mut fds := [2]i32{} // C ints: V int is 64-bit
	if C.auth_socket_pair(&fds[0]) != 0 {
		return none
	}
	return int(fds[0]), int(fds[1])
}

// write_wake writes one byte. It fails, harmlessly, once the other end is closed.
fn write_wake(fd int, b u8) {
	C.vanilla_send(fd, &b, 1, 0)
}

// read_wake returns the byte the other end wrote; none when it closed without
// writing one.
fn read_wake(fd int) ?u8 {
	mut b := u8(0)
	if C.vanilla_recv(fd, &b, 1, 0) != 1 {
		return none
	}
	return b
}

fn close_wake(fd int) {
	transport.close_fd(fd)
}
