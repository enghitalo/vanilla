// suite: one-at-a-time io_uring
// vtest build: !windows
// Waits that do not park their connection (vanilla#141): watch_fd_stream and
// cancel_stream, on the epoll, io_uring and kqueue workers. The protocol here is lines, not HTTP/2:
// what is checked is the engine's contract, as core/stream_watch.v states it.
//
// GET /up hands the connection over to sw_lines, which takes one command per
// line (N is the wait's number, 0..sw_max):
//   o N — waits on a pipe of its own (request-owned)
//   d N — the same, for at most sw_deadline_ms
//   s N — waits on the check's shared fd (persistent), as on a pooled
//         database connection
//   t N — the same, for at most sw_deadline_ms
//   j N — tries the wait N on the wait N-1's own pipe, for the other interest
//   k N — tries the wait N on the shared fd, but as its own
//   y N — makes the wait N, open on its own pipe, again on the shared fd
//   z N — closes the shared fd, and makes the wait N on the new shared fd,
//         which takes the number
//   u N — makes the wait N twice over, with the same payload
//   c N — cancels the wait N
//   r N — as t, and its deadline makes it wait on
//   n   — tries the fds that are refused
//   h N — parks the connection on the wait N's own pipe; the byte that ends the
//         park also makes the wait N there
//   i N — parks the connection on the shared fd, where its wake fn makes the
//         wait N a moment later, behind the park
//   a N — parks the connection on the shared fd, and its deadline makes another of
//         it, which takes the number, and the wait N there (N > 0)
//   A N — the same, with time to close the shared fd before the deadline
//   B N — as A, but its deadline makes nothing
//   l   — keeps the worker busy for a while
//   b N — closes the read end of the wait N's own pipe under it, and makes
//         the wait N+1 on the pipe that takes the number
//   f   — appends more than the client's socket takes
//   p   — answers `pong`
//   x   — closes the connection
// GET /park is a plain request that waits on the shared fd (parked), and is
// answered `P:B`.
// A command that arms answers `+N` when the wait was accepted, `-N` when not.
// A continuation answers `N:B` with the byte B that it read (`m`: it answers
// and waits on; `v`: it waits on, on another pipe; `k`: it cancels the wait
// N+1; `e`: it closes its pipe, and makes the wait N+1 on one that takes the
// number; `w`: it tries to park its connection; `q`: it closes the connection;
// `g`: it closes the pipe of the wait N+1 under it, makes the wait N+2 on one
// that takes the number, and waits on; `n`: on the shared fd, it closes it, and
// waits on, on the new shared fd, which takes the number; `N`: the same, but it
// is the wait N+2 that is made there; `f`: on its own pipe, it gives it to the
// wait N+1 and tries to stay on it too; on the shared fd, it tries to keep it as
// its own, and waits on), or `N!` when its deadline passed.
//
// What is checked:
//   - the connection keeps reading while its waits are open, and each is
//     answered as soon as its own fd is ready, in any order;
//   - several waits of one connection on one shared fd get their replies in
//     the order they were made, also when one before them was cancelled, timed
//     out, or belonged to a client that left;
//   - every wait accepted has exactly one last call, of the reason the
//     contract gives it, whatever ended it; `.cancelled` comes with no fd,
//     can arm nothing, and comes before the connection's `.closed`;
//   - the runtime closes the request-owned fd of a cancelled wait and never a
//     persistent one;
//   - nothing meant for a connection that closed reaches the next one on its
//     fd number;
//   - Server.shutdown(grace) waits for the open waits; with no grace left it
//     runs no continuation for a reply, only the last calls.
// Takeover is inert under tcc (#173): run with gcc or clang.
import server
import core
import sync.stdatomic
import time
import transport
import vtest

#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.pipe(fds &i32) int
fn C.close(fd int) int
fn C.dup2(from int, to int) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.signal(sig int, handler voidptr) voidptr
fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int

const sw_max = 128
const sw_deadline_ms = 40
const sw_flood = 6 * 1024 * 1024
const sw_up_req = 'GET /up HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const sw_park_req = 'GET /park HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const sw_plain_req = 'GET /plain HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const sw_101 = 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: lines\r\nConnection: Upgrade\r\n\r\n'
const sw_501 = 'HTTP/1.1 501 Not Implemented\r\nContent-Length: 0\r\n\r\n'
const sw_refused = 'HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\nrefused'
const sw_accepted = 'HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\naccepted'

// SwWait is one wait's payload: what a stream would keep. Only its address
// matters to the engine. A check uses each number once.
struct SwWait {
mut:
	n      int
	shared bool
	again  bool // its deadline makes it wait on, once
	quits  bool // its deadline makes it close the shared fd, for a new one
	r      int = -1 // the read end of its own pipe
	w      i64 = -1 // the write end of its own pipe, the check's
	lasts  i64 // its last calls: 1 once it ended
}

// SwShared is what the worker thread and the check share: atomics. One check
// runs at a time.
struct SwShared {
mut:
	waits     [128]SwWait
	accepted  i64
	ready     i64 // last calls by reason
	timeout   i64
	orphaned  i64
	cancelled i64
	expired   i64 // .timeout runs on the shared fd: not a last call
	parked    i64 // requests parked on the shared fd
	empty     i64 // runs that found nothing to read
	replies   i64 // runs that answered a client
	closed    i64 // connections' .closed
	late      i64 // .cancelled runs after their connection's .closed
	bad       i64 // .cancelled runs with a fd, or that could arm a watch
	pool_r    i64 = -1
	pool_w    i64 = -1
	old_w     i64 = -1 // the write end of the shared fd that was given up (sw_dial_anew)
}

const sw = &SwShared{}

fn sw_reset() {
	mut s := unsafe { sw }
	for i in 0 .. sw_max {
		s.waits[i].n = i
		s.waits[i].shared = false
		s.waits[i].again = false
		s.waits[i].quits = false
		w := stdatomic.load_i64(&s.waits[i].w)
		if w >= 0 {
			C.close(int(w))
		}
		stdatomic.store_i64(&s.waits[i].w, -1)
		stdatomic.store_i64(&s.waits[i].lasts, 0)
	}
	for p in [&s.accepted, &s.ready, &s.timeout, &s.orphaned, &s.cancelled, &s.expired, &s.replies,
		&s.empty, &s.closed, &s.late, &s.bad, &s.parked] {
		stdatomic.store_i64(p, 0)
	}
	for p in [&s.pool_r, &s.pool_w, &s.old_w] {
		fd := stdatomic.load_i64(p)
		if fd >= 0 {
			C.close(int(fd))
		}
		stdatomic.store_i64(p, -1)
	}
}

// sw_num appends n, 0..999.
fn sw_num(mut out []u8, n int) {
	if n >= 100 {
		out << u8(`0` + n / 100)
	}
	if n >= 10 {
		out << u8(`0` + n / 10 % 10)
	}
	out << u8(`0` + n % 10)
}

fn sw_last(mut w SwWait, counter &i64) {
	stdatomic.add_i64(&w.lasts, 1)
	stdatomic.add_i64(counter, 1)
}

