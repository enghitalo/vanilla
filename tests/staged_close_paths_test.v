// The staged close (core.staged_close_ms, vanilla#272) on epoll and kqueue, beside the
// common checks in close_flush_test.v: every way a connection comes to its close there,
// and a wake fn that has the drain wait for it.
import core
import server
import socket
import sync.stdatomic
import time
import transport
import vtest

#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.vanilla_send(fd int, buf voidptr, len u64, flags int) int
fn C.vanilla_recv(fd int, buf voidptr, len u64, flags int) int
fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int
fn C.shutdown(sockfd int, how int) int
fn C.pipe(fds &i32) int
fn C.close(fd int) int

// The server's socket takes all of it (sc_big), and most of it waits there for the
// client. Linux allows a program no more than net.core.wmem_max for that, and a
// client with macOS's window would take seconds to read it.
const sc_body_len = $if linux { 128 * 1024 } $else { 512 * 1024 }
const sc_window = $if linux { 16 * 1024 } $else { 4096 }
const sc_big_head = 'HTTP/1.1 200 OK\r\nContent-Length: ${sc_body_len}\r\nConnection: close\r\n\r\n'
const sc_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'
const sc_101 = 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: x\r\nConnection: Upgrade\r\n\r\n'
const sc_get = 'GET /s HTTP/1.1\r\nHost: x\r\n\r\n'

struct Sc {
mut:
	park_w i64 // the write end of the pipe that /park waits on
	closed i64 // .closed deliveries
}

const sc = &Sc{}

fn sc_has(req []u8, p string) bool {
	return req.len >= p.len && unsafe { vmemcmp(req.data, p.str, p.len) } == 0
}

fn sc_big(mut out []u8, client_fd int) {
	sz := i32(1024 * 1024) // it takes all of it: the close comes at once
	C.setsockopt(client_fd, C.SOL_SOCKET, C.SO_SNDBUF, &sz, u32(sizeof(i32)))
	core.append_str(mut out, sc_big_head)
	at := out.len
	unsafe {
		out.grow_len(sc_body_len)
		vmemset(&u8(out.data) + at, `a`, sc_body_len)
	}
}

fn sc_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if sc_has(req, 'GET /big ') {
		sc_big(mut out, client_fd)
		return .close
	}
	if sc_has(req, 'GET /none ') {
		return .close
	}
	if sc_has(req, 'GET /park ') {
		mut fds := [2]i32{}
		C.pipe(&fds[0])
		stdatomic.store_i64(&unsafe { sc }.park_w, i64(fds[1]))
		event_loop.watch_fd(int(fds[0]), .readable, sc_parked, voidptr(i64(client_fd)))
		return .suspend
	}
	if sc_has(req, 'GET /up ') {
		if !core.queue_takeover(sc_conn, unsafe { nil }) {
			return .close
		}
		event_loop.subscribe(sc_wake, unsafe { nil })
		core.append_str(mut out, sc_101)
		return .done
	}
	core.append_str(mut out, sc_ok)
	return .done
}

fn sc_parked(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	C.close(ready_fd)
	sc_big(mut out, int(i64(watch_payload)))
	return .close
}

// sc_conn answers `p` by parking, anything else with the big answer, both ending
// in .close.
fn sc_conn(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	if buf.len == 0 {
		return 0, core.Step.done
	}
	if buf[0] == `p` {
		mut fds := [2]i32{}
		C.pipe(&fds[0])
		stdatomic.store_i64(&unsafe { sc }.park_w, i64(fds[1]))
		event_loop.watch_fd(int(fds[0]), .readable, sc_parked, voidptr(i64(client_fd)))
		return 1, core.Step.suspend
	}
	sc_big(mut out, client_fd)
	return buf.len, core.Step.close
}

fn sc_wake(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if event_loop.reason() == .closed {
		stdatomic.add_i64(&unsafe { sc }.closed, 1)
	}
	return if event_loop.reason() == .shutdown { core.Step.suspend } else { core.Step.done }
}

