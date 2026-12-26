// core.queue_file end to end on the workers that send a queued file region
// themselves: epoll (Linux) and kqueue (macOS) with sendfile(2), IOCP
// (Windows) from a buffer of its own. The slot's hygiene
// (which steps keep a region, which calls may queue one) is in
// tests/backend_behaviors_test.v, and the interim 100 Continue behind a
// region in tests/expect_100_file_test.v. Here, what happens to the bytes:
//   * a 24 MiB file goes out and the connection lives on: its body never
//     enters the write buffer, whose pending cap (core.max_pending_write_bytes,
//     8 MiB) would close the connection after it;
//   * a region that starts and ends off any page or chunk boundary (a Range),
//     through a socket that takes it a few KiB at a time: every send that
//     stops midway resumes where it stopped;
//   * a request pipelined behind a region, in the same write, on a later one
//     while the region is still going out, and behind another region: the
//     answers arrive whole and in order;
//   * requests behind a file too large to be copied ahead of them wait for it,
//     however slowly the client takes it (epoll, IOCP);
//   * .close after a region, and a client that half-closes while one is
//     going out: all of it arrives, then an orderly close;
//   * a client that stops reading mid-file is closed by write_timeout_ms, one
//     that leaves mid-file frees its max_connections slot, and a read timeout
//     never puts a 408 inside a body still going out.
//
// The checks are backend-agnostic (check_*(backend), invoked per backend).
// queue_file is inert under tcc (core/sendfile_slot.h): the handler then
// writes the bytes itself and nothing here would be tested, so every test
// skips there. Run with a real compiler, as CI does:
//
//   v -cc clang test tests/queue_file_test.v   # macOS
//   v -cc gcc test tests/queue_file_test.v     # Linux
import os
import time
import server
import core
import http1_1.response
import socket
import strconv
import sync.stdatomic
import testkit
import transport
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int
fn C.vanilla_send(fd int, buf voidptr, n u64, flags int) int

// The file behind every route: three times the write buffer's pending cap.
const qf_file_len = 24 * 1024 * 1024
// GET /mid: a region off every boundary (page, sendfile chunk), longer than
// one sendfile chunk (1 MiB).
const qf_mid_off = 3 * 1024 * 1024 + 12345
const qf_mid_len = 2 * 1024 * 1024 + 77
// GET /tail: the file's last bytes, small enough for any socket buffer.
const qf_tail_len = 64
// GET /past: a region twice as long as what the file has left at its offset.
const qf_past_have = 1000
// How much of GET /whole a client reads before it stops reading or leaves.
const qf_read_first = 256 * 1024
// /x<n> (the first n bytes of the fixture) goes out through a send buffer of
// this size. Lengths within qf_fill_span of it are all five digits long, so
// their heads have one length.
const qf_fill_sndbuf = 32 * 1024
const qf_fill_span = 96

const qf_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok'.bytes()
const qf_head = 'HTTP/1.1 200 OK\r\nContent-Length: '.bytes()
const qf_keep = '\r\nConnection: keep-alive\r\n\r\n'.bytes()
const qf_close = '\r\nConnection: close\r\n\r\n'.bytes()
const qf_get_ok = 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const qf_get_whole = 'GET /whole HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const qf_get_mid = 'GET /mid HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const qf_get_tail = 'GET /tail HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const qf_get_close = 'GET /close HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const qf_get_low = 'GET /low HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const qf_get_past = 'GET /past HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const qf_get_bad = 'GET /bad HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
// The start of a request that never completes.
const qf_partial = 'GET / HTTP/1.1\r\nHo'.bytes()
// The head of a request that waits for a 100 Continue before its 5-byte body.
const qf_post_head = 'POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n'.bytes()
const qf_continue = 'HTTP/1.1 100 Continue\r\n\r\n'.bytes()

// QfFile is the fixture file, opened once for the whole binary, and its
// bytes, to compare against.
struct QfFile {
	fd   int
	data []u8
}

// Made once: 24 MiB written and kept in memory per check would be most of
// this file's run time.
const qf_fx = qf_make_file()

// qf_make_file writes the fixture: qf_file_len bytes that depend on their
// position, so a region sent from a wrong offset, or twice, shows. The file
// is unlinked right away: the fd keeps it alive, and nothing is left behind.
@[direct_array_access]
fn qf_make_file() &QfFile {
	mut data := []u8{len: qf_file_len}
	for i in 0 .. qf_file_len {
		data[i] = u8(i * 7 + (i >> 9) * 13 + (i >> 17))
	}
	path := os.join_path(os.temp_dir(), 'vanilla_queue_file_${os.getpid()}.bin')
	os.write_file_array(path, data) or { panic(err) }
	fd := C.open(&char(path.str), C.O_RDONLY)
	testkit.remove_open(path, fd) or {}
	if fd < 0 {
		panic('queue_file_test: cannot open ${path}')
	}
	return &QfFile{
		fd:   fd
		data: data
	}
}

