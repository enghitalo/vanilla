// vtest build: macos
module server

import core
import kqueue
import time

#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

fn C.pipe(fds &i32) int
fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.dup2(oldfd int, newfd int) int

// Unit tests for the kqueue worker's per-fd queue of waiters
// (watch_queue_darwin.c.v), on a real kqueue: who is the head, who queues
// behind it and in which order, what a re-arm changes, what becomes of a
// waiter whose client goes, how a fd closed under its waiters is told from
// one whose event is still to be served, and what a tombstone's run may
// watch. The epoll reactor's twin is
// backend_epoll/reactor_pipelining_test.v; requests resumed off a queue, end
// to end, are in tests/orphaned_run_test.v, tests/park_deadline_test.v,
// tests/stale_watch_slot_test.v and tests/pg_async_e2e_test.v.

// QtRuns is what the continuations below saw.
struct QtRuns {
mut:
	order  []int // the payload of each run, in order
	rearm  int = -1 // a run with this payload watches its fd again and suspends
	reason []core.WakeReason
	held   bool // qt_hold_clients ran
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

// qt_hold_clients keeps the made-up client numbers of these tests (100 to
// 111: connections the worker has no KqConn for) open for the whole file, so
// no pipe, socket or kqueue a test opens can get one, however many fds the
// tests leave open or the runner hands down. A watched fd with a client's
// number would be taken for that client's own socket.
fn qt_hold_clients() {
	mut runs := unsafe { qt_runs }
	if runs.held {
		return
	}
	runs.held = true
	r, _ := qt_pipe()
	for n in 100 .. 112 {
		if !qt_open(n) {
			assert C.dup2(r, n) == n
		}
	}
}

fn qt_worker() &KqWorker {
	qt_hold_clients()
	return &KqWorker{
		kq:       kqueue.create_kqueue_fd()
		conns:    []&KqConn{len: kq_table_min, init: unsafe { nil }}
		dead:     &KqConn{}
		inflight: &core.Counter{}
		active:   &core.Counter{}
	}
}

// qt_loop is the EventLoop of a call that serves connection client_fd (or a
// clientless one: -1, a tombstone's run: kq_watch_orphaned).
fn qt_loop(w &KqWorker, client_fd int) core.EventLoop {
	return core.EventLoop{
		client_fd: client_fd
		loop_fd:   w.kq
		reactor:   unsafe { voidptr(w) }
		register:  kqueue_async_register
	}
}

// qt_pipe is a pipe: its read end (what the tests watch) and its write end.
fn qt_pipe() (int, int) {
	mut fds := [2]i32{}
	assert C.pipe(&fds[0]) == 0
	return int(fds[0]), int(fds[1])
}

// qt_conn makes a connection of w: a real socket, parked on ext_fd.
fn qt_conn(mut w KqWorker, ext_fd int) int {
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	fd := int(sv[0])
	w.conns[fd] = &KqConn{
		awaiting_fd: ext_fd
	}
	return fd
}

fn qt_open(fd int) bool {
	return C.fcntl(fd, C.F_GETFD, 0) >= 0
}

fn qt_queue(w &KqWorker, fd int) []int {
	mut q := []int{}
	for s in w.watches[fd].queue {
		q << s.client_fd
	}
	return q
}

// qt_wait reads the events that are ready into the worker's batch, as its
// loop does, and returns how many.
fn qt_wait(mut w KqWorker, mut events [8]C.kevent) int {
	n := kqueue.wait_kqueue(w.kq, unsafe { &events[0] }, 8, 200)
	return n
}

// One waiter is the head, in the slot's own fields: no queue.
fn test_one_waiter_has_no_queue() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	mut a := qt_loop(w, 100)
	a.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(1)))
	assert a.last_watched == r
	assert w.watches[r].client_fd == 100
	assert w.watches[r].armed && w.watches[r].persistent
	assert w.watches[r].queue.len == 0
}

// Whoever watches a fd that has a head queues behind it, in arrival order,
// on the registration the fd has (its generation does not change).
fn test_later_waiters_queue_in_order() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	mut a := qt_loop(w, 100)
	a.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(1)))
	gen := w.watches[r].gen
	mut b := qt_loop(w, 101)
	b.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(2)))
	mut c := qt_loop(w, 102)
	c.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(3)))
	assert b.last_watched == r && c.last_watched == r
	assert w.watches[r].client_fd == 100
	assert qt_queue(w, r) == [101, 102]
	assert w.watches[r].queue[1].udata == voidptr(u64(3))
	assert w.watches[r].gen == gen
	// A clientless watch queues like any other.
	mut bg := qt_loop(w, -1)
	bg.watch_fd(r, .readable, qt_cont, voidptr(u64(4)))
	assert qt_queue(w, r) == [101, 102, kq_watch_background]
}

