// vtest build: macos
// What a slow client costs the kqueue worker's memory.
//   - What it has read does not stay in the write buffer, though the buffer is
//     never empty (vanilla#479).
//   - An upload above 1 MiB is answered on a path of its own, from its head. With
//     more than core.max_pending_write_bytes waiting, or a file, it waits, unread
//     and unanswered, until all of that is out (vanilla#506). Nobody is closed
//     for it: a client that reads gets every answer. One that never does keeps
//     its connection until Limits.write_timeout_ms, or until it leaves, and does
//     not keep the worker busy.
//   - So does any request behind a file (vanilla#410): the rest of the file is not
//     read into the write buffer, and the connection stays open.
//   - And any request at all, with more than that cap waiting (vanilla#512).
import core
import os
import server
import socket
import sync.stdatomic
import testkit
import time
import transport
import vtest

#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int
fn C.shutdown(fd int, how int) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int
fn C.clock() i64 // CPU time of the process, in us

const sc_backend = unsafe { server.IOBackend(0) } // kqueue
const sc_mib = 1024 * 1024
const sc_get = 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'
const sc_body_len = 1_200_000
const sc_file_len = 32 * sc_mib

struct Sc {
mut:
	served i64
	most   i64 // bytes that the handler found in the write buffer
	len    int // of an answer's body
	file   int = -1
	nap    i64
	ready  int = -1 // a fd that stays ready
	rests  int
	work   time.Duration
}

const sc = &Sc{}

// sc_answer is the whole response to request n.
fn sc_answer(n i64, len int) []u8 {
	mut out := 'HTTP/1.1 200 OK\r\nContent-Length: ${len}\r\n\r\n'.bytes()
	out << []u8{len: len, init: u8((n * 31 + index) % 251)}
	return out
}

fn sc_handler(req []u8, mut out []u8, _fd int, _state voidptr, mut el core.EventLoop) core.Step {
	mut s := unsafe { sc }
	if i64(out.len) > stdatomic.load_i64(&s.most) {
		stdatomic.store_i64(&s.most, i64(out.len))
	}
	if req[5] == `n` { // GET /nap: the worker is in here until the test says so
		stdatomic.store_i64(&s.nap, 1)
		for i := 0; stdatomic.load_i64(&s.nap) == 1 && i < 5000; i++ {
			time.sleep(time.millisecond)
		}
	}
	if req[5] == `p` { // GET /park
		el.watch_fd(testkit.timer_fd(300, 0, true), .readable, sc_parked, unsafe { nil })
		stdatomic.add_i64(&s.served, 1)
		return .suspend
	}
	if req[5] == `s` { // GET /slow
		time.sleep(s.work)
	}
	if req[5] == `2` { // GET /2: most of the answer, a park, and its last 100 bytes
		answer := sc_answer(stdatomic.load_i64(&s.served), s.len)
		out << answer[..answer.len - 100]
		el.watch_fd_persistent(s.ready, .readable, sc_rest, unsafe { nil })
		return .suspend
	}
	if req[5] == `w` { // GET /wait
		el.watch_fd_persistent(s.ready, .readable, sc_waited, unsafe { nil })
		return .suspend
	}
	if req[5] == `f` { // GET /file
		core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Length: 33554432\r\n\r\n')
		assert core.queue_file(s.file, 0, sc_file_len)
	} else {
		out << sc_answer(stdatomic.load_i64(&s.served), s.len)
	}
	stdatomic.add_i64(&s.served, 1)
	return .done
}

fn sc_parked(mut out []u8, fd int, _failed bool, _payload voidptr, _state voidptr, mut _el core.EventLoop) core.Step {
	transport.close_fd(fd)
	out << sc_answer(7, 100)
	return .done
}

fn sc_waited(mut out []u8, _fd int, _failed bool, _payload voidptr, _state voidptr, mut _el core.EventLoop) core.Step {
	mut s := unsafe { sc }
	if i64(out.len) > stdatomic.load_i64(&s.most) {
		stdatomic.store_i64(&s.most, i64(out.len))
	}
	out << sc_answer(stdatomic.load_i64(&s.served), s.len)
	stdatomic.add_i64(&s.served, 1)
	return .done
}

