// core.queue_file and the calls of the watch runtime that are no handler call,
// on the workers that send a queued region: epoll (Linux), kqueue (macOS) and
// IOCP (Windows). The worker takes the hand-off slot after a core.Handler call
// only, so a region queued anywhere else would follow the next handler's
// response, to another client. queue_file must refuse it there, and the caller
// writes the bytes itself (core.append_file_region).
// tests/backend_behaviors_test.v checks a continuation that runs on readiness
// (check_queue_file_refused_in_continuation). Here, the other runs:
//   * the continuation of a park whose deadline passed
//     (Limits.park_timeout_ms): its file body arrives whole, and the next
//     request's answer has nothing behind it;
//   * the continuations of several requests parked on one fd, each resumed in
//     its turn: every client gets its own file body;
//   * a clientless watch's continuation, and on_worker_start itself
//     (vanilla#411): the answer to the request served after it has nothing
//     behind it;
//   * and what a resume must still send: a request pipelined behind the
//     parked one is served by the same resume, its handler may queue a
//     region, and that region (4 MiB, more than the socket takes at once)
//     goes out after the continuation's answer.
//
// queue_file is inert under tcc (core/sendfile_slot.h): every caller writes
// the bytes then, and the checks pass without testing the gate. Run with a
// real compiler, as CI does (v -cc clang on macOS, v -cc gcc on Linux and
// Windows).
import os
import server
import core
import sync.stdatomic
import time
import transport
import testkit
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <unistd.h>
#include <fcntl.h>
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.pipe(fds &i32) int
fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.vanilla_recv(fd int, buf voidptr, len u64, flags int) int
fn C.close(fd int) int
fn C.open(path &char, flags int) int
fn C.fcntl(fd int, cmd int, arg int) int

const qr_body = 'file body written by a continuation|end'
const qr_file_resp = 'HTTP/1.1 200 OK\r\nContent-Length: 39\r\nConnection: keep-alive\r\n\r\n' + qr_body
const qr_file_head = 'HTTP/1.1 200 OK\r\nContent-Length: 39\r\nConnection: keep-alive\r\n\r\n'
// GET /big: the whole file, qr_body then padding up to 4 MiB, ending in qr_fin.
const qr_big_len = 4 * 1024 * 1024
const qr_fin = '|fin'
const qr_big_head = 'HTTP/1.1 200 OK\r\nContent-Length: 4194304\r\nConnection: keep-alive\r\n\r\n'
const qr_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok'

// QrState is what the worker's calls and the test thread share: every field
// is read and written atomically. -1 = unset.
struct QrState {
mut:
	file_fd i64 = -1 // the file behind every body (qr_body), open for the whole run
	never_r i64 = -1 // a pipe nobody writes: GET /hang parks on its read end
	never_w i64 = -1
	pool_r  i64 = -1 // the pipe every GET /pooled parks on, as on a pooled connection
	pool_w  i64 = -1
	bg_r    i64 = -1 // the pipe on_worker_start's clientless watch reads
	bg_w    i64 = -1
	// counters (qr_open)
	accepted i64 // hand-offs queue_file accepted outside a handler call: must stay 0
	handed   i64 // hand-offs queue_file accepted from GET /big's handler
	parked   i64 // GET /pooled requests that parked
	timeouts i64 // continuation runs with event_loop.timed_out()
	bg_runs  i64 // runs of the clientless watch's continuation
}

const qr = &QrState{}

fn qr_load(p &i64) int {
	return int(stdatomic.load_i64(p))
}

