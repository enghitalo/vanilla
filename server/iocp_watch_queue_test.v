// vtest build: windows
module server

import core
import iocp
import socket
import testkit
import time

#flag windows -I @VMODROOT/testkit/windows
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.pipe(fds &i32) int
fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.dup(fd int) int
fn C.ioctlsocket(s int, cmd int, argptr &u32) int
fn C.close(fd int) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int

// Unit tests for the IOCP worker's per-fd queue of waiters
// (watch_queue_windows.c.v), on a real port and real polls: who is the head,
// who queues behind it and in which order, what a re-arm changes, what
// becomes of a waiter whose client goes, how a fd closed under its waiters is
// told from one whose report is still to be served, and what a tombstone's run
// may watch. The kqueue worker's twin is kqueue_watch_queue_test.v, the epoll
// reactor's is backend_epoll/reactor_pipelining_test.v; requests resumed off a
// queue, end to end, are in tests/orphaned_run_test.v,
// tests/park_deadline_test.v and tests/stale_watch_slot_test.v.
//
// A "pipe" here is a pair of connected sockets (testkit/windows): the only
// kind of fd that can be watched.

// QtRuns is what the continuations below saw.
struct QtRuns {
mut:
	order  []int // the payload of each run, in order
	rearm  int = -1 // a run with this payload watches its fd again and suspends
	reason []core.WakeReason
	// qt_no_fd: what its run watches besides the fd that is none, and returns.
	bad_only bool
	again    bool
	step     core.Step = .suspend
	own      int       = -1 // qt_handler: the fd of the request's own it watches
}

const qt_runs = &QtRuns{}

fn qt_reset() {
	mut r := unsafe { qt_runs }
	r.order.clear()
	r.reason.clear()
	r.rearm = -1
	r.bad_only = false
	r.again = false
	r.step = .suspend
}

fn qt_cont(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut r := unsafe { qt_runs }
	r.order << int(u64(watch_payload))
	r.reason << event_loop.reason()
	if int(u64(watch_payload)) == r.rearm {
		event_loop.watch_fd_persistent(ready_fd, .readable, qt_cont, watch_payload)
		return .suspend
	}
	return .done
}

// qt_not_yet suspends without watching anything on its first run (its reply
// is not there yet), and is done on a later one.
fn qt_not_yet(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut r := unsafe { qt_runs }
	r.order << int(u64(watch_payload))
	if r.order.len == 1 {
		return .suspend
	}
	return .done
}

// qt_bad_step tries to step to a fd that cannot be watched, and suspends.
fn qt_bad_step(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut r := unsafe { qt_runs }
	r.order << int(u64(watch_payload))
	event_loop.watch_fd_persistent(-1, .readable, qt_bad_step, watch_payload)
	return .suspend
}

fn qt_other(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	return .done
}

// The made-up client numbers of these tests: connections the worker has no
// WinConn for. No socket a test opens gets one (qt_pipe checks).
const qt_c0 = 3600
const qt_c1 = 3604
const qt_c2 = 3608
const qt_c3 = 3612

fn qt_worker() &WinWorker {
	return &WinWorker{
		port:     iocp.create_iocp(1) or { panic(err) }
		conns:    []&WinConn{len: win_table_min, init: unsafe { nil }}
		batch:    []iocp.Completion{len: win_max_completions}
		inflight: &core.Counter{}
		active:   &core.Counter{}
	}
}

// qt_loop is the EventLoop of a call that serves connection client_fd (or a
// clientless one: -1, a tombstone's run: win_watch_orphaned).
fn qt_loop(w &WinWorker, client_fd int) core.EventLoop {
	return core.EventLoop{
		client_fd: client_fd
		loop_fd:   int(u64(w.port))
		reactor:   unsafe { voidptr(w) }
		register:  iocp_async_register
	}
}

// qt_pipe is a pipe: its read end (what the tests watch) and its write end.
fn qt_pipe() (int, int) {
	mut fds := [2]i32{}
	assert C.pipe(&fds[0]) == 0
	assert fds[0] < qt_c0 && fds[1] < qt_c0
	return int(fds[0]), int(fds[1])
}

// qt_conn makes a connection of w: a real socket, parked on ext_fd.
fn qt_conn(mut w WinWorker, ext_fd int) int {
	fd, _ := qt_pipe()
	C.fcntl(fd, C.F_SETFL, C.O_NONBLOCK) // as an accepted one is
	mut cs := w.new_conn()
	cs.fd = fd
	cs.awaiting_fd = ext_fd
	w.conns[win_slot(fd)] = cs
	return fd
}

fn qt_open(fd int) bool {
	return C.fcntl(fd, C.F_GETFD, 0) >= 0
}

fn qt_send(fd int) {
	b := u8(`x`)
	assert C.vanilla_write(fd, &b, 1) == 1
}

// qt_at is the watch slot of fd.
fn qt_at(w &WinWorker, fd int) &WinWatch {
	return unsafe { &w.watches[win_slot(fd)] }
}

fn (x &WinWatch) armed() bool {
	return unsafe { x.poll != nil }
}

fn qt_queue(w &WinWorker, fd int) []int {
	mut q := []int{}
	for s in qt_at(w, fd).queue {
		q << s.client_fd
	}
	return q
}

// qt_wait takes the next report of a watch off the port, as the worker's loop
// does, without serving it; nil when none comes within 200 ms. The reports that
// are stale (a watch armed again or closed since) are served on the way: they
// change nothing.
@[unsafe]
fn qt_wait(mut w WinWorker) &WinOp {
	mut got := []iocp.Completion{len: 1}
	for {
		if w.early.len > 0 {
			got[0] = w.early[0]
			w.early.delete(0)
		} else if iocp.wait(w.port, unsafe { &got[0] }, 1, 200) != 1 {
			return unsafe { nil }
		}
		mut op := unsafe { &WinOp(got[0].overlapped) }
		assert op.kind == win_op_watch
		if unsafe { voidptr(qt_at(w, op.fd).poll) == voidptr(op) } {
			return op
		}
		w.on_watch_event(mut op)
	}
	return unsafe { nil }
}

// qt_serve serves the next report, which must be fd's.
fn qt_serve(mut w WinWorker, fd int) {
	mut op := unsafe { qt_wait(mut w) }
	assert unsafe { op != nil } && op.fd == fd, 'no report of fd ${fd}'
	w.on_watch_event(mut op)
}

// One waiter is the head, in the slot's own fields: no queue.
fn test_one_waiter_has_no_queue() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	mut a := qt_loop(w, qt_c0)
	a.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(1)))
	assert a.last_watched == r
	assert qt_at(w, r).client_fd == qt_c0
	assert qt_at(w, r).armed() && qt_at(w, r).persistent
	assert qt_at(w, r).queue.len == 0
}

