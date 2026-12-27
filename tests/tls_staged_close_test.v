// vtest build: vanilla_tls?
// The staged close (core.staged_close_ms, vanilla#272) over HTTPS, as the
// check_staged_close_* scenarios in close_flush_test.v have it over plain HTTP. The
// server's close_notify goes out before it ends its side, so the client reads the
// whole response and a clean end of the TLS session, whatever it sends meanwhile.
//
// Every check takes the backend; kqueue, IOCP and epoll have it. On Linux they run
// over userspace Mbed TLS and, when the kernel has kTLS, over that as well.
//
// Only runs with `-d vanilla_tls` (see tls_timeouts_test.v, also for why the
// client is net.openssl and not net.mbedtls):
//
//   v -cc clang -d vanilla_tls test tests/tls_staged_close_test.v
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
fn C.SSL_get_shutdown(ssl &C.SSL) int

// SSL_get_shutdown's bit for a close_notify that came: without one, the end of the
// stream can be a truncation (RFC 9112 section 9.8).
const ts_received_close_notify = 2

// More than a client's socket holds. The server's takes the rest at once
// (ts_big_sndbuf, as far as the system allows), so the close comes with nothing read.
const ts_big_len = 1024 * 1024
const ts_big_head = 'HTTP/1.1 200 OK\r\nContent-Length: 1048576\r\nConnection: close\r\n\r\n'
const ts_big_sndbuf = 2 * 1024 * 1024
const ts_ok_close = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok'
const ts_until_close_head = 'HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n' // no length: the end is the close
const ts_second = 'HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecond'
const ts_req = 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ts_big_req = 'GET /big HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ts_second_req = 'GET /second HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
// Hang backstop for the openssl client only.
const ts_backstop = time.Duration(10 * time.second)

fn ts_handler(req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if req.len > 6 && req[5] == `n` { // GET /n<length>
		mut n := 0
		for i := 6; req[i] != ` `; i++ {
			n = n * 10 + int(req[i] - `0`)
		}
		sndbuf := 64 * 1024
		C.setsockopt(client_fd, C.SOL_SOCKET, C.SO_SNDBUF, &sndbuf, 4)
		core.append_str(mut res, ts_until_close_head)
		at := res.len
		unsafe {
			res.grow_len(n)
			vmemset(&res[at], `x`, n)
		}
		return .close
	}
	if req.len > 6 && req[5] == `s` { // GET /second
		core.append_str(mut res, ts_second)
		return .done
	}
	if req.len > 6 && req[5] == `b` { // GET /big
		sndbuf := ts_big_sndbuf
		C.setsockopt(client_fd, C.SOL_SOCKET, C.SO_SNDBUF, &sndbuf, 4)
		core.append_str(mut res, ts_big_head)
		at := res.len
		unsafe {
			res.grow_len(ts_big_len)
			vmemset(&res[at], `x`, ts_big_len)
		}
		return .close
	}
	core.append_str(mut res, ts_ok_close)
	return .close
}

fn ts_start(backend server.IOBackend, ktls bool) !&vtest.Harness {
	os.signal_ignore(.pipe) // see tt_start in tls_timeouts_test.v
	mut cfg := tls.new_self_signed()!
	cfg.set_ktls(ktls)
	return vtest.start(server.ServerConfig{
		io_multiplexing: backend
		workers:         1
		tls_config:      cfg
		handler:         ts_handler
	})
}

// TsClient is a TLS client on a socket of its own.
struct TsClient {
mut:
	tcp &net.TcpConn
	ssl &openssl.SSLConn
}

// ts_dial completes a handshake, with a small receive buffer, set before it, so that
// a large response waits in the server's socket too. A reset costs the client that
// part; on macOS it can still read what its own socket holds, which is up to about
// half a megabyte whatever the size set here.
fn ts_dial(port int) !TsClient {
	mut tcp := net.dial_tcp('127.0.0.1:${port}')!
	size := 64 * 1024
	C.setsockopt(tcp.sock.handle, C.SOL_SOCKET, C.SO_RCVBUF, &size, 4)
	mut ssl := openssl.new_ssl_conn(validate: false)!
	ssl.connect(mut tcp, 'localhost')!
	ssl.set_read_timeout(ts_backstop)
	return TsClient{
		tcp: tcp
		ssl: ssl
	}
}

fn (mut c TsClient) write(bytes []u8) ! {
	c.ssl.write(bytes)!
}

// fin_came reports whether the server's side of the connection ends too, behind the
// session, within a second: the socket itself is read (it does not block).
fn (c &TsClient) fin_came() bool {
	mut b := u8(0)
	for _ in 0 .. 1000 {
		n := C.vanilla_recv(c.ssl.handle, &b, 1, 0)
		if n >= 0 {
			return n == 0
		}
		if C.errno != C.EAGAIN && C.errno != C.EWOULDBLOCK {
			return false
		}
		time.sleep(time.millisecond)
	}
	return false
}