fn qf_wi(mut out []u8, n i64) {
	mut scratch := [24]u8{}
	mut view := unsafe { (&scratch[0]).vbytes(scratch.len) }
	written := strconv.write_dec(n, mut view)
	if written > 0 {
		unsafe { out.push_many(&scratch[0], written) }
	}
}

// qf_num is the decimal number at req[from].
@[direct_array_access]
fn qf_num(req []u8, from int) i64 {
	mut n := i64(0)
	for i := from; i < req.len && req[i] >= `0` && req[i] <= `9`; i++ {
		n = n * 10 + i64(req[i] - `0`)
	}
	return n
}

// qf_route is the region a request's target names: its offset and length in
// the fixture, and whether its response closes. ok is false for any other
// target.
@[direct_array_access]
fn qf_route(req []u8) (i64, i64, bool, bool) {
	// 'GET /x': the target's second byte tells the routes apart.
	if req.len < 6 || req[4] != `/` {
		return 0, 0, false, false
	}
	return match req[5] {
		`w` { 0, i64(qf_file_len), false, true }
		`m` { i64(qf_mid_off), i64(qf_mid_len), false, true }
		`t` { i64(qf_file_len - qf_tail_len), i64(qf_tail_len), false, true }
		`c` { i64(qf_mid_off), i64(qf_mid_len), true, true }
		`l` { 0, i64(qf_file_len), false, true }
		`p` { i64(qf_file_len - qf_past_have), i64(2 * qf_past_have), false, true }
		`b` { 0, i64(qf_tail_len), false, true }
		`x` { 0, qf_num(req, 6), false, true }
		else { 0, 0, false, false }
	}
}

// qf_handler answers /whole, /mid, /tail, /close, /low and /past with a head
// and their region handed off with core.queue_file (counted in `accepted`;
// where the hand-off is refused the handler reads the bytes into `res`), and
// anything else with qf_ok. small_sndbuf pins the client socket's send
// buffer to 4 KiB first, so a region goes out a few KiB at a time. /low is
// /whole behind a 32 KiB send low-water mark on macOS, whose sendfile(2)
// stops below the mark: while the region waits for the socket there is room
// left for a small send(2), such as a 408 written straight to it. /past
// promises twice the bytes its region has, and /bad hands off the client
// socket itself, which no sendfile(2) reads from. /x<n> is the first n bytes
// behind a send buffer of qf_fill_sndbuf bytes.
fn qf_handler(small_sndbuf bool, accepted &core.Counter) core.Handler {
	file_fd := qf_fx.fd
	return fn [file_fd, small_sndbuf, accepted] (req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
		off, length, closes, ok := qf_route(req)
		if !ok {
			res << qf_ok
			return .done
		}
		if small_sndbuf {
			sz := i32(4096)
			C.setsockopt(client_fd, C.SOL_SOCKET, C.SO_SNDBUF, &sz, u32(sizeof(i32)))
		}
		if req[5] == `x` {
			sz := i32(qf_fill_sndbuf)
			C.setsockopt(client_fd, C.SOL_SOCKET, C.SO_SNDBUF, &sz, u32(sizeof(i32)))
		}
		$if macos {
			if req[5] == `l` {
				low := i32(32 * 1024)
				C.setsockopt(client_fd, C.SOL_SOCKET, C.SO_SNDLOWAT, &low, u32(sizeof(i32)))
			}
		}
		res << qf_head
		qf_wi(mut res, length)
		res << if closes { qf_close } else { qf_keep }
		from := if req[5] == `b` { client_fd } else { file_fd }
		if core.queue_file(from, off, length) {
			stdatomic.add_i64(&accepted.n, 1)
		} else {
			core.append_file_region(mut res, from, off, length)
		}
		return if closes { core.Step.close } else { core.Step.done }
	}
}

// qf_want is the response qf_handler gives `req`, byte for byte (for /past:
// its head and the bytes the file has).
fn qf_want(req []u8) []u8 {
	off, length, closes, ok := qf_route(req)
	if !ok {
		return qf_ok.clone()
	}
	mut want := []u8{cap: 128 + int(length)}
	want << qf_head
	qf_wi(mut want, length)
	want << if closes { qf_close } else { qf_keep }
	have := if off + length > qf_file_len { i64(qf_file_len) - off } else { length }
	unsafe { want.push_many(&u8(qf_fx.data.data) + int(off), int(have)) }
	return want
}

// qf_same returns an error unless got is exactly want, naming the first byte
// that differs (the arrays are too large to print).
@[direct_array_access]
fn qf_same(what string, got []u8, want []u8) ! {
	if got == want {
		return
	}
	n := if got.len < want.len { got.len } else { want.len }
	mut at := n
	for i in 0 .. n {
		if got[i] != want[i] {
			at = i
			break
		}
	}
	return error('${what}: got ${got.len} bytes, want ${want.len}; they differ from byte ${at}')
}

// qf_handoffs returns an error unless the worker accepted exactly `want`
// hand-offs: otherwise the handler wrote the bytes itself and the check
// around it tested nothing.
fn qf_handoffs(backend server.IOBackend, accepted &core.Counter, want i64) ! {
	got := stdatomic.load_i64(&accepted.n)
	if got != want {
		return error('${backend}: ${got} core.queue_file hand-offs accepted, want ${want}')
	}
}