// Whoever watches a fd that has a head queues behind it, in arrival order,
// on the poll the fd has.
fn test_later_waiters_queue_in_order() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	mut a := qt_loop(w, qt_c0)
	a.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(1)))
	poll := voidptr(qt_at(w, r).poll)
	mut b := qt_loop(w, qt_c1)
	b.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(2)))
	mut c := qt_loop(w, qt_c2)
	c.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(3)))
	assert b.last_watched == r && c.last_watched == r
	assert qt_at(w, r).client_fd == qt_c0
	assert qt_queue(w, r) == [qt_c1, qt_c2]
	assert qt_at(w, r).queue[1].udata == voidptr(u64(3))
	assert voidptr(qt_at(w, r).poll) == poll
	assert w.all_ops.len == 1
	// A clientless watch queues like any other.
	mut bg := qt_loop(w, -1)
	bg.watch_fd(r, .readable, qt_cont, voidptr(u64(4)))
	assert qt_queue(w, r) == [qt_c1, qt_c2, win_watch_background]
}

// The head watching its fd again (it wants more bytes) keeps its place and
// takes the new continuation: a new poll, never a second slot. So does a
// waiter behind the head (its park timed out and it keeps waiting). The poll
// that was replaced ends without a run.
fn test_rearm_keeps_the_place() {
	qt_reset()
	mut w := qt_worker()
	r, wr := qt_pipe()
	mut a := qt_loop(w, qt_c0)
	a.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(1)))
	mut b := qt_loop(w, qt_c1)
	b.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(2)))
	poll := voidptr(qt_at(w, r).poll)
	a.watch_fd_persistent(r, .readable, qt_other, voidptr(u64(7)))
	assert qt_at(w, r).client_fd == qt_c0 && qt_at(w, r).udata == voidptr(u64(7))
	assert voidptr(qt_at(w, r).poll) != poll && qt_at(w, r).armed()
	assert qt_queue(w, r) == [qt_c1]
	b.watch_fd_persistent(r, .readable, qt_other, voidptr(u64(8)))
	assert qt_queue(w, r) == [qt_c1]
	assert qt_at(w, r).queue[0].udata == voidptr(u64(8))
	assert qt_at(w, r).client_fd == qt_c0
	assert unsafe { qt_wait(mut w) == nil }, 'a replaced poll reported'
	assert w.free_ops.len == 1 && qt_runs.order == []
	qt_send(wr)
	assert unsafe { qt_wait(mut w) != nil }
}

// The fd's one poll is for what its head waits for (vanilla#445): a waiter
// behind it records its interest, and the poll stays as it is until its turn.
fn test_only_the_head_decides_the_interest() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	mut a := qt_loop(w, qt_c0)
	a.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(1)))
	poll := voidptr(qt_at(w, r).poll)
	mut b := qt_loop(w, qt_c1)
	b.watch_fd_persistent(r, .writable, qt_cont, voidptr(u64(2)))
	mut c := qt_loop(w, qt_c2)
	c.watch_fd_persistent(r, .writable, qt_cont, voidptr(u64(3)))
	c.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(3))) // again, for something else
	assert qt_queue(w, r) == [qt_c1, qt_c2]
	assert voidptr(qt_at(w, r).poll) == poll && !qt_at(w, r).writable
	assert qt_at(w, r).queue[0].writable && !qt_at(w, r).queue[1].writable
	// The head, again: the poll is for what it waits for now.
	a.watch_fd_persistent(r, .writable, qt_cont, voidptr(u64(1)))
	assert qt_at(w, r).writable && voidptr(qt_at(w, r).poll) != poll
	a.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(1)))
	assert unsafe { qt_wait(mut w) == nil }, 'the fd is not polled for what its head waits for'
	// The head goes with its poll in the kernel: that one was for what it
	// waited for, and the next one waits for something else.
	w.next_head(r)
	assert qt_at(w, r).client_fd == qt_c1 && qt_at(w, r).writable && qt_at(w, r).armed()
	op := unsafe { qt_wait(mut w) }
	assert unsafe { op != nil } && op.poll.events & iocp.afd_send != 0
}

// The socket of a connection is its own request's to watch. A watch on it for
// anyone else is refused, and changes nothing there, whether its request waits on
// it or not (vanilla#510).
fn test_only_its_own_request_watches_a_clients_socket() {
	mut w := qt_worker()
	c := qt_conn(mut w, -1)
	other := qt_conn(mut w, -1)
	for parked in [false, true] {
		mut own := qt_loop(w, c)
		if parked {
			own.watch_fd(c, .readable, qt_cont, voidptr(u64(1)))
			assert own.last_watched == c
		}
		assert !own.watch_fd_background(c, .writable, qt_cont, voidptr(u64(2)))
		for client in [-1, other] {
			mut l := qt_loop(w, client)
			l.watch_fd(c, .writable, qt_cont, voidptr(u64(3)))
			assert l.last_watched == -1, 'connection ${client} watches the socket of ${c}'
		}
		at := qt_at(w, c)
		assert at.client_fd == if parked { c } else { win_watch_free }
		assert !at.armed() && at.queue.len == 0
	}
	assert qt_at(w, c).udata == voidptr(u64(1))
}

// A report runs the waiters it is for, in order, up to the first that waits
// for something else: the fd is polled for that one, and it runs when that is
// there. Here everything is, so each report comes at once.
fn test_a_report_runs_those_it_is_for() {
	qt_reset()
	mut w := qt_worker()
	r, wr := qt_pipe()
	for i, interest in [core.WatchInterest.readable, .readable, .writable, .readable] {
		client := [qt_c0, qt_c1, qt_c2, qt_c3][i]
		mut l := qt_loop(w, client)
		l.watch_fd_persistent(r, interest, qt_cont, voidptr(u64(i)))
		w.drop_watch(r, client) // its client left: a tombstone keeps its interest
	}
	qt_send(wr)
	qt_serve(mut w, r)
	assert qt_runs.order == [0, 1]
	assert qt_at(w, r).armed() && qt_at(w, r).writable
	assert qt_queue(w, r) == [win_watch_orphaned]
	assert w.drain_fd == -1
	qt_serve(mut w, r)
	assert qt_runs.order == [0, 1, 2]
	assert qt_at(w, r).armed() && !qt_at(w, r).writable
	qt_serve(mut w, r)
	assert qt_runs.order == [0, 1, 2, 3]
	assert qt_at(w, r).client_fd == win_watch_free && !qt_at(w, r).armed()
}

// A fd that failed is ready for all of them.
fn test_a_failed_fd_runs_them_all() {
	qt_reset()
	mut w := qt_worker()
	r, wr := qt_pipe()
	for i, interest in [core.WatchInterest.readable, .writable, .readable] {
		client := [qt_c0, qt_c1, qt_c2][i]
		mut l := qt_loop(w, client)
		l.watch_fd_persistent(r, interest, qt_cont, voidptr(u64(i)))
		w.drop_watch(r, client)
	}
	C.close(wr)
	qt_serve(mut w, r)
	assert qt_runs.order == [0, 1, 2]
	assert qt_at(w, r).client_fd == win_watch_free && !qt_at(w, r).armed()
}

