// Darwin (macOS) kqueue wrappers: the calls the kqueue backend makes
// (server/server_darwin.c.v, server/async_darwin.c.v).

module kqueue

#include <sys/types.h>
#include <sys/event.h>
#include <sys/time.h>
#include <unistd.h>
#include <errno.h>

fn C.kqueue() int
fn C.kevent(kq int, changelist &C.kevent, nchanges int, eventlist &C.kevent, nevents int, timeout &C.timespec) int
fn C.close(fd int) int
fn C.perror(s &char)

// The values below are darwin's <sys/event.h> (stable kernel ABI). NOTE: the
// previous hand-written ev_eof was 0x0010, which is EV_ONESHOT — the real
// EV_EOF is 0x8000, so EOF events were never matched and dead connections
// were only reaped via the recv()==0 path.

// evfilt_read is EVFILT_READ: the fd has bytes to read, or its peer closed.
pub const evfilt_read = i16(-1)
// evfilt_write is EVFILT_WRITE: the fd has room to write.
pub const evfilt_write = i16(-2)
// ev_add is EV_ADD: add the filter, or replace its flags and udata.
pub const ev_add = u16(0x0001)
// ev_delete is EV_DELETE: remove the filter.
pub const ev_delete = u16(0x0002)
// ev_enable is EV_ENABLE: a disabled filter reports again.
pub const ev_enable = u16(0x0004)
// ev_disable is EV_DISABLE: the filter stays registered and reports nothing.
pub const ev_disable = u16(0x0008)
// ev_oneshot is EV_ONESHOT: the filter is deleted once it has reported.
pub const ev_oneshot = u16(0x0010)
// ev_receipt is EV_RECEIPT: each change's outcome comes back in the event list.
pub const ev_receipt = u16(0x0040)
// ev_dispatch is EV_DISPATCH: the filter is disabled once it has reported, and
// stays registered.
pub const ev_dispatch = u16(0x0080)
// ev_eof is EV_EOF, in an event's flags: the peer closed, or shut down its
// write side.
pub const ev_eof = u16(0x8000)
// ev_error is EV_ERROR, in an event's flags: the change failed (errno in data).
pub const ev_error = u16(0x4000)

// C.kevent is struct kevent: a change to make, or an event reported.
pub struct C.kevent {
pub mut:
	ident  u64     // the fd
	filter i16     // evfilt_read or evfilt_write
	flags  u16     // ev_* bits
	fflags u32     // filter-specific flags
	data   i64     // filter-specific: the bytes ready, or an ev_error's errno
	udata  voidptr // the caller's value, handed back with each event
}

// create_kqueue_fd creates a kqueue. Returns its fd, or <0 after perror.
pub fn create_kqueue_fd() int {
	kq := C.kqueue()
	if kq < 0 {
		C.perror(c'kqueue')
	}
	return kq
}

// add_fd_to_kqueue adds fd's `filter` (evfilt_read or evfilt_write) to kq,
// level-triggered. Returns 0, or -1 after perror.
pub fn add_fd_to_kqueue(kq int, fd int, filter i16) int {
	mut kev := C.kevent{
		ident:  u64(fd)
		filter: filter
		flags:  ev_add
		fflags: 0
		data:   0
		udata:  unsafe { nil }
	}
	if C.kevent(kq, &kev, 1, C.NULL, 0, C.NULL) == -1 {
		C.perror(c'kevent add')
		return -1
	}
	return 0
}

// add_conn_to_kqueue registers an accepted connection with a worker's kqueue,
// from the accept thread: its EVFILT_READ (level-triggered) and, with `birth`,
// a one-shot EVFILT_WRITE in the same call, which a new socket raises at
// once, so the worker learns of a connection that never sends a byte.
//
// Returns 0 when the worker has the connection, and -1 when nothing is
// registered: only then may the caller close fd, because a registered
// connection may already be served, and closed, by its worker. With `birth`
// each change asks for its receipt (EV_RECEIPT), so a failure says which
// filter it was: the connection is served without its birth event when only
// the EVFILT_WRITE failed, and left to its worker's deadlines when only the
// EVFILT_READ did.
pub fn add_conn_to_kqueue(kq int, fd int, birth bool) int {
	if !birth {
		return change_fd_in_kqueue(kq, fd, evfilt_read, ev_add, unsafe { nil })
	}
	mut changes := [2]C.kevent{}
	changes[0] = C.kevent{
		ident:  u64(fd)
		filter: evfilt_read
		flags:  ev_add | ev_receipt
	}
	changes[1] = C.kevent{
		ident:  u64(fd)
		filter: evfilt_write
		flags:  ev_add | ev_oneshot | ev_receipt
	}
	// A receipt is the change back with EV_ERROR set and its errno (0: done)
	// in data; receipts fill the event list, so none of the worker's pending
	// events is taken from it.
	mut receipts := [2]C.kevent{}
	if C.kevent(kq, &changes[0], 2, &receipts[0], 2, C.NULL) != 2 {
		return -1
	}
	return if receipts[0].data == 0 || receipts[1].data == 0 { 0 } else { -1 }
}

