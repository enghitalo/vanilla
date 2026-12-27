// vtest build: windows
module server

import core
import iocp
import socket

#flag windows -I @VMODROOT/testkit/windows
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.pipe(fds &i32) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.close(fd int) int
fn C.dup2(oldfd int, newfd int) int
fn C.vanilla_read(fd int, buf voidptr, count u64) int

// What a wake fn's own watch calls can do to the connection it runs for
// (deliver_wake, push_windows.c.v), on a worker built by hand. A wake fn is
// the only app code that runs while its connection is parked, so it is the
// only call whose watch can end that park under it:
//   - it closes the fd the connection is parked on, another socket gets the
//     number, and it watches that number: the worker finds the socket gone and
//     closes whoever was parked on it (retire_stale), the running connection
//     included. deliver_wake must then leave the connection alone, and a
//     watch on the connection's own number, later in that call, arms nothing;
//   - it watches the fd the connection is parked on and then a second fd:
//     the second watch ends the first, and deliver_wake ends the second. The
//     connection is parked with nothing to resume it, and must end.
// The kqueue worker's twin is push_darwin_test.v. A "pipe" here is a pair of
// connected sockets (testkit/windows).

// PwShared is what the wake fns below are told to do, and what they saw.
struct PwShared {
mut:
	parked    int = -1 // the fd the connection is parked on
	other     int = -1 // a second fd: dup2'ed over `parked`, or watched after it
	trap_w    int = -1 // a pipe's write end, put under the connection's number once it is closed
	step      core.Step
	big       bool // append more than a pooled write buffer may keep
	own       int  // after the close, watch the connection's own number: 1 for writability, 2 for readability
	own_took  int = -1 // last_watched after that watch
	runs      int  // continuations that ran
	hook_took bool // a subscribe or a wake_after was accepted after the close
}

const pw = &PwShared{}

fn pw_lines(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	return buf.len, core.Step.done
}

fn pw_cont(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { pw }
	s.runs++
	return .done
}

// pw_after_close is what a wake fn does once its watch call has closed its
// connection: the number goes to another socket, as if the accept thread had
// just got it (a pipe's end, so a byte written to the number or a second close
// of it is seen), it tries to subscribe again and to arm a timer, with `own` it
// watches that number as if it were still its connection's socket, and it
// appends a byte, or with `big` more than a pooled write buffer may keep.
fn pw_after_close(mut out []u8, client_fd int, mut event_loop core.EventLoop) {
	mut s := unsafe { pw }
	assert C.dup2(s.trap_w, client_fd) == client_fd
	h := event_loop.subscribe(pw_gives_up_head, unsafe { nil })
	s.hook_took = h.epoch != 0 || event_loop.wake_after(50)
	if s.own != 0 {
		event_loop.watch_fd(client_fd, if s.own == 1 {
			core.WatchInterest.writable
		} else {
			core.WatchInterest.readable
		}, pw_cont, unsafe { nil })
		s.own_took = event_loop.last_watched
	}
	core.append_str(mut out, 'x')
	if s.big {
		unsafe { out.grow_len(win_write_buf_cap + 1) }
	}
}

// pw_gives_up_head gives up on the fd its connection is parked on, as the
// head there: closes it, opens another socket under the number, and hands that
// to a clientless watch.
fn pw_gives_up_head(mut out []u8, client_fd int, ready_fd_error bool, sub_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	s := unsafe { pw }
	assert C.dup2(s.other, s.parked) == s.parked
	event_loop.watch_fd_background(s.parked, .readable, pw_cont, unsafe { nil })
	pw_after_close(mut out, client_fd, mut event_loop)
	return s.step
}

// pw_gives_up_queued does the same from behind another head, on a pooled fd,
// and watches the new socket in its connection's name: a re-dial.
fn pw_gives_up_queued(mut out []u8, client_fd int, ready_fd_error bool, sub_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	s := unsafe { pw }
	assert C.dup2(s.other, s.parked) == s.parked
	event_loop.watch_fd_persistent(s.parked, .readable, pw_cont, unsafe { nil })
	pw_after_close(mut out, client_fd, mut event_loop)
	return s.step
}