// qf_len_reached is a round's `until`: n bytes have arrived.
fn qf_len_reached(n int) fn (acc []u8) bool {
	return fn [n] (acc []u8) bool {
		return acc.len >= n
	}
}

// check_large_file_keeps_connection: GET /whole, then GET / on the same
// connection. The 24 MiB body is three times the write buffer's pending cap:
// copied through the buffer it would end the connection after the first
// response (the worker's rule for a peer that does not read), so the second
// answer proves the body went out as a file. Byte-exact, which also covers
// every resume of a send that the socket stopped midway.
fn check_large_file_keeps_connection(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	mut want := qf_want(qf_get_whole)
	want << qf_ok
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(false, accepted)
		workers:         1
	}, [
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  qf_get_whole
					until: qf_len_reached(want.len - qf_ok.len)
				},
				vtest.Round{
					send:  qf_get_ok
					until: qf_len_reached(want.len)
				},
			]
		},
	])!
	c := out.conns[0]
	if c.connect_err != '' {
		return error(c.connect_err)
	}
	if c.unmet {
		return error('${backend}: the connection ended after ${c.raw.len} of ${want.len} bytes')
	}
	qf_same('${backend}: GET /whole, then GET /', c.raw, want)!
	qf_handoffs(backend, accepted, 1)!
	assert out.active_after == 0
	assert out.inflight_after == 0
}

// check_region_through_small_socket: GET /mid through a 4 KiB send buffer,
// then GET / once it is all there. The region starts and ends off every
// boundary and is longer than one sendfile chunk, and the socket takes it a
// few KiB at a time: each send that stops midway must resume at the byte
// where it stopped.
fn check_region_through_small_socket(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	mut want := qf_want(qf_get_mid)
	want << qf_ok
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(true, accepted)
		workers:         1
	}, [
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  qf_get_mid
					until: qf_len_reached(want.len - qf_ok.len)
				},
				vtest.Round{
					send:  qf_get_ok
					until: qf_len_reached(want.len)
				},
			]
		},
	])!
	c := out.conns[0]
	if c.connect_err != '' {
		return error(c.connect_err)
	}
	if c.unmet {
		return error('${backend}: the connection ended after ${c.raw.len} of ${want.len} bytes')
	}
	qf_same('${backend}: GET /mid through a 4 KiB send buffer', c.raw, want)!
	qf_handoffs(backend, accepted, 1)!
	assert out.active_after == 0
}

// check_pipelined_behind_region: the answers to requests pipelined around a
// region arrive whole and in order, on one connection per shape:
//   1. GET /tail and GET / in one write: the region is still to be sent when
//      the second request is answered;
//   2. GET /mid through a 4 KiB send buffer, and GET / once its head has
//      arrived: the region is mid-send, waiting for the socket, when the
//      second request comes;
//   3. GET /tail, GET /mid and GET / in one write: a region behind a region.
fn check_pipelined_behind_region(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(true, accepted)
		workers:         1
	})!
	defer {
		h.stop()
	}
	mut want_same := qf_want(qf_get_tail)
	want_same << qf_ok
	mut burst := qf_get_tail.clone()
	burst << qf_get_ok
	same := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  burst
					until: qf_len_reached(want_same.len)
				},
			]
		},
	])!
	s := same.conns[0]
	if s.connect_err != '' {
		return error(s.connect_err)
	}
	qf_same('${backend}: GET /tail and GET / in one write', s.raw, want_same)!
	qf_handoffs(backend, accepted, 1)!

	mut want_later := qf_want(qf_get_mid)
	want_later << qf_ok
	later := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  qf_get_mid
					until: vtest.headers_seen
				},
				vtest.Round{
					send:  qf_get_ok
					until: qf_len_reached(want_later.len)
				},
			]
		},
	])!
	l := later.conns[0]
	if l.connect_err != '' {
		return error(l.connect_err)
	}
	if l.unmet {
		return error('${backend}: GET / behind a region mid-send: the connection ended after ${l.raw.len} of ${want_later.len} bytes')
	}
	qf_same('${backend}: GET / behind a region mid-send', l.raw, want_later)!
	qf_handoffs(backend, accepted, 2)!

	mut want_two := qf_want(qf_get_tail)
	want_two << qf_want(qf_get_mid)
	want_two << qf_ok
	mut three := qf_get_tail.clone()
	three << qf_get_mid
	three << qf_get_ok
	two := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  three
					until: qf_len_reached(want_two.len)
				},
			]
		},
	])!
	t := two.conns[0]
	if t.connect_err != '' {
		return error(t.connect_err)
	}
	if t.unmet {
		return error('${backend}: a region behind a region: the connection ended after ${t.raw.len} of ${want_two.len} bytes')
	}
	qf_same('${backend}: GET /tail, GET /mid and GET / in one write', t.raw, want_two)!
	qf_handoffs(backend, accepted, 4)!
}

