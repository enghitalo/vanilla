// vtest build: vanilla_tls?
// Connection reaping over HTTPS, on the three backends that serve TLS (epoll on
// Linux, kqueue on macOS, IOCP on Windows; every check is the same on all): a silent TCP connect,
// a stalled handshake, an idle keep-alive connection (after a synchronous
// send, and after a parked response drains), a partial request and a request
// trickled one byte at a time must all be closed by the server's own
// deadlines (Limits), silently — and a connection inside its idle window, or
// with idle reaping opted out, must keep working. These are the TLS twins of
// the check_* reaping scenarios in backend_behaviors_test.v.
//
// Only runs with `-d vanilla_tls` (Mbed TLS is opt-in). The build constraint
// on line 1 makes a default `v test tests/` skip the file, so it needs
// neither Mbed TLS nor the OpenSSL headers the client below links; the $if
// gates keep a direct build of it a no-op.
//
//   v -cc gcc -d vanilla_tls test tests/tls_timeouts_test.v
//
// Clients: vtest for the raw-TCP cases (no TLS bytes need to flow), and vlib
// net.openssl for a real TLS client. Not net.mbedtls: its bundled Mbed TLS
// objects clash with the system -lmbedtls the server links. The only clocks
// that decide an outcome are the server's; the openssl client's read timeout
// is a hang backstop (a regression fails the elapsed assert instead of
// blocking forever) or, in the trickle test, the attacker's pacing, and the
// stopwatches MEASURE server-clock events after they completed.
import os
import time
import sync.stdatomic
import net
import net.openssl
import server
import core
import tls
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int

// The most a TLS 1.3 alert takes as it travels: a 5-byte record header, the
// 2-byte alert and the inner content type, padded to 16 bytes (Mbed TLS pads
// a record's plaintext so; the kernel's kTLS does not), and a 16-byte AEAD
// tag. A close_notify is one of these; any HTTP answer is longer.
const tt_alert_record_len = 37

const tt_req = 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
// A request head that stops mid-header (never completes on its own) and the
// bytes that complete it.
const tt_partial_head = 'GET / HTTP/1.1\r\nHo'.bytes()
const tt_head_tail = 'st: x\r\n\r\n'.bytes()
const tt_ok_response = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok'.bytes()
// GET /big answers with a body the kernel cannot hold while the client is
// not reading: the handler pins the server socket's send buffer small
// (SO_SNDBUF, which also stops its autotuning) and the client pins its
// receive buffer. So the worker must park the response and drain it on
// EPOLLOUT. It stays well under the 8 MiB pending-write cap
// (core.max_pending_write_bytes), past which the next request would wait as well.
const tt_big_req = 'GET /big HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const tt_big_len = 2 * 1024 * 1024
const tt_big_head = 'HTTP/1.1 200 OK\r\nContent-Length: 2097152\r\nConnection: keep-alive\r\n\r\n'.bytes()
const tt_big_sndbuf = 32 * 1024
// A TLS handshake record header announcing a 200-byte ClientHello, followed by
// a single byte of it: the handshake can never progress.
const tt_truncated_client_hello = [u8(0x16), 0x03, 0x01, 0x00, 0xc8, 0x01]
// A complete request head, trickled one byte per tt_trickle_gap.
const tt_trickle_head = 'GET / HTTP/1.1\r\nHost: x\r\nUser-Agent: slow\r\n\r\n'.bytes()
const tt_trickle_gap = time.Duration(100 * time.millisecond)
// Hang backstop for the openssl client only (see the header).
const tt_backstop = time.Duration(5 * time.second)
// Every reap below is budgeted a few hundred ms (the trickle test 1000 ms);
// this bound leaves room for one sweep interval (at most 250 ms) plus
// scheduling, and stays far below the backstop.
const tt_reap_bound_ms = 1500

const tt_silent_script = vtest.Script{
	rounds:   [
		vtest.Round{
			send: []u8{}
			want: 0
		},
	]
	then_eof: true
}

fn tt_ok_handler(req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if req.len > 5 && req[5] == `b` { // GET /big
		sndbuf := tt_big_sndbuf
		C.setsockopt(client_fd, C.SOL_SOCKET, C.SO_SNDBUF, &sndbuf, 4)
		res << tt_big_head
		old := res.len
		unsafe {
			res.grow_len(tt_big_len)
			vmemset(&res[old], `x`, tt_big_len)
		}
		return .done
	}
	res << tt_ok_response
	return .done
}

