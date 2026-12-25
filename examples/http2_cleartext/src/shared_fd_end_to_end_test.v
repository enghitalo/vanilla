module main

// Streams that wait on a fd the application owns (vanilla#143), as a pooled
// database connection: watch_fd_persistent over the bridge, end to end. The
// server runs the application below (Worker.app) behind the same bridge as the
// example's:
//   GET /own/N      — waits on a pipe of its own (request-owned)
//   GET /shared/N   — waits on the check's shared fd: one byte is one reply
//   GET /expiring/N — the same, for at most sf_deadline_ms, then answers 504
//   GET /two/N      — watches the shared fd, then a pipe of its own, in one
//                     call: the second ends the first, whose reply is still due
//   GET /two-own/N  — watches two pipes of its own: the first is closed
// Each answers `N:B`, with the byte B its continuation read. N, the request's
// number (0..sf_max), is the test's; the stream is the client's.
//
// What is checked:
//   - every stream gets the reply that was meant for it, whoever waited on the
//     fd before it: a stream that is served, reset, expired, or gone with its
//     connection;
//   - the runtime closes the fds the requests own, and never the shared one;
//   - PING and WINDOW_UPDATE are served while streams wait;
//   - a client that opens and resets streams never has more than 128 replies
//     due on the shared fd: past that a stream is refused before the
//     application runs;
//   - Server.shutdown() with no grace runs no continuation of the application.
// Takeover is inert under tcc (#173): run with gcc or clang.
import core
import http2
import server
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

const sf_max = 200
const sf_deadline_ms = 40
const sf_504 = 'HTTP/1.1 504 Gateway Timeout\r\nContent-Length: 8\r\n\r\nexpired\n'
const sf_head = 'HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\n'

struct SfReq {
mut:
	n int
	w i64 = -1 // the write end of its own pipe, the check's
	x i64 = -1 // /two-own: the write end of its first pipe
}

// SfShared is what the worker and the check share: atomics. One check runs at
// a time, on one worker.
struct SfShared {
mut:
	reqs     [200]SfReq
	started  i64 // requests the application ran
	answered i64 // continuations that answered
	orphans  i64 // replies consumed for a request that was over
	due      i64 // replies the shared fd still owes
	most_due i64
	pool_r   i64 = -1
	pool_w   i64 = -1
}

const sf = &SfShared{}

fn sf_start() !&vtest.Harness {
	C.signal(C.SIGPIPE, C.SIG_IGN) // a write to a pipe the runtime closed fails instead
	mut s := unsafe { sf }
	for i in 0 .. sf_max {
		s.reqs[i].n = i
		for p in [&s.reqs[i].w, &s.reqs[i].x] {
			if stdatomic.load_i64(p) >= 0 {
				C.close(int(stdatomic.load_i64(p)))
			}
			stdatomic.store_i64(p, -1)
		}
	}
	for p in [&s.started, &s.answered, &s.orphans, &s.due, &s.most_due] {
		stdatomic.store_i64(p, 0)
	}
	for p in [&s.pool_r, &s.pool_w] {
		if stdatomic.load_i64(p) >= 0 {
			C.close(int(stdatomic.load_i64(p)))
		}
	}
	mut fds := [2]i32{}
	if C.pipe(&fds[0]) != 0 {
		return error('pipe')
	}
	stdatomic.store_i64(&s.pool_r, i64(fds[0]))
	stdatomic.store_i64(&s.pool_w, i64(fds[1]))
	return vtest.start(server.ServerConfig{
		handler:    handle
		make_state: fn () voidptr {
			return &Worker{
				app: sf_app
			}
		}
		workers:    1
	})
}

fn sf_app(req []u8, mut res []u8, _client_fd int, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { sf }
	target := req.bytestr().all_after('GET ').all_before(' ')
	mut r := unsafe { &s.reqs[target.all_after_last('/').int()] }
	stdatomic.add_i64(&s.started, 1)
	pool := int(stdatomic.load_i64(&s.pool_r))
	route := target[1..].all_before('/')
	if route in ['shared', 'expiring', 'two'] {
		due := stdatomic.add_i64(&s.due, 1)
		if due > stdatomic.load_i64(&s.most_due) {
			stdatomic.store_i64(&s.most_due, due)
		}
	}
	match route {
		'shared' {
			event_loop.watch_fd_persistent(pool, .readable, sf_shared_done, voidptr(r))
		}
		'expiring' {
			event_loop.watch_fd_persistent_deadline(pool, .readable, sf_shared_done, voidptr(r),
				sf_deadline_ms)
		}
		'two' {
			event_loop.watch_fd_persistent(pool, .readable, sf_shared_done, voidptr(r))
			event_loop.watch_fd(sf_pipe(&r.w), .readable, sf_own_done, voidptr(r))
		}
		'two-own' {
			event_loop.watch_fd(sf_pipe(&r.x), .readable, sf_own_done, voidptr(r))
			event_loop.watch_fd(sf_pipe(&r.w), .readable, sf_own_done, voidptr(r))
		}
		else {
			event_loop.watch_fd(sf_pipe(&r.w), .readable, sf_own_done, voidptr(r))
		}
	}

	return .suspend
}