// sw_wake is every wait's continuation.
fn sw_wake(mut out []u8, ready_fd int, _ready_fd_error bool, watch_payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { sw }
	mut w := unsafe { &SwWait(watch_payload) }
	reason := event_loop.reason()
	if reason == .cancelled {
		if ready_fd != -1
			|| event_loop.watch_fd_stream(int(stdatomic.load_i64(&s.pool_r)), .readable, sw_wake,
				watch_payload,
				persistent: true
			) {
			stdatomic.add_i64(&s.bad, 1)
		}
		if stdatomic.load_i64(&s.closed) > 0 {
			stdatomic.add_i64(&s.late, 1)
		}
		out << u8(`?`) // discarded: a check that sees it on a client fails
		sw_last(mut w, &s.cancelled)
		return .done
	}
	if reason == .timeout {
		sw_num(mut out, w.n)
		core.append_str(mut out, '!\n')
		if w.quits {
			sw_dial_anew()
		} else if w.again {
			w.again = false
			if !event_loop.watch_fd_stream(ready_fd, .readable, sw_wake, watch_payload,
				persistent: w.shared
			) {
				stdatomic.add_i64(&s.bad, 1)
			}
		} else if w.shared {
			stdatomic.add_i64(&s.expired, 1) // the reply is still due
			// Not on another fd: this one owes it a reply.
			mut fds := [2]i32{}
			C.pipe(&fds[0])
			if event_loop.watch_fd_stream(int(fds[0]), .readable, sw_wake, watch_payload) {
				stdatomic.add_i64(&s.bad, 1)
			}
			C.close(int(fds[0]))
			C.close(int(fds[1]))
		} else {
			C.close(ready_fd)
			sw_last(mut w, &s.timeout)
		}
		return .done
	}
	mut b := u8(0)
	if C.vanilla_read(ready_fd, &b, 1) != 1 {
		// Nothing yet: the wait before it on the shared fd is over, and it is
		// this one's turn.
		if !w.shared {
			stdatomic.add_i64(&s.bad, 1) // nobody was before it there
		}
		stdatomic.add_i64(&s.empty, 1)
		for _ in 0 .. 2 { // twice is still one wait
			event_loop.watch_fd_stream(ready_fd, .readable, sw_wake, watch_payload,
				persistent: w.shared
			)
		}
		return .done
	}
	if reason == .orphaned {
		// Not its connection: another one may have the number.
		if event_loop.wake_after(1)
			|| !event_loop.subscribe(sw_event, unsafe { nil }).is_nil() {
			stdatomic.add_i64(&s.bad, 1)
		}
		if w.n + 1 < sw_max {
			event_loop.cancel_stream(unsafe { voidptr(&s.waits[w.n + 1]) })
		}
		out << u8(`?`)
		sw_last(mut w, &s.orphaned)
		return .done
	}
	stdatomic.add_i64(&s.replies, 1)
	sw_num(mut out, w.n)
	out << u8(`:`)
	out << b
	out << u8(`\n`)
	if b == `m` {
		// Waits on, and returns .done: what it returns says nothing.
		event_loop.watch_fd_stream(ready_fd, .readable, sw_wake, watch_payload,
			persistent: w.shared
		)
		return .done
	}
	if b == `g` {
		old := s.waits[w.n + 1].r
		mut next := unsafe { &s.waits[w.n + 2] }
		sw_pipe_at(mut next, old)
		if !event_loop.watch_fd_stream(old, .readable, sw_wake, voidptr(next)) {
			stdatomic.add_i64(&s.bad, 1)
		}
		stdatomic.add_i64(&s.accepted, 1)
		if !event_loop.watch_fd_stream(ready_fd, .readable, sw_wake, watch_payload,
			persistent: w.shared
		) {
			stdatomic.add_i64(&s.bad, 1)
		}
		return .done
	}
	if b == `n` || b == `N` {
		// The shared connection is made anew, by the number of the old one: the
		// waits behind this one are still on that. It goes on there, or (`N`) the
		// second after it does.
		mut fds := [2]i32{}
		assert C.pipe(&fds[0]) == 0
		C.fcntl(int(fds[0]), C.F_SETFL, C.O_NONBLOCK)
		assert C.dup2(int(fds[0]), ready_fd) == ready_fd
		C.close(int(fds[0]))
		C.close(int(stdatomic.load_i64(&s.pool_w)))
		stdatomic.store_i64(&s.pool_w, i64(fds[1]))
		mut next := unsafe { if b == `n` { w } else { &s.waits[w.n + 2] } }
		next.shared = true
		if !event_loop.watch_fd_stream(ready_fd, .readable, sw_wake, voidptr(next),
			persistent: true
		) {
			stdatomic.add_i64(&s.bad, 1)
		}
		if b == `N` {
			stdatomic.add_i64(&s.accepted, 1)
			sw_last(mut w, &s.ready)
		}
		return .done
	}
	if b == `f` && w.shared {
		// Others wait behind it: the fd cannot become its own.
		if event_loop.watch_fd_stream(ready_fd, .readable, sw_wake, watch_payload)
			|| !event_loop.watch_fd_stream(ready_fd, .readable, sw_wake, watch_payload,
				persistent: true
			) {
			stdatomic.add_i64(&s.bad, 1)
		}
		return .done
	}
	if b == `f` {
		mut next := unsafe { &s.waits[w.n + 1] }
		next.r = ready_fd
		stdatomic.store_i64(&next.w, stdatomic.load_i64(&w.w))
		stdatomic.store_i64(&w.w, -1)
		sw_put(&next.w, `F`) // the next one runs right after this one
		if !event_loop.watch_fd_stream(ready_fd, .readable, sw_wake, voidptr(next))
			|| event_loop.watch_fd_stream(ready_fd, .readable, sw_wake, watch_payload,
				persistent: true
			) {
			stdatomic.add_i64(&s.bad, 1)
		}
		stdatomic.add_i64(&s.accepted, 1)
		sw_last(mut w, &s.ready)
		return .done
	}
	if b == `v` {
		if !w.shared {
			C.close(ready_fd)
		}
		sw_pipe(mut w)
		event_loop.watch_fd_stream(w.r, .readable, sw_wake, watch_payload)
		w.shared = false
		return .suspend // the same as .done here
	}
	if b == `k` {
		event_loop.cancel_stream(unsafe { voidptr(&s.waits[w.n + 1]) })
	}
	if b == `w` {
		event_loop.watch_fd(int(stdatomic.load_i64(&s.pool_r)), .readable, sw_wake, watch_payload)
		if event_loop.last_watched >= 0 {
			stdatomic.add_i64(&s.bad, 1)
		}
	}
	if !w.shared && b != `e` {
		C.close(ready_fd)
	}
	if b == `e` {
		mut next := unsafe { &s.waits[w.n + 1] }
		sw_pipe_at(mut next, ready_fd)
		if !event_loop.watch_fd_stream(next.r, .readable, sw_wake, voidptr(next)) {
			stdatomic.add_i64(&s.bad, 1)
		}
		stdatomic.add_i64(&s.accepted, 1)
	}
	sw_last(mut w, &s.ready)
	return if b == `q` { core.Step.close } else { core.Step.done }
}

// sw_dial_anew closes the shared fd, whose reply did not come in time, and makes
// another, which takes its number.
fn sw_dial_anew() {
	mut s := unsafe { sw }
	old := int(stdatomic.load_i64(&s.pool_r))
	mut fds := [2]i32{}
	C.pipe(&fds[0])
	C.fcntl(int(fds[0]), C.F_SETFL, C.O_NONBLOCK)
	mut w := int(fds[1])
	if w == old { // it was closed already
		w = C.fcntl(w, C.F_DUPFD, 0)
	}
	if int(fds[0]) != old {
		assert C.dup2(int(fds[0]), old) == old // see sw_pipe_at
		C.close(int(fds[0]))
	}
	stdatomic.store_i64(&s.old_w, stdatomic.load_i64(&s.pool_w))
	stdatomic.store_i64(&s.pool_w, i64(w))
}

// sw_pipe gives a wait a pipe of its own.
fn sw_pipe(mut w SwWait) {
	mut fds := [2]i32{}
	assert C.pipe(&fds[0]) == 0
	C.fcntl(int(fds[0]), C.F_SETFL, C.O_NONBLOCK)
	w.r = int(fds[0])
	stdatomic.store_i64(&w.w, i64(fds[1]))
}

// sw_pipe_at is sw_pipe with the read end on `fd`, whose file it closes. In one
// step: the number of a fd that is just closed may go to another thread's.
fn sw_pipe_at(mut w SwWait, fd int) {
	sw_pipe(mut w)
	assert C.dup2(w.r, fd) == fd
	C.close(w.r)
	w.r = fd
}

