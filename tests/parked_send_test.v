// vtest build: linux
// suite: one-at-a-time io_uring
// What a parked request has written goes out while it waits (vanilla#453), and
// the request resumes whether its client reads or not. Here the client does not
// read for a while, so that the send is still in flight when something else
// happens to the connection:
//
//   - the answer to the request ahead of a parked one is not held back;
//   - continuations that write more meanwhile are not held up, and every byte
//     arrives once, in order, whether the response ends before or after the
//     client reads;
//   - a request that waits behind such a one on a shared fd gets its answer;
//   - a client that leaves, one that closes its half, and one that does not read
//     within write_timeout_ms: the request's fd is closed, and nothing stays in
//     flight. The second one is sent all that was written before;
//   - a client that reads gets a response that comes in pieces larger than the
//     cap, written before the sends ahead of them have completed;
//   - one that does not is cut at
//     core.max_pending_write_bytes (not on epoll yet: #471);
//   - Server.shutdown() ends the worker.
//
// The check that a piece is sent at once at all, which every backend has, is
// check_stream_as_you_go in watch_park_test.v.
import time
import sync.stdatomic
import core
import server
import socket
import transport
import vtest

#include <unistd.h>
#include <signal.h>
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.pipe(fds &i32) int
fn C.close(fd int) int
fn C.shutdown(fd int, how int) int
fn C.signal(sig int, handler voidptr) voidptr
fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int
fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.vanilla_send(fd int, buf voidptr, n u64, flags int) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int

const ps_ok_req = 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ps_feed_req = 'GET /feed HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ps_shared_req = 'GET /shared HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ps_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok'.bytes()

// The first piece of a /feed or a /shared: more than the two sockets hold.
const ps_first = 7 * 1024 * 1024

// PsState is what the handler (a worker thread) and the checks share, every
// field read and written atomically. One worker, and one check at a time.
struct PsState {
mut:
	parked i64 // requests that parked so far
	steps  i64 // continuation runs so far
	feed_w i64 // write end of the pipe the last /feed parked on
	pool_r i64 // the caller-owned fd /shared parks on
	first  i64 // the length of the first piece of the next /feed
	piece  i64 // the length of the others
	total  i64 // the body's length
	sent   i64 // the body bytes written so far
	ahead  i64 // the bytes that are in the pipe of the next /feed from the start
}

const ps = &PsState{}

// ps_body appends the next n bytes of the body: each says where it is.
fn ps_body(mut res []u8, n int) {
	mut s := unsafe { ps }
	start := int(stdatomic.load_i64(&s.sent))
	old := res.len
	unsafe { res.grow_len(n) }
	for i in 0 .. n {
		res[old + i] = u8((start + i) % 251)
	}
	stdatomic.store_i64(&s.sent, start + n)
}

fn ps_head(total int) []u8 {
	return 'HTTP/1.1 200 OK\r\nContent-Length: ${total}\r\nConnection: keep-alive\r\n\r\n'.bytes()
}

// ps_handler serves:
//   /feed   — the head and the first piece at once, then one piece per byte the
//             check writes to its pipe; with the last piece it is done
//   /shared — the head and the first piece, then parks on the check's fd; done
//             with the byte it reads there, which is the last of the body
//   other   — ps_ok
fn ps_handler(req []u8, mut res []u8, _client_fd int, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ps }
	if req[5] == `f` || req[5] == `s` {
		stdatomic.store_i64(&s.sent, 0)
		res << ps_head(int(stdatomic.load_i64(&s.total)))
		ps_body(mut res, int(stdatomic.load_i64(&s.first)))
		if req[5] == `s` {
			event_loop.watch_fd_persistent(int(stdatomic.load_i64(&s.pool_r)), .readable,
				ps_shared_done, unsafe { nil })
		} else {
			mut fds := [2]i32{}
			C.pipe(&fds[0])
			stdatomic.store_i64(&s.feed_w, i64(fds[1]))
			for _ in 0 .. stdatomic.load_i64(&s.ahead) {
				ps_feed()
			}
			event_loop.watch_fd(int(fds[0]), .readable, ps_feed_step, unsafe { nil })
		}
		stdatomic.add_i64(&s.parked, 1)
		return .suspend
	}
	res << ps_ok
	return .done
}

fn ps_feed_step(mut res []u8, ready_fd int, _ready_fd_error bool, _watch_payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ps }
	mut b := u8(0)
	C.vanilla_read(ready_fd, &b, 1)
	ps_body(mut res, int(stdatomic.load_i64(&s.piece)))
	defer {
		stdatomic.add_i64(&s.steps, 1)
	}
	if stdatomic.load_i64(&s.sent) >= stdatomic.load_i64(&s.total) {
		C.close(ready_fd)
		return .done
	}
	event_loop.watch_fd(ready_fd, .readable, ps_feed_step, unsafe { nil })
	return .suspend
}