fn sc_start(backend server.IOBackend) !&vtest.Harness {
	stdatomic.store_i64(&unsafe { sc }.closed, 0)
	stdatomic.store_i64(&unsafe { sc }.park_w, 0)
	return vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         sc_handler
		workers:         1
		limits:          server.Limits{
			max_body_bytes:    1024
			max_request_bytes: 64 * 1024
		}
	})!
}

struct ScClient {
	fd int
mut:
	got   int
	head  []u8
	reset bool
}

fn sc_dial(port int, req string) !ScClient {
	fd := transport.dial_tcp('127.0.0.1', port)!
	socket.set_nosigpipe(fd)
	small := i32(sc_window)
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVBUF, &small, u32(sizeof(i32)))
	mut c := ScClient{
		fd: fd
	}
	assert c.send(req)
	return c
}

fn (mut c ScClient) send(s string) bool {
	mut off := 0
	deadline := time.sys_mono_now() + 3_000_000_000
	for off < s.len && time.sys_mono_now() < deadline {
		n := C.vanilla_send(c.fd, unsafe { s.str + off }, u64(s.len - off), 0)
		if n > 0 {
			off += n
		} else if C.errno == C.EAGAIN || C.errno == C.ENOTCONN {
			time.sleep(time.millisecond)
		} else {
			return false
		}
	}
	return off == s.len
}

// read_to reads until `want` bytes are there, the end (true) or `ms` pass.
fn (mut c ScClient) read_to(want int, ms int) bool {
	deadline := time.sys_mono_now() + u64(ms) * 1_000_000
	mut buf := [16384]u8{}
	for c.got < want && time.sys_mono_now() < deadline {
		n := C.vanilla_recv(c.fd, &buf[0], 16384, C.MSG_DONTWAIT)
		if n > 0 {
			if c.head.len < 256 {
				unsafe { c.head.push_many(&buf[0], if n < 256 { n } else { 256 }) }
			}
			c.got += n
		} else if n == 0 {
			return true
		} else if C.errno == C.EAGAIN || C.errno == C.ENOTCONN {
			time.sleep(time.millisecond)
		} else {
			c.reset = true
			return true
		}
	}
	return false
}

fn (c &ScClient) close() {
	transport.close_fd(c.fd)
}

// sc_ping is one request on a connection of its own. Its answer proves that the
// one worker is done with what came before.
fn sc_ping(port int) ! {
	mut c := sc_dial(port, sc_get)!
	c.read_to(sc_ok.len, 3000)
	c.close()
	assert c.got == sc_ok.len, 'no answer: ${c.got}'
}

fn sc_release() {
	x := u8(`x`)
	C.vanilla_write(int(stdatomic.load_i64(&unsafe { sc }.park_w)), &x, 1)
	C.close(int(stdatomic.load_i64(&unsafe { sc }.park_w)))
}

fn sc_active(mut h vtest.Harness) int {
	return int(stdatomic.load_i64(&h.server_ref().active_conns.n))
}

fn sc_wait_active(mut h vtest.Harness, want int, ms int) int {
	deadline := time.sys_mono_now() + u64(ms) * 1_000_000
	for sc_active(mut h) != want && time.sys_mono_now() < deadline {
		time.sleep(time.millisecond)
	}
	return int(sc_active(mut h))
}