// sw_arm makes the wait of one command and answers whether it was accepted.
fn sw_arm(cmd u8, n int, mut out []u8, mut event_loop core.EventLoop) {
	mut s := unsafe { sw }
	mut w := unsafe { &s.waits[n] }
	w.shared = cmd in [`s`, `t`, `r`, `z`, `e`]
	w.again = cmd == `r`
	w.quits = cmd == `e`
	mut fd := int(stdatomic.load_i64(&s.pool_r))
	if cmd == `b` {
		fd = w.r // has its pipe already
	} else if !w.shared {
		sw_pipe(mut w)
		fd = w.r
	}
	ms := if cmd in [`d`, `t`, `r`, `e`] { sw_deadline_ms } else { 0 }
	mut ok := event_loop.watch_fd_stream(fd, .readable, sw_wake, voidptr(w),
		persistent: w.shared
		timeout_ms: ms
	)
	if cmd == `u` {
		ok = event_loop.watch_fd_stream(fd, .readable, sw_wake, voidptr(w)) && ok
	}
	if ok {
		stdatomic.add_i64(&s.accepted, 1)
	} else if !w.shared {
		C.close(fd)
	}
	out << if ok { u8(`+`) } else { u8(`-`) }
	sw_num(mut out, n)
	out << u8(`\n`)
}

// sw_lines is the ConnHandler of a connection taken over.
fn sw_lines(buf []u8, mut out []u8, client_fd int, _takeover_state voidptr, _worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	mut pos := 0
	for {
		mut end := pos
		for end < buf.len && buf[end] != `\n` {
			end++
		}
		if end == buf.len {
			return pos, core.Step.done
		}
		cmd := buf[pos]
		mut n := 0
		for i in pos + 1 .. end {
			n = n * 10 + int(buf[i] - `0`)
		}
		pos = end + 1
		match cmd {
			`p` {
				core.append_str(mut out, 'pong\n')
			}
			`x` {
				return pos, core.Step.close
			}
			`c` {
				mut s := unsafe { sw }
				event_loop.cancel_stream(unsafe { voidptr(&s.waits[n]) })
			}
			`b` {
				mut s := unsafe { sw }
				mut next := unsafe { &s.waits[n + 1] }
				sw_pipe_at(mut next, s.waits[n].r)
				sw_arm(cmd, n + 1, mut out, mut event_loop)
			}
			`j` {
				mut s := unsafe { sw }
				ok := event_loop.watch_fd_stream(s.waits[n - 1].r, .writable, sw_wake,
					unsafe { voidptr(&s.waits[n]) })
				core.append_str(mut out, if ok { 'accepted\n' } else { 'refused\n' })
			}
			`k` {
				mut s := unsafe { sw }
				ok := event_loop.watch_fd_stream(int(stdatomic.load_i64(&s.pool_r)), .readable,
					sw_wake, unsafe { voidptr(&s.waits[n]) },
					timeout_ms: sw_deadline_ms
				)
				core.append_str(mut out, if ok { 'accepted\n' } else { 'refused\n' })
			}
			`y` {
				mut s := unsafe { sw }
				ok := event_loop.watch_fd_stream(int(stdatomic.load_i64(&s.pool_r)), .readable,
					sw_wake, unsafe { voidptr(&s.waits[n]) },
					persistent: true
				)
				core.append_str(mut out, if ok { 'accepted\n' } else { 'refused\n' })
			}
			`z` {
				mut s := unsafe { sw }
				old := int(stdatomic.load_i64(&s.pool_r))
				C.close(int(stdatomic.load_i64(&s.pool_w)))
				mut fds := [2]i32{}
				C.pipe(&fds[0])
				C.fcntl(int(fds[0]), C.F_SETFL, C.O_NONBLOCK)
				assert C.dup2(int(fds[0]), old) == old // see sw_pipe_at
				C.close(int(fds[0]))
				stdatomic.store_i64(&s.pool_w, i64(fds[1]))
				sw_arm(cmd, n, mut out, mut event_loop)
			}
			`h` {
				mut s := unsafe { sw }
				mut w := unsafe { &s.waits[n] }
				w.shared = false
				sw_pipe(mut w)
				event_loop.watch_fd(w.r, .readable, sw_hands_over, voidptr(w))
				stdatomic.add_i64(&s.parked, 1)
				return pos, core.Step.suspend
			}
			`i` {
				mut s := unsafe { sw }
				event_loop.subscribe(sw_event, unsafe { voidptr(&s.waits[n]) })
				event_loop.wake_after(20)
				event_loop.watch_fd_persistent(int(stdatomic.load_i64(&s.pool_r)), .readable,
					sw_parked, unsafe { nil })
				stdatomic.add_i64(&s.parked, 1)
				return pos, core.Step.suspend
			}
			`a`, `A`, `B` {
				mut s := unsafe { sw }
				wait_ms := if cmd == `a` { sw_deadline_ms } else { 10 * sw_deadline_ms }
				next := if cmd == `B` { unsafe { nil } } else { unsafe { voidptr(&s.waits[n]) } }
				event_loop.watch_fd_persistent_deadline(int(stdatomic.load_i64(&s.pool_r)),
					.readable, sw_gives_up, next, wait_ms)
				stdatomic.add_i64(&s.parked, 1)
				return pos, core.Step.suspend
			}
			`l` {
				time.sleep(100 * time.millisecond)
			}
			`f` {
				for _ in 0 .. sw_flood {
					out << u8(`.`)
				}
				out << u8(`\n`)
			}
			`n` {
				mut s := unsafe { sw }
				key := unsafe { voidptr(&s.waits[n]) }
				none_fd := event_loop.watch_fd_stream(-1, .readable, sw_wake, key)
				own := event_loop.watch_fd_stream(client_fd, .writable, sw_wake, key)
				core.append_str(mut out, if none_fd || own { 'accepted\n' } else { 'refused\n' })
			}
			else {
				sw_arm(cmd, n, mut out, mut event_loop)
			}
		}
	}
	return pos, core.Step.done
}

// sw_hands_over is the continuation of the park of `h`: its fd goes on as a
// wait's.
fn sw_hands_over(mut out []u8, ready_fd int, _ready_fd_error bool, watch_payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { sw }
	w := unsafe { &SwWait(watch_payload) }
	mut b := u8(0)
	C.vanilla_read(ready_fd, &b, 1)
	ok := event_loop.watch_fd_stream(ready_fd, .readable, sw_wake, watch_payload)
	if ok {
		stdatomic.add_i64(&s.accepted, 1)
	}
	out << if ok { u8(`+`) } else { u8(`-`) }
	sw_num(mut out, w.n)
	out << u8(`\n`)
	return .done
}

// sw_gives_up is the continuation of the park of `a` and `A`: with a number, it makes
// that wait on the new shared fd at once.
fn sw_gives_up(mut out []u8, _ready_fd int, _ready_fd_error bool, payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if event_loop.reason() == .timeout {
		core.append_str(mut out, 'gave up\n')
		if payload == unsafe { nil } {
			return .done
		}
		sw_dial_anew()
		w := unsafe { &SwWait(payload) }
		if w.n > 0 {
			sw_arm(`s`, w.n, mut out, mut event_loop)
		}
	}
	return .done
}

// sw_event is the connection's wake fn: it counts the last call, and makes the
// wait of `i`.
fn sw_event(mut out []u8, _ready_fd int, _ready_fd_error bool, payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if event_loop.reason() == .closed {
		mut s := unsafe { sw }
		stdatomic.add_i64(&s.closed, 1)
	}
	if event_loop.reason() == .timeout {
		w := unsafe { &SwWait(payload) }
		sw_arm(`s`, w.n, mut out, mut event_loop)
	}
	return .done
}