// check_close_after_region: a .close step whose body is a region that the
// socket takes a few KiB at a time. All of it arrives, then an orderly close,
// not a reset. Two shapes: the client just reads, and the client half-closes
// once the head has arrived (the worker reads its EOF while the region is
// still going out, and must finish it).
fn check_close_after_region(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	want := qf_want(qf_get_close)
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(true, accepted)
		workers:         1
	}, [
		vtest.Script{
			rounds:   [
				vtest.Round{
					send:  qf_get_close
					until: qf_len_reached(want.len)
				},
			]
			then_eof: true
		},
		vtest.Script{
			rounds:   [
				vtest.Round{
					send:  qf_get_close
					until: vtest.headers_seen
				},
				vtest.Round{
					until: qf_len_reached(want.len)
				},
			]
			shut_wr:  true
			then_eof: true
		},
	])!
	for i, c in out.conns {
		what := if i == 0 {
			'a .close after a region'
		} else {
			'a .close after a region, the client half-closed'
		}
		if c.connect_err != '' {
			return error(c.connect_err)
		}
		qf_same('${backend}: ${what}', c.raw, want)!
		if !c.eof || c.reset {
			return error('${backend}: ${what}: eof=${c.eof} reset=${c.reset}, want an orderly close')
		}
	}
	qf_handoffs(backend, accepted, 2)!
	assert out.active_after == 0
}

// check_half_close_mid_region: the client sends GET /mid, reads the head,
// then half-closes. The worker reads that EOF with nothing left in its write
// buffer and the region still going out: the response is still owed (RFC
// 9112 §9.6). All of it arrives, then the close.
fn check_half_close_mid_region(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	want := qf_want(qf_get_mid)
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(true, accepted)
		workers:         1
	}, [
		vtest.Script{
			rounds:   [
				vtest.Round{
					send:  qf_get_mid
					until: vtest.headers_seen
				},
				vtest.Round{
					until: qf_len_reached(want.len)
				},
			]
			shut_wr:  true
			then_eof: true
		},
	])!
	c := out.conns[0]
	if c.connect_err != '' {
		return error(c.connect_err)
	}
	qf_same('${backend}: half-close while a region goes out', c.raw, want)!
	if !c.eof {
		return error('${backend}: half-close while a region goes out: the server must close after the response')
	}
	qf_handoffs(backend, accepted, 1)!
	assert out.active_after == 0
}

// qf_dial opens a blocking connection to the server.
fn qf_dial(port int) !int {
	fd := transport.dial_tcp('127.0.0.1', port)!
	// The connect may still be in flight, and macOS refuses a send until it
	// completes (ENOTCONN).
	if !testkit.fd_wait_writable(fd, 5000) {
		transport.close_fd(fd)
		return error('connect to ${port} did not complete')
	}
	socket.set_blocking(fd, true)
	socket.set_nosigpipe(fd)
	return fd
}

// qf_dial_first opens a blocking connection, sends `req` (a request for the
// whole file, and what follows it) and reads exactly qf_read_first bytes of
// the answer. Returns the fd.
fn qf_dial_first(port int, req []u8) !int {
	fd := qf_dial(port)!
	if C.vanilla_send(fd, req.data, u64(req.len), 0) != req.len {
		transport.close_fd(fd)
		return error('could not send the request')
	}
	mut buf := []u8{len: 64 * 1024}
	mut got := 0
	for got < qf_read_first {
		left := qf_read_first - got
		n := C.vanilla_recv(fd, buf.data, u64(if left < buf.len { left } else { buf.len }),
			0)
		if n <= 0 {
			transport.close_fd(fd)
			return error('the server ended the response after ${got} bytes')
		}
		got += n
	}
	return fd
}

// qf_read_rest reads fd to its end and returns everything it received.
fn qf_read_rest(fd int) []u8 {
	mut acc := []u8{cap: 1024 * 1024}
	mut buf := []u8{len: 64 * 1024}
	for {
		n := C.vanilla_recv(fd, buf.data, u64(buf.len), 0)
		if n <= 0 {
			break
		}
		unsafe { acc.push_many(buf.data, n) }
	}
	return acc
}

// qf_served_within reports whether a new connection gets two qf_ok within
// `ms`. The servers below take one connection at a time
// (Limits.max_connections: 1) and close any other unanswered, so it turns
// true exactly when the worker has released the connection before it.
fn qf_served_within(mut h vtest.Harness, ms int) !bool {
	two := vtest.Script{
		rounds: [
			vtest.Round{
				send: qf_get_ok
			},
			vtest.Round{
				send: qf_get_ok
			},
		]
	}
	sw := time.new_stopwatch()
	for sw.elapsed().milliseconds() < ms {
		out := h.fire([two])!
		c := out.conns[0]
		if c.connect_err == '' && !c.unmet && c.frames.len == 2 {
			return true
		}
		time.sleep(10 * time.millisecond)
	}
	return false
}

