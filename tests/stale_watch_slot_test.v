// suite: one-at-a-time io_uring
// A watch slot that stays active after the app closed its fd must never get
// a later file's events (vanilla#342), on the epoll and on the kqueue worker.
// The epoll worker sends an event on a
// number with an active watch slot to that watch before anything else, and a
// slot can outlive its fd: a caller-owned watch whose park timed out becomes
// a tombstone once its continuation returns (retire_watch), and the requests
// queued on a pipelined fd keep their slots whoever closes it. The kernel
// then gives the number to the next file: a client the accept thread
// registers in this worker's epoll, or an fd a later request watches. Its
// events ran the old watch's continuation, with the new file as ready_fd: the
// client's request was never read (its edge-triggered EPOLLIN was spent
// there), and the new watch waited behind a continuation that consumed its
// readiness.
//
// Each case forces its interleaving, as late_detach_test.v does, with
// `workers: 1` so that every client lands on the worker that holds the slot:
//   * the issue's repro: a timed-out continuation close()s its caller-owned
//     fd and answers 504, and before it returns, the accept thread registers
//     a new client under the freed number (births off and on);
//   * a pipelined queue: the head closes the shared fd, and the tombstone
//     queued behind it waits on, until a client gets the number;
//   * a request parked on an fd that another request's handler closes;
//   * a later request watches a new fd that got the number;
//   * the guard (Reactor.waits_on): a queue's head closes the shared fd, opens
//     a new one that gets the number (a re-dial) and watches it, all in its
//     own run, then answers. That watch is the run's re-arm of the slot it
//     runs from, which must stay in place: drain_pipelined pops it after the
//     run. Retired there, the pop found an empty queue and the worker
//     panicked, and the request queued behind was closed;
//   * a continuation done with its fd closes it, opens a socket that gets the
//     number and hands that one to a clientless watch
//     (watch_fd_background: pg_async's CancelRequest), after a readiness,
//     after a park deadline, as a tombstone (#413), and as the last head of a
//     queue. The watch it runs from must
//     not keep the number: the new watch is a watch of its own, which waits
//     for its own file.
//   * a call that watches one fd, then another (#415): the first watch ends
//     with the call, whether the second is taken or the kernel refuses it.
//     Left armed, it ran against the next client on the connection's number,
//     which received the earlier client's response.
//   * the opposite (#440, epoll): a request parks on its own client's socket
//     while the batch holds an event of that client, collected before. The
//     event still has the accept thread's tag, but the slot is not an old one.
//     Retired, the request waited for good, and its connection with it.
// Every client must be served, the closed fd's continuations must never run
// again, and a request still parked on the closed fd is closed: nothing can
// resume it (except in the guard's case, where its slot stays as it was).
//
// Each case is a check_*(backend) function with a test_kqueue_* and a
// test_epoll_* wrapper. The fds the requests park on are testkit signal fds
// (an eventfd on Linux, one end of a socketpair on macOS: one number each),
// and "registered in the worker's event loop" is testkit.loop_has_fd.
module main

import core
import os
import server
import sync.stdatomic
import testkit
import time
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <fcntl.h>
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.close(fd int) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.socket(domain int, typ int, protocol int) int
fn C.connect(fd int, addr voidptr, len u32) int
fn C.vanilla_send(fd int, buf voidptr, n u64, flags int) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int
fn C.setsockopt(fd int, level int, opt int, val voidptr, len u32) int
fn C.shutdown(fd int, how int) int

const ok_resp = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok'
const closed_resp = 'HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: keep-alive\r\n\r\nclosed'
const again_resp = 'HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: keep-alive\r\n\r\nagain'
const late_resp = 'HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: keep-alive\r\n\r\nlate'
const kept_resp = 'HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: keep-alive\r\n\r\nkept'
const timeout_resp = 'HTTP/1.1 504 Gateway Timeout\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n'

// victims is how many clients a case can connect before one gets the freed
// number: more than the numbers the cases before it leave free.
const victims = 12

// Ss is the choreography between a test and the server's handlers and
// continuations. One case runs at a time.
struct Ss {
mut:
	hold      i64 // 1: the code that closes the fd waits until a client got its number
	freed     i64 = -1 // the number the app closed
	loop_fd   i64 = -1 // the worker's epoll fd
	go        i64 // the number is free: connect now
	reused    i64 // another file got the freed number: a client the accept thread registered, or /again's fd
	shared_fd i64 = -1 // /pipe, /park: the persistent fd the requests park on
	parks     i64 // requests parked on it
	behind    i64 // runs of the continuation queued behind /pipe's head, on the head's edge
	again_fd  i64 = -1 // /again: the new fd that got the freed number
	old_runs  i64 // runs of a closed fd's continuation after the close
	old_fd    i64 = -1 // the ready_fd of the last such run
	last_fd   i64 = -1 // client_fd of the last request answered ok_resp
	bg_runs   i64 // /give-*: runs of the clientless watch on the new fd
	bg_got    i64 = -2 // what its last run read there: 8 when the fd was ready, -9 on ready_fd_error
}

const ss = &Ss{}

// holds reports whether a client can be given a number while the code that
// closed it runs: not where the worker itself accepts.
fn holds(backend server.IOBackend) bool {
	$if linux {
		return backend != .io_uring
	}
	return true
}

fn ss_reset(hold bool) {
	mut p := unsafe { ss }
	stdatomic.store_i64(&p.hold, if hold { 1 } else { 0 })
	for f in [&p.go, &p.reused, &p.parks, &p.behind, &p.old_runs, &p.bg_runs] {
		stdatomic.store_i64(f, 0)
	}
	stdatomic.store_i64(&p.bg_got, -2)
	for f in [&p.freed, &p.loop_fd, &p.shared_fd, &p.again_fd, &p.old_fd, &p.last_fd] {
		stdatomic.store_i64(f, -1)
	}
}

fn freed() int {
	return int(stdatomic.load_i64(&ss.freed))
}

fn loop_fd() int {
	return int(stdatomic.load_i64(&ss.loop_fd))
}

fn reused() bool {
	return stdatomic.load_i64(&ss.reused) == 1
}

fn old_runs() int {
	return int(stdatomic.load_i64(&ss.old_runs))
}

// taken reports whether the accept thread gave number n to a client and
// registered it in the worker's event loop ep. The fcntl comes first: reading
// /proc opens a file, which would take n while it is free. An io_uring worker
// has no such loop (ep is -1), and accepts itself: there n is a client's once it
// is a socket.
fn taken(n int, ep int) bool {
	if C.fcntl(n, C.F_GETFD, 0) < 0 {
		return false
	}
	if ep < 0 {
		return (os.readlink('/proc/self/fd/${n}') or { '' }).starts_with('socket:')
	}
	return testkit.loop_has_fd(ep, n)
}

