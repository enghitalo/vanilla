module main

// The macOS half of GET /slow: a one-shot 30 ms timer armed through
// event_loop.watch_fd, as slow_linux.c.v does with a timerfd. macOS has no
// timerfd: the fd is a kqueue of its own holding one EVFILT_TIMER, which
// reads as ready, in the worker's kqueue, once the timer has fired.
import core

#include <sys/types.h>
#include <sys/event.h>
#include <sys/time.h>
#include <unistd.h>

fn C.kqueue() int
fn C.kevent(kq int, changelist voidptr, nchanges int, eventlist voidptr, nevents int, timeout voidptr) int

// struct kevent, laid out by hand as slow_linux.c.v does its itimerspec:
// ident, filter + flags + fflags, data, udata.
struct SlowTimer {
	ident  u64
	filter i16
	flags  u16
	fflags u32
	data   i64
	udata  voidptr
}

fn slow_route_darwin(mut res []u8, mut event_loop core.EventLoop) core.Step {
	tkq := C.kqueue()
	if tkq < 0 {
		core.append_str(mut res, slow_unavailable_response)
		return .done
	}
	// One-shot, 30 ms (the unit is ms). NOTE_CRITICAL: without it the kernel
	// may fire the timer tens of ms late, to save power.
	timer := SlowTimer{
		ident:  1
		filter: i16(C.EVFILT_TIMER)
		flags:  u16(C.EV_ADD | C.EV_ONESHOT)
		fflags: u32(C.NOTE_CRITICAL)
		data:   30
	}
	if C.kevent(tkq, voidptr(&timer), 1, unsafe { nil }, 0, unsafe { nil }) < 0 {
		C.close(tkq)
		core.append_str(mut res, slow_unavailable_response)
		return .done
	}
	event_loop.watch_fd(tkq, .readable, slow_done, unsafe { nil })
	return .suspend
}

// slow_done runs when the timer has fired: close its kqueue (the request owns
// it; the timer goes with it), append the response, and finish.
fn slow_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	C.close(ready_fd)
	core.append_str(mut out, slow_response)
	return .done
}