// sf_pipe makes a pipe: its write end goes to `w`, its read end is returned.
fn sf_pipe(w &i64) int {
	mut fds := [2]i32{}
	if C.pipe(&fds[0]) != 0 {
		return -1
	}
	stdatomic.store_i64(w, i64(fds[1]))
	return int(fds[0])
}

fn sf_answer(mut out []u8, n int, b u8) core.Step {
	mut s := unsafe { sf }
	stdatomic.add_i64(&s.answered, 1)
	core.append_str(mut out, sf_head)
	out << u8(`0` + n / 100)
	out << u8(`0` + n / 10 % 10)
	out << u8(`0` + n % 10)
	out << u8(`:`)
	out << b
	out << u8(`\n`)
	return .done
}

fn sf_own_done(mut out []u8, ready_fd int, _ready_fd_error bool, payload voidptr, _worker_state voidptr, mut _event_loop core.EventLoop) core.Step {
	r := unsafe { &SfReq(payload) }
	mut b := u8(0)
	C.vanilla_read(ready_fd, &b, 1)
	C.close(ready_fd)
	return sf_answer(mut out, r.n, b)
}

fn sf_shared_done(mut out []u8, ready_fd int, _ready_fd_error bool, payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { sf }
	if event_loop.timed_out() {
		core.append_str(mut out, sf_504)
		return .done
	}
	r := unsafe { &SfReq(payload) }
	mut b := u8(0)
	C.vanilla_read(ready_fd, &b, 1)
	stdatomic.sub_i64(&s.due, 1)
	if event_loop.orphaned() {
		stdatomic.add_i64(&s.orphans, 1)
		return .done
	}
	return sf_answer(mut out, r.n, b)
}

// --- the client ---------------------------------------------------------------

fn sf_opening() []u8 {
	mut b := []u8{}
	b << http2.preface
	http2.write_settings(mut b, [])
	return b
}

fn sf_get(mut b []u8, stream_id u32, path string) {
	mut block := []u8{}
	http2.encode_indexed(mut block, 2) // :method GET
	http2.encode_indexed(mut block, 6) // :scheme http
	http2.encode_literal_name_idx(mut block, 4, path)
	http2.encode_literal_name_idx(mut block, 1, 'x.test')
	http2.write_frame_header(mut b, .headers, http2.flag_end_headers | http2.flag_end_stream,
		stream_id, block.len)
	b << block
}

fn sf_ping(mut b []u8) {
	http2.write_frame_header(mut b, .ping, 0, 0, 8)
	b << []u8{len: 8, init: 0x5a}
}

// sf_count counts the whole frames of acc that f picks.
fn sf_count(acc []u8, f fn (http2.FrameHeader, []u8) bool) int {
	mut n := 0
	mut pos := 0
	for pos + 9 <= acc.len {
		fh := http2.parse_frame_header(acc[pos..]) or { break }
		end := pos + 9 + int(fh.length)
		if end > acc.len {
			break
		}
		if f(fh, acc[pos + 9..end]) {
			n++
		}
		pos = end
	}
	return n
}

fn sf_pongs(acc []u8) int {
	return sf_count(acc, fn (fh http2.FrameHeader, _ []u8) bool {
		return fh.type_ == .ping && fh.flags & http2.flag_ack != 0
	})
}

fn sf_refused(acc []u8) int {
	return sf_count(acc, fn (fh http2.FrameHeader, _ []u8) bool {
		return fh.type_ == .rst_stream
	})
}

