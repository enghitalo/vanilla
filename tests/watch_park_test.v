// suite: one-at-a-time io_uring
// A request parked on a watched fd (event_loop.watch_fd + .suspend), end to
// end, on the backends that resume a client's request from a watch whatever
// the platform offers: epoll on Linux, kqueue on macOS, IOCP on Windows. Only
// pipes (on Windows, connected sockets: testkit/windows) and the client's own
// socket are watched, so every check is the same on all of them (vanilla#154
// lists what the kqueue runtime got wrong):
//
//   - requests pipelined behind a parked one, in the same write or a later
//     one, are answered after it, in order;
//   - a parked client that leaves frees its slot at once, and its
//     request-owned fd is closed;
//   - what a client sent before its FIN is still answered once the park ends;
//   - on epoll, that and nothing else decides what a FIN does to a parked
//     request: not the event it comes on, nor a response still going out (#429);
//   - a caller-owned fd (watch_fd_persistent) outlives the client parked on
//     it: the reply still due is consumed by an orphaned run, and the next
//     request on that fd gets its own reply;
//   - a caller-owned fd whose peer hangs up while nobody waits on it is left
//     alone;
//   - a request parked on its own socket's writability resumes, and the
//     worker sleeps afterwards; an upload pipelined behind it is read whole;
//   - a .suspend that armed no watch sends what was appended, then closes;
//   - unless it is a continuation's, with other requests parked behind it on
//     its fd: it keeps its place there, and its reply stays its own;
//   - but not when it tried to watch and was refused: it has read its reply
//     and stepped away, so the next request's reply is not its own (#414);
//   - a second watch from one call ends the first (#415): its request-owned
//     fd is closed and its continuation never runs (stale_watch_slot_test.v
//     has the next client on the connection's number). A fd below 0 is no
//     watch: the first one stays the call's;
//   - a continuation that appends and parks again has that piece sent at once;
//   - a request that dials out (transport.dial_addr) parks on the connect, and
//     resumes when it is done or has failed;
//   - a clientless watch armed in on_worker_start runs when its fd is ready,
//     as often as it watches again, and its fd is closed once it is done;
//   - one fd that every worker watches reports to every one of them.
//
// io_uring runs them too.
//
// The raw-socket checks read until the server closes, with no deadline of
// their own, like the rest of the suite: a hang is a failure, and the CI
// job's time limit catches it.
import time
import sync.stdatomic
import core
import server
import socket
import transport
import testkit
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <time.h>
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.pipe(fds &i32) int
fn C.close(fd int) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.vanilla_poll(fds voidptr, nfds u64, timeout int) int
fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.vanilla_send(fd int, buf voidptr, n u64, flags int) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int
fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int
fn C.signal(sig int, handler voidptr) voidptr
fn C.clock_gettime(clk int, ts &C.timespec) int

const wp_wait_req = 'GET /wait HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const wp_ok_req = 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const wp_pool_req = 'GET /pool HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const wp_self_req = 'GET /self HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const wp_big_req = 'GET /big HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const wp_nap_req = 'GET /nap HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const wp_nowatch_req = 'GET /nowatch HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const wp_stream_req = 'GET /stream HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const wp_queued_req = 'GET /queued HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const wp_refused_req = 'GET /refused HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()

const wp_moved_req = 'GET /moved HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const wp_moved_back_req = 'GET /moved-back HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const wp_two_req = 'GET /two HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const wp_two_none_req = 'GET /two-none HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const wp_two_done_req = 'GET /two-done HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()

const wp_dial_failed = 'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n'.bytes()
const wp_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok'.bytes()
const wp_waited = 'HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: keep-alive\r\n\r\nwaited'.bytes()
const wp_self = 'HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: keep-alive\r\n\r\nself'.bytes()
const wp_nowatch = 'HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nnowatch'.bytes()
const wp_500 = 'HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'.bytes()
// /pool answers with the one byte its continuation read from the pooled fd.
const wp_pool_head = 'HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: keep-alive\r\n\r\n'.bytes()
// /stream: a chunked response, one 1-byte chunk per step.
const wp_stream_head = 'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: keep-alive\r\n\r\n'.bytes()
const wp_chunk_head = '1\r\n'.bytes()
const wp_chunk_tail = '\r\n'.bytes()
const wp_last_chunk = '0\r\n\r\n'.bytes()

// /big: more than the two sockets hold, so the rest waits for the client.
const wp_big_len = 6 * 1024 * 1024
const wp_big_head = 'HTTP/1.1 200 OK\r\nContent-Length: 6291456\r\nConnection: keep-alive\r\n\r\n'.bytes()
const wp_nap = time.Duration(60 * time.millisecond)

const wp_msg_nosignal = $if linux { C.MSG_NOSIGNAL } $else { 0 }

// How long a check watches the server's CPU time, and how much of it an idle
// server may use: a third. A worker that spins uses all of it.
const wp_idle_ms = 300
const wp_idle_cpu_ms = wp_idle_ms / 3

// WpState is what the handler (a worker thread) and the checks (the test
// thread) share, every field read and written atomically. The servers run
// one worker, and one check at a time.
struct WpState {
mut:
	parked  i64 // requests that parked so far
	wait_w  i64 // write end of the pipe the last /wait or /stream parked on
	pool_r  i64 // the caller-owned fd /pool parks on, and its other end
	pool_w  i64
	orphans i64 // /pool continuations that ran orphaned
	lazy    i64 // runs of the first /queued continuation
	behind  i64 // replies a /queued continuation answered
	bg_r    i64 // the fd wp_on_start watches, with no client
	bg_runs i64 // runs of its continuation
	bg_last i64 // the byte the last one read
	first_w i64 // /two*: write end of the pipe the call watched first
	first   i64 // runs of that watch's continuation
}

const wp = &WpState{}

fn wp_reset() {
	mut s := unsafe { wp }
	stdatomic.store_i64(&s.parked, 0)
	stdatomic.store_i64(&s.wait_w, -1)
	stdatomic.store_i64(&s.pool_r, -1)
	stdatomic.store_i64(&s.pool_w, -1)
	stdatomic.store_i64(&s.orphans, 0)
	stdatomic.store_i64(&s.lazy, 0)
	stdatomic.store_i64(&s.behind, 0)
	stdatomic.store_i64(&s.bg_r, -1)
	stdatomic.store_i64(&s.bg_runs, 0)
	stdatomic.store_i64(&s.bg_last, 0)
	stdatomic.store_i64(&s.first_w, -1)
	stdatomic.store_i64(&s.first, 0)
}

// wp_target_is reports whether the request line's target is exactly `target`.
fn wp_target_is(req []u8, target string) bool {
	mut sp := 0
	for sp < req.len && req[sp] != ` ` {
		sp++
	}
	start := sp + 1
	if req.len < start + target.len + 1 {
		return false
	}
	for i in 0 .. target.len {
		if req[start + i] != target[i] {
			return false
		}
	}
	return req[start + target.len] == ` `
}