// closed_fd runs where the app closes fd n: it lets the test connect clients
// and, with ss.hold set, returns only once the accept thread has registered
// one of them under n in this worker's epoll.
fn closed_fd(n int, ep int) {
	mut p := unsafe { ss }
	stdatomic.store_i64(&p.freed, n)
	stdatomic.store_i64(&p.loop_fd, ep)
	stdatomic.store_i64(&p.go, 1)
	if stdatomic.load_i64(&p.hold) == 0 {
		return
	}
	// The monotonic clock: time.now()'s first call opens /etc/localtime, an
	// fd that could take the freed number.
	deadline := time.sys_mono_now() + 5_000_000_000
	for time.sys_mono_now() < deadline {
		if taken(n, ep) {
			stdatomic.store_i64(&p.reused, 1)
			return
		}
	}
}

// old_run records a run of a closed fd's continuation: only a later file's
// readiness can wake it.
fn old_run(ready_fd int) {
	mut p := unsafe { ss }
	stdatomic.add_i64(&p.old_runs, 1)
	stdatomic.store_i64(&p.old_fd, ready_fd)
}

fn drain(fd int) int {
	return testkit.signal_fd_drain(fd)
}

fn handle(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if req.len > 9 && req[5] == `p` && req[6] == `o` { // GET /pooled
		// A pooled connection that never answers (a signal fd nobody fires),
		// parked on with a deadline.
		pooled := testkit.signal_fd(false)
		event_loop.watch_fd_persistent_deadline(pooled, .readable, on_pooled, unsafe { nil },
			20)
		return .suspend
	}
	if req.len > 9 && (req[5] == `p` || req[5] == `r`) { // GET /pipe, /park, /reopen: park on the shared fd
		mut p := unsafe { ss }
		mut shared := int(stdatomic.load_i64(&ss.shared_fd))
		if shared < 0 {
			shared = testkit.signal_fd(false)
			stdatomic.store_i64(&p.shared_fd, shared)
		}
		parks := stdatomic.load_i64(&ss.parks)
		cont := if req[5] == `r` && parks == 0 {
			core.WakeFn(head_reopen)
		} else if req[5] == `r` {
			core.WakeFn(kept)
		} else if req[6] == `i` && parks == 0 {
			core.WakeFn(head_close)
		} else if req[6] == `i` {
			core.WakeFn(behind)
		} else {
			core.WakeFn(parked)
		}
		event_loop.watch_fd_persistent(shared, .readable, cont, unsafe { nil })
		stdatomic.store_i64(&p.parks, parks + 1)
		return .suspend
	}
	if req.len > 9 && req[5] == `t` { // GET /two, /two-bad: two watches from one call
		fd := testkit.signal_fd(false)
		event_loop.watch_fd(fd, .readable, parked, unsafe { nil })
		mut p := unsafe { ss }
		stdatomic.store_i64(&p.shared_fd, fd)
		// The second one: a fd of the request's own, or a number nothing has
		// open, which the kernel refuses (EBADF).
		event_loop.watch_fd(if req[8] == `-` { 900 } else { testkit.signal_fd(false) }, .readable,
			on_again, unsafe { nil })
		stdatomic.store_i64(&p.loop_fd, event_loop.loop_fd)
		stdatomic.store_i64(&p.freed, client_fd)
		stdatomic.store_i64(&p.parks, 1)
		return .suspend
	}
	if req.len > 12 && req[5] == `g` && req[10] == `q` { // GET /give-queue
		// Two requests on one pooled fd: the first answers its reply, the second
		// gives the fd up on the same edge, as the only slot left in the queue.
		mut p := unsafe { ss }
		parks := stdatomic.load_i64(&ss.parks)
		if parks == 0 {
			stdatomic.store_i64(&p.shared_fd, testkit.signal_fd(false))
		}
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&ss.shared_fd)), .readable, if parks == 0 {
			core.WakeFn(answer_first)
		} else {
			core.WakeFn(give_up)
		}, unsafe { nil })
		stdatomic.store_i64(&p.parks, parks + 1)
		return .suspend
	}
	if req.len > 12 && req[5] == `g` { // GET /give-ready, /give-late, /give-pool, /give-swap
		// A fd of the request's own, or a pooled one (a payload marks it),
		// that its continuation gives up.
		fd := testkit.signal_fd(false)
		mut p := unsafe { ss }
		stdatomic.store_i64(&p.shared_fd, fd)
		if req[10] == `r` {
			event_loop.watch_fd(fd, .readable, give_up, unsafe { nil })
		} else if req[10] == `l` {
			event_loop.watch_fd_deadline(fd, .readable, give_up, unsafe { nil }, 20)
		} else if req[10] == `s` {
			event_loop.watch_fd_persistent(fd, .readable, swap, unsafe { nil })
		} else {
			event_loop.watch_fd_persistent_deadline(fd, .readable, give_up, voidptr(ss),
				20)
		}
		stdatomic.store_i64(&p.parks, 1)
		return .suspend
	}
	if req.len > 9 && req[5] == `b` { // GET /busy: hold the worker
		mut p := unsafe { ss }
		stdatomic.store_i64(&p.go, 1)
		deadline := time.sys_mono_now() + 5_000_000_000
		for stdatomic.load_i64(&ss.hold) == 1 && time.sys_mono_now() < deadline {
			time.sleep(time.millisecond)
		}
		core.append_str(mut out, ok_resp)
		return .done
	}
	if req.len > 9 && req[5] == `o` { // GET /own: answer once the client's socket takes bytes
		event_loop.watch_fd(client_fd, .writable, on_room, unsafe { nil })
		return .suspend
	}
	if req.len > 9 && req[5] == `k` { // GET /kill: close the shared fd under its parked request
		C.close(int(stdatomic.load_i64(&ss.shared_fd)))
		closed_fd(int(stdatomic.load_i64(&ss.shared_fd)), event_loop.loop_fd)
		core.append_str(mut out, closed_resp)
		return .done
	}
	if req.len > 9 && req[5] == `a` { // GET /again: watch a new fd under the freed number
		fd := fd_numbered(freed())
		if fd < 0 {
			core.append_str(mut out, ok_resp) // the number is taken: the test reports it
			return .done
		}
		event_loop.watch_fd(fd, .readable, on_again, unsafe { nil })
		mut p := unsafe { ss }
		stdatomic.store_i64(&p.reused, 1)
		stdatomic.store_i64(&p.again_fd, fd)
		return .suspend
	}
	mut p := unsafe { ss }
	stdatomic.store_i64(&p.last_fd, client_fd)
	core.append_str(mut out, ok_resp)
	return .done
}