// sw_parked is the continuation of a parked request.
fn sw_parked(mut res []u8, ready_fd int, _ready_fd_error bool, _payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut b := u8(0)
	if C.vanilla_read(ready_fd, &b, 1) != 1 {
		event_loop.watch_fd_persistent(ready_fd, .readable, sw_parked, unsafe { nil })
		return .suspend
	}
	core.append_str(mut res, 'HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nP:')
	res << b
	return .done
}

fn sw_handler(req []u8, mut res []u8, _client_fd int, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if req.len > 7 && req[5] == `p` && req[7] == `r` {
		mut s := unsafe { sw }
		stdatomic.add_i64(&s.parked, 1)
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&s.pool_r)), .readable, sw_parked,
			unsafe { nil })
		return .suspend
	}
	if req.len > 7 && req[5] == `p` {
		// GET /plain: a connection nobody took over has no such waits.
		mut s := unsafe { sw }
		ok := event_loop.watch_fd_stream(int(stdatomic.load_i64(&s.pool_r)), .readable, sw_wake,
			unsafe { voidptr(&s.waits[0]) },
			persistent: true
		)
		core.append_str(mut res, if ok { sw_accepted } else { sw_refused })
		return .done
	}
	if !core.queue_takeover(sw_lines, unsafe { nil }) {
		core.append_str(mut res, sw_501)
		return .close
	}
	event_loop.subscribe(sw_event, unsafe { nil })
	core.append_str(mut res, sw_101)
	return .done
}

fn sw_start(backend server.IOBackend) !&vtest.Harness {
	sw_reset()
	C.signal(C.SIGPIPE, C.SIG_IGN) // a write to a pipe the runtime closed fails instead
	mut fds := [2]i32{}
	if C.pipe(&fds[0]) != 0 {
		return error('pipe')
	}
	C.fcntl(int(fds[0]), C.F_SETFL, C.O_NONBLOCK) // see sw_wake
	mut s := unsafe { sw }
	stdatomic.store_i64(&s.pool_r, i64(fds[0]))
	stdatomic.store_i64(&s.pool_w, i64(fds[1]))
	return vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         sw_handler
		workers:         1
		// The io_uring workers count connections only under a limit.
		limits:          server.Limits{
			max_connections: 4096
		}
	})
}

// sw_open upgrades one connection and sends `lines`, then waits for `n`
// accepted waits. vtest has no clock: an engine that refuses them fails here,
// on the first `-`, instead of hanging.
fn sw_open(mut h vtest.Harness, lines string, n int) !vtest.Group {
	o := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  sw_up_req
					until: vtest.count('\r\n\r\n', 1)
				},
				vtest.Round{
					send:  lines.bytes()
					until: fn [n] (acc []u8) bool {
						return vtest.count('+', n)(acc) || vtest.count('\n-', 1)(acc)
					}
				},
			]
		},
	])!
	raw := o.conns[0].raw.bytestr()
	assert !raw.contains('\n-'), 'a wait was refused: ${raw}'
	return o.group
}

