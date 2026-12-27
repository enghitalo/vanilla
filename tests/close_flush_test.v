// suite: one-at-a-time io_uring
// core.Step.close: "whatever is in `res` is flushed, then the connection is
// closed" (vanilla#171), and so is every other "append, then close" the worker
// does itself. All the bytes must arrive, also when the socket cannot take
// them at once (EAGAIN), and then an orderly close, not a reset: a watch
// continuation's .close (single watch, two clients on one pipelined fd — also
// under backpressure — a
// client that sent more while the request was parked), a handler's (plain
// bytes, a core.queue_file region), a ConnHandler's, an error that ends a batch
// behind a large response, and a .suspend that armed no watch. While a close is
// pending nothing more is served, a read timeout does not cut a closing flush
// short, and a client that half-closes, even with a partial request buffered
// and a read timeout set, still gets everything, from a worker that sleeps
// until that client reads.
//
// The staged close (core.staged_close_ms, vanilla#272), on the backends that have
// it: the client's bytes that come after the close do not cost it the response;
// a client that never closes is cut at the limit, and gives its place in
// max_connections back; drain() does not wait for it; one that sends without a
// pause neither delays another connection nor passes the limit; and a connection
// that a Limits timeout ends is closed at once.
//
// And on the workers that have the check, what the handlers of a burst took before
// its answers were sent does not count in Limits.write_timeout_ms (vanilla#540).
//
// The responses that must survive backpressure are 512 KiB (the first flush
// gets at most ~80 KiB out on main), sent through a client socket whose
// SO_SNDBUF is pinned to 4 KiB, so the first send() returns EAGAIN long before
// they are out. Takeover is inert under tcc (#173): that check runs with gcc,
// as CI does. io_uring runs the checks for the paths this change touches on
// it (its resume arms, the closing release that drains unread input, and the
// .close of a taken-over connection). The
// poll reactor (-d vanilla_poll; no watches, no takeover) runs every check
// that needs neither (vanilla#275):
//
//   v -cc gcc -no-parallel -d vanilla_poll -run-only 'test_poll_*' test tests/close_flush_test.v
//
// The kqueue worker (macOS) runs every check but two: the ones with two
// clients parked on one fd, which it refuses (one request per watched fd).
// The ConnHandler's .close runs with clang (tcc, as above). Its file checks
// hand the body off like the epoll worker's (sendfile(2), in a build that is
// not tcc's: `-cc clang`).
// The timer a check parks on is
// testkit.timer_fd: a timerfd on Linux, a socketpair end elsewhere.
import os
import server
import core
import socket
import sync.stdatomic
import testkit
import time
import transport
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.vanilla_send(fd int, buf voidptr, len u64, flags int) int
fn C.vanilla_recv(fd int, buf voidptr, len u64, flags int) int
fn C.clock_gettime(clk int, ts &C.timespec) int
fn C.close(fd int) int
fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int

// MSG_NOSIGNAL is Linux's; a macOS socket takes SO_NOSIGPIPE instead
// (socket.set_nosigpipe).
const cf_msg_nosignal = $if linux { C.MSG_NOSIGNAL } $else { 0 }

const cf_req = 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const cf_second_req = 'GET /second HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
// A bare LF ends the request line: the framer rejects it with a 400.
const cf_bad_req = 'GET /bad HTTP/1.1\nHost: x\r\n\r\n'.bytes()
const cf_ok_close = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok'.bytes()
const cf_second = 'HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: keep-alive\r\n\r\nsecond'.bytes()
const cf_big_len = 512 * 1024
const cf_big_close_head = 'HTTP/1.1 200 OK\r\nContent-Length: 524288\r\nConnection: close\r\n\r\n'.bytes()
const cf_big_keep_head = 'HTTP/1.1 200 OK\r\nContent-Length: 524288\r\nConnection: keep-alive\r\n\r\n'.bytes()
const cf_upgrade_req = 'GET /up HTTP/1.1\r\nHost: x\r\nUpgrade: blob\r\nConnection: Upgrade\r\n\r\n'.bytes()
const cf_switching = 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: blob\r\nConnection: Upgrade\r\n\r\n'.bytes()

// cf_one_close is the one-connection script: a request, its response, then
// the server's close.
const cf_one_close = vtest.Script{
	rounds:   [vtest.Round{
		send: cf_req
	}]
	then_eof: true
}

// cf_pair opens a socketpair with both ends non-blocking (SOCK_NONBLOCK is
// Linux's). Returns 0, or -1.
fn cf_pair(mut sv [2]i32) int {
	if C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) != 0 {
		return -1
	}
	socket.set_blocking(int(sv[0]), false)
	socket.set_blocking(int(sv[1]), false)
	return 0
}

// cf_small_sndbuf pins fd's send buffer to 4 KiB.
fn cf_small_sndbuf(fd int) {
	sz := i32(4096)
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_SNDBUF, &sz, u32(sizeof(i32)))
}

// cf_append_big appends a 512 KiB response: `head`, then the body.
fn cf_append_big(mut out []u8, head []u8) {
	out << head
	start := out.len
	unsafe {
		out.grow_len(cf_big_len)
		vmemset(&u8(out.data) + start, `a`, cf_big_len)
	}
}

// cf_assert_big returns an error unless connection c received exactly one
// `head` + 512 KiB response, then an orderly close. It returns instead of
// asserting so that the caller's defers run when it fails (docs/VTEST.md).
fn cf_assert_big(backend server.IOBackend, what string, c vtest.ConnResult, head []u8) ! {
	want := head.len + cf_big_len
	if c.connect_err != '' {
		return error(c.connect_err)
	}
	if c.unmet || c.raw.len != want || c.frames.len != 1 || c.frames[0].len != want {
		return error('${backend} ${what}: ${c.raw.len} of ${want} bytes in ${c.frames.len} responses before the close')
	}
	if !c.eof || c.reset {
		return error('${backend} ${what}: eof=${c.eof} reset=${c.reset}: no orderly close after the response')
	}
}

// --- a watch continuation's .close -------------------------------------------

// cf_park parks every request on a socketpair that is readable at once, so
// `cont` runs on the next loop pass. The payload is the write end, which the
// continuation closes with the read end.
fn cf_park(cont core.WakeFn) core.Handler {
	return fn [cont] (req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
		mut sv := [2]i32{}
		if cf_pair(mut sv) != 0 {
			return .close
		}
		b := [u8(`x`)]!
		C.vanilla_write(int(sv[1]), &b[0], 1)
		event_loop.watch_fd(int(sv[0]), .readable, cont, voidptr(u64(u32(sv[1]))))
		return .suspend
	}
}