// qr_open makes the file and the three pipes (read ends non-blocking).
fn qr_open() ! {
	mut s := unsafe { qr }
	file := os.join_path(os.temp_dir(), 'vanilla_qr_${os.getpid()}.bin')
	mut content := []u8{len: qr_big_len, init: `z`}
	for i in 0 .. qr_body.len {
		content[i] = qr_body[i]
	}
	for i in 0 .. qr_fin.len {
		content[qr_big_len - qr_fin.len + i] = qr_fin[i]
	}
	os.write_file_array(file, content)!
	fd := C.open(&char(file.str), C.O_RDONLY)
	testkit.remove_open(file, -1) or {}
	if fd < 0 {
		return error('cannot open ${file}')
	}
	stdatomic.store_i64(&s.file_fd, i64(fd))
	for ends in [[&s.never_r, &s.never_w], [&s.pool_r, &s.pool_w], [&s.bg_r, &s.bg_w]] {
		mut fds := [2]i32{}
		if C.pipe(&fds[0]) != 0 {
			return error('pipe failed')
		}
		C.fcntl(int(fds[0]), C.F_SETFL, C.fcntl(int(fds[0]), C.F_GETFL, 0) | C.O_NONBLOCK)
		stdatomic.store_i64(ends[0], i64(fds[0]))
		stdatomic.store_i64(ends[1], i64(fds[1]))
	}
	for f in [&s.accepted, &s.handed, &s.parked, &s.timeouts, &s.bg_runs] {
		stdatomic.store_i64(f, 0)
	}
}

// qr_close closes them, once the server that watched them is stopped.
fn qr_close() {
	mut s := unsafe { qr }
	for f in [&s.file_fd, &s.never_r, &s.never_w, &s.pool_r, &s.pool_w, &s.bg_r, &s.bg_w] {
		fd := stdatomic.load_i64(f)
		if fd >= 0 {
			stdatomic.store_i64(f, -1)
			C.close(int(fd))
		}
	}
}

// qr_try_region is what a handler does with a file body, from a call that is
// no handler call: the hand-off first (counted when it is accepted, which is
// the bug), the bytes themselves when it is refused.
fn qr_try_region(mut out []u8) {
	mut s := unsafe { qr }
	fd := qr_load(&s.file_fd)
	if core.queue_file(fd, 0, qr_body.len) {
		stdatomic.add_i64(&s.accepted, 1)
	} else {
		core.append_file_region(mut out, fd, 0, qr_body.len)
	}
}

fn qr_has_prefix(req []u8, prefix string) bool {
	if req.len < prefix.len {
		return false
	}
	for i in 0 .. prefix.len {
		if req[i] != prefix[i] {
			return false
		}
	}
	return true
}

fn qr_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { qr }
	if qr_has_prefix(req, 'GET /hang ') {
		event_loop.watch_fd(qr_load(&s.never_r), .readable, qr_hang_cont, unsafe { nil })
		return .suspend
	}
	if qr_has_prefix(req, 'GET /pooled ') {
		stdatomic.add_i64(&s.parked, 1)
		event_loop.watch_fd_persistent(qr_load(&s.pool_r), .readable, qr_pooled_cont,
			unsafe { nil })
		return .suspend
	}
	if qr_has_prefix(req, 'GET /big ') {
		// A handler call: here the hand-off is the worker's to take.
		fd := qr_load(&s.file_fd)
		core.append_str(mut out, qr_big_head)
		if core.queue_file(fd, 0, qr_big_len) {
			stdatomic.add_i64(&s.handed, 1)
		} else {
			core.append_file_region(mut out, fd, 0, qr_big_len)
		}
		return .done
	}
	core.append_str(mut out, qr_ok)
	return .done
}

// qr_hang_cont runs when the park's deadline passes: a file body.
fn qr_hang_cont(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if event_loop.timed_out() {
		mut s := unsafe { qr }
		stdatomic.add_i64(&s.timeouts, 1)
	}
	core.append_str(mut out, qr_file_head)
	qr_try_region(mut out)
	return .done
}

// qr_pooled_cont takes its reply off the shared fd, one byte, and answers
// with the file body. With no reply there yet it keeps waiting.
fn qr_pooled_cont(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut b := [1]u8{}
	if C.vanilla_read(ready_fd, &b[0], 1) != 1 && !ready_fd_error {
		event_loop.watch_fd_persistent(ready_fd, .readable, qr_pooled_cont, unsafe { nil })
		return .suspend
	}
	core.append_str(mut out, qr_file_head)
	qr_try_region(mut out)
	return .done
}