// pw_watches_two watches the fd its connection is parked on, then another.
fn pw_watches_two(mut out []u8, client_fd int, ready_fd_error bool, sub_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	s := unsafe { pw }
	event_loop.watch_fd(s.parked, .readable, pw_cont, unsafe { nil })
	event_loop.watch_fd(s.other, .readable, pw_cont, unsafe { nil })
	core.append_str(mut out, 'bye')
	return .done
}

// pw_reset clears what the last run left and sets the step the wake fn
// returns.
fn pw_reset(step core.Step) &PwShared {
	mut s := unsafe { pw }
	unsafe {
		*s = PwShared{
			step: step
		}
	}
	return s
}

fn pw_worker() &WinWorker {
	return &WinWorker{
		port:           iocp.create_iocp(1) or { panic(err) }
		conns:          []&WinConn{len: win_table_min, init: unsafe { nil }}
		req_cap:        core.default_max_request_bytes
		inflight:       &core.Counter{}
		push_watermark: win_push_default_watermark
		active:         &core.Counter{
			n: 5
		}
	}
}

// pw_conn is a taken-over, subscribed connection of w on one end of a socket
// pair, its notice in the kernel; the other end is the client's.
fn pw_conn(mut w WinWorker, wake_fn core.WakeFn) (int, int, &WinConn) {
	fd, peer := pw_pipe()
	C.fcntl(peer, C.F_SETFL, C.O_NONBLOCK)
	assert iocp.associate(w.port, fd, u64(fd))
	mut cs := w.conn_for(fd)
	cs.takeover = pw_lines
	cs.wake_fn = wake_fn
	return fd, peer, cs
}

// pw_park parks connection fd on ext_fd, as a ConnHandler that watched it
// and suspended.
fn pw_park(mut w WinWorker, fd int, mut cs WinConn, ext_fd int, persistent bool) {
	mut el := w.conn_loop(fd, cs)
	if persistent {
		el.watch_fd_persistent(ext_fd, .readable, pw_cont, unsafe { nil })
	} else {
		el.watch_fd(ext_fd, .readable, pw_cont, unsafe { nil })
	}
	assert el.last_watched == ext_fd
	w.park(mut cs, ext_fd)
	assert w.arm_recv(fd, mut cs)
	assert cs.receiving == win_recv_notice
}

fn pw_pipe() (int, int) {
	mut p := [2]i32{}
	assert C.pipe(&p[0]) == 0
	C.fcntl(int(p[0]), C.F_SETFL, C.O_NONBLOCK)
	return int(p[0]), int(p[1])
}

fn pw_open(fd int) bool {
	return C.fcntl(fd, C.F_GETFD, 0) != -1
}

// pw_slot is fd's watch slot.
fn pw_slot(w &WinWorker, fd int) &WinWatch {
	return unsafe { &w.watches[win_slot(fd)] }
}

// pw_reap takes what is in the port, as the worker's loop would: the end of the
// closed connections' operations, and stale reports. No watch may report.
fn pw_reap(mut w WinWorker, what string) {
	w.take_early()
	for c in w.early {
		mut op := unsafe { &WinOp(c.overlapped) }
		if op.kind == win_op_watch {
			assert unsafe { voidptr(pw_slot(w, op.fd).poll) != voidptr(op) }, '${what}: fd ${op.fd} reported'
			w.on_watch_event(mut op)
			continue
		}
		mut cs := op.conn
		assert cs.closing, '${what}: something came for an open connection'
		if op.kind == win_op_room {
			cs.room_wanted = false
		} else {
			cs.receiving = win_recv_none
		}
		w.release(mut cs)
	}
	unsafe {
		w.early.len = 0
	}
}