fn cf_answer_close(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	C.close(ready_fd)
	C.close(int(u32(u64(watch_payload))))
	out << cf_ok_close
	return .close
}

fn cf_answer_big_close(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	C.close(ready_fd)
	C.close(int(u32(u64(watch_payload))))
	cf_small_sndbuf(event_loop.client_fd)
	cf_append_big(mut out, cf_big_close_head)
	return .close
}

fn check_resume_close(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_park(cf_answer_close)
		workers:         1
	}, [cf_one_close])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert !c.unmet, '${backend}: EOF before the continuation response: .close dropped it'
	assert c.frames.len == 1
	assert c.frames[0] == cf_ok_close
	assert c.eof && !c.reset
	assert out.inflight_after == 0
	assert out.active_after == 0
}

fn check_resume_close_backpressure(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_park(cf_answer_big_close)
		workers:         1
	}, [cf_one_close])!
	cf_assert_big(backend, 'continuation', out.conns[0], cf_big_close_head)!
	assert out.active_after == 0
}

// Two clients park on the worker's one socketpair (watch_fd_persistent), so
// the watch becomes a pipelined queue; the second parker makes it readable,
// and both continuations run in one drain.
struct CfShared {
mut:
	rfd    int
	wfd    int
	parked int
}

fn cf_shared_state() voidptr {
	mut sv := [2]i32{}
	cf_pair(mut sv)
	return &CfShared{
		rfd: int(sv[0])
		wfd: int(sv[1])
	}
}

fn cf_shared(cont core.WakeFn) core.Handler {
	return fn [cont] (req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
		mut sh := unsafe { &CfShared(worker_state) }
		event_loop.watch_fd_persistent(sh.rfd, .readable, cont, unsafe { nil })
		sh.parked++
		if sh.parked == 2 {
			b := [u8(`x`)]!
			C.vanilla_write(sh.wfd, &b[0], 1)
		}
		return .suspend
	}
}

fn cf_shared_close(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut tmp := [8]u8{}
	C.vanilla_read(ready_fd, &tmp[0], 8) // the first head consumes the byte; later heads get EAGAIN
	out << cf_ok_close
	return .close
}

// cf_shared_big_close answers each pipelined head with the 512 KiB response, so
// the first client is still closing (its flush parked) while the drain moves on
// to the second.
fn cf_shared_big_close(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut tmp := [8]u8{}
	C.vanilla_read(ready_fd, &tmp[0], 8)
	cf_small_sndbuf(event_loop.client_fd)
	cf_append_big(mut out, cf_big_close_head)
	return .close
}

fn check_pipelined_resume_close(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_shared(cf_shared_close)
		make_state:      cf_shared_state
		workers:         1 // both clients must park on the SAME worker's fd
	}, [cf_one_close, cf_one_close])!
	for i, c in out.conns {
		assert c.connect_err == '', c.connect_err
		assert !c.unmet, '${backend}: client ${i}: EOF before its response: the pipelined .close dropped it'
		assert c.frames.len == 1
		assert c.frames[0] == cf_ok_close
		assert c.eof && !c.reset
	}
	assert out.inflight_after == 0
	assert out.active_after == 0
}

fn check_pipelined_resume_close_backpressure(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_shared(cf_shared_big_close)
		make_state:      cf_shared_state
		workers:         1
	}, [cf_one_close, cf_one_close])!
	cf_assert_big(backend, 'pipelined client 0', out.conns[0], cf_big_close_head)!
	cf_assert_big(backend, 'pipelined client 1', out.conns[1], cf_big_close_head)!
	assert out.active_after == 0
}

// The client sends a second request while the first is parked: nobody reads it
// (a parked connection only peeks; io_uring arms no recv), so a close that does
// not drain it first is a reset. The handler parks for 100 ms and counts the
// park, so the test sends the second request only once the first is parked.
fn cf_delay_handler(parked &core.Counter) core.Handler {
	return fn [parked] (req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
		tfd := testkit.timer_fd(100, 0, true)
		event_loop.watch_fd(tfd, .readable, cf_delay_close, unsafe { nil })
		stdatomic.add_i64(&parked.n, 1)
		return .suspend
	}
}

fn cf_delay_close(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	C.close(ready_fd)
	out << cf_ok_close
	return .close
}

fn cf_never(acc []u8) bool {
	return false
}

fn check_resume_close_after_request_during_park(backend server.IOBackend) ! {
	parked := &core.Counter{}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_delay_handler(parked)
		workers:         1
	})!
	defer {
		h.stop()
	}
	first := h.fire([vtest.Script{
		rounds: [vtest.Round{
			send: cf_req
			want: 0
		}]
	}])!
	for i := 0; stdatomic.load_i64(&parked.n) == 0; i++ {
		assert i < 5000, '${backend}: the first request never parked'
		time.sleep(time.millisecond)
	}
	out := h.send(first.group, cf_second_req, cf_never)! // until the server closes
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert c.frames.len == 1, '${backend}: ${c.frames.len} responses'
	assert c.frames[0] == cf_ok_close
	assert c.eof
	assert !c.reset, '${backend}: the close was a reset (the request sent during the park was left unread)'
}

// --- a handler's .close ----------------------------------------------------------

// /second answers keep-alive; anything else gets the 512 KiB response and .close.
fn cf_big_handler(req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if req == cf_second_req {
		res << cf_second
		return .done
	}
	cf_small_sndbuf(client_fd)
	cf_append_big(mut res, cf_big_close_head)
	return .close
}

fn check_handler_close_backpressure(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_big_handler
		workers:         1
	}, [cf_one_close])!
	cf_assert_big(backend, 'handler', out.conns[0], cf_big_close_head)!
	assert out.active_after == 0
}

// cf_file is a 512 KiB file of `f` bytes, unlinked right away: the fd keeps it
// alive, and nothing is left behind whatever the check does.
fn cf_file(tag string) !os.File {
	path := os.join_path(os.temp_dir(), 'vanilla_close_flush_${tag}_${os.getpid()}.bin')
	os.write_file_array(path, []u8{len: cf_big_len, init: `f`})!
	f := os.open(path)!
	testkit.remove_open(path, -1)!
	return f
}