// qr_bg_cont is the clientless watch's continuation: it answers no one, and
// a region it queued would follow the next handler's response.
fn qr_bg_cont(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { qr }
	mut b := [1]u8{}
	if C.vanilla_read(ready_fd, &b[0], 1) == 1 {
		qr_try_region(mut out)
		stdatomic.add_i64(&s.bg_runs, 1)
	}
	event_loop.watch_fd(ready_fd, .readable, qr_bg_cont, unsafe { nil })
	return .suspend
}

fn qr_on_worker_start(worker_state voidptr, mut el core.EventLoop) {
	mut s := unsafe { qr }
	// on_worker_start is no handler call either: the workers run it before they
	// enable the hand-off.
	if core.queue_file(qr_load(&s.file_fd), 0, qr_body.len) {
		stdatomic.add_i64(&s.accepted, 1)
	}
	el.watch_fd(qr_load(&s.bg_r), .readable, qr_bg_cont, unsafe { nil })
}

fn qr_start(backend server.IOBackend, limits server.Limits, with_start bool) !&vtest.Harness {
	if with_start {
		return vtest.start(server.ServerConfig{
			io_multiplexing: backend
			handler:         qr_handler
			on_worker_start: qr_on_worker_start
			workers:         1 // one worker: its slot is the one every call shares
			limits:          limits
		})
	}
	return vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         qr_handler
		workers:         1
		limits:          limits
	})
}

fn qr_send(fd int, req string) ! {
	if !testkit.fd_write_all(fd, req.bytes(), 3000) {
		return error('could not write the request')
	}
}

// qr_until waits, for at most 3 s, until *counter reaches want; the last value.
fn qr_until(counter &i64, want int) int {
	for _ in 0 .. 3000 {
		if qr_load(counter) >= want {
			break
		}
		time.sleep(time.millisecond)
	}
	return qr_load(counter)
}