// qt_closing is done, and closes the fd that others still wait on.
fn qt_closing(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut r := unsafe { qt_runs }
	r.order << int(u64(watch_payload))
	C.close(ready_fd)
	return .done
}

// Which the contract forbids: nothing can come for the next one, so it runs at
// once, and finds out.
fn test_the_next_head_of_a_closed_fd_runs() {
	qt_reset()
	mut w := qt_worker()
	r, wr := qt_pipe()
	mut a := qt_loop(w, qt_c0)
	a.watch_fd_persistent(r, .readable, qt_closing, voidptr(u64(1)))
	mut b := qt_loop(w, qt_c1)
	b.watch_fd_persistent(r, .writable, qt_cont, voidptr(u64(2)))
	w.drop_watch(r, qt_c0)
	w.drop_watch(r, qt_c1)
	qt_send(wr)
	qt_serve(mut w, r)
	assert qt_runs.order == [1, 2]
	assert qt_at(w, r).client_fd == win_watch_free
}

// next_head: the waiter behind the head takes its place, in order, and the
// last one leaves the fd free.
fn test_next_head_promotes_in_order() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	for i, client in [qt_c0, qt_c1, qt_c2] {
		mut l := qt_loop(w, client)
		l.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(i)))
	}
	w.next_head(r)
	assert qt_at(w, r).client_fd == qt_c1 && qt_at(w, r).udata == voidptr(u64(1))
	assert qt_queue(w, r) == [qt_c2]
	w.next_head(r)
	assert qt_at(w, r).client_fd == qt_c2 && qt_at(w, r).queue.len == 0
	w.next_head(r)
	assert qt_at(w, r).client_fd == win_watch_free
}

// Promoting moves the waiters down in the buffer the queue has: nothing is
// allocated per promoted waiter, and the next burst fills the same buffer.
// (array.delete does that for a buffer no slice shares; one that reallocated
// would fail here.)
fn test_next_head_keeps_the_queue_buffer() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	for i, client in [qt_c0, qt_c1, qt_c2, qt_c3] {
		mut l := qt_loop(w, client)
		l.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(i)))
	}
	buf := qt_at(w, r).queue.data
	cap := qt_at(w, r).queue.cap
	w.next_head(r)
	w.next_head(r)
	assert qt_queue(w, r) == [qt_c3]
	assert qt_at(w, r).queue.data == buf && qt_at(w, r).queue.cap == cap
	w.next_head(r)
	assert qt_at(w, r).client_fd == qt_c3 && qt_at(w, r).queue.len == 0
	for i, client in [qt_c0, qt_c1] {
		mut l := qt_loop(w, client)
		l.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(10 + i)))
	}
	assert qt_queue(w, r) == [qt_c0, qt_c1]
	assert qt_at(w, r).queue.data == buf && qt_at(w, r).queue.cap == cap
}

// A watch for another caller (watch_fd_background) made by the continuation
// of a fd's head, on that fd's number. While the head's poll is in the kernel
// the newcomer waits behind it. Once it has reported and nobody waits behind
// the head, the head is done with the fd (it closed it, and the number is a new
// socket's, or it hands it over): the newcomer is a watch of its own, with a
// poll of its own.
fn test_watch_for_another_caller_from_the_heads_run() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	c := qt_conn(mut w, r)
	mut l := qt_loop(w, c)
	l.watch_fd(r, .readable, qt_cont, voidptr(u64(1)))
	w.run_src = r
	mut bg := qt_loop(w, -1)
	bg.watch_fd(r, .readable, qt_cont, voidptr(u64(2)))
	assert bg.last_watched == r
	assert qt_at(w, r).client_fd == c && qt_queue(w, r) == [win_watch_background]
	assert w.run_src == r
	w.run_src = -1

	r2, w2 := qt_pipe()
	c2 := qt_conn(mut w, r2)
	mut l2 := qt_loop(w, c2)
	l2.watch_fd(r2, .readable, qt_cont, voidptr(u64(3)))
	qt_send(w2)
	assert unsafe { qt_wait(mut w) != nil }
	// As on_watch_event leaves it for the head's run.
	unsafe {
		w.watches[win_slot(r2)].poll = nil
	}
	w.run_src = r2
	mut bg2 := qt_loop(w, -1)
	bg2.watch_fd(r2, .readable, qt_cont, voidptr(u64(4)))
	assert bg2.last_watched == r2
	assert qt_at(w, r2).client_fd == win_watch_background
	assert qt_at(w, r2).udata == voidptr(u64(4)) && qt_at(w, r2).queue.len == 0
	assert qt_at(w, r2).armed()
	assert w.run_src == -1
	// The readiness is the new watch's own: its poll reports.
	op := unsafe { qt_wait(mut w) }
	assert unsafe { op != nil } && op.fd == r2
}

// qt_bg_same hands the fd it ran on to a clientless watch (payload 9).
fn qt_bg_same(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	event_loop.watch_fd_background(ready_fd, .readable, qt_other, voidptr(u64(9)))
	return .done
}

// A waiter behind the head whose park times out runs its continuation while
// the head keeps the fd. It is not the head's run: a clientless watch it
// makes on that fd queues, even when the head is a clientless watch itself,
// whose continuation and payload stay as they were.
fn test_timed_out_waiter_is_not_the_heads_run() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	mut bg := qt_loop(w, -1)
	bg.watch_fd(r, .readable, qt_cont, voidptr(u64(1)))
	c := qt_conn(mut w, r)
	mut l := qt_loop(w, c)
	l.watch_fd_persistent(r, .readable, qt_bg_same, voidptr(u64(2)))
	assert qt_at(w, r).client_fd == win_watch_background && qt_queue(w, r) == [c]
	mut cs := w.conns[win_slot(c)]
	w.timing_out = true
	w.resume(c, mut cs, r, false)
	assert qt_at(w, r).client_fd == win_watch_background
	assert qt_at(w, r).udata == voidptr(u64(1)), "the head lost its payload to the waiter's watch"
	assert qt_queue(w, r) == [win_watch_orphaned, win_watch_background]
	assert w.run_src == -1
}

// qt_no_fd is a continuation one of whose watches is on a fd that is none (a
// timer or a socket that failed to open): it watches its own fd again (unless
// QtRuns.bad_only), then that one, then (QtRuns.again) its own fd once more,
// and returns QtRuns.step.
fn qt_no_fd(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut r := unsafe { qt_runs }
	r.order << int(u64(watch_payload))
	if !r.bad_only {
		event_loop.watch_fd_persistent(ready_fd, .readable, qt_no_fd, watch_payload)
	}
	event_loop.watch_fd(-1, .readable, qt_other, unsafe { nil })
	if r.again {
		event_loop.watch_fd_persistent(ready_fd, .readable, qt_no_fd, watch_payload)
	}
	return r.step
}