// The body is a core.queue_file region (sent with sendfile(2) after the head),
// or, where queue_file refuses (io_uring, tcc builds), the same bytes read
// into `res`. Every accepted hand-off is counted.
fn cf_file_handler(file_fd int, head []u8, step core.Step, accepted &core.Counter) core.Handler {
	return fn [file_fd, head, step, accepted] (req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
		cf_small_sndbuf(client_fd)
		res << head
		if core.queue_file(file_fd, 0, cf_big_len) {
			stdatomic.add_i64(&accepted.n, 1)
		} else {
			core.append_file_region(mut res, file_fd, 0, cf_big_len)
		}
		return step
	}
}

// cf_handoffs_wanted is the number of queue_file hand-offs the worker must
// accept for `n` handler calls: the epoll worker (Linux) and the kqueue and
// IOCP workers (the only backends of macOS and Windows) take them, except in a
// tcc build, where the slot is compiled inert. No other backend does (the
// IOBackend enum has `epoll` on Linux only).
fn cf_handoffs_wanted(backend server.IOBackend, n i64) i64 {
	$if tinyc {
		return 0
	}
	$if linux {
		if backend == .epoll {
			return n
		}
	}
	$if macos || windows {
		return n
	}
	return 0
}

fn check_handler_close_file_backpressure(backend server.IOBackend) ! {
	mut f := cf_file('close')!
	defer {
		f.close()
	}
	accepted := &core.Counter{}
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_file_handler(f.fd, cf_big_close_head, .close, accepted)
		workers:         1
	}, [cf_one_close])!
	cf_assert_big(backend, 'handler file region', out.conns[0], cf_big_close_head)!
	c := out.conns[0]
	assert c.frames[0][cf_big_close_head.len..] == []u8{len: cf_big_len, init: `f`}
	assert stdatomic.load_i64(&accepted.n) == cf_handoffs_wanted(backend, 1)
	assert out.active_after == 0
}

// With read_timeout_ms set, the request's read deadline must not cut the
// closing flush short: only the write deadline bounds it.
fn check_handler_close_with_read_timeout(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_big_handler
		workers:         1
		limits:          server.Limits{
			read_timeout_ms: 50 // the sweep runs every 25 ms; the reply takes longer
		}
	}, [cf_one_close])!
	cf_assert_big(backend, 'handler .close under a read timeout', out.conns[0], cf_big_close_head)!
	assert out.active_after == 0
}

// A request that arrives while the close is pending is not answered: after
// the head of the 512 KiB response, the client sends /second; it must get the
// response alone, then the close.
fn check_close_serves_nothing_more(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_big_handler
		workers:         1
	}, [
		vtest.Script{
			rounds:   [
				vtest.Round{
					send:  cf_req
					until: vtest.headers_seen
				},
				vtest.Round{
					send: cf_second_req
					want: 0
				},
			]
			then_eof: true
		},
	])!
	// The answer and the end may come before the second request is sent, on
	// Windows most of the time: that round is then unmet.
	cf_assert_big(backend, 'request after .close', vtest.ConnResult{
		...out.conns[0]
		unmet: false
	}, cf_big_close_head)!
	assert out.active_after == 0
}

// One write carries the .close request and 300 × /second behind it (more than
// one 8 KiB read): nothing behind the .close may be answered.
fn check_close_drops_pipelined_leftover(backend server.IOBackend) ! {
	mut burst := []u8{cap: cf_req.len + 300 * cf_second_req.len}
	burst << cf_req
	for _ in 0 .. 300 {
		burst << cf_second_req
	}
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_big_handler
		workers:         1
	}, [
		vtest.Script{
			rounds:   [vtest.Round{
				send: burst
			}]
			then_eof: true
		},
	])!
	cf_assert_big(backend, 'requests pipelined behind .close', out.conns[0], cf_big_close_head)!
	assert out.active_after == 0
}

// One write carries the .close request and the start of another, with a read
// timeout set. The partial can never complete: its read deadline must not cut
// the closing flush short.
fn check_close_with_partial_behind(backend server.IOBackend) ! {
	mut burst := []u8{cap: cf_req.len + 8}
	burst << cf_req
	burst << 'GET /pa'.bytes()
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_big_handler
		workers:         1
		limits:          server.Limits{
			read_timeout_ms: 50 // the sweep runs every 25 ms; the reply takes longer
		}
	}, [
		vtest.Script{
			rounds:   [vtest.Round{
				send: burst
			}]
			then_eof: true
		},
	])!
	cf_assert_big(backend, '.close with a partial request behind it', out.conns[0], cf_big_close_head)!
	assert out.active_after == 0
}

// A client that half-closes (SHUT_WR) right after its request still reads: the
// EOF must not cut the pending close short (RFC 9112 §9.6).
fn check_close_half_closed_peer(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_big_handler
		workers:         1
	}, [
		vtest.Script{
			rounds:   [vtest.Round{
				send: cf_req
			}]
			shut_wr:  true
			then_eof: true
		},
	])!
	cf_assert_big(backend, 'half-closed peer', out.conns[0], cf_big_close_head)!
	assert out.active_after == 0
}

// --- the worker's own "append, then close" ----------------------------------------

// A request the framer rejects ends the batch with a 400 behind a pipelined
// 512 KiB response whose body is a queue_file region: the whole response, then
// the 400 (after the body, not inside it), then the close.
fn check_error_close_behind_large_response(backend server.IOBackend) ! {
	mut f := cf_file('error')!
	defer {
		f.close()
	}
	accepted := &core.Counter{}
	mut burst := []u8{cap: cf_req.len + cf_bad_req.len}
	burst << cf_req
	burst << cf_bad_req
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_file_handler(f.fd, cf_big_keep_head, .done, accepted)
		workers:         1
	}, [
		vtest.Script{
			rounds:   [vtest.Round{
				send: burst
				want: 2
			}]
			then_eof: true
		},
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert !c.unmet, '${backend}: EOF after ${c.raw.len} bytes: the 400 close cut the response short'
	assert c.frames.len == 2
	assert c.frames[0].len == cf_big_keep_head.len + cf_big_len
	assert c.frames[0][cf_big_keep_head.len..] == []u8{len: cf_big_len, init: `f`}, '${backend}: the body is not the file (the 400 landed inside it?)'
	assert c.frames[1].bytestr().starts_with('HTTP/1.1 400')
	assert c.eof && !c.reset
	assert stdatomic.load_i64(&accepted.n) == cf_handoffs_wanted(backend, 1)
	assert out.active_after == 0
}

// A handler that returns .suspend without arming a watch is answered with what
// it appended, then closed: all of it.
fn cf_suspend_handler(req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	cf_small_sndbuf(client_fd)
	cf_append_big(mut res, cf_big_close_head)
	return .suspend
}