// sf_got is the body stream_id received.
fn sf_got(acc []u8, stream_id u32) string {
	mut body := []u8{}
	mut pos := 0
	for pos + 9 <= acc.len {
		fh := http2.parse_frame_header(acc[pos..]) or { break }
		end := pos + 9 + int(fh.length)
		if end > acc.len {
			break
		}
		if fh.type_ == .data && fh.stream_id == stream_id {
			body << acc[pos + 9..end]
		}
		pos = end
	}
	return body.bytestr()
}

// sf_answered: stream_id was answered, or some stream was refused (which the
// check then fails on: vtest has no clock).
fn sf_answered(stream_id u32) fn (acc []u8) bool {
	return fn [stream_id] (acc []u8) bool {
		return sf_got(acc, stream_id).ends_with('\n') || sf_refused(acc) > 0
	}
}

// sf_open sends one connection's opening, `req` and a PING. The PING is
// answered once the requests ran, and while they wait.
fn sf_open(mut h vtest.Harness, req []u8) !vtest.Group {
	mut b := sf_opening()
	b << req
	sf_ping(mut b)
	o := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  b
					until: fn (acc []u8) bool {
						return sf_pongs(acc) == 1
					}
				},
			]
		},
	])!
	assert o.conns[0].connect_err == ''
	assert !o.conns[0].unmet
	assert sf_refused(o.conns[0].raw) == 0, 'a stream was refused: ${o.conns[0].raw.hex()}'
	return o.group
}

// sf_sync sends `bytes` and a PING, and waits for the n-th answer to one: the
// server has read all of `bytes`.
fn sf_sync(mut h vtest.Harness, g vtest.Group, bytes []u8, n int) !vtest.Outcome {
	mut b := bytes.clone()
	sf_ping(mut b)
	return h.send(g, b, fn [n] (acc []u8) bool {
		return sf_pongs(acc) >= n
	})
}

// sf_dial connects a client the check drives by hand, and sends `b`.
fn sf_dial(port int, b []u8) !int {
	fd := transport.dial_tcp('127.0.0.1', port)!
	mut sent := 0
	for _ in 0 .. 2000 { // the connect may still be in flight
		n := C.vanilla_write(fd, unsafe { &b[sent] }, u64(b.len - sent))
		if n > 0 {
			sent += n
		}
		if sent == b.len {
			return fd
		}
		time.sleep(time.millisecond)
	}
	transport.close_fd(fd)
	return error('the client could not send')
}