// sc_rest parks once more before it writes: what the request wrote so far is looked
// at then.
fn sc_rest(mut out []u8, fd int, _failed bool, _payload voidptr, _state voidptr, mut el core.EventLoop) core.Step {
	mut s := unsafe { sc }
	s.rests++
	if s.rests % 2 == 1 {
		el.watch_fd_persistent(fd, .readable, sc_rest, unsafe { nil })
		return .suspend
	}
	answer := sc_answer(stdatomic.load_i64(&s.served), s.len)
	out << answer[answer.len - 100..]
	stdatomic.add_i64(&s.served, 1)
	return .done
}

struct ScRig {
mut:
	h  &vtest.Harness = unsafe { nil }
	fd int
}

fn sc_start(len int, limits server.Limits) !ScRig {
	mut s := unsafe { sc }
	stdatomic.store_i64(&s.served, 0)
	stdatomic.store_i64(&s.most, 0)
	s.len = len
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: sc_backend
		workers:         1
		handler:         sc_handler
		limits:          limits
	})!
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	window := 128 * 1024 // and it does not grow
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVBUF, &window, sizeof(window))
	assert testkit.fd_wait_writable(fd, 5000)
	return ScRig{
		h:  h
		fd: fd
	}
}

fn (mut r ScRig) open() i64 {
	return stdatomic.load_i64(&r.h.server_ref().active_conns.n)
}

// sc_upload sends n uploads, and returns how many went out.
fn sc_upload(fd int, n int) int {
	mut upload := 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: ${sc_body_len}\r\n\r\n'.bytes()
	upload << []u8{len: sc_body_len}
	for i in 0 .. n {
		if !testkit.fd_write_all(fd, upload, 20_000) {
			return i
		}
	}
	return n
}

// sc_settled waits until no more requests are answered, and returns how many were.
fn sc_settled() i64 {
	mut answered := i64(-1)
	for answered != stdatomic.load_i64(&sc.served) {
		answered = stdatomic.load_i64(&sc.served)
		time.sleep(300 * time.millisecond)
	}
	return answered
}

// sc_read fills buf, and returns how much came before the end, or 10 s of nothing.
fn sc_read(fd int, mut buf []u8) int {
	mut got := 0
	mut idle := 0
	for got < buf.len {
		n := C.vanilla_recv(fd, unsafe { &buf[got] }, u64(buf.len - got), 0)
		if n < 0 && (C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK) && idle < 10_000 {
			idle++
			time.sleep(time.millisecond)
			continue
		}
		if n <= 0 {
			break
		}
		idle = 0
		got += n
	}
	return got
}

// The client reads all the time, and is always 6 responses behind.
fn test_what_was_read_does_not_stay() ! {
	mut r := sc_start(sc_mib, server.Limits{})!
	behind := 6
	assert testkit.fd_write_all(r.fd, sc_get.repeat(behind).bytes(), 5000)
	mut got := []u8{len: sc_answer(0, sc_mib).len}
	for n in 0 .. 60 {
		assert testkit.fd_write_all(r.fd, sc_get.bytes(), 5000)
		for _ in 0 .. 5000 {
			if stdatomic.load_i64(&sc.served) == n + behind + 1 {
				break
			}
			time.sleep(time.millisecond)
		}
		read := sc_read(r.fd, mut got)
		assert read == got.len, 'cut in response ${n}, after ${read} bytes'
		same := got == sc_answer(n, sc_mib)
		assert same, 'response ${n} is not what was sent'
	}
	most := stdatomic.load_i64(&sc.most)
	transport.close_fd(r.fd)
	r.h.stop()
	assert most < 2 * core.max_pending_write_bytes + sc_mib, 'the write buffer held ${most} bytes'
}

