// vtest build: linux
module backend_epoll

import core
import epoll
import socket
import time

#include <sys/socket.h>

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.close(fd int) int

// Unit test of the staged close (close_drained, vanilla#272): what one event, and the
// last read, may drop, that nothing arrived is left unread, and what a connection
// that waits for its client's end still holds. What the client sees is in
// tests/close_flush_test.v and tests/staged_close_paths_test.v.

struct ScWorker {
mut:
	ep     int
	st     PlainState
	r      Reactor
	active &core.Counter = unsafe { nil }
}

fn sc_worker() &ScWorker {
	mut w := &ScWorker{
		ep:     epoll.create_epoll_fd()
		st:     new_plain_state()
		active: &core.Counter{}
	}
	w.st.inflight = &core.Counter{}
	w.st.active_conns = w.active
	w.r = Reactor{
		st: unsafe { &w.st }
	}
	w.st.reactor = unsafe { &w.r }
	return w
}

// conn is a connection of the worker's, and its client's end.
fn (mut w ScWorker) conn() (int, int, &ConnState) {
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM | C.SOCK_NONBLOCK | C.SOCK_CLOEXEC, 0, &sv[0]) == 0
	fd := int(sv[0])
	big := i32(1024 * 1024)
	C.setsockopt(int(sv[1]), C.SOL_SOCKET, C.SO_SNDBUF, &big, 4)
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_SNDBUF, &big, 4)
	assert epoll.add_fd_to_epoll(w.ep, fd, client_in()) == 0
	w.active.n++
	return fd, int(sv[1]), state_for(mut w.st, fd)
}

fn (mut w ScWorker) close(fd int, mut cs ConnState) {
	flush_then_close(w.ep, fd, core.Limits{}, w.active, mut w.st, mut cs)
}

// event is what the worker would be told of fd now, once: 0, nothing.
fn (mut w ScWorker) event(fd int) u32 {
	mut ev := [8]C.epoll_event{}
	if C.epoll_wait(w.ep, &ev[0], 8, 0) == 0 {
		return 0
	}
	assert epoll.event_fd(ev[0]) == fd
	return ev[0].events
}

// fill sends until the client's socket takes no more, and returns how much it took.
fn sc_fill(peer int) int {
	block := []u8{len: 4096}
	mut sent := 0
	for {
		n := C.vanilla_send(peer, block.data, 4096, C.MSG_NOSIGNAL)
		if n <= 0 {
			break
		}
		sent += n
	}
	assert sent > 3 * discard_most, 'the sockets hold too little for this check: ${sent}'
	return sent
}

fn sc_unread(fd int) int {
	mut b := []u8{len: 65536}
	mut left := 0
	for {
		n := C.vanilla_recv(fd, b.data, 65536, 0)
		if n <= 0 {
			break
		}
		left += n
	}
	return left
}

// A client that sends without a pause gets no more than its part of a pass, and the
// rest is reported again, though no edge comes for it.
fn test_one_event_drops_a_bounded_part() {
	mut w := sc_worker()
	fd, peer, mut cs := w.conn()
	sent := sc_fill(peer)
	assert w.event(fd) != 0
	cs.read_buf = []u8{cap: 4 * discard_most} // a large request grew it
	w.close(fd, mut cs)
	assert cs.fin_sent && w.active.n == 1
	assert w.event(fd) & u32(C.EPOLLIN) != 0, 'what is left is not reported'
	discard_while_closing(w.ep, fd, w.active, mut w.st, mut cs)
	assert w.event(fd) & u32(C.EPOLLIN) != 0, 'what is left is not reported'
	assert sc_unread(fd) == sent - 2 * discard_most
	C.close(peer)
	discard_while_closing(w.ep, fd, w.active, mut w.st, mut cs)
	assert w.active.n == 0
	C.close(w.ep)
}

