module testkit

// Portable stand-ins for what the watch runtime's interleaving tests
// (tests/stale_watch_slot_test.v, tests/late_detach_test.v) took from Linux
// alone, so that the same checks run on the kqueue worker:
//   • a "signal fd": ONE fd number that a server can watch and a test can
//     make readable. An eventfd on Linux. Elsewhere one end of a socketpair,
//     whose other end is kept here: the caller still holds one number, which
//     is what those tests are about (they close it and see who gets it next);
//   • whether a worker's event loop has a fd registered.
// Same charter as fd_nix.c.v: no vanilla imports, raw libc through the shim.
import os
import sync.stdatomic

#include "@VMODROOT/testkit/testkit_shim.h"
#include "@VMODROOT/core/libc_shim.h"

fn C.testkit_eventfd(ready int) int
fn C.testkit_kq_reads(kq int, fd int) int
fn C.testkit_kq_conns(kq int, limit int) int
fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.close(fd int) int

// The other end of each socketpair signal fd, by its number; -1: none. The
// worker thread makes them, the test thread fires them: atomics.
struct SignalPeers {
mut:
	peer [1024]i64
}

const signal_peers = new_signal_peers()

fn new_signal_peers() &SignalPeers {
	mut p := &SignalPeers{}
	for i in 0 .. p.peer.len {
		p.peer[i] = -1
	}
	return p
}

// signal_fd makes a non-blocking signal fd, readable at once when `ready`.
// -1 on failure.
pub fn signal_fd(ready bool) int {
	$if linux {
		return C.testkit_eventfd(if ready { 1 } else { 0 })
	} $else {
		mut sv := [2]i32{}
		if C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) != 0 {
			return -1
		}
		return signal_fd_of(int(sv[0]), int(sv[1]), ready)
	}
}

// signal_fd_of keeps `peer` as the other end of signal fd `fd`.
fn signal_fd_of(fd int, peer int, ready bool) int {
	mut p := unsafe { signal_peers }
	if fd >= p.peer.len {
		C.close(fd)
		C.close(peer)
		return -1
	}
	for end in [fd, peer] {
		C.fcntl(end, C.F_SETFL, C.fcntl(end, C.F_GETFL, 0) | C.O_NONBLOCK)
		C.fcntl(end, C.F_SETFD, C.FD_CLOEXEC)
	}
	old := stdatomic.load_i64(&p.peer[fd])
	if old >= 0 {
		C.close(int(old)) // of an earlier signal fd with this number, closed since
	}
	stdatomic.store_i64(&p.peer[fd], i64(peer))
	if ready {
		signal_fd_fire(fd)
	}
	return fd
}

// signal_fd_numbered makes a signal fd numbered n, which must be free: the
// kernel gives the lowest free number, so the lower ones it gets on the way
// are held, then closed. -1 when n is not reached.
pub fn signal_fd_numbered(n int) int {
	mut extra := []int{}
	mut got := -1
	for _ in 0 .. 64 {
		$if linux {
			fd := C.testkit_eventfd(0)
			if fd == n {
				got = fd
				break
			}
			if fd < 0 || fd > n {
				if fd >= 0 {
					C.close(fd)
				}
				break
			}
			extra << fd
		} $else {
			mut sv := [2]i32{}
			if C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) != 0 {
				break
			}
			a := int(sv[0])
			b := int(sv[1])
			if a == n || b == n {
				// Either end will do: the other one is its peer.
				got = signal_fd_of(n, if a == n { b } else { a }, false)
				break
			}
			if a > n {
				C.close(a)
				C.close(b)
				break
			}
			extra << a
			extra << b
		}
	}
	for fd in extra {
		C.close(fd)
	}
	return got
}

// signal_fd_fire makes signal fd `fd` readable, until signal_fd_drain.
pub fn signal_fd_fire(fd int) {
	one := u64(1)
	$if linux {
		C.vanilla_write(fd, &one, 8)
	} $else {
		p := unsafe { signal_peers }
		if fd >= 0 && fd < p.peer.len {
			C.vanilla_write(int(stdatomic.load_i64(&p.peer[fd])), &one, 8)
		}
	}
}

// signal_fd_drain reads what one signal_fd_fire wrote: 8 when the fd was
// readable, less (an error) when it was not.
pub fn signal_fd_drain(fd int) int {
	mut tmp := [8]u8{}
	return C.vanilla_read(fd, &tmp[0], 8)
}

// loop_has_fd reports whether fd is registered in a worker's event loop
// (core.EventLoop.loop_fd): an epoll instance on Linux, read from
// /proc/self/fdinfo ("tfd: %8d events: ..." per registration); a kqueue on
// macOS, asked for fd's read filter (testkit_kq_reads), so only for a fd
// that is a connection's when it is registered at all.
pub fn loop_has_fd(loop_fd int, fd int) bool {
	$if linux {
		s := os.read_file('/proc/self/fdinfo/${loop_fd}') or { return false }
		for line in s.split_into_lines() {
			if line.starts_with('tfd:') {
				f := line.fields()
				if f.len > 1 && f[1].int() == fd {
					return true
				}
			}
		}
		return false
	} $else {
		return C.testkit_kq_reads(loop_fd, fd) == 1
	}
}

// loop_fd_count is how many fds a worker's event loop has registered: all of
// an epoll instance's, from /proc/self/fdinfo. A kqueue's registrations
// cannot be listed, so there it is how many TCP connections the kqueue reads
// among the first 1024 fds (testkit_kq_conns): enough to see one more arrive,
// as long as no watched fd is a TCP socket.
pub fn loop_fd_count(loop_fd int) int {
	$if linux {
		s := os.read_file('/proc/self/fdinfo/${loop_fd}') or { return 0 }
		mut c := 0
		for line in s.split_into_lines() {
			if line.starts_with('tfd:') {
				c++
			}
		}
		return c
	} $else {
		return C.testkit_kq_conns(loop_fd, 1024)
	}
}