// check_write_timeout_mid_region: a client asks for /whole, reads 256 KiB and
// stops reading. The send stops when the socket is full, and write_timeout_ms
// (300 ms) must then close the connection: that frees the server's only slot
// (max_connections: 1), which a second client gets within the bound. The
// stalled client then reads what was already on its way: less than the file.
fn check_write_timeout_mid_region(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(false, accepted)
		workers:         1
		limits:          server.Limits{
			max_connections:  1
			write_timeout_ms: 300
		}
	})!
	defer {
		h.stop()
	}
	fd := qf_dial_first(h.port(), qf_get_whole)!
	defer {
		transport.close_fd(fd)
	}
	if !qf_served_within(mut h, 15000)! {
		return error('${backend}: write_timeout_ms did not close a connection whose file stopped going out')
	}
	rest := qf_read_rest(fd)
	whole := qf_want(qf_get_whole).len
	if qf_read_first + rest.len >= whole {
		return error('${backend}: the stalled client still received the whole ${whole} bytes')
	}
	qf_handoffs(backend, accepted, 1)!
}

// check_client_leaves_mid_region: a client asks for /whole, reads 256 KiB and
// closes. No timeout is set: the worker must notice on its own, from the
// send that fails or the EOF it reads, and release the connection. That
// frees the server's only slot, which a second client gets within the bound.
// Three times, each on a server of its own: the second client keeps the slot
// it was given.
fn check_client_leaves_mid_region(backend server.IOBackend) ! {
	for round in 0 .. 3 {
		qf_leave_mid_region(backend, round)!
	}
}

fn qf_leave_mid_region(backend server.IOBackend, round int) ! {
	accepted := &core.Counter{}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(false, accepted)
		workers:         1
		limits:          server.Limits{
			max_connections: 1
		}
	})!
	defer {
		h.stop()
	}
	fd := qf_dial_first(h.port(), qf_get_whole)!
	transport.close_fd(fd)
	if !qf_served_within(mut h, 15000)! {
		return error('${backend}: a client that left mid-file kept its slot (round ${round})')
	}
	qf_handoffs(backend, accepted, 1)!
}

// check_region_past_end_of_file: GET /past promises 2000 bytes of a region
// the file has 1000 of (as when a file shrinks after its handler sized it).
// The response can no longer be completed, so the worker sends what there is
// and closes: kept open, the connection would give the next response as the
// rest of this body. The close frees the server's only slot.
fn check_region_past_end_of_file(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(false, accepted)
		workers:         1
		limits:          server.Limits{
			max_connections: 1
		}
	})!
	defer {
		h.stop()
	}
	fd := qf_dial(h.port())!
	defer {
		transport.close_fd(fd)
	}
	if C.vanilla_send(fd, qf_get_past.data, u64(qf_get_past.len), 0) != qf_get_past.len {
		return error('${backend}: could not send GET /past')
	}
	if !qf_served_within(mut h, 5000)! {
		return error('${backend}: a region past the end of its file did not end the connection')
	}
	qf_same('${backend}: a region past the end of its file', qf_read_rest(fd), qf_want(qf_get_past))!
	qf_handoffs(backend, accepted, 1)!
}

// check_unsendable_region_closes: GET /bad hands off a region of something
// sendfile(2) cannot read (the client socket). The error is not a full
// socket: waiting for room would never end. The worker closes, after the
// head it had already sent, and the close frees the server's only slot.
fn check_unsendable_region_closes(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(false, accepted)
		workers:         1
		limits:          server.Limits{
			max_connections: 1
		}
	})!
	defer {
		h.stop()
	}
	fd := qf_dial(h.port())!
	defer {
		transport.close_fd(fd)
	}
	if C.vanilla_send(fd, qf_get_bad.data, u64(qf_get_bad.len), 0) != qf_get_bad.len {
		return error('${backend}: could not send GET /bad')
	}
	if !qf_served_within(mut h, 5000)! {
		return error('${backend}: a region sendfile(2) refuses did not end the connection')
	}
	mut want := qf_head.clone()
	qf_wi(mut want, qf_tail_len)
	want << qf_keep
	qf_same('${backend}: a region sendfile(2) refuses', qf_read_rest(fd), want)!
	qf_handoffs(backend, accepted, 1)!
}

// check_read_timeout_behind_region: GET /low (the whole file) and the start
// of a request that never completes, from a client that reads 256 KiB and
// stops. The partial request's read deadline (300 ms) passes while the file
// is still going out. The worker closes the connection, and must not write
// its 408 first: it would land inside the body (on macOS /low leaves the
// send buffer the room for it). The slot is freed, and what the client then
// reads is a prefix of the response, with nothing after it.
fn check_read_timeout_behind_region(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(false, accepted)
		workers:         1
		limits:          server.Limits{
			max_connections: 1
			read_timeout_ms: 300
			idle_timeout_ms: -1
		}
	})!
	defer {
		h.stop()
	}
	mut req := qf_get_low.clone()
	req << qf_partial
	fd := qf_dial_first(h.port(), req)!
	defer {
		transport.close_fd(fd)
	}
	if !qf_served_within(mut h, 15000)! {
		return error('${backend}: read_timeout_ms did not close a connection with a partial request behind a file')
	}
	rest := qf_read_rest(fd)
	want := qf_want(qf_get_low)
	got := qf_read_first + rest.len
	if got >= want.len {
		return error('${backend}: the stalled client still received the whole ${want.len} bytes')
	}
	// The first qf_read_first bytes were read and dropped by qf_dial_first:
	// compare what followed them.
	tail_want := unsafe { (&want[qf_read_first]).vbytes(rest.len) }
	qf_same('${backend}: the bytes before the close', rest, tail_want)!
}

