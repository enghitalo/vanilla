module testkit

// A timer that is a file descriptor, for the end-to-end tests that park a
// request on one (event_loop.watch_fd): Linux has timerfd, macOS and
// Windows have nothing of the kind. timer_fd gives all three the same shape,
// so a check written against the epoll worker runs unchanged against the
// kqueue and IOCP ones. Same charter as
// fd.c.v: raw libc, no vanilla imports.

import time

$if linux {
	#include <sys/timerfd.h>
}

#include <unistd.h>
#include <fcntl.h>
#include <sys/socket.h>

fn C.timerfd_create(clockid int, flags int) int
fn C.timerfd_settime(fd int, flags int, new_value voidptr, old_value voidptr) int
fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.close(fd int) int

// timer_fd returns an fd that becomes readable `ms` after the call, then
// every `interval_ms` (0: once), or a negative number when it cannot be made.
// Each expiration is 8 bytes to read: read(fd, buf, 8) returns 8 once the
// timer has expired, and before that it blocks, or fails with EAGAIN when
// `nonblock` is set. `ms` 0 makes a timer that never expires. Close the fd to
// end the timer.
//
// Linux: a timerfd (CLOCK_MONOTONIC). Elsewhere: one end of a socketpair, fed
// by a thread that holds the other end until this one is closed; the bytes
// read are a count of 1 where a timerfd counts the expirations since the last
// read, and an unread periodic timer queues its expirations instead of adding
// them up.
pub fn timer_fd(ms int, interval_ms int, nonblock bool) int {
	$if linux {
		tfd := C.timerfd_create(1, if nonblock { C.TFD_NONBLOCK } else { 0 }) // 1 = CLOCK_MONOTONIC
		if tfd < 0 {
			return tfd
		}
		// itimerspec = {it_interval, it_value}, a {sec, nsec} pair each.
		mut spec := [4]i64{}
		spec[0] = i64(interval_ms / 1000)
		spec[1] = i64(interval_ms % 1000) * 1_000_000
		spec[2] = i64(ms / 1000)
		spec[3] = i64(ms % 1000) * 1_000_000
		C.timerfd_settime(tfd, 0, unsafe { voidptr(&spec[0]) }, unsafe { nil })
		return tfd
	} $else {
		mut sv := [2]i32{} // C ints
		if C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) != 0 {
			return -1
		}
		if nonblock {
			C.fcntl(int(sv[0]), C.F_SETFL, C.fcntl(int(sv[0]), C.F_GETFL, 0) | C.O_NONBLOCK)
		}
		$if macos {
			// The feeder's write to a timer closed meanwhile fails with EPIPE
			// instead of raising SIGPIPE, whatever the process does with it.
			one := i32(1)
			C.setsockopt(int(sv[1]), C.SOL_SOCKET, C.SO_NOSIGPIPE, &one, u32(sizeof(i32)))
		}
		spawn feed_timer(int(sv[1]), ms, interval_ms)
		return int(sv[0])
	}
}

// feed_timer is the thread behind a timer_fd that is not a timerfd: it writes
// 8 bytes into `feed` at each expiration, and closes it once the timer's own
// end is closed. It sleeps in poll(2) on `feed`, which reports the peer's
// close at once: a timer closed before it expires costs no late wake-up.
fn feed_timer(feed int, ms int, interval_ms int) {
	count := u64(1)
	mut wait := ms
	for wait > 0 {
		if timer_closed(feed, wait) || C.vanilla_write(feed, &count, 8) != 8 {
			C.close(feed)
			return
		}
		wait = interval_ms
	}
	// Never armed, or a one-shot timer that has expired: the end stays open
	// (closed, the timer would read EOF, where a timerfd reports nothing).
	timer_closed(feed, -1)
	C.close(feed)
}

// timer_closed waits up to `ms` (negative: without limit) for the timer whose
// feeder holds `feed` to be closed, and reports whether it was. Nothing is
// ever written to a timer, so its end is readable only at the peer's EOF. A
// wait that a signal interrupts (the GC's stop-the-world) goes on for what is
// left of `ms`, not for all of it again.
fn timer_closed(feed int, ms int) bool {
	deadline := if ms < 0 { u64(0) } else { time.sys_mono_now() + u64(ms) * 1_000_000 }
	mut pfd := C.testkit_pollfd{
		fd:     feed
		events: fd_pollin
	}
	mut left := ms
	for {
		n := C.vanilla_poll(voidptr(&pfd), 1, left)
		if n >= 0 || C.errno != C.EINTR {
			return n != 0
		}
		if ms >= 0 {
			now := time.sys_mono_now()
			if now >= deadline {
				return false
			}
			left = int((deadline - now + 999_999) / 1_000_000)
		}
	}
	return true
}
