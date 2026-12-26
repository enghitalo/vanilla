module epoll

import os

#include <errno.h>

#include <sys/epoll.h>
#include "@VMODROOT/epoll/epoll_shim.h"

fn C.epoll_create1(__flags int) int
fn C.epoll_ctl(__epfd int, __op int, __fd int, __event &C.epoll_event) int
fn C.epoll_wait(__epfd int, __events &C.epoll_event, __maxevents int, __timeout int) int
fn C.perror(s &char)
fn C.close(fd int) int

// fd get/set go through C shims (epoll_shim.h) so V never models the
// `union epoll_data` inside `struct epoll_event` — modeling it makes the Boehm
// GC emit a keepalive that mislabels the union as a `struct` and breaks `-prod`.
fn C.v_epoll_event_get_fd(ev &C.epoll_event) int
fn C.v_epoll_event_set_fd(ev &C.epoll_event, fd int)

// We only ever read `.events` from V; the data union is touched only via the
// shims above, so it's intentionally absent from this declaration. Size/layout
// still come from <sys/epoll.h> (this is a `C.` type).
pub struct C.epoll_event {
	events u32
}

// accept_tag marks an fd registration made by the accept thread
// (add_fd_to_epoll_tagged): bit 30 of the fd stored in the event's data. It
// assumes descriptors stay below 2^30 — true unless fs.nr_open and the
// process fd limit are raised past it (the default nr_open is 2^20); the
// accept thread refuses a connection that would not fit. It lives in the
// `int` member itself, so it is endian-neutral. A later MOD stores the plain
// fd, dropping the tag.
pub const accept_tag = 1 << 30

// event_fd extracts the fd stored in an epoll_event's data union (without
// the accept tag).
@[inline]
pub fn event_fd(ev C.epoll_event) int {
	return C.v_epoll_event_get_fd(&ev) & (accept_tag - 1)
}

// event_tagged reports whether the event comes from a registration made by
// add_fd_to_epoll_tagged (and not modified since).
@[inline]
pub fn event_tagged(ev C.epoll_event) bool {
	return C.v_epoll_event_get_fd(&ev) & accept_tag != 0
}

// tagged_fds lists the fds in the epoll set whose registration is still the
// accept thread's (add_fd_to_epoll_tagged). The kernel has no call for it: it
// is read from /proc, so it is empty where /proc is not mounted. Cold: for the
// end of a server.
@[manualfree]
pub fn tagged_fds(epoll_fd int) []int {
	path := '/proc/self/fdinfo/${epoll_fd}'
	info := os.read_file(path) or { '' }
	mut fds := []int{}
	// One line per fd: `tfd:        9 events: 80002019 data:         40000009 ...`
	// data is the event's 64 bits in hex; its first int is the fd it stores.
	for i := 0; i + 5 < info.len; i++ {
		if unsafe { vmemcmp(info.str + i, c'data:', 5) } != 0 {
			continue
		}
		i += 5
		for i < info.len && info[i] == ` ` {
			i++
		}
		mut data := u64(0)
		for i < info.len && info[i].is_hex_digit() {
			c := info[i]
			data = data << 4 | u64(if c <= `9` { c - `0` } else { c - `a` + 10 })
			i++
		}
		stored := int(unsafe { *(&i32(&data)) })
		if stored & accept_tag != 0 {
			fds << stored & (accept_tag - 1)
		}
	}
	unsafe {
		info.free()
		path.free()
	}
	return fds
}

// Callbacks for epoll-driven IO events.
pub struct EpollEventCallbacks {
pub:
	on_read  fn (fd int) @[required]
	on_write fn (fd int) @[required]
}

// Create a new epoll instance, closed on exec. Returns fd or <0 on error.
pub fn create_epoll_fd() int {
	epoll_fd := C.epoll_create1(C.EPOLL_CLOEXEC)
	if epoll_fd < 0 {
		C.perror(c'epoll_create1')
	}
	return epoll_fd
}

// Add a file descriptor to an epoll instance with given event mask.
pub fn add_fd_to_epoll(epoll_fd int, fd int, events u32) int {
	mut ev := C.epoll_event{
		events: events
	}
	C.v_epoll_event_set_fd(&ev, fd)
	if C.epoll_ctl(epoll_fd, C.EPOLL_CTL_ADD, fd, &ev) == -1 {
		eprintln(@LOCATION)
		C.perror(c'epoll_ctl')
		return -1
	}
	return 0
}

// add_fd_to_epoll_tagged is add_fd_to_epoll with the accept tag in the
// event data, so the worker can tell an accepted connection's events from
// those of any other fd registered in its epoll (event_tagged).
pub fn add_fd_to_epoll_tagged(epoll_fd int, fd int, events u32) int {
	mut ev := C.epoll_event{
		events: events
	}
	C.v_epoll_event_set_fd(&ev, fd | accept_tag)
	if C.epoll_ctl(epoll_fd, C.EPOLL_CTL_ADD, fd, &ev) == -1 {
		eprintln(@LOCATION)
		C.perror(c'epoll_ctl')
		return -1
	}
	return 0
}

// fd_in_epoll reports whether fd is in the epoll set, without touching what it
// is there for.
pub fn fd_in_epoll(epoll_fd int, fd int) bool {
	mut ev := C.epoll_event{}
	if C.epoll_ctl(epoll_fd, C.EPOLL_CTL_ADD, fd, &ev) == 0 {
		C.epoll_ctl(epoll_fd, C.EPOLL_CTL_DEL, fd, &ev)
		return false
	}
	return C.errno == C.EEXIST
}

// Change the watched events for an fd already in the epoll set (EPOLL_CTL_MOD).
// Used to add/drop EPOLLOUT when a response is parked for backpressure.
pub fn mod_fd_in_epoll(epoll_fd int, fd int, events u32) int {
	mut ev := C.epoll_event{
		events: events
	}
	C.v_epoll_event_set_fd(&ev, fd)
	return C.epoll_ctl(epoll_fd, C.EPOLL_CTL_MOD, fd, &ev)
}

// Remove a file descriptor from an epoll instance AND close it.
pub fn remove_fd_from_epoll(epoll_fd int, fd int) {
	C.epoll_ctl(epoll_fd, C.EPOLL_CTL_DEL, fd, C.NULL)
	C.close(fd)
}

// Detach a file descriptor from an epoll instance WITHOUT closing it — for fds
// the caller still owns (e.g. an application-owned background fd the watch is
// stepping away from). A DEL on an fd not in the set just returns ENOENT.
pub fn detach_fd_from_epoll(epoll_fd int, fd int) {
	C.epoll_ctl(epoll_fd, C.EPOLL_CTL_DEL, fd, C.NULL)
}