// --- kqueue (macOS) ----------------------------------------------------------

// qf_read_exact reads `n` bytes from a blocking fd, or what came before the
// server ended the connection.
fn qf_read_exact(fd int, n int) []u8 {
	mut acc := []u8{len: n}
	mut got := 0
	for got < n {
		r := C.vanilla_recv(fd, unsafe { &u8(acc.data) + got }, u64(n - got), 0)
		if r <= 0 {
			break
		}
		got += r
	}
	unsafe {
		acc.len = got
	}
	return acc
}

// check_held_continue_outlives_read_timeout: GET /whole and the head of a
// request that expects a 100 Continue, from a client that reads 256 KiB and
// then nothing for three read timeouts (300 ms each). The head comes in two
// writes, so its request has a read deadline by the time it is complete. The
// 100 waits for the file, and the request that waits for it has no read
// deadline meanwhile: its client cannot send the body before the 100.
// Reading again, the client gets the rest of the file, then the 100 and,
// once it has sent the body, the answer.
fn check_held_continue_outlives_read_timeout(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(false, accepted)
		workers:         1
		limits:          server.Limits{
			read_timeout_ms: 300
			idle_timeout_ms: -1
		}
	})!
	defer {
		h.stop()
	}
	cut := 20
	mut req := qf_get_whole.clone()
	unsafe { req.push_many(qf_post_head.data, cut) }
	fd := qf_dial_first(h.port(), req)!
	defer {
		transport.close_fd(fd)
	}
	if C.vanilla_send(fd, unsafe { &u8(qf_post_head.data) + cut }, u64(qf_post_head.len - cut),
		0) != qf_post_head.len - cut {
		return error('${backend}: could not send the rest of the POST head')
	}
	time.sleep(900 * time.millisecond)
	mut want := qf_want(qf_get_whole)
	want << qf_continue
	rest := qf_read_exact(fd, want.len - qf_read_first)
	if rest.len != want.len - qf_read_first {
		return error('${backend}: a 100 Continue held behind a file: the connection ended after ${qf_read_first + rest.len} of ${want.len} bytes')
	}
	// The first qf_read_first bytes were read and dropped by qf_dial_first.
	tail_want := unsafe { (&want[qf_read_first]).vbytes(rest.len) }
	qf_same('${backend}: the file, then the 100 Continue', rest, tail_want)!
	body := 'hello'
	if C.vanilla_send(fd, body.str, u64(body.len), 0) != body.len {
		return error('${backend}: could not send the body after the 100 Continue')
	}
	qf_same('${backend}: the answer after the 100 Continue', qf_read_exact(fd, qf_ok.len),
		qf_ok)!
	qf_handoffs(backend, accepted, 1)!
}

// check_requests_behind_a_held_file: GET /whole and GET /tail in one write,
// from a client that reads 256 KiB and then nothing for three read timeouts
// (300 ms each), and sends GET / meanwhile, in two writes, with GET /tail
// behind it. The file is past the pending cap, so the worker cannot copy it
// ahead of the second answer: the requests wait, with no read deadline, and
// what comes meanwhile is neither lost nor served early. Reading again, the
// client gets the four answers whole and in order. epoll and IOCP: over plaintext
// the kqueue worker copies the file into the write buffer, and its cap ends the
// connection (#410; TLS ones hold: check_past_cap_file in
// tests/tls_static_test.v).
fn check_requests_behind_a_held_file(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(false, accepted)
		workers:         1
		limits:          server.Limits{
			read_timeout_ms: 300
			idle_timeout_ms: -1
		}
	})!
	defer {
		h.stop()
	}
	mut req := qf_get_whole.clone()
	req << qf_get_tail
	fd := qf_dial_first(h.port(), req)!
	defer {
		transport.close_fd(fd)
	}
	mut later := qf_get_ok.clone()
	later << qf_get_tail
	time.sleep(100 * time.millisecond) // held by now
	assert C.vanilla_send(fd, later.data, u64(qf_partial.len), 0) == qf_partial.len
	time.sleep(900 * time.millisecond)
	assert C.vanilla_send(fd, unsafe { &u8(later.data) + qf_partial.len }, u64(later.len - qf_partial.len),
		0) == later.len - qf_partial.len
	time.sleep(50 * time.millisecond)
	mut want := qf_want(qf_get_whole)
	for r in [qf_get_tail, qf_get_ok, qf_get_tail] {
		want << qf_want(r)
	}
	rest := qf_read_exact(fd, want.len - qf_read_first)
	// The first qf_read_first bytes were read and dropped by qf_dial_first.
	tail_want := unsafe { (&want[qf_read_first]).vbytes(want.len - qf_read_first) }
	qf_same('${backend}: requests behind a held file', rest, tail_want)!
	qf_handoffs(backend, accepted, 3)!
}

