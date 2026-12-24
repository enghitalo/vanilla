module main

// What a pool thread wakes the worker with (offload.v), on Linux and macOS: a
// pipe(2), whose read end the parked request watches.

#include <unistd.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.pipe(fds &i32) int
fn C.vanilla_write(fd int, buf voidptr, n u64) int
fn C.vanilla_read(fd int, buf voidptr, n u64) int
fn C.close(fd int) int

// new_wake returns the end to watch and the end to write to; none when the
// process has no fd left.
fn new_wake() ?(int, int) {
	mut fds := [2]i32{} // C ints: V int is 64-bit
	if C.pipe(&fds[0]) != 0 {
		return none
	}
	return int(fds[0]), int(fds[1])
}

// write_wake writes one byte. It fails, harmlessly, once the other end is closed.
fn write_wake(fd int, b u8) {
	C.vanilla_write(fd, &b, 1)
}

// read_wake returns the byte the other end wrote; none when it closed without
// writing one.
fn read_wake(fd int) ?u8 {
	mut b := u8(0)
	if C.vanilla_read(fd, &b, 1) != 1 {
		return none
	}
	return b
}

fn close_wake(fd int) {
	C.close(fd)
}