// qt_serve_no_fd parks two connections of w on a pooled fd, x at its head
// (payload 1, qt_no_fd) and y behind it (payload 2, qt_cont, which watches
// the fd again when it runs), and serves the fd's one report.
fn qt_serve_no_fd(mut w WinWorker) (int, int, int) {
	r, wr := qt_pipe()
	x := qt_conn(mut w, r)
	mut lx := qt_loop(w, x)
	lx.watch_fd_persistent(r, .readable, qt_no_fd, voidptr(u64(1)))
	y := qt_conn(mut w, r)
	mut ly := qt_loop(w, y)
	ly.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(2)))
	mut runs := unsafe { qt_runs }
	runs.rearm = 2
	qt_send(wr)
	qt_serve(mut w, r)
	return r, x, y
}

// A watch on a fd that is none is no watch: it arms nothing and ends nothing,
// and the call keeps the watch it made before it. The head of a pooled fd
// that watched it again, then tried a timer that failed to open, and
// suspends, is parked on the pooled fd as if the second call had not been
// made: its reply is still due there.
fn test_no_fd_after_a_rearm_keeps_the_head_parked() {
	qt_reset()
	mut w := qt_worker()
	r, x, y := qt_serve_no_fd(mut w)
	assert qt_at(w, r).client_fd == x, 'the head lost its place: ${qt_at(w, r).client_fd}'
	assert qt_at(w, r).udata == voidptr(u64(1)) && qt_at(w, r).armed()
	assert qt_queue(w, r) == [y]
	assert w.conns[win_slot(x)].awaiting_fd == r
	assert qt_runs.order == [1] // nobody else ran on its report
}

// The same call from a head that is done: it watched its fd again, yet
// returns .done, so it read its own reply and the next one is the next
// waiter's. It gives its place up; no tombstone stays to take that reply.
fn test_no_fd_after_a_rearm_then_done_gives_the_place_up() {
	qt_reset()
	mut runs := unsafe { qt_runs }
	runs.step = .done
	mut w := qt_worker()
	r, _, y := qt_serve_no_fd(mut w)
	assert qt_at(w, r).client_fd == y, 'the head that is done kept its place: ${qt_at(w, r).client_fd}'
	assert qt_at(w, r).udata == voidptr(u64(2))
	assert qt_queue(w, r) == []
	assert qt_runs.order == [1]
}

// Its fd, a fd that is none, its fd again (the timer failed: keep waiting
// where it was): a plain re-arm. The head does not queue behind a tombstone
// of its own, which would take its reply first.
fn test_rearm_no_fd_rearm_is_a_plain_rearm() {
	qt_reset()
	mut runs := unsafe { qt_runs }
	runs.again = true
	mut w := qt_worker()
	r, x, y := qt_serve_no_fd(mut w)
	assert qt_at(w, r).client_fd == x, 'not a re-arm: the head is ${qt_at(w, r).client_fd}'
	assert qt_at(w, r).armed()
	assert qt_queue(w, r) == [y], 'not a re-arm: the queue is ${qt_queue(w, r)}'
	assert w.conns[win_slot(x)].awaiting_fd == r
	assert qt_runs.order == [1]
}

// A fd that is none as the call's only watch is a step that was refused: the
// head read its reply and tried to step away. It ends (a request that
// suspends with nothing to resume it), and the next waiter takes its place
// and runs.
fn test_no_fd_alone_is_a_refused_step() {
	qt_reset()
	mut runs := unsafe { qt_runs }
	runs.bad_only = true
	mut w := qt_worker()
	r, x, y := qt_serve_no_fd(mut w)
	assert qt_at(w, r).client_fd == y, 'the head whose step was refused kept its place'
	assert qt_at(w, r).udata == voidptr(u64(2)) && qt_at(w, r).armed()
	assert qt_queue(w, r) == []
	assert qt_runs.order == [1, 2]
	assert w.queued_slot(r, x) == -1
	// X ends: it appended nothing, so its connection waits for its client's end
	// only (staged_close).
	cs := w.conns[win_slot(x)]
	assert cs.close_after_flush && cs.close_timer >= 0 && cs.awaiting_fd < 0, 'the head whose step was refused goes on'
}

// Nor is anything but an open socket a fd that can be watched.
fn test_a_fd_that_is_no_socket_is_refused() {
	mut w := qt_worker()
	mut l := qt_loop(w, qt_c0)
	for fd in [0, 1, 2, 3, 5, 7] { // descriptors of the C runtime, by their numbers
		l.watch_fd(fd, .readable, qt_cont, unsafe { nil })
		assert l.last_watched == -1, 'a watch on descriptor ${fd} was taken'
	}
	// The port is a handle, and so a multiple of 4, but no socket.
	l.watch_fd(int(u64(w.port)), .readable, qt_cont, unsafe { nil })
	assert l.last_watched == -1
	assert w.free_ops.len == w.all_ops.len
	// Nor is a socket that is closed.
	r, _ := qt_pipe()
	C.close(r)
	l.watch_fd(r, .readable, qt_cont, unsafe { nil })
	assert l.last_watched == -1
}

// A handler's call: a fd of the request's own, then a fd that is none. The
// first watch is the call's watch still, so the request parks on it (or, if
// the handler does not suspend, it is ended as any watch its request does not
// park on). It is not left armed in a slot nobody answers for.
fn test_no_fd_after_a_handlers_watch_keeps_that_watch() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	mut l := qt_loop(w, qt_c0)
	l.watch_fd(r, .readable, qt_cont, unsafe { nil })
	l.watch_fd(-1, .readable, qt_cont, unsafe { nil })
	assert l.last_watched == r, 'the call lost its watch: last_watched ${l.last_watched}'
	assert qt_at(w, r).client_fd == qt_c0 && qt_at(w, r).armed()
	assert qt_open(r)
}

// qt_handler is the handler of that row: a fd of the request's own
// (QtRuns.own) with a deadline of its own, then a fd that is none with
// another deadline, and QtRuns.step.
fn qt_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	r := unsafe { qt_runs }
	event_loop.watch_fd_deadline(r.own, .readable, qt_cont, unsafe { nil }, 5000)
	event_loop.watch_fd_deadline(-1, .readable, qt_cont, unsafe { nil }, 50)
	return r.step
}

// qt_request serves one request on a new connection of w with qt_handler
// (drain_requests, the handler path), and returns what that said, the
// connection and the request's own fd.
fn qt_request(mut w WinWorker, step core.Step) (bool, int, int) {
	qt_reset()
	own, _ := qt_pipe()
	mut runs := unsafe { qt_runs }
	runs.own = own
	runs.step = step
	w.handler = qt_handler
	c := qt_conn(mut w, -1)
	mut cs := w.conns[win_slot(c)]
	cs.read_buf << 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
	return w.drain_requests(c, mut cs), c, own
}