// The head watching its fd again (it wants more bytes) keeps its place and
// takes the new continuation: a new registration, never a second slot. So
// does a waiter behind the head (its park timed out and it keeps waiting).
fn test_rearm_keeps_the_place() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	mut a := qt_loop(w, 100)
	a.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(1)))
	mut b := qt_loop(w, 101)
	b.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(2)))
	gen := w.watches[r].gen
	a.watch_fd_persistent(r, .readable, qt_other, voidptr(u64(7)))
	assert w.watches[r].client_fd == 100 && w.watches[r].udata == voidptr(u64(7))
	assert w.watches[r].gen != gen && w.watches[r].armed
	assert qt_queue(w, r) == [101]
	b.watch_fd_persistent(r, .readable, qt_other, voidptr(u64(8)))
	assert qt_queue(w, r) == [101]
	assert w.watches[r].queue[0].udata == voidptr(u64(8))
	assert w.watches[r].client_fd == 100
}

// next_head: the waiter behind the head takes its place, in order, and the
// last one leaves the fd free.
fn test_next_head_promotes_in_order() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	for i in 0 .. 3 {
		mut l := qt_loop(w, 100 + i)
		l.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(i)))
	}
	w.next_head(r)
	assert w.watches[r].client_fd == 101 && w.watches[r].udata == voidptr(u64(1))
	assert qt_queue(w, r) == [102]
	w.next_head(r)
	assert w.watches[r].client_fd == 102 && w.watches[r].queue.len == 0
	w.next_head(r)
	assert w.watches[r].client_fd == kq_watch_free
}

// Promoting moves the waiters down in the buffer the queue has: nothing is
// allocated per promoted waiter, and the next burst fills the same buffer.
// (array.delete does that for a buffer no slice shares; one that reallocated
// would fail here.)
fn test_next_head_keeps_the_queue_buffer() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	for i in 0 .. 4 {
		mut l := qt_loop(w, 100 + i)
		l.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(i)))
	}
	buf := w.watches[r].queue.data
	cap := w.watches[r].queue.cap
	w.next_head(r)
	w.next_head(r)
	assert qt_queue(w, r) == [103]
	assert w.watches[r].queue.data == buf && w.watches[r].queue.cap == cap
	w.next_head(r)
	assert w.watches[r].client_fd == 103 && w.watches[r].queue.len == 0
	for i in 0 .. 2 {
		mut l := qt_loop(w, 110 + i)
		l.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(10 + i)))
	}
	assert qt_queue(w, r) == [110, 111]
	assert w.watches[r].queue.data == buf && w.watches[r].queue.cap == cap
}

// A watch for another caller (watch_fd_background) made by the continuation
// of a fd's head, on that fd's number. While the head's registration is in
// the kqueue the newcomer waits behind it. Once it has reported and nobody
// waits behind the head, the head is done with the fd (it closed it, and the
// number is a new file's, or it hands it over): the newcomer is a watch of
// its own, with a registration of its own.
fn test_watch_for_another_caller_from_the_heads_run() {
	mut w := qt_worker()
	r, wr := qt_pipe()
	c := qt_conn(mut w, r)
	mut l := qt_loop(w, c)
	l.watch_fd(r, .readable, qt_cont, voidptr(u64(1)))
	w.run_src = r
	mut bg := qt_loop(w, -1)
	bg.watch_fd(r, .readable, qt_cont, voidptr(u64(2)))
	assert bg.last_watched == r
	assert w.watches[r].client_fd == c && qt_queue(w, r) == [kq_watch_background]
	assert w.run_src == r
	w.run_src = -1

	r2, w2 := qt_pipe()
	c2 := qt_conn(mut w, r2)
	mut l2 := qt_loop(w, c2)
	l2.watch_fd(r2, .readable, qt_cont, voidptr(u64(3)))
	b := u8(`x`)
	assert C.write(w2, &b, 1) == 1
	mut events := [8]C.kevent{}
	assert qt_wait(mut w, mut events) == 1
	gen := w.watches[r2].gen
	// As on_watch_event leaves it for the head's run.
	w.watches[r2].armed = false
	w.run_src = r2
	mut bg2 := qt_loop(w, -1)
	bg2.watch_fd(r2, .readable, qt_cont, voidptr(u64(4)))
	assert bg2.last_watched == r2
	assert w.watches[r2].client_fd == kq_watch_background
	assert w.watches[r2].udata == voidptr(u64(4)) && w.watches[r2].queue.len == 0
	assert w.watches[r2].armed && w.watches[r2].gen != gen
	assert w.run_src == -1
	// The readiness is the new watch's own: its registration reports.
	assert qt_wait(mut w, mut events) == 1
	assert int(events[0].ident) == r2 && u64(events[0].udata) == w.watches[r2].gen
	_ = wr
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
	assert w.watches[r].client_fd == kq_watch_background && qt_queue(w, r) == [c]
	mut cs := w.conns[c]
	w.timing_out = true
	w.resume(c, mut cs, r, false)
	assert w.watches[r].client_fd == kq_watch_background
	assert w.watches[r].udata == voidptr(u64(1)), "the head lost its payload to the waiter's watch"
	assert qt_queue(w, r) == [kq_watch_orphaned, kq_watch_background]
	assert w.run_src == -1
}