// fd_numbered makes a signal fd numbered n, which must be free; -1 when n
// is not reached.
fn fd_numbered(n int) int {
	return testkit.signal_fd_numbered(n)
}

// on_pooled gives up on its pooled connection when its park times out: it
// close()s it, where EventLoop.timed_out's doc says shutdown(2), and answers
// 504. The watch then becomes a tombstone (retire_watch) and its slot stays
// active.
fn on_pooled(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if event_loop.timed_out() {
		C.close(ready_fd)
		closed_fd(ready_fd, event_loop.loop_fd)
		core.append_str(mut out, timeout_resp)
		return .done
	}
	// The tombstone's run: its fd is closed, so this is another file's
	// readiness, consumed as a pooled connection's reply would be.
	old_run(ready_fd)
	drain(ready_fd)
	return .done
}

// head_close is the head of the queue on the shared fd: it consumes its
// reply, closes the connection and answers.
fn head_close(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	drain(ready_fd)
	C.close(ready_fd)
	closed_fd(ready_fd, event_loop.loop_fd)
	core.append_str(mut out, closed_resp)
	return .done
}

// behind is queued behind head_close; its client left, so it runs as a
// tombstone. On the head's edge, its reply is not there: it waits on. Any
// later run is on another file.
fn behind(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut p := unsafe { ss }
	if stdatomic.load_i64(&ss.behind) > 0 {
		old_run(ready_fd)
		drain(ready_fd)
		return .done
	}
	stdatomic.store_i64(&p.behind, 1)
	event_loop.watch_fd_persistent(ready_fd, .readable, behind, unsafe { nil })
	return .suspend
}

// head_reopen is the head of the queue on the shared fd: it consumes its
// reply, closes the connection and opens a new one, which gets the same
// number (as a pool's re-dial would), and watches it. Then it answers after
// all: a .done after its watch, which drain_pipelined takes as a rejected
// park and pops (the watch's continuation, parked, must never run).
fn head_reopen(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	drain(ready_fd)
	C.close(ready_fd)
	fd := fd_numbered(ready_fd)
	if fd >= 0 {
		mut p := unsafe { ss }
		stdatomic.store_i64(&p.freed, fd)
		stdatomic.store_i64(&p.reused, 1)
		event_loop.watch_fd_persistent(fd, .readable, parked, unsafe { nil })
	}
	core.append_str(mut out, closed_resp)
	return .done
}

// kept is queued behind head_reopen, on the same number: it waits until the
// fd under that number is ready, then answers.
fn kept(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if drain(ready_fd) != 8 {
		event_loop.watch_fd_persistent(ready_fd, .readable, kept, unsafe { nil })
		return .suspend
	}
	core.append_str(mut out, kept_resp)
	return .done
}

// give_up is done with the fd it waited on: it closes it, opens a socket
// that gets the number (a cancel connection, a re-dial) and hands that one to
// a clientless watch, then answers. On its request's own fd it does so at
// once, ready or timed out. On a pooled fd (a payload) its timed-out run only
// answers 504, and the run that consumes the late reply, a tombstone's, does
// it. Any run after that is on the new file.
fn give_up(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if stdatomic.load_i64(&ss.again_fd) >= 0 {
		old_run(ready_fd)
		return .done
	}
	timed_out := event_loop.timed_out()
	if timed_out {
		core.append_str(mut out, timeout_resp)
		if watch_payload != unsafe { nil } {
			return .done // the reply is still due: a tombstone waits for it
		}
	} else {
		drain(ready_fd)
		core.append_str(mut out, closed_resp)
	}
	C.close(ready_fd)
	fd := fd_numbered(ready_fd)
	if fd >= 0 {
		if event_loop.watch_fd_background(fd, .readable, in_background, unsafe { nil }) {
			mut p := unsafe { ss }
			stdatomic.store_i64(&p.reused, 1)
			stdatomic.store_i64(&p.again_fd, fd)
		} else {
			C.close(fd)
		}
	}
	return .done
}

// answer_first is /give-queue's head: it takes its reply and answers. The
// request behind it then runs on the same edge.
fn answer_first(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	drain(ready_fd)
	core.append_str(mut out, late_resp)
	return .done
}

// swap is done with the pooled fd it waited on: it closes it, opens a fd of
// its request's own, which gets the number (a backoff timer, a pipe), and
// parks on that one with a plain watch_fd.
fn swap(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	drain(ready_fd)
	C.close(ready_fd)
	fd := fd_numbered(ready_fd)
	if fd < 0 {
		core.append_str(mut out, ok_resp) // the number is taken: the test reports it
		return .done
	}
	event_loop.watch_fd(fd, .readable, on_again, unsafe { nil })
	mut p := unsafe { ss }
	stdatomic.store_i64(&p.reused, 1)
	stdatomic.store_i64(&p.again_fd, fd)
	return .suspend
}

// in_background is the clientless watch on the fd give_up opened: it runs
// once, when that fd is ready. Its .done has the runtime close the fd.
fn in_background(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut p := unsafe { ss }
	stdatomic.store_i64(&p.bg_got, if ready_fd_error { -9 } else { drain(ready_fd) })
	stdatomic.add_i64(&p.bg_runs, 1)
	return .done
}

// parked is a live request's continuation on the shared fd that /kill
// closes: any run of it comes after the close.
fn parked(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	old_run(ready_fd)
	drain(ready_fd)
	core.append_str(mut out, late_resp)
	return .done
}

// on_again waits for its own fd's readiness, re-arming while there is none.
fn on_again(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if drain(ready_fd) != 8 {
		event_loop.watch_fd(ready_fd, .readable, on_again, unsafe { nil })
		return .suspend
	}
	C.close(ready_fd)
	core.append_str(mut out, again_resp)
	return .done
}

// on_room answers a request parked on its client's socket.
fn on_room(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	core.append_str(mut out, kept_resp)
	return .done
}

fn tcp_socket() int {
	fd := C.socket(C.AF_INET, C.SOCK_STREAM, 0)
	C.fcntl(fd, C.F_SETFD, C.FD_CLOEXEC)
	mut t := [2]i64{}
	t[0] = 3 // SO_RCVTIMEO: 3 s, where a response takes milliseconds
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVTIMEO, voidptr(&t[0]), 16)
	return fd
}

fn tcp_sockets(n int) []int {
	mut socks := []int{cap: n}
	for _ in 0 .. n {
		socks << tcp_socket()
	}
	return socks
}