// close ends the session, then the connection.
fn (mut c TsClient) close() {
	c.ssl.shutdown() or {}
	c.tcp.close() or {}
}

// read reads until it has `want` bytes, or to the end, and returns how many came.
fn (mut c TsClient) read(want int) int {
	mut buf := []u8{len: 16 * 1024}
	mut got := 0
	for got < want {
		n := c.ssl.socket_read_into_ptr(buf.data, int_min(want - got, buf.len)) or { break }
		if n <= 0 {
			break
		}
		got += n
	}
	return got
}

// ended_cleanly reports whether the server's close_notify came.
fn (c &TsClient) ended_cleanly() bool {
	return C.SSL_get_shutdown(c.ssl.ssl) & ts_received_close_notify != 0
}

fn ts_conns(mut h vtest.Harness) i64 {
	return stdatomic.load_i64(&h.server_ref().active_conns.n)
}

fn ts_conns_until(mut h vtest.Harness, n i64, ms int) bool {
	sw := time.new_stopwatch()
	for ts_conns(mut h) != n {
		if sw.elapsed().milliseconds() > ms {
			return false
		}
		time.sleep(time.millisecond)
	}
	return true
}

// What the client sends after the server's last byte costs it neither the part of
// the response it has not read nor the end of the session. The answers to another
// connection of the one worker show that the close ran before that.
fn check_tls_staged_close_late_bytes(backend server.IOBackend, ktls bool) ! {
	mut h := ts_start(backend, ktls)!
	defer {
		h.stop()
	}
	mut other := ts_dial(h.port())!
	defer {
		other.close()
	}
	want := ts_big_head.len + ts_big_len
	for left in [want, 300_000, 40_000, 1] {
		mut c := ts_dial(h.port())!
		c.write(ts_big_req)!
		assert c.read(want - left) == want - left
		for _ in 0 .. 2 {
			other.write(ts_second_req)!
			assert other.read(ts_second.len) == ts_second.len
		}
		c.write(ts_second_req) or {}
		time.sleep(20 * time.millisecond)
		rest := c.read(max_int)
		assert rest == left, '${backend}: ${rest} of the last ${left} bytes'
		assert c.ended_cleanly(), '${backend}: no close_notify after the last ${left} bytes'
		assert c.fin_came(), '${backend}: no FIN after the last ${left} bytes'
		c.close()
	}
}

// The response ends where the sockets are full, or nearly, for some of these lengths,
// and the client reads only once the worker has done what it could. There may be no
// room for the close_notify then (vanilla#548), and on kTLS not even for the last
// record, which send(2) reported as taken (vanilla#556). Both arrive all the same.
fn check_tls_staged_close_sends_the_end(backend server.IOBackend, ktls bool) ! {
	mut h := ts_start(backend, ktls)!
	defer {
		h.stop()
	}
	mut other := ts_dial(h.port())!
	defer {
		other.close()
	}
	for n := 100_000; n < 600_000; n += 4099 {
		mut c := ts_dial(h.port())!
		c.write('GET /n${n} HTTP/1.1\r\nHost: x\r\n\r\n'.bytes())!
		for _ in 0 .. 2 {
			other.write(ts_second_req)!
			assert other.read(ts_second.len) == ts_second.len
		}
		got := c.read(max_int)
		assert got == ts_until_close_head.len + n, '${backend}, ktls ${ktls}: ${got} bytes of a response of ${n}'
		assert c.ended_cleanly(), '${backend}, ktls ${ktls}: no close_notify after ${n} bytes'
		assert c.fin_came(), '${backend}, ktls ${ktls}: no FIN after ${n} bytes'
		c.close()
	}
}

// A client that sees the end and keeps its socket open is cut at the limit.
fn check_tls_staged_close_ends_at_the_limit(backend server.IOBackend, ktls bool) ! {
	mut h := ts_start(backend, ktls)!
	defer {
		h.stop()
	}
	mut c := ts_dial(h.port())!
	defer {
		c.close()
	}
	c.write(ts_req)!
	assert c.read(max_int) == ts_ok_close.len
	assert c.ended_cleanly(), '${backend}: no close_notify'
	assert c.fin_came(), '${backend}: no FIN'
	sw := time.new_stopwatch()
	assert ts_conns(mut h) == 1, '${backend}: closed before its client was'
	assert ts_conns_until(mut h, 0, core.staged_close_ms + 2000), '${backend}: still open after the limit'
	ms := sw.elapsed().milliseconds()
	assert ms > core.staged_close_ms - 500, '${backend}: cut after ${ms} ms'
}