// qt_no_fd is a continuation one of whose watches is on a fd that is none (a
// timer or a pipe that failed to open): it watches its own fd again (unless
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
// the fd again when it runs), and serves the fd's one event.
fn qt_serve_no_fd(mut w KqWorker) (int, int, int) {
	r, wr := qt_pipe()
	x := qt_conn(mut w, r)
	mut lx := qt_loop(w, x)
	lx.watch_fd_persistent(r, .readable, qt_no_fd, voidptr(u64(1)))
	y := qt_conn(mut w, r)
	mut ly := qt_loop(w, y)
	ly.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(2)))
	mut runs := unsafe { qt_runs }
	runs.rearm = 2
	b := u8(`x`)
	assert C.write(wr, &b, 1) == 1
	mut events := [8]C.kevent{}
	assert qt_wait(mut w, mut events) == 1
	w.on_watch_event(int(events[0].ident), u64(events[0].udata), false)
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
	assert w.watches[r].client_fd == x, 'the head lost its place: ${w.watches[r].client_fd}'
	assert w.watches[r].udata == voidptr(u64(1)) && w.watches[r].armed
	assert qt_queue(w, r) == [y]
	assert w.conns[x].awaiting_fd == r
	assert qt_runs.order == [1] // nobody else ran on its event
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
	assert w.watches[r].client_fd == y, 'the head that is done kept its place: ${w.watches[r].client_fd}'
	assert w.watches[r].udata == voidptr(u64(2))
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
	assert w.watches[r].client_fd == x, 'not a re-arm: the head is ${w.watches[r].client_fd}'
	assert w.watches[r].armed
	assert qt_queue(w, r) == [y], 'not a re-arm: the queue is ${qt_queue(w, r)}'
	assert w.conns[x].awaiting_fd == r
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
	assert w.watches[r].client_fd == y, 'the head whose step was refused kept its place'
	assert w.watches[r].udata == voidptr(u64(2)) && w.watches[r].armed
	assert qt_queue(w, r) == []
	assert qt_runs.order == [1, 2]
	assert w.queued_slot(r, x) == -1
	// X ends: it appended nothing, so its connection is closed already.
	assert !w.is_conn(x) && !qt_open(x), 'the head whose step was refused is still a connection'
}

// A handler's call: a fd of the request's own, then a fd that is none. The
// first watch is the call's watch still, so the request parks on it (or, if
// the handler does not suspend, it is ended as any watch its request does not
// park on). It is not left armed in a slot nobody answers for.
fn test_no_fd_after_a_handlers_watch_keeps_that_watch() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	mut l := qt_loop(w, 100)
	l.watch_fd(r, .readable, qt_cont, unsafe { nil })
	l.watch_fd(-1, .readable, qt_cont, unsafe { nil })
	assert l.last_watched == r, 'the call lost its watch: last_watched ${l.last_watched}'
	assert w.watches[r].client_fd == 100 && w.watches[r].armed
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
fn qt_request(mut w KqWorker, step core.Step) (bool, int, int) {
	qt_reset()
	own, _ := qt_pipe()
	mut runs := unsafe { qt_runs }
	runs.own = own
	runs.step = step
	w.handler = qt_handler
	c := qt_conn(mut w, -1)
	mut cs := w.conns[c]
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
	assert w.conns[c].awaiting_fd == own, 'the request is parked on ${w.conns[c].awaiting_fd}'
	assert w.watches[own].client_fd == c && w.watches[own].armed
	timer := w.conns[c].park_timer
	assert timer >= 0, 'the park has no deadline'
	left := i64(w.timers[timer].at) - i64(time.sys_mono_now())
	assert left > 4_000_000_000 && left <= 5_000_000_000, "the park's deadline is not its watch's: ${left} ns from now"
}

// The same call from a handler that does not suspend: the watch is ended as
// any watch its request does not park on, and its fd closed.
fn test_no_fd_after_a_handlers_watch_then_done_ends_that_watch() {
	mut w := qt_worker()
	alive, c, own := qt_request(mut w, .done)
	assert alive
	assert w.conns[c].awaiting_fd == -1 && w.conns[c].park_timer == -1
	assert w.watches[own].client_fd == kq_watch_free, 'the watch of a request that is over is still there'
	assert !qt_open(own)
}