fn check_suspend_without_watch_flushes(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_suspend_handler
		workers:         1
	}, [cf_one_close])!
	cf_assert_big(backend, 'suspend without a watch', out.conns[0], cf_big_close_head)!
	assert out.active_after == 0
}

// A client sends a request plus the start of another, then half-closes, and
// reads the 512 KiB keep-alive response slowly. The partial request can never
// complete, so its read deadline must not cut the reply short.
fn cf_big_keep_handler(req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	cf_small_sndbuf(client_fd)
	cf_append_big(mut res, cf_big_keep_head)
	return .done
}

fn check_half_close_with_partial_request(backend server.IOBackend) ! {
	mut burst := []u8{cap: cf_req.len + 8}
	burst << cf_req
	burst << 'GET /pa'.bytes()
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_big_keep_handler
		workers:         1
		limits:          server.Limits{
			read_timeout_ms: 50 // the sweep runs every 25 ms; the reply takes longer
		}
	}, [
		vtest.Script{
			rounds:   [vtest.Round{
				send: burst
			}]
			shut_wr:  true
			then_eof: true
		},
	])!
	cf_assert_big(backend, 'half-close with a partial request', out.conns[0], cf_big_keep_head)!
	assert out.active_after == 0
}

// cf_cpu_ns is the CPU time this process, the server's workers included, has
// used so far.
fn cf_cpu_ns() i64 {
	mut ts := C.timespec{}
	C.clock_gettime(C.CLOCK_PROCESS_CPUTIME_ID, &ts)
	return i64(ts.tv_sec) * 1_000_000_000 + i64(ts.tv_nsec)
}

// How long the client below reads nothing, and the CPU time the server may
// use meanwhile: a third of it.
const cf_pause_ms = 300
const cf_pause_cpu_ms = cf_pause_ms / 3

// A client sends a request, half-closes, then reads nothing for a while: the
// 512 KiB keep-alive reply parks, and nothing can move until the client
// reads. The worker must sleep meanwhile, not wake for the peer's EOF again
// and again (poll is level-triggered: asked for POLLIN, it reports that EOF
// on every call, one core at 100%). The check reads the process's CPU time
// across the pause: a parked worker uses next to none of it whatever the
// load, so a busy host can only hide a spin, never fail a worker that
// sleeps. Then the client reads: the whole reply, then an orderly close.
fn check_half_closed_peer_sleeps_while_parked(backend server.IOBackend) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_big_keep_handler
		workers:         1
	})!
	defer {
		h.stop()
	}
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(fd)
	}
	// A fixed receive buffer (no autotuning, whatever the host's tcp_rmem):
	// the reply cannot fit in the sockets' buffers. Not much smaller: the
	// read at the end would crawl through tiny windows.
	rcvbuf := i32(64 * 1024)
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVBUF, &rcvbuf, u32(sizeof(i32)))
	// transport hands back a non-blocking fd whose connect may still be in
	// flight, and macOS refuses a send until it completed: wait for it first.
	if !testkit.fd_wait_writable(fd, 3000) {
		return error('${backend}: the client did not connect')
	}
	socket.set_blocking(fd, true)
	socket.set_nosigpipe(fd) // no-op outside darwin
	if C.vanilla_send(fd, cf_req.data, u64(cf_req.len), cf_msg_nosignal) != cf_req.len {
		return error('${backend}: the request did not go out')
	}
	socket.shutdown_write(fd)
	time.sleep(100 * time.millisecond) // the worker reads the request and the EOF, and parks
	cpu0 := cf_cpu_ns()
	time.sleep(cf_pause_ms * time.millisecond)
	used_ms := (cf_cpu_ns() - cpu0) / 1_000_000
	mut got := 0
	mut last := 0
	mut buf := []u8{len: 64 * 1024}
	for {
		last = C.vanilla_recv(fd, buf.data, u64(buf.len), 0)
		if last <= 0 {
			break
		}
		got += last
	}
	if used_ms > cf_pause_cpu_ms {
		return error('${backend}: the server used ${used_ms} ms of CPU in ${cf_pause_ms} ms parked behind a half-closed peer')
	}
	want := cf_big_keep_head.len + cf_big_len
	if got != want || last != 0 {
		return error('${backend}: ${got} of ${want} bytes, then recv returned ${last}: no orderly close after the reply')
	}
}

// --- a ConnHandler's .close ------------------------------------------------------

// After the upgrade, any byte gets the 512 KiB blob and .close.
fn cf_upgrade_handler(req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if !core.queue_takeover(cf_blob_conn, unsafe { nil }) {
		res << cf_ok_close // not takeover-capable: the check then fails on the missing 101
		return .close
	}
	res << cf_switching
	return .done
}

fn cf_blob_conn(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	if buf.len == 0 {
		return 0, core.Step.done
	}
	cf_small_sndbuf(client_fd)
	cf_append_big(mut out, cf_big_close_head)
	return buf.len, core.Step.close
}

fn check_takeover_close_backpressure(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_upgrade_handler
		workers:         1
	}, [
		vtest.Script{
			rounds:   [
				vtest.Round{
					send:  cf_upgrade_req
					until: vtest.count('101 Switching Protocols', 1)
				},
				vtest.Round{
					send: 'x'.bytes()
					want: 0
				},
			]
			then_eof: true
		},
	])!
	c := out.conns[0]
	want := cf_switching.len + cf_big_close_head.len + cf_big_len
	assert c.connect_err == '', c.connect_err
	assert c.raw.len == want, '${backend} ConnHandler: ${c.raw.len} of ${want} bytes before the close'
	assert c.eof && !c.reset
	assert out.active_after == 0
}

// --- the staged close (vanilla#272) -------------------------------------------

// cf_dial opens a blocking connection with a small receive buffer: most of a
// large response then waits in the server's socket.
fn cf_dial(port int, rcvbuf int) !int {
	fd := transport.dial_tcp('127.0.0.1', port)!
	if !testkit.fd_wait_writable(fd, 5000) {
		transport.close_fd(fd)
		return error('no connection')
	}
	socket.set_blocking(fd, true)
	sz := i32(rcvbuf)
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVBUF, &sz, u32(sizeof(i32)))
	$if windows {
		ms := i32(10_000)
		C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVTIMEO, &ms, u32(sizeof(i32)))
	} $else {
		tv := C.timeval{
			tv_sec: 10
		}
		C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVTIMEO, &tv, u32(sizeof(C.timeval)))
	}
	return fd
}