// pw_closed_once checks that the worker closed connection fd exactly once,
// and left nothing of it behind: its state is in the pool once and empty,
// its number was not written to and not closed again (the trap pipe under it
// is untouched), and nothing subscribed or armed a timer in its name.
fn pw_closed_once(mut w WinWorker, fd int, cs &WinConn, trap_r int, what string) {
	assert w.closed_q.filter(it.conn_id != 0).len == int(5 - w.active.n), '${what}: ${w.closed_q.len} .closed due, ${5 - w.active.n} connections closed'
	pw_reap(mut w, what)
	mut pooled := 0
	for f in w.free_conns {
		if voidptr(f) == voidptr(cs) {
			pooled++
		}
	}
	assert pooled == 1, '${what}: the state is in the pool ${pooled} times'
	assert !w.is_conn(fd), what
	assert cs.write_buf.len == 0 && cs.write_off == 0, '${what}: the pooled state holds ${cs.write_buf.len} bytes'
	assert cs.write_buf.cap == win_write_buf_cap, '${what}: the pool kept a write buffer of ${cs.write_buf.cap} bytes'
	assert !cs.close_after_flush && !cs.closing && cs.awaiting_fd < 0
		&& cs.takeover == unsafe { nil }, what
	assert cs.wake_fn == unsafe { nil } && w.timers.len == 0, '${what}: the pooled state is subscribed'
	assert !(unsafe { pw }.hook_took), '${what}: a closed connection subscribed or armed a timer'
	// A watch on its own number, made after the close: nothing was armed.
	assert unsafe { pw }.own_took == -1, "${what}: a watch on a closed connection's own number was taken (last_watched ${unsafe { pw }.own_took})"
	assert win_slot(fd) >= w.watches.len || pw_slot(w, fd).client_fd == win_watch_free, "${what}: a watch slot names the closed connection's number"
	assert pw_open(fd), '${what}: the number was closed again, under its new socket'
	mut b := [4]u8{}
	assert C.vanilla_read(trap_r, &b[0], 4) < 0, '${what}: bytes were written to the number after the close'
}

// pw_head_run: connection A is the head on a pipe it owns, and its wake fn
// gives up on that pipe (pw_gives_up_head).
fn pw_head_run(step core.Step, big bool, own int) {
	what := 'head, ${step}, big ${big}, own ${own}'
	mut w := pw_worker()
	mut s := pw_reset(step)
	s.big = big
	s.own = own
	fd, peer, mut cs := pw_conn(mut w, pw_gives_up_head)
	p_r, p_w := pw_pipe()
	o_r, o_w := pw_pipe()
	trap_r, trap_w := pw_pipe()
	s.parked = p_r
	s.other = o_r
	s.trap_w = trap_w
	pw_park(mut w, fd, mut cs, p_r, false)
	assert w.inflight.n == 1
	assert w.deliver_wake(fd, mut cs, .posted, 0, unsafe { nil }, 0)
	pw_closed_once(mut w, fd, cs, trap_r, what)
	assert w.active.n == 4, '${what}: active is ${w.active.n}, 4 expected'
	assert w.inflight.n == 0, '${what}: ${w.inflight.n} in flight'
	// The clientless watch on the new socket is the app's, and stays.
	assert pw_slot(w, p_r).client_fd == win_watch_background, what
	assert unsafe { pw_slot(w, p_r).poll != nil }, what
	n1 := w.conn_for(4000)
	n2 := w.conn_for(4004)
	assert voidptr(n1) != voidptr(n2), '${what}: the next two connections share a state'
	assert n1.write_buf.len == 0 && n2.write_buf.len == 0, what
	for f in [fd, peer, p_r, p_w, o_r, o_w, trap_r, trap_w] {
		C.close(f)
	}
	iocp.close_handle(w.port)
}

fn test_a_wake_fn_whose_watch_closed_its_connection_as_head() {
	pw_head_run(.done, false, 0)
	pw_head_run(.close, false, 0)
	pw_head_run(.done, true, 0)
	pw_head_run(.done, false, 1)
	pw_head_run(.close, false, 2)
}