// wp_handler serves these routes:
//   /wait    — parks on a pipe of its own (request-owned); the check makes it
//              readable, and the continuation answers wp_waited
//   /pool    — parks on the check's caller-owned fd (watch_fd_persistent) and
//              answers the byte its continuation read there
//   /queued  — parks on that fd too, one request behind the other, and
//              answers the byte its continuation read there; the first one's
//              continuation suspends without a watch on its first run (a
//              contract violation on purpose)
//   /refused — parks on that fd too; its continuation reads its reply, then
//              steps to a fd that is none (a watch the worker refuses) and
//              suspends all the same
//   /moved   — parks on that fd too; see wp_moved_step (/moved-back)
//   /self    — parks on its own socket's writability, then answers wp_self
//   /nowatch — appends wp_nowatch and suspends without a watch (a contract
//              violation on purpose)
//   /stream  — a chunked response: the head and a first chunk at once, then
//              one chunk per byte the check writes, `e` ending it
//   /two*    — two watches from one call: a pipe of its own (first_w), then
//              /two another one (wait_w), /two-none and /two-done a fd that is
//              none. /two-done answers wp_ok and returns .done, the others
//              suspend
//   /dial/P  — connects to port P on loopback, parked, and answers wp_ok, or
//              wp_dial_failed
//   /big     — wp_big_head and wp_big_len bytes, .done
//   /nap     — holds the worker for wp_nap, then wp_ok: what other clients
//              send meanwhile reaches it in one event
//   other    — wp_ok, .done
fn wp_handler(req []u8, mut res []u8, client_fd int, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { wp }
	if wp_target_is(req, '/wait') || wp_target_is(req, '/stream') {
		stream := wp_target_is(req, '/stream')
		mut fds := [2]i32{} // C ints: V int is 64-bit
		if C.pipe(&fds[0]) != 0 {
			res << wp_500
			return .close
		}
		if stream {
			res << wp_stream_head
			res << wp_chunk_head
			res << `A`
			res << wp_chunk_tail
		}
		stdatomic.store_i64(&s.wait_w, i64(fds[1]))
		event_loop.watch_fd(int(fds[0]), .readable, if stream {
			wp_stream_step
		} else {
			wp_wait_done
		},
			unsafe { nil })
		stdatomic.add_i64(&s.parked, 1)
		return .suspend
	}
	if req.len > 8 && req[5] == `t` && req[6] == `w` && req[7] == `o` {
		mut fds := [2]i32{}
		C.pipe(&fds[0])
		event_loop.watch_fd(int(fds[0]), .readable, wp_first_done, unsafe { nil })
		stdatomic.store_i64(&s.first_w, i64(fds[1]))
		if wp_target_is(req, '/two') {
			C.pipe(&fds[0])
			event_loop.watch_fd(int(fds[0]), .readable, wp_wait_done, unsafe { nil })
			stdatomic.store_i64(&s.wait_w, i64(fds[1]))
		} else {
			event_loop.watch_fd(-1, .readable, wp_wait_done, unsafe { nil })
		}
		stdatomic.add_i64(&s.parked, 1)
		if wp_target_is(req, '/two-done') {
			res << wp_ok
			return .done
		}
		return .suspend
	}
	if wp_target_is(req, '/pool') {
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&s.pool_r)), .readable,
			wp_pool_done, unsafe { nil })
		stdatomic.add_i64(&s.parked, 1)
		return .suspend
	}
	if wp_target_is(req, '/queued') {
		// The payload marks the first request there.
		first := stdatomic.load_i64(&s.parked) == 0
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&s.pool_r)), .readable,
			wp_queued_done, if first { voidptr(s) } else { unsafe { nil } })
		stdatomic.add_i64(&s.parked, 1)
		return .suspend
	}
	if wp_target_is(req, '/refused') {
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&s.pool_r)), .readable,
			wp_refused_step, unsafe { nil })
		stdatomic.add_i64(&s.parked, 1)
		return .suspend
	}
	if wp_target_is(req, '/moved') || wp_target_is(req, '/moved-back') {
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&s.pool_r)), .readable,
			wp_moved_step, if wp_target_is(req, '/moved-back') {
				voidptr(s)
			} else {
				unsafe { nil }
			})
		stdatomic.add_i64(&s.parked, 1)
		return .suspend
	}
	if wp_target_is(req, '/self') {
		event_loop.watch_fd(client_fd, .writable, wp_self_done, unsafe { nil })
		stdatomic.add_i64(&s.parked, 1)
		return .suspend
	}
	if wp_target_is(req, '/nowatch') {
		res << wp_nowatch
		return .suspend
	}
	if req.len > 10 && req[5] == `d` { // GET /dial/P
		mut port := 0
		for i := 10; req[i] != ` `; i++ {
			port = port * 10 + int(req[i] - `0`)
		}
		addr := transport.ip_addr('127.0.0.1', port) or { return .close }
		fd := transport.dial_addr(&addr, transport.TcpOpts{})
		if fd < 0 {
			res << wp_dial_failed
			return .done
		}
		event_loop.watch_fd(fd, .writable, wp_dial_done, unsafe { nil })
		return .suspend
	}
	if wp_target_is(req, '/big') {
		res << wp_big_head
		old := res.len
		unsafe {
			res.grow_len(wp_big_len)
			vmemset(&res[old], `b`, wp_big_len)
		}
		return .done
	}
	if wp_target_is(req, '/nap') {
		time.sleep(wp_nap)
	}
	res << wp_ok
	return .done
}

// wp_first_done is the continuation of a /two*'s first watch. It answers
// wp_self, which no other answer of these checks is.
fn wp_first_done(mut res []u8, ready_fd int, _ready_fd_error bool, _watch_payload voidptr, _worker_state voidptr, mut _event_loop core.EventLoop) core.Step {
	mut s := unsafe { wp }
	stdatomic.add_i64(&s.first, 1)
	C.close(ready_fd)
	res << wp_self
	return .done
}

// wp_dial_done ends a /dial/P: the connect is over, one way or the other.
fn wp_dial_done(mut res []u8, ready_fd int, ready_fd_error bool, _watch_payload voidptr, _worker_state voidptr, mut _event_loop core.EventLoop) core.Step {
	if ready_fd_error || transport.socket_error(ready_fd) != 0 {
		res << wp_dial_failed
	} else {
		res << wp_ok
	}
	transport.close_fd(ready_fd)
	return .done
}

// wp_wait_done ends a /wait: it takes the byte and closes the pipe's read end
// (the request owns it).
fn wp_wait_done(mut res []u8, ready_fd int, _ready_fd_error bool, _watch_payload voidptr, _worker_state voidptr, mut _event_loop core.EventLoop) core.Step {
	mut b := u8(0)
	C.vanilla_read(ready_fd, &b, 1)
	C.close(ready_fd)
	res << wp_waited
	return .done
}

// wp_stream_step sends one more chunk of a /stream and parks again, or ends
// the response on `e`.
fn wp_stream_step(mut res []u8, ready_fd int, _ready_fd_error bool, _watch_payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut b := u8(0)
	if C.vanilla_read(ready_fd, &b, 1) != 1 || b == `e` {
		C.close(ready_fd)
		res << wp_last_chunk
		return .done
	}
	res << wp_chunk_head
	res << b
	res << wp_chunk_tail
	event_loop.watch_fd(ready_fd, .readable, wp_stream_step, unsafe { nil })
	return .suspend
}

// wp_pool_done consumes one reply byte from the caller-owned fd. Run for a
// request that is gone (orphaned) it only counts; otherwise it answers the
// byte. The fd stays open either way: it is the check's.
fn wp_pool_done(mut res []u8, ready_fd int, _ready_fd_error bool, _watch_payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { wp }
	mut b := u8(0)
	C.vanilla_read(ready_fd, &b, 1)
	if event_loop.orphaned() {
		stdatomic.add_i64(&s.orphans, 1)
		return .done
	}
	res << wp_pool_head
	res << b
	return .done
}

// wp_queued_done answers the reply byte it reads on the shared fd, and waits
// on while there is none. The first request's continuation (a payload)
// suspends on its first run having read nothing and watched nothing.
fn wp_queued_done(mut res []u8, ready_fd int, _ready_fd_error bool, watch_payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { wp }
	if watch_payload != unsafe { nil } && stdatomic.add_i64(&s.lazy, 1) == 1 {
		return .suspend
	}
	mut b := u8(0)
	if C.vanilla_read(ready_fd, &b, 1) != 1 {
		event_loop.watch_fd_persistent(ready_fd, .readable, wp_queued_done, watch_payload)
		return .suspend
	}
	res << wp_pool_head
	res << b
	stdatomic.add_i64(&s.behind, 1)
	return .done
}

// wp_refused_step reads its reply on the shared fd, then steps to a fd that
// is none (a pipe or a dial that failed) and suspends all the same. A second
// run would be on the next request's reply: it answers that byte, which the
// check then finds on the wrong connection.
fn wp_refused_step(mut res []u8, ready_fd int, _ready_fd_error bool, _watch_payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { wp }
	mut b := u8(0)
	C.vanilla_read(ready_fd, &b, 1)
	if stdatomic.add_i64(&s.lazy, 1) > 1 {
		res << wp_pool_head
		res << b
		return .done
	}
	event_loop.watch_fd(-1, .readable, wp_refused_step, unsafe { nil })
	return .suspend
}