// check_oversized_request_behind_region: GET /mid through a 4 KiB send
// buffer and, once its head has arrived, the start of a request that
// outgrows Limits.max_request_bytes without ever completing. The 413 that
// ends the connection follows the region's last byte: appended while the
// region is still pending, it would go out ahead of the file's bytes, inside
// that body.
fn check_oversized_request_behind_region(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	mut want := qf_want(qf_get_mid)
	want << response.status_413_response
	mut big := 'GET / HTTP/1.1\r\nX-Pad: '.bytes()
	big << []u8{len: 96 * 1024, init: `a`}
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(true, accepted)
		workers:         1
		limits:          server.Limits{
			max_request_bytes: 32 * 1024
		}
	}, [
		vtest.Script{
			rounds:   [
				vtest.Round{
					send:  qf_get_mid
					until: vtest.headers_seen
				},
				vtest.Round{
					send:  big
					until: qf_len_reached(want.len)
				},
			]
			then_eof: true
		},
	])!
	c := out.conns[0]
	if c.connect_err != '' {
		return error(c.connect_err)
	}
	qf_same('${backend}: a 413 behind a region mid-send', c.raw, want)!
	if !c.eof || c.reset {
		return error('${backend}: a 413 behind a region: eof=${c.eof} reset=${c.reset}, want an orderly close')
	}
	qf_handoffs(backend, accepted, 1)!
	assert out.active_after == 0
}

// check_oversized_request_with_its_region: GET /whole and all of a request that
// outgrows Limits.max_request_bytes, in one write. Nothing comes from the client
// after it, so the 413 that waits for the file follows it with no other event.
fn check_oversized_request_with_its_region(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	mut want := qf_want(qf_get_whole)
	want << response.status_413_response
	mut both := qf_get_whole.clone()
	both << 'GET / HTTP/1.1\r\nX-Pad: '.bytes()
	both << []u8{len: 40 * 1024, init: `a`}
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(true, accepted)
		workers:         1
		limits:          server.Limits{
			max_request_bytes: 32 * 1024
		}
	}, [
		vtest.Script{
			rounds:   [
				vtest.Round{
					send:  both
					until: qf_len_reached(want.len)
				},
			]
			then_eof: true
		},
	])!
	c := out.conns[0]
	if c.connect_err != '' {
		return error(c.connect_err)
	}
	qf_same('${backend}: a 413 with the region ahead of it', c.raw, want)!
	assert c.eof && !c.reset
	qf_handoffs(backend, accepted, 1)!
	assert out.active_after == 0
}

// check_region_that_fills_the_socket: a region that is exactly the room the
// socket has is out, and the connection is back at a request boundary with
// no write deadline. macOS's sendfile(2) sends every byte of such a region
// and still answers EAGAIN; taken for a full socket, that arms a write
// deadline for a response that is already out, and write_timeout_ms then
// closes an idle keep-alive connection. The room the first sendfile(2) of a
// connection meets is its send buffer (pinned by /x) less the response head
// when that is not acknowledged yet, so one connection per length around both
// asks for /x<length>, reads its answer whole, stays idle for five write
// timeouts (200 ms each) and must then get a second answer.
fn check_region_that_fills_the_socket(backend server.IOBackend) ! {
	accepted := &core.Counter{}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         qf_handler(false, accepted)
		workers:         1
		limits:          server.Limits{
			write_timeout_ms: 200
		}
	})!
	defer {
		h.stop()
	}
	first := qf_fill_sndbuf - qf_fill_span
	count := qf_fill_span + 8
	mut fds := []int{cap: count}
	defer {
		for fd in fds {
			transport.close_fd(fd)
		}
	}
	mut reqs := [][]u8{cap: count}
	for i in 0 .. count {
		req := 'GET /x${first + i} HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
		fd := qf_dial(h.port())!
		fds << fd
		reqs << req
		if C.vanilla_send(fd, req.data, u64(req.len), 0) != req.len {
			return error('${backend}: could not send GET /x${first + i}')
		}
	}
	for i, fd in fds {
		want := qf_want(reqs[i])
		qf_same('${backend}: /x${first + i}', qf_read_exact(fd, want.len), want)!
	}
	time.sleep(1000 * time.millisecond)
	mut closed := []int{}
	for i, fd in fds {
		C.vanilla_send(fd, qf_get_ok.data, u64(qf_get_ok.len), 0)
		if qf_read_exact(fd, qf_ok.len) != qf_ok {
			closed << first + i
		}
	}
	if closed.len > 0 {
		return error('${backend}: no second answer on the connections whose first region had ${closed} bytes: closed while idle, their response whole')
	}
	qf_handoffs(backend, accepted, count)!
}

fn qf_skip() bool {
	$if tinyc {
		eprintln('[test] core.queue_file is inert under tcc; skipping (run with -cc clang or -cc gcc)')
		return true
	}
	return false
}

fn test_kqueue_region_that_fills_the_socket() ! {
	$if macos {
		if qf_skip() {
			return
		}
		check_region_that_fills_the_socket(unsafe { server.IOBackend(0) })!
	}
}