// change_fd_in_kqueue applies one change to fd's `filter` in kq: `flags` is
// ev_add (with ev_oneshot for a single report), ev_delete, ev_enable or
// ev_disable; 0 changes nothing, and fails if the filter is not there. The
// events of a filter it adds carry `udata`; adding one that is already there
// replaces its flags and its udata, as any other change does its udata. Returns
// 0, or -1 with errno set; nothing is printed, the caller knows which failures
// matter.
pub fn change_fd_in_kqueue(kq int, fd int, filter i16, flags u16, udata voidptr) int {
	mut kev := C.kevent{
		ident:  u64(fd)
		filter: filter
		flags:  flags
		udata:  udata
	}
	return C.kevent(kq, &kev, 1, C.NULL, 0, C.NULL)
}

// move_fd_in_kqueue disables fd's filter `from`, and applies `flags` to its
// filter `to`, in one call. Returns 0, or -1 with errno set: ENOENT when `from`
// is not in kq, and then `to` is as it was; after any other error `from` is
// disabled.
pub fn move_fd_in_kqueue(kq int, fd int, from i16, to i16, flags u16, udata voidptr) int {
	mut changes := [2]C.kevent{}
	changes[0] = C.kevent{
		ident:  u64(fd)
		filter: from
		flags:  ev_disable
		udata:  udata
	}
	changes[1] = C.kevent{
		ident:  u64(fd)
		filter: to
		flags:  flags
		udata:  udata
	}
	return C.kevent(kq, &changes[0], 2, C.NULL, 0, C.NULL)
}

// remove_fd_from_kqueue closes fd, which takes its filters out of every
// kqueue: close(2) deletes them, so no EV_DELETE comes first. `kq` is unused.
pub fn remove_fd_from_kqueue(kq int, fd int) {
	C.close(fd)
}

// wait_kqueue waits for events on kq and copies up to nevents of them to
// `events`. `timeout` is in ms; negative waits without one. Returns how many
// events were copied (0: the timeout passed), or -1 with errno set.
pub fn wait_kqueue(kq int, events &C.kevent, nevents int, timeout int) int {
	mut ts := C.timespec{}
	mut tsp := &ts
	if timeout < 0 {
		tsp = C.NULL
	} else {
		tsp.tv_sec = i64(timeout / 1000)
		tsp.tv_nsec = i64((timeout % 1000) * 1000000)
	}
	return C.kevent(kq, C.NULL, 0, events, nevents, tsp)
}

// Timers and user events: filters whose ident is the caller's own number, not
// an fd. They are in a kqueue until deleted (or, one-shot, until reported):
// no close(2) takes them out.

// evfilt_timer is EVFILT_TIMER: a timer; data is its period.
pub const evfilt_timer = i16(-7)
// evfilt_user is EVFILT_USER: an event that reports when a thread triggers
// it (note_trigger).
pub const evfilt_user = i16(-10)
// ev_clear is EV_CLEAR: the event's state is reset once it has been reported.
pub const ev_clear = u16(0x0020)
// note_trigger is NOTE_TRIGGER, in the fflags of an evfilt_user change: the
// event reports.
pub const note_trigger = u32(0x01000000)
// note_critical is NOTE_CRITICAL, in the fflags of an evfilt_timer change:
// the timer is not held back to be coalesced with others.
pub const note_critical = u32(0x00000020)

// add_user_event adds the user event `ident` to kq: it reports, once per
// burst of triggers (ev_clear), after trigger_user_event. Returns 0, or -1
// with errno set.
pub fn add_user_event(kq int, ident u64, udata voidptr) int {
	mut kev := C.kevent{
		ident:  ident
		filter: evfilt_user
		flags:  ev_add | ev_clear
		udata:  udata
	}
	return C.kevent(kq, &kev, 1, C.NULL, 0, C.NULL)
}

// trigger_user_event makes kq's user event `ident` report, from any thread:
// whoever waits on kq wakes. The event then carries this call's `udata`, not
// the one it was added with, so pass the same. Returns 0, or -1 with errno
// set.
pub fn trigger_user_event(kq int, ident u64, udata voidptr) int {
	mut kev := C.kevent{
		ident:  ident
		filter: evfilt_user
		fflags: note_trigger
		udata:  udata
	}
	return C.kevent(kq, &kev, 1, C.NULL, 0, C.NULL)
}

// arm_timer arms the one-shot timer `ident` in kq: it reports once, `ms`
// milliseconds from now, with `udata`, and is gone. Arming one that is still
// pending replaces its deadline and its udata. Returns 0, or -1 with errno
// set.
pub fn arm_timer(kq int, ident u64, ms int, udata voidptr) int {
	mut kev := C.kevent{
		ident:  ident
		filter: evfilt_timer
		flags:  ev_add | ev_oneshot
		fflags: note_critical
		data:   i64(ms)
		udata:  udata
	}
	return C.kevent(kq, &kev, 1, C.NULL, 0, C.NULL)
}

// delete_timer removes the timer `ident` from kq. Returns 0, or -1 with
// errno set: ENOENT for one that already reported (a one-shot timer is gone
// then). An event of it that was already copied out by wait_kqueue is still
// delivered.
pub fn delete_timer(kq int, ident u64) int {
	mut kev := C.kevent{
		ident:  ident
		filter: evfilt_timer
		flags:  ev_delete
	}
	return C.kevent(kq, &kev, 1, C.NULL, 0, C.NULL)
}