// wp_moved_step reads its reply on the shared fd and watches it for one more,
// then moves on to a pipe of its own (wait_w). With a payload it watches the
// shared fd once more and answers the byte. Orphaned, it consumes a reply still
// due; run a second time for its client, it answers the byte it took.
fn wp_moved_step(mut res []u8, ready_fd int, _ready_fd_error bool, watch_payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { wp }
	mut b := u8(0)
	if C.vanilla_read(ready_fd, &b, 1) != 1 {
		event_loop.watch_fd_persistent(ready_fd, .readable, wp_moved_step, watch_payload)
		return .suspend
	}
	if event_loop.orphaned() {
		stdatomic.add_i64(&s.orphans, 1)
		return .done
	}
	if stdatomic.add_i64(&s.lazy, 1) > 1 {
		res << wp_pool_head
		res << b
		return .done
	}
	event_loop.watch_fd_persistent(ready_fd, .readable, wp_moved_step, watch_payload)
	mut fds := [2]i32{}
	C.pipe(&fds[0])
	stdatomic.store_i64(&s.wait_w, i64(fds[1]))
	event_loop.watch_fd(int(fds[0]), .readable, wp_wait_done, unsafe { nil })
	if watch_payload == unsafe { nil } {
		return .suspend
	}
	event_loop.watch_fd_persistent(ready_fd, .readable, wp_moved_step, watch_payload)
	res << wp_pool_head
	res << b
	return .done
}

fn wp_self_done(mut res []u8, _ready_fd int, _ready_fd_error bool, _watch_payload voidptr, _worker_state voidptr, mut _event_loop core.EventLoop) core.Step {
	res << wp_self
	return .done
}

// wp_on_start is the worker's on_worker_start: it arms a clientless watch on
// the fd the check made.
fn wp_on_start(_worker_state voidptr, mut event_loop core.EventLoop) {
	mut s := unsafe { wp }
	event_loop.watch_fd(int(stdatomic.load_i64(&s.bg_r)), .readable, wp_bg_step, unsafe { nil })
}

// wp_bg_step is that watch's continuation: it takes one byte and watches
// again, or ends the watch on `e` (.done: the runtime closes the fd).
fn wp_bg_step(mut _res []u8, ready_fd int, _ready_fd_error bool, _watch_payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { wp }
	mut b := u8(0)
	C.vanilla_read(ready_fd, &b, 1)
	stdatomic.store_i64(&s.bg_last, i64(b))
	stdatomic.add_i64(&s.bg_runs, 1)
	if b == `e` {
		return .done
	}
	event_loop.watch_fd(ready_fd, .readable, wp_bg_step, unsafe { nil })
	return .suspend
}

// wp_on_start_shared is wp_on_start for a fd that every worker watches.
fn wp_on_start_shared(_worker_state voidptr, mut event_loop core.EventLoop) {
	mut s := unsafe { wp }
	event_loop.watch_fd(int(stdatomic.load_i64(&s.bg_r)), .readable, wp_shared_step, unsafe { nil })
	stdatomic.add_i64(&s.parked, 1)
}

// wp_shared_step leaves the byte for the other workers and watches no more:
// .suspend with no watch, so the fd stays open and the check's.
fn wp_shared_step(mut _res []u8, _ready_fd int, _ready_fd_error bool, _watch_payload voidptr, _worker_state voidptr, mut _event_loop core.EventLoop) core.Step {
	mut s := unsafe { wp }
	stdatomic.add_i64(&s.bg_runs, 1)
	return .suspend
}

// wp_start brings up a one-worker server on `backend`.
fn wp_start(backend server.IOBackend) !&vtest.Harness {
	wp_reset()
	// A write to a pipe whose read end the runtime closed must fail, not end
	// the test process.
	C.signal(C.SIGPIPE, C.SIG_IGN)
	return vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         wp_handler
		workers:         1
		limits:          server.Limits{
			max_connections: 4096 // io_uring counts its connections only for a cap
		}
	})
}

// wp_until waits, for at most two seconds, until `counter` reaches `want`,
// and reports whether it did.
fn wp_until(counter &i64, want i64) bool {
	for _ in 0 .. 2000 {
		if stdatomic.load_i64(counter) == want {
			return true
		}
		time.sleep(time.millisecond)
	}
	return stdatomic.load_i64(counter) == want
}

// wp_none_in_flight waits, for at most two seconds, until no request of a live
// server counts as in flight, and reports whether that came: the last answer's
// request leaves the count as its pass ends, a moment after the answer is out.
fn wp_none_in_flight(mut h vtest.Harness) !bool {
	for _ in 0 .. 2000 {
		if h.wait(vtest.Group([]int{}), wp_any)!.inflight_after == 0 {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

// wp_parked waits until `n` requests have parked, then a moment more: the
// handler counts just before it returns .suspend.
fn wp_parked(backend server.IOBackend, n i64) ! {
	mut s := unsafe { wp }
	if !wp_until(&s.parked, n) {
		return error('${backend}: ${stdatomic.load_i64(&s.parked)} requests parked, expected ${n}')
	}
	time.sleep(30 * time.millisecond)
}

// wp_trigger makes the pipe the last /wait or /stream parked on readable.
fn wp_trigger(b u8) {
	mut s := unsafe { wp }
	C.vanilla_write(int(stdatomic.load_i64(&s.wait_w)), &b, 1)
}

// wp_any is a predicate that holds at once: a send that waits for nothing.
fn wp_any(_ []u8) bool {
	return true
}

// wp_dial connects a blocking client socket the check drives by hand.
// transport hands back a non-blocking fd whose connect may still be in
// flight, and macOS refuses a send until it completed: wait for it first.
fn wp_dial(port int) !int {
	fd := transport.dial_tcp('127.0.0.1', port)!
	mut p := C.pollfd{
		fd:     fd
		events: i16(C.POLLOUT)
	}
	C.vanilla_poll(&p, 1, -1)
	if transport.socket_error(fd) != 0 {
		transport.close_fd(fd)
		return error('connect to 127.0.0.1:${port} failed')
	}
	socket.set_blocking(fd, true)
	socket.set_nosigpipe(fd) // no-op outside darwin
	return fd
}

fn wp_send(backend server.IOBackend, fd int, bytes []u8) ! {
	if C.vanilla_send(fd, bytes.data, u64(bytes.len), wp_msg_nosignal) != bytes.len {
		return error('${backend}: the request did not go out')
	}
}

// wp_read_to_eof reads until the server closes the connection. A read with a
// timeout is not restarted after a signal, and the collector sends signals.
fn wp_read_to_eof(fd int) []u8 {
	mut got := []u8{cap: 1024}
	mut buf := []u8{len: 4096}
	for {
		n := C.vanilla_recv(fd, buf.data, u64(buf.len), 0)
		if n < 0 && C.errno == C.EINTR {
			continue
		}
		if n <= 0 {
			break
		}
		unsafe { got.push_many(buf.data, n) }
	}
	return got
}

// wp_cpu_ms is the CPU time the whole process has used, in milliseconds.
fn wp_cpu_ms() i64 {
	mut ts := C.timespec{}
	C.clock_gettime(C.CLOCK_PROCESS_CPUTIME_ID, &ts)
	return i64(ts.tv_sec) * 1000 + i64(ts.tv_nsec) / 1_000_000
}

// wp_idle_cpu is the CPU time the process uses over wp_idle_ms with nothing
// to do. A parked or idle worker uses next to none whatever the load, so a
// busy host can only hide a spin, never fail a worker that sleeps.
fn wp_idle_cpu() i64 {
	cpu0 := wp_cpu_ms()
	time.sleep(wp_idle_ms * time.millisecond)
	return wp_cpu_ms() - cpu0
}

// --- backend-agnostic checks -------------------------------------------------

// A request that parks, one pipelined behind it in the same write, and one
// more in a later write while it is still parked: each is answered once, in
// order, and only after the park ends. The handler must not run a second
// request while one is parked (its response would go out first, or over the
// parked one's).
fn check_pipelined_behind_parked(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	mut both := wp_wait_req.clone()
	both << wp_ok_req
	o := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: both
				want: 0
			}]
		},
	])!
	wp_parked(backend, 1)!
	h.send(o.group, wp_ok_req, wp_any)!
	time.sleep(30 * time.millisecond)
	wp_trigger(`x`)
	done := h.wait(o.group, vtest.frames(3))!
	c := done.conns[0]
	assert c.frames.len == 3, '${backend}: ${c.frames.len} of 3 responses: ${c.raw.bytestr()}'
	assert c.frames[0] == wp_waited, '${backend}: the parked request must be answered first, got ${c.frames[0].bytestr()}'
	assert c.frames[1] == wp_ok && c.frames[2] == wp_ok
	assert !c.eof, '${backend}: the connection must stay open'
	assert wp_none_in_flight(mut h)!
}