fn ps_shared_done(mut res []u8, ready_fd int, _ready_fd_error bool, _watch_payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ps }
	mut b := u8(0)
	C.vanilla_read(ready_fd, &b, 1)
	if !event_loop.orphaned() {
		res << b
	}
	stdatomic.add_i64(&s.steps, 1)
	return .done
}

fn ps_start(backend server.IOBackend, first int, piece int, pieces int, limits server.Limits) !&vtest.Harness {
	mut s := unsafe { ps }
	stdatomic.store_i64(&s.parked, 0)
	stdatomic.store_i64(&s.steps, 0)
	stdatomic.store_i64(&s.feed_w, -1)
	stdatomic.store_i64(&s.ahead, 0)
	stdatomic.store_i64(&s.first, first)
	stdatomic.store_i64(&s.piece, piece)
	stdatomic.store_i64(&s.total, first + pieces * piece)
	C.signal(C.SIGPIPE, C.SIG_IGN) // ps_feed on a pipe that the runtime closed
	return vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         ps_handler
		workers:         1
		limits:          limits
	})
}

// ps_dial connects a client whose socket holds little of a first piece.
fn ps_dial(port int) !int {
	fd := transport.dial_tcp('127.0.0.1', port)!
	socket.set_blocking(fd, true)
	bytes := i32(128 * 1024) // set, so it does not grow
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVBUF, &bytes, 4)
	return fd
}

fn ps_send(fd int, bytes []u8) ! {
	for _ in 0 .. 2000 { // the connect may still be in flight
		if C.vanilla_send(fd, bytes.data, u64(bytes.len), C.MSG_NOSIGNAL) == bytes.len {
			return
		}
		time.sleep(time.millisecond)
	}
	return error('the request did not go out')
}

// ps_read reads n bytes, or until the server closes when n < 0.
fn ps_read(fd int, n int) []u8 {
	mut got := []u8{cap: if n > 0 { n } else { 1024 }}
	mut buf := []u8{len: 256 * 1024}
	for n < 0 || got.len < n {
		want := if n > 0 && n - got.len < buf.len { n - got.len } else { buf.len }
		r := C.vanilla_recv(fd, buf.data, u64(want), 0)
		if r < 0 && C.errno == C.EINTR {
			continue // the collector sends signals
		}
		if r <= 0 {
			break
		}
		unsafe { got.push_many(buf.data, r) }
	}
	return got
}

fn ps_until(counter &i64, want i64) bool {
	for _ in 0 .. 3000 {
		if stdatomic.load_i64(counter) >= want {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

// ps_feed has the last /feed write one more piece. It reports false if the
// request's end of the pipe is closed.
fn ps_feed() bool {
	b := u8(`x`)
	return C.vanilla_write(int(stdatomic.load_i64(&ps.feed_w)), &b, 1) == 1
}

// ps_gone waits until the request's fd is closed and the server has nothing in
// flight, and says what did not happen.
fn ps_gone(mut h vtest.Harness) string {
	mut open := true
	for _ in 0 .. 3000 {
		if open {
			open = ps_feed()
		}
		if !open && h.wait(vtest.Group([]int{}), ps_any) or { return err.msg() }.inflight_after == 0 {
			return ''
		}
		time.sleep(time.millisecond)
	}
	return if open { 'the fd of the request is still open' } else { 'something is still in flight' }
}

fn ps_any(_ []u8) bool {
	return true
}

// ps_wrong says what is wrong with the body in raw, which starts at `from`.
fn ps_wrong(raw []u8, from int, len int) string {
	if raw.len < from + len {
		return '${raw.len - from} bytes of ${len}'
	}
	for i in 0 .. len {
		if raw[from + i] != u8(i % 251) {
			return 'byte ${i} of the body is ${raw[from + i]}, not ${i % 251}'
		}
	}
	return ''
}

fn check_answer_ahead_of_a_park(backend server.IOBackend) ! {
	mut h := ps_start(backend, 10, 5, 1, server.Limits{})!
	defer {
		h.stop()
	}
	mut both := ps_ok_req.clone()
	both << ps_feed_req
	both << ps_ok_req
	mut first := ps_ok.clone()
	first << ps_head(15)
	n := first.len + 10
	o := h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send:  both
				until: fn [n] (acc []u8) bool {
					return acc.len >= n
				}
			}]
		},
	])!
	assert o.conns[0].raw[..first.len] == first, '${backend}: ${o.conns[0].raw.bytestr()}'
	assert o.conns[0].raw.len == n, '${backend}: the parked request must not be answered yet'
	assert ps_feed()
	done := h.wait(o.group, fn [n] (acc []u8) bool {
		return acc.len >= n + 5 + ps_ok.len
	})!
	assert ps_wrong(done.conns[0].raw, first.len, 15) == '', '${backend}'
	assert done.conns[0].raw[n + 5..] == ps_ok, '${backend}'
}