// pw_queued_run: B is the head on a pooled fd and A is queued behind it. A's
// wake fn closes the fd, puts another socket under the number and watches it
// in A's name. Both parks were on a socket that is gone, so both connections
// are closed, each once (retire_stale: nothing can resume them). The watch
// the wake fn made on the new socket was made for a connection that no longer
// exists: on a caller-owned fd it stays as a tombstone, as the watch of any
// connection that closes while it waits there, and the fd stays open.
fn pw_queued_run(step core.Step, own int) {
	what := 'queued, ${step}, own ${own}'
	mut w := pw_worker()
	mut s := pw_reset(step)
	s.own = own
	b_fd, b_peer, mut b := pw_conn(mut w, pw_gives_up_queued)
	a_fd, a_peer, mut a := pw_conn(mut w, pw_gives_up_queued)
	p_r, p_w := pw_pipe()
	o_r, o_w := pw_pipe()
	trap_r, trap_w := pw_pipe()
	s.parked = p_r
	s.other = o_r
	s.trap_w = trap_w
	pw_park(mut w, b_fd, mut b, p_r, true)
	pw_park(mut w, a_fd, mut a, p_r, true)
	assert pw_slot(w, p_r).client_fd == b_fd && w.queued_slot(p_r, a_fd) == 0
	assert w.inflight.n == 2
	assert w.deliver_wake(a_fd, mut a, .posted, 0, unsafe { nil }, 0)
	pw_closed_once(mut w, a_fd, a, trap_r, what)
	assert !w.is_conn(b_fd), what
	assert w.free_conns.len == 2, '${what}: ${w.free_conns.len} states in the pool, 2 expected'
	assert w.active.n == 3, '${what}: active is ${w.active.n}, 3 expected'
	assert w.inflight.n == 0, '${what}: ${w.inflight.n} in flight'
	// No slot names a closed connection.
	assert pw_slot(w, p_r).client_fd == win_watch_orphaned, '${what}: the fd is held by ${pw_slot(w, p_r).client_fd}'
	assert w.queued_slot(p_r, a_fd) < 0 && w.queued_slot(p_r, b_fd) < 0, what
	assert pw_open(p_r), '${what}: a caller-owned fd was closed'
	for f in [a_fd, b_peer, a_peer, p_r, p_w, o_r, o_w, trap_r, trap_w] {
		C.close(f)
	}
	iocp.close_handle(w.port)
}

fn test_a_wake_fn_whose_watch_closed_its_connection_from_the_queue() {
	pw_queued_run(.done, 0)
	pw_queued_run(.close, 0)
	pw_queued_run(.close, 1)
	pw_queued_run(.done, 2)
}

// A wake fn that watches the fd its connection is parked on, and then another
// one: neither watch stands after the call, so nothing would resume the
// connection. It ends as for a .close step: what the wake fn appended goes
// out, then the close, and its in-flight count is released.
fn test_a_wake_fn_that_left_its_parked_connection_no_watch() {
	mut w := pw_worker()
	mut s := pw_reset(.done)
	fd, peer, mut cs := pw_conn(mut w, pw_watches_two)
	p_r, p_w := pw_pipe()
	q_r, q_w := pw_pipe()
	s.parked = p_r
	s.other = q_r
	pw_park(mut w, fd, mut cs, p_r, false)
	assert w.inflight.n == 1
	socket.shutdown_write(peer) // or the close waits for its client (staged_close)
	assert w.deliver_wake(fd, mut cs, .posted, 0, unsafe { nil }, 0)
	assert w.inflight.n == 0, 'a connection nothing can resume is still in flight (${w.inflight.n})'
	assert w.active.n == 4, 'active is ${w.active.n}, 4 expected'
	assert !w.is_conn(fd) && w.closed_q.len == 1
	pw_reap(mut w, 'no watch')
	assert w.free_conns.len == 1 && cs.awaiting_fd < 0
	// Both fds were the request's: closed with their watches.
	assert !pw_open(p_r) && !pw_open(q_r)
	assert pw_slot(w, p_r).client_fd == win_watch_free && pw_slot(w, q_r).client_fd == win_watch_free
	mut got := [8]u8{}
	assert C.vanilla_read(peer, &got[0], 8) == 3 && got[0] == `b` && got[2] == `e`, 'what the wake fn appended did not go out'
	assert C.vanilla_read(peer, &got[0], 8) == 0, 'the connection was not closed'
	assert s.runs == 0
	for f in [peer, p_w, q_w] {
		C.close(f)
	}
	iocp.close_handle(w.port)
}