// A client that leaves while its request is parked is noticed without the
// watch ever firing: its max_connections slot and its in-flight count are
// released, and the fd the request owned is closed.
fn check_parked_client_gone(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { wp }
	mut srv := h.server_ref()
	fd := wp_dial(h.port())!
	wp_send(backend, fd, wp_wait_req)!
	wp_parked(backend, 1)!
	assert stdatomic.load_i64(&srv.active_conns.n) == 1
	transport.close_fd(fd)
	assert wp_until(&srv.active_conns.n, 0), '${backend}: the parked connection outlived its client'
	assert wp_none_in_flight(mut h)!, '${backend}: a request whose client left still counts as in flight'
	// The read end is closed, so the write fails instead of waking anything.
	w := int(stdatomic.load_i64(&s.wait_w))
	b := u8(1)
	wrote := C.vanilla_write(w, &b, 1)
	C.close(w)
	assert wrote == -1, '${backend}: the fd a departed request owned is still open'
}

// A client pipelines a request behind a parked one, in a later write, then
// half-closes: what it sent before its FIN is kept for when the park ends,
// both get their answer in order, then the connection closes.
fn check_parked_then_pipelined_then_fin(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	mut srv := h.server_ref()
	fd := wp_dial(h.port())!
	defer {
		transport.close_fd(fd)
	}
	wp_send(backend, fd, wp_wait_req)!
	wp_parked(backend, 1)!
	wp_send(backend, fd, wp_ok_req)!
	socket.shutdown_write(fd)
	time.sleep(50 * time.millisecond) // read while parked
	open := stdatomic.load_i64(&srv.active_conns.n)
	idle_cpu := wp_idle_cpu()
	wp_trigger(`x`)
	got := wp_read_to_eof(fd)
	mut want := wp_waited.clone()
	want << wp_ok
	assert open == 1, '${backend}: the connection closed while answers were owed'
	assert got == want, '${backend}: got ${got.bytestr()}'
	assert idle_cpu <= wp_idle_cpu_ms, '${backend}: the server used ${idle_cpu} ms of CPU in ${wp_idle_ms} ms parked behind a half-closed peer'
	assert wp_until(&srv.active_conns.n, 0)
}

// wp_send_then_fin sends `writes`, one after the other, and then the client's
// FIN: in an event of its own, or, with `one_event`, in the one that brings the
// last of them (the only worker naps in another client's request meanwhile).
fn wp_send_then_fin(backend server.IOBackend, port int, fd int, writes [][]u8, one_event bool) ! {
	for i, w in writes {
		if one_event && i == writes.len - 1 {
			busy := wp_dial(port)!
			wp_send(backend, busy, wp_nap_req)!
			time.sleep(wp_nap / 3) // the worker is in the nap
			wp_send(backend, fd, w)!
			socket.shutdown_write(fd)
			mut ok := []u8{len: wp_ok.len}
			C.vanilla_recv(busy, ok.data, u64(ok.len), C.MSG_WAITALL)
			transport.close_fd(busy)
			return
		}
		wp_send(backend, fd, w)!
		time.sleep(10 * time.millisecond)
	}
	socket.shutdown_write(fd)
}

// A client half-closes with a request parked. Its bytes alone decide what it
// gets, whatever the writes they came in and the event the FIN came on (#429):
//   - all that is owed before the parked request, also when it is still going
//     out (a client that reads late);
//   - the parked request's answer when more requests follow it, and then
//     theirs;
//   - not the answer of a request with nothing behind it: its client looks
//     like one that left. The request is dropped at once, its fd closed;
//   - the answer of a request parked on the client's own socket ('self'),
//     though: it waits for room to go on answering;
//   - the close, always.
// `waits` is how many of the requests, in a row, park; the check ends each of
// those parks but the last when `dropped`.
fn check_half_close_while_parked(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { wp }
	mut srv := h.server_ref()
	mut big := wp_big_head.clone()
	big << []u8{len: wp_big_len, init: `b`}
	mut wrong := []string{}
	for name in ['wait', 'big wait', 'wait ok', 'wait wait', 'big wait ok', 'big ok wait wait ok',
		'self', 'big self'] {
		mut reqs := [][]u8{}
		mut want := []u8{}
		words := name.split(' ')
		dropped := words.last() == 'wait'
		mut to_end := 0 // parks the check ends
		for i, word in words {
			reqs << match word {
				'wait' { wp_wait_req }
				'big' { wp_big_req }
				'self' { wp_self_req }
				else { wp_ok_req }
			}
			if word == 'wait' {
				if i < words.len - 1 {
					want << wp_waited
					to_end++
				}
			} else {
				want << match word {
					'big' { big }
					'self' { wp_self }
					else { wp_ok }
				}
			}
		}
		mut joined := []u8{}
		for r in reqs {
			joined << r
		}
		for one_write in [true, false] {
			for one_event in [true, false] {
				if one_write && reqs.len == 1 {
					continue
				}
				$if linux {
					if backend == .io_uring && !one_write && words[0] == 'big' {
						// That worker reads nothing while a response goes out:
						// the requests behind it are read once it is through,
						// which this client, reading last, holds up.
						continue
					}
				}
				what := '${name}: ' + if one_write { 'one write' } else { 'a write each' } +
					if one_event { ', the FIN with the last' } else { ', then the FIN' }
				stdatomic.store_i64(&s.parked, 0)
				fd := wp_dial(h.port())!
				tv := C.timeval{
					tv_sec: 3
				}
				C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVTIMEO, &tv, sizeof(tv))
				wp_send_then_fin(backend, h.port(), fd, if one_write { [joined] } else { reqs },
					one_event)!
				mut ends := []int{}
				for i in 0 .. to_end + int(dropped) {
					wp_parked(backend, i + 1) or { return error('${what}: ${err}') }
					ends << int(stdatomic.load_i64(&s.wait_w))
					if i < to_end {
						wp_trigger(`x`)
					}
				}
				got := wp_read_to_eof(fd)
				if got != want {
					wrong << '${what}: ${got.len} bytes of ${want.len}'
				}
				// The connection is gone before the client closes its end.
				if !wp_until(&srv.active_conns.n, 0) {
					wrong << '${what}: the connection is still open'
				}
				transport.close_fd(fd)
				if dropped {
					b := u8(1)
					if C.vanilla_write(ends.last(), &b, 1) != -1 {
						wrong << '${what}: the fd of the dropped request is still open'
					}
				}
				for w in ends {
					C.close(w)
				}
				if !wp_until(&srv.active_conns.n, 0) {
					return error('${backend}: ${what}: the connection never ends')
				}
			}
		}
	}
	assert wrong == [], '${backend}: ${wrong.join('\n')}'
	assert wp_none_in_flight(mut h)!
}