// Twenty pieces are written while the client reads nothing, with a request
// pipelined behind. ends_first: the last of them too.
fn check_writes_while_sending(backend server.IOBackend, ends_first bool) ! {
	mut h := ps_start(backend, ps_first, 20_000, 20, server.Limits{})!
	defer {
		h.stop()
	}
	fd := ps_dial(h.port())!
	defer {
		C.close(fd)
	}
	mut both := ps_feed_req.clone()
	both << ps_ok_req
	ps_send(fd, both)!
	assert ps_until(&ps.parked, 1)
	now := if ends_first { 20 } else { 19 }
	for i in 0 .. now {
		assert ps_feed()
		assert ps_until(&ps.steps, i + 1), '${backend}: the request waits for its client to read'
	}
	total := int(stdatomic.load_i64(&ps.total))
	head := ps_head(total)
	mut got := ps_read(fd, head.len + ps_first + now * 20_000)
	if !ends_first {
		assert ps_feed()
	}
	got << ps_read(fd, head.len + total + ps_ok.len - got.len)
	wrong := ps_wrong(got, head.len, total)
	assert wrong == '', '${backend}: ${wrong}'
	assert got[head.len + total..] == ps_ok, '${backend}: the request behind it'
	// The connection goes on.
	ps_send(fd, ps_ok_req)!
	assert ps_read(fd, ps_ok.len) == ps_ok
	assert ps_gone(mut h) == '', '${backend}'
}

// A request that waits on a shared fd behind one whose client does not read.
fn check_behind_a_slow_reader(backend server.IOBackend) ! {
	mut h := ps_start(backend, ps_first, 1, 1, server.Limits{})!
	defer {
		h.stop()
	}
	mut fds := [2]i32{}
	C.pipe(&fds[0])
	defer {
		C.close(fds[1])
		C.close(fds[0])
	}
	mut s := unsafe { ps }
	stdatomic.store_i64(&s.pool_r, i64(fds[0]))
	slow := ps_dial(h.port())!
	defer {
		C.close(slow)
	}
	ps_send(slow, ps_shared_req)!
	assert ps_until(&s.parked, 1)
	stdatomic.store_i64(&s.first, 0)
	stdatomic.store_i64(&s.total, 1)
	quick := ps_dial(h.port())!
	defer {
		C.close(quick)
	}
	ps_send(quick, ps_shared_req)!
	assert ps_until(&s.parked, 2)
	replies := 'AB'
	C.vanilla_write(int(fds[1]), replies.str, 2)
	assert ps_until(&s.steps, 2), "${backend}: the second request waits for the first one's client"
	mut want := ps_head(1)
	want << `B`
	assert ps_read(quick, want.len) == want
	head := ps_head(ps_first + 1)
	got := ps_read(slow, head.len + ps_first + 1)
	assert ps_wrong(got, head.len, ps_first) == '' && got.last() == `A`, '${backend}'
}

// The client leaves, or closes its half (half), while what the request has
// written is on its way, and more waits behind it.
fn check_client_leaves_while_sending(backend server.IOBackend, half bool) ! {
	mut h := ps_start(backend, ps_first, 20_000, 20, server.Limits{})!
	defer {
		h.stop()
	}
	fd := ps_dial(h.port())!
	ps_send(fd, ps_feed_req)!
	assert ps_until(&ps.parked, 1)
	assert ps_feed()
	assert ps_until(&ps.steps, 1)
	if half {
		C.shutdown(fd, C.SHUT_WR)
		time.sleep(50 * time.millisecond)
		got := ps_read(fd, -1)
		head := ps_head(int(stdatomic.load_i64(&ps.total)))
		wrong := ps_wrong(got, head.len, ps_first + 20_000)
		assert wrong == '', '${backend}: ${wrong}'
		assert got.len == head.len + ps_first + 20_000, '${backend}'
	}
	C.close(fd)
	assert ps_gone(mut h) == '', '${backend}'
	assert stdatomic.load_i64(&ps.steps) == 1, '${backend}: the request went on for nobody'
}

// The client keeps its connection and reads nothing.
fn check_write_timeout_while_parked(backend server.IOBackend) ! {
	mut h := ps_start(backend, ps_first, 20_000, 20, server.Limits{
		write_timeout_ms: 200
	})!
	defer {
		h.stop()
	}
	fd := ps_dial(h.port())!
	defer {
		C.close(fd)
	}
	ps_send(fd, ps_feed_req)!
	assert ps_until(&ps.parked, 1)
	time.sleep(700 * time.millisecond)
	assert ps_gone(mut h) == '', '${backend}'
}