// A wake fn that watches only the fd its connection is parked on re-arms that
// park, one that watches only another fd has that watch ended, and one that
// watches nothing leaves a queued park as it is: the connection stays parked,
// with its watch, and open.
fn test_a_wake_fn_that_keeps_its_connections_park() {
	mut w := pw_worker()
	mut s := pw_reset(.done)
	fd, peer, mut cs := pw_conn(mut w, pw_watches_two)
	p_r, p_w := pw_pipe()
	q_r, q_w := pw_pipe()
	s.parked = p_r
	s.other = p_r // both of its watches are on the park's fd
	pw_park(mut w, fd, mut cs, p_r, false)
	assert w.deliver_wake(fd, mut cs, .posted, 0, unsafe { nil }, 0)
	assert cs.awaiting_fd == p_r && pw_slot(w, p_r).client_fd == fd
	assert unsafe { pw_slot(w, p_r).poll != nil }
	assert w.inflight.n == 1 && w.active.n == 5 && w.is_conn(fd)
	// A watch on another fd only (pw_watches_two's second, after a first on -1).
	s.parked = -1
	s.other = q_r
	assert w.deliver_wake(fd, mut cs, .posted, 0, unsafe { nil }, 0)
	assert cs.awaiting_fd == p_r && pw_slot(w, p_r).client_fd == fd
	assert unsafe { pw_slot(w, p_r).poll != nil }
	assert !pw_open(q_r) && pw_slot(w, q_r).client_fd == win_watch_free
	assert w.inflight.n == 1 && w.active.n == 5 && w.is_conn(fd)
	mut got := [8]u8{}
	assert C.vanilla_read(peer, &got[0], 8) == 6
	// Queued behind another connection's park on a pooled fd, and a wake fn
	// that watches nothing: the place in the queue is its watch.
	s.other = -1
	b_fd, b_peer, mut b := pw_conn(mut w, pw_watches_two)
	a_fd, a_peer, mut a := pw_conn(mut w, pw_watches_two)
	pool_r, pool_w := pw_pipe()
	pw_park(mut w, b_fd, mut b, pool_r, true)
	pw_park(mut w, a_fd, mut a, pool_r, true)
	assert w.deliver_wake(a_fd, mut a, .posted, 0, unsafe { nil }, 0)
	assert a.awaiting_fd == pool_r && w.queued_slot(pool_r, a_fd) == 0, 'a connection queued behind a head lost its park'
	assert w.inflight.n == 3 && w.active.n == 5
	assert C.vanilla_read(a_peer, &got[0], 8) == 3
	pw_reap(mut w, 'kept')
	for f in [fd, peer, p_r, p_w, q_w, b_fd, b_peer, a_fd, a_peer, pool_r, pool_w] {
		C.close(f)
	}
	iocp.close_handle(w.port)
}

// An HTTP request that waits, on a connection that asked for .flushed and was not
// taken over (its handler queued a takeover and then parked): it has no parts to send.
// Its client has ended its side, and the flush does not end the wait: the request is
// still answered.
fn test_a_flush_does_not_end_the_wait_of_an_http_request() {
	mut w := pw_worker()
	w.life = &core.Counter{}
	pw_reset(.done)
	fd, peer, mut cs := pw_conn(mut w, pw_watches_two)
	cs.takeover = unsafe { nil }
	p_r, p_w := pw_pipe()
	pw_park(mut w, fd, mut cs, p_r, false)
	cs.eof = true
	cs.flush_asked = true
	w.queue_flushed(fd, mut cs)
	w.notify_flushed()
	assert w.flush_q.len == 0 && !cs.flush_asked
	assert w.is_conn(fd) && cs.awaiting_fd == p_r && pw_slot(w, p_r).client_fd == fd, 'the wait was ended'
	assert w.inflight.n == 1 && w.active.n == 5
	for f in [fd, peer, p_r, p_w] {
		C.close(f)
	}
	iocp.close_handle(w.port)
}