// The FIN of a client whose request parks on its own socket, in the batch of
// events that ends the park before it. There the request can lose its watch
// (#440): nothing would resume it, so the FIN has to end the connection, whether
// or not the answer went out.
fn check_fin_with_a_self_park_behind_another(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	mut srv := h.server_ref()
	fd := wp_dial(h.port())!
	tv := C.timeval{
		tv_sec: 2
	}
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVTIMEO, &tv, sizeof(tv))
	mut two := wp_wait_req.clone()
	two << wp_self_req
	wp_send(backend, fd, two)!
	wp_parked(backend, 1)!
	busy := wp_dial(h.port())!
	defer {
		transport.close_fd(fd)
		transport.close_fd(busy)
	}
	wp_send(backend, busy, wp_nap_req)!
	time.sleep(wp_nap / 3) // the worker is in the nap
	wp_trigger(`x`) // first: the park's fd is ready
	time.sleep(5 * time.millisecond)
	socket.shutdown_write(fd) // then the FIN
	got := wp_read_to_eof(fd)
	assert got.len >= wp_waited.len && got[..wp_waited.len] == wp_waited, '${backend}: got ${got.bytestr()}'
	assert wp_until(&srv.active_conns.n, 1), '${backend}: the connection of a client that half-closed never ends'
	assert wp_none_in_flight(mut h)!
}

// A caller-owned fd (watch_fd_persistent: a pooled connection) outlives the
// client parked on it. The reply still due there is consumed by a run that is
// told it answers no one (event_loop.orphaned()), and the next request parked
// on the fd gets its own reply, not the one that left.
fn check_persistent_watch_outlives_client(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { wp }
	mut srv := h.server_ref()
	mut fds := [2]i32{}
	assert C.pipe(&fds[0]) == 0
	pool_r := int(fds[0])
	pool_w := int(fds[1])
	defer {
		C.close(pool_r)
		C.close(pool_w)
	}
	stdatomic.store_i64(&s.pool_r, i64(pool_r))
	fd := wp_dial(h.port())!
	wp_send(backend, fd, wp_pool_req)!
	wp_parked(backend, 1)!
	transport.close_fd(fd)
	assert wp_until(&srv.active_conns.n, 0), '${backend}: the parked connection outlived its client'
	assert C.fcntl(pool_r, C.F_GETFD, 0) != -1, '${backend}: the runtime closed a caller-owned fd when its client left'
	a := u8(`A`)
	assert C.vanilla_write(pool_w, &a, 1) == 1
	assert wp_until(&s.orphans, 1), '${backend}: the reply of a request that left was not consumed by an orphaned run'
	o := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: wp_pool_req
				want: 0
			}]
		},
	])!
	wp_parked(backend, 2)!
	b := u8(`B`)
	assert C.vanilla_write(pool_w, &b, 1) == 1
	done := h.wait(o.group, vtest.frames(1))!
	c := done.conns[0]
	mut want := wp_pool_head.clone()
	want << `B`
	assert c.frames.len == 1 && c.frames[0] == want, '${backend}: got ${c.raw.bytestr()}'
	assert stdatomic.load_i64(&s.orphans) == 1
}

// A caller-owned fd whose peer hangs up while no request waits on it is not
// the runtime's to act on: it stays open (its owner finds the hangup at its
// next use), and the worker does not spin on it.
fn check_idle_persistent_fd_hangup(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { wp }
	mut fds := [2]i32{}
	assert C.pipe(&fds[0]) == 0
	pool_r := int(fds[0])
	pool_w := int(fds[1])
	defer {
		C.close(pool_r)
	}
	stdatomic.store_i64(&s.pool_r, i64(pool_r))
	o := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: wp_pool_req
				want: 0
			}]
		},
	])!
	wp_parked(backend, 1)!
	a := u8(`A`)
	assert C.vanilla_write(pool_w, &a, 1) == 1
	done := h.wait(o.group, vtest.frames(1))!
	assert done.conns[0].frames.len == 1
	C.close(pool_w) // the fd's peer goes away while nobody waits on it
	idle_cpu := wp_idle_cpu()
	assert C.fcntl(pool_r, C.F_GETFD, 0) != -1, '${backend}: the runtime closed a caller-owned fd that hung up while idle'
	assert idle_cpu <= wp_idle_cpu_ms, '${backend}: the server used ${idle_cpu} ms of CPU in ${wp_idle_ms} ms after an idle watched fd hung up'
	// The connection that used the fd is unaffected.
	again := h.send(o.group, wp_ok_req, vtest.frames(2))!
	assert again.conns[0].frames.len == 2 && again.conns[0].frames[1] == wp_ok
}

// A request parked on its own socket's writability resumes on the worker's
// next pass, the connection then serves the next request, and the worker
// sleeps afterwards: the watch must not keep reporting a writable socket.
fn check_park_on_own_writability(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	o := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: wp_self_req
			}, vtest.Round{
				send: wp_ok_req
			}]
		},
	])!
	c := o.conns[0]
	assert c.frames.len == 2, '${backend}: ${c.frames.len} of 2 responses'
	assert c.frames[0] == wp_self && c.frames[1] == wp_ok
	idle_cpu := wp_idle_cpu()
	assert idle_cpu <= wp_idle_cpu_ms, '${backend}: the server used ${idle_cpu} ms of CPU in ${wp_idle_ms} ms after a watch on the client socket'
	again := h.send(o.group, wp_ok_req, vtest.frames(3))!
	assert again.conns[0].frames.len == 3 && !again.conns[0].eof
}

// Behind such a request, an upload that is streamed (a body above 1 MiB), its
// body still coming when the park ends: the connection's socket is no longer
// the watch's by then, so the rest of the body is read and both are answered.
// On epoll it still was, for writability alone (#428): the worker never read
// the rest, and used all of a CPU.
fn check_upload_behind_park_on_own_socket(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	mut first := wp_self_req.clone()
	first << 'POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 2000000\r\n\r\n'.bytes()
	first << []u8{len: 100_000, init: `u`}
	o := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: first
				want: 0
			}]
		},
	])!
	time.sleep(100 * time.millisecond) // the worker has read that much
	rest := []u8{len: 1_900_000, init: `u`}
	c := h.send(o.group, rest, vtest.frames(2))!.conns[0]
	assert c.frames.len == 2, '${backend}: ${c.frames.len} of 2 responses'
	assert c.frames[0] == wp_self && c.frames[1] == wp_ok
}

// A .suspend that armed no watch can never be resumed: what the handler
// appended is sent, then the connection closes, with an orderly close.
fn check_suspend_without_watch(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         wp_handler
		workers:         1
	}, [
		vtest.Script{
			rounds:   [vtest.Round{
				send: wp_nowatch_req
			}]
			then_eof: true
		},
	])!
	c := out.conns[0]
	assert c.frames.len == 1 && c.frames[0] == wp_nowatch, '${backend}: got ${c.raw.bytestr()}'
	assert c.eof && !c.reset, '${backend}: expected an orderly close'
	assert out.inflight_after == 0
	assert out.active_after == 0
}

// Two requests parked on one caller-owned fd, the first one's reply arrives,
// and its continuation suspends without watching anything. It is the head of
// the fd's queue: closed, or its place given to the request behind it, that
// one would read the first one's reply. It keeps its place and runs again on
// the fd's next report (the reply is still there), and the request behind it
// waits for its own.
fn check_queued_head_suspends_without_watch(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { wp }
	mut fds := [2]i32{}
	assert C.pipe(&fds[0]) == 0
	pool_r := int(fds[0])
	pool_w := int(fds[1])
	defer {
		C.close(pool_r)
		C.close(pool_w)
	}
	// The request behind finds no reply of its own on the first one's event.
	C.fcntl(pool_r, C.F_SETFL, C.fcntl(pool_r, C.F_GETFL, 0) | C.O_NONBLOCK)
	stdatomic.store_i64(&s.pool_r, i64(pool_r))
	o := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: wp_queued_req
				want: 0
			}]
		},
	])!
	wp_parked(backend, 1)!
	o2 := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: wp_queued_req
				want: 0
			}]
		},
	])!
	wp_parked(backend, 2)!
	a := u8(`A`)
	assert C.vanilla_write(pool_w, &a, 1) == 1
	first := h.wait(o.group, vtest.frames(1))!
	mut want := wp_pool_head.clone()
	want << `A`
	c := first.conns[0]
	assert c.frames.len == 1 && c.frames[0] == want, '${backend}: the head of the queue got ${c.raw.bytestr()} (eof ${c.eof})'
	assert stdatomic.load_i64(&s.lazy) == 2, '${backend}: the head ran ${stdatomic.load_i64(&s.lazy)} times'
	b := u8(`B`)
	assert C.vanilla_write(pool_w, &b, 1) == 1
	second := h.wait(o2.group, vtest.frames(1))!
	want[want.len - 1] = `B`
	c2 := second.conns[0]
	assert c2.frames.len == 1 && c2.frames[0] == want, '${backend}: the request behind got ${c2.raw.bytestr()}'
}