fn test_epoll_region_that_fills_the_socket() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_region_that_fills_the_socket(.epoll)!
	}
}

fn test_kqueue_large_file_keeps_connection() ! {
	$if macos {
		if qf_skip() {
			return
		}
		check_large_file_keeps_connection(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_region_through_small_socket() ! {
	$if macos {
		if qf_skip() {
			return
		}
		check_region_through_small_socket(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_pipelined_behind_region() ! {
	$if macos {
		if qf_skip() {
			return
		}
		check_pipelined_behind_region(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_close_after_region() ! {
	$if macos {
		if qf_skip() {
			return
		}
		check_close_after_region(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_half_close_mid_region() ! {
	$if macos {
		if qf_skip() {
			return
		}
		check_half_close_mid_region(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_write_timeout_mid_region() ! {
	$if macos {
		if qf_skip() {
			return
		}
		check_write_timeout_mid_region(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_client_leaves_mid_region() ! {
	$if macos {
		if qf_skip() {
			return
		}
		check_client_leaves_mid_region(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_read_timeout_behind_region() ! {
	$if macos {
		if qf_skip() {
			return
		}
		check_read_timeout_behind_region(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_oversized_request_behind_region() ! {
	$if macos {
		if qf_skip() {
			return
		}
		check_oversized_request_behind_region(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_held_continue_outlives_read_timeout() ! {
	$if macos {
		if qf_skip() {
			return
		}
		check_held_continue_outlives_read_timeout(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_region_past_end_of_file() ! {
	$if macos {
		if qf_skip() {
			return
		}
		check_region_past_end_of_file(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_unsendable_region_closes() ! {
	$if macos {
		if qf_skip() {
			return
		}
		check_unsendable_region_closes(unsafe { server.IOBackend(0) })!
	}
}

// --- epoll (Linux) -----------------------------------------------------------

fn test_epoll_large_file_keeps_connection() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_large_file_keeps_connection(.epoll)!
	}
}

fn test_epoll_region_through_small_socket() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_region_through_small_socket(.epoll)!
	}
}

fn test_epoll_pipelined_behind_region() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_pipelined_behind_region(.epoll)!
	}
}

fn test_epoll_close_after_region() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_close_after_region(.epoll)!
	}
}

fn test_epoll_half_close_mid_region() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_half_close_mid_region(.epoll)!
	}
}

fn test_epoll_write_timeout_mid_region() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_write_timeout_mid_region(.epoll)!
	}
}

fn test_epoll_client_leaves_mid_region() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_client_leaves_mid_region(.epoll)!
	}
}

fn test_epoll_read_timeout_behind_region() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_read_timeout_behind_region(.epoll)!
	}
}

fn test_epoll_requests_behind_a_held_file() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_requests_behind_a_held_file(.epoll)!
	}
}

fn test_epoll_oversized_request_with_its_region() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_oversized_request_with_its_region(.epoll)!
	}
}

fn test_epoll_oversized_request_behind_region() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_oversized_request_behind_region(.epoll)!
	}
}

fn test_epoll_held_continue_outlives_read_timeout() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_held_continue_outlives_read_timeout(.epoll)!
	}
}

fn test_epoll_region_past_end_of_file() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_region_past_end_of_file(.epoll)!
	}
}

fn test_epoll_unsendable_region_closes() ! {
	$if linux {
		if qf_skip() {
			return
		}
		check_unsendable_region_closes(.epoll)!
	}
}

// --- iocp (Windows) ----------------------------------------------------------

fn test_iocp_region_that_fills_the_socket() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_region_that_fills_the_socket(.iocp)!
	}
}

fn test_iocp_large_file_keeps_connection() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_large_file_keeps_connection(.iocp)!
	}
}

fn test_iocp_region_through_small_socket() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_region_through_small_socket(.iocp)!
	}
}

fn test_iocp_pipelined_behind_region() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_pipelined_behind_region(.iocp)!
	}
}

fn test_iocp_close_after_region() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_close_after_region(.iocp)!
	}
}

fn test_iocp_half_close_mid_region() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_half_close_mid_region(.iocp)!
	}
}

fn test_iocp_write_timeout_mid_region() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_write_timeout_mid_region(.iocp)!
	}
}

fn test_iocp_client_leaves_mid_region() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_client_leaves_mid_region(.iocp)!
	}
}

fn test_iocp_read_timeout_behind_region() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_read_timeout_behind_region(.iocp)!
	}
}

fn test_iocp_oversized_request_behind_region() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_oversized_request_behind_region(.iocp)!
	}
}

fn test_iocp_requests_behind_a_held_file() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_requests_behind_a_held_file(.iocp)!
	}
}

fn test_iocp_held_continue_outlives_read_timeout() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_held_continue_outlives_read_timeout(.iocp)!
	}
}

fn test_iocp_region_past_end_of_file() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_region_past_end_of_file(.iocp)!
	}
}

fn test_iocp_unsendable_region_closes() ! {
	$if windows {
		if qf_skip() {
			return
		}
		check_unsendable_region_closes(.iocp)!
	}
}