// sw_until waits, for at most two seconds, until `counter` reaches `want`.
fn sw_until(counter &i64, want i64) bool {
	for _ in 0 .. 2000 {
		if stdatomic.load_i64(counter) == want {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

fn sw_put(fd &i64, b u8) int {
	return C.vanilla_write(int(stdatomic.load_i64(fd)), &b, 1)
}

// sw_answer makes the wait n's own pipe readable; sw_reply is one reply on the
// shared fd. Both report whether the byte went in.
fn sw_answer(n int, b u8) bool {
	mut s := unsafe { sw }
	return sw_put(&s.waits[n].w, b) == 1
}

// sw_gone reports whether the runtime has closed the wait n's own pipe, or is
// about to: the ring lets go of a file with its next submission.
fn sw_gone(n int) bool {
	s := unsafe { sw }
	return sw_broken(&s.waits[n].w)
}

fn sw_broken(fd &i64) bool {
	for _ in 0 .. 2000 {
		if sw_put(fd, `a`) != 1 {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

fn sw_reply(b u8) bool {
	mut s := unsafe { sw }
	return sw_put(&s.pool_w, b) == 1
}

// sw_after is what the client received after the upgrade response.
fn sw_after(o vtest.Outcome) string {
	return o.conns[0].raw.bytestr().all_after('\r\n\r\n')
}

// sw_balanced is the contract's rule for the memory: as many last calls as
// waits accepted, no wait with two, and no .cancelled that broke its rules.
fn sw_balanced(backend server.IOBackend) {
	s := unsafe { sw }
	accepted := stdatomic.load_i64(&s.accepted)
	mut lasts := i64(0)
	for _ in 0 .. 2000 {
		lasts = stdatomic.load_i64(&s.ready) + stdatomic.load_i64(&s.timeout) +
			stdatomic.load_i64(&s.orphaned) + stdatomic.load_i64(&s.cancelled)
		if lasts == accepted {
			break
		}
		time.sleep(time.millisecond)
	}
	assert lasts == accepted, '${backend}: ${accepted} waits accepted, ${lasts} last calls'
	for i in 0 .. sw_max {
		assert stdatomic.load_i64(&s.waits[i].lasts) <= 1, '${backend}: the wait ${i} ended more than once'
	}
	assert stdatomic.load_i64(&s.bad) == 0, '${backend}: a .cancelled run had a fd, or armed a watch'
	assert stdatomic.load_i64(&s.late) == 0, "${backend}: .cancelled came after its connection's .closed"
}

// --- checks, the same on every worker ----------------------------------------

// Three waits, answered last to first; the connection answers `p` before any.
fn check_waits_do_not_park(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	g := sw_open(mut h, 'o0\no1\no2\n', 3)!
	h.send(g, 'p\n'.bytes(), vtest.count('pong\n', 1))!
	for n in [2, 0, 1] {
		assert sw_answer(n, `a`)
		h.wait(g, vtest.count('\n${n}:a\n', 1))!
	}
	o := h.wait(g, vtest.count(':a\n', 3))!
	assert sw_after(o) == '+0\n+1\n+2\npong\n2:a\n0:a\n1:a\n', '${backend}: ${sw_after(o)}'
	sw_balanced(backend)
}

// sw_max waits, all ready at once: as many answers.
fn check_many_waits(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut lines := ''
	for n in 0 .. sw_max {
		lines += 'o${n}\n'
	}
	g := sw_open(mut h, lines, sw_max)!
	for n in 0 .. sw_max {
		assert sw_answer(n, `a`)
	}
	o := h.wait(g, vtest.count(':a\n', sw_max))!
	for n in 0 .. sw_max {
		assert sw_after(o).contains('\n${n}:a\n'), '${backend}: the wait ${n} was not answered'
	}
	sw_balanced(backend)
}

// A continuation that waits again on the same fd, several times.
fn check_a_wait_of_several_steps(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	g := sw_open(mut h, 'o0\ns1\ns2\n', 3)!
	for i in 1 .. 4 {
		assert sw_answer(0, `m`)
		h.wait(g, vtest.count('0:m\n', i))!
	}
	assert sw_answer(0, `z`)
	h.wait(g, vtest.count('0:z\n', 1))!
	// On the shared fd: the one that reads on keeps its turn.
	for i in 1 .. 4 {
		assert sw_reply(`m`)
		h.wait(g, vtest.count('1:m\n', i))!
	}
	assert sw_reply(`z`)
	h.wait(g, vtest.count('1:z\n', 1))!
	assert sw_reply(`z`)
	o := h.wait(g, vtest.count(':z\n', 3))!
	assert sw_after(o).ends_with('1:z\n2:z\n'), '${backend}: ${sw_after(o)}'
	assert stdatomic.load_i64(&unsafe { sw }.empty) == 1 // 2, when 1 was done
	sw_balanced(backend)
}

// The same payload armed twice is one wait.
fn check_same_payload_is_one_wait(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	g := sw_open(mut h, 'u0\n', 1)!
	assert sw_answer(0, `a`)
	h.wait(g, vtest.count('0:a\n', 1))!
	o := h.send(g, 'p\n'.bytes(), vtest.count('pong\n', 1))!
	assert sw_after(o) == '+0\n0:a\npong\n', '${backend}: ${sw_after(o)}'
	// On another fd it is refused, and the wait stays as it was.
	h.send(g, 's1\no2\ny2\n'.bytes(), vtest.count('refused\n', 1))!
	assert sw_answer(2, `a`)
	h.wait(g, vtest.count('2:a\n', 1))!
	assert sw_reply(`a`)
	h.wait(g, vtest.count('1:a\n', 1))!
	sw_balanced(backend)
}

// Two waits of one connection on one shared fd, answered in order; then two
// more, the first of which is cancelled: its reply reaches nobody.
fn check_shared_fd_order(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	g := sw_open(mut h, 's0\ns1\n', 2)!
	assert sw_reply(`A`)
	h.wait(g, vtest.count(':A\n', 1))!
	assert sw_reply(`B`)
	h.wait(g, vtest.count(':B\n', 1))!
	h.send(g, 's2\ns3\nc2\np\n'.bytes(), vtest.count('pong\n', 1))!
	assert sw_reply(`C`)
	assert sw_until(&s.orphaned, 1), "${backend}: the cancelled wait's reply was not consumed for it"
	assert sw_reply(`D`)
	o := h.wait(g, vtest.count(':D\n', 1))!
	assert sw_after(o) == '+0\n+1\n0:A\n1:B\n+2\n+3\npong\n3:D\n', '${backend}: ${sw_after(o)}'
	assert stdatomic.load_i64(&s.cancelled) == 0
	sw_balanced(backend)
}

// A cancelled wait on a fd of its own: the runtime closes the fd, and the
// others on the connection go on.
fn check_cancel_request_owned(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	g := sw_open(mut h, 'o0\no1\nc0\nc0\n', 2)!
	assert sw_until(&s.cancelled, 1), '${backend}: no .cancelled'
	assert sw_gone(0), '${backend}: the fd of a cancelled wait is still open'
	assert sw_answer(1, `b`)
	o := h.wait(g, vtest.count('1:b\n', 1))!
	assert sw_after(o) == '+0\n+1\n1:b\n', '${backend}: ${sw_after(o)}'
	sw_balanced(backend)
}

// A client leaves with eight waits, half on the shared fd. The next one gets
// (in all likelihood) its fd number, and nothing that was meant for it.
fn check_client_leaves(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	mut srv := h.server_ref()
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	mut req := sw_up_req.clone()
	req << 'o0\ns1\no2\ns3\no4\ns5\no6\ns7\n'.bytes()
	sw_write_all(fd, req)
	assert sw_until(&s.accepted, 8)
	transport.close_fd(fd)
	assert sw_until(&srv.active_conns.n, 0), '${backend}: the connection outlived its client'
	assert sw_until(&s.closed, 1)
	assert sw_until(&s.cancelled, 4), '${backend}: ${stdatomic.load_i64(&s.cancelled)} of 4 .cancelled'
	for n in [0, 2, 4, 6] {
		assert sw_gone(n), '${backend}: the fd of the wait ${n} is still open'
	}
	assert C.fcntl(int(stdatomic.load_i64(&s.pool_r)), C.F_GETFD, 0) != -1, '${backend}: the runtime closed the shared fd'
	// The new client waits behind four replies that are still due.
	g := sw_open(mut h, 's8\no9\n', 2)!
	for i, b in 'ABCD'.bytes() {
		assert sw_reply(b)
		assert sw_until(&s.orphaned, i64(i) + 1), '${backend}: the reply ${i} was not consumed'
	}
	assert sw_reply(`E`)
	h.wait(g, vtest.count('8:E\n', 1))!
	assert sw_answer(9, `F`)
	o := h.wait(g, vtest.count('9:F\n', 1))!
	assert sw_after(o) == '+8\n+9\n8:E\n9:F\n', '${backend}: ${sw_after(o)}'
	assert stdatomic.load_i64(&s.replies) == 2
	sw_balanced(backend)
}

// Deadlines: on a fd of its own the .timeout run is the last call; on the
// shared fd the late reply is consumed for the wait that expired, and the
// wait made after it gets its own.
fn check_deadlines(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	g := sw_open(mut h, 'd0\nt1\n', 2)!
	h.wait(g, vtest.count('!\n', 2))!
	assert stdatomic.load_i64(&s.timeout) == 1 && stdatomic.load_i64(&s.expired) == 1
	h.send(g, 's2\n'.bytes(), vtest.count('+2\n', 1))!
	assert sw_reply(`L`)
	assert sw_until(&s.orphaned, 1), '${backend}: the late reply was not consumed for the wait that expired'
	assert sw_reply(`M`)
	o := h.wait(g, vtest.count('2:M\n', 1))!
	assert !sw_after(o).contains('L'), '${backend}: ${sw_after(o)}'
	sw_balanced(backend)
}

// A continuation that closes the connection ends the other waits with it.
fn check_close_from_a_continuation(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	g := sw_open(mut h, 'o0\no1\ns2\n', 3)!
	assert sw_answer(0, `q`)
	o := h.wait(g, fn (_ []u8) bool {
		return false // until the server closes
	})!
	assert sw_after(o).ends_with('0:q\n'), '${backend}: ${sw_after(o)}'
	assert sw_until(&s.cancelled, 1)
	assert sw_gone(1)
	assert sw_reply(`A`)
	sw_balanced(backend)
}

// Parked requests and waits on the same shared fd: replies in the order all of
// them were made, whichever came first there.
fn check_shared_with_parked_requests(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	mut parked := []vtest.Group{}
	park := fn [mut h] () !vtest.Group {
		return h.fire([vtest.Script{
			rounds: [
				vtest.Round{
					send:  sw_park_req
					until: fn (_ []u8) bool {
						return true
					}
				},
			]
		}])!.group
	}
	parked << park()! // alone on the fd, not in the queue
	assert sw_until(&s.parked, 1)
	g := sw_open(mut h, 's0\n', 1)!
	parked << park()!
	assert sw_until(&s.parked, 2)
	h.send(g, 's1\ns2\nc1\n'.bytes(), vtest.count('+2\n', 1))!
	assert sw_reply(`A`)
	h.wait(parked[0], vtest.count('P:A', 1))!
	assert sw_reply(`B`)
	h.wait(g, vtest.count('0:B\n', 1))!
	assert sw_reply(`C`)
	h.wait(parked[1], vtest.count('P:C', 1))!
	assert sw_reply(`D`)
	assert sw_until(&s.orphaned, 1)
	assert sw_reply(`E`)
	o := h.wait(g, vtest.count('2:E\n', 1))!
	assert sw_after(o) == '+0\n+1\n+2\n0:B\n2:E\n', '${backend}: ${sw_after(o)}'
	sw_balanced(backend)
	// The other way around: the client of a parked request behind a wait leaves,
	// and its reply is consumed for it.
	h.send(g, 's3\n'.bytes(), vtest.count('+3\n', 1))!
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	sw_write_all(fd, sw_park_req)
	assert sw_until(&s.parked, 3)
	transport.close_fd(fd)
	assert sw_until(&h.server_ref().active_conns.n, 3)
	h.send(g, 's4\n'.bytes(), vtest.count('+4\n', 1))!
	for b in 'FGH'.bytes() {
		assert sw_reply(b)
	}
	last := h.wait(g, vtest.count('4:H\n', 1))!
	assert sw_after(last).ends_with('3:F\n4:H\n'), '${backend}: ${sw_after(last)}'
	sw_balanced(backend)
}

// A continuation that goes on on another fd: from its own pipe, and from the
// shared one, whose next wait has its turn then.
fn check_a_wait_that_moves(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	g := sw_open(mut h, 'o0\ns1\ns2\n', 3)!
	assert sw_answer(0, `v`)
	h.wait(g, vtest.count('0:v\n', 1))!
	assert sw_reply(`v`)
	h.wait(g, vtest.count('1:v\n', 1))!
	assert sw_reply(`a`)
	h.wait(g, vtest.count('2:a\n', 1))!
	assert sw_answer(1, `a`)
	h.wait(g, vtest.count('1:a\n', 1))!
	assert sw_answer(0, `a`)
	o := h.wait(g, vtest.count(':a\n', 3))!
	assert sw_after(o).ends_with('0:v\n1:v\n2:a\n1:a\n0:a\n'), '${backend}: ${sw_after(o)}'
	sw_balanced(backend)
}

// Replies that come together, for two connections and for a wait cancelled in
// between: each answer goes out at once. And a second wait on a fd that is
// another's own is refused, and so is one that takes a shared fd for its own.
fn check_replies_that_come_together(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	a := sw_open(mut h, 's0\n', 1)!
	b := sw_open(mut h, 's1\n', 1)!
	h.send(a, 's2\ns3\nc3\n'.bytes(), vtest.count('+3\n', 1))!
	mut bytes := [u8(`A`), `B`, `C`]!
	assert C.vanilla_write(int(stdatomic.load_i64(&s.pool_w)), &bytes[0], 3) == 3
	h.wait(b, vtest.count('1:B\n', 1))!
	h.wait(a, vtest.count('0:A\n', 1))!
	h.wait(a, vtest.count('2:C\n', 1))! // the reply for 3 is not there yet
	assert sw_reply(`D`)
	assert sw_until(&s.orphaned, 1)
	h.send(b, 'o4\nj5\n'.bytes(), vtest.count('ed\n', 1))!
	assert sw_answer(4, `E`)
	h.wait(b, vtest.count('4:E\n', 1))!
	h.send(b, 's6\nk7\n'.bytes(), vtest.count('ed\n', 2))!
	time.sleep(2 * sw_deadline_ms * time.millisecond) // it is not there to expire
	assert sw_reply(`F`)
	o := h.wait(b, vtest.count('6:F\n', 1))!
	assert sw_after(o) == '+1\n1:B\n+4\nrefused\n4:E\n+6\nrefused\n6:F\n', '${backend}: ${sw_after(o)}'
	// The same from a continuation, about the fd it runs for.
	h.send(b, 'o8\ns10\ns11\n'.bytes(), vtest.count('+11\n', 1))!
	assert sw_answer(8, `f`)
	h.wait(b, vtest.count('8:f\n', 1))!
	assert stdatomic.load_i64(&s.bad) == 0, '${backend}: two waits have the same fd as their own'
	h.wait(b, vtest.count('9:F\n', 1))!
	assert sw_reply(`f`)
	h.wait(b, vtest.count('10:f\n', 1))!
	assert stdatomic.load_i64(&s.bad) == 0, '${backend}: a wait has a fd that others wait on as its own'
	assert sw_reply(`H`)
	h.wait(b, vtest.count('10:H\n', 1))!
	assert sw_reply(`I`)
	h.wait(b, vtest.count('11:I\n', 1))!
	sw_balanced(backend)
}

// What a continuation may do besides: open another wait on the number its fd
// had, and not park its connection.
fn check_what_a_continuation_may_do(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	g := sw_open(mut h, 'o0\no2\n', 2)!
	assert sw_answer(0, `e`)
	h.wait(g, vtest.count('0:e\n', 1))!
	assert sw_answer(1, `a`)
	h.wait(g, vtest.count('1:a\n', 1))!
	assert sw_answer(2, `w`)
	h.wait(g, vtest.count('2:w\n', 1))!
	h.send(g, 'p\n'.bytes(), vtest.count('pong\n', 1))!
	// The fd it tried to park on was not taken either.
	assert sw_reply(`a`)
	h.send(g, 's3\n'.bytes(), vtest.count('3:a\n', 1))!
	sw_balanced(backend)
}

// A continuation that cancels the wait behind it: on the shared fd, where its
// reply is there already, and on a fd of its own.
fn check_cancel_from_a_continuation(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	g := sw_open(mut h, 's0\ns1\ns2\no3\no4\n', 5)!
	mut bytes := [u8(`k`), `B`, `C`]!
	assert C.vanilla_write(int(stdatomic.load_i64(&s.pool_w)), &bytes[0], 3) == 3
	h.wait(g, vtest.count('2:C\n', 1))!
	assert stdatomic.load_i64(&s.orphaned) == 1
	assert sw_answer(3, `k`)
	o := h.wait(g, vtest.count('3:k\n', 1))!
	assert sw_until(&s.cancelled, 1)
	assert sw_gone(4)
	assert sw_after(o).ends_with('0:k\n2:C\n3:k\n'), '${backend}: ${sw_after(o)}'
	sw_balanced(backend)
}

// A connection that also parks: the fd of a park goes on as a wait, and a wait
// that closes the connection ends its park.
fn check_a_connection_that_parks_too(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	g := sw_open(mut h, 'o0\n', 1)!
	h.send(g, 'h1\n'.bytes(), vtest.count('+0\n', 1))!
	assert sw_until(&s.parked, 1)
	assert sw_answer(1, `.`)
	h.wait(g, vtest.count('+1\n', 1))!
	assert sw_answer(1, `a`)
	h.wait(g, vtest.count('1:a\n', 1))!
	h.send(g, 'h2\n'.bytes(), vtest.count('+0\n', 1))!
	assert sw_until(&s.parked, 2)
	assert sw_answer(0, `q`)
	o := h.wait(g, fn (_ []u8) bool {
		return false // until the server closes
	})!
	assert o.conns[0].eof
	assert sw_after(o) == '+0\n+1\n1:a\n0:q\n', '${backend}: ${sw_after(o)}'
	assert sw_gone(2) // the park's fd was closed
	// Its client stays open, and the server may wait for it that long.
	clock := time.new_stopwatch()
	for stdatomic.load_i64(&s.closed) == 0
		&& clock.elapsed().milliseconds() < core.staged_close_ms + 2000 {
		time.sleep(time.millisecond)
	}
	assert stdatomic.load_i64(&s.closed) == 1, '${backend}: no .closed'
	sw_balanced(backend)
}

// A wait made on the shared fd when that fd's event is read already, and yet to
// be served: it comes after the one that was there.
fn check_a_wait_made_behind_an_event(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	a := sw_open(mut h, 's0\n', 1)!
	b := sw_open(mut h, 'o1\n', 1)!
	h.send(a, 'l\n'.bytes(), vtest.count('+0\n', 1))!
	time.sleep(20 * time.millisecond) // the worker is busy: what follows is one batch
	h.send(b, 's2\n'.bytes(), vtest.count('+1\n', 1))!
	assert sw_reply(`A`)
	h.wait(b, vtest.count('+2\n', 1))!
	h.wait(a, vtest.count('0:A\n', 1))!
	assert sw_reply(`B`)
	h.wait(b, vtest.count('2:B\n', 1))!
	assert sw_answer(1, `a`)
	h.wait(b, vtest.count('1:a\n', 1))!
	sw_balanced(backend)
}

// Deadlines of several waits of one connection, one of them answered first and
// one cancelled: the others keep theirs. One on the shared fd waits on after
// its deadline, and still gets the reply that is its own.
fn check_deadlines_are_each_their_own(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	g := sw_open(mut h, 'd0\nd1\nd2\nd3\no4\nd5\nc0\nr6\ns7\n', 8)!
	o := h.wait(g, vtest.count('!\n', 5))!
	for n in [1, 2, 3, 5, 6] {
		assert sw_after(o).contains('\n${n}!\n'), '${backend}: ${sw_after(o)}'
	}
	assert sw_answer(4, `a`)
	h.wait(g, vtest.count('4:a\n', 1))!
	assert sw_reply(`A`)
	h.wait(g, vtest.count('6:A\n', 1))!
	assert sw_reply(`B`)
	last := h.wait(g, vtest.count('7:B\n', 1))!
	assert vtest.count('!\n', 5)(last.conns[0].raw) && !vtest.count('!\n', 6)(last.conns[0].raw)
	assert stdatomic.load_i64(&s.orphaned) == 0
	assert stdatomic.load_i64(&s.timeout) == 4 && stdatomic.load_i64(&s.cancelled) == 1
	sw_balanced(backend)
}

// The application closes a fd that a wait is still on, and its number is the
// next pipe's. The wait gets its last call and its connection closes.
fn check_fd_closed_under_a_wait(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	other := sw_open(mut h, 'o5\n', 1)!
	g := sw_open(mut h, 'o0\n', 1)!
	h.send(g, 'b0\n'.bytes(), fn (_ []u8) bool {
		return false // until the server closes
	})!
	assert sw_until(&s.cancelled, 2), '${backend}: ${stdatomic.load_i64(&s.cancelled)} of 2 .cancelled'
	assert sw_gone(1), '${backend}: the fd of the wait 1 is still open'
	assert sw_answer(5, `a`)
	h.wait(other, vtest.count('5:a\n', 1))!
	// The shared one, with a reply due to nobody: that wait ends too, and its
	// connection has nothing to do with it any more.
	assert sw_until(&s.closed, 1)
	stdatomic.store_i64(&s.closed, 0) // of another connection (sw_wake, late)
	h.send(other, 's6\nc6\n'.bytes(), vtest.count('+6\n', 1))!
	last := sw_open(mut h, 'z7\n', 1)!
	assert sw_until(&s.cancelled, 3)
	assert sw_reply(`a`)
	h.wait(last, vtest.count('7:a\n', 1))!
	h.send(other, 'p\n'.bytes(), vtest.count('pong\n', 1))!
	sw_balanced(backend)
}

// A deadline makes a continuation give the shared fd up: it closes it, and
// another file gets the number. The runtime does not hold on to the old one, nor
// reads the new one for a reply that cannot come; and the connection, whose wait
// or park it was, goes on.
fn check_a_shared_fd_given_up(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	g := sw_open(mut h, 'e0\n', 1)!
	h.wait(g, vtest.count('0!\n', 1))!
	assert sw_broken(&s.old_w), '${backend}: the fd that a wait closed is still open'
	assert sw_reply(`X`)
	time.sleep(20 * time.millisecond)
	h.send(g, 's1\n'.bytes(), vtest.count('1:X\n', 1))!
	assert sw_until(&s.cancelled, 1), '${backend}: no last call for the wait whose fd is closed'
	assert stdatomic.load_i64(&s.orphaned) == 0
	C.close(int(stdatomic.load_i64(&s.old_w)))
	o := h.send(g, 'a0\no2\ns3\n'.bytes(), fn (acc []u8) bool {
		return vtest.count('3\n', 1)(acc)
	})!
	assert sw_after(o).ends_with('gave up\n+2\n+3\n'), '${backend}: ${sw_after(o)}'
	assert sw_broken(&s.old_w), '${backend}: the fd that a park closed is still open'
	assert sw_reply(`Y`)
	h.wait(g, vtest.count('3:Y\n', 1))!
	assert sw_answer(2, `b`)
	h.wait(g, vtest.count('2:b\n', 1))!
	// The wait on the new fd made by the continuation that closed the old one,
	// where no wait had been before.
	h.stop()
	h = sw_start(backend)!
	j := sw_open(mut h, 'o0\n', 1)!
	h.send(j, 'a1\n'.bytes(), vtest.count('+1\n', 1))!
	time.sleep(20 * time.millisecond)
	assert stdatomic.load_i64(&s.cancelled) == 0, '${backend}: the wait on the new fd ended with the old one'
	assert sw_reply(`Z`)
	h.wait(j, vtest.count('1:Z\n', 1))!
	assert sw_answer(0, `c`)
	h.wait(j, vtest.count('0:c\n', 1))!
	// The app closed it before the deadline. The first to give up makes no other,
	// so the second still has its own deadline.
	h.stop()
	h = sw_start(backend)!
	first := sw_open(mut h, 'o2\n', 1)!
	h.send(first, 'B0\n'.bytes(), fn (_ []u8) bool {
		return true
	})!
	assert sw_until(&s.parked, 1)
	k := sw_open(mut h, 'o0\n', 1)!
	h.send(k, 'A1\n'.bytes(), fn (_ []u8) bool {
		return true
	})!
	assert sw_until(&s.parked, 2)
	C.close(int(stdatomic.load_i64(&s.pool_r)))
	h.wait(first, vtest.count('gave up\n', 1))!
	h.wait(k, vtest.count('+1\n', 1))!
	time.sleep(20 * time.millisecond)
	assert stdatomic.load_i64(&s.cancelled) == 0, '${backend}: the wait on the new fd ended with the closed one'
	assert sw_reply(`W`)
	h.wait(k, vtest.count('1:W\n', 1))!
	assert sw_answer(0, `d`)
	h.wait(k, vtest.count('0:d\n', 1))!
	assert sw_answer(2, `y`)
	h.wait(first, vtest.count('2:y\n', 1))!
	sw_balanced(backend)
}

// The same, for a connection with more to do with the engine: what it had open
// there has one last call each, and that before its .closed.
fn check_a_connection_on_a_closed_fd(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	// It makes the wait 0 again before the worker told it that it was over.
	g := sw_open(mut h, 's0\ns1\n', 2)!
	h.send(g, 'z2\ns0\n'.bytes(), fn (_ []u8) bool {
		return false // until the server closes
	})!
	assert sw_until(&s.cancelled, 2)
	assert sw_reply(`a`) // the wait 2's, which nobody waits for any more
	assert sw_until(&s.orphaned, 1)
	sw_balanced(backend)
	// It is parked there too, before its wait.
	stdatomic.store_i64(&s.closed, 0)
	parked := sw_open(mut h, 'i4\n', 1)!
	last := sw_open(mut h, 'z5\n', 1)!
	h.wait(parked, fn (_ []u8) bool {
		return false
	})!
	assert sw_until(&s.cancelled, 3)
	assert sw_reply(`a`)
	h.wait(last, vtest.count('5:a\n', 1))!
	sw_balanced(backend)
}

// A client that does not read, with bytes waiting for its socket: the answers
// go behind them, and all of it arrives. A close from a continuation then sends
// it all first.
fn check_answers_behind_a_pending_write(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(fd)
	}
	sw_write_all(fd, sw_up_req)
	sw_write_all(fd, 'o0\no1\no2\nf\n'.bytes())
	assert sw_until(&s.accepted, 3)
	time.sleep(20 * time.millisecond) // the flush stops at a full socket
	assert sw_answer(0, `a`)
	assert sw_until(&s.replies, 1)
	assert sw_answer(1, `q`)
	assert sw_until(&s.replies, 2)
	assert sw_until(&s.cancelled, 1), '${backend}: the wait of a connection that is closing was left open'
	mut got := []u8{cap: sw_flood + 1024}
	mut buf := []u8{len: 65536}
	for _ in 0 .. 5000 {
		n := C.vanilla_read(fd, buf.data, u64(buf.len))
		if n > 0 {
			got << buf[..n]
		} else if n == 0 {
			break
		} else {
			time.sleep(time.millisecond)
		}
	}
	assert got.len > sw_flood, '${backend}: ${got.len} bytes arrived'
	assert got[got.len - 10..].bytestr() == '.\n0:a\n1:q\n'
	sw_balanced(backend)
}

fn sw_write_all(fd int, bytes []u8) {
	mut sent := 0
	for _ in 0 .. 2000 { // the connect may still be in flight
		n := C.vanilla_write(fd, unsafe { &bytes[sent] }, u64(bytes.len - sent))
		if n > 0 {
			sent += n
		}
		if sent == bytes.len {
			return
		}
		time.sleep(time.millisecond)
	}
	assert false, 'could not write to the server'
}

// What is refused, and a connection nobody took over.
fn check_refusals(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	g := sw_open(mut h, 'n0\n', 0)!
	o := h.wait(g, vtest.count('ed\n', 1))!
	assert sw_after(o) == 'refused\n', '${backend}: ${sw_after(o)}'
	plain := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: sw_plain_req
			}]
		},
	])!
	assert plain.conns[0].raw.bytestr() == sw_refused
	assert stdatomic.load_i64(&s.cancelled) == 0, '${backend}: a wait that was refused had a last call'
}