// The row itself, through the handler path. The request parks on its own fd,
// with the deadline that watch asked for: the call on a fd that is none
// leaves the park's deadline alone too.
fn test_no_fd_after_a_handlers_watch_parks_on_that_watch() {
	mut w := qt_worker()
	alive, c, own := qt_request(mut w, .suspend)
	assert alive
	cs := w.conns[win_slot(c)]
	assert cs.awaiting_fd == own, 'the request is parked on ${cs.awaiting_fd}'
	assert qt_at(w, own).client_fd == c && qt_at(w, own).armed()
	assert cs.park_timer >= 0, 'the park has no deadline'
	left := i64(w.timers[cs.park_timer].at) - i64(time.sys_mono_now())
	assert left > 4_000_000_000 && left <= 5_000_000_000, "the park's deadline is not its watch's: ${left} ns from now"
}

// The same call from a handler that does not suspend: the watch is ended as
// any watch its request does not park on, and its fd closed.
fn test_no_fd_after_a_handlers_watch_then_done_ends_that_watch() {
	mut w := qt_worker()
	alive, c, own := qt_request(mut w, .done)
	assert alive
	cs := w.conns[win_slot(c)]
	assert cs.awaiting_fd == -1 && cs.park_timer == -1
	assert qt_at(w, own).client_fd == win_watch_free, 'the watch of a request that is over is still there'
	assert !qt_open(own)
}

// A tombstone's run that watches its fd again, then a fd that is none, and
// suspends: it stays the head there, its fd armed for the rest of its reply.
fn test_no_fd_after_a_tombstones_rearm_keeps_its_place() {
	qt_reset()
	mut w := qt_worker()
	r, wr := qt_pipe()
	mut a := qt_loop(w, qt_c0)
	a.watch_fd_persistent(r, .readable, qt_no_fd, voidptr(u64(1)))
	mut b := qt_loop(w, qt_c1)
	b.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(2)))
	w.drop_watch(r, qt_c0) // its client left
	assert qt_at(w, r).client_fd == win_watch_orphaned
	qt_send(wr)
	qt_serve(mut w, r)
	assert qt_at(w, r).client_fd == win_watch_orphaned, 'the tombstone gave its place away: ${qt_at(w, r).client_fd}'
	assert qt_at(w, r).udata == voidptr(u64(1)) && qt_at(w, r).armed()
	assert qt_queue(w, r) == [qt_c1]
	assert qt_runs.order == [1]
}

// A clientless watch's run that watches its fd again, then a fd that is none,
// and suspends: it keeps its watch.
fn test_no_fd_after_a_clientless_rearm_keeps_the_watch() {
	qt_reset()
	mut w := qt_worker()
	r, wr := qt_pipe()
	mut bg := qt_loop(w, -1)
	bg.watch_fd(r, .readable, qt_no_fd, voidptr(u64(1)))
	qt_send(wr)
	qt_serve(mut w, r)
	assert qt_at(w, r).client_fd == win_watch_background, 'the clientless watch is gone: ${qt_at(w, r).client_fd}'
	assert qt_at(w, r).armed() && qt_open(r)
	assert qt_runs.order == [1]
}

// qt_closed_rewatch closes its fd and watches the number again, which the
// kernel refuses.
fn qt_closed_rewatch(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut r := unsafe { qt_runs }
	r.order << int(u64(watch_payload))
	C.close(ready_fd)
	event_loop.watch_fd(ready_fd, .readable, qt_closed_rewatch, watch_payload)
	return .suspend
}

// A clientless head whose watch on its fd is refused gives its place to the
// next waiter once: that one runs, and so does the one behind it.
fn test_background_head_whose_rewatch_is_refused_gives_its_place_once() {
	qt_reset()
	mut w := qt_worker()
	r, wr := qt_pipe()
	mut head := qt_loop(w, -1)
	head.watch_fd(r, .readable, qt_closed_rewatch, voidptr(u64(0)))
	for i in 1 .. 3 {
		mut l := qt_loop(w, -1)
		l.watch_fd(r, .readable, qt_cont, voidptr(u64(i)))
	}
	assert qt_at(w, r).client_fd == win_watch_background
	assert qt_queue(w, r) == [win_watch_background, win_watch_background]
	qt_send(wr)
	qt_serve(mut w, r)
	assert qt_runs.order == [0, 1, 2], 'a waiter lost its place without running: ${qt_runs.order}'
	assert qt_at(w, r).client_fd == win_watch_free
}

// Whether a fd is its request's or its caller's is what the last watch of a
// lone head says: a head that watches its number again with a plain watch_fd
// (its continuation closed the pooled fd, and a fd of its own got the number)
// has a request-owned fd, which is closed when its client leaves. The mark is
// sticky only while others wait on the fd.
fn test_lone_head_watching_again_takes_the_new_watchs_ownership() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	mut l := qt_loop(w, qt_c0)
	l.watch_fd_persistent(r, .readable, qt_cont, unsafe { nil })
	assert qt_at(w, r).persistent
	mut l2 := qt_loop(w, qt_c0)
	l2.watch_fd(r, .readable, qt_cont, unsafe { nil })
	assert !qt_at(w, r).persistent
	w.drop_watch(r, qt_c0)
	assert qt_at(w, r).client_fd == win_watch_free && !qt_open(r)
	// With a waiter behind it the fd stays caller-owned, whatever the head's
	// next watch says.
	r2, _ := qt_pipe()
	mut a := qt_loop(w, qt_c0)
	a.watch_fd_persistent(r2, .readable, qt_cont, unsafe { nil })
	mut b := qt_loop(w, qt_c1)
	b.watch_fd_persistent(r2, .readable, qt_cont, unsafe { nil })
	mut a2 := qt_loop(w, qt_c0)
	a2.watch_fd(r2, .readable, qt_cont, unsafe { nil })
	assert qt_at(w, r2).persistent && qt_queue(w, r2) == [qt_c1]
}

// A waiter whose client goes keeps its place as a tombstone: the head of a
// caller-owned fd, the head of any fd others wait on, a waiter behind the
// head. The fd stays open. Only a request-owned fd nobody else waits on is
// closed, and the report that close brings changes nothing.
fn test_drop_watch_keeps_the_place() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	for i, client in [qt_c0, qt_c1, qt_c2] {
		mut l := qt_loop(w, client)
		l.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(i)))
	}
	w.drop_watch(r, qt_c1) // behind the head
	assert qt_at(w, r).client_fd == qt_c0
	assert qt_queue(w, r) == [win_watch_orphaned, qt_c2]
	assert qt_at(w, r).queue[0].udata == voidptr(u64(1))
	w.drop_watch(r, qt_c0) // the head
	assert qt_at(w, r).client_fd == win_watch_orphaned
	assert qt_queue(w, r) == [win_watch_orphaned, qt_c2]
	assert qt_open(r)
	// A tombstone is nobody's: a new connection with a dead one's number
	// neither finds its slot nor ends it.
	assert w.queued_slot(r, qt_c1) == -1
	w.drop_watch(r, qt_c1)
	assert qt_queue(w, r) == [win_watch_orphaned, qt_c2]
	// Request-owned (watch_fd), with a waiter behind: kept open for it.
	r2, _ := qt_pipe()
	mut a := qt_loop(w, qt_c0)
	a.watch_fd(r2, .readable, qt_cont, unsafe { nil })
	mut b := qt_loop(w, qt_c1)
	b.watch_fd(r2, .readable, qt_cont, unsafe { nil })
	w.drop_watch(r2, qt_c0)
	assert qt_at(w, r2).client_fd == win_watch_orphaned && qt_open(r2)
	// Request-owned and alone: closed, and the fd is free.
	r3, _ := qt_pipe()
	a.watch_fd(r3, .readable, qt_cont, unsafe { nil })
	w.drop_watch(r3, qt_c0)
	assert qt_at(w, r3).client_fd == win_watch_free && !qt_open(r3)
	assert unsafe { qt_wait(mut w) == nil }
	assert !qt_at(w, r3).gone && w.free_ops.len == 1
}