// A client that closes is gone at once. Neither drain() nor shutdown() waits for one
// that does not.
fn check_tls_staged_close_is_no_work_in_progress(backend server.IOBackend, ktls bool) ! {
	mut h := ts_start(backend, ktls)!
	defer {
		h.stop()
	}
	mut leaves := ts_dial(h.port())!
	leaves.write(ts_req)!
	assert leaves.read(max_int) == ts_ok_close.len
	assert ts_conns(mut h) == 1
	leaves.close()
	assert ts_conns_until(mut h, 0, 1000), '${backend}: open after its client closed'
	mut c := ts_dial(h.port())!
	defer {
		c.close()
	}
	c.write(ts_req)!
	assert c.read(max_int) == ts_ok_close.len
	srv := h.server_ref()
	sw := time.new_stopwatch()
	srv.drain(4000)
	assert sw.elapsed().milliseconds() < 1500, '${backend}: drain() waited'
	assert ts_conns(mut h) == 1
	assert srv.shutdown(4000)
	assert sw.elapsed().milliseconds() < 3000, '${backend}: shutdown() waited'
	assert ts_conns(mut h) == 0
}

// --- kqueue (macOS) ----------------------------------------------------------
// On macOS `IOBackend` has the single member `kqueue` (= 0), so the casts keep
// this file compiling on every OS.

fn test_kqueue_tls_staged_close_late_bytes() ! {
	$if macos {
		$if vanilla_tls ? {
			check_tls_staged_close_late_bytes(unsafe { server.IOBackend(0) }, false)!
		}
	}
}

fn test_kqueue_tls_staged_close_ends_at_the_limit() ! {
	$if macos {
		$if vanilla_tls ? {
			check_tls_staged_close_ends_at_the_limit(unsafe { server.IOBackend(0) }, false)!
		}
	}
}

fn test_kqueue_tls_staged_close_is_no_work_in_progress() ! {
	$if macos {
		$if vanilla_tls ? {
			check_tls_staged_close_is_no_work_in_progress(unsafe { server.IOBackend(0) }, false)!
		}
	}
}

// --- iocp (Windows) ----------------------------------------------------------

fn test_iocp_tls_staged_close_late_bytes() ! {
	$if windows {
		$if vanilla_tls ? {
			check_tls_staged_close_late_bytes(.iocp, false)!
		}
	}
}

fn test_iocp_tls_staged_close_ends_at_the_limit() ! {
	$if windows {
		$if vanilla_tls ? {
			check_tls_staged_close_ends_at_the_limit(.iocp, false)!
		}
	}
}

fn test_iocp_tls_staged_close_is_no_work_in_progress() ! {
	$if windows {
		$if vanilla_tls ? {
			check_tls_staged_close_is_no_work_in_progress(.iocp, false)!
		}
	}
}

// --- epoll (Linux) -----------------------------------------------------------

fn test_epoll_tls_staged_close_late_bytes() ! {
	$if linux {
		$if vanilla_tls ? {
			check_tls_staged_close_late_bytes(.epoll, false)!
		}
	}
}

fn test_epoll_ktls_staged_close_late_bytes() ! {
	$if linux {
		$if vanilla_tls ? {
			if !os.exists('/proc/net/tls_stat') {
				eprintln('skipped: no kTLS in this kernel (modprobe tls)')
				return
			}
			check_tls_staged_close_late_bytes(.epoll, true)!
		}
	}
}

fn test_epoll_tls_staged_close_sends_the_end() ! {
	$if linux {
		$if vanilla_tls ? {
			check_tls_staged_close_sends_the_end(.epoll, false)!
		}
	}
}

fn test_epoll_ktls_staged_close_sends_the_end() ! {
	$if linux {
		$if vanilla_tls ? {
			if !os.exists('/proc/net/tls_stat') {
				eprintln('skipped: no kTLS in this kernel (modprobe tls)')
				return
			}
			check_tls_staged_close_sends_the_end(.epoll, true)!
		}
	}
}

fn test_epoll_tls_staged_close_ends_at_the_limit() ! {
	$if linux {
		$if vanilla_tls ? {
			check_tls_staged_close_ends_at_the_limit(.epoll, false)!
		}
	}
}

fn test_epoll_ktls_staged_close_ends_at_the_limit() ! {
	$if linux {
		$if vanilla_tls ? {
			if !os.exists('/proc/net/tls_stat') {
				eprintln('skipped: no kTLS in this kernel (modprobe tls)')
				return
			}
			check_tls_staged_close_ends_at_the_limit(.epoll, true)!
		}
	}
}

fn test_epoll_tls_staged_close_is_no_work_in_progress() ! {
	$if linux {
		$if vanilla_tls ? {
			check_tls_staged_close_is_no_work_in_progress(.epoll, false)!
		}
	}
}

fn test_epoll_ktls_staged_close_is_no_work_in_progress() ! {
	$if linux {
		$if vanilla_tls ? {
			if !os.exists('/proc/net/tls_stat') {
				eprintln('skipped: no kTLS in this kernel (modprobe tls)')
				return
			}
			check_tls_staged_close_is_no_work_in_progress(.epoll, true)!
		}
	}
}