// The client sends more after the server's last byte: it still gets every byte and
// an orderly end, whatever closed the connection.
fn check_late_bytes(backend server.IOBackend) ! {
	mut h := sc_start(backend)!
	defer {
		h.stop()
	}
	for what in ['handler', 'parked', 'parked, full buffer', 'takeover', 'takeover parked, full buffer'] {
		$if tinyc {
			if what.starts_with('takeover') {
				continue
			}
		}
		mut want := sc_big_head.len + sc_body_len
		mut c := match what {
			'handler' { sc_dial(h.port(), 'GET /big HTTP/1.1\r\nHost: x\r\n\r\n')! }
			'parked', 'parked, full buffer' {
				sc_dial(h.port(), 'GET /park HTTP/1.1\r\nHost: x\r\n\r\n')!
			}
			else { sc_dial(h.port(), 'GET /up HTTP/1.1\r\nHost: x\r\nUpgrade: x\r\n\r\n')! }
		}
		if what.starts_with('takeover') {
			want += sc_101.len
			c.read_to(sc_101.len, 3000)
			assert c.send(if what == 'takeover' { 'x' } else { 'p' })
		}
		sc_ping(h.port())!
		if what.contains('full buffer') {
			assert c.send(sc_get.repeat(3000)) // 80 KB behind the park
			sc_ping(h.port())!
		}
		if what.contains('parked') {
			sc_release()
		}
		c.read_to(sc_101.len + 1, 3000)
		sc_ping(h.port())!
		assert c.send(sc_get), what
		sc_ping(h.port())!
		assert c.send(sc_get.repeat(100)), what
		assert c.read_to(max_int, 3000), '${what}: ${c.got} of ${want} bytes and no end'
		assert !c.reset && c.got == want, '${what}: ${c.got} of ${want} bytes, reset ${c.reset}'
		assert sc_wait_active(mut h, 1, 1000) == 1, what
		c.close()
		left := sc_wait_active(mut h, 0, 1000)
		assert left == 0, '${what}: ${left} open after the client closed'
	}
	// Nothing appended, and an answer of the worker's own ahead of an upload.
	mut c := sc_dial(h.port(), 'GET /none HTTP/1.1\r\nHost: x\r\n\r\n')!
	assert c.read_to(max_int, 3000) && !c.reset && c.got == 0
	assert c.send(sc_get)
	c.close()
	for _ in 0 .. 20 {
		c = sc_dial(h.port(), 'POST /u HTTP/1.1\r\nHost: x\r\nContent-Length: 4000000\r\n\r\n')!
		assert c.send('u'.repeat(4_000_000)), 'the upload was cut'
		assert c.read_to(max_int, 3000) && !c.reset, 'upload: reset ${c.reset}'
		assert c.head.bytestr().starts_with('HTTP/1.1 413'), c.head.bytestr()
		c.close()
	}
	left := sc_wait_active(mut h, 0, 1000)
	assert left == 0
}

// A connection whose wake fn has the drain wait for it, and that then closes, holds
// it no longer: its client has all there is. .closed comes when the fd is closed.
fn check_ends_the_drain_wait(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	mut h := sc_start(backend)!
	mut c := sc_dial(h.port(), 'GET /up HTTP/1.1\r\nHost: x\r\nUpgrade: x\r\n\r\n')!
	defer {
		c.close()
		h.stop()
	}
	c.read_to(sc_101.len, 3000)
	fd := c.fd
	t := spawn fn [fd] () {
		time.sleep(200 * time.millisecond)
		C.vanilla_send(fd, c'x', 1, 0)
	}()
	sw := time.new_stopwatch()
	h.server_ref().drain(4000)
	drained := sw.elapsed().milliseconds()
	t.wait()
	assert drained >= 150, 'the drain did not wait for the wake fn: ${drained} ms'
	assert drained < 1500, 'the drain waited for the client: ${drained} ms'
	assert c.read_to(max_int, 3000) && !c.reset && c.got == sc_101.len + sc_big_head.len + sc_body_len
	assert sc_wait_active(mut h, 1, 1000) == 1
	assert stdatomic.load_i64(&unsafe { sc }.closed) == 0
	h.stop()
	assert stdatomic.load_i64(&unsafe { sc }.closed) == 1
}

fn test_epoll_staged_close_late_bytes() ! {
	$if linux {
		check_late_bytes(.epoll)!
	}
}

fn test_epoll_staged_close_ends_the_drain_wait() ! {
	$if linux {
		check_ends_the_drain_wait(.epoll)!
	}
}

fn test_kqueue_staged_close_late_bytes() ! {
	$if macos {
		check_late_bytes(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_staged_close_ends_the_drain_wait() ! {
	$if macos {
		check_ends_the_drain_wait(unsafe { server.IOBackend(0) })!
	}
}