// cf_read reads until it has `want` bytes, or to the end. It returns how many
// came, and whether the end was a reset (or nothing for 10 s: cf_dial).
fn cf_read(fd int, want int) (int, bool) {
	mut buf := [8192]u8{}
	mut got := 0
	for got < want {
		n := C.vanilla_recv(fd, &buf[0], u64(int_min(want - got, 8192)), 0)
		if n < 0 && C.errno == C.EINTR {
			continue // with a receive timeout, a signal ends it (the collector's)
		}
		if n <= 0 {
			return got, n < 0
		}
		got += n
	}
	return got, false
}

// cf_keep_or_close answers `ok`, and closes on any path but /second.
fn cf_keep_or_close(req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if req.len > 6 && req[5] == `s` {
		res << cf_second
		return .done
	}
	res << cf_ok_close
	return .close
}

fn cf_conns(h &vtest.Harness) i64 {
	return stdatomic.load_i64(&h.server_ref().active_conns.n)
}

// cf_conns_until waits up to ms until n connections are open, and returns how
// long that took, or -1.
fn cf_conns_until(h &vtest.Harness, n i64, ms int) i64 {
	sw := time.new_stopwatch()
	for sw.elapsed().milliseconds() < ms {
		if cf_conns(h) == n {
			return sw.elapsed().milliseconds()
		}
		time.sleep(time.millisecond)
	}
	return -1
}

// What the client sends after the server's last byte must not cost it the part
// of the response it has not read. The answer to another connection of the one
// worker shows that the close ran before that.
fn check_staged_close_late_bytes(backend server.IOBackend) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_big_or_second
		workers:         1
	})!
	defer {
		h.stop()
	}
	other := cf_dial(h.port(), 4096)!
	defer {
		transport.close_fd(other)
	}
	want := cf_big_close_head.len + cf_big_len
	for left in [300_000, 40_000, 1] {
		fd := cf_dial(h.port(), 64 * 1024)!
		defer {
			transport.close_fd(fd)
		}
		assert testkit.fd_write_all(fd, cf_req, 5000)
		got, _ := cf_read(fd, want - left)
		assert got == want - left
		for _ in 0 .. 2 {
			assert testkit.fd_write_all(other, cf_second_req, 5000)
			n, _ := cf_read(other, cf_second.len)
			assert n == cf_second.len
		}
		testkit.fd_write_all(fd, cf_second_req, 5000)
		time.sleep(20 * time.millisecond)
		rest, reset := cf_read(fd, want)
		assert rest == left && !reset, '${backend}: ${rest} of the last ${left} bytes, reset=${reset}'
	}
}

fn cf_big_or_second(req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if req.len > 6 && req[5] == `w` {
		time.sleep(600 * time.millisecond)
	}
	if req.len > 6 && req[5] in [`s`, `w`] {
		res << cf_second
		return .done
	}
	cf_append_big(mut res, cf_big_close_head)
	return .close
}

// A client that sees the end and keeps its side open is cut at the limit, with
// no Limits timeout set, and counts in max_connections until then.
fn check_staged_close_ends_at_the_limit(backend server.IOBackend) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_keep_or_close
		workers:         1
		limits:          server.Limits{
			max_connections: 1
		}
	})!
	defer {
		h.stop()
	}
	fd := cf_dial(h.port(), 4096)!
	defer {
		transport.close_fd(fd)
	}
	assert testkit.fd_write_all(fd, cf_req, 5000)
	got, reset := cf_read(fd, 4096)
	assert got == cf_ok_close.len && !reset
	sw := time.new_stopwatch()
	assert cf_conns(h) == 1, '${backend}: closed before its client was'
	refused := cf_dial(h.port(), 4096)!
	testkit.fd_write_all(refused, cf_second_req, 1000)
	n, _ := cf_read(refused, 1)
	transport.close_fd(refused)
	assert n == 0, '${backend}: its place was given away'
	assert cf_conns_until(h, 0, core.staged_close_ms + 2000) >= 0, '${backend}: still open after the limit'
	ms := sw.elapsed().milliseconds()
	assert ms > core.staged_close_ms - 500, '${backend}: cut after ${ms} ms'
	next := cf_dial(h.port(), 4096)!
	defer {
		transport.close_fd(next)
	}
	assert testkit.fd_write_all(next, cf_second_req, 5000)
	m, _ := cf_read(next, cf_second.len)
	assert m == cf_second.len, '${backend}: its place was not given back'
}

// Neither drain() nor shutdown() waits for such a client, and a client that has
// closed its side is gone at once.
fn check_staged_close_is_no_work_in_progress(backend server.IOBackend) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_keep_or_close
		workers:         1
	})!
	defer {
		h.stop()
	}
	leaves := cf_dial(h.port(), 4096)!
	assert testkit.fd_write_all(leaves, cf_req, 5000)
	cf_read(leaves, 4096)
	assert cf_conns(h) == 1
	transport.close_fd(leaves)
	assert cf_conns_until(h, 0, 1000) >= 0, '${backend}: open after its client closed'
	fd := cf_dial(h.port(), 4096)!
	defer {
		transport.close_fd(fd)
	}
	assert testkit.fd_write_all(fd, cf_req, 5000)
	cf_read(fd, 4096)
	assert cf_conns(h) == 1
	srv := h.server_ref()
	sw := time.new_stopwatch()
	srv.drain(4000)
	assert sw.elapsed().milliseconds() < 1500, '${backend}: drain() waited'
	assert cf_conns(h) == 1
	assert srv.shutdown(4000)
	assert sw.elapsed().milliseconds() < 3000, '${backend}: shutdown() waited'
	assert cf_conns(h) == 0
}

// shutdown() reads what a closing connection's client sent before it closes it,
// also when the worker had no time to: it was in another request's handler.
fn check_shutdown_reads_what_a_staged_close_got(backend server.IOBackend) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_big_or_second
		workers:         1
	})!
	defer {
		h.stop()
	}
	other := cf_dial(h.port(), 4096)!
	defer {
		transport.close_fd(other)
	}
	fd := cf_dial(h.port(), 64 * 1024)!
	defer {
		transport.close_fd(fd)
	}
	// All of the response must be handed to the kernel by then: shutdown() cuts a
	// connection that still owes bytes. Windows takes the last ones only once the
	// client's socket has room for the rest; with so few left, this passes there
	// without that read too.
	left := $if windows { 40_000 } $else { 100_000 }
	want := cf_big_close_head.len + cf_big_len
	assert testkit.fd_write_all(fd, cf_req, 5000)
	got, _ := cf_read(fd, want - left)
	assert got == want - left
	for _ in 0 .. 2 {
		assert testkit.fd_write_all(other, cf_second_req, 5000)
		n, _ := cf_read(other, cf_second.len)
		assert n == cf_second.len
	}
	time.sleep(100 * time.millisecond) // the last bytes are handed over
	assert testkit.fd_write_all(other, 'GET /wait HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
	time.sleep(100 * time.millisecond) // the worker is in the handler
	assert testkit.fd_write_all(fd, cf_second_req, 5000)
	assert h.server_ref().shutdown(100)
	rest, reset := cf_read(fd, want)
	assert rest == left && !reset, '${backend}: ${rest} of the last ${left} bytes, reset=${reset}'
}