// tt_start serves tt_ok_handler over HTTPS on one worker of `backend`.
fn tt_start(backend server.IOBackend, limits server.Limits) !&vtest.Harness {
	// The openssl client writes without MSG_NOSIGNAL: a close_notify (or a
	// request) written to a connection the server already reset must fail
	// that call, not kill the test binary with SIGPIPE.
	os.signal_ignore(.pipe)
	return vtest.start(server.ServerConfig{
		io_multiplexing: backend
		workers:         1
		tls_config:      tls.new_self_signed()!
		handler:         tt_ok_handler
		limits:          limits
	})
}

// --- openssl client helpers (return values; asserts stay in the scenario fn,
// docs/VTEST.md rule 1) -------------------------------------------------------

// tt_dial completes a TLS handshake with the server (self-signed: not
// validated). The backstop is set after dial: connect() resets the read
// timeout to the TCP default (30s), which is the handshake's own backstop.
fn tt_dial(port int) !&openssl.SSLConn {
	mut c := openssl.new_ssl_conn(validate: false)!
	c.dial('127.0.0.1', port)!
	c.set_read_timeout(tt_backstop)
	return c
}

// tt_write sends all of `bytes`.
fn tt_write(mut c openssl.SSLConn, bytes []u8) ! {
	c.write(bytes)!
}

// tt_read_response reads until one complete tt_ok_response arrived.
fn tt_read_response(mut c openssl.SSLConn) !string {
	mut acc := []u8{}
	mut buf := []u8{len: 4096}
	for acc.len < tt_ok_response.len {
		n := c.read(mut buf)!
		if n <= 0 {
			return error('closed after ${acc.len} bytes: ${acc.bytestr()}')
		}
		acc << buf[..n]
	}
	return acc.bytestr()
}

// tt_read_n reads exactly n bytes of plaintext (fewer only if the connection
// ends first) and returns how many arrived.
fn tt_read_n(mut c openssl.SSLConn, n int) int {
	mut got := 0
	mut buf := []u8{len: 64 * 1024}
	for got < n {
		k := c.read(mut buf) or { break }
		if k <= 0 {
			break
		}
		got += k
	}
	return got
}

// tt_get sends one request and returns its response.
fn tt_get(mut c openssl.SSLConn) !string {
	tt_write(mut c, tt_req)!
	return tt_read_response(mut c)
}

// tt_read_until_close reads until the server closes the connection (or the
// backstop fires — the caller's elapsed assert tells them apart) and returns
// whatever plaintext arrived first.
fn tt_read_until_close(mut c openssl.SSLConn) string {
	mut acc := []u8{}
	mut buf := []u8{len: 4096}
	for {
		n := c.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		acc << buf[..n]
	}
	return acc.bytestr()
}

// tt_raw_until_close reads the connection's socket itself, not through the
// TLS client, until the server closes it (or the backstop passes: the
// caller's elapsed assert tells them apart), and returns the bytes as they
// travelled. The TLS client must not be read from afterwards.
fn tt_raw_until_close(mut c openssl.SSLConn) []u8 {
	mut acc := []u8{}
	mut buf := []u8{len: 4096}
	for {
		c.wait_for_read(tt_backstop) or { break }
		k := C.vanilla_recv(c.handle, buf.data, u64(buf.len), 0) // the socket is non-blocking
		if k > 0 {
			acc << buf[..k]
		} else if k == 0 || C.errno != C.EAGAIN {
			break
		}
	}
	return acc
}

// tt_only_tls_records reports whether `raw` is a whole number of TLS 1.3
// records as a server sends them once the handshake is over (opaque type 23,
// legacy version 3.3). Plaintext written to the socket, such as an HTTP
// status line, is not.
fn tt_only_tls_records(raw []u8) bool {
	mut i := 0
	for i < raw.len {
		if i + 5 > raw.len || raw[i] != 23 || raw[i + 1] != 3 || raw[i + 2] != 3 {
			return false
		}
		i += 5 + (int(raw[i + 3]) << 8 | int(raw[i + 4]))
	}
	return i == raw.len
}

// tt_stays_open waits `d` for the server to close the connection and reports
// whether it stayed open (nothing arrived, the read timed out).
fn tt_stays_open(mut c openssl.SSLConn, d time.Duration) bool {
	c.set_read_timeout(d)
	defer {
		c.set_read_timeout(tt_backstop)
	}
	mut buf := []u8{len: 64}
	c.read(mut buf) or { return err.code() == net.err_timed_out_code }
	return false
}

