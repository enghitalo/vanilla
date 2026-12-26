module main

// A timer as a fd, for GET /slow and GET /events: a timerfd here, a kqueue
// holding one timer on macOS (timer_darwin.c.v), nothing elsewhere
// (timer_default.c.v), where the routes that need one answer 501.
#include <sys/timerfd.h>
#include <time.h>
#include <unistd.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.timerfd_create(clockid int, flags int) int
fn C.timerfd_settime(fd int, flags int, new_value voidptr, old_value voidptr) int
fn C.vanilla_read(fd int, buf voidptr, count u64) int

// open_timer returns a fd that is readable in `ms`, once or every `ms`, or -1.
fn open_timer(ms int, every bool) int {
	tfd := C.timerfd_create(C.CLOCK_MONOTONIC, C.TFD_CLOEXEC | C.TFD_NONBLOCK)
	if tfd < 0 {
		return -1
	}
	// struct itimerspec = { it_interval{sec,nsec}, it_value{sec,nsec} } = 4×i64.
	mut spec := [4]i64{}
	spec[2] = i64(ms / 1000)
	spec[3] = i64(ms % 1000) * 1_000_000
	if every {
		spec[0] = spec[2]
		spec[1] = spec[3]
	}
	C.timerfd_settime(tfd, 0, voidptr(&spec[0]), unsafe { nil })
	return tfd
}

// timer_fired takes note that the timer fired: its fd is readable again the
// next time it does.
fn timer_fired(fd int) {
	mut tmp := [8]u8{}
	C.vanilla_read(fd, &tmp[0], 8)
}
