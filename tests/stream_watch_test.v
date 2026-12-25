// Waits that do not park their connection (vanilla#141): watch_fd_stream and
// cancel_stream, on the workers that take connections over. The protocol
// here is lines, not HTTP/2: what is checked is the engine's contract, as the
// comments of core.EventLoop.watch_fd_stream state it.
//
// GET /up hands the connection over to sw_lines, which takes one command per
// line (N is the wait's number, 0..sw_max):
//   o N — waits on a pipe of its own (request-owned)
//   d N — the same, for at most sw_deadline_ms
//   s N — waits on the check's shared fd (persistent), as on a pooled
//         database connection
//   t N — the same, for at most sw_deadline_ms
//   u N — makes the wait N twice over, with the same payload
//   c N — cancels the wait N
//   n   — tries the fds that are refused
//   p   — answers `pong`
//   x   — closes the connection
// A command that arms answers `+N` when the wait was accepted, `-N` when not.
// A continuation answers `N:B` with the byte B that it read (`m` on a pipe of
// its own: it answers and waits on; `q`: it closes the connection), or `N!`
// when its deadline passed.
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
fn C.fcntl(fd int, cmd int, arg int) int
fn C.signal(sig int, handler voidptr) voidptr
fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int

const sw_max = 128
const sw_deadline_ms = 40
const sw_up_req = 'GET /up HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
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
	replies   i64 // runs that answered a client
	closed    i64 // connections' .closed
	late      i64 // .cancelled runs after their connection's .closed
	bad       i64 // .cancelled runs with a fd, or that could arm a watch
	pool_r    i64 = -1
	pool_w    i64 = -1
}

const sw = &SwShared{}

fn sw_reset() {
	mut s := unsafe { sw }
	for i in 0 .. sw_max {
		s.waits[i].n = i
		s.waits[i].shared = false
		w := stdatomic.load_i64(&s.waits[i].w)
		if w >= 0 {
			C.close(int(w))
		}
		stdatomic.store_i64(&s.waits[i].w, -1)
		stdatomic.store_i64(&s.waits[i].lasts, 0)
	}
	for p in [&s.accepted, &s.ready, &s.timeout, &s.orphaned, &s.cancelled, &s.expired, &s.replies,
		&s.closed, &s.late, &s.bad] {
		stdatomic.store_i64(p, 0)
	}
	for p in [&s.pool_r, &s.pool_w] {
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
		if w.shared {
			stdatomic.add_i64(&s.expired, 1) // the reply is still due
		} else {
			C.close(ready_fd)
			sw_last(mut w, &s.timeout)
		}
		return .done
	}
	mut b := u8(0)
	C.vanilla_read(ready_fd, &b, 1)
	if reason == .orphaned {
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
	if !w.shared {
		C.close(ready_fd)
	}
	sw_last(mut w, &s.ready)
	return if b == `q` { core.Step.close } else { core.Step.done }
}

// sw_arm makes the wait of one command and answers whether it was accepted.
fn sw_arm(cmd u8, n int, mut out []u8, mut event_loop core.EventLoop) {
	mut s := unsafe { sw }
	mut w := unsafe { &s.waits[n] }
	w.shared = cmd == `s` || cmd == `t`
	mut fd := int(stdatomic.load_i64(&s.pool_r))
	if !w.shared {
		mut fds := [2]i32{}
		if C.pipe(&fds[0]) != 0 {
			return
		}
		fd = int(fds[0])
		stdatomic.store_i64(&w.w, i64(fds[1]))
	}
	ms := if cmd == `d` || cmd == `t` { sw_deadline_ms } else { 0 }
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

// sw_event is the connection's wake fn: it only counts the last call.
fn sw_event(mut _out []u8, _ready_fd int, _ready_fd_error bool, _payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if event_loop.reason() == .closed {
		mut s := unsafe { sw }
		stdatomic.add_i64(&s.closed, 1)
	}
	return .done
}

fn sw_handler(req []u8, mut res []u8, _client_fd int, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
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
	mut s := unsafe { sw }
	stdatomic.store_i64(&s.pool_r, i64(fds[0]))
	stdatomic.store_i64(&s.pool_w, i64(fds[1]))
	return vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         sw_handler
		workers:         1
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
	assert !sw_answer(0, `a`), '${backend}: the fd of a cancelled wait is still open'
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
	mut sent := 0
	for _ in 0 .. 2000 { // the connect may still be in flight
		n := C.vanilla_write(fd, unsafe { &req[sent] }, u64(req.len - sent))
		if n > 0 {
			sent += n
		}
		if sent == req.len {
			break
		}
		time.sleep(time.millisecond)
	}
	assert sw_until(&s.accepted, 8)
	transport.close_fd(fd)
	assert sw_until(&srv.active_conns.n, 0), '${backend}: the connection outlived its client'
	assert sw_until(&s.closed, 1)
	assert sw_until(&s.cancelled, 4), '${backend}: ${stdatomic.load_i64(&s.cancelled)} of 4 .cancelled'
	for n in [0, 2, 4, 6] {
		assert !sw_answer(n, `a`), '${backend}: the fd of the wait ${n} is still open'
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
	assert !sw_answer(1, `a`)
	assert sw_reply(`A`)
	sw_balanced(backend)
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
// continuation runs for a reply, and the shared fd stays open. The last calls
// need the worker's stop step (the drain()/shutdown() contract): until it is
// there, only the first half of this holds.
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
	assert !sw_answer(0, `a`)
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
	check_refusals(backend)!
	check_shutdown_waits(backend)!
}

fn test_epoll_stream_watches() ! {
	$if linux {
		sw_all(.epoll)!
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