// tt_trickle writes `bytes` one byte (one TLS record) per tt_trickle_gap — a
// slowloris. The gap is spent in a read, so a server close is seen as soon as
// it lands and is never followed by a second write. Returns how many bytes
// were written when the connection ended (bytes.len if it never did during
// the trickle) and any plaintext the server answered with.
fn tt_trickle(mut c openssl.SSLConn, bytes []u8) (int, string) {
	c.set_read_timeout(tt_trickle_gap)
	defer {
		c.set_read_timeout(tt_backstop)
	}
	mut buf := []u8{len: 4096}
	for i in 0 .. bytes.len {
		c.write(bytes[i..i + 1]) or { return i, '' }
		n := c.read(mut buf) or {
			if err.code() == net.err_timed_out_code {
				continue // still open: next byte
			}
			return i + 1, ''
		}
		return i + 1, buf[..n].bytestr()
	}
	return bytes.len, ''
}

fn tt_close(mut c openssl.SSLConn) {
	c.shutdown() or {}
}

// --- scenarios ---------------------------------------------------------------

// A TCP connection that never sends a byte (no ClientHello) is reaped by the
// accept-time deadline: read_timeout_ms, or the idle budget when only
// idle_timeout_ms is set.
fn check_tls_silent_connect(backend server.IOBackend, limits server.Limits) ! {
	mut h := tt_start(backend, limits)!
	defer {
		h.stop()
	}
	sw := time.new_stopwatch()
	out := h.fire([tt_silent_script])!
	elapsed := sw.elapsed().milliseconds()
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert c.eof, 'a silent TLS connection must be closed by the accept-time deadline'
	assert c.raw.len == 0, 'a peer that never spoke must be closed without a response, got ${c.raw.len} bytes'
	assert elapsed < tt_reap_bound_ms, 'silent connection should be reaped promptly, took ${elapsed}ms'
}

// A handshake that stalls (a ClientHello record that never completes) is
// bounded by the accept-time read deadline.
fn check_tls_stalled_handshake(backend server.IOBackend) ! {
	mut h := tt_start(backend, server.Limits{
		read_timeout_ms: 400
	})!
	defer {
		h.stop()
	}
	sw := time.new_stopwatch()
	out := h.fire([
		vtest.Script{
			rounds:   [
				vtest.Round{
					send: tt_truncated_client_hello
					want: 0
				},
			]
			then_eof: true
		},
	])!
	elapsed := sw.elapsed().milliseconds()
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert c.eof, 'a stalled TLS handshake must be closed by the accept-time deadline'
	// Silent: with no complete ClientHello there is no ServerHello to send,
	// and Mbed TLS sends no close_notify before the handshake is over.
	assert c.raw.len == 0, 'a stalled handshake must be closed without a reply, got ${c.raw.len} bytes'
	assert elapsed < tt_reap_bound_ms, 'stalled handshake should be reaped promptly, took ${elapsed}ms'
}

// After a served request, a keep-alive TLS connection whose peer goes quiet
// is closed silently once the idle deadline passes.
fn check_tls_idle_keepalive(backend server.IOBackend, limits server.Limits) ! {
	mut h := tt_start(backend, limits)!
	defer {
		h.stop()
	}
	mut c := tt_dial(h.port())!
	defer {
		tt_close(mut c)
	}
	resp := tt_get(mut c)!
	assert resp.starts_with('HTTP/1.1 200'), resp
	sw := time.new_stopwatch()
	after := tt_read_until_close(mut c)
	elapsed := sw.elapsed().milliseconds()
	assert after == '', 'an idle close must be silent, got: ${after}'
	assert elapsed < tt_reap_bound_ms, 'idle TLS connection should be reaped promptly, took ${elapsed}ms (${tt_backstop.milliseconds()}ms = not reaped)'
}