// One report serves the queue: each waiter that finishes gives its place to
// the next, which runs too, until one watches the fd again or nobody is left.
// Tombstones here (their runs need no connection), told so.
fn test_one_event_serves_the_queue() {
	qt_reset()
	mut w := qt_worker()
	r, wr := qt_pipe()
	for i, client in [qt_c0, qt_c1, qt_c2, qt_c3] {
		mut l := qt_loop(w, client)
		l.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(i)))
		w.drop_watch(r, client) // its client left
	}
	assert qt_at(w, r).client_fd == win_watch_orphaned
	assert qt_queue(w, r) == [win_watch_orphaned, win_watch_orphaned, win_watch_orphaned]
	mut rr := unsafe { qt_runs }
	rr.rearm = 2 // the third one's reply is not there yet
	qt_send(wr)
	qt_serve(mut w, r)
	assert qt_runs.order == [0, 1, 2]
	assert qt_runs.reason == [core.WakeReason.orphaned, .orphaned, .orphaned]
	// The third stays the head, armed again; the fourth waits behind it.
	assert qt_at(w, r).client_fd == win_watch_orphaned && qt_at(w, r).udata == voidptr(u64(2))
	assert qt_at(w, r).armed()
	assert qt_queue(w, r) == [win_watch_orphaned]
	assert w.drain_fd == -1 && w.run_src == -1
	// The next report: the third finishes, and the fourth with it.
	rr.rearm = -1
	mut op := unsafe { qt_wait(mut w) }
	assert unsafe { op != nil }
	w.on_watch_event(mut op)
	assert qt_runs.order == [0, 1, 2, 2, 3]
	assert qt_at(w, r).client_fd == win_watch_free && qt_at(w, r).queue.len == 0
	// A report of a poll that is over changes nothing.
	w.on_watch_event(mut op)
	assert qt_runs.order.len == 5
}

// A tombstone that suspends without watching anything keeps waiting, as on
// epoll, where its fd stays registered: it stays the head and the fd is armed
// again, so the reply still due is not the next waiter's. Unless the fd
// failed (nothing more can come, and arming it again would spin) or its step
// to another fd was refused.
fn test_tombstone_suspending_without_a_watch_keeps_its_place() {
	qt_reset()
	mut w := qt_worker()
	r, wr := qt_pipe()
	mut a := qt_loop(w, qt_c0)
	a.watch_fd_persistent(r, .readable, qt_not_yet, voidptr(u64(1)))
	mut b := qt_loop(w, qt_c1)
	b.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(2)))
	w.drop_watch(r, qt_c0)
	w.drop_watch(r, qt_c1)
	qt_send(wr)
	qt_serve(mut w, r)
	assert qt_runs.order == [1]
	assert qt_at(w, r).client_fd == win_watch_orphaned && qt_at(w, r).udata == voidptr(u64(1))
	assert qt_at(w, r).armed()
	assert qt_queue(w, r) == [win_watch_orphaned]
	// The byte is still there: the fd reports again, both finish.
	qt_serve(mut w, r)
	assert qt_runs.order == [1, 1, 2]
	assert qt_at(w, r).client_fd == win_watch_free
	// On a fd that failed, the same tombstone is dropped: here its peer is
	// gone, which the report says.
	qt_reset()
	r2, w2 := qt_pipe()
	a.watch_fd_persistent(r2, .readable, qt_not_yet, voidptr(u64(3)))
	w.drop_watch(r2, qt_c0)
	C.close(w2)
	qt_serve(mut w, r2)
	assert qt_runs.order == [3]
	assert qt_at(w, r2).client_fd == win_watch_free && !qt_at(w, r2).armed()
	// So is one whose step to another fd armed nothing: it read its reply
	// and tried to move on (#257), it does not wait here.
	qt_reset()
	r3, w3 := qt_pipe()
	a.watch_fd_persistent(r3, .readable, qt_bad_step, voidptr(u64(4)))
	w.drop_watch(r3, qt_c0)
	qt_send(w3)
	qt_serve(mut w, r3)
	assert qt_runs.order == [4]
	assert qt_at(w, r3).client_fd == win_watch_free && !qt_at(w, r3).armed()
}

// A poll that completed is over until its report is served. A watch that
// arrives in between finds it so, as it would if the app had closed the fd:
// what it reported tells the two apart, and the newcomer queues. In between is
// before the loop took the report off the port, or after (earlier in the same
// batch).
fn test_join_while_the_event_is_pending() {
	for taken in [false, true] {
		qt_reset()
		mut w := qt_worker()
		r, wr := qt_pipe()
		mut a := qt_loop(w, qt_c0)
		a.watch_fd_persistent(r, .readable, qt_cont, unsafe { nil })
		w.drop_watch(r, qt_c0)
		qt_send(wr)
		mut op := qt_at(w, r).poll
		if taken {
			assert unsafe { voidptr(qt_wait(mut w)) == voidptr(op) }
		} else {
			time.sleep(100 * time.millisecond) // it is in the port
		}
		// Interest and all: it is for its turn, and changes nothing here.
		mut l := qt_loop(w, qt_c1)
		l.watch_fd_persistent(r, .writable, qt_cont, voidptr(u64(1)))
		assert l.last_watched == r
		assert qt_at(w, r).client_fd == win_watch_orphaned
		assert qt_queue(w, r) == [qt_c1]
		assert voidptr(qt_at(w, r).poll) == voidptr(op) && w.all_ops.len == 1
		assert op.ov.Internal == 0 && w.early.len == if taken { 0 } else { 1 }
		w.drop_watch(r, qt_c1)
		if !taken {
			assert unsafe { voidptr(qt_wait(mut w)) == voidptr(op) }
		}
		w.on_watch_event(mut op)
		assert qt_runs.order == [0], 'taken off the port: ${taken}'
		qt_serve(mut w, r) // there is room
		assert qt_runs.order == [0, 1], 'taken off the port: ${taken}'
	}
}

