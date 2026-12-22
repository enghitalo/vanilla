// vtest build: !windows
// testkit.timer_fd keeps one contract on every OS: 8 bytes to read per
// expiration, nothing before it (EAGAIN when non-blocking), a repeat every
// interval, and no expiration at all for a timer that was never armed.
import time
import testkit

#include <unistd.h>
#include <errno.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.close(fd int) int

fn tick(fd int) int {
	mut v := u64(0)
	return C.vanilla_read(fd, &v, 8)
}

fn test_one_shot_expires_once() {
	fd := testkit.timer_fd(150, 0, true)
	assert fd >= 0
	defer {
		C.close(fd)
	}
	assert tick(fd) < 0 && C.errno == C.EAGAIN, 'readable before it expired'
	sw := time.new_stopwatch()
	assert testkit.fd_read_until(fd, 'never', 400).len == 8, 'one expiration is 8 bytes'
	assert sw.elapsed().milliseconds() >= 300, 'a second expiration, or EOF, on a one-shot timer'
	assert tick(fd) < 0 && C.errno == C.EAGAIN
}

fn test_blocking_read_waits_for_the_expiration() {
	fd := testkit.timer_fd(150, 0, false)
	assert fd >= 0
	defer {
		C.close(fd)
	}
	sw := time.new_stopwatch()
	assert tick(fd) == 8
	assert sw.elapsed().milliseconds() >= 100
}

fn test_periodic_repeats() {
	fd := testkit.timer_fd(40, 40, true)
	assert fd >= 0
	defer {
		C.close(fd)
	}
	mut ticks := 0
	sw := time.new_stopwatch()
	for ticks < 3 && sw.elapsed().milliseconds() < 3000 {
		if tick(fd) == 8 {
			ticks++
		} else {
			time.sleep(5 * time.millisecond)
		}
	}
	assert ticks == 3, 'a periodic timer expires again and again'
}

fn test_unarmed_never_expires() {
	fd := testkit.timer_fd(0, 0, true)
	assert fd >= 0
	defer {
		C.close(fd)
	}
	time.sleep(100 * time.millisecond)
	assert tick(fd) < 0 && C.errno == C.EAGAIN, 'a timer that was never armed must not read anything, EOF included'
}