// shutdown() waits for three waits; their answers go out.
fn check_shutdown_waits(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	g := sw_open(mut h, 'o0\ns1\no2\n', 3)!
	mut srv := h.server_ref()
	stopped := chan i64{cap: 1}
	t0 := time.sys_mono_now()
	spawn fn [mut srv, stopped, t0] () {
		srv.shutdown(5000)
		stopped <- i64(time.sys_mono_now() - t0) / 1_000_000
	}()
	time.sleep(150 * time.millisecond)
	assert stopped.len == 0, '${backend}: shutdown() did not wait for the open waits'
	assert sw_answer(0, `a`)
	assert sw_reply(`a`)
	assert sw_answer(2, `a`)
	h.wait(g, vtest.count(':a\n', 3))!
	ms := <-stopped
	assert ms < 4000, '${backend}: shutdown() took ${ms} ms, and nothing was left to wait for'
	sw_balanced(backend)
}

// shutdown() with no grace: a hundred open waits, half on the shared fd. No
// continuation runs for a reply, each gets .cancelled, and the shared fd stays
// open.
fn check_shutdown_cancels(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	mut lines := ''
	for n in 0 .. 100 {
		lines += if n % 2 == 0 { 'o${n}\n' } else { 's${n}\n' }
	}
	sw_open(mut h, lines, 100)!
	h.server_ref().shutdown(0)
	assert sw_until(&s.cancelled, 100), '${backend}: ${stdatomic.load_i64(&s.cancelled)} of 100 .cancelled'
	assert C.fcntl(int(stdatomic.load_i64(&s.pool_r)), C.F_GETFD, 0) != -1, '${backend}: the runtime closed the shared fd'
	assert sw_gone(0)
	sw_reply(`a`)
	time.sleep(50 * time.millisecond)
	assert stdatomic.load_i64(&s.replies) == 0, '${backend}: a continuation ran for a reply after shutdown()'
	sw_balanced(backend)
}