fn sf_until(counter &i64, want i64) bool {
	for _ in 0 .. 2000 {
		if stdatomic.load_i64(counter) == want {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

fn sf_put(fd &i64, b u8) bool {
	return C.vanilla_write(int(stdatomic.load_i64(fd)), &b, 1) == 1
}

// sf_reply is one reply on the shared fd.
fn sf_reply(b u8) bool {
	mut s := unsafe { sf }
	return sf_put(&s.pool_w, b)
}

fn sf_pool_is_open() bool {
	s := unsafe { sf }
	return C.fcntl(int(stdatomic.load_i64(&s.pool_r)), C.F_GETFD, 0) != -1
}

// --- checks -------------------------------------------------------------------

// PING and WINDOW_UPDATE while two streams wait; the last asked for is the
// first answered.
fn check_the_connection_goes_on() ! {
	mut h := sf_start()!
	defer {
		h.stop()
	}
	mut s := unsafe { sf }
	mut b := []u8{}
	// A stream window of 2: 6 bytes of body need WINDOW_UPDATE.
	http2.write_settings(mut b, [http2.Setting{
		id:  4
		val: 2
	}])
	sf_get(mut b, 1, '/own/1')
	sf_get(mut b, 3, '/own/3')
	sf_get(mut b, 5, '/own/5')
	g := sf_open(mut h, b)!
	assert sf_put(&s.reqs[5].w, `c`)
	h.wait(g, fn (acc []u8) bool {
		return sf_got(acc, 5) == '00'
	})!
	mut wu := []u8{}
	http2.write_window_update(mut wu, 5, 100)
	http2.write_window_update(mut wu, 1, 100)
	http2.write_window_update(mut wu, 3, 100)
	h.send(g, wu, sf_answered(5))!
	assert sf_put(&s.reqs[3].w, `b`)
	h.wait(g, sf_answered(3))!
	assert sf_put(&s.reqs[1].w, `a`)
	o := h.wait(g, sf_answered(1))!
	raw := o.conns[0].raw
	assert [sf_got(raw, 1), sf_got(raw, 3), sf_got(raw, 5)] == ['001:a\n', '003:b\n', '005:c\n']
}

// Four streams on the shared fd. The second is reset by its client: its reply
// goes to nobody, and the third still gets its own.
fn check_shared_fd() ! {
	mut h := sf_start()!
	defer {
		h.stop()
	}
	mut s := unsafe { sf }
	mut b := []u8{}
	sf_get(mut b, 1, '/shared/1')
	sf_get(mut b, 3, '/shared/3')
	sf_get(mut b, 5, '/shared/5')
	g := sf_open(mut h, b)!
	mut rst := []u8{}
	http2.write_rst_stream(mut rst, 3, .cancel)
	sf_sync(mut h, g, rst, 2)!
	assert sf_reply(`A`)
	h.wait(g, sf_answered(1))!
	assert sf_reply(`B`)
	assert sf_until(&s.orphans, 1), 'the reply of the stream that was reset was not consumed for it'
	assert sf_reply(`C`)
	o := h.wait(g, sf_answered(5))!
	raw := o.conns[0].raw
	assert [sf_got(raw, 1), sf_got(raw, 3), sf_got(raw, 5)] == ['001:A\n', '', '005:C\n']
	assert sf_pool_is_open()
}

// A client leaves with eight streams waiting, half on the shared fd.
fn check_client_leaves() ! {
	mut h := sf_start()!
	defer {
		h.stop()
	}
	mut s := unsafe { sf }
	mut srv := h.server_ref()
	mut b := sf_opening()
	for i in 0 .. 8 {
		sf_get(mut b, u32(2 * i + 1), if i % 2 == 0 { '/own/${i}' } else { '/shared/${i}' })
	}
	fd := sf_dial(h.port(), b)!
	assert sf_until(&s.started, 8)
	C.close(fd)
	assert sf_until(&srv.active_conns.n, 0), 'the connection outlived its client'
	for i in [0, 2, 4, 6] {
		mut gone := false
		for _ in 0 .. 2000 {
			gone = !sf_put(&s.reqs[i].w, `a`)
			if gone {
				break
			}
			time.sleep(time.millisecond)
		}
		assert gone, 'the fd of the request ${i} is still open'
	}
	assert sf_pool_is_open(), 'the runtime closed the shared fd'
	mut next := []u8{}
	sf_get(mut next, 1, '/shared/9')
	g := sf_open(mut h, next)!
	for i, c in 'ABCD'.bytes() {
		assert sf_reply(c)
		assert sf_until(&s.orphans, i64(i) + 1), 'the reply ${i} was not consumed'
	}
	assert sf_reply(`E`)
	o := h.wait(g, sf_answered(1))!
	assert sf_got(o.conns[0].raw, 1) == '009:E\n'
	assert stdatomic.load_i64(&s.answered) == 1
}

// A stream's deadline passes, and another stream waits on the same fd after
// it: the late reply is nobody's, the next one is the second stream's.
fn check_deadline() ! {
	mut h := sf_start()!
	defer {
		h.stop()
	}
	mut s := unsafe { sf }
	mut b := []u8{}
	sf_get(mut b, 1, '/expiring/1')
	g := sf_open(mut h, b)!
	h.wait(g, sf_answered(1))!
	b.clear()
	sf_get(mut b, 3, '/shared/3')
	sf_sync(mut h, g, b, 2)!
	assert sf_reply(`L`)
	assert sf_until(&s.orphans, 1), 'the late reply was not consumed for the stream that expired'
	assert sf_reply(`M`)
	o := h.wait(g, sf_answered(3))!
	raw := o.conns[0].raw
	assert [sf_got(raw, 1), sf_got(raw, 3)] == ['expired\n', '003:M\n']
}

// Two watches in one call of the handler: the second ends the first.
fn check_two_watches() ! {
	mut h := sf_start()!
	defer {
		h.stop()
	}
	mut s := unsafe { sf }
	mut b := []u8{}
	sf_get(mut b, 1, '/two/1')
	sf_get(mut b, 3, '/two-own/3')
	sf_get(mut b, 5, '/shared/5')
	g := sf_open(mut h, b)!
	assert !sf_put(&s.reqs[3].x, `x`), 'the first pipe of a request that moved on is still open'
	assert sf_put(&s.reqs[3].w, `b`)
	h.wait(g, sf_answered(3))!
	assert sf_put(&s.reqs[1].w, `a`)
	h.wait(g, sf_answered(1))!
	assert sf_reply(`L`)
	assert sf_until(&s.orphans, 1), 'the reply of a watch that was given up was not consumed'
	assert sf_reply(`M`)
	o := h.wait(g, sf_answered(5))!
	raw := o.conns[0].raw
	assert [sf_got(raw, 1), sf_got(raw, 3), sf_got(raw, 5)] == ['001:a\n', '003:b\n', '005:M\n']
}

// A client opens 50 streams and resets them, 20 times over. The replies stay
// due, so past 128 of them its streams are refused, and served again once they
// came. (A stream reset in the write that opened it never runs.)
fn check_open_and_reset() ! {
	mut h := sf_start()!
	defer {
		h.stop()
	}
	mut s := unsafe { sf }
	g := sf_open(mut h, [])!
	mut b := []u8{}
	mut pongs := 1
	for round in 0 .. 20 {
		b.clear()
		for i in 0 .. 50 {
			sf_get(mut b, u32(100 * round + 2 * i + 1), '/shared/1')
		}
		pongs++
		opened := sf_sync(mut h, g, b, pongs)!
		// Before anything was reset there is room for all of them.
		assert round > 0 || sf_refused(opened.conns[0].raw) == 0
		b.clear()
		for i in 0 .. 50 {
			http2.write_rst_stream(mut b, u32(100 * round + 2 * i + 1), .cancel)
		}
		pongs++
		sf_sync(mut h, g, b, pongs)!
	}
	mut o := h.wait(g, fn (_ []u8) bool {
		return true
	})!
	assert !o.conns[0].eof, 'the connection was closed'
	assert stdatomic.load_i64(&s.most_due) <= http2.max_concurrent_streams, '${stdatomic.load_i64(&s.most_due)} replies were due at once'
	due := stdatomic.load_i64(&s.due)
	assert due == http2.max_concurrent_streams, '${due} streams ran'
	for _ in 0 .. due {
		assert sf_reply(`x`)
	}
	assert sf_until(&s.orphans, due)
	b.clear()
	sf_get(mut b, 2001, '/shared/7')
	sf_sync(mut h, g, b, pongs + 1)!
	assert sf_reply(`Z`)
	o = h.wait(g, fn (acc []u8) bool {
		return sf_got(acc, 2001).ends_with('\n')
	})!
	assert sf_got(o.conns[0].raw, 2001) == '007:Z\n'
}

// shutdown() with no grace and a hundred streams waiting: the application is
// not called again. (The fds the requests own are closed by the worker's stop
// step, the drain()/shutdown() contract.)
fn check_shutdown() ! {
	mut h := sf_start()!
	defer {
		h.stop()
	}
	mut s := unsafe { sf }
	mut b := []u8{}
	for i in 0 .. 100 {
		sf_get(mut b, u32(2 * i + 1), if i % 2 == 0 { '/own/${i}' } else { '/shared/${i}' })
	}
	sf_open(mut h, b)!
	h.server_ref().shutdown(0)
	mut gone := false
	for _ in 0 .. 2000 {
		gone = !sf_put(&s.reqs[0].w, `a`)
		if gone {
			break
		}
		time.sleep(time.millisecond)
	}
	assert gone, 'the fd of a waiting request is still open after shutdown()'
	assert sf_pool_is_open(), 'the runtime closed the shared fd'
	sf_reply(`x`)
	time.sleep(50 * time.millisecond)
	assert stdatomic.load_i64(&s.answered) == 0 && stdatomic.load_i64(&s.orphans) == 0
}

fn test_the_connection_goes_on_while_streams_wait() ! {
	if sf_runs() {
		check_the_connection_goes_on()!
	}
}

fn test_streams_share_a_fd() ! {
	if sf_runs() {
		check_shared_fd()!
		check_two_watches()!
	}
}

fn test_a_client_leaves_its_streams_waiting() ! {
	if sf_runs() {
		check_client_leaves()!
	}
}

fn test_a_stream_expires_on_a_shared_fd() ! {
	if sf_runs() {
		check_deadline()!
	}
}

fn test_open_and_reset_is_bounded() ! {
	if sf_runs() {
		check_open_and_reset()!
	}
}

fn test_shutdown_leaves_the_application_alone() ! {
	if sf_runs() {
		check_shutdown()!
	}
}

fn sf_runs() bool {
	$if tinyc {
		eprintln('[test] takeover is inert under tcc; skipping')
		return false
	}
	$if linux || macos {
		return true
	}
	return false
}