// Nothing is read until the worker answers no more. Then all of it.
fn test_an_upload_waits_for_the_answers_before_it() ! {
	mut r := sc_start(4 * sc_mib, server.Limits{})!
	uploads := 20
	sender := spawn sc_upload(r.fd, uploads)
	answered := sc_settled()
	most := stdatomic.load_i64(&sc.most)
	assert answered < uploads && most < 2 * core.max_pending_write_bytes, '${answered} of ${uploads} uploads were answered, with up to ${most} bytes in the write buffer before one'
	assert r.open() == 1, 'the client was closed after ${answered} answers'
	cpu0 := C.clock()
	time.sleep(300 * time.millisecond)
	cpu_us := C.clock() - cpu0
	assert cpu_us < 100_000, 'the worker spun on the upload that waits: ${cpu_us} us of CPU in 300 ms'
	mut got := []u8{len: sc_answer(0, 4 * sc_mib).len}
	for n in 0 .. uploads {
		read := sc_read(r.fd, mut got)
		assert read == got.len, 'cut in answer ${n}, after ${read} bytes'
		same := got == sc_answer(n, 4 * sc_mib)
		assert same, 'answer ${n} is not what was sent'
	}
	sent := sender.wait()
	assert sent == uploads
	// And the connection is read again.
	assert testkit.fd_write_all(r.fd, sc_get.bytes(), 5000)
	read := sc_read(r.fd, mut got)
	assert read == got.len, 'a request behind the uploads got ${read} bytes'
	transport.close_fd(r.fd)
	r.h.stop()
}

// The same for a burst of small requests, answered at once, after a park, or partly
// before one: the answers before that one do not count as its own. The client has
// ended its side by the time it reads.
fn test_pipelined_requests_wait_for_the_answers_before_them() ! {
	mut s := unsafe { sc }
	s.ready = testkit.signal_fd(true)
	for path in ['/', '/wait', '/2'] {
		mut r := sc_start(sc_mib, server.Limits{})!
		requests := 40
		assert testkit.fd_write_all(r.fd, 'GET ${path} HTTP/1.1\r\nHost: x\r\n\r\n'.repeat(requests).bytes(),
			5000)
		C.shutdown(r.fd, C.SHUT_WR)
		answered := sc_settled()
		most := stdatomic.load_i64(&sc.most)
		assert r.open() == 1, '${path}: the client was closed after ${answered} answers'
		assert answered < requests && most < 2 * core.max_pending_write_bytes + sc_mib, '${path}: ${answered} of ${requests} requests were answered, with up to ${most} bytes in the write buffer before one'
		cpu0 := C.clock()
		time.sleep(300 * time.millisecond)
		cpu_us := C.clock() - cpu0
		assert cpu_us < 100_000, '${path}: the worker spun on the request that waits: ${cpu_us} us of CPU in 300 ms'
		mut got := []u8{len: sc_answer(0, sc_mib).len}
		for n in 0 .. requests {
			read := sc_read(r.fd, mut got)
			assert read == got.len, '${path}: cut in answer ${n}, after ${read} bytes'
			same := got == sc_answer(n, sc_mib)
			assert same, '${path}: answer ${n} is not what was sent'
		}
		mut more := [u8(0)]
		assert sc_read(r.fd, mut more) == 0, '${path}: more than the answers came'
		transport.close_fd(r.fd)
		r.h.stop()
	}
}

// The client sends the burst and reads at the same time: the worker gets ahead of
// it all the same.
fn test_pipelined_requests_of_a_client_that_reads() ! {
	mut s := unsafe { sc }
	s.ready = testkit.signal_fd(true)
	for path in ['/', '/wait', '/2'] {
		mut r := sc_start(sc_mib, server.Limits{})!
		requests := 100
		burst := 'GET ${path} HTTP/1.1\r\nHost: x\r\n\r\n'.repeat(requests).bytes()
		sender := spawn testkit.fd_write_all(r.fd, burst, 20_000)
		mut got := []u8{len: requests * sc_answer(0, sc_mib).len}
		read := sc_read(r.fd, mut got)
		assert read == got.len, '${path}: cut after ${read} of ${got.len} bytes'
		sent := sender.wait()
		assert sent
		transport.close_fd(r.fd)
		r.h.stop()
	}
}