fn sw_all(backend server.IOBackend) ! {
	$if tinyc {
		eprintln('[test] takeover is inert under tcc; skipping')
		return
	}
	check_waits_do_not_park(backend)!
	check_many_waits(backend)!
	check_a_wait_of_several_steps(backend)!
	check_same_payload_is_one_wait(backend)!
	check_shared_fd_order(backend)!
	check_cancel_request_owned(backend)!
	check_client_leaves(backend)!
	check_deadlines(backend)!
	check_close_from_a_continuation(backend)!
	check_shared_with_parked_requests(backend)!
	check_a_wait_that_moves(backend)!
	check_replies_that_come_together(backend)!
	check_what_a_continuation_may_do(backend)!
	check_cancel_from_a_continuation(backend)!
	check_a_connection_that_parks_too(backend)!
	check_a_wait_made_behind_an_event(backend)!
	check_deadlines_are_each_their_own(backend)!
	check_fd_closed_under_a_wait(backend)!
	check_answers_behind_a_pending_write(backend)!
	check_refusals(backend)!
	check_shutdown_waits(backend)!
}

// A connection about to close, for a fd closed under one of its waits, has read
// half a reply on the shared fd. The other half is not the next wait's.
fn check_half_a_reply_of_a_connection_on_a_closed_fd(backend server.IOBackend) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	half := sw_open(mut h, 's0\no1\n', 2)!
	other := sw_open(mut h, 's5\n', 1)!
	assert sw_reply(`g`)
	h.wait(half, fn (_ []u8) bool {
		return false // until the server closes
	})!
	assert sw_until(&s.cancelled, 2) // the waits 1 and 2
	assert sw_reply(`a`)
	assert sw_reply(`b`)
	o := h.wait(other, vtest.count('5:', 1))!
	assert sw_after(o).contains('5:b\n'), '${backend}: the wait 5 got ${sw_after(o)}'
	assert sw_until(&s.orphaned, 1)
	sw_balanced(backend)
}