// The same without a timeout, for a response that goes on being written.
fn check_slow_reader_is_cut(backend server.IOBackend) ! {
	mib := 1024 * 1024
	mut h := ps_start(backend, ps_first, mib, 64, server.Limits{})!
	defer {
		h.stop()
	}
	fd := ps_dial(h.port())!
	defer {
		C.close(fd)
	}
	ps_send(fd, ps_feed_req)!
	assert ps_until(&ps.parked, 1)
	mut pieces := 0
	for pieces < 40 && ps_feed() {
		pieces++
		if !ps_until(&ps.steps, pieces) {
			break
		}
	}
	assert pieces < 40, '${backend}: ${pieces} MiB wait for a client that does not read'
	assert ps_gone(mut h) == '', '${backend}'
	// The server goes on.
	other := ps_dial(h.port())!
	ps_send(other, ps_ok_req)!
	assert ps_read(other, ps_ok.len) == ps_ok
	C.close(other)
}

// The request writes `first` bytes, then a piece at once, while the first send is
// still in flight, and another later. The client reads all along: it gets
// everything, whatever the sizes.
fn check_reader_is_not_cut(backend server.IOBackend, first int, piece int) ! {
	mut h := ps_start(backend, first, piece, 2, server.Limits{})!
	defer {
		h.stop()
	}
	mut s := unsafe { ps }
	stdatomic.store_i64(&s.ahead, 1)
	fd := ps_dial(h.port())!
	defer {
		C.close(fd)
	}
	ps_send(fd, ps_feed_req)!
	total := first + 2 * piece
	head := ps_head(total)
	what := '${backend}, ${first} and ${piece} bytes'
	mut got := ps_read(fd, head.len + first + piece)
	assert got.len == head.len + first + piece, '${what}: a client that reads was cut after ${got.len} bytes'
	assert ps_until(&s.steps, 1)
	assert ps_feed()
	got << ps_read(fd, piece)
	wrong := ps_wrong(got, head.len, total)
	assert wrong == '', '${what}: ${wrong}'
	assert ps_gone(mut h) == '', what
}

// A response of 9 MiB ends while the send of its head is still in flight, and the
// request behind it parks: it is not what waits that is new, so nothing is cut.
fn check_answer_that_waits_is_not_cut(backend server.IOBackend) ! {
	size := 9 * 1024 * 1024
	mut h := ps_start(backend, 10, size, 1, server.Limits{})!
	defer {
		h.stop()
	}
	mut s := unsafe { ps }
	stdatomic.store_i64(&s.ahead, 1)
	fd := ps_dial(h.port())!
	defer {
		C.close(fd)
	}
	mut both := ps_feed_req.clone()
	both << ps_feed_req
	ps_send(fd, both)!
	head := ps_head(10 + size)
	got := ps_read(fd, head.len + 10 + size)
	assert got.len == head.len + 10 + size, '${backend}: cut after ${got.len} bytes'
}

fn check_shutdown_while_sending(backend server.IOBackend) ! {
	mut h := ps_start(backend, ps_first, 20_000, 20, server.Limits{})!
	fd := ps_dial(h.port())!
	defer {
		C.close(fd)
	}
	ps_send(fd, ps_feed_req)!
	assert ps_until(&ps.parked, 1)
	assert ps_feed()
	assert ps_until(&ps.steps, 1)
	mut srv := h.server_ref()
	assert srv.shutdown(100), '${backend}: the server did not end'
	assert !ps_feed(), '${backend}: the fd of the request is still open'
	h.stop()
}

fn check_all(backend server.IOBackend) ! {
	check_answer_ahead_of_a_park(backend)!
	check_writes_while_sending(backend, false)!
	check_writes_while_sending(backend, true)!
	check_behind_a_slow_reader(backend)!
	check_client_leaves_while_sending(backend, false)!
	check_client_leaves_while_sending(backend, true)!
	check_write_timeout_while_parked(backend)!
	check_reader_is_not_cut(backend, 9 * 512 * 1024, 9 * 512 * 1024)!
	check_reader_is_not_cut(backend, 10, 9 * 1024 * 1024)!
	if backend != .epoll { // it cuts these two (#471)
		check_reader_is_not_cut(backend, 20 * 1024 * 1024, 10)!
		check_answer_that_waits_is_not_cut(backend)!
	}
	check_shutdown_while_sending(backend)!
}

fn test_epoll() ! {
	check_all(.epoll)!
}

fn test_iouring() ! {
	if !vtest.iouring_ready()! {
		return
	}
	check_all(.io_uring)!
}

fn test_iouring_slow_reader_is_cut() ! {
	if !vtest.iouring_ready()! {
		return
	}
	check_slow_reader_is_cut(.io_uring)!
}