// Two requests parked on one caller-owned fd. The first one's continuation
// reads its reply, tries to step to another fd, is refused, and suspends: it
// did not "watch nothing", it is done with the shared fd. Kept as the head
// there, it would run again on the next reply, which is the second
// request's. It ends as any request that suspends with no watch (closed),
// and the second request gets its own reply.
fn check_queued_head_whose_step_was_refused(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { wp }
	mut fds := [2]i32{}
	assert C.pipe(&fds[0]) == 0
	pool_r := int(fds[0])
	pool_w := int(fds[1])
	defer {
		C.close(pool_r)
		C.close(pool_w)
	}
	C.fcntl(pool_r, C.F_SETFL, C.fcntl(pool_r, C.F_GETFL, 0) | C.O_NONBLOCK)
	stdatomic.store_i64(&s.pool_r, i64(pool_r))
	o := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: wp_refused_req
				want: 0
			}]
		},
	])!
	wp_parked(backend, 1)!
	o2 := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: wp_queued_req
				want: 0
			}]
		},
	])!
	wp_parked(backend, 2)!
	a := u8(`A`)
	assert C.vanilla_write(pool_w, &a, 1) == 1
	assert wp_until(&s.lazy, 1), '${backend}: the head did not run'
	b := u8(`B`)
	assert C.vanilla_write(pool_w, &b, 1) == 1
	// Who took that reply, before any wait on a connection: vtest's waits
	// have no deadline, and a head that ran again leaves the request behind
	// it without an answer for ever.
	for _ in 0 .. 3000 {
		if stdatomic.load_i64(&s.lazy) > 1 || stdatomic.load_i64(&s.behind) > 0 {
			break
		}
		time.sleep(time.millisecond)
	}
	assert stdatomic.load_i64(&s.lazy) == 1, "${backend}: the head, whose step was refused, ran again on the next request's reply"
	assert stdatomic.load_i64(&s.behind) == 1, '${backend}: nobody took the reply of the request behind the head'
	second := h.wait(o2.group, vtest.frames(1))!
	mut want := wp_pool_head.clone()
	want << `B`
	c2 := second.conns[0]
	assert c2.frames.len == 1 && c2.frames[0] == want, '${backend}: the request behind got ${c2.raw.bytestr()}'
	first := h.wait(o.group, vtest.frames(1))!
	c := first.conns[0]
	assert c.eof && c.frames.len == 0, '${backend}: the head, whose step was refused, got ${c.raw.bytestr()}'
	assert stdatomic.load_i64(&s.lazy) == 1, '${backend}: the head ran again, on the next reply'
}

// Two requests parked on one caller-owned fd. The first one's continuation
// reads its reply and watches the fd again for another one still due, then
// watches a pipe of its own: the second watch ends the first, as if the request
// had left it, so the reply still due is drained by an orphaned run and the
// request behind gets its own. With `back` it then watches the shared fd once
// more and returns .done: that watch ends too, and no reply that comes later
// runs it for the client, which is served as before.
fn check_queued_head_moves_on_with_a_reply_due(backend server.IOBackend, back bool) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	mut s := unsafe { wp }
	mut fds := [2]i32{}
	assert C.pipe(&fds[0]) == 0
	pool_r := int(fds[0])
	pool_w := int(fds[1])
	defer {
		C.close(pool_r)
		C.close(pool_w)
	}
	C.fcntl(pool_r, C.F_SETFL, C.fcntl(pool_r, C.F_GETFL, 0) | C.O_NONBLOCK)
	stdatomic.store_i64(&s.pool_r, i64(pool_r))
	head := wp_dial(h.port())!
	defer {
		transport.close_fd(head)
	}
	wp_send(backend, head, if back { wp_moved_back_req } else { wp_moved_req })!
	wp_parked(backend, 1)!
	behind := wp_dial(h.port())!
	defer {
		transport.close_fd(behind)
	}
	wp_send(backend, behind, wp_queued_req)!
	wp_parked(backend, 2)!
	mut want := wp_pool_head.clone()
	for i, b in [u8(`A`), `B`, `C`] {
		assert C.vanilla_write(pool_w, &b, 1) == 1
		if i == 0 {
			assert wp_until(&s.lazy, 1), '${backend}: the head did not run'
		} else if i == 1 {
			assert wp_until(&s.orphans, 1), '${backend}, back=${back}: the reply still due to the head was not drained (the request behind took ${stdatomic.load_i64(&s.behind)})'
		}
	}
	assert wp_until(&s.behind, 1), '${backend}, back=${back}: the request behind got no reply'
	want << `C`
	got := testkit.fd_read_until(behind, 'C', 2000)
	assert got == want.bytestr(), '${backend}, back=${back}: the request behind got ${got}'
	if back {
		// The third watch's reply, whenever it comes, is nobody's either.
		d := u8(`D`)
		assert C.vanilla_write(pool_w, &d, 1) == 1
		assert wp_until(&s.orphans, 2), '${backend}: the last watch of the head was left live'
	} else {
		wp_trigger(`w`)
	}
	assert stdatomic.load_i64(&s.lazy) == 1, '${backend}, back=${back}: the head ran again for its client'
	want[want.len - 1] = `A`
	if !back {
		want = wp_waited.clone()
	}
	wp_send(backend, head, wp_ok_req)!
	want << wp_ok
	mine := testkit.fd_read_until(head, wp_ok.bytestr(), 2000)
	assert mine == want.bytestr(), '${backend}, back=${back}: the head got ${mine}'
}

// wp_first_gone reports whether the worker closed the read end of the pipe a
// /two* watched first: writing to it then fails (SIGPIPE is ignored). It also
// makes the pipe readable otherwise, so a watch left on it runs.
fn wp_first_gone() bool {
	b := u8(`x`)
	return C.vanilla_write(int(stdatomic.load_i64(&wp.first_w)), &b, 1) < 0
}

fn wp_first_runs() i64 {
	time.sleep(50 * time.millisecond) // time for a watch left behind to run
	return stdatomic.load_i64(&wp.first)
}

// A call that watches a pipe, then another one, parks on the second. The
// first ends: its fd is closed, and nothing of it is left when the request is
// answered.
fn check_second_watch_ends_the_first(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	o := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: wp_two_req
				want: 0
			}]
		},
	])!
	wp_parked(backend, 1)!
	gone := wp_first_gone()
	runs := wp_first_runs()
	assert gone, '${backend}: the first watch of the call is still there, with its fd open'
	assert runs == 0, '${backend}: the first watch of the call ran'
	wp_trigger(`x`)
	done := h.wait(o.group, vtest.frames(1))!
	assert done.conns[0].frames.len == 1 && done.conns[0].frames[0] == wp_waited, '${backend}: ${done.conns[0].raw.bytestr()}'
}