// The shared connection is closed and made anew in the continuation of its first
// wait, and the new one gets the number (vanilla#461). The waits behind it were
// owed replies of the old one, which cannot come: they end, and what the new one
// sends is for the wait made on it.
fn check_a_shared_fd_made_anew(backend server.IOBackend, how u8) ! {
	mut h := sw_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { sw }
	g := sw_open(mut h, 's0\ns1\nc1\n', 2)!
	other := sw_open(mut h, 's5\n', 1)!
	assert sw_reply(how)
	assert sw_until(&s.cancelled, 2), '${backend}: ${stdatomic.load_i64(&s.cancelled)} of 2 .cancelled'
	h.wait(other, fn (_ []u8) bool {
		return false // until the server closes: its wait cannot be answered
	})!
	assert sw_reply(`a`)
	n := if how == `n` { 0 } else { 2 }
	h.wait(g, vtest.count('${n}:a\n', 1))!
	assert stdatomic.load_i64(&s.orphaned) == 0, '${backend}: a wait of the old connection took a reply of the new one'
	sw_balanced(backend)
}

fn test_epoll_a_connection_on_a_closed_fd() ! {
	$if linux && !tinyc {
		check_a_connection_on_a_closed_fd(.epoll)!
		check_half_a_reply_of_a_connection_on_a_closed_fd(.epoll)!
	}
}

fn test_epoll_stream_watches() ! {
	$if linux {
		sw_all(.epoll)!
	}
}

fn test_kqueue_a_connection_on_a_closed_fd() ! {
	$if macos && !tinyc {
		check_a_connection_on_a_closed_fd(.kqueue)!
		check_half_a_reply_of_a_connection_on_a_closed_fd(.kqueue)!
	}
}

fn test_kqueue_a_shared_fd_made_anew() ! {
	$if macos && !tinyc {
		check_a_shared_fd_made_anew(.kqueue, `n`)!
		check_a_shared_fd_made_anew(.kqueue, `N`)!
	}
}

fn test_kqueue_stream_watches() ! {
	$if macos {
		sw_all(.kqueue)!
	}
}

fn test_epoll_shutdown_cancels_stream_watches() ! {
	$if linux && !tinyc {
		check_shutdown_cancels(.epoll)!
	}
}

fn test_kqueue_shutdown_cancels_stream_watches() ! {
	$if macos && !tinyc {
		check_shutdown_cancels(.kqueue)!
	}
}

fn test_iouring_stream_watches() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		sw_all(.io_uring)!
	}
}

fn test_iouring_a_connection_on_a_closed_fd() ! {
	$if linux && !tinyc {
		if !vtest.iouring_ready()! {
			return
		}
		check_a_connection_on_a_closed_fd(.io_uring)!
		check_half_a_reply_of_a_connection_on_a_closed_fd(.io_uring)!
	}
}

fn test_iouring_a_shared_fd_given_up() ! {
	$if linux && !tinyc {
		if !vtest.iouring_ready()! {
			return
		}
		check_a_shared_fd_given_up(.io_uring)!
	}
}

fn test_epoll_a_shared_fd_given_up() ! {
	$if linux && !tinyc {
		check_a_shared_fd_given_up(.epoll)!
	}
}

fn test_iouring_shutdown_cancels_stream_watches() ! {
	$if linux && !tinyc {
		if !vtest.iouring_ready()! {
			return
		}
		check_shutdown_cancels(.io_uring)!
	}
}