// The handler takes its time, and the client reads faster than it answers, so there
// is always some room in the socket. The burst does not keep the worker from its
// other clients, nor does the time its handlers took count as the client's.
fn test_a_burst_of_a_client_that_reads_takes_turns() ! {
	mut s := unsafe { sc }
	for work, requests in {
		1:  1500
		10: 100 // answers that stay below the cap
	} {
		s.work = work * time.millisecond
		mut r := sc_start(64 * 1024, server.Limits{ write_timeout_ms: 500 })!
		port := r.h.port()
		burst := 'GET /slow HTTP/1.1\r\nHost: x\r\n\r\n'.repeat(requests).bytes()
		sender := spawn testkit.fd_write_all(r.fd, burst, 20_000)
		// Returns how many requests had been answered when this client was, or -1.
		other := spawn fn [port] () i64 {
			time.sleep(100 * time.millisecond)
			fd := transport.dial_tcp('127.0.0.1', port) or { return -1 }
			testkit.fd_wait_writable(fd, 5000)
			testkit.fd_write_all(fd, sc_get.bytes(), 5000)
			mut got := []u8{len: 100}
			read := sc_read(fd, mut got)
			served := stdatomic.load_i64(&unsafe { sc }.served)
			transport.close_fd(fd)
			return if read == got.len { served } else { i64(-1) }
		}()
		mut got := []u8{len: requests * sc_answer(0, 64 * 1024).len}
		read := sc_read(r.fd, mut got)
		served := other.wait()
		sent := sender.wait()
		transport.close_fd(r.fd)
		r.h.stop()
		assert read == got.len, '${work} ms each: cut after ${read} of ${got.len} bytes'
		assert sent
		assert served > 0, '${work} ms each: another client got no answer'
		// The answers that fit below the cap are one turn.
		if requests * 64 * 1024 > core.max_pending_write_bytes {
			assert served < requests, 'another client waited for the whole burst'
		}
	}
}

// A client that never reads ends with the write deadline, no sooner, and its
// place under max_connections is free for the next one (vanilla#339).
fn test_a_request_that_waits_ends_with_the_write_deadline() ! {
	mut r := sc_start(sc_mib, server.Limits{
		write_timeout_ms: 1000
		max_connections:  1
	})!
	sw := time.new_stopwatch()
	requests := 40
	assert testkit.fd_write_all(r.fd, sc_get.repeat(requests).bytes(), 5000)
	for i := 0; stdatomic.load_i64(&sc.served) == 0 && i < 5000; i++ {
		time.sleep(time.millisecond)
	}
	for r.open() != 0 && sw.elapsed() < 10 * time.second {
		time.sleep(5 * time.millisecond)
	}
	ms := sw.elapsed().milliseconds()
	answered := stdatomic.load_i64(&sc.served)
	assert ms >= 900 && ms < 10_000, 'closed after ${ms} ms'
	assert answered < requests, 'all ${answered} requests were answered'
	next := transport.dial_tcp('127.0.0.1', r.h.port())!
	assert testkit.fd_wait_writable(next, 5000)
	assert testkit.fd_write_all(next, sc_get.bytes(), 5000)
	mut got := []u8{len: sc_answer(0, sc_mib).len}
	read := sc_read(next, mut got)
	assert read == got.len, 'the next client got ${read} bytes'
	transport.close_fd(next)
	transport.close_fd(r.fd)
	r.h.stop()
}

// The client uploads and reads at the same time.
fn test_uploads_of_a_client_that_reads() ! {
	mut r := sc_start(4 * sc_mib, server.Limits{})!
	uploads := 20
	sender := spawn sc_upload(r.fd, uploads)
	mut got := []u8{len: uploads * sc_answer(0, 4 * sc_mib).len}
	read := sc_read(r.fd, mut got)
	assert read == got.len, 'cut after ${read} of ${got.len} bytes'
	sent := sender.wait()
	assert sent == uploads
	transport.close_fd(r.fd)
	r.h.stop()
}