fn close_all(socks []int) {
	for s in socks {
		C.close(s)
	}
}

fn tcp_connect(fd int, port int) {
	mut a := [16]u8{}
	$if macos {
		a[0] = 16 // sin_len
		a[1] = u8(C.AF_INET)
	} $else {
		unsafe {
			*(&u16(&a[0])) = u16(C.AF_INET)
		}
	}
	a[2] = u8(port >> 8)
	a[3] = u8(port & 0xff)
	a[4] = 127
	a[7] = 1
	if C.connect(fd, voidptr(&a[0]), 16) != 0 {
		panic('connect failed')
	}
}

fn send_str(fd int, s string) {
	C.vanilla_send(fd, s.str, u64(s.len), 0)
}

// read_until reads until `want` bytes arrived, the peer closes, or 3 s pass.
fn read_until(fd int, want int) string {
	mut buf := []u8{len: 4096}
	mut got := 0
	// A socket call with SO_RCVTIMEO is not restarted after a signal (the GC's
	// stop-the-world ones): retry on EINTR, up to the overall 3 s.
	deadline := time.sys_mono_now() + 3_000_000_000
	for got < want && time.sys_mono_now() < deadline {
		n := C.vanilla_recv(fd, unsafe { &buf[got] }, u64(buf.len - got), 0)
		if n < 0 && C.errno == C.EINTR {
			continue
		}
		if n <= 0 {
			break
		}
		got += n
	}
	return buf[..got].bytestr()
}

// wait_eof reports whether the peer closed fd within 3 s, with nothing sent
// before.
fn wait_eof(fd int) bool {
	mut b := [1]u8{}
	deadline := time.sys_mono_now() + 3_000_000_000
	for time.sys_mono_now() < deadline {
		n := C.vanilla_recv(fd, &b[0], 1, 0)
		if n == 0 {
			return true
		}
		if n < 0 && C.errno == C.EINTR {
			continue
		}
		return false
	}
	return false
}