// The production lockout: silent connections fill max_connections; once
// their accept-time deadlines reap them, a TLS request must be SERVED, not
// refused at accept.
fn check_tls_reaped_slots_free_max_connections(backend server.IOBackend) ! {
	mut h := tt_start(backend, server.Limits{
		max_connections: 2
		read_timeout_ms: 300
	})!
	defer {
		h.stop()
	}
	silent := h.fire(vtest.repeat(2, tt_silent_script))!
	for i, s in silent.conns {
		assert s.connect_err == '', s.connect_err
		assert s.eof, 'silent conn ${i} must be reaped'
	}
	mut c := tt_dial(h.port())!
	defer {
		tt_close(mut c)
	}
	resp := tt_get(mut c)!
	assert resp.starts_with('HTTP/1.1 200'), 'reaped connections must free their max_connections slots, got: ${resp}'
}

// Keep-alive inside the idle window: the idle deadline armed after response 1
// is cleared by the first plaintext byte of request 2, which then runs on its
// own (longer) read deadline. The witness is the server's clock: connection
// B's idle reap (300ms after ITS response, which comes after A sent part of
// request 2) proves A outlived its own idle deadline — A must still be served.
fn check_tls_keepalive_within_idle(backend server.IOBackend) ! {
	mut h := tt_start(backend, server.Limits{
		read_timeout_ms: 3000
		idle_timeout_ms: 300
	})!
	defer {
		h.stop()
	}
	mut a := tt_dial(h.port())!
	defer {
		tt_close(mut a)
	}
	first := tt_get(mut a)!
	assert first.starts_with('HTTP/1.1 200'), first
	tt_write(mut a, tt_partial_head)!
	mut b := tt_dial(h.port())!
	defer {
		tt_close(mut b)
	}
	witness := tt_get(mut b)!
	assert witness.starts_with('HTTP/1.1 200'), witness
	sw := time.new_stopwatch()
	b_after := tt_read_until_close(mut b)
	b_elapsed := sw.elapsed().milliseconds()
	assert b_after == ''
	assert b_elapsed < tt_reap_bound_ms, 'the idle witness must be reaped, took ${b_elapsed}ms'
	tt_write(mut a, tt_head_tail)!
	second := tt_read_response(mut a) or {
		assert false, 'a request started inside the idle window must be served, the read ended with "${err}" (empty = EOF)'
		return
	}
	assert second.starts_with('HTTP/1.1 200'), second
	third := tt_get(mut a)!
	assert third.starts_with('HTTP/1.1 200'), 'keep-alive must keep serving, got: ${third}'
}

// A response too large for the socket buffers is parked and drained on
// EPOLLOUT; the idle deadline must be armed when that drain completes (not
// only on the synchronous send path), and never while the response is parked.
// The client does not read until a silent witness has been reaped by the
// server's accept-time deadline — by then the response has long been parked
// with nothing armed on it but write_timeout_ms (0 here). Then it reads the
// whole response and goes quiet: the idle deadline must reap it.
fn check_tls_idle_after_parked_drain(backend server.IOBackend) ! {
	mut h := tt_start(backend, server.Limits{
		read_timeout_ms: 300
	})!
	defer {
		h.stop()
	}
	mut c := tt_dial(h.port())!
	defer {
		tt_close(mut c)
	}
	// A small receive buffer, so the 2 MiB body cannot fit what the kernel
	// holds for a client that is not reading, whatever tcp_rmem's default.
	rcvbuf := 32 * 1024
	C.setsockopt(c.handle, C.SOL_SOCKET, C.SO_RCVBUF, &rcvbuf, 4)
	tt_write(mut c, tt_big_req)!
	witness := h.fire([tt_silent_script])!
	assert witness.conns[0].eof, 'the silent witness must be reaped by read_timeout_ms'
	want := tt_big_head.len + tt_big_len
	got := tt_read_n(mut c, want)
	assert got == want, 'a parked response must not be reaped before it drains: got ${got} of ${want} bytes'
	sw := time.new_stopwatch()
	after := tt_read_until_close(mut c)
	elapsed := sw.elapsed().milliseconds()
	assert after == '', 'an idle close must be silent, got ${after.len} bytes'
	assert elapsed < tt_reap_bound_ms, 'idle must be armed once a parked response drains, took ${elapsed}ms (${tt_backstop.milliseconds()}ms = not reaped)'
}