// The same while the last bytes wait for room: the event that sends them is kept.
fn test_the_answer_goes_on_while_the_client_sends() {
	mut w := sc_worker()
	fd, peer, mut cs := w.conn()
	sent := sc_fill(peer)
	big := 8 * 1024 * 1024
	unsafe { cs.write_buf.grow_len(big) }
	w.close(fd, mut cs)
	assert !cs.fin_sent && cs.write_off < cs.write_buf.len
	discard_while_closing(w.ep, fd, w.active, mut w.st, mut cs)
	mut got := 0
	mut b := []u8{len: 1024 * 1024}
	for i := 0; i < 10_000 && !cs.fin_sent; i++ {
		n := C.vanilla_recv(peer, b.data, u64(b.len), 0)
		got += int_max(n, 0)
		if w.event(fd) & u32(C.EPOLLOUT) != 0 {
			handle_writable_plain(w.ep, fd, cs, w.active, mut w.st)
		}
	}
	assert cs.fin_sent, 'the answer did not go on after ${got} bytes'
	assert got + sc_unread(peer) == big
	assert sc_unread(fd) < sent
	C.close(peer)
	discard_while_closing(w.ep, fd, w.active, mut w.st, mut cs)
	assert w.active.n == 0
	C.close(w.ep)
}

// The client's end behind more than one event drops: both sides have ended, which
// epoll reports as a hang-up. All that came is read before the close all the same,
// or the client would be reset.
fn test_a_hangup_reads_what_came_before_it() {
	mut w := sc_worker()
	fd, peer, mut cs := w.conn()
	w.close(fd, mut cs)
	assert cs.fin_sent
	sc_fill(peer)
	socket.shutdown_write(peer)
	mut events := 0
	for w.active.n == 1 && events < 1000 {
		ev := w.event(fd)
		assert ev & u32(C.EPOLLHUP) != 0, 'nothing reported after ${events} events'
		on_hangup(mut w.r, w.ep, fd, ev, w.st.conns[fd], w.active, mut w.st)
		events++
	}
	assert w.active.n == 0 && events > 3
	mut b := u8(0)
	n := C.vanilla_recv(peer, &b, 1, 0)
	assert n == 0, 'the client was reset: ${C.errno}'
	C.close(peer)
	C.close(w.ep)
}

// The last read has one budget for all that the worker closes in a pass: the first
// connection may use it up, and each of the others still gets one event's worth.
fn test_the_last_read_shares_one_budget() {
	mut w := sc_worker()
	mut left := [2]int{}
	mut budget := discard_most
	for i in 0 .. 2 {
		fd, peer, mut cs := w.conn()
		w.close(fd, mut cs)
		assert cs.fin_sent && w.st.timers.len == 1
		sent := sc_fill(peer)
		C.fcntl(fd, C.F_SETFD, 0)
		kept := C.dup(fd) // what stays unread can be counted after the close
		budget = end_staged_close(w.ep, fd, w.active, mut w.st, mut cs, budget)
		left[i] = sent - sc_unread(kept)
		C.close(kept)
		C.close(peer)
		assert w.active.n == 0 && w.st.timers.len == 0
	}
	assert left == [2 * discard_most, discard_most]!, '${left} bytes were read'
	assert budget == 0
	C.close(w.ep)
}

// A connection that waits for its client's end is no work in progress and has no
// deadline of the program's, and what its response made its buffers grow to is the
// next connection's.
fn test_what_a_staged_close_holds() {
	mut w := sc_worker()
	w.st.idle_ns = 1_000_000_000
	fd, peer, mut cs := w.conn()
	arm_idle_deadline(mut w.st, mut cs)
	cs.drain_waits = true
	w.st.inflight.n = 1
	unsafe {
		cs.read_buf.grow_len(40 * 1024)
		cs.write_buf.grow_len(400 * 1024)
	}
	grown := voidptr(cs.write_buf.data)
	before := time.sys_mono_now()
	w.close(fd, mut cs)
	assert cs.fin_sent, 'the response did not fit in the socket'
	assert w.st.inflight.n == 0 && w.st.parked == 0
	assert cs.idle_deadline == 0 && cs.read_deadline == 0 && cs.write_deadline == 0
	at := w.st.timers[0].at - before
	assert at >= u64(core.staged_close_ms) * 1_000_000 && at < u64(core.staged_close_ms + 1000) * 1_000_000
	assert cs.read_buf.cap == read_buf_cap && cs.write_buf.cap == write_buf_cap, 'kept ${cs.read_buf.cap} and ${cs.write_buf.cap} bytes'
	fd2, peer2, mut next := w.conn()
	assert voidptr(next.write_buf.data) == grown && next.write_buf.len == 0 && next.read_buf.len == 0
	// Both in use, and grown: a third state takes the small ones' place.
	unsafe { next.write_buf.grow_len(400 * 1024) }
	w.close(fd2, mut next)
	assert next.fin_sent && next.write_buf.cap == write_buf_cap
	assert w.st.free_conns.len == 0 && w.st.free_grown.len == 1
	for p in [peer, peer2] {
		C.close(p)
	}
	discard_while_closing(w.ep, fd, w.active, mut w.st, mut cs)
	discard_while_closing(w.ep, fd2, w.active, mut w.st, mut next)
	assert w.active.n == 0 && w.st.timers.len == 0
	assert w.st.free_conns.len == 2 && w.st.free_grown.len == 1
	for s in w.st.free_conns {
		assert !s.fin_sent && !s.close_after_flush && s.park_timer < 0
	}
	C.close(w.ep)
}