// A fd below 0 is no watch, so the one before it stays the call's: a request
// that suspends parks on it, and a .done takes it down with the call.
fn check_no_fd_keeps_the_first_watch(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	o := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: wp_two_none_req
				want: 0
			}]
		},
	])!
	wp_parked(backend, 1)!
	assert !wp_first_gone(), '${backend}: a watch on -1 ended the one before it'
	done := h.wait(o.group, vtest.frames(1))!
	assert done.conns[0].frames.len == 1 && done.conns[0].frames[0] == wp_self, '${backend}: ${done.conns[0].raw.bytestr()}'
	assert !done.conns[0].eof
	// .done: answered once, and the watch goes with the call.
	stdatomic.store_i64(&wp.first, 0)
	again := h.send(o.group, wp_two_done_req, vtest.frames(2))!
	assert again.conns[0].frames.len == 2 && again.conns[0].frames[1] == wp_ok, '${backend}: ${again.conns[0].raw.bytestr()}'
	assert wp_first_gone(), '${backend}: a watch the call did not park on is still there, with its fd open'
	assert wp_first_runs() == 0, '${backend}: a watch the call did not park on ran'
}

// A continuation that appends a piece of the response and parks again has
// that piece sent at once (a streamed response), not held until .done; the
// connection then serves the next request.
fn check_stream_as_you_go(backend server.IOBackend) ! {
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	o := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  wp_stream_req
					until: vtest.count('1\r\nA\r\n', 1)
				},
			]
		},
	])!
	wp_parked(backend, 1)!
	assert !o.conns[0].raw.bytestr().contains('1\r\nB\r\n')
	wp_trigger(`B`)
	second := h.wait(o.group, vtest.count('1\r\nB\r\n', 1))!
	assert !second.conns[0].raw.bytestr().contains('0\r\n\r\n'), '${backend}: the response ended early'
	wp_trigger(`e`)
	h.wait(o.group, vtest.count('0\r\n\r\n', 1))!
	done := h.send(o.group, wp_ok_req, vtest.count('\r\n\r\nok', 1))!
	c := done.conns[0]
	mut want := wp_stream_head.clone()
	want << '1\r\nA\r\n1\r\nB\r\n0\r\n\r\n'.bytes()
	want << wp_ok
	assert c.raw == want, '${backend}: got ${c.raw.bytestr()}'
	assert !c.eof
	assert wp_none_in_flight(mut h)!
}

// A handler dials out without waiting for the connect, and parks on it: the
// request resumes once it is done (here to the server's own port) or has failed
// (to a port that nobody listens on any more).
fn check_dial_from_handler(backend server.IOBackend) ! {
	mut gone := wp_start(backend)!
	refused := gone.port()
	gone.stop()
	mut h := wp_start(backend)!
	defer {
		h.stop()
	}
	for port, want in {
		h.port(): wp_ok
		refused:  wp_dial_failed
	} {
		out := h.fire([
			vtest.Script{
				rounds: [
					vtest.Round{
						send: 'GET /dial/${port} HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
					},
				]
			},
		])!
		c := out.conns[0]
		assert c.connect_err == '', c.connect_err
		assert c.raw == want, '${backend}: port ${port} (${h.port()} is open, ${refused} is not): ${c.raw.bytestr()}'
	}
}

// A clientless watch armed in on_worker_start (ServerConfig.on_worker_start)
// runs on the worker's loop when its fd is ready, once per readiness for as
// long as it watches again, beside the requests the worker serves and
// without spinning in between. When its continuation returns .done the
// runtime closes the fd.
fn check_worker_start_watch(backend server.IOBackend) ! {
	wp_reset()
	C.signal(C.SIGPIPE, C.SIG_IGN)
	mut s := unsafe { wp }
	mut fds := [2]i32{}
	assert C.pipe(&fds[0]) == 0
	bg_w := int(fds[1])
	defer {
		C.close(bg_w)
	}
	stdatomic.store_i64(&s.bg_r, i64(fds[0]))
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         wp_handler
		on_worker_start: wp_on_start
		workers:         1
	})!
	defer {
		h.stop()
	}
	a := u8(`a`)
	assert C.vanilla_write(bg_w, &a, 1) == 1
	assert wp_until(&s.bg_runs, 1), '${backend}: the watch armed in on_worker_start never ran'
	assert stdatomic.load_i64(&s.bg_last) == i64(`a`)
	// The worker serves requests beside it, and sleeps while the fd is quiet.
	o := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: wp_ok_req
			}]
		},
	])!
	assert o.conns[0].frames.len == 1 && o.conns[0].frames[0] == wp_ok
	idle_cpu := wp_idle_cpu()
	assert idle_cpu <= wp_idle_cpu_ms, '${backend}: the server used ${idle_cpu} ms of CPU in ${wp_idle_ms} ms with a clientless watch armed'
	assert stdatomic.load_i64(&s.bg_runs) == 1, '${backend}: the clientless watch ran with nothing to read'
	b := u8(`b`)
	assert C.vanilla_write(bg_w, &b, 1) == 1
	assert wp_until(&s.bg_runs, 2), '${backend}: the watch did not run again after it re-armed'
	// .done ends it: the runtime closes the read end, so a write then fails.
	e := u8(`e`)
	assert C.vanilla_write(bg_w, &e, 1) == 1
	assert wp_until(&s.bg_runs, 3)
	mut closed := false
	for _ in 0 .. 2000 {
		if C.vanilla_write(bg_w, &a, 1) == -1 {
			closed = true
			break
		}
		time.sleep(time.millisecond)
	}
	assert closed, '${backend}: the fd of a clientless watch that returned .done is still open'
	assert stdatomic.load_i64(&s.bg_runs) == 3
	again := h.send(o.group, wp_ok_req, vtest.frames(2))!
	assert again.conns[0].frames.len == 2 && !again.conns[0].eof
}

// One fd that every worker watches: a signal to all of them at once. Each
// worker has an event loop of its own, and each is told.
fn check_fd_every_worker_watches(backend server.IOBackend) ! {
	wp_reset()
	mut s := unsafe { wp }
	mut fds := [2]i32{}
	assert C.pipe(&fds[0]) == 0
	defer {
		C.close(int(fds[0]))
		C.close(int(fds[1]))
	}
	stdatomic.store_i64(&s.bg_r, i64(fds[0]))
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         wp_handler
		on_worker_start: wp_on_start_shared
		workers:         3
	})!
	defer {
		h.stop()
	}
	wp_parked(backend, 3)! // here: the workers that watch
	b := u8(`b`)
	assert C.vanilla_write(int(fds[1]), &b, 1) == 1
	assert wp_until(&s.bg_runs, 3), '${backend}: ${stdatomic.load_i64(&s.bg_runs)} of the 3 workers that watch the fd were told'
	time.sleep(50 * time.millisecond)
	assert stdatomic.load_i64(&s.bg_runs) == 3, '${backend}: a worker was told again, with no watch'
}

// --- kqueue (macOS) ----------------------------------------------------------
// On macOS `IOBackend` has the single member `kqueue` (= 0), so the casts keep
// this file compiling on every OS (tests/backend_behaviors_test.v does the
// same).

