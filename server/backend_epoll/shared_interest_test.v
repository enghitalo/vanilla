// vtest build: linux
module backend_epoll

import core
import epoll
import os
import strconv

#include <sys/socket.h>

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int

// What a fd that several requests wait on is registered for in the epoll set,
// after each kind of registration: what the head of its queue waits for, and
// nothing else (vanilla#445). A registration out of step can go unseen from
// outside, as a worker that spins. tests/shared_fd_interest_test.v has the
// rule end to end.

fn si_cont(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	return .suspend
}

// si_mask is fd's event mask in the epoll set ep, as the kernel reports it,
// without the two that it always adds.
fn si_mask(ep int, fd int) u32 {
	info := os.read_file('/proc/self/fdinfo/${ep}') or { return 0 }
	for line in info.split_into_lines() {
		f := line.fields()
		if f.len >= 4 && f[0] == 'tfd:' && f[1] == fd.str() && f[2] == 'events:' {
			return u32(strconv.parse_uint(f[3], 16, 32) or { 0 }) & ~(u32(C.EPOLLERR) | u32(C.EPOLLHUP))
		}
	}
	return 0
}

struct SiRig {
mut:
	r  Reactor
	ep int
	fd int
}

fn (mut s SiRig) watch(client int, interest core.WatchInterest) {
	mut w := core.EventLoop{
		client_fd: client
		loop_fd:   s.ep
		reactor:   unsafe { voidptr(&s.r) }
		register:  register_watch
	}
	w.watch_fd_persistent(s.fd, interest, si_cont, unsafe { nil })
	assert w.last_watched == s.fd
}

// is checks the set's mask, and that the table agrees with it and with the head.
fn (s &SiRig) is(want int) {
	assert si_mask(s.ep, s.fd) == u32(want)
	assert s.r.watches[s.fd].events == u32(want)
	if s.r.watches[s.fd].queue.len > 0 {
		assert s.r.watches[s.fd].queue[0].events == u32(want)
	}
}

fn si_rig() &SiRig {
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	return &SiRig{
		ep: epoll.create_epoll_fd()
		fd: int(sv[0])
	}
}

fn test_only_the_head_changes_the_registration() {
	mut s := si_rig()
	s.watch(1000, .writable)
	s.is(C.EPOLLOUT)
	s.watch(1001, .readable) // the second makes the queue
	s.is(C.EPOLLOUT)
	s.watch(1002, .readable)
	s.is(C.EPOLLOUT)
	s.watch(1001, .writable) // one behind, again
	s.watch(1001, .readable)
	s.is(C.EPOLLOUT)
	assert s.r.watches[s.fd].queue[1].events == u32(C.EPOLLIN)
	s.watch(1000, .readable) // the head, again
	s.is(C.EPOLLIN)
	s.watch(1002, .writable)
	s.is(C.EPOLLIN)
	assert s.r.watches[s.fd].queue.len == 3
}

// The app closed the fd under its waits: the caller is told, and runs them.
fn test_the_next_head_of_a_closed_fd() {
	mut s := si_rig()
	s.watch(1000, .readable)
	s.watch(1001, .writable)
	assert s.r.register_head(s.ep, s.fd, u32(C.EPOLLOUT))
	assert si_mask(s.ep, s.fd) == u32(C.EPOLLOUT)
	C.close(s.fd)
	assert !s.r.register_head(s.ep, s.fd, u32(C.EPOLLIN))
}

fn test_one_alone_changes_the_registration() {
	mut s := si_rig()
	s.watch(1000, .writable)
	s.watch(1000, .readable)
	s.is(C.EPOLLIN)
	assert s.r.watches[s.fd].queue.len == 0
}

// A tombstone waits for what its client did, and its run may change that.
fn test_a_tombstone_at_the_head() {
	mut s := si_rig()
	s.watch(1000, .writable)
	assert s.r.reactor_orphan_single(s.fd, 1000)
	s.is(C.EPOLLOUT)
	s.watch(1001, .readable)
	s.watch(1000, .readable) // a new client on the number is not the tombstone
	s.is(C.EPOLLOUT)
	assert s.r.watches[s.fd].queue.len == 3
	s.r.rearming_dead = true // as run_tombstone
	s.r.dead_fd = s.fd
	s.watch(1000, .readable)
	s.is(C.EPOLLIN)
	s.watch(1000, .writable)
	s.is(C.EPOLLOUT)
	assert s.r.watches[s.fd].queue.len == 3
}

// The run of a tombstone of another fd steps here.
fn test_a_tombstone_that_steps_here() {
	mut s := si_rig()
	s.r.rearming_dead = true
	s.r.dead_fd = s.fd + 1000
	s.watch(1000, .writable) // nobody waits here
	s.watch(1000, .readable) // twice in one run: one slot
	assert s.r.watches[s.fd].queue.len == 1
	s.is(C.EPOLLIN)
	s.r.dead_step_fd = -1 // the next run
	s.watch(1001, .writable)
	s.watch(1001, .writable)
	assert s.r.watches[s.fd].queue.len == 2
	s.is(C.EPOLLIN)
}