// A tombstone's run that watches its fd again, then a fd that is none, and
// suspends: it stays the head there, its fd armed for the rest of its reply.
fn test_no_fd_after_a_tombstones_rearm_keeps_its_place() {
	qt_reset()
	mut w := qt_worker()
	r, wr := qt_pipe()
	mut a := qt_loop(w, 100)
	a.watch_fd_persistent(r, .readable, qt_no_fd, voidptr(u64(1)))
	mut b := qt_loop(w, 101)
	b.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(2)))
	w.drop_watch(r, 100) // its client left
	assert w.watches[r].client_fd == kq_watch_orphaned
	x := u8(`x`)
	assert C.write(wr, &x, 1) == 1
	mut events := [8]C.kevent{}
	assert qt_wait(mut w, mut events) == 1
	w.on_watch_event(int(events[0].ident), u64(events[0].udata), false)
	assert w.watches[r].client_fd == kq_watch_orphaned, 'the tombstone gave its place away: ${w.watches[r].client_fd}'
	assert w.watches[r].udata == voidptr(u64(1)) && w.watches[r].armed
	assert qt_queue(w, r) == [101]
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
	x := u8(`x`)
	assert C.write(wr, &x, 1) == 1
	mut events := [8]C.kevent{}
	assert qt_wait(mut w, mut events) == 1
	w.on_watch_event(int(events[0].ident), u64(events[0].udata), false)
	assert w.watches[r].client_fd == kq_watch_background, 'the clientless watch is gone: ${w.watches[r].client_fd}'
	assert w.watches[r].armed && qt_open(r)
	assert qt_runs.order == [1]
}

// qt_closed_rewatch closes its fd and watches the number again, which kqueue
// refuses.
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
	assert w.watches[r].client_fd == kq_watch_background
	assert qt_queue(w, r) == [kq_watch_background, kq_watch_background]
	x := u8(`x`)
	assert C.write(wr, &x, 1) == 1
	mut events := [8]C.kevent{}
	assert qt_wait(mut w, mut events) == 1
	w.on_watch_event(int(events[0].ident), u64(events[0].udata), false)
	assert qt_runs.order == [0, 1, 2], 'a waiter lost its place without running: ${qt_runs.order}'
	assert w.watches[r].client_fd == kq_watch_free
}

// Whether a fd is its request's or its caller's is what the last watch of a
// lone head says: a head that watches its number again with a plain watch_fd
// (its continuation closed the pooled fd, and a fd of its own got the number)
// has a request-owned fd, which is closed when its client leaves. The mark is
// sticky only while others wait on the fd.
fn test_lone_head_watching_again_takes_the_new_watchs_ownership() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	mut l := qt_loop(w, 100)
	l.watch_fd_persistent(r, .readable, qt_cont, unsafe { nil })
	assert w.watches[r].persistent
	mut l2 := qt_loop(w, 100)
	l2.watch_fd(r, .readable, qt_cont, unsafe { nil })
	assert !w.watches[r].persistent
	w.drop_watch(r, 100)
	assert w.watches[r].client_fd == kq_watch_free && !qt_open(r)
	// With a waiter behind it the fd stays caller-owned, whatever the head's
	// next watch says.
	r2, _ := qt_pipe()
	mut a := qt_loop(w, 100)
	a.watch_fd_persistent(r2, .readable, qt_cont, unsafe { nil })
	mut b := qt_loop(w, 101)
	b.watch_fd_persistent(r2, .readable, qt_cont, unsafe { nil })
	mut a2 := qt_loop(w, 100)
	a2.watch_fd(r2, .readable, qt_cont, unsafe { nil })
	assert w.watches[r2].persistent && qt_queue(w, r2) == [101]
}

// A waiter whose client goes keeps its place as a tombstone: the head of a
// caller-owned fd, the head of any fd others wait on, a waiter behind the
// head. The fd stays open. Only a request-owned fd nobody else waits on is
// closed.
fn test_drop_watch_keeps_the_place() {
	mut w := qt_worker()
	r, _ := qt_pipe()
	for i in 0 .. 3 {
		mut l := qt_loop(w, 100 + i)
		l.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(i)))
	}
	w.drop_watch(r, 101) // behind the head
	assert w.watches[r].client_fd == 100
	assert qt_queue(w, r) == [kq_watch_orphaned, 102]
	assert w.watches[r].queue[0].udata == voidptr(u64(1))
	w.drop_watch(r, 100) // the head
	assert w.watches[r].client_fd == kq_watch_orphaned
	assert qt_queue(w, r) == [kq_watch_orphaned, 102]
	assert qt_open(r)
	// A tombstone is nobody's: a new connection with a dead one's number
	// neither finds its slot nor ends it.
	assert w.queued_slot(r, 101) == -1
	w.drop_watch(r, 101)
	assert qt_queue(w, r) == [kq_watch_orphaned, 102]
	// Request-owned (watch_fd), with a waiter behind: kept open for it.
	r2, _ := qt_pipe()
	mut a := qt_loop(w, 100)
	a.watch_fd(r2, .readable, qt_cont, unsafe { nil })
	mut b := qt_loop(w, 101)
	b.watch_fd(r2, .readable, qt_cont, unsafe { nil })
	w.drop_watch(r2, 100)
	assert w.watches[r2].client_fd == kq_watch_orphaned && qt_open(r2)
	// Request-owned and alone: closed, and the fd is free.
	r3, _ := qt_pipe()
	a.watch_fd(r3, .readable, qt_cont, unsafe { nil })
	w.drop_watch(r3, 100)
	assert w.watches[r3].client_fd == kq_watch_free && !qt_open(r3)
}