fn test_kqueue_pipelined_behind_parked() ! {
	$if macos {
		check_pipelined_behind_parked(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_parked_client_gone() ! {
	$if macos {
		check_parked_client_gone(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_parked_then_pipelined_then_fin() ! {
	$if macos {
		check_parked_then_pipelined_then_fin(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_persistent_watch_outlives_client() ! {
	$if macos {
		check_persistent_watch_outlives_client(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_idle_persistent_fd_hangup() ! {
	$if macos {
		check_idle_persistent_fd_hangup(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_park_on_own_writability() ! {
	$if macos {
		check_park_on_own_writability(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_upload_behind_park_on_own_socket() ! {
	$if macos {
		check_upload_behind_park_on_own_socket(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_suspend_without_watch() ! {
	$if macos {
		check_suspend_without_watch(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_queued_head_suspends_without_watch() ! {
	$if macos {
		check_queued_head_suspends_without_watch(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_queued_head_moves_on_with_a_reply_due() ! {
	$if macos {
		check_queued_head_moves_on_with_a_reply_due(unsafe { server.IOBackend(0) }, false)!
		check_queued_head_moves_on_with_a_reply_due(unsafe { server.IOBackend(0) }, true)!
	}
}

fn test_kqueue_queued_head_whose_step_was_refused() ! {
	$if macos {
		check_queued_head_whose_step_was_refused(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_second_watch_ends_the_first() ! {
	$if macos {
		check_second_watch_ends_the_first(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_no_fd_keeps_the_first_watch() ! {
	$if macos {
		check_no_fd_keeps_the_first_watch(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_stream_as_you_go() ! {
	$if macos {
		check_stream_as_you_go(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_dial_from_handler() ! {
	$if macos {
		check_dial_from_handler(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_worker_start_watch() ! {
	$if macos {
		check_worker_start_watch(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_fd_every_worker_watches() ! {
	$if macos {
		check_fd_every_worker_watches(unsafe { server.IOBackend(0) })!
	}
}

// --- epoll (Linux) -----------------------------------------------------------

fn test_epoll_pipelined_behind_parked() ! {
	$if linux {
		check_pipelined_behind_parked(.epoll)!
	}
}

fn test_epoll_parked_client_gone() ! {
	$if linux {
		check_parked_client_gone(.epoll)!
	}
}

fn test_epoll_parked_then_pipelined_then_fin() ! {
	$if linux {
		check_parked_then_pipelined_then_fin(.epoll)!
	}
}

fn test_epoll_fin_with_a_self_park_behind_another() ! {
	$if linux {
		check_fin_with_a_self_park_behind_another(.epoll)!
	}
}

fn test_epoll_half_close_while_parked() ! {
	$if linux {
		check_half_close_while_parked(.epoll)!
	}
}

fn test_epoll_persistent_watch_outlives_client() ! {
	$if linux {
		check_persistent_watch_outlives_client(.epoll)!
	}
}

fn test_epoll_idle_persistent_fd_hangup() ! {
	$if linux {
		check_idle_persistent_fd_hangup(.epoll)!
	}
}

fn test_epoll_park_on_own_writability() ! {
	$if linux {
		check_park_on_own_writability(.epoll)!
	}
}

fn test_epoll_upload_behind_park_on_own_socket() ! {
	$if linux {
		check_upload_behind_park_on_own_socket(.epoll)!
	}
}

fn test_epoll_suspend_without_watch() ! {
	$if linux {
		check_suspend_without_watch(.epoll)!
	}
}

fn test_epoll_queued_head_suspends_without_watch() ! {
	$if linux {
		check_queued_head_suspends_without_watch(.epoll)!
	}
}

fn test_epoll_queued_head_moves_on_with_a_reply_due() ! {
	$if linux {
		check_queued_head_moves_on_with_a_reply_due(.epoll, false)!
		check_queued_head_moves_on_with_a_reply_due(.epoll, true)!
	}
}

fn test_epoll_queued_head_whose_step_was_refused() ! {
	$if linux {
		check_queued_head_whose_step_was_refused(.epoll)!
	}
}

fn test_epoll_second_watch_ends_the_first() ! {
	$if linux {
		check_second_watch_ends_the_first(.epoll)!
	}
}

fn test_epoll_no_fd_keeps_the_first_watch() ! {
	$if linux {
		check_no_fd_keeps_the_first_watch(.epoll)!
	}
}

fn test_epoll_stream_as_you_go() ! {
	$if linux {
		check_stream_as_you_go(.epoll)!
	}
}

fn test_epoll_dial_from_handler() ! {
	$if linux {
		check_dial_from_handler(.epoll)!
	}
}

fn test_epoll_worker_start_watch() ! {
	$if linux {
		check_worker_start_watch(.epoll)!
	}
}

fn test_epoll_fd_every_worker_watches() ! {
	$if linux {
		check_fd_every_worker_watches(.epoll)!
	}
}

// --- iocp (Windows) ----------------------------------------------------------

fn test_iocp_pipelined_behind_parked() ! {
	$if windows {
		check_pipelined_behind_parked(.iocp)!
	}
}

fn test_iocp_parked_client_gone() ! {
	$if windows {
		check_parked_client_gone(.iocp)!
	}
}

fn test_iocp_parked_then_pipelined_then_fin() ! {
	$if windows {
		check_parked_then_pipelined_then_fin(.iocp)!
	}
}

fn test_iocp_persistent_watch_outlives_client() ! {
	$if windows {
		check_persistent_watch_outlives_client(.iocp)!
	}
}

fn test_iocp_idle_persistent_fd_hangup() ! {
	$if windows {
		check_idle_persistent_fd_hangup(.iocp)!
	}
}

fn test_iocp_park_on_own_writability() ! {
	$if windows {
		check_park_on_own_writability(.iocp)!
	}
}

fn test_iocp_upload_behind_park_on_own_socket() ! {
	$if windows {
		check_upload_behind_park_on_own_socket(.iocp)!
	}
}

fn test_iocp_suspend_without_watch() ! {
	$if windows {
		check_suspend_without_watch(.iocp)!
	}
}

fn test_iocp_queued_head_suspends_without_watch() ! {
	$if windows {
		check_queued_head_suspends_without_watch(.iocp)!
	}
}

fn test_iocp_queued_head_whose_step_was_refused() ! {
	$if windows {
		check_queued_head_whose_step_was_refused(.iocp)!
	}
}

fn test_iocp_stream_as_you_go() ! {
	$if windows {
		check_stream_as_you_go(.iocp)!
	}
}

fn test_iocp_dial_from_handler() ! {
	$if windows {
		check_dial_from_handler(.iocp)!
	}
}

fn test_iocp_worker_start_watch() ! {
	$if windows {
		check_worker_start_watch(.iocp)!
	}
}

fn test_iocp_fd_every_worker_watches() ! {
	$if windows {
		check_fd_every_worker_watches(.iocp)!
	}
}

fn test_iocp_queued_head_moves_on_with_a_reply_due() ! {
	$if windows {
		check_queued_head_moves_on_with_a_reply_due(.iocp, false)!
		check_queued_head_moves_on_with_a_reply_due(.iocp, true)!
	}
}

fn test_iocp_second_watch_ends_the_first() ! {
	$if windows {
		check_second_watch_ends_the_first(.iocp)!
	}
}

fn test_iocp_no_fd_keeps_the_first_watch() ! {
	$if windows {
		check_no_fd_keeps_the_first_watch(.iocp)!
	}
}

// --- io_uring (Linux) --------------------------------------------------------
// Self-skipping where io_uring_setup is blocked or VANILLA_NO_IOURING is set.

fn test_iouring_stream_as_you_go() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_stream_as_you_go(.io_uring)!
	}
}

fn test_iouring_queued_head_whose_step_was_refused() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_queued_head_whose_step_was_refused(.io_uring)!
	}
}

fn test_iouring_queued_head_moves_on_with_a_reply_due() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_queued_head_moves_on_with_a_reply_due(.io_uring, false)!
		check_queued_head_moves_on_with_a_reply_due(.io_uring, true)!
	}
}

fn test_iouring_second_watch_ends_the_first() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_second_watch_ends_the_first(.io_uring)!
	}
}

fn test_iouring_no_fd_keeps_the_first_watch() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_no_fd_keeps_the_first_watch(.io_uring)!
	}
}

fn test_iouring_queued_head_suspends_without_watch() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_queued_head_suspends_without_watch(.io_uring)!
	}
}

fn test_iouring_worker_start_watch() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_worker_start_watch(.io_uring)!
	}
}

fn test_iouring_fd_every_worker_watches() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_fd_every_worker_watches(.io_uring)!
	}
}

fn test_iouring_parked_client_gone() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_parked_client_gone(.io_uring)!
	}
}

fn test_iouring_parked_then_pipelined_then_fin() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_parked_then_pipelined_then_fin(.io_uring)!
	}
}

fn test_iouring_half_close_while_parked() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_half_close_while_parked(.io_uring)!
	}
}

fn test_iouring_persistent_watch_outlives_client() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_persistent_watch_outlives_client(.io_uring)!
	}
}

fn test_iouring_park_on_own_writability() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_park_on_own_writability(.io_uring)!
	}
}

fn test_iouring_upload_behind_park_on_own_socket() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_upload_behind_park_on_own_socket(.io_uring)!
	}
}
