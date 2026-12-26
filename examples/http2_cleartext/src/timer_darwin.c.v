module main

// The macOS timer fd (see timer_linux.c.v). macOS has no timerfd: the fd is a
// kqueue of its own holding one EVFILT_TIMER, which reads as ready, in the
// worker's kqueue, once the timer has fired.
import transport

#include <sys/types.h>
#include <sys/event.h>
#include <sys/time.h>
#include <unistd.h>

fn C.kqueue() int
fn C.kevent(kq int, changelist voidptr, nchanges int, eventlist voidptr, nevents int, timeout voidptr) int

// struct kevent, laid out by hand as timer_linux.c.v does its itimerspec:
// ident, filter + flags + fflags, data, udata.
struct TimerEvent {
	ident  u64
	filter i16
	flags  u16
	fflags u32
	data   i64
	udata  voidptr
}

// open_timer returns a fd that is readable in `ms`, once or every `ms`, or -1.
fn open_timer(ms int, every bool) int {
	tkq := C.kqueue()
	if tkq < 0 {
		return -1
	}
	// The unit is ms. NOTE_CRITICAL: without it the kernel may fire the timer
	// tens of ms late, to save power.
	timer := TimerEvent{
		ident:  1
		filter: i16(C.EVFILT_TIMER)
		flags:  if every { u16(C.EV_ADD) } else { u16(C.EV_ADD | C.EV_ONESHOT) }
		fflags: u32(C.NOTE_CRITICAL)
		data:   ms
	}
	if C.kevent(tkq, voidptr(&timer), 1, unsafe { nil }, 0, unsafe { nil }) < 0 {
		transport.close_fd(tkq)
		return -1
	}
	return tkq
}

// timer_fired takes note that the timer fired: its fd is readable again the
// next time it does.
fn timer_fired(fd int) {
	mut event := TimerEvent{}
	now := [2]i64{} // struct timespec: do not wait
	C.kevent(fd, unsafe { nil }, 0, voidptr(&event), 1, voidptr(&now[0]))
}