// idle_timeout_ms: -1 opts out of idle reaping even with a read timeout set.
// The witness is a silent connection fired after A went idle: its accept-time
// read deadline fires at least read_timeout_ms later, and A must still serve
// its next request.
fn check_tls_idle_opt_out(backend server.IOBackend) ! {
	mut h := tt_start(backend, server.Limits{
		read_timeout_ms: 400
		idle_timeout_ms: -1
	})!
	defer {
		h.stop()
	}
	mut a := tt_dial(h.port())!
	defer {
		tt_close(mut a)
	}
	first := tt_get(mut a)!
	assert first.starts_with('HTTP/1.1 200'), first
	witness := h.fire([tt_silent_script])!
	assert witness.conns[0].eof, 'the silent witness must still be reaped by read_timeout_ms'
	second := tt_get(mut a) or {
		assert false, 'idle_timeout_ms: -1 must keep an idle TLS connection open, the read ended with "${err}" (empty = EOF)'
		return
	}
	assert second.starts_with('HTTP/1.1 200'), second
}

// A partial HTTP head over an established TLS connection is still reaped by
// read_timeout_ms, silently — for the first request (the deadline armed at
// accept) and for a later one (armed at its first byte; idle is opted out so
// only the read deadline can fire). Silently is checked on the socket itself:
// at most a close_notify travels before the close. The plain path answers 408
// here, and a 408 written to a TLS connection's socket is plaintext in the
// middle of the record stream, which a TLS client only reports as a failed
// read: read through the client, it would pass for a silent close.
fn check_tls_partial_request(backend server.IOBackend, limits server.Limits, served_first bool) ! {
	mut h := tt_start(backend, limits)!
	defer {
		h.stop()
	}
	mut c := tt_dial(h.port())!
	defer {
		tt_close(mut c)
	}
	if served_first {
		resp := tt_get(mut c)!
		assert resp.starts_with('HTTP/1.1 200'), resp
	}
	sw := time.new_stopwatch()
	tt_write(mut c, tt_partial_head)!
	raw := tt_raw_until_close(mut c)
	elapsed := sw.elapsed().milliseconds()
	assert tt_only_tls_records(raw), 'a partial request over TLS must be closed silently, but ${raw.len} bytes that are not TLS records reached the socket: ${raw.bytestr()}'
	assert raw.len <= tt_alert_record_len, 'a partial request over TLS must be closed silently, but ${raw.len} bytes of records came before the close (a close_notify is at most ${tt_alert_record_len})'
	assert elapsed < tt_reap_bound_ms, 'partial TLS request should be reaped promptly, took ${elapsed}ms (${tt_backstop.milliseconds()}ms = not reaped)'
}

// A request trickled one byte at a time is still cut at read_timeout_ms: the
// read deadline is never refreshed by progress. For the first request
// (served_first false) it is the deadline armed at accept, which the
// handshake does not clear — the client waits most of the budget before its
// first byte, so a clock that only started at that byte would run past the
// bound. For a later request it starts at the first byte (idle is opted out,
// so only the read deadline can fire).
fn check_tls_trickled_request(backend server.IOBackend, served_first bool) ! {
	mut h := tt_start(backend, server.Limits{
		read_timeout_ms: 1000
		idle_timeout_ms: -1
	})!
	defer {
		h.stop()
	}
	mut c := tt_dial(h.port())!
	defer {
		tt_close(mut c)
	}
	if served_first {
		resp := tt_get(mut c)!
		assert resp.starts_with('HTTP/1.1 200'), resp
	}
	sw := time.new_stopwatch()
	if !served_first {
		assert tt_stays_open(mut c, 800 * time.millisecond), 'the accept-time deadline must not fire before read_timeout_ms'
	}
	sent, reply := tt_trickle(mut c, tt_trickle_head)
	elapsed := sw.elapsed().milliseconds()
	assert sent < tt_trickle_head.len, 'progress must not refresh the read deadline: the whole ${sent}-byte head was trickled in, reply: ${reply}'
	assert reply == '', 'a trickled request must be closed silently, got: ${reply}'
	assert elapsed < tt_reap_bound_ms, 'a trickled TLS request should be reaped at read_timeout_ms, took ${elapsed}ms'
}

// --- tests -------------------------------------------------------------------
// On macOS `IOBackend` has the single member `kqueue` (= 0), so the casts keep
// this file compiling on every OS (tests/backend_behaviors_test.v does the
// same).

// GcStorm forces a garbage collection every 20 ms until stopped. Each Boehm
// collection stops every thread with a signal, so each worker's blocking wait
// returns EINTR far more often than its sweep interval — the condition that
// once kept a quiet worker from ever sweeping (it retried a wait computed
// from a stale clock), so its silent connections were never reaped. (A no-op
// under -gc none.)
struct GcStorm {
mut:
	stop i64
}