// CfBlast is a client that sends without a pause until it is cut.
struct CfBlast {
	fd int
mut:
	cut_ms i64 // 0: not yet
}

fn (mut b CfBlast) run() {
	data := []u8{len: 64 * 1024, init: `x`}
	sw := time.new_stopwatch()
	for C.vanilla_send(b.fd, data.data, u64(data.len), cf_msg_nosignal) > 0 {
	}
	stdatomic.store_i64(&b.cut_ms, int_max(int(sw.elapsed().milliseconds()), 1))
}

// A client that never stops sending is cut at the limit all the same, and what
// it sends does not keep the worker from another connection.
fn check_staged_close_of_a_client_that_goes_on(backend server.IOBackend) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_keep_or_close
		workers:         1
	})!
	defer {
		h.stop()
	}
	other := cf_dial(h.port(), 4096)!
	defer {
		transport.close_fd(other)
	}
	fd := cf_dial(h.port(), 4096)!
	defer {
		transport.close_fd(fd)
	}
	assert testkit.fd_write_all(fd, cf_req, 5000)
	mut b := &CfBlast{
		fd: fd
	}
	t := spawn b.run()
	mut worst := i64(0)
	sw := time.new_stopwatch()
	for stdatomic.load_i64(&b.cut_ms) == 0 && sw.elapsed().milliseconds() < core.staged_close_ms + 3000 {
		one := time.new_stopwatch()
		assert testkit.fd_write_all(other, cf_second_req, 5000)
		n, _ := cf_read(other, cf_second.len)
		assert n == cf_second.len
		worst = i64_max(worst, one.elapsed().milliseconds())
		time.sleep(5 * time.millisecond)
	}
	cut := stdatomic.load_i64(&b.cut_ms)
	if cut == 0 {
		socket.shutdown_write(fd) // ends the thread
	}
	t.wait()
	assert cut > core.staged_close_ms - 500, '${backend}: cut after ${cut} ms (0: never)'
	assert worst < 1000, '${backend}: another connection waited ${worst} ms'
}

fn i64_max(a i64, b i64) i64 {
	return if a > b { a } else { b }
}

// A connection cut by a deadline has used up its time: it closes at once, also
// behind the 408.
fn check_a_deadline_closes_at_once(backend server.IOBackend) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_keep_or_close
		workers:         1
		limits:          server.Limits{
			read_timeout_ms: 300
		}
	})!
	defer {
		h.stop()
	}
	fd := cf_dial(h.port(), 4096)!
	defer {
		transport.close_fd(fd)
	}
	assert testkit.fd_write_all(fd, 'GET / HT'.bytes(), 5000)
	got, _ := cf_read(fd, 4096)
	assert got > 0, 'no 408'
	assert cf_conns_until(h, 0, 1000) >= 0, '${backend}: open after the 408'
}

// --- the write deadline (vanilla#540) -----------------------------------------

// cf_slow_handler takes 70 ms for each answer.
fn cf_slow_handler(req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	time.sleep(70 * time.millisecond)
	cf_append_big(mut res, cf_big_keep_head)
	return .done
}

// Limits.write_timeout_ms is what a client has to read what waits for it. The time
// that the handlers of a burst took before anything was sent is not its time: one
// that reads all along gets every answer, also when they took longer than that.
fn check_write_deadline_starts_at_the_send(backend server.IOBackend) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         cf_slow_handler
		workers:         1
		limits:          server.Limits{
			write_timeout_ms: 800 // the handlers take 1050 ms
		}
	})!
	defer {
		h.stop()
	}
	fd := cf_dial(h.port(), 64 * 1024)!
	defer {
		transport.close_fd(fd)
	}
	requests := 15 // below core.max_pending_write_bytes: all are answered before a send
	mut burst := []u8{}
	for _ in 0 .. requests {
		burst << cf_req
	}
	assert testkit.fd_write_all(fd, burst, 5000)
	want := requests * (cf_big_keep_head.len + cf_big_len)
	mut got := 0
	for got < want {
		n, _ := cf_read(fd, int_min(want - got, 1024 * 1024))
		if n == 0 {
			break
		}
		got += n
		time.sleep(10 * time.millisecond) // so that it takes the worker several turns
	}
	assert got == want, '${backend}: cut after ${got} of ${want} bytes'
}

// --- epoll -------------------------------------------------------------------------

fn test_epoll_resume_close() ! {
	$if linux {
		check_resume_close(.epoll)!
	}
}

fn test_epoll_resume_close_backpressure() ! {
	$if linux {
		check_resume_close_backpressure(.epoll)!
	}
}

fn test_epoll_pipelined_resume_close() ! {
	$if linux {
		check_pipelined_resume_close(.epoll)!
	}
}

fn test_epoll_pipelined_resume_close_backpressure() ! {
	$if linux {
		check_pipelined_resume_close_backpressure(.epoll)!
	}
}

fn test_epoll_resume_close_after_request_during_park() ! {
	$if linux {
		check_resume_close_after_request_during_park(.epoll)!
	}
}

fn test_epoll_handler_close_backpressure() ! {
	$if linux {
		check_handler_close_backpressure(.epoll)!
	}
}

fn test_epoll_handler_close_with_read_timeout() ! {
	$if linux {
		check_handler_close_with_read_timeout(.epoll)!
	}
}

fn test_epoll_handler_close_file_backpressure() ! {
	$if linux {
		check_handler_close_file_backpressure(.epoll)!
	}
}

fn test_epoll_close_serves_nothing_more() ! {
	$if linux {
		check_close_serves_nothing_more(.epoll)!
	}
}

fn test_epoll_close_half_closed_peer() ! {
	$if linux {
		check_close_half_closed_peer(.epoll)!
	}
}

fn test_epoll_error_close_behind_large_response() ! {
	$if linux {
		check_error_close_behind_large_response(.epoll)!
	}
}