// One event serves the queue: each waiter that finishes gives its place to
// the next, which runs too, until one watches the fd again or nobody is left.
// Tombstones here (their runs need no connection), told so.
fn test_one_event_serves_the_queue() {
	qt_reset()
	mut w := qt_worker()
	r, wr := qt_pipe()
	for i in 0 .. 4 {
		mut l := qt_loop(w, 100 + i)
		l.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(i)))
		w.drop_watch(r, 100 + i) // its client left
	}
	assert w.watches[r].client_fd == kq_watch_orphaned
	assert qt_queue(w, r) == [kq_watch_orphaned, kq_watch_orphaned, kq_watch_orphaned]
	mut rr := unsafe { qt_runs }
	rr.rearm = 2 // the third one's reply is not there yet
	b := u8(`x`)
	assert C.write(wr, &b, 1) == 1
	mut events := [8]C.kevent{}
	assert qt_wait(mut w, mut events) == 1
	w.on_watch_event(int(events[0].ident), u64(events[0].udata), false)
	assert qt_runs.order == [0, 1, 2]
	assert qt_runs.reason == [core.WakeReason.orphaned, .orphaned, .orphaned]
	// The third stays the head, armed again; the fourth waits behind it.
	assert w.watches[r].client_fd == kq_watch_orphaned && w.watches[r].udata == voidptr(u64(2))
	assert w.watches[r].armed
	assert qt_queue(w, r) == [kq_watch_orphaned]
	assert w.drain_fd == -1 && w.run_src == -1
	// The next event: the third finishes, and the fourth with it.
	rr.rearm = -1
	assert qt_wait(mut w, mut events) == 1
	w.on_watch_event(int(events[0].ident), u64(events[0].udata), false)
	assert qt_runs.order == [0, 1, 2, 2, 3]
	assert w.watches[r].client_fd == kq_watch_free && w.watches[r].queue.len == 0
	// An event of a registration that is over changes nothing.
	w.on_watch_event(r, u64(events[0].udata), false)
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
	mut a := qt_loop(w, 100)
	a.watch_fd_persistent(r, .readable, qt_not_yet, voidptr(u64(1)))
	mut b := qt_loop(w, 101)
	b.watch_fd_persistent(r, .readable, qt_cont, voidptr(u64(2)))
	w.drop_watch(r, 100)
	w.drop_watch(r, 101)
	x := u8(`x`)
	assert C.write(wr, &x, 1) == 1
	mut events := [8]C.kevent{}
	assert qt_wait(mut w, mut events) == 1
	gen := w.watches[r].gen
	w.on_watch_event(int(events[0].ident), u64(events[0].udata), false)
	assert qt_runs.order == [1]
	assert w.watches[r].client_fd == kq_watch_orphaned && w.watches[r].udata == voidptr(u64(1))
	assert w.watches[r].armed && w.watches[r].gen != gen
	assert qt_queue(w, r) == [kq_watch_orphaned]
	// The byte is still there: the fd reports again, both finish.
	assert qt_wait(mut w, mut events) == 1
	w.on_watch_event(int(events[0].ident), u64(events[0].udata), false)
	assert qt_runs.order == [1, 1, 2]
	assert w.watches[r].client_fd == kq_watch_free
	// On a fd that failed, the same tombstone is dropped.
	qt_reset()
	r2, _ := qt_pipe()
	a.watch_fd_persistent(r2, .readable, qt_not_yet, voidptr(u64(3)))
	w.drop_watch(r2, 100)
	w.watches[r2].armed = false // as on_watch_event leaves it for an event
	w.run_orphan(r2, true)
	assert qt_runs.order == [3]
	assert w.watches[r2].client_fd == kq_watch_free && !w.watches[r2].armed
	// So is one whose step to another fd armed nothing: it read its reply
	// and tried to move on (#257), it does not wait here.
	qt_reset()
	r3, _ := qt_pipe()
	a.watch_fd_persistent(r3, .readable, qt_bad_step, voidptr(u64(4)))
	w.drop_watch(r3, 100)
	w.watches[r3].armed = false
	w.run_orphan(r3, false)
	assert qt_runs.order == [4]
	assert w.watches[r3].client_fd == kq_watch_free && !w.watches[r3].armed
}