fn gc_storm(mut s GcStorm) {
	for stdatomic.load_i64(&s.stop) == 0 {
		gc_collect()
		time.sleep(20 * time.millisecond)
	}
}

fn test_kqueue_tls_silent_connect_reaped() ! {
	$if macos {
		$if vanilla_tls ? {
			check_tls_silent_connect(unsafe { server.IOBackend(0) }, server.Limits{
				read_timeout_ms: 400
			})!
			check_tls_silent_connect(unsafe { server.IOBackend(0) }, server.Limits{
				idle_timeout_ms: 400
			})!
		}
	}
}

fn test_epoll_tls_silent_connect_reaped() ! {
	$if linux {
		$if vanilla_tls ? {
			check_tls_silent_connect(.epoll, server.Limits{
				read_timeout_ms: 400
			})!
			check_tls_silent_connect(.epoll, server.Limits{
				idle_timeout_ms: 400
			})!
		}
	}
}

// The worker's sweep must survive a stream of EINTRs (GC stop-the-world
// signals every 20 ms, against a 100 ms sweep interval): a silent connection
// is still reaped.
fn test_kqueue_tls_silent_connect_reaped_under_gc_signals() ! {
	$if macos {
		$if vanilla_tls ? {
			mut storm := &GcStorm{}
			t := spawn gc_storm(mut storm)
			defer {
				stdatomic.store_i64(&storm.stop, 1)
				t.wait()
			}
			check_tls_silent_connect(unsafe { server.IOBackend(0) }, server.Limits{
				read_timeout_ms: 400
			})!
		}
	}
}

fn test_epoll_tls_silent_connect_reaped_under_gc_signals() ! {
	$if linux {
		$if vanilla_tls ? {
			mut storm := &GcStorm{}
			t := spawn gc_storm(mut storm)
			defer {
				stdatomic.store_i64(&storm.stop, 1)
				t.wait()
			}
			check_tls_silent_connect(.epoll, server.Limits{
				read_timeout_ms: 400
			})!
		}
	}
}