fn test_epoll_suspend_without_watch_flushes() ! {
	$if linux {
		check_suspend_without_watch_flushes(.epoll)!
	}
}

fn test_epoll_half_close_with_partial_request() ! {
	$if linux {
		check_half_close_with_partial_request(.epoll)!
	}
}

fn test_epoll_close_drops_pipelined_leftover() ! {
	$if linux {
		check_close_drops_pipelined_leftover(.epoll)!
	}
}

fn test_epoll_close_with_partial_behind() ! {
	$if linux {
		check_close_with_partial_behind(.epoll)!
	}
}

fn test_epoll_half_closed_peer_sleeps_while_parked() ! {
	$if linux {
		check_half_closed_peer_sleeps_while_parked(.epoll)!
	}
}

fn test_epoll_takeover_close_backpressure() ! {
	$if linux {
		$if tinyc {
			eprintln('[test] takeover is inert under tcc; skipping')
			return
		}
		check_takeover_close_backpressure(.epoll)!
	}
}

fn test_epoll_staged_close_late_bytes() ! {
	$if linux {
		check_staged_close_late_bytes(.epoll)!
	}
}

fn test_epoll_staged_close_ends_at_the_limit() ! {
	$if linux {
		check_staged_close_ends_at_the_limit(.epoll)!
	}
}

fn test_epoll_staged_close_is_no_work_in_progress() ! {
	$if linux {
		check_staged_close_is_no_work_in_progress(.epoll)!
	}
}

fn test_epoll_shutdown_reads_what_a_staged_close_got() ! {
	$if linux {
		check_shutdown_reads_what_a_staged_close_got(.epoll)!
	}
}

fn test_epoll_staged_close_of_a_client_that_goes_on() ! {
	$if linux {
		check_staged_close_of_a_client_that_goes_on(.epoll)!
	}
}

fn test_epoll_a_deadline_closes_at_once() ! {
	$if linux {
		check_a_deadline_closes_at_once(.epoll)!
	}
}

fn test_epoll_write_deadline_starts_at_the_send() ! {
	$if linux {
		check_write_deadline_starts_at_the_send(.epoll)!
	}
}

// --- io_uring ----------------------------------------------------------------------

fn test_iouring_takeover_close_backpressure() ! {
	$if linux {
		$if tinyc {
			eprintln('[test] takeover is inert under tcc; skipping')
			return
		}
		if !vtest.iouring_ready()! {
			return
		}
		check_takeover_close_backpressure(.io_uring)!
	}
}

fn test_iouring_resume_close() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_resume_close(.io_uring)!
	}
}

fn test_iouring_resume_close_backpressure() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_resume_close_backpressure(.io_uring)!
	}
}

fn test_iouring_pipelined_resume_close() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_pipelined_resume_close(.io_uring)!
	}
}

fn test_iouring_resume_close_after_request_during_park() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_resume_close_after_request_during_park(.io_uring)!
	}
}

fn test_iouring_close_serves_nothing_more() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_close_serves_nothing_more(.io_uring)!
	}
}

// --- poll (-d vanilla_poll) --------------------------------------------------------

fn test_poll_handler_close_backpressure() ! {
	$if linux {
		$if vanilla_poll ? {
			check_handler_close_backpressure(.poll)!
		}
	}
}

fn test_poll_handler_close_with_read_timeout() ! {
	$if linux {
		$if vanilla_poll ? {
			check_handler_close_with_read_timeout(.poll)!
		}
	}
}

fn test_poll_handler_close_file_backpressure() ! {
	$if linux {
		$if vanilla_poll ? {
			check_handler_close_file_backpressure(.poll)!
		}
	}
}

fn test_poll_close_serves_nothing_more() ! {
	$if linux {
		$if vanilla_poll ? {
			check_close_serves_nothing_more(.poll)!
		}
	}
}

fn test_poll_close_half_closed_peer() ! {
	$if linux {
		$if vanilla_poll ? {
			check_close_half_closed_peer(.poll)!
		}
	}
}

fn test_poll_error_close_behind_large_response() ! {
	$if linux {
		$if vanilla_poll ? {
			check_error_close_behind_large_response(.poll)!
		}
	}
}

fn test_poll_suspend_without_watch_flushes() ! {
	$if linux {
		$if vanilla_poll ? {
			check_suspend_without_watch_flushes(.poll)!
		}
	}
}

fn test_poll_half_close_with_partial_request() ! {
	$if linux {
		$if vanilla_poll ? {
			check_half_close_with_partial_request(.poll)!
		}
	}
}

fn test_poll_close_drops_pipelined_leftover() ! {
	$if linux {
		$if vanilla_poll ? {
			check_close_drops_pipelined_leftover(.poll)!
		}
	}
}

fn test_poll_close_with_partial_behind() ! {
	$if linux {
		$if vanilla_poll ? {
			check_close_with_partial_behind(.poll)!
		}
	}
}

fn test_poll_half_closed_peer_sleeps_while_parked() ! {
	$if linux {
		$if vanilla_poll ? {
			check_half_closed_peer_sleeps_while_parked(.poll)!
		}
	}
}

fn test_poll_staged_close_late_bytes() ! {
	$if linux {
		$if vanilla_poll ? {
			check_staged_close_late_bytes(.poll)!
		}
	}
}

fn test_poll_staged_close_ends_at_the_limit() ! {
	$if linux {
		$if vanilla_poll ? {
			check_staged_close_ends_at_the_limit(.poll)!
		}
	}
}

fn test_poll_staged_close_is_no_work_in_progress() ! {
	$if linux {
		$if vanilla_poll ? {
			check_staged_close_is_no_work_in_progress(.poll)!
		}
	}
}

fn test_poll_shutdown_reads_what_a_staged_close_got() ! {
	$if linux {
		$if vanilla_poll ? {
			check_shutdown_reads_what_a_staged_close_got(.poll)!
		}
	}
}

fn test_poll_staged_close_of_a_client_that_goes_on() ! {
	$if linux {
		$if vanilla_poll ? {
			check_staged_close_of_a_client_that_goes_on(.poll)!
		}
	}
}

fn test_poll_write_deadline_starts_at_the_send() ! {
	$if linux {
		$if vanilla_poll ? {
			check_write_deadline_starts_at_the_send(.poll)!
		}
	}
}

fn test_poll_a_deadline_closes_at_once() ! {
	$if linux {
		$if vanilla_poll ? {
			check_a_deadline_closes_at_once(.poll)!
		}
	}
}