// A registration that reported stays in the kqueue, disabled. A watch that
// arrives before its event is served (earlier in the same batch) finds it, so the
// file is the same and the newcomer queues.
fn test_join_while_the_event_is_pending() {
	mut w := qt_worker()
	r, wr := qt_pipe()
	mut a := qt_loop(w, 100)
	a.watch_fd_persistent(r, .readable, qt_cont, unsafe { nil })
	b := u8(`x`)
	assert C.write(wr, &b, 1) == 1
	mut events := [8]C.kevent{}
	assert qt_wait(mut w, mut events) == 1 // read, not served yet
	mut l := qt_loop(w, 101)
	l.watch_fd_persistent(r, .readable, qt_cont, unsafe { nil })
	assert l.last_watched == r
	assert w.watches[r].client_fd == 100
	assert qt_queue(w, r) == [101]
}

// The app closed the fd under its waiters, and the number is a new file's
// (vanilla#342): the next watch on the number finds the registration gone
// and nothing pending, so the old waiters are retired (a parked connection
// is closed: nothing can resume it; a tombstone just goes) and the watch is
// a fresh one, the head.
fn test_join_on_a_closed_fd_retires_its_waiters() {
	mut w := qt_worker()
	r, wr := qt_pipe()
	parked := qt_conn(mut w, r)
	mut a := qt_loop(w, parked)
	a.watch_fd_persistent(r, .readable, qt_cont, unsafe { nil })
	mut b := qt_loop(w, 101)
	b.watch_fd_persistent(r, .readable, qt_cont, unsafe { nil })
	w.drop_watch(r, 101) // a tombstone behind the head
	C.close(r)
	C.close(wr)
	r2, _ := qt_pipe()
	assert r2 == r, 'the new pipe did not get the freed number'
	mut c := qt_loop(w, 102)
	c.watch_fd(r2, .readable, qt_other, voidptr(u64(9)))
	assert c.last_watched == r2
	assert w.watches[r2].client_fd == 102 && w.watches[r2].udata == voidptr(u64(9))
	assert w.watches[r2].queue.len == 0
	assert !w.watches[r2].persistent && w.watches[r2].armed
	assert !qt_open(parked), 'the request parked on the closed fd was left parked'
	assert w.is_dead(w.conns[parked])
}

// What a tombstone's run may watch (register_orphan_watch): its own fd, as
// the head it is; another caller-owned fd, where it leaves one tombstone,
// behind whoever waits there, however often it watches it; a request-owned
// fd, which is never armed and is closed after the run. Never a number that
// is a connection of this worker.
fn test_tombstone_run_watches() {
	mut w := qt_worker()
	src, _ := qt_pipe()
	mut a := qt_loop(w, 100)
	a.watch_fd_persistent(src, .readable, qt_cont, voidptr(u64(1)))
	mut q := qt_loop(w, 101)
	q.watch_fd_persistent(src, .readable, qt_cont, voidptr(u64(2)))
	w.drop_watch(src, 100)
	w.run_src = src // as run_orphan sets it
	w.orphan_step = -1
	mut run := qt_loop(w, kq_watch_orphaned)
	// Its own fd: the head's re-arm.
	gen := w.watches[src].gen
	run.watch_fd_persistent(src, .readable, qt_other, voidptr(u64(5)))
	assert run.last_watched == src
	assert w.watches[src].client_fd == kq_watch_orphaned && w.watches[src].udata == voidptr(u64(5))
	assert w.watches[src].gen != gen && qt_queue(w, src) == [101]
	// Another pooled fd (a socket), with a live head: one tombstone behind it.
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	other := int(sv[0])
	mut h := qt_loop(w, 102)
	h.watch_fd_persistent(other, .readable, qt_cont, unsafe { nil })
	run.watch_fd_persistent(other, .readable, qt_other, voidptr(u64(6)))
	assert run.last_watched == other
	assert qt_queue(w, other) == [kq_watch_orphaned]
	run.watch_fd_persistent(other, .readable, qt_other, voidptr(u64(7)))
	assert qt_queue(w, other) == [kq_watch_orphaned]
	assert w.watches[other].queue[0].udata == voidptr(u64(7))
	assert w.watches[other].client_fd == 102
	// A repeat with the other interest is what the tombstone waits for once its
	// turn comes: the fd's one registration is the head's.
	other_gen := w.watches[other].gen
	run.watch_fd_persistent(other, .writable, qt_other, voidptr(u64(8)))
	assert run.last_watched == other && qt_queue(w, other) == [kq_watch_orphaned]
	assert w.watches[other].queue[0].udata == voidptr(u64(8))
	assert w.watches[other].queue[0].writable
	assert w.watches[other].filter == kqueue.evfilt_read && w.watches[other].gen == other_gen
	mut events := [8]C.kevent{}
	assert qt_wait(mut w, mut events) == 0 // a socket with room would report .writable at once
	w.next_head(other) // armed: the registration is the new head's, for what that waits for
	assert w.watches[other].client_fd == kq_watch_orphaned && w.watches[other].gen != other_gen
	assert qt_wait(mut w, mut events) == 1
	assert int(events[0].ident) == other && events[0].filter == kqueue.evfilt_write
	assert u64(events[0].udata) == w.watches[other].gen
	// A request-owned fd: not armed, not recorded, closed after the run.
	timer, _ := qt_pipe()
	run.watch_fd(timer, .readable, qt_other, unsafe { nil })
	assert run.last_watched == timer
	assert w.watches[timer].client_fd == kq_watch_free && !w.watches[timer].armed
	assert w.orphan_fd == timer
	w.close_orphan_fd()
	assert !qt_open(timer) && w.orphan_fd == -1
	// A connection of this worker: refused, and never closed.
	conn := qt_conn(mut w, -1)
	run.watch_fd(conn, .readable, qt_other, unsafe { nil })
	assert run.last_watched == -1 && w.orphan_fd == -1
	run.watch_fd_persistent(conn, .writable, qt_other, unsafe { nil })
	assert run.last_watched == -1
	assert w.watches[conn].client_fd == kq_watch_free && !w.watches[conn].armed
	w.orphan_fd = conn
	w.close_orphan_fd()
	assert qt_open(conn)
	// Nor a fd others wait on.
	w.orphan_fd = other
	w.close_orphan_fd()
	assert qt_open(other)
}