fn test_kqueue_tls_stalled_handshake_reaped() ! {
	$if macos {
		$if vanilla_tls ? {
			check_tls_stalled_handshake(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_epoll_tls_stalled_handshake_reaped() ! {
	$if linux {
		$if vanilla_tls ? {
			check_tls_stalled_handshake(.epoll)!
		}
	}
}

fn test_kqueue_tls_idle_keepalive_reaped() ! {
	$if macos {
		$if vanilla_tls ? {
			check_tls_idle_keepalive(unsafe { server.IOBackend(0) }, server.Limits{
				read_timeout_ms: 400
			})!
			check_tls_idle_keepalive(unsafe { server.IOBackend(0) }, server.Limits{
				idle_timeout_ms: 400
			})!
		}
	}
}

fn test_epoll_tls_idle_keepalive_reaped() ! {
	$if linux {
		$if vanilla_tls ? {
			check_tls_idle_keepalive(.epoll, server.Limits{
				read_timeout_ms: 400
			})!
			check_tls_idle_keepalive(.epoll, server.Limits{
				idle_timeout_ms: 400
			})!
		}
	}
}

fn test_kqueue_tls_reaped_slots_free_max_connections() ! {
	$if macos {
		$if vanilla_tls ? {
			check_tls_reaped_slots_free_max_connections(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_epoll_tls_reaped_slots_free_max_connections() ! {
	$if linux {
		$if vanilla_tls ? {
			check_tls_reaped_slots_free_max_connections(.epoll)!
		}
	}
}

fn test_kqueue_tls_keepalive_within_idle_window() ! {
	$if macos {
		$if vanilla_tls ? {
			check_tls_keepalive_within_idle(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_epoll_tls_keepalive_within_idle_window() ! {
	$if linux {
		$if vanilla_tls ? {
			check_tls_keepalive_within_idle(.epoll)!
		}
	}
}

fn test_kqueue_tls_idle_after_parked_drain() ! {
	$if macos {
		$if vanilla_tls ? {
			check_tls_idle_after_parked_drain(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_epoll_tls_idle_after_parked_drain() ! {
	$if linux {
		$if vanilla_tls ? {
			check_tls_idle_after_parked_drain(.epoll)!
		}
	}
}

fn test_kqueue_tls_idle_opt_out() ! {
	$if macos {
		$if vanilla_tls ? {
			check_tls_idle_opt_out(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_epoll_tls_idle_opt_out() ! {
	$if linux {
		$if vanilla_tls ? {
			check_tls_idle_opt_out(.epoll)!
		}
	}
}

fn test_kqueue_tls_partial_request_reaped() ! {
	$if macos {
		$if vanilla_tls ? {
			check_tls_partial_request(unsafe { server.IOBackend(0) }, server.Limits{
				read_timeout_ms: 400
			}, false)!
			check_tls_partial_request(unsafe { server.IOBackend(0) }, server.Limits{
				read_timeout_ms: 400
				idle_timeout_ms: -1
			}, true)!
		}
	}
}

fn test_epoll_tls_partial_request_reaped() ! {
	$if linux {
		$if vanilla_tls ? {
			check_tls_partial_request(.epoll, server.Limits{
				read_timeout_ms: 400
			}, false)!
			check_tls_partial_request(.epoll, server.Limits{
				read_timeout_ms: 400
				idle_timeout_ms: -1
			}, true)!
		}
	}
}

fn test_kqueue_tls_trickled_request_reaped() ! {
	$if macos {
		$if vanilla_tls ? {
			check_tls_trickled_request(unsafe { server.IOBackend(0) }, false)!
			check_tls_trickled_request(unsafe { server.IOBackend(0) }, true)!
		}
	}
}

fn test_epoll_tls_trickled_request_reaped() ! {
	$if linux {
		$if vanilla_tls ? {
			check_tls_trickled_request(.epoll, false)!
			check_tls_trickled_request(.epoll, true)!
		}
	}
}

// --- iocp (Windows) ----------------------------------------------------------

fn test_iocp_tls_silent_connect_reaped() ! {
	$if windows {
		$if vanilla_tls ? {
			check_tls_silent_connect(.iocp, server.Limits{
				read_timeout_ms: 400
			})!
			check_tls_silent_connect(.iocp, server.Limits{
				idle_timeout_ms: 400
			})!
		}
	}
}

fn test_iocp_tls_silent_connect_reaped_under_gc_signals() ! {
	$if windows {
		$if vanilla_tls ? {
			mut storm := &GcStorm{}
			t := spawn gc_storm(mut storm)
			defer {
				stdatomic.store_i64(&storm.stop, 1)
				t.wait()
			}
			check_tls_silent_connect(.iocp, server.Limits{
				read_timeout_ms: 400
			})!
		}
	}
}

fn test_iocp_tls_stalled_handshake_reaped() ! {
	$if windows {
		$if vanilla_tls ? {
			check_tls_stalled_handshake(.iocp)!
		}
	}
}

fn test_iocp_tls_idle_keepalive_reaped() ! {
	$if windows {
		$if vanilla_tls ? {
			check_tls_idle_keepalive(.iocp, server.Limits{
				read_timeout_ms: 400
			})!
			check_tls_idle_keepalive(.iocp, server.Limits{
				idle_timeout_ms: 400
			})!
		}
	}
}

fn test_iocp_tls_reaped_slots_free_max_connections() ! {
	$if windows {
		$if vanilla_tls ? {
			check_tls_reaped_slots_free_max_connections(.iocp)!
		}
	}
}

fn test_iocp_tls_keepalive_within_idle_window() ! {
	$if windows {
		$if vanilla_tls ? {
			check_tls_keepalive_within_idle(.iocp)!
		}
	}
}

fn test_iocp_tls_idle_after_parked_drain() ! {
	$if windows {
		$if vanilla_tls ? {
			check_tls_idle_after_parked_drain(.iocp)!
		}
	}
}

fn test_iocp_tls_idle_opt_out() ! {
	$if windows {
		$if vanilla_tls ? {
			check_tls_idle_opt_out(.iocp)!
		}
	}
}

fn test_iocp_tls_partial_request_reaped() ! {
	$if windows {
		$if vanilla_tls ? {
			check_tls_partial_request(.iocp, server.Limits{
				read_timeout_ms: 400
			}, false)!
			check_tls_partial_request(.iocp, server.Limits{
				read_timeout_ms: 400
				idle_timeout_ms: -1
			}, true)!
		}
	}
}

fn test_iocp_tls_trickled_request_reaped() ! {
	$if windows {
		$if vanilla_tls ? {
			check_tls_trickled_request(.iocp, false)!
			check_tls_trickled_request(.iocp, true)!
		}
	}
}