// The app closed the fd under its waiters, and the number is a new socket's
// (vanilla#342): the next watch on the number finds the poll ended by the
// close, so the old waiters are retired (a parked connection is closed: nothing
// can resume it; a tombstone just goes) and the watch is a fresh one, the head.
// The report of the close is still in the port then, or the loop has served it.
fn test_join_on_a_closed_fd_retires_its_waiters() {
	testkit.one_cpu() // the number closed last goes to the next socket
	defer {
		testkit.all_cpus()
	}
	for served in [false, true] {
		mut w := qt_worker()
		r, wr := qt_pipe()
		parked := qt_conn(mut w, r)
		mut a := qt_loop(w, parked)
		a.watch_fd_persistent(r, .readable, qt_cont, unsafe { nil })
		mut b := qt_loop(w, qt_c1)
		b.watch_fd_persistent(r, .readable, qt_cont, unsafe { nil })
		w.drop_watch(r, qt_c1) // a tombstone behind the head
		C.close(r)
		if served {
			mut op := unsafe { qt_wait(mut w) }
			assert unsafe { op != nil } && op.poll.events & iocp.afd_local_close != 0
			w.on_watch_event(mut op)
			assert qt_at(w, r).gone && qt_at(w, r).client_fd == parked && !qt_at(w, r).armed()
			assert w.is_conn(parked), 'the close alone ended the park'
		}
		r2 := testkit.signal_fd_numbered(r)
		assert r2 == r, 'no new socket got the freed number'
		mut c := qt_loop(w, qt_c2)
		c.watch_fd(r2, .readable, qt_other, voidptr(u64(9)))
		assert c.last_watched == r2
		assert qt_at(w, r2).client_fd == qt_c2 && qt_at(w, r2).udata == voidptr(u64(9))
		assert qt_at(w, r2).queue.len == 0
		assert !qt_at(w, r2).persistent && qt_at(w, r2).armed() && !qt_at(w, r2).gone
		assert !w.is_conn(parked) && !qt_open(parked), 'the request parked on the closed fd was left parked'
		C.close(r2)
		C.close(wr)
	}
}

// The server stops in the very batch in which a watch had the worker take
// what else was in the port (take_early): the operations of those completions
// are the worker's again, and stop() does not wait for what no longer comes.
fn test_stop_gets_back_what_was_taken_early() {
	mut w := qt_worker()
	r, wr := qt_pipe()
	conn, peer := qt_pipe()
	C.fcntl(conn, C.F_SETFL, C.O_NONBLOCK) // as an accepted one is
	associated := iocp.associate(w.port, conn, u64(conn))
	assert associated
	mut cs := w.conn_for(conn)
	w.arm_recv(conn, mut cs)
	mut a := qt_loop(w, qt_c0)
	a.watch_fd_persistent(r, .readable, qt_cont, unsafe { nil })
	w.drop_watch(r, qt_c0)
	qt_send(wr)
	C.close(peer) // ends the connection's receive
	time.sleep(100 * time.millisecond) // both are in the port
	w.take_early()
	assert w.early.len == 2 && w.free_ops.len == 0 && w.free_conns.len == 0
	sw := time.new_stopwatch()
	mut none_left := []iocp.Completion{}
	w.stop(mut none_left, true)
	assert w.free_ops.len == 1 && w.free_conns.len == 1
	assert sw.elapsed() < time.second, 'stop() waited for completions it already had'
	C.close(r)
	C.close(wr)
}

// What a tombstone's run may watch (register_orphan_watch): its own fd, as
// the head it is; another caller-owned fd, where it leaves one tombstone,
// behind whoever waits there, however often it watches it; a request-owned
// fd, which is never armed and is closed after the run. Never a number that
// is a connection of this worker.
fn test_tombstone_run_watches() {
	mut w := qt_worker()
	src, _ := qt_pipe()
	mut a := qt_loop(w, qt_c0)
	a.watch_fd_persistent(src, .readable, qt_cont, voidptr(u64(1)))
	mut q := qt_loop(w, qt_c1)
	q.watch_fd_persistent(src, .readable, qt_cont, voidptr(u64(2)))
	w.drop_watch(src, qt_c0)
	w.run_src = src // as run_orphan sets it
	w.orphan_step = -1
	mut run := qt_loop(w, win_watch_orphaned)
	// Its own fd: the head's re-arm.
	poll := voidptr(qt_at(w, src).poll)
	run.watch_fd_persistent(src, .readable, qt_other, voidptr(u64(5)))
	assert run.last_watched == src
	assert qt_at(w, src).client_fd == win_watch_orphaned && qt_at(w, src).udata == voidptr(u64(5))
	assert voidptr(qt_at(w, src).poll) != poll && qt_queue(w, src) == [qt_c1]
	// Another pooled fd, with a live head: one tombstone behind it.
	other, _ := qt_pipe()
	mut h := qt_loop(w, qt_c2)
	h.watch_fd_persistent(other, .readable, qt_cont, unsafe { nil })
	run.watch_fd_persistent(other, .readable, qt_other, voidptr(u64(6)))
	assert run.last_watched == other
	assert qt_queue(w, other) == [win_watch_orphaned]
	run.watch_fd_persistent(other, .readable, qt_other, voidptr(u64(7)))
	assert qt_queue(w, other) == [win_watch_orphaned]
	assert qt_at(w, other).queue[0].udata == voidptr(u64(7))
	assert qt_at(w, other).client_fd == qt_c2
	// A repeat with the other interest: for its turn, the poll is the head's.
	other_poll := voidptr(qt_at(w, other).poll)
	run.watch_fd_persistent(other, .writable, qt_other, voidptr(u64(8)))
	assert run.last_watched == other && qt_queue(w, other) == [win_watch_orphaned]
	assert qt_at(w, other).queue[0].udata == voidptr(u64(8)) && qt_at(w, other).queue[0].writable
	assert !qt_at(w, other).writable && voidptr(qt_at(w, other).poll) == other_poll
	// One where nobody waits: it is the head, and its repeat moves the poll.
	free, _ := qt_pipe()
	w.orphan_step = -1
	run.watch_fd_persistent(free, .readable, qt_other, voidptr(u64(9)))
	run.watch_fd_persistent(free, .writable, qt_other, voidptr(u64(9)))
	assert run.last_watched == free && qt_queue(w, free) == []
	assert qt_at(w, free).writable
	op := unsafe { qt_wait(mut w) } // a socket with room is writable at once
	assert unsafe { op != nil } && op.fd == free && op.poll.events & iocp.afd_send != 0
	// A request-owned fd: not armed, not recorded, closed after the run.
	timer, _ := qt_pipe()
	run.watch_fd(timer, .readable, qt_other, unsafe { nil })
	assert run.last_watched == timer
	assert qt_at(w, timer).client_fd == win_watch_free && !qt_at(w, timer).armed()
	assert w.orphan_fd == timer
	w.close_orphan_fd()
	assert !qt_open(timer) && w.orphan_fd == -1
	// A connection of this worker: refused, and never closed.
	conn := qt_conn(mut w, -1)
	run.watch_fd(conn, .readable, qt_other, unsafe { nil })
	assert run.last_watched == -1 && w.orphan_fd == -1
	run.watch_fd_persistent(conn, .writable, qt_other, unsafe { nil })
	assert run.last_watched == -1
	assert qt_at(w, conn).client_fd == win_watch_free && !qt_at(w, conn).armed()
	w.orphan_fd = conn
	w.close_orphan_fd()
	assert qt_open(conn)
	// Nor a fd others wait on.
	w.orphan_fd = other
	w.close_orphan_fd()
	assert qt_open(other)
}