// qt_socket is a socket of a pair, with room to write and nothing to read, and
// the other one.
fn qt_socket() (int, int) {
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	return int(sv[0]), int(sv[1])
}

// qt_serve waits for one event and serves it.
fn qt_serve(mut w KqWorker) {
	mut events := [8]C.kevent{}
	assert qt_wait(mut w, mut events) == 1
	w.on_watch_event(int(events[0].ident), u64(events[0].udata), events[0].flags & kqueue.ev_eof != 0)
}

// The one behind the head waits for something else (vanilla#445). It changes
// nothing while it is behind, does not run on the head's event, and has the fd
// armed for it once its turn comes. The head that watches the fd again for
// something else, still armed (its park timed out), changes it at once.
fn test_the_head_decides_the_interest() {
	qt_reset()
	mut w := qt_worker()
	fd, peer := qt_socket()
	mut a := qt_loop(w, 100)
	a.watch_fd_persistent(fd, .readable, qt_cont, voidptr(u64(1)))
	mut b := qt_loop(w, 101)
	b.watch_fd_persistent(fd, .writable, qt_cont, voidptr(u64(2)))
	w.drop_watch(fd, 100) // tombstones: their runs need no connection
	w.drop_watch(fd, 101)
	mut events := [8]C.kevent{}
	assert qt_wait(mut w, mut events) == 0, 'the one behind changed what the fd is watched for'
	x := u8(`x`)
	assert C.write(peer, &x, 1) == 1
	qt_serve(mut w)
	assert qt_runs.order == [1], 'the second one ran on the event of the first: ${qt_runs.order}'
	assert w.watches[fd].armed && w.watches[fd].filter == kqueue.evfilt_write
	qt_serve(mut w)
	assert qt_runs.order == [1, 2]
	assert w.watches[fd].client_fd == kq_watch_free

	mut c := qt_loop(w, 102)
	c.watch_fd_persistent(fd, .writable, qt_cont, voidptr(u64(3)))
	c.watch_fd_persistent(fd, .readable, qt_cont, voidptr(u64(3)))
	d := kqueue.wait_kqueue(w.kq, &events[0], 8, 0)
	for i in 0 .. d {
		assert u64(events[i].udata) != w.watches[fd].gen || events[i].filter == kqueue.evfilt_read
	}
}

// The socket of a connection is its own request's to watch. A watch on it for
// anyone else is refused, and changes nothing there, whether its request waits on
// it or not (vanilla#510): queued behind the request, it went when that watched
// its socket again.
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
		assert !own.watch_fd_background(c, .writable, qt_cont, voidptr(u64(2))), 'parked ${parked}: a clientless watch'
		for client in [-1, other] {
			mut l := qt_loop(w, client)
			l.watch_fd(c, .writable, qt_cont, voidptr(u64(3)))
			assert l.last_watched == -1, 'parked ${parked}: connection ${client} watches the socket of ${c}'
		}
		assert w.watches[c].client_fd == if parked { c } else { kq_watch_free }
		assert !w.watches[c].armed && w.watches[c].queue.len == 0
	}
	assert w.watches[c].udata == voidptr(u64(1))
	assert !w.conns[c].write_armed
	// Closed, its number may be another file's before the batch ends. That one is
	// anybody's to watch.
	mut cs := w.conns[c]
	w.close_conn(c, mut cs)
	r, _ := qt_pipe()
	if r != c {
		assert C.dup2(r, c) == c
	}
	for client in [-1, other] {
		mut l := qt_loop(w, client)
		l.watch_fd(c, .readable, qt_cont, voidptr(u64(4)))
		assert l.last_watched == c, 'connection ${client}: a file with the number of a closed connection'
	}
}