// qr_next_is_clean asks for GET / on fd and returns what arrives in the
// 150 ms after its answer began: qr_ok alone, unless a region was left in the
// slot and followed it.
fn qr_next_is_clean(fd int) !string {
	qr_send(fd, 'GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
	mut got := testkit.fd_read_until(fd, '\r\n\r\nok', 3000)
	time.sleep(150 * time.millisecond)
	mut buf := [256]u8{}
	n := C.vanilla_recv(fd, &buf[0], u64(buf.len), C.MSG_DONTWAIT)
	if n > 0 {
		got += unsafe { tos(&buf[0], n) }.clone()
	}
	return got
}

// A park whose deadline passes: the continuation's file body arrives whole
// (it wrote the bytes: the hand-off was refused), and the next answer on the
// connection has nothing behind it.
fn check_no_region_from_a_timed_out_park(backend server.IOBackend) ! {
	qr_open()!
	mut h := qr_start(backend, server.Limits{ park_timeout_ms: 100 }, false)!
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	qr_send(fd, 'GET /hang HTTP/1.1\r\nHost: x\r\n\r\n')!
	got := testkit.fd_read_until(fd, '|end', 3000)
	next := qr_next_is_clean(fd)!
	s := unsafe { qr }
	timeouts := qr_load(&s.timeouts)
	accepted := qr_load(&s.accepted)
	transport.close_fd(fd)
	h.stop()
	qr_close()
	assert got == qr_file_resp, 'got ${got}'
	assert timeouts == 1, 'the continuation timed out ${timeouts} times'
	assert next == qr_ok, 'after the file body got ${next}'
	assert accepted == 0, 'queue_file accepted ${accepted} hand-off(s) from a timed-out continuation'
}

// Three requests parked on one fd, their replies in one readiness: each
// continuation runs in its turn, and each client gets its own file body.
fn check_no_region_from_queued_waiters(backend server.IOBackend) ! {
	qr_open()!
	mut h := qr_start(backend, server.Limits{}, false)!
	mut s := unsafe { qr }
	mut fds := []int{}
	for i in 0 .. 3 {
		fd := transport.dial_tcp('127.0.0.1', h.port())!
		qr_send(fd, 'GET /pooled HTTP/1.1\r\nHost: x\r\n\r\n')!
		qr_until(&s.parked, i + 1)
		fds << fd
	}
	parked := qr_load(&s.parked)
	C.vanilla_write(qr_load(&s.pool_w), c'abc', 3)
	mut got := []string{}
	mut next := []string{}
	for fd in fds {
		got << testkit.fd_read_until(fd, '|end', 3000)
	}
	for fd in fds {
		next << qr_next_is_clean(fd)!
		transport.close_fd(fd)
	}
	accepted := qr_load(&s.accepted)
	h.stop()
	qr_close()
	assert parked == 3, '${parked} of 3 requests parked'
	assert got == [qr_file_resp, qr_file_resp, qr_file_resp], 'got ${got}'
	assert next == [qr_ok, qr_ok, qr_ok], 'after the file bodies got ${next}'
	assert accepted == 0, 'queue_file accepted ${accepted} hand-off(s) from a queued continuation'
}

// qr_read_n reads n bytes off fd (fewer if the peer closes or 10 s pass).
fn qr_read_n(fd int, n int) []u8 {
	mut acc := []u8{len: n}
	mut have := 0
	sw := time.new_stopwatch()
	for have < n && sw.elapsed().milliseconds() < 10000 {
		k := C.vanilla_recv(fd, unsafe { &acc[have] }, u64(n - have), C.MSG_DONTWAIT)
		if k > 0 {
			have += k
		} else if k == 0 || (C.errno != C.EAGAIN && C.errno != C.EWOULDBLOCK && C.errno != C.EINTR) {
			break
		} else {
			time.sleep(time.millisecond)
		}
	}
	return acc[..have]
}

// qr_read_big reads GET /big's answer off fd, after `before` (the answer of
// the request ahead of it), and says what is wrong with it ('' if nothing).
fn qr_read_big(fd int, before string) string {
	want_len := before.len + qr_big_head.len + qr_big_len
	got := qr_read_n(fd, want_len)
	if got.len != want_len {
		return '${got.len} bytes of ${want_len}'
	}
	head_len := before.len + qr_big_head.len + qr_body.len
	if got[..head_len].bytestr() != before + qr_big_head + qr_body {
		return 'starts with ${got[..head_len].bytestr()}'
	}
	if got[got.len - qr_fin.len..].bytestr() != qr_fin {
		return 'ends with ${got[got.len - 16..].bytestr()}'
	}
	if !got[head_len..got.len - qr_fin.len].all(it == `z`) {
		return 'foreign bytes inside the region'
	}
	return ''
}

// A request pipelined behind a park whose deadline passes is served by that
// resume: the region its handler queues follows the continuation's answer,
// all 4 MiB of it, and the connection serves on.
fn check_region_behind_a_timed_out_park(backend server.IOBackend) ! {
	qr_open()!
	mut h := qr_start(backend, server.Limits{ park_timeout_ms: 100 }, false)!
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	qr_send(fd, 'GET /hang HTTP/1.1\r\nHost: x\r\n\r\nGET /big HTTP/1.1\r\nHost: x\r\n\r\n')!
	wrong := qr_read_big(fd, qr_file_resp)
	next := qr_next_is_clean(fd)!
	s := unsafe { qr }
	accepted := qr_load(&s.accepted)
	handed := qr_load(&s.handed)
	transport.close_fd(fd)
	h.stop()
	qr_close()
	assert wrong == '', 'the answers behind a timed-out park: ${wrong}'
	assert next == qr_ok, 'after the region got ${next}'
	assert accepted == 0, 'queue_file accepted ${accepted} hand-off(s) from the continuation'
	$if !tinyc {
		assert handed == 1, 'the handler behind the park handed off ${handed} region(s)'
	}
}

// The same behind a request that waited its turn on a shared fd: two clients
// park there, each with GET /big pipelined behind, and both replies come in
// one readiness.
fn check_region_behind_queued_waiters(backend server.IOBackend) ! {
	qr_open()!
	mut h := qr_start(backend, server.Limits{}, false)!
	mut s := unsafe { qr }
	mut fds := []int{}
	for i in 0 .. 2 {
		fd := transport.dial_tcp('127.0.0.1', h.port())!
		qr_send(fd, 'GET /pooled HTTP/1.1\r\nHost: x\r\n\r\nGET /big HTTP/1.1\r\nHost: x\r\n\r\n')!
		qr_until(&s.parked, i + 1)
		fds << fd
	}
	C.vanilla_write(qr_load(&s.pool_w), c'ab', 2)
	mut wrong := []string{}
	mut next := []string{}
	for fd in fds {
		wrong << qr_read_big(fd, qr_file_resp)
	}
	for fd in fds {
		next << qr_next_is_clean(fd)!
		transport.close_fd(fd)
	}
	accepted := qr_load(&s.accepted)
	handed := qr_load(&s.handed)
	h.stop()
	qr_close()
	assert wrong == ['', ''], 'the answers behind the queued waiters: ${wrong}'
	assert next == [qr_ok, qr_ok], 'after the regions got ${next}'
	assert accepted == 0, 'queue_file accepted ${accepted} hand-off(s) from a continuation'
	$if !tinyc {
		assert handed == 2, 'the handlers behind the waiters handed off ${handed} region(s)'
	}
}

// A clientless watch's continuation answers no one: a region it queued would
// follow the answer of the next request the worker serves.
fn check_no_region_from_a_clientless_watch(backend server.IOBackend) ! {
	qr_open()!
	mut h := qr_start(backend, server.Limits{}, true)!
	mut s := unsafe { qr }
	C.vanilla_write(qr_load(&s.bg_w), c'x', 1)
	bg_runs := qr_until(&s.bg_runs, 1)
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	next := qr_next_is_clean(fd)!
	accepted := qr_load(&s.accepted)
	transport.close_fd(fd)
	h.stop()
	qr_close()
	assert bg_runs == 1, 'the clientless continuation ran ${bg_runs} times'
	assert next == qr_ok, 'after the clientless run got ${next}'
	assert accepted == 0, 'queue_file accepted ${accepted} hand-off(s) from on_worker_start or a clientless continuation'
}

// --- kqueue (macOS) ----------------------------------------------------------
// On macOS `IOBackend` has the single member `kqueue` (= 0), so the casts keep
// this file compiling on every OS.

fn test_kqueue_no_region_from_a_timed_out_park() ! {
	$if macos {
		check_no_region_from_a_timed_out_park(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_no_region_from_queued_waiters() ! {
	$if macos {
		check_no_region_from_queued_waiters(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_region_behind_a_timed_out_park() ! {
	$if macos {
		check_region_behind_a_timed_out_park(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_region_behind_queued_waiters() ! {
	$if macos {
		check_region_behind_queued_waiters(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_no_region_from_a_clientless_watch() ! {
	$if macos {
		check_no_region_from_a_clientless_watch(unsafe { server.IOBackend(0) })!
	}
}

// --- epoll (Linux) -----------------------------------------------------------

fn test_epoll_no_region_from_a_timed_out_park() ! {
	$if linux {
		check_no_region_from_a_timed_out_park(.epoll)!
	}
}

fn test_epoll_no_region_from_queued_waiters() ! {
	$if linux {
		check_no_region_from_queued_waiters(.epoll)!
	}
}

fn test_epoll_region_behind_a_timed_out_park() ! {
	$if linux {
		check_region_behind_a_timed_out_park(.epoll)!
	}
}

fn test_epoll_region_behind_queued_waiters() ! {
	$if linux {
		check_region_behind_queued_waiters(.epoll)!
	}
}

fn test_epoll_no_region_from_a_clientless_watch() ! {
	$if linux {
		check_no_region_from_a_clientless_watch(.epoll)!
	}
}

// --- iocp (Windows) ----------------------------------------------------------

fn test_iocp_no_region_from_a_timed_out_park() ! {
	$if windows {
		check_no_region_from_a_timed_out_park(.iocp)!
	}
}

fn test_iocp_no_region_from_queued_waiters() ! {
	$if windows {
		check_no_region_from_queued_waiters(.iocp)!
	}
}

fn test_iocp_region_behind_a_timed_out_park() ! {
	$if windows {
		check_region_behind_a_timed_out_park(.iocp)!
	}
}

fn test_iocp_region_behind_queued_waiters() ! {
	$if windows {
		check_region_behind_queued_waiters(.iocp)!
	}
}

fn test_iocp_no_region_from_a_clientless_watch() ! {
	$if windows {
		check_no_region_from_a_clientless_watch(.iocp)!
	}
}