// qt_send_much sends more than one event drops (win_discard_most), waits until it
// has arrived, but for what a receive in the kernel takes, and returns how much it
// is.
fn qt_send_much(client int, fd int, taken int) int {
	return qt_send_bytes(client, fd, win_discard_most + 10 * 1024, taken)
}

fn qt_send_bytes(client int, fd int, size int, taken int) int {
	data := []u8{len: size}
	room := i32(4 * size)
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVBUF, &room, u32(sizeof(i32)))
	mut sent := 0
	for sent < data.len {
		n := C.vanilla_send(client, unsafe { &data[sent] }, u64(data.len - sent), 0)
		assert n > 0
		sent += n
	}
	mut waiting := u32(0)
	for _ in 0 .. 5000 {
		assert C.ioctlsocket(fd, int(C.FIONREAD), &waiting) == 0
		if int(waiting) >= sent - taken {
			return sent
		}
		C.Sleep(1)
	}
	assert false, '${waiting} of ${sent} bytes have arrived'
	return sent
}

// What is read right before the close is one budget for all the connections that end
// in one pass (vanilla#272), whether their time is up or the worker ends: once it is
// used up, one gets no more than an event drops.
fn test_connections_that_end_together_share_the_last_read() {
	size := 2 * 1024 * 1024
	for at_end in [false, true] {
		mut w := qt_worker()
		w.life = &core.Counter{}
		mut fds := []int{}
		mut clients := []int{}
		for _ in 0 .. win_discard_last / size + 1 {
			mut sv := [2]i32{}
			assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
			fd, client := int(sv[0]), int(sv[1])
			socket.set_blocking(fd, false)
			assert iocp.associate(w.port, fd, u64(fd))
			mut cs := w.conn_for(fd)
			cs.close_after_flush = true
			w.staged_close(fd, mut cs)
			qt_send_bytes(client, fd, size, 0)
			fds << fd
			clients << client
		}
		// The end of the worker goes by the socket's number.
		last := C.dup(if at_end { fds.sorted().last() } else { fds.last() })
		assert last >= 0
		if at_end {
			mut none_left := []iocp.Completion{}
			w.stop(mut none_left, true)
		} else {
			w.now = time.sys_mono_now() + u64(core.staged_close_ms) * 1_000_000
			w.fire_timers()
		}
		assert !fds.any(w.is_conn(it))
		mut buf := []u8{len: size}
		mut left := 0
		for {
			n := C.vanilla_recv(last, buf.data, u64(buf.len), 0)
			if n <= 0 {
				break
			}
			left += n
		}
		assert left == size - win_discard_most, 'at_end=${at_end}: ${left} of ${size} bytes left'
		C.close(last)
		for client in clients {
			C.close(client)
		}
	}
}

// One event drops no more than win_discard_most of what a closing connection's
// client sent (vanilla#272): the rest waits for the next notice, behind the other
// connections.
fn test_one_event_drops_so_much_and_no_more() {
	mut w := qt_worker()
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	fd, client := int(sv[0]), int(sv[1])
	socket.set_blocking(fd, false)
	sent := qt_send_much(client, fd, 0)
	mut cs := w.conn_for(fd)
	assert win_discard_input(fd, mut cs, win_discard_most) == 2
	mut left := 0
	for {
		n := C.vanilla_recv(fd, cs.read_buf.data, u64(cs.read_buf.cap), 0)
		if n <= 0 {
			break
		}
		left += n
	}
	assert left == sent - win_discard_most, '${left} of ${sent} bytes left'
	assert win_discard_input(fd, mut cs, win_discard_most) == 1 // nothing there: the connection goes on
	C.close(client)
	C.Sleep(50)
	assert win_discard_input(fd, mut cs, win_discard_most) == 0 // the client's end
	C.close(fd)
}

// The staged close (vanilla#272) gives the buffers that grew back at once, also
// behind a receive that only tells of input (the kernel writes nothing then), and
// at its limit reads all that has arrived before it closes: unread, that would
// reset the connection.
fn test_a_staged_close_gives_buffers_back_and_reads_first() {
	mut w := qt_worker()
	w.life = &core.Counter{}
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	fd, client := int(sv[0]), int(sv[1])
	socket.set_blocking(fd, false)
	assert iocp.associate(w.port, fd, u64(fd))
	mut cs := w.conn_for(fd)
	first := cs.read_buf.cap
	cs.close_after_flush = true
	assert w.arm_recv(fd, mut cs) && cs.receiving == win_recv_notice
	cs.read_buf << []u8{len: 2 * first}
	w.staged_close(fd, mut cs)
	assert cs.close_timer == 0 && w.timers.len == 1
	assert cs.read_buf.cap == first, 'the read buffer has ${cs.read_buf.cap} bytes'
	mut b := u8(0)
	assert C.vanilla_recv(client, &b, 1, 0) == 0 // the server's side ended
	copy := C.dup(fd) // to look at what is left
	assert copy >= 0
	qt_send_much(client, fd, 0)
	w.now = w.timers[0].at - 1
	w.fire_timers()
	assert w.is_conn(fd), 'closed before its time'
	w.now++
	w.fire_timers()
	assert !w.is_conn(fd) && w.timers.len == 0
	assert C.vanilla_recv(copy, &b, 1, 0) < 0, 'closed with bytes unread'
	C.close(copy)
	C.close(client)
}

// Behind a receive that was in the kernel as the close began too: done, but not
// served yet, it has taken only what its buffer holds.
fn test_a_staged_close_reads_behind_a_real_receive() {
	mut w := qt_worker()
	w.life = &core.Counter{}
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	fd, client := int(sv[0]), int(sv[1])
	socket.set_blocking(fd, false)
	assert iocp.associate(w.port, fd, u64(fd))
	mut cs := w.conn_for(fd)
	assert w.arm_recv(fd, mut cs) && cs.receiving == win_recv_data
	cs.close_after_flush = true
	w.staged_close(fd, mut cs)
	copy := C.dup(fd) // to look at what is left
	assert copy >= 0
	qt_send_much(client, fd, cs.read_buf.cap)
	w.now = w.timers[0].at
	w.fire_timers()
	assert !w.is_conn(fd)
	mut b := u8(0)
	assert C.vanilla_recv(copy, &b, 1, 0) < 0, 'closed with bytes unread'
	C.close(copy)
	C.close(client)
}