fn wait_for(field &i64, want i64) bool {
	deadline := time.sys_mono_now() + 5_000_000_000
	for time.sys_mono_now() < deadline {
		if stdatomic.load_i64(field) >= want {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

// connect_until_reused connects the clients in socks one at a time, each
// sending GET /, until the freed number went to one of them: as the code
// that closed it saw (ss.hold), or as this thread sees. Returns the clients
// it connected.
fn connect_until_reused(port int, socks []int) []int {
	mut p := unsafe { ss }
	mut used := []int{}
	for s in socks {
		tcp_connect(s, port)
		send_str(s, 'GET / HTTP/1.1\r\nHost: x\r\n\r\n')
		used << s
		deadline := time.sys_mono_now() + 300_000_000
		for time.sys_mono_now() < deadline {
			if reused() {
				return used
			}
			if stdatomic.load_i64(&ss.hold) == 0 && taken(freed(), loop_fd()) {
				stdatomic.store_i64(&p.reused, 1)
				return used
			}
			time.sleep(time.millisecond)
		}
	}
	return used
}

// all_served reads every client's answer and reports whether each got one.
fn all_served(name string, clients []int) bool {
	mut ok := true
	for c in clients {
		r := read_until(c, ok_resp.len)
		if r != ok_resp {
			eprintln('[${name}] a client (test-side socket ${c}) got ${r.len} bytes (0 = never served, hung until SO_RCVTIMEO)')
			ok = false
		}
	}
	return ok
}

fn report(name string) {
	eprintln("[${name}] freed fd=${freed()} went to another file: ${reused()}; runs of the closed fd's continuation: ${old_runs()} (last ready_fd=${stdatomic.load_i64(&ss.old_fd)})")
}

fn start(backend server.IOBackend, cfg server.ServerConfig) &vtest.Harness {
	testkit.one_cpu()
	return vtest.start(server.ServerConfig{
		...cfg
		io_multiplexing: backend
		workers:         1
		handler:         handle
	}) or { panic(err) }
}

// The issue's repro: the timed-out continuation closes its caller-owned fd
// and, before it returns, the accept thread registers a client under the
// number. The tombstone then stays on the client's number.
fn timed_out_close_case(backend server.IOBackend, name string, limits server.Limits) {
	ss_reset(holds(backend))
	mut h := start(backend, server.ServerConfig{
		limits: limits
	})
	defer {
		h.stop()
	}
	c1 := tcp_socket()
	socks := tcp_sockets(victims) // before the continuation frees a number: none can take it
	defer {
		C.close(c1)
		close_all(socks)
	}
	tcp_connect(c1, h.port())
	send_str(c1, 'GET /pooled HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.go, 1), 'the park did not time out'
	clients := connect_until_reused(h.port(), socks)
	r1 := read_until(c1, timeout_resp.len)
	served := all_served(name, clients)
	report(name)
	assert reused(), 'interleaving not reached: no client got the freed number'
	assert r1 == timeout_resp
	assert served, 'a client was never served: the tombstone ran on its socket (ready_fd=${stdatomic.load_i64(&ss.old_fd)})'
	assert old_runs() == 0, 'the tombstone of a closed fd ran on another file'
}

fn check_timed_out_continuation_closing_its_persistent_fd(backend server.IOBackend) {
	timed_out_close_case(backend, 'timed out, fd closed', server.Limits{})
}

// The same with accept-time births on (a read timeout): the client is born
// from the birth queue before its first event reaches the slot.
fn check_timed_out_continuation_closing_its_persistent_fd_births_on(backend server.IOBackend) {
	timed_out_close_case(backend, 'timed out, fd closed, births on', server.Limits{
		read_timeout_ms: 5000
	})
}

// A pipelined queue: the head closes the shared fd and answers; the
// tombstone behind it (its client left) re-arms on the same edge and waits.
// The slot stays active, and a client gets the number afterwards.
fn check_queue_whose_head_closes_the_fd(backend server.IOBackend) {
	ss_reset(false)
	mut h := start(backend, server.ServerConfig{})
	defer {
		h.stop()
	}
	ca := tcp_socket()
	cb := tcp_socket()
	socks := tcp_sockets(victims)
	defer {
		C.close(ca)
		C.close(cb)
		close_all(socks)
	}
	tcp_connect(ca, h.port())
	send_str(ca, 'GET /pipe HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.parks, 1), 'the first request did not park'
	tcp_connect(cb, h.port())
	send_str(cb, 'GET /pipe HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.parks, 2), 'the second request did not park'
	// Half-close: the server sees the second client leave and closes its
	// side, which tombstones its slot; cb keeps its number.
	C.shutdown(cb, C.SHUT_WR)
	assert wait_eof(cb), 'the server did not close the connection of a client that left'
	testkit.signal_fd_fire(int(stdatomic.load_i64(&ss.shared_fd))) // the head's reply
	ra := read_until(ca, closed_resp.len)
	assert ra == closed_resp
	assert wait_for(&ss.behind, 1), 'the tombstone behind the head did not run'
	clients := connect_until_reused(h.port(), socks)
	served := all_served('queue, head closed the fd', clients)
	report('queue, head closed the fd')
	assert reused(), 'interleaving not reached: no client got the freed number'
	assert served, 'a client was never served: the tombstone ran on its socket (ready_fd=${stdatomic.load_i64(&ss.old_fd)})'
	assert old_runs() == 0, 'the tombstone of a closed fd ran on another file'
}

// A request parked on a pooled fd that another request's handler closes
// (and, where another thread accepts, holds until a client gets the number):
// nothing can resume the parked request any more, so its connection is closed,
// and the client is served.
fn check_request_parked_on_an_fd_closed_under_it(backend server.IOBackend) {
	ss_reset(holds(backend))
	mut h := start(backend, server.ServerConfig{})
	defer {
		h.stop()
	}
	ca := tcp_socket()
	ck := tcp_socket()
	socks := tcp_sockets(victims)
	defer {
		C.close(ca)
		C.close(ck)
		close_all(socks)
	}
	tcp_connect(ca, h.port())
	send_str(ca, 'GET /park HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.parks, 1), 'the request did not park'
	tcp_connect(ck, h.port())
	send_str(ck, 'GET /kill HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.go, 1), 'the handler did not close the shared fd'
	clients := connect_until_reused(h.port(), socks)
	rk := read_until(ck, closed_resp.len)
	served := all_served('parked request, fd closed', clients)
	eof := wait_eof(ca)
	report('parked request, fd closed')
	assert reused(), 'interleaving not reached: no client got the freed number'
	assert rk == closed_resp
	assert served, 'a client was never served: the parked request ran on its socket (ready_fd=${stdatomic.load_i64(&ss.old_fd)})'
	assert old_runs() == 0, 'the continuation of a closed fd ran on another file'
	assert eof, 'the request parked on the closed fd was neither answered by it nor closed'
}

// A later request watches a new fd that got the closed fd's number while
// its tombstone still holds the slot: the new watch must get its own
// readiness, not wait behind the tombstone, which would consume it.
fn check_new_watch_on_the_number_of_a_closed_fd(backend server.IOBackend) {
	ss_reset(false)
	mut h := start(backend, server.ServerConfig{})
	defer {
		h.stop()
	}
	c1 := tcp_socket()
	c2 := tcp_socket()
	defer {
		C.close(c1)
		C.close(c2)
	}
	// Both connected before the number is freed, so neither takes it.
	tcp_connect(c1, h.port())
	tcp_connect(c2, h.port())
	send_str(c1, 'GET /pooled HTTP/1.1\r\nHost: x\r\n\r\n')
	assert read_until(c1, timeout_resp.len) == timeout_resp
	send_str(c2, 'GET /again HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.again_fd, 0), 'interleaving not reached: no new fd got the freed number ${freed()}'
	testkit.signal_fd_fire(int(stdatomic.load_i64(&ss.again_fd))) // the new fd is ready
	r2 := read_until(c2, again_resp.len)
	report('new watch on the number')
	assert r2 == again_resp, 'the new watch was never woken: the tombstone consumed its readiness (${r2.len} bytes)'
	assert old_runs() == 0, 'the tombstone of a closed fd ran on another file'
}

// The guard (Reactor.waits_on). A queue's head closes the shared fd, opens a
// new one that gets the number and watches it, all in its own run (the MOD
// fails, as for any new file under a closed fd's number), then answers. That
// run keeps its slot in place and drain_pipelined pops the head after it, so
// the watch must update the slot, not retire it. Retired, the pop found an
// empty queue (array.delete panicked, which ends the process) and the request
// queued behind was closed. Kept, that request waits on the new fd, answers
// once it is ready, and the server stays up.
fn check_head_reopening_its_fd_under_the_same_number(backend server.IOBackend) {
	ss_reset(false)
	mut h := start(backend, server.ServerConfig{})
	defer {
		h.stop()
	}
	ca := tcp_socket()
	cb := tcp_socket()
	cc := tcp_socket()
	defer {
		C.close(ca)
		C.close(cb)
		C.close(cc)
	}
	tcp_connect(ca, h.port())
	send_str(ca, 'GET /reopen HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.parks, 1), 'the first request did not park'
	tcp_connect(cb, h.port())
	send_str(cb, 'GET /reopen HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.parks, 2), 'the second request did not park'
	testkit.signal_fd_fire(int(stdatomic.load_i64(&ss.shared_fd))) // the head's reply
	ra := read_until(ca, closed_resp.len)
	report('head reopens its fd')
	assert reused(), 'interleaving not reached: the head did not get the number back'
	assert ra == closed_resp
	testkit.signal_fd_fire(freed()) // the new fd under that number is ready
	rb := read_until(cb, kept_resp.len)
	tcp_connect(cc, h.port())
	send_str(cc, 'GET / HTTP/1.1\r\nHost: x\r\n\r\n')
	rc := read_until(cc, ok_resp.len)
	assert rb == kept_resp, 'the request queued behind the head was dropped (${rb.len} bytes)'
	assert rc == ok_resp
	assert old_runs() == 0, "the head's rejected watch ran"
	C.close(freed())
}

// A continuation done with its fd closes it and hands a new socket, which got
// the number, to a clientless watch, then answers. The watch it runs from
// keeps its place while it runs, so the worker must see that the new watch is
// another file's: queued behind the old one, it ran at once on the old fd's
// event, with nothing to read (and on a hangup's ready_fd_error its .done
// closed a healthy socket), or left the old continuation in place as a
// tombstone that ran again when the new fd reported. `route` is the watch the
// continuation runs from: a request-owned fd that is ready ('ready'), one
// whose park timed out ('late'), or a pooled fd's tombstone ('pool').
fn handed_over_case(backend server.IOBackend, route string) {
	ss_reset(false)
	mut h := start(backend, server.ServerConfig{})
	defer {
		h.stop()
	}
	c := tcp_socket()
	defer {
		C.close(c)
	}
	tcp_connect(c, h.port())
	send_str(c, 'GET /give-${route} HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.parks, 1), 'the request did not park'
	given := int(stdatomic.load_i64(&ss.shared_fd))
	if route == 'ready' {
		testkit.signal_fd_fire(given)
	}
	want := if route == 'ready' { closed_resp } else { timeout_resp }
	r := read_until(c, want.len)
	assert r == want
	if route == 'pool' {
		testkit.signal_fd_fire(given) // the late reply: the tombstone runs
	}
	assert wait_for(&ss.again_fd, 0), 'interleaving not reached: the new socket did not get number ${given}'
	// A request served after that run: the worker is past it, and past
	// whatever it ran with it.
	send_str(c, 'GET / HTTP/1.1\r\nHost: x\r\n\r\n')
	assert read_until(c, ok_resp.len) == ok_resp
	early := stdatomic.load_i64(&ss.bg_runs)
	early_got := stdatomic.load_i64(&ss.bg_got)
	if early == 0 {
		testkit.signal_fd_fire(int(stdatomic.load_i64(&ss.again_fd))) // the new socket is ready
	}
	ran := wait_for(&ss.bg_runs, 1)
	send_str(c, 'GET / HTTP/1.1\r\nHost: x\r\n\r\n')
	assert read_until(c, ok_resp.len) == ok_resp
	report('fd handed over, ${route}')
	assert early == 0, 'the clientless watch ran before its socket reported anything (it read ${early_got}: -1 is nothing there, -9 ready_fd_error)'
	assert ran, 'the clientless watch on the new socket never ran'
	assert stdatomic.load_i64(&ss.bg_got) == 8, 'the clientless watch did not find its own readiness'
	assert stdatomic.load_i64(&ss.bg_runs) == 1
	assert old_runs() == 0, 'the continuation that gave the fd up ran again, on the new socket'
}

fn check_background_watch_on_the_number_a_resumed_request_closed(backend server.IOBackend) {
	handed_over_case(backend, 'ready')
}

fn check_background_watch_on_the_number_a_timed_out_request_closed(backend server.IOBackend) {
	handed_over_case(backend, 'late')
}

fn check_background_watch_on_the_number_a_tombstone_closed(backend server.IOBackend) {
	handed_over_case(backend, 'pool')
}

// The same from a queue: two requests wait on one pooled fd, the first
// answers, and the second, the only one left there, gives the fd up. Its slot
// goes with the closed file, so the worker finds no slot to take off the queue
// once the run returns: it must not take one off an empty queue (array.delete
// panics, which ends the process), nor end the new watch.
fn check_background_watch_on_the_number_a_queued_request_closed(backend server.IOBackend) {
	ss_reset(false)
	mut h := start(backend, server.ServerConfig{})
	defer {
		h.stop()
	}
	ca := tcp_socket()
	cb := tcp_socket()
	defer {
		C.close(ca)
		C.close(cb)
	}
	tcp_connect(ca, h.port())
	send_str(ca, 'GET /give-queue HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.parks, 1), 'the first request did not park'
	tcp_connect(cb, h.port())
	send_str(cb, 'GET /give-queue HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.parks, 2), 'the second request did not park'
	testkit.signal_fd_fire(int(stdatomic.load_i64(&ss.shared_fd)))
	assert read_until(ca, late_resp.len) == late_resp
	assert read_until(cb, closed_resp.len) == closed_resp
	assert wait_for(&ss.again_fd, 0), 'interleaving not reached: the new socket did not get the number'
	send_str(ca, 'GET / HTTP/1.1\r\nHost: x\r\n\r\n')
	assert read_until(ca, ok_resp.len) == ok_resp
	assert stdatomic.load_i64(&ss.bg_runs) == 0, 'the clientless watch ran before its socket reported anything'
	testkit.signal_fd_fire(int(stdatomic.load_i64(&ss.again_fd)))
	ran := wait_for(&ss.bg_runs, 1)
	report('fd handed over, queue')
	assert ran, 'the clientless watch on the new socket never ran'
	assert stdatomic.load_i64(&ss.bg_got) == 8, 'the clientless watch did not find its own readiness'
	assert old_runs() == 0, 'the continuation that gave the fd up ran again, on the new socket'
}

// A request parked on a pooled fd (watch_fd_persistent) whose continuation
// closes it, opens a fd of its own that gets the number, and parks on that
// one with a plain watch_fd. The watch is the request's own now: when its
// client leaves, the runtime closes the fd, as for any request-owned fd. A
// slot that kept the pooled fd's mark left it open, as a tombstone.
fn check_request_owned_fd_on_the_number_of_a_pooled_one(backend server.IOBackend) {
	ss_reset(false)
	mut h := start(backend, server.ServerConfig{})
	defer {
		h.stop()
	}
	c := tcp_socket()
	tcp_connect(c, h.port())
	send_str(c, 'GET /give-swap HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.parks, 1), 'the request did not park'
	testkit.signal_fd_fire(int(stdatomic.load_i64(&ss.shared_fd)))
	swapped := wait_for(&ss.again_fd, 0)
	own := int(stdatomic.load_i64(&ss.again_fd))
	C.close(c) // the client leaves while its request is parked on its own fd
	mut closed := false
	deadline := time.sys_mono_now() + 3_000_000_000
	for swapped && time.sys_mono_now() < deadline {
		if C.fcntl(own, C.F_GETFD, 0) < 0 {
			closed = true
			break
		}
		time.sleep(time.millisecond)
	}
	report("request-owned fd on a pooled one's number")
	assert swapped, 'interleaving not reached: the new fd did not get the number'
	assert closed, "the fd of a request whose client left stayed open: its slot kept the pooled fd's mark"
}

// Two watches from one call, on r and then on another fd. The request parks on
// the second, or on nothing when the kernel refuses that one, and its
// connection closes: the client leaves, or the worker closes it. A new client
// then gets the connection's number. The watch on r ended when the second one
// was asked for: r is closed, and its continuation, whose answer would go to
// the new client, never runs.
fn two_watches_case(backend server.IOBackend, path string) {
	ss_reset(false)
	mut h := start(backend, server.ServerConfig{})
	defer {
		h.stop()
	}
	c := tcp_socket()
	mut socks := []int{cap: victims}
	$if !windows {
		socks << tcp_sockets(victims) // made before the number is free
	}
	defer {
		C.close(c)
		close_all(socks)
	}
	tcp_connect(c, h.port())
	send_str(c, 'GET ${path} HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.parks, 1), 'the request did not run'
	r := int(stdatomic.load_i64(&ss.shared_fd))
	ended := !testkit.loop_has_fd(loop_fd(), r)
	C.shutdown(c, C.SHUT_RDWR)
	$if macos {
		C.shutdown(c, C.SHUT_WR) // the one above fails there once the server ended its side
	}
	mut srv := h.server_ref()
	for _ in 0 .. 3000 {
		if stdatomic.load_i64(&srv.active_conns.n) == 0 {
			break
		}
		time.sleep(time.millisecond)
	}
	mut next := -1
	for i in 0 .. victims {
		$if windows {
			testkit.next_accept_gets(freed())
			socks << tcp_socket()
		}
		s := socks[i]
		tcp_connect(s, h.port())
		send_str(s, 'GET / HTTP/1.1\r\nHost: x\r\n\r\n')
		assert read_until(s, ok_resp.len) == ok_resp
		if stdatomic.load_i64(&ss.last_fd) == i64(freed()) {
			next = s
			break
		}
	}
	assert next >= 0, 'interleaving not reached: no client got the freed number ${freed()}'
	mut fire := !ended
	$if windows {
		fire = true // loop_has_fd knows connections only; this writes to r's peer
	}
	if fire {
		testkit.signal_fd_fire(r)
		time.sleep(100 * time.millisecond)
	}
	mut b := u8(0)
	extra := C.vanilla_recv(next, &b, 1, C.MSG_DONTWAIT)
	assert extra < 0, "the next client on the number received the earlier request's response"
	assert ended, 'the first watch of the call is still armed'
	assert old_runs() == 0
}

fn check_two_watches_and_the_next_client(backend server.IOBackend) {
	two_watches_case(backend, '/two')
}

fn check_two_watches_the_second_refused(backend server.IOBackend) {
	two_watches_case(backend, '/two-bad')
}

// Two pipelined requests: the first is parked on a pooled fd, the second will
// park on the client's socket. While another request holds the worker, the
// pooled fd becomes ready, and then the client sends a third one: one batch, in
// that order.
fn check_own_socket_watch_and_an_earlier_event(backend server.IOBackend) {
	ss_reset(true)
	mut h := start(backend, server.ServerConfig{})
	defer {
		h.stop()
	}
	ca := tcp_socket()
	cb := tcp_socket()
	defer {
		C.close(cb)
	}
	tcp_connect(ca, h.port())
	send_str(ca, 'GET /give-queue HTTP/1.1\r\nHost: x\r\n\r\nGET /own HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.parks, 1), 'the first request did not park'
	tcp_connect(cb, h.port())
	send_str(cb, 'GET /busy HTTP/1.1\r\nHost: x\r\n\r\n')
	assert wait_for(&ss.go, 1), 'the worker is not held'
	testkit.signal_fd_fire(int(stdatomic.load_i64(&ss.shared_fd)))
	send_str(ca, 'GET / HTTP/1.1\r\nHost: x\r\n\r\n')
	mut p := unsafe { ss }
	stdatomic.store_i64(&p.hold, 0)
	want := late_resp + kept_resp + ok_resp
	got := read_until(ca, want.len)
	C.close(ca)
	assert got == want, 'the request parked on its client socket was not resumed'
	assert read_until(cb, ok_resp.len) == ok_resp
	srv := h.server_ref()
	sw := time.new_stopwatch()
	srv.drain(5000)
	assert sw.elapsed().milliseconds() < 3000, 'a request is still in flight'
}

// --- kqueue (macOS) ----------------------------------------------------------
// On macOS `IOBackend` has the single member `kqueue` (= 0), so the casts keep
// this file compiling on Linux, where the member does not exist.

fn test_kqueue_timed_out_continuation_closing_its_persistent_fd() {
	$if macos {
		check_timed_out_continuation_closing_its_persistent_fd(unsafe { server.IOBackend(0) })
	}
}

fn test_kqueue_timed_out_continuation_closing_its_persistent_fd_births_on() {
	$if macos {
		check_timed_out_continuation_closing_its_persistent_fd_births_on(unsafe { server.IOBackend(0) })
	}
}

fn test_kqueue_queue_whose_head_closes_the_fd() {
	$if macos {
		check_queue_whose_head_closes_the_fd(unsafe { server.IOBackend(0) })
	}
}

fn test_kqueue_request_parked_on_an_fd_closed_under_it() {
	$if macos {
		check_request_parked_on_an_fd_closed_under_it(unsafe { server.IOBackend(0) })
	}
}

fn test_kqueue_new_watch_on_the_number_of_a_closed_fd() {
	$if macos {
		check_new_watch_on_the_number_of_a_closed_fd(unsafe { server.IOBackend(0) })
	}
}

fn test_kqueue_head_reopening_its_fd_under_the_same_number() {
	$if macos {
		check_head_reopening_its_fd_under_the_same_number(unsafe { server.IOBackend(0) })
	}
}

fn test_kqueue_background_watch_on_the_number_a_resumed_request_closed() {
	$if macos {
		check_background_watch_on_the_number_a_resumed_request_closed(unsafe { server.IOBackend(0) })
	}
}

fn test_kqueue_background_watch_on_the_number_a_timed_out_request_closed() {
	$if macos {
		check_background_watch_on_the_number_a_timed_out_request_closed(unsafe { server.IOBackend(0) })
	}
}

fn test_kqueue_background_watch_on_the_number_a_tombstone_closed() {
	$if macos {
		check_background_watch_on_the_number_a_tombstone_closed(unsafe { server.IOBackend(0) })
	}
}

fn test_kqueue_background_watch_on_the_number_a_queued_request_closed() {
	$if macos {
		check_background_watch_on_the_number_a_queued_request_closed(unsafe { server.IOBackend(0) })
	}
}

fn test_kqueue_request_owned_fd_on_the_number_of_a_pooled_one() {
	$if macos {
		check_request_owned_fd_on_the_number_of_a_pooled_one(unsafe { server.IOBackend(0) })
	}
}

fn test_kqueue_two_watches_and_the_next_client() {
	$if macos {
		check_two_watches_and_the_next_client(unsafe { server.IOBackend(0) })
	}
}

fn test_kqueue_two_watches_the_second_refused() {
	$if macos {
		check_two_watches_the_second_refused(unsafe { server.IOBackend(0) })
	}
}

// --- epoll (Linux) -----------------------------------------------------------

fn test_epoll_timed_out_continuation_closing_its_persistent_fd() {
	$if linux {
		check_timed_out_continuation_closing_its_persistent_fd(.epoll)
	}
}

fn test_epoll_timed_out_continuation_closing_its_persistent_fd_births_on() {
	$if linux {
		check_timed_out_continuation_closing_its_persistent_fd_births_on(.epoll)
	}
}

fn test_epoll_queue_whose_head_closes_the_fd() {
	$if linux {
		check_queue_whose_head_closes_the_fd(.epoll)
	}
}

fn test_epoll_request_parked_on_an_fd_closed_under_it() {
	$if linux {
		check_request_parked_on_an_fd_closed_under_it(.epoll)
	}
}

fn test_epoll_new_watch_on_the_number_of_a_closed_fd() {
	$if linux {
		check_new_watch_on_the_number_of_a_closed_fd(.epoll)
	}
}

fn test_epoll_head_reopening_its_fd_under_the_same_number() {
	$if linux {
		check_head_reopening_its_fd_under_the_same_number(.epoll)
	}
}

fn test_epoll_background_watch_on_the_number_a_resumed_request_closed() {
	$if linux {
		check_background_watch_on_the_number_a_resumed_request_closed(.epoll)
	}
}

fn test_epoll_background_watch_on_the_number_a_timed_out_request_closed() {
	$if linux {
		check_background_watch_on_the_number_a_timed_out_request_closed(.epoll)
	}
}

fn test_epoll_background_watch_on_the_number_a_tombstone_closed() {
	$if linux {
		check_background_watch_on_the_number_a_tombstone_closed(.epoll)
	}
}

fn test_epoll_background_watch_on_the_number_a_queued_request_closed() {
	$if linux {
		check_background_watch_on_the_number_a_queued_request_closed(.epoll)
	}
}

fn test_epoll_request_owned_fd_on_the_number_of_a_pooled_one() {
	$if linux {
		check_request_owned_fd_on_the_number_of_a_pooled_one(.epoll)
	}
}

fn test_epoll_two_watches_and_the_next_client() {
	$if linux {
		check_two_watches_and_the_next_client(.epoll)
	}
}

fn test_epoll_own_socket_watch_and_an_earlier_event() {
	$if linux {
		check_own_socket_watch_and_an_earlier_event(.epoll)
	}
}

fn test_epoll_two_watches_the_second_refused() {
	$if linux {
		check_two_watches_the_second_refused(.epoll)
	}
}

// --- iocp (Windows) ----------------------------------------------------------

fn test_iocp_timed_out_continuation_closing_its_persistent_fd() {
	$if windows {
		check_timed_out_continuation_closing_its_persistent_fd(.iocp)
	}
}

fn test_iocp_timed_out_continuation_closing_its_persistent_fd_births_on() {
	$if windows {
		check_timed_out_continuation_closing_its_persistent_fd_births_on(.iocp)
	}
}

fn test_iocp_queue_whose_head_closes_the_fd() {
	$if windows {
		check_queue_whose_head_closes_the_fd(.iocp)
	}
}

fn test_iocp_request_parked_on_an_fd_closed_under_it() {
	$if windows {
		check_request_parked_on_an_fd_closed_under_it(.iocp)
	}
}

fn test_iocp_new_watch_on_the_number_of_a_closed_fd() {
	$if windows {
		check_new_watch_on_the_number_of_a_closed_fd(.iocp)
	}
}

fn test_iocp_head_reopening_its_fd_under_the_same_number() {
	$if windows {
		check_head_reopening_its_fd_under_the_same_number(.iocp)
	}
}

fn test_iocp_background_watch_on_the_number_a_resumed_request_closed() {
	$if windows {
		check_background_watch_on_the_number_a_resumed_request_closed(.iocp)
	}
}

fn test_iocp_background_watch_on_the_number_a_timed_out_request_closed() {
	$if windows {
		check_background_watch_on_the_number_a_timed_out_request_closed(.iocp)
	}
}

fn test_iocp_background_watch_on_the_number_a_tombstone_closed() {
	$if windows {
		check_background_watch_on_the_number_a_tombstone_closed(.iocp)
	}
}

fn test_iocp_request_owned_fd_on_the_number_of_a_pooled_one() {
	$if windows {
		check_request_owned_fd_on_the_number_of_a_pooled_one(.iocp)
	}
}

fn test_iocp_background_watch_on_the_number_a_queued_request_closed() {
	$if windows {
		check_background_watch_on_the_number_a_queued_request_closed(.iocp)
	}
}

fn test_iocp_two_watches_and_the_next_client() {
	$if windows {
		check_two_watches_and_the_next_client(.iocp)
	}
}

fn test_iocp_two_watches_the_second_refused() {
	$if windows {
		check_two_watches_the_second_refused(.iocp)
	}
}

// --- io_uring (Linux) --------------------------------------------------------
// This worker accepts on its own thread, so no client gets a number while a
// continuation runs (holds). And it is not told that a number names a new file:
// it finds out when it accepts a client under it, or from a watch that cannot
// share the slot (a request-owned or a clientless one), and retires what waits
// there. Nor does a watch on a number that is closed fail at once: a queue
// whose head closes the fd is left out, as the tombstone behind it, which
// watches it again, is told of the error by one more run.

fn test_iouring_timed_out_continuation_closing_its_persistent_fd() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_timed_out_continuation_closing_its_persistent_fd(.io_uring)
	}
}

fn test_iouring_timed_out_continuation_closing_its_persistent_fd_births_on() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_timed_out_continuation_closing_its_persistent_fd_births_on(.io_uring)
	}
}

fn test_iouring_request_parked_on_an_fd_closed_under_it() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_request_parked_on_an_fd_closed_under_it(.io_uring)
	}
}

fn test_iouring_head_reopening_its_fd_under_the_same_number() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_head_reopening_its_fd_under_the_same_number(.io_uring)
	}
}

fn test_iouring_background_watch_on_the_number_a_resumed_request_closed() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_background_watch_on_the_number_a_resumed_request_closed(.io_uring)
	}
}

fn test_iouring_background_watch_on_the_number_a_queued_request_closed() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_background_watch_on_the_number_a_queued_request_closed(.io_uring)
	}
}

fn test_iouring_two_watches_the_second_refused() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_two_watches_the_second_refused(.io_uring)
	}
}

fn test_iouring_new_watch_on_the_number_of_a_closed_fd() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_new_watch_on_the_number_of_a_closed_fd(.io_uring)
	}
}

fn test_iouring_background_watch_on_the_number_a_timed_out_request_closed() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_background_watch_on_the_number_a_timed_out_request_closed(.io_uring)
	}
}

fn test_iouring_background_watch_on_the_number_a_tombstone_closed() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_background_watch_on_the_number_a_tombstone_closed(.io_uring)
	}
}

fn test_iouring_request_owned_fd_on_the_number_of_a_pooled_one() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_request_owned_fd_on_the_number_of_a_pooled_one(.io_uring)
	}
}

fn test_iouring_two_watches_and_the_next_client() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_two_watches_and_the_next_client(.io_uring)
	}
}