// kqueue does not take every fd for every interest: a kqueue is never writable.
// The one behind that asks for it finds out when its turn comes, told that the fd
// failed, and does not keep the others from theirs.
fn test_an_interest_that_kqueue_refuses() {
	qt_reset()
	mut w := qt_worker()
	fd := kqueue.create_kqueue_fd()
	assert kqueue.add_user_event(fd, 1, unsafe { nil }) == 0
	for i in 0 .. 3 {
		mut l := qt_loop(w, 100 + i)
		l.watch_fd_persistent(fd, if i == 1 { .writable } else { .readable }, qt_failed,
			voidptr(u64(i)))
		w.drop_watch(fd, 100 + i)
	}
	assert kqueue.trigger_user_event(fd, 1, unsafe { nil }) == 0
	qt_serve(mut w)
	assert qt_runs.order == [0, 101, 2], 'ran, 100 more if told of an error: ${qt_runs.order}'
	assert w.watches[fd].client_fd == kq_watch_free
}

// qt_failed notes its payload, 100 more if the fd failed.
fn qt_failed(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut r := unsafe { qt_runs }
	r.order << int(u64(watch_payload)) + if ready_fd_error { 100 } else { 0 }
	return .done
}

// qt_reopen_for_another closes its fd, whose number a new pipe gets, and gives
// that to a clientless watch (payload 9). QtRuns.own is then its write end.
fn qt_reopen_for_another(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut r := unsafe { qt_runs }
	r.order << int(u64(watch_payload))
	rd, wr := qt_pipe()
	assert C.dup2(rd, ready_fd) == ready_fd
	C.close(rd)
	r.own = wr
	event_loop.watch_fd_background(ready_fd, .readable, qt_cont, voidptr(u64(9)))
	return .done
}

// The head's run closes the fd that others wait on, and a new file gets the
// number (vanilla#461): a watch made there for another caller is that file's
// alone. The request parked behind the head is closed, and a tombstone goes:
// neither runs on the new file.
fn test_the_waiters_of_a_fd_closed_by_the_heads_run() {
	qt_reset()
	mut w := qt_worker()
	fd, peer := qt_pipe()
	head := qt_conn(mut w, fd)
	mut a := qt_loop(w, head)
	a.watch_fd_persistent(fd, .readable, qt_reopen_for_another, voidptr(u64(1)))
	parked := qt_conn(mut w, fd)
	mut b := qt_loop(w, parked)
	b.watch_fd_persistent(fd, .readable, qt_cont, voidptr(u64(2)))
	mut c := qt_loop(w, 102)
	c.watch_fd_persistent(fd, .readable, qt_cont, voidptr(u64(3)))
	w.drop_watch(fd, 102)
	x := u8(`x`)
	assert C.write(peer, &x, 1) == 1
	qt_serve(mut w)
	assert qt_runs.order == [1]
	assert w.watches[fd].client_fd == kq_watch_background && w.watches[fd].queue.len == 0, 'the new watch waits behind those of the closed file'
	assert w.watches[fd].armed && w.watches[fd].udata == voidptr(u64(9))
	assert !qt_open(parked), 'the request parked on the closed fd was left parked'
	assert C.write(qt_runs.own, &x, 1) == 1
	qt_serve(mut w)
	assert qt_runs.order == [1, 9]
}

// A fd whose last waiter is done stays in the kqueue, disabled: readable, it
// reports nothing, until it is watched again. When the worker ends it is taken
// out, open: what close_unseen finds there is a connection.
fn test_an_idle_fd_reports_nothing_and_is_out_when_the_worker_ends() {
	qt_reset()
	mut w := qt_worker()
	fd, peer := qt_pipe()
	for _ in 0 .. 2 {
		mut a := qt_loop(w, 100)
		a.watch_fd_persistent(fd, .readable, qt_cont, voidptr(u64(1)))
		w.drop_watch(fd, 100)
		x := u8(`x`)
		assert C.write(peer, &x, 1) == 1
		qt_serve(mut w)
		mut events := [8]C.kevent{}
		assert qt_wait(mut w, mut events) == 0, 'an idle fd reported'
	}
	assert qt_runs.order == [1, 1]
	w.stop()
	assert qt_open(fd)
	assert kqueue.change_fd_in_kqueue(w.kq, fd, kqueue.evfilt_read, 0, unsafe { nil }) < 0, 'an idle fd is left in the kqueue of a worker that ended'
}