// --- kqueue (macOS) ----------------------------------------------------------------
// On macOS `IOBackend` has the single member `kqueue` (= 0), so the casts keep
// this file compiling on every OS. The takeover check runs with clang
// (takeover is inert under tcc).

fn test_kqueue_takeover_close_backpressure() ! {
	$if macos {
		$if tinyc {
			eprintln('[test] takeover is inert under tcc; skipping')
			return
		}
		check_takeover_close_backpressure(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_resume_close() ! {
	$if macos {
		check_resume_close(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_resume_close_backpressure() ! {
	$if macos {
		check_resume_close_backpressure(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_resume_close_after_request_during_park() ! {
	$if macos {
		check_resume_close_after_request_during_park(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_handler_close_backpressure() ! {
	$if macos {
		check_handler_close_backpressure(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_handler_close_with_read_timeout() ! {
	$if macos {
		check_handler_close_with_read_timeout(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_handler_close_file_backpressure() ! {
	$if macos {
		check_handler_close_file_backpressure(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_close_serves_nothing_more() ! {
	$if macos {
		check_close_serves_nothing_more(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_close_half_closed_peer() ! {
	$if macos {
		check_close_half_closed_peer(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_error_close_behind_large_response() ! {
	$if macos {
		check_error_close_behind_large_response(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_suspend_without_watch_flushes() ! {
	$if macos {
		check_suspend_without_watch_flushes(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_half_close_with_partial_request() ! {
	$if macos {
		check_half_close_with_partial_request(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_close_drops_pipelined_leftover() ! {
	$if macos {
		check_close_drops_pipelined_leftover(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_close_with_partial_behind() ! {
	$if macos {
		check_close_with_partial_behind(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_half_closed_peer_sleeps_while_parked() ! {
	$if macos {
		check_half_closed_peer_sleeps_while_parked(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_pipelined_resume_close() ! {
	$if macos {
		check_pipelined_resume_close(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_pipelined_resume_close_backpressure() ! {
	$if macos {
		check_pipelined_resume_close_backpressure(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_staged_close_late_bytes() ! {
	$if macos {
		check_staged_close_late_bytes(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_staged_close_ends_at_the_limit() ! {
	$if macos {
		check_staged_close_ends_at_the_limit(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_staged_close_is_no_work_in_progress() ! {
	$if macos {
		check_staged_close_is_no_work_in_progress(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_shutdown_reads_what_a_staged_close_got() ! {
	$if macos {
		check_shutdown_reads_what_a_staged_close_got(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_staged_close_of_a_client_that_goes_on() ! {
	$if macos {
		check_staged_close_of_a_client_that_goes_on(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_a_deadline_closes_at_once() ! {
	$if macos {
		check_a_deadline_closes_at_once(unsafe { server.IOBackend(0) })!
	}
}

// --- iocp (Windows) ----------------------------------------------------------

fn test_iocp_takeover_close_backpressure() ! {
	$if windows {
		$if tinyc {
			eprintln('[test] takeover is inert under tcc; skipping')
			return
		}
		check_takeover_close_backpressure(.iocp)!
	}
}

fn test_iocp_resume_close() ! {
	$if windows {
		check_resume_close(.iocp)!
	}
}

fn test_iocp_resume_close_backpressure() ! {
	$if windows {
		check_resume_close_backpressure(.iocp)!
	}
}

fn test_iocp_resume_close_after_request_during_park() ! {
	$if windows {
		check_resume_close_after_request_during_park(.iocp)!
	}
}

fn test_iocp_handler_close_backpressure() ! {
	$if windows {
		check_handler_close_backpressure(.iocp)!
	}
}

fn test_iocp_handler_close_with_read_timeout() ! {
	$if windows {
		check_handler_close_with_read_timeout(.iocp)!
	}
}

fn test_iocp_handler_close_file_backpressure() ! {
	$if windows {
		check_handler_close_file_backpressure(.iocp)!
	}
}

fn test_iocp_close_serves_nothing_more() ! {
	$if windows {
		check_close_serves_nothing_more(.iocp)!
	}
}

fn test_iocp_close_half_closed_peer() ! {
	$if windows {
		check_close_half_closed_peer(.iocp)!
	}
}

fn test_iocp_error_close_behind_large_response() ! {
	$if windows {
		check_error_close_behind_large_response(.iocp)!
	}
}

fn test_iocp_suspend_without_watch_flushes() ! {
	$if windows {
		check_suspend_without_watch_flushes(.iocp)!
	}
}

fn test_iocp_half_close_with_partial_request() ! {
	$if windows {
		check_half_close_with_partial_request(.iocp)!
	}
}

fn test_iocp_close_drops_pipelined_leftover() ! {
	$if windows {
		check_close_drops_pipelined_leftover(.iocp)!
	}
}

fn test_iocp_close_with_partial_behind() ! {
	$if windows {
		check_close_with_partial_behind(.iocp)!
	}
}

fn test_iocp_half_closed_peer_sleeps_while_parked() ! {
	$if windows {
		check_half_closed_peer_sleeps_while_parked(.iocp)!
	}
}

fn test_iocp_pipelined_resume_close() ! {
	$if windows {
		check_pipelined_resume_close(.iocp)!
	}
}

fn test_iocp_pipelined_resume_close_backpressure() ! {
	$if windows {
		check_pipelined_resume_close_backpressure(.iocp)!
	}
}

fn test_iocp_staged_close_late_bytes() ! {
	$if windows {
		check_staged_close_late_bytes(.iocp)!
	}
}

fn test_iocp_staged_close_ends_at_the_limit() ! {
	$if windows {
		check_staged_close_ends_at_the_limit(.iocp)!
	}
}

fn test_iocp_staged_close_is_no_work_in_progress() ! {
	$if windows {
		check_staged_close_is_no_work_in_progress(.iocp)!
	}
}

fn test_iocp_shutdown_reads_what_a_staged_close_got() ! {
	$if windows {
		check_shutdown_reads_what_a_staged_close_got(.iocp)!
	}
}

fn test_iocp_staged_close_of_a_client_that_goes_on() ! {
	$if windows {
		check_staged_close_of_a_client_that_goes_on(.iocp)!
	}
}

fn test_iocp_write_deadline_starts_at_the_send() ! {
	$if windows {
		check_write_deadline_starts_at_the_send(.iocp)!
	}
}

fn test_iocp_a_deadline_closes_at_once() ! {
	$if windows {
		check_a_deadline_closes_at_once(.iocp)!
	}
}
