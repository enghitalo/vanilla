module poll

#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.pipe(fds &i32) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.perror(s &char)
fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int

// wake_pipe makes a pipe that wakes every thread that polls its read end
// (pollin), the first fd of the two: wake writes one byte to the second, and as
// nobody reads it, they all go on seeing it. Closed on exec. exit(1) when the
// process is out of fds.
pub fn wake_pipe() (int, int) {
	mut fds := [2]i32{}
	if C.pipe(&fds[0]) != 0 {
		C.perror(c'pipe')
		exit(1)
	}
	for fd in fds {
		C.fcntl(fd, C.F_SETFD, C.FD_CLOEXEC)
	}
	return int(fds[0]), int(fds[1])
}

// wake wakes the threads that poll the pipe. Not by closing the write end: a
// forked child has a copy of it. Call it once.
pub fn wake(write_end int) {
	for C.vanilla_write(write_end, c'x', 1) < 0 {
		if C.errno != C.EINTR {
			break
		}
	}
}

// take_wake waits for that wake: after it, nothing uses the pipe any more, and
// the caller, once the pollers are gone, closes both ends.
pub fn take_wake(read_end int) {
	b := u8(0)
	for C.vanilla_read(read_end, &b, 1) < 0 {
		if C.errno != C.EINTR {
			break
		}
	}
}