// The buffers that grew go to the next connection that starts, whatever closed since:
// clients that come one after the other, or two at a time, never make a new pair.
fn test_buffers_that_grew_go_around() {
	for at_once in [1, 2] {
		mut w := sc_worker()
		mut seen := []voidptr{}
		for _ in 0 .. 10 {
			mut open := []voidptr{}
			mut peers := []int{}
			mut fds := []int{}
			for _ in 0 .. at_once {
				fd, peer, mut cs := w.conn()
				unsafe { cs.write_buf.grow_len(400 * 1024) }
				open << cs.write_buf.data
				fds << fd
				peers << peer
			}
			for data in open {
				if data !in seen {
					seen << data
				}
			}
			for fd in fds {
				mut cs := w.st.conns[fd]
				w.close(fd, mut cs)
				assert cs.fin_sent
			}
			for i, fd in fds {
				C.close(peers[i])
				mut cs := w.st.conns[fd]
				discard_while_closing(w.ep, fd, w.active, mut w.st, mut cs)
			}
			assert w.active.n == 0
		}
		assert seen.len == at_once, '${seen.len} pairs of buffers for ${at_once} connections at a time'
		assert w.st.free_grown.len == at_once && w.st.free_conns.len == at_once
		C.close(w.ep)
	}
}

fn sc_never(mut _out []u8, _fd int, _failed bool, _payload voidptr, _state voidptr, mut _el core.EventLoop) core.Step {
	assert false, 'the wait of a closed connection went on'
	return .done
}

// Closed while it is parked (by a wake fn, or a wait of another stream), it waits for
// nothing but its client's end: neither a fd of its own nor its own socket is watched
// any more, its park's deadline is gone, and the drain does not wait for it.
fn test_a_park_ends_where_the_staged_close_begins() {
	for own_socket in [false, true] {
		mut w := sc_worker()
		fd, peer, mut cs := w.conn()
		assert w.event(fd) == 0
		mut pair := [2]i32{}
		assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM | C.SOCK_NONBLOCK, 0, &pair[0]) == 0
		watched := if own_socket { fd } else { int(pair[0]) }
		mut el := conn_loop(mut w.r, w.ep, fd, cs.conn_id)
		if own_socket {
			el.watch_fd_deadline(watched, .writable, sc_never, unsafe { nil }, 60_000)
		} else {
			el.watch_fd_deadline(watched, .readable, sc_never, unsafe { nil }, 60_000)
		}
		park_conn(mut w.st, mut cs, fd, el.last_watched, el.timeout_ms)
		assert cs.awaiting_fd == watched && w.st.inflight.n == 1 && w.st.timers.len == 1
		w.close(fd, mut cs)
		assert cs.fin_sent && cs.awaiting_fd < 0 && w.st.inflight.n == 0
		assert !w.r.watches[watched].active
		assert w.st.timers.len == 1 && w.st.timers[0].kind == timer_close
		mut b := u8(0)
		if !own_socket {
			assert C.vanilla_recv(int(pair[1]), &b, 1, 0) == 0, 'the watched fd is still open'
		}
		C.vanilla_send(peer, &b, 1, C.MSG_NOSIGNAL)
		assert w.event(fd) & u32(C.EPOLLIN) != 0, 'its socket is not read any more'
		C.close(peer)
		discard_while_closing(w.ep, fd, w.active, mut w.st, mut cs)
		assert w.active.n == 0 && w.st.timers.len == 0
		C.close(int(pair[1]))
		C.close(w.ep)
	}
}