// A file that is owed ahead of the upload goes out from the file.
fn test_an_upload_waits_for_the_file_before_it() ! {
	path := os.join_path(os.vtmp_dir(), 'slow_client_${os.getpid()}')
	os.write_file_array(path, []u8{len: sc_file_len, init: u8(index % 253)})!
	mut f := os.open(path)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut s := unsafe { sc }
	s.file = f.fd
	mut r := sc_start(sc_mib, server.Limits{})!
	assert testkit.fd_write_all(r.fd, 'GET /file HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
	sender := spawn sc_upload(r.fd, 2)
	answered := sc_settled()
	assert answered == 1, 'the upload was answered with the file still owed'
	mut head := []u8{len: 'HTTP/1.1 200 OK\r\nContent-Length: 33554432\r\n\r\n'.len}
	assert sc_read(r.fd, mut head) == head.len
	mut body := []u8{len: sc_file_len}
	assert sc_read(r.fd, mut body) == body.len
	same := body == []u8{len: sc_file_len, init: u8(index % 253)}
	assert same, 'not the bytes of the file'
	mut got := []u8{len: sc_answer(0, sc_mib).len}
	for n in 1 .. 3 {
		assert sc_read(r.fd, mut got) == got.len
		assert got == sc_answer(n, sc_mib)
	}
	sent := sender.wait()
	assert sent == 2
	most := stdatomic.load_i64(&sc.most)
	transport.close_fd(r.fd)
	r.h.stop()
	assert most < core.max_pending_write_bytes, 'the file was read into the write buffer: ${most} bytes'
}

// Requests behind a file, in the same write or once its response has begun, and
// with the client's FIN behind them: all are answered, in order.
fn test_a_request_waits_for_the_file_before_it() ! {
	path := os.join_path(os.vtmp_dir(), 'slow_client_get_${os.getpid()}')
	os.write_file_array(path, []u8{len: sc_file_len, init: u8(index % 253)})!
	mut f := os.open(path)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut s := unsafe { sc }
	s.file = f.fd
	get_file := 'GET /file HTTP/1.1\r\nHost: x\r\n\r\n'
	head := 'HTTP/1.1 200 OK\r\nContent-Length: 33554432\r\n\r\n'
	for burst in [true, false] {
		for leaves in [false, true] {
			mut r := sc_start(100, server.Limits{})!
			if burst {
				assert testkit.fd_write_all(r.fd, (get_file + sc_get + get_file + sc_get).bytes(), 5000)
			} else {
				assert testkit.fd_write_all(r.fd, get_file.bytes(), 5000)
				time.sleep(50 * time.millisecond)
				assert testkit.fd_write_all(r.fd, (sc_get + get_file + sc_get).bytes(), 5000)
			}
			if leaves {
				socket.shutdown_write(r.fd)
			}
			answered := sc_settled()
			assert answered == 1, 'burst ${burst}: a request was answered with the file still owed'
			cpu0 := C.clock()
			time.sleep(200 * time.millisecond)
			cpu_us := C.clock() - cpu0
			assert cpu_us < 20_000, 'the worker spun on the request that waits: ${cpu_us} us of CPU in 200 ms'
			mut got := []u8{len: head.len + sc_file_len + sc_answer(0, 100).len}
			for n in [1, 3] {
				read := sc_read(r.fd, mut got)
				assert read == got.len, 'burst ${burst}, leaves ${leaves}: cut after ${read} bytes'
				same := got[..head.len] == head.bytes()
					&& got[head.len..head.len + sc_file_len] == []u8{len: sc_file_len, init: u8(index % 253)}
					&& got[head.len + sc_file_len..] == sc_answer(n, 100)
				assert same, 'burst ${burst}, leaves ${leaves}: not what was sent'
			}
			if !leaves {
				assert testkit.fd_write_all(r.fd, sc_get.bytes(), 5000)
			}
			got.trim(sc_answer(4, 100).len)
			read := sc_read(r.fd, mut got)
			assert read == if leaves { 0 } else { got.len }, 'burst ${burst}, leaves ${leaves}: ${read} bytes behind them'
			most := stdatomic.load_i64(&sc.most)
			transport.close_fd(r.fd)
			r.h.stop()
			assert most < 1000, 'burst ${burst}: the file was read into the write buffer: ${most} bytes'
		}
	}
}

// The request behind the file parks, and its client's FIN came with it: it is
// answered, as one that parks at once is.
fn test_a_request_that_waits_and_then_parks_outlives_the_fin() ! {
	path := os.join_path(os.vtmp_dir(), 'slow_client_park_${os.getpid()}')
	os.write_file_array(path, []u8{len: sc_file_len})!
	mut f := os.open(path)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut s := unsafe { sc }
	s.file = f.fd
	mut r := sc_start(100, server.Limits{})!
	// The worker sees the requests and the FIN at once: it is in the other's nap.
	other := transport.dial_tcp('127.0.0.1', r.h.port())!
	assert testkit.fd_write_all(other, 'GET /nap HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
	for i := 0; stdatomic.load_i64(&s.nap) == 0 && i < 5000; i++ {
		time.sleep(time.millisecond)
	}
	assert testkit.fd_write_all(r.fd, 'GET /file HTTP/1.1\r\nHost: x\r\n\r\nGET /park HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(),
		5000)
	socket.shutdown_write(r.fd)
	time.sleep(50 * time.millisecond) // on loopback, both are there
	stdatomic.store_i64(&s.nap, 0)
	time.sleep(100 * time.millisecond)
	mut got := []u8{len: 'HTTP/1.1 200 OK\r\nContent-Length: 33554432\r\n\r\n'.len + sc_file_len}
	mut read := sc_read(r.fd, mut got)
	assert read == got.len, 'the file: ${read} bytes'
	got = []u8{len: sc_answer(7, 100).len + 1}
	read = sc_read(r.fd, mut got)
	transport.close_fd(r.fd)
	transport.close_fd(other)
	r.h.stop()
	assert got[..read] == sc_answer(7, 100), 'the request that parked got ${read} bytes'
}

// An answer that waits while the body of the next upload arrives waits for the
// worker, not for its client: that is no time of Limits.write_timeout_ms. A little
// more than the cap waits when that upload comes, so some of it is sent first.
fn test_a_slow_upload_does_not_time_the_answer_before_it_out() ! {
	len := core.max_pending_write_bytes + 64 * 1024
	mut r := sc_start(len, server.Limits{ write_timeout_ms: 1000 })!
	mut upload := 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: ${sc_body_len}\r\n\r\n'.bytes()
	upload << []u8{len: sc_body_len}
	mut first := upload.clone()
	first << upload[..64 * 1024]
	sender := spawn fn [r, first, upload] () bool {
		if !testkit.fd_write_all(r.fd, first, 5000) {
			return false
		}
		time.sleep(2500 * time.millisecond)
		return testkit.fd_write_all(r.fd, upload[64 * 1024..], 5000)
	}()
	mut got := []u8{len: sc_answer(0, len).len}
	for n in 0 .. 2 {
		read := sc_read(r.fd, mut got)
		assert read == got.len, 'cut in answer ${n}, after ${read} of ${got.len} bytes'
		same := got == sc_answer(n, len)
		assert same, 'answer ${n} is not what was sent'
	}
	sent := sender.wait()
	assert sent
	transport.close_fd(r.fd)
	r.h.stop()
}

// A client that reads nothing is closed by the write deadline, or when it leaves.
fn test_an_upload_does_not_wait_for_ever() ! {
	for leaves in [false, true] {
		mut r := sc_start(4 * sc_mib, server.Limits{
			write_timeout_ms: if leaves { 0 } else { 1500 }
		})!
		sender := spawn sc_upload(r.fd, 20)
		sc_settled()
		if leaves {
			assert r.open() == 1
			socket.shutdown_socket(r.fd)
			sender.wait()
			transport.close_fd(r.fd)
		}
		for _ in 0 .. 5000 {
			if r.open() == 0 {
				break
			}
			time.sleep(time.millisecond)
		}
		assert r.open() == 0, 'leaves ${leaves}: the connection is still open'
		if !leaves {
			transport.close_fd(r.fd)
			sender.wait()
		}
		r.h.stop()
	}
}

// The same when the answer had begun to go out, and waited for its client, before
// the upload came: the client reads, so it is the body that it waits for now.
fn test_nor_the_answer_that_had_begun_to_go_out() ! {
	mut r := sc_start(4 * sc_mib, server.Limits{ write_timeout_ms: 1000 })!
	mut upload := 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: ${sc_body_len}\r\n\r\n'.bytes()
	upload << []u8{len: sc_body_len}
	assert testkit.fd_write_all(r.fd, sc_get.bytes(), 5000)
	for i := 0; stdatomic.load_i64(&sc.served) == 0 && i < 5000; i++ {
		time.sleep(time.millisecond)
	}
	time.sleep(100 * time.millisecond) // the sockets are full
	assert testkit.fd_write_all(r.fd, upload[..64 * 1024], 5000)
	time.sleep(100 * time.millisecond)
	sender := spawn fn [r, upload] () bool {
		time.sleep(2500 * time.millisecond)
		return testkit.fd_write_all(r.fd, upload[64 * 1024..], 5000)
	}()
	mut got := []u8{len: sc_answer(0, 4 * sc_mib).len}
	for n in 0 .. 2 {
		read := sc_read(r.fd, mut got)
		assert read == got.len, 'cut in answer ${n}, after ${read} of ${got.len} bytes'
		same := got == sc_answer(n, 4 * sc_mib)
		assert same, 'answer ${n} is not what was sent'
	}
	sent := sender.wait()
	assert sent
	transport.close_fd(r.fd)
	r.h.stop()
}

// Uploads do not keep a client that reads nothing: not one after the other, and
// not one whose body stops. That one is Limits.read_timeout_ms's, as any upload is:
// where macOS makes the socket's buffer larger meanwhile, there is room.
fn test_an_upload_does_not_put_the_write_deadline_off() ! {
	for stalls in [false, true] {
		mut r := sc_start(4 * sc_mib, server.Limits{
			write_timeout_ms: 1000
			read_timeout_ms:  if stalls { 1500 } else { 0 }
		})!
		assert testkit.fd_write_all(r.fd, sc_get.bytes(), 5000)
		assert sc_settled() == 1
		mut s := unsafe { sc }
		s.len = 10 // so the uploads are not held
		mut upload := 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: ${sc_body_len}\r\n\r\n'.bytes()
		upload << []u8{len: if stalls { 300_000 } else { sc_body_len }}
		for i := 0; i < 10 && r.open() == 1; i++ {
			if i == 0 || !stalls {
				testkit.fd_write_all(r.fd, upload, 500)
			}
			time.sleep(400 * time.millisecond)
		}
		open := r.open()
		transport.close_fd(r.fd)
		r.h.stop()
		assert open == 0, 'stalls ${stalls}: still open, with ${stdatomic.load_i64(&s.served)} answered'
	}
}

// drain() waits for the handler of a request that a file had held.
fn test_the_drain_sees_a_request_that_waited() ! {
	path := os.join_path(os.vtmp_dir(), 'slow_client_drain_${os.getpid()}')
	os.write_file_array(path, []u8{len: sc_file_len})!
	mut f := os.open(path)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut s := unsafe { sc }
	s.file = f.fd
	mut r := sc_start(100, server.Limits{})!
	assert testkit.fd_write_all(r.fd, 'GET /file HTTP/1.1\r\nHost: x\r\n\r\nGET /nap HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(),
		5000)
	mut got := []u8{len: 'HTTP/1.1 200 OK\r\nContent-Length: 33554432\r\n\r\n'.len + sc_file_len}
	assert sc_read(r.fd, mut got) == got.len
	for i := 0; stdatomic.load_i64(&s.nap) == 0 && i < 5000; i++ {
		time.sleep(time.millisecond)
	}
	srv := r.h.server_ref()
	drain := spawn fn [srv] () i64 {
		sw := time.new_stopwatch()
		srv.drain(4000)
		return sw.elapsed().milliseconds()
	}()
	time.sleep(500 * time.millisecond)
	stdatomic.store_i64(&s.nap, 0)
	ms := drain.wait()
	transport.close_fd(r.fd)
	r.h.stop()
	assert ms >= 450, 'the drain ended after ${ms} ms, with the handler still running'
}
