// suite: one-at-a-time io_uring
// Server push (vanilla#230) on the epoll and io_uring workers (Linux) and the kqueue worker
// (macOS), the same checks on both: a taken-over
// connection subscribes (event_loop.subscribe) and is woken by posts from any
// thread (ConnHandle.post_wake / post_bytes through the worker's mailbox), by
// its wake_after timer, by Server.drain(), and, last, by its close.
//
// The protocol is a line protocol over takeover (cp_line_conn): `ping` ->
// `pong`, `wait <ms>` arms wake_after, `close` closes, `flush` asks for a
// .flushed wake (wake_on_flush), `big <n>` gets n pieces of cp_piece_len bytes,
// one per .flushed, anything else is echoed. The wake fn (cp_wake) writes `push:<data>` / `wake:<tag>` for a
// post, `timeout` for its timer (closing on the second), `flushed` or the next
// piece for a .flushed, `shutdown`, and
// counts .closed. GET /sub upgrades and subscribes, answering
// `sub <index> <worker>` with the subscription's slot in a shared registry.
//
// The checks follow the issue's acceptance list: reads while subscribed; a
// post from another worker; .closed exactly once and the stale counter; fd
// reuse (a handle never reaches the connection that reuses its number);
// ordering and atomicity from two producer threads; backpressure (.full, the
// push watermark, a .close whose flush parks); wake_after liveness with
// default Limits, a timer re-armed, cancelled, and one whose connection
// closes; .flushed, once per ask and only when all is out, with a client that
// reads and one that does not; .shutdown, with the mailbox on and off; the unsupported paths; a
// wake fn that tries to hand a file off (core.queue_file) is refused; a post
// to a connection that still owes a file region; a wake fn whose watches close
// its own parked connection, or leave it parked on nothing; and
// no allocation per post under -gc none. Takeover is inert under tcc (#173):
// run with gcc or clang.
import os
import server
import core
import socket
import sync
import sync.stdatomic
import testkit
import time
import transport
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <sys/socket.h>

$if linux {
	#include <malloc.h>
} $else $if macos {
	#include <malloc/malloc.h>
}

#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_send(fd int, buf voidptr, n u64, flags int) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.vanilla_read(fd int, buf voidptr, count u64) int

fn C.vanilla_recv(fd int, buf voidptr, len u64, flags int) int
fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int
fn C.pipe(fds &i32) int
fn C.dup2(from int, to int) int
fn C.dup(fd int) int
fn C.close(fd int) int
fn C.shutdown(fd int, how int) int
fn C.clock() i64 // this process's CPU time, in CLOCKS_PER_SEC (1e6 on POSIX) units

struct C.mallinfo2 {
	uordblks u64
	hblkhd   u64
}

fn C.mallinfo2() C.mallinfo2

// macOS: what malloc holds for the process (bytes_used), as mallinfo2 does.
struct C.mstats {
	bytes_used u64
}

fn C.mstats() C.mstats

const cp_msg_nosignal = $if linux { C.MSG_NOSIGNAL } $else { 0 }

// cp_tag_bye: a post with this tag makes the wake fn say `bye` and close.
const cp_tag_bye = u64(0xb7e)

// cp_tag_file: a post with this tag makes the wake fn try core.queue_file.
const cp_tag_file = u64(0xf11e)

// Posts that make the wake fn of a parked connection (`park`) misuse its
// watches: see cp_swap and cp_tag_two's arm in cp_wake.
const cp_tag_swap = u64(0x5a0)

const cp_tag_swap_bye = u64(0x5a1) // the same after a re-arm of the park, and the wake fn returns .close

const cp_tag_swap_own = u64(0x5a2) // the same, and it then watches its connection's own number

const cp_tag_two = u64(0x2)

// cp_tag_big + n: the wake fn writes n bytes.
const cp_tag_big = u64(1) << 32

// The file a wake fn tries to hand off (check_push_wake_fn_cannot_queue_a_file).
const cp_file_data = 'a file region no wake fn may hand off|'

const cp_101 = 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: lines\r\nConnection: Upgrade\r\n\r\n'

// A line of the protocol that gets an answer, and is long enough for a few
// hundred of them to fill the sockets.
const cp_line = 'q'.repeat(199) + '\n'

// A piece of `big`: a line.
const cp_piece_len = 256 * 1024

const cp_piece = 'b'.repeat(cp_piece_len - 1) + '\n'

const cp_ok_head = 'HTTP/1.1 200 OK\r\nContent-Length: '

// CpSub is one subscription: its registry slot, handle and timer bookkeeping
// (the takeover state and the wake fn's sub_state).
@[heap]
struct CpSub {
mut:
	idx      int
	handle   core.ConnHandle
	wait_ms  int
	timeouts int
	pieces   int  // of `big`, still to send
	in_call  bool // its ConnHandler or its wake fn runs: the other must not
}

// CpRegistry is the application's handle registry, shared by every worker
// and the test thread.
struct CpRegistry {
mut:
	mu      &sync.Mutex = sync.new_mutex()
	handles [64]core.ConnHandle
	next    int
}

// CpCounts is what the wake fns saw, for the checks: atomics only.
struct CpCounts {
mut:
	closed      i64
	timeouts    i64
	shutdowns   i64
	next_worker i64
	flushes     i64 // .flushed deliveries
	flushes_was i64 // how many there were at the last .closed
	nested      i64 // of them, inside another call for the connection
	echoes      i64 // lines the ConnHandler answered with `echo:`
	park_runs   i64 // runs of the `park` continuation
	park_w      i64 = -1 // the write end of the last `park`'s pipe: the test's to write and close
	park_r      i64 = -1 // its read end, the fd the connection is parked on
	swap_w      i64 = -1 // the write end of the pipe cp_swap put under park_r's number,
	swap_runs   i64 // and runs of the background watch on it
	own_w       i64 = -1 // the write end of the pipe under the closed connection's number (cp_tag_swap_own)
	file_fd     i64 = -1 // the file cp_try_file hands off (-1: none, it does nothing), and cp_file sends,
	file_len    i64 // and how much of it cp_file sends
	file_taken  i64 // hand-offs core.queue_file accepted from a wake fn
}

const cp_reg = &CpRegistry{}
const cp = &CpCounts{}

struct CpWorker {
	id int
}

fn cp_state() voidptr {
	mut c := unsafe { cp }
	return voidptr(&CpWorker{
		id: int(stdatomic.add_i64(&c.next_worker, 1) - 1)
	})
}

fn cp_reg_add(h core.ConnHandle) int {
	mut r := unsafe { cp_reg }
	r.mu.lock()
	idx := r.next
	r.next++
	r.handles[idx % 64] = h
	r.mu.unlock()
	return idx
}

// cp_reg_next is the index the next subscription gets.
fn cp_reg_next() int {
	mut r := unsafe { cp_reg }
	r.mu.lock()
	n := r.next
	r.mu.unlock()
	return n
}

fn cp_reg_get(idx int) core.ConnHandle {
	mut r := unsafe { cp_reg }
	r.mu.lock()
	h := r.handles[idx % 64]
	r.mu.unlock()
	return h
}

fn cp_reg_remove(idx int) {
	mut r := unsafe { cp_reg }
	r.mu.lock()
	r.handles[idx % 64] = core.ConnHandle{}
	r.mu.unlock()
}

fn cp_reset() {
	mut c := unsafe { cp }
	stdatomic.store_i64(&c.closed, 0)
	stdatomic.store_i64(&c.timeouts, 0)
	stdatomic.store_i64(&c.shutdowns, 0)
	stdatomic.store_i64(&c.next_worker, 0)
	stdatomic.store_i64(&c.echoes, 0)
	stdatomic.store_i64(&c.flushes, 0)
	stdatomic.store_i64(&c.flushes_was, 0)
	stdatomic.store_i64(&c.nested, 0)
	stdatomic.store_i64(&c.park_runs, 0)
	stdatomic.store_i64(&c.park_w, -1)
	stdatomic.store_i64(&c.park_r, -1)
	stdatomic.store_i64(&c.swap_w, -1)
	stdatomic.store_i64(&c.swap_runs, 0)
	stdatomic.store_i64(&c.own_w, -1)
	stdatomic.store_i64(&c.file_fd, -1)
	stdatomic.store_i64(&c.file_len, 0)
	stdatomic.store_i64(&c.file_taken, 0)
}

// cp_close_park closes the last `park` pipe's write end (after the server
// stopped: the runtime closed its read end with the connection).
fn cp_close_park() {
	mut c := unsafe { cp }
	w := stdatomic.load_i64(&c.park_w)
	if w >= 0 {
		stdatomic.store_i64(&c.park_w, -1)
		C.close(int(w))
	}
}

fn cp_prefix(b []u8, p string) bool {
	if b.len < p.len {
		return false
	}
	for i in 0 .. p.len {
		if b[i] != p[i] {
			return false
		}
	}
	return true
}

// cp_dec appends n's decimal digits.
fn cp_dec(mut out []u8, n i64) {
	if n < 0 {
		out << `-`
		cp_dec(mut out, -n)
		return
	}
	if n >= 10 {
		cp_dec(mut out, n / 10)
	}
	out << u8(`0` + n % 10)
}

fn cp_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	w := unsafe { &CpWorker(worker_state) }
	if cp_prefix(req, 'GET /sub') {
		mut sub := &CpSub{}
		if !core.queue_takeover(cp_line_conn, voidptr(sub)) {
			core.append_str(mut out, 'HTTP/1.1 501 Not Implemented\r\nContent-Length: 0\r\n\r\n')
			return .close
		}
		if cp_prefix(req, 'GET /sub?small') {
			// A small send buffer, so a client that stops reading leaves bytes
			// pending in the write buffer after a few KiB.
			small := 4096
			C.setsockopt(client_fd, C.SOL_SOCKET, C.SO_SNDBUF, &small, 4)
		}
		sub.handle = event_loop.subscribe(cp_wake, voidptr(sub))
		sub.idx = cp_reg_add(sub.handle)
		core.append_str(mut out, cp_101)
		core.append_str(mut out, 'sub ')
		cp_dec(mut out, sub.idx)
		out << ` `
		cp_dec(mut out, w.id)
		out << ` `
		out << u8(if sub.handle.is_nil() { `n` } else { `y` })
		out << `\n`
		if cp_prefix(req, 'GET /sub?small-file') {
			cp_file(mut out) // the upgrade response has a body: a region of the check's file
		}
		return .done
	}
	if cp_prefix(req, 'GET /quiet-sub ') {
		// An upgrade that answers nothing.
		mut sub := &CpSub{}
		core.queue_takeover(cp_line_conn, voidptr(sub))
		sub.handle = event_loop.subscribe(cp_wake, voidptr(sub))
		sub.idx = cp_reg_add(sub.handle)
		return .done
	}
	if cp_prefix(req, 'GET /parts ') {
		// Three pieces with a park behind each but the last: the first fills the
		// sockets, so the second is written while it is still going out.
		small := 4096
		C.setsockopt(client_fd, C.SOL_SOCKET, C.SO_SNDBUF, &small, 4)
		mut fds := [2]i32{}
		C.pipe(&fds[0])
		mut c := unsafe { cp }
		stdatomic.store_i64(&c.park_w, i64(fds[1]))
		core.append_str(mut out, cp_ok_head)
		cp_dec(mut out, 2 * cp_part + 1)
		core.append_str(mut out, '\r\n\r\n')
		cp_append(mut out, `1`, cp_part)
		event_loop.watch_fd(int(fds[0]), .readable, cp_part_cont, unsafe { nil })
		return .suspend
	}
	if cp_prefix(req, 'GET /file ') {
		c := unsafe { cp }
		core.append_str(mut out, cp_ok_head)
		cp_dec(mut out, stdatomic.load_i64(&c.file_len))
		core.append_str(mut out, '\r\n\r\n')
		cp_file(mut out)
		return .done
	}
	if cp_prefix(req, 'GET /notify/') {
		// Post to registry slot <k> from whichever worker serves this request.
		mut k := 0
		mut i := 12
		for i < req.len && req[i] >= `0` && req[i] <= `9` {
			k = k * 10 + int(req[i] - `0`)
			i++
		}
		res := cp_reg_get(k).post_bytes(7, 'from-another-worker'.bytes())
		mut body := []u8{cap: 16}
		cp_dec(mut body, w.id)
		body << ` `
		cp_dec(mut body, int(res))
		body << `\n`
		core.append_str(mut out, cp_ok_head)
		cp_dec(mut out, body.len)
		core.append_str(mut out, '\r\n\r\n')
		out << body
		return .done
	}
	if cp_prefix(req, 'GET /busy ') {
		time.sleep(300 * time.millisecond) // the worker takes no post meanwhile
		core.append_str(mut out, cp_ok_head)
		core.append_str(mut out, '4\r\n\r\nbusy')
		return .done
	}
	if cp_prefix(req, 'GET /h1sub ') {
		// No takeover: an HTTP/1.1 connection cannot subscribe.
		h := event_loop.subscribe(cp_wake, unsafe { nil })
		asked := event_loop.wake_on_flush()
		core.append_str(mut out, cp_ok_head)
		core.append_str(mut out, '2\r\n\r\n')
		out << u8(if h.is_nil() { `n` } else { `y` })
		out << u8(if asked { `y` } else { `n` })
		return .done
	}
	core.append_str(mut out, cp_ok_head)
	core.append_str(mut out, '2\r\n\r\nok')
	return .done
}

// cp_line_conn is the line protocol (see the top of the file).
fn cp_line_conn(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	mut sub := unsafe { &CpSub(takeover_state) }
	sub.in_call = true
	defer {
		sub.in_call = false
	}
	mut consumed := 0
	for {
		mut end := consumed
		for end < buf.len && buf[end] != `\n` {
			end++
		}
		if end == buf.len {
			break // partial line
		}
		line := unsafe { (&buf[consumed]).vbytes(end - consumed) }
		consumed = end + 1
		if line.len == 4 && cp_prefix(line, 'ping') {
			core.append_str(mut out, 'pong\n')
		} else if line.len == 5 && cp_prefix(line, 'close') {
			return consumed, core.Step.close
		} else if line.len == 4 && cp_prefix(line, 'park') {
			// Wait mid-protocol on something that never comes (a hung
			// database): the connection is parked, not subscribed-and-reading.
			mut fds := [2]i32{}
			C.pipe(&fds[0])
			mut c := unsafe { cp }
			stdatomic.store_i64(&c.park_w, i64(fds[1]))
			stdatomic.store_i64(&c.park_r, i64(fds[0]))
			event_loop.watch_fd(int(fds[0]), .readable, cp_park_cont, voidptr(sub))
			return consumed, core.Step.suspend
		} else if line.len == 5 && cp_prefix(line, 'flush') {
			// Asked for three times, delivered once.
			mut asked := true
			for _ in 0 .. 3 {
				asked = event_loop.wake_on_flush() && asked
			}
			core.append_str(mut out, if asked { 'asked\n' } else { 'refused\n' })
		} else if cp_prefix(line, 'big ') {
			for c in line[4..] {
				sub.pieces = sub.pieces * 10 + int(c - `0`)
			}
			cp_next_piece(mut sub, mut out, mut event_loop)
		} else if cp_prefix(line, 'fill ') {
			mut n := 0
			for c in line[5..] {
				n = n * 10 + int(c - `0`)
			}
			cp_append(mut out, `f`, n)
		} else if cp_prefix(line, 'wait ') {
			mut ms := 0
			for c in line[5..] {
				ms = ms * 10 + int(c - `0`)
			}
			sub.wait_ms = ms
			core.append_str(mut out, if event_loop.wake_after(ms) { 'armed\n' } else { 'unarmed\n' })
		} else if cp_prefix(line, 'stall ') {
			// Hold the worker (test only): what becomes ready meanwhile
			// reaches it in one batch.
			mut ms := 0
			for c in line[6..] {
				ms = ms * 10 + int(c - `0`)
			}
			time.sleep(ms * time.millisecond)
			core.append_str(mut out, 'stalled\n')
		} else {
			core.append_str(mut out, 'echo:')
			unsafe { out.push_many(line.data, line.len) }
			out << `\n`
			mut c := unsafe { cp }
			stdatomic.add_i64(&c.echoes, 1)
		}
	}
	return consumed, core.Step.done
}

// cp_part is more than the client's socket holds.
const cp_part = 3 * 1024 * 1024

// cp_part_cont writes the next piece of /parts each time its pipe has a byte.
fn cp_part_cont(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut b := u8(0)
	C.vanilla_read(ready_fd, &b, 1)
	mut c := unsafe { cp }
	stdatomic.add_i64(&c.park_runs, 1)
	if b == `2` {
		cp_append(mut out, `2`, cp_part)
		event_loop.watch_fd(ready_fd, .readable, cp_part_cont, unsafe { nil })
		return .suspend
	}
	out << b
	C.close(ready_fd)
	return .done
}

fn cp_append(mut out []u8, b u8, n int) {
	start := out.len
	unsafe {
		out.grow_len(n)
		C.memset(&u8(out.data) + start, b, n)
	}
}

// cp_next_piece sends the next piece of `big`, and asks for the wake that sends
// the one after it.
fn cp_next_piece(mut sub CpSub, mut out []u8, mut event_loop core.EventLoop) {
	core.append_str(mut out, cp_piece)
	sub.pieces--
	if sub.pieces > 0 {
		event_loop.wake_on_flush()
	}
}

// cp_file sends file_len bytes of the check's file after what was appended:
// handed off where the worker takes a region, as bytes where it does not.
fn cp_file(mut out []u8) {
	c := unsafe { cp }
	file_fd := int(stdatomic.load_i64(&c.file_fd))
	file_len := stdatomic.load_i64(&c.file_len)
	if !core.queue_file(file_fd, 0, file_len) {
		core.append_file_region(mut out, file_fd, 0, file_len)
	}
}

// cp_try_file hands the check's file off with core.queue_file, which a wake
// fn must be refused, and counts a hand-off that was accepted.
fn cp_try_file() {
	mut c := unsafe { cp }
	file_fd := int(stdatomic.load_i64(&c.file_fd))
	if file_fd >= 0 && core.queue_file(file_fd, 0, cp_file_data.len) {
		stdatomic.add_i64(&c.file_taken, 1)
	}
}

// cp_wake is the subscription's wake fn.
fn cp_wake(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut c := unsafe { cp }
	match event_loop.reason() {
		.posted {
			if event_loop.post_tag() == cp_tag_bye {
				core.append_str(mut out, 'bye\n')
				return .close
			}
			if event_loop.post_tag() == cp_tag_file {
				cp_try_file()
				core.append_str(mut out, 'tried\n')
				return .done
			}
			if event_loop.post_tag() in [cp_tag_swap, cp_tag_swap_bye, cp_tag_swap_own] {
				cp_swap(ready_fd, mut event_loop)
				core.append_str(mut out, 'secret\n') // the connection is closed: nobody's
				return if event_loop.post_tag() == cp_tag_swap_bye {
					core.Step.close
				} else {
					core.Step.done
				}
			}
			if event_loop.post_tag() >= cp_tag_big {
				size := int(event_loop.post_tag() - cp_tag_big)
				cp_append(mut out, `b`, size)
				return .done
			}
			if event_loop.post_tag() == cp_tag_two {
				// The park's fd, then another one: the second watch ends the
				// first, and a wake fn does not park on the second.
				mut fds := [2]i32{}
				C.pipe(&fds[0])
				stdatomic.store_i64(&c.swap_w, i64(fds[1]))
				event_loop.watch_fd(int(stdatomic.load_i64(&c.park_r)), .readable, cp_park_cont,
					watch_payload)
				event_loop.watch_fd(int(fds[0]), .readable, cp_park_cont, watch_payload)
				core.append_str(mut out, 'two\n')
				return .done
			}
			data := event_loop.post_data()
			if data.len == 0 {
				core.append_str(mut out, 'wake:')
				cp_dec(mut out, i64(event_loop.post_tag()))
			} else {
				core.append_str(mut out, 'push:')
				unsafe { out.push_many(data.data, data.len) }
			}
			out << `\n`
		}
		.timeout {
			mut sub := unsafe { &CpSub(watch_payload) }
			sub.timeouts++
			stdatomic.add_i64(&c.timeouts, 1)
			core.append_str(mut out, 'timeout\n')
			if sub.timeouts >= 2 {
				return .close // the peer never answered: reap it
			}
			event_loop.wake_after(sub.wait_ms)
		}
		.flushed {
			mut sub := unsafe { &CpSub(watch_payload) }
			stdatomic.add_i64(&c.flushes, 1)
			if sub.in_call {
				stdatomic.add_i64(&c.nested, 1)
			}
			if sub.pieces > 0 {
				cp_next_piece(mut sub, mut out, mut event_loop)
			} else {
				core.append_str(mut out, 'flushed\n')
			}
		}
		.shutdown {
			stdatomic.add_i64(&c.shutdowns, 1)
			core.append_str(mut out, 'shutdown\n')
			return .close
		}
		.closed {
			cp_try_file()
			stdatomic.store_i64(&c.flushes_was, stdatomic.load_i64(&c.flushes))
			stdatomic.add_i64(&c.closed, 1)
			if watch_payload != unsafe { nil } {
				sub := unsafe { &CpSub(watch_payload) }
				cp_reg_remove(sub.idx)
			}
		}
		else {}
	}
	return .done
}

// cp_swap is a wake fn that gives up on the fd its connection `fd` is parked
// on: it closes it, puts another pipe under the number and arms a background
// watch there. The runtime then closes whoever was parked on the old file:
// the very connection this wake fn runs for.
fn cp_swap(fd int, mut event_loop core.EventLoop) {
	mut c := unsafe { cp }
	parked := int(stdatomic.load_i64(&c.park_r))
	mut fds := [2]i32{}
	C.pipe(&fds[0])
	if event_loop.post_tag() == cp_tag_swap_bye {
		event_loop.watch_fd(parked, .readable, cp_park_cont, unsafe { nil })
	}
	C.close(parked)
	C.dup2(int(fds[0]), parked)
	C.close(int(fds[0]))
	event_loop.watch_fd_background(parked, .readable, cp_swap_cont, unsafe { nil })
	if event_loop.post_tag() == cp_tag_swap_own {
		// The connection's number is free: the next file gets it, and is no
		// connection's to watch.
		C.pipe(&fds[0])
		if int(fds[1]) == fd {
			fds[1] = i32(C.dup(fd)) // the write end took it: move that away
		}
		if int(fds[0]) != fd {
			C.dup2(int(fds[0]), fd)
			C.close(int(fds[0]))
		}
		event_loop.watch_fd(fd, .readable, cp_park_cont, unsafe { nil })
		stdatomic.store_i64(&c.own_w, i64(fds[1]))
	}
	stdatomic.store_i64(&c.swap_w, i64(fds[1]))
}

// cp_swap_cont is the background watch's continuation (cp_swap).
fn cp_swap_cont(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut c := unsafe { cp }
	stdatomic.add_i64(&c.swap_runs, 1)
	return .done
}

// cp_park_cont is `park`'s continuation: its fd is never written, so it must
// never run.
fn cp_park_cont(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut c := unsafe { cp }
	stdatomic.add_i64(&c.park_runs, 1)
	core.append_str(mut out, 'resumed\n')
	return .done
}

fn cp_config(backend server.IOBackend, workers int, slots int, watermark int) server.ServerConfig {
	return server.ServerConfig{
		io_multiplexing:      backend
		handler:              cp_handler
		make_state:           cp_state
		workers:              workers
		push_mailbox_slots:   slots
		push_watermark_bytes: watermark
		limits:               server.Limits{
			max_connections: 4096 // io_uring counts them only for a limit (cp_conns_until)
		}
	}
}

// CpClient is a raw client connection that accumulates what it reads.
struct CpClient {
	fd int
mut:
	acc []u8
}

fn cp_dial(port int, req string) !CpClient {
	fd := transport.dial_tcp('127.0.0.1', port)!
	socket.set_nosigpipe(fd) // macOS has no MSG_NOSIGNAL; a no-op elsewhere
	mut c := CpClient{
		fd: fd
	}
	c.send(req)!
	return c
}

fn (mut c CpClient) send(s string) ! {
	for _ in 0 .. 2000 {
		n := C.vanilla_send(c.fd, s.str, u64(s.len), cp_msg_nosignal)
		if n == s.len {
			return
		}
		if n > 0 {
			return error('short send')
		}
		time.sleep(time.millisecond) // still connecting
	}
	return error('send failed')
}

// until reads until `needle` is in what was read, EOF, or `ms` pass.
fn (mut c CpClient) until(needle string, ms int) bool {
	deadline := time.sys_mono_now() + u64(ms) * 1_000_000
	mut buf := [4096]u8{}
	for {
		if c.acc.bytestr().contains(needle) {
			return true
		}
		n := C.vanilla_recv(c.fd, &buf[0], 4096, C.MSG_DONTWAIT)
		if n > 0 {
			unsafe { c.acc.push_many(&buf[0], n) }
			continue
		}
		if n == 0 || time.sys_mono_now() > deadline {
			return c.acc.bytestr().contains(needle)
		}
		time.sleep(time.millisecond)
	}
	return false
}

// line_after waits until what was read holds `marker` followed by a line
// end, and returns the text in between (none after `ms`).
fn (mut c CpClient) line_after(marker string, ms int) ?string {
	deadline := time.sys_mono_now() + u64(ms) * 1_000_000
	mut buf := [4096]u8{}
	for {
		s := c.acc.bytestr()
		if s.contains(marker) && s.all_after(marker).contains('\n') {
			return s.all_after(marker).all_before('\n')
		}
		n := C.vanilla_recv(c.fd, &buf[0], 4096, C.MSG_DONTWAIT)
		if n > 0 {
			unsafe { c.acc.push_many(&buf[0], n) }
			continue
		}
		if n == 0 || time.sys_mono_now() > deadline {
			return none
		}
		time.sleep(time.millisecond)
	}
	return none
}

// eof reads until the server closes (true) or `ms` pass.
fn (mut c CpClient) eof(ms int) bool {
	deadline := time.sys_mono_now() + u64(ms) * 1_000_000
	mut buf := [4096]u8{}
	for time.sys_mono_now() < deadline {
		n := C.vanilla_recv(c.fd, &buf[0], 4096, C.MSG_DONTWAIT)
		if n > 0 {
			unsafe { c.acc.push_many(&buf[0], n) }
			continue
		}
		if n == 0 {
			// As a client does: the server waits for it before it closes the
			// connection (core.staged_close_ms).
			socket.shutdown_write(c.fd)
			return true
		}
		if n < 0 && C.errno != C.EAGAIN {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

// take reads n bytes and no more; false if they are not there within `ms`.
fn (mut c CpClient) take(n int, ms int) bool {
	deadline := time.sys_mono_now() + u64(ms) * 1_000_000
	mut buf := [4096]u8{}
	mut left := n
	for left > 0 {
		got := C.vanilla_recv(c.fd, &buf[0], u64(if left < 4096 { left } else { 4096 }), C.MSG_DONTWAIT)
		if got > 0 {
			unsafe { c.acc.push_many(&buf[0], got) }
			left -= got
			continue
		}
		if got == 0 || time.sys_mono_now() > deadline {
			return false
		}
		time.sleep(time.millisecond)
	}
	return true
}

fn (mut c CpClient) close() {
	transport.close_fd(c.fd)
}

// cp_sub opens a subscribed connection: its client, registry index and worker.
fn cp_sub(port int, path string) !(CpClient, int, int) {
	mut c := cp_dial(port, 'GET ' + path + ' HTTP/1.1\r\nHost: x\r\n\r\n')!
	line := c.line_after('\r\n\r\nsub ', 3000) or {
		return error('no subscription: ${c.acc.bytestr()}')
	}
	parts := line.split(' ')
	if parts.len < 3 || parts[2] != 'y' {
		return error('subscribe gave a nil handle: ${line}')
	}
	c.acc.clear()
	return c, parts[0].int(), parts[1].int()
}

fn cp_until(p &i64, want i64, ms int) i64 {
	for _ in 0 .. ms {
		if stdatomic.load_i64(p) >= want {
			break
		}
		time.sleep(time.millisecond)
	}
	return stdatomic.load_i64(p)
}

// cp_conns_until waits until the server has `want` open connections, for at
// most ms, and returns the count.
fn cp_conns_until(mut h vtest.Harness, want i64, ms int) i64 {
	srv := h.server_ref()
	return cp_until_is(&srv.active_conns.n, want, ms)
}

fn cp_until_is(p &i64, want i64, ms int) i64 {
	for _ in 0 .. ms {
		if stdatomic.load_i64(p) == want {
			break
		}
		time.sleep(time.millisecond)
	}
	return stdatomic.load_i64(p)
}

fn cp_stats_until(mut h vtest.Harness, stale u64, ms int) server.PushStats {
	for _ in 0 .. ms {
		s := h.server_ref().push_stats()
		if s.stale >= stale {
			return s
		}
		time.sleep(time.millisecond)
	}
	return h.server_ref().push_stats()
}

// --- the checks -----------------------------------------------------------------

// cp_at sleeps until `ms` milliseconds into `sw`.
fn cp_at(sw time.StopWatch, ms i64) {
	left := ms - sw.elapsed().milliseconds()
	if left > 0 {
		time.sleep(left * time.millisecond)
	}
}

// Repro A inverted, on its timeline: the client sends text #1 at t=0, #2 at
// t=0.5 and a ping at t=0.7, and a producer thread posts at t=1.0. The echoes
// and the pong each come back within 100 ms of being sent, before the post
// (a parked connection held them until the post woke it, 1.3-1.5 s late),
// and the post arrives at ~1.0 s.
fn check_push_reads_while_subscribed(backend server.IOBackend) ! {
	$if tinyc {
		eprintln('[test] takeover is inert under tcc; skipping')
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 64, 0))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	handle := cp_reg_get(idx)
	sw := time.new_stopwatch()
	t := spawn fn [handle, sw] () core.PostResult {
		cp_at(sw, 1000)
		return handle.post_bytes(1, 'hello'.bytes())
	}()
	for step in [['0', 'one\n', 'echo:one\n'], ['500', 'two\n', 'echo:two\n'],
		['700', 'ping\n', 'pong\n']] {
		cp_at(sw, step[0].i64())
		sent := sw.elapsed().milliseconds()
		a.send(step[1])!
		assert a.until(step[2], 2000), 'a subscribed connection must keep reading: ${a.acc.bytestr()}'
		took := sw.elapsed().milliseconds() - sent
		assert took < 100, '${step[2].trim_space()} came back ${took} ms after it was sent'
	}
	assert !a.acc.bytestr().contains('push:'), 'the post came before its time: ${a.acc.bytestr()}'
	assert a.until('push:hello\n', 2000), a.acc.bytestr()
	pushed := sw.elapsed().milliseconds()
	assert t.wait() == .ok
	assert pushed >= 1000 && pushed < 1300, 'the post arrived at ${pushed} ms'
	assert handle.post_wake(42) == .ok
	assert a.until('wake:42\n', 2000), a.acc.bytestr()
	// Still reading after the posts.
	a.send('three\n')!
	assert a.until('echo:three\n', 2000)
}

// Repro E inverted: a post made by a request on another worker reaches the
// subscribed connection on its own worker.
fn check_push_cross_worker(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 2, 64, 0))!
	defer {
		h.stop()
	}
	mut a, idx, worker_a := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	// Accept round-robins, or on io_uring the kernel picks: one of the next
	// connections lands on the other worker.
	// A's client frames are served in between the posts.
	mut other := -1
	for i in 0 .. 40 {
		a.send('frame' + i.str() + '\n')!
		assert a.until('echo:frame' + i.str() + '\n', 2000), a.acc.bytestr()
		a.acc.clear()
		mut b := cp_dial(h.port(), 'GET /notify/' + idx.str() + ' HTTP/1.1\r\nHost: x\r\n\r\n')!
		body := b.line_after('\r\n\r\n', 2000) or { '' }
		b.close()
		w := body.all_before(' ').int()
		assert body.all_after(' ') == int(core.PostResult.ok).str(), body
		assert a.until('push:from-another-worker\n', 2000), a.acc.bytestr()
		a.acc.clear()
		if w != worker_a {
			other = w
			break
		}
	}
	assert other >= 0 && other != worker_a, 'no request landed on another worker'
	// The connection still reads its client.
	a.send('x\n')!
	assert a.until('echo:x\n', 2000)
}

// The close notification: the wake fn runs exactly once with .closed when
// the client goes; a post to the old handle is accepted, then dropped on the
// owning worker and counted as stale.
fn check_push_closed_once_then_stale(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 64, 0))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub')!
	handle := cp_reg_get(idx)
	a.close()
	c := unsafe { cp }
	assert cp_until(&c.closed, 1, 3000) == 1
	assert cp_reg_get(idx).is_nil(), '.closed did not unregister'
	before := h.server_ref().push_stats()
	assert handle.post_bytes(1, 'late'.bytes()) == .ok
	after := cp_stats_until(mut h, before.stale + 1, 3000)
	assert after.stale == before.stale + 1
	assert after.delivered == before.delivered
	time.sleep(100 * time.millisecond)
	assert stdatomic.load_i64(&c.closed) == 1, '.closed ran more than once'
}

// Repros D/F: a handle taken before its connection closed never reaches the
// connections that reuse the fd number: they receive nothing.
fn check_push_fd_reuse_is_safe(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	testkit.one_cpu()
	defer {
		testkit.all_cpus()
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 64, 0))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub')!
	handle := cp_reg_get(idx)
	a.close()
	c := unsafe { cp }
	assert cp_until(&c.closed, 1, 3000) == 1
	// Subscribed connections (repro F's shape): one of them gets A's number.
	mut subs := []CpClient{}
	mut reused := -1
	for _ in 0 .. 4 {
		testkit.next_accept_gets(handle.fd)
		mut s, sidx, _ := cp_sub(h.port(), '/sub')!
		subs << s
		if cp_reg_get(sidx).fd == handle.fd {
			reused = sidx
			break
		}
	}
	defer {
		for mut s in subs {
			s.close()
		}
	}
	// Idle connections (repro D): never subscribed, they take more
	// numbers.
	mut b := cp_dial(h.port(), '')!
	defer {
		b.close()
	}
	mut d := cp_dial(h.port(), '')!
	defer {
		d.close()
	}
	time.sleep(50 * time.millisecond)
	before := h.server_ref().push_stats()
	assert handle.post_bytes(1, 'patient-A:queue-position=3'.bytes()) == .ok
	assert handle.post_wake(9) == .ok
	after := cp_stats_until(mut h, before.stale + 2, 3000)
	assert after.stale == before.stale + 2
	assert !b.until('patient', 200) && b.acc.len == 0, 'an idle connection got a stale post: ${b.acc.bytestr()}'
	assert !d.until('patient', 50) && d.acc.len == 0, 'an idle connection got a stale post: ${d.acc.bytestr()}'
	for mut s in subs {
		assert !s.until('patient', 50) && s.acc.len == 0, 'a subscriber got a stale post: ${s.acc.bytestr()}'
	}
	if reused >= 0 {
		// The number's new owner is reached through its own handle.
		assert cp_reg_get(reused).post_bytes(1, 'mine'.bytes()) == .ok
		assert subs[subs.len - 1].until('push:mine\n', 2000)
	} else {
		eprintln('[test] no subscriber got the closed connection fd number this run')
	}
}

// 10000 posts from two producer threads to one connection arrive whole, in
// each producer's order.
fn check_push_two_producers_keep_order(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 1024, 8 * 1024 * 1024))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	handle := cp_reg_get(idx)
	per := 5000
	mut producers := []thread int{}
	for p in 0 .. 2 {
		producers << spawn fn [handle, p, per] () int {
			mut full := 0
			mut msg := []u8{cap: 32}
			for i in 0 .. per {
				unsafe {
					msg.len = 0
				}
				msg << u8(`a` + p)
				cp_dec(mut msg, i)
				for handle.post_bytes(1, msg) == .full {
					full++
					time.sleep(50 * time.microsecond)
				}
			}
			return full
		}()
	}
	mut next := [0, 0]
	mut lines := 0
	mut buf := [65536]u8{}
	mut pending := []u8{cap: 64}
	deadline := time.sys_mono_now() + 20 * u64(time.second)
	for lines < 2 * per && time.sys_mono_now() < deadline {
		n := C.vanilla_recv(a.fd, &buf[0], 65536, 0)
		if n < 0 && C.errno == C.EAGAIN {
			time.sleep(50 * time.microsecond) // the client fd is non-blocking
			continue
		}
		if n <= 0 {
			break
		}
		for i in 0 .. n {
			if buf[i] != `\n` {
				pending << buf[i]
				continue
			}
			s := pending.bytestr()
			pending.clear()
			assert s.starts_with('push:'), 'a torn or foreign message: ${s}'
			p := int(s[5] - `a`)
			assert p == 0 || p == 1, s
			assert s[6..].int() == next[p], 'producer ${p}: got ${s[6..]}, want ${next[p]}'
			next[p]++
			lines++
		}
	}
	producers.wait()
	assert next[0] == per && next[1] == per
}

// The mailbox never blocks a producer: with the worker busy, a 4-slot mailbox
// reports .full past 4 posts; the 4 accepted are delivered afterwards.
fn check_push_full_mailbox_reports_full(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 4, 0))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	handle := cp_reg_get(idx)
	mut busy := cp_dial(h.port(), 'GET /busy HTTP/1.1\r\nHost: x\r\n\r\n')!
	defer {
		busy.close()
	}
	time.sleep(50 * time.millisecond) // the worker is in /busy's handler now
	mut results := []core.PostResult{}
	for i in 0 .. 10 {
		results << handle.post_wake(u64(i))
	}
	assert results[..4].all(it == .ok), results.str()
	assert results[4..].all(it == .full), results.str()
	assert busy.until('busy', 3000)
	assert a.until('wake:3\n', 3000), a.acc.bytestr()
	assert !a.acc.bytestr().contains('wake:4'), 'a refused post was delivered'
	assert h.server_ref().push_stats().full == 6
}

// A subscriber that stops reading is closed at the push watermark, with
// default Limits (no write timeout); a healthy one on the same worker keeps
// receiving; the producer never blocks.
fn check_push_watermark_closes_a_slow_subscriber(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 1024, 64 * 1024))!
	defer {
		h.stop()
	}
	mut slow, slow_idx, _ := cp_sub(h.port(), '/sub?small')!
	defer {
		slow.close()
	}
	mut fast, fast_idx, _ := cp_sub(h.port(), '/sub')!
	defer {
		fast.close()
	}
	small := 2048
	C.setsockopt(slow.fd, C.SOL_SOCKET, C.SO_RCVBUF, &small, 4)
	slow_h := cp_reg_get(slow_idx)
	payload := []u8{len: 200, init: `x`}
	c := unsafe { cp }
	mut posts := 0
	for posts < 200_000 && stdatomic.load_i64(&c.closed) == 0 {
		r := slow_h.post_bytes(1, payload)
		if r == .full {
			time.sleep(100 * time.microsecond)
			continue
		}
		assert r == .ok
		posts++
	}
	assert cp_until(&c.closed, 1, 5000) == 1, 'the slow subscriber was not closed after ${posts} posts'
	fast_h := cp_reg_get(fast_idx)
	// The last posts to the closed one may still fill the mailbox: the worker
	// drops each as it gets to it.
	mut r := fast_h.post_bytes(1, 'still here'.bytes())
	for _ in 0 .. 3000 {
		if r != .full {
			break
		}
		time.sleep(time.millisecond)
		r = fast_h.post_bytes(1, 'still here'.bytes())
	}
	assert r == .ok
	assert fast.until('push:still here\n', 3000), 'the healthy subscriber stopped receiving'
}

// A wake fn's .close whose last bytes cannot all be sent at once: they still
// go out, then the connection closes, and no client byte reaches the
// ConnHandler in between.
fn check_push_close_with_a_parked_flush(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 1024, 8 * 1024 * 1024))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub?small')!
	defer {
		a.close()
	}
	handle := cp_reg_get(idx)
	payload := []u8{len: 200, init: `y`}
	for _ in 0 .. 2000 {
		for handle.post_bytes(1, payload) == .full {
			time.sleep(100 * time.microsecond)
		}
	}
	for handle.post_wake(cp_tag_bye) == .full {
		time.sleep(100 * time.microsecond)
	}
	time.sleep(100 * time.millisecond) // the bye is appended; its flush is parked
	a.send('late\n')!
	assert a.eof(10_000), 'the connection did not close'
	got := a.acc.bytestr()
	assert got.count('push:') == 2000, 'pushes lost before the close: ${got.count('push:')}'
	assert got.ends_with('bye\n'), 'the closing bytes were cut: ...${got#[-40..]}'
	assert !got.contains('echo:late'), 'a client byte reached the ConnHandler while closing'
}

// wake_after with default Limits: the timer fires .timeout (and the wake fn
// re-arms it), and a peer that never answers is reaped at the second one.
fn check_push_wake_after_liveness(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 0, 0))! // no mailbox: timers and .closed still work
	defer {
		h.stop()
	}
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	sw := time.new_stopwatch()
	a.send('wait 200\n')!
	assert a.until('armed\n', 2000)
	assert a.until('timeout\n', 2000)
	first := sw.elapsed().milliseconds()
	assert a.eof(3000), 'not reaped at the second timeout'
	total := sw.elapsed().milliseconds()
	assert a.acc.bytestr().count('timeout\n') == 2
	assert first >= 180 && first < 1500, 'first timeout after ${first} ms'
	assert total >= 380 && total < 3000, 'reaped after ${total} ms'
	c := unsafe { cp }
	assert cp_until(&c.closed, 1, 2000) == 1
}

// Server.drain(grace) with the mailbox on: subscribed connections get
// .shutdown (here: say it and close), and they do not hold the drain.
fn check_push_shutdown_says_goodbye(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 2, 64, 0))!
	defer {
		h.stop()
	}
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	mut b, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		b.close()
	}
	sw := time.new_stopwatch()
	h.server_ref().drain(5000)
	waited := sw.elapsed().milliseconds()
	assert waited < 2000, 'subscribed connections held drain(5000) for ${waited} ms'
	assert a.until('shutdown\n', 2000) && a.eof(2000)
	assert b.until('shutdown\n', 2000) && b.eof(2000)
	c := unsafe { cp }
	assert cp_until(&c.closed, 2, 2000) == 2
}

// The same with the mailbox off: .shutdown does not need posts. The worker's
// first subscription armed its signal. Before, nothing told the worker, and
// both connections stayed open after drain() returned.
fn check_push_shutdown_says_goodbye_without_mailbox(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 2, 0, 0))!
	defer {
		h.stop()
	}
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	mut b, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		b.close()
	}
	sw := time.new_stopwatch()
	h.server_ref().drain(5000)
	waited := sw.elapsed().milliseconds()
	assert waited < 2000, 'subscribed connections held drain(5000) for ${waited} ms'
	assert a.until('shutdown\n', 2000) && a.eof(2000), 'no .shutdown with the mailbox off: ${a.acc.bytestr()}'
	assert b.until('shutdown\n', 2000) && b.eof(2000), 'no .shutdown with the mailbox off: ${b.acc.bytestr()}'
	c := unsafe { cp }
	assert cp_until(&c.closed, 2, 2000) == 2
}

// A subscriber that stopped reading, with pushes still waiting to go out
// (under the watermark), does not hold drain() either: the drain waits for
// responses, and a stream has no end to wait for (#422). Its connection goes
// on: once it reads again it gets every push, and the goodbye after them. Nor
// does it once its client
//   'speaks': it sent something nothing answers (part of a line; a pong);
//   'half-closes': it sends no more (the server then closes, with no goodbye);
//   'was answered': its answers waited ahead of the pushes, and it read those.
fn check_push_shutdown_leaves_a_stalled_subscriber(backend server.IOBackend, client string) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 1024, 8 * 1024 * 1024))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub?small')!
	defer {
		a.close()
	}
	small := 16 * 1024 // set, it does not grow as the client reads
	C.setsockopt(a.fd, C.SOL_SOCKET, C.SO_RCVBUF, &small, 4)
	srv := h.server_ref()
	if client == 'was answered' {
		assert testkit.fd_write_all(a.fd, cp_line.repeat(500).bytes(), 5000)
		// All of them, or a push goes out ahead of the last answers, which then
		// wait behind it, and rightly count.
		assert cp_until(&unsafe { cp }.echoes, 500, 5000) == 500
		assert cp_until_is(&srv.inflight[0].n, 1, 2000) == 1
	}
	cp_fill(srv, cp_reg_get(idx), 1000)
	match client {
		'speaks' { a.send('x')! }
		'half-closes' { C.shutdown(a.fd, C.SHUT_WR) }
		'was answered' {
			assert a.take(500 * ('echo:'.len + cp_line.len), 5000)
		}
		else {}
	}
	time.sleep(100 * time.millisecond) // the worker has seen it
	held := cp_until_is(&srv.inflight[0].n, 0, 2000)
	assert held == 0, '${client}: a subscriber that stopped reading holds ${held} in-flight count(s)'
	waited := cp_shutdown_ms(srv, 5000)
	assert waited < 2000, '${client}: a subscriber that stopped reading held drain(5000) for ${waited} ms'
	assert a.eof(10_000), '${client}: the connection did not close'
	got := a.acc.bytestr()
	assert got.count('push:') == 1000, '${client}: pushes lost before the close: ${got.count('push:')}'
	assert got.ends_with('shutdown\n') || client == 'half-closes', '${client}: the goodbye was cut: ...${got#[-40..]}'
	left := cp_until_is(&srv.inflight[0].n, 0, 2000)
	assert left == 0, '${client}: the stalled subscriber left ${left} in-flight count(s)'
	c := unsafe { cp }
	assert cp_until(&c.closed, 1, 5000) == 1
}

// The same with `pushes` that are larger than the sockets, one going out and the
// others behind it, once the connection has run code that answers nothing:
//   'speaks' (part of a line) and 'half-closes', as above;
//   'closes': its ConnHandler ends the connection;
//   'parked and half-closes': the ConnHandler waits, and then its client leaves.
fn check_push_unread_pushes_are_no_response(backend server.IOBackend, client string) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 64, 8 * 1024 * 1024))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub?small')!
	defer {
		a.close()
	}
	srv := h.server_ref()
	c := unsafe { cp }
	if client == 'parked and half-closes' {
		a.send('park\n')!
		for _ in 0 .. 2000 {
			if stdatomic.load_i64(&c.park_w) >= 0 {
				break
			}
			time.sleep(time.millisecond)
		}
	}
	handle := cp_reg_get(idx)
	for n in 1 .. 4 {
		assert handle.post_wake(cp_tag_big + 300_000) == .ok
		time.sleep(20 * time.millisecond)
		assert srv.push_stats().delivered == n
	}
	match client {
		'speaks' { a.send('abc')! }
		'closes' { a.send('close\n')! }
		else { C.shutdown(a.fd, C.SHUT_WR) }
	}
	time.sleep(50 * time.millisecond)
	waited := cp_shutdown_ms(srv, 3000)
	assert waited < 1500, '${client}: pushes nobody reads held drain(3000) for ${waited} ms'
	assert a.eof(10_000)
	want := if client == 'speaks' { 900_000 + 'shutdown\n'.len } else { 900_000 }
	assert a.acc.len == want, '${client}: ${a.acc.len} of ${want} bytes came before the close'
	assert cp_until(&c.closed, 1, 2000) == 1
	cp_close_park()
}

// A connection that answered piece by piece over HTTP/1.1 upgrades: what it owed
// by then is over, and the pushes behind it are still no response.
fn check_push_after_a_response_in_parts(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 64, 8 * 1024 * 1024))!
	defer {
		h.stop()
	}
	mut a := cp_dial(h.port(), 'GET /parts HTTP/1.1\r\nHost: x\r\n\r\n')!
	defer {
		a.close()
	}
	mut c := unsafe { cp }
	for _ in 0 .. 2000 {
		if stdatomic.load_i64(&c.park_w) >= 0 {
			break
		}
		time.sleep(time.millisecond)
	}
	w := int(stdatomic.load_i64(&c.park_w))
	C.vanilla_write(w, c'2', 1)
	assert cp_until(&c.park_runs, 1, 2000) == 1
	C.vanilla_write(w, c'3', 1)
	assert cp_until(&c.park_runs, 2, 2000) == 2
	head := 'HTTP/1.1 200 OK\r\nContent-Length: 6291457\r\n\r\n'
	assert a.take(head.len + 2 * cp_part + 1, 10_000)
	assert a.acc[head.len + cp_part - 1..head.len + cp_part + 1].bytestr() == '12'
	assert a.acc[a.acc.len - 2..].bytestr() == '23'
	small := 16 * 1024 // it had grown with what the client read
	C.setsockopt(a.fd, C.SOL_SOCKET, C.SO_RCVBUF, &small, 4)
	idx := cp_reg_next()
	a.send('GET /quiet-sub HTTP/1.1\r\nHost: x\r\n\r\n')!
	for _ in 0 .. 2000 {
		if cp_reg_next() > idx {
			break
		}
		time.sleep(time.millisecond)
	}
	assert cp_reg_get(idx).post_wake(cp_tag_big + 7_000_000) == .ok
	srv := h.server_ref()
	for srv.push_stats().delivered == 0 {
		time.sleep(time.millisecond)
	}
	time.sleep(20 * time.millisecond) // it is written, and what it holds counted
	held := cp_until_is(&srv.inflight[0].n, 0, 2000)
	assert held == 0, 'a push that nobody reads holds ${held} in-flight count(s)'
	cp_close_park()
}

// Pushes that go over the watermark at once, or in one burst, and then none: the
// connection is cut all the same, and what waited for it is not kept.
fn check_push_watermark_without_another_push(backend server.IOBackend, posts int, size int) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 2048, 0))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub?small')!
	defer {
		a.close()
	}
	handle := cp_reg_get(idx)
	for _ in 0 .. posts {
		assert handle.post_wake(cp_tag_big + u64(size)) == .ok
	}
	c := unsafe { cp }
	assert cp_until(&c.closed, 1, 3000) == 1, '${posts} pushes of ${size} bytes nobody reads, and the connection is open'
}

// The watermark is about what waits when a push is made. An answer that the client
// asked for after its pushes, and gets with them once the worker has the time, is
// no reason to cut a client that reads, however many the pushes are, and though
// another connection's go over the watermark before them.
fn check_push_watermark_spares_a_later_answer(backend server.IOBackend, size int, posts int, last int, other_first bool) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 16, if size < 500_000 { 64 * 1024 } else { 0 }))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	mut other, other_idx, _ := cp_sub(h.port(), '/sub')!
	defer {
		other.close()
	}
	handle := cp_reg_get(idx)
	first := if other_first { cp_reg_get(other_idx) } else { handle }
	other.send('stall 250\n')! // the pushes and the request reach the worker together
	time.sleep(100 * time.millisecond)
	for _ in 0 .. posts {
		assert first.post_wake(cp_tag_big + u64(size)) == .ok
	}
	if last > 0 {
		assert handle.post_wake(cp_tag_big + u64(last)) == .ok
	}
	a.send('fill 7000000\n')!
	time.sleep(500 * time.millisecond)
	want := 7_000_000 + last + if other_first { 0 } else { posts * size }
	assert a.take(want, 10_000), 'cut after ${a.acc.len} of ${want} bytes (${posts} * ${size} + ${last}, ${other_first})'
}

// A client that has just made room in its socket is not cut by the next push, with
// many other connections busy: what the socket took is known all the same.
fn check_push_watermark_among_many(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 16, 0))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub')!
	handle := cp_reg_get(idx) // the others take its place there
	mut stall, _, _ := cp_sub(h.port(), '/sub')!
	mut stall2, _, _ := cp_sub(h.port(), '/sub')!
	mut others := []CpClient{}
	defer {
		a.close()
		stall.close()
		stall2.close()
		for mut o in others {
			o.close()
		}
	}
	for _ in 0 .. 200 {
		o, _, _ := cp_sub(h.port(), '/sub')!
		others << o
	}
	fill := 4_700_000
	a.send('fill ${fill}\n')! // more than the sockets hold
	time.sleep(100 * time.millisecond)
	sw := time.new_stopwatch()
	stall.send('stall 250\n')!
	time.sleep(50 * time.millisecond)
	stall2.send('stall 250\n')! // what comes from here on is behind it
	for mut o in others {
		o.send('ping\n')!
	}
	held := 4_000_000 // about all that the sockets hold
	assert a.take(held, 5000)
	cp_at(sw, 350) // the second one runs
	assert handle.post_wake(cp_tag_big + 600_000) == .ok
	want := fill + 600_000
	assert a.take(want - held, 10_000), 'cut after ${a.acc.len} of ${want} bytes'
	for mut o in others {
		assert o.until('pong\n', 5000)
	}
}

// drain() and shutdown() tell every subscriber, also when the worker is held
// until after the grace.
fn check_push_shutdown_tells_all(backend server.IOBackend, grace_ms int, held bool) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 64, 0))!
	defer {
		h.stop()
	}
	mut subs := []CpClient{}
	defer {
		for mut a in subs {
			a.close()
		}
	}
	for _ in 0 .. 30 {
		a, _, _ := cp_sub(h.port(), '/sub')!
		subs << a
	}
	if held {
		subs[0].send('stall 400\n')!
		time.sleep(50 * time.millisecond)
	}
	h.server_ref().shutdown(grace_ms)
	c := unsafe { cp }
	assert cp_until(&c.closed, 30, 3000) == 30
	told := stdatomic.load_i64(&c.shutdowns)
	assert told == 30, '${told} of 30 subscribers got .shutdown (grace ${grace_ms} ms, worker held: ${held})'
}

// What a subscriber's ConnHandler answered it is a response like any other (an
// HTTP/2 connection subscribes for its goodbye, and serves requests): the drain
// waits until its client, which starts to read 500 ms late, has all of it. So
// it does for an answer behind `pushes` messages, which alone would not hold it.
fn check_push_shutdown_waits_for_a_subscribers_answers(backend server.IOBackend, pushes int, answers int) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 1024, 8 * 1024 * 1024))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub?small')!
	defer {
		a.close()
	}
	srv := h.server_ref()
	cp_fill(srv, cp_reg_get(idx), pushes)
	assert testkit.fd_write_all(a.fd, cp_line.repeat(answers).bytes(), 5000)
	counted := cp_until_is(&srv.inflight[0].n, 1, 2000)
	assert cp_until(&unsafe { cp }.echoes, answers, 5000) == answers
	drain := spawn cp_shutdown_ms(srv, 5000)
	time.sleep(500 * time.millisecond)
	ended := a.eof(10_000)
	waited := drain.wait()
	got := a.acc.bytestr()
	assert got.count('push:') == pushes && got.count('echo:') == answers
		&& got.ends_with('shutdown\n'), '${got.count('push:')} of ${pushes} pushes, ${got.count('echo:')} of ${answers} answers, then ...${got#[-40..]}'
	assert waited >= 250, 'drain(5000) returned after ${waited} ms with answers still going out'
	assert ended && waited < 4500, 'drain(5000) waited ${waited} ms: the answers kept their count after they were sent'
	assert counted == 1, 'answers still going out must count as in flight, the sum was ${counted}'
	left := cp_until_is(&srv.inflight[0].n, 0, 2000)
	assert left == 0, '${left} in-flight count(s) leaked'
	c := unsafe { cp }
	assert cp_until(&c.closed, 1, 2000) == 1
}

// cp_fill posts n messages of 200 bytes to a subscriber that is not reading and
// returns once its wake fn has written them all: what the sockets do not hold
// waits in its write buffer.
fn cp_fill(srv &server.Server, handle core.ConnHandle, n int) {
	payload := []u8{len: 200, init: `z`}
	for _ in 0 .. n {
		for handle.post_bytes(1, payload) == .full {
			time.sleep(100 * time.microsecond)
		}
	}
	for _ in 0 .. 3000 {
		if srv.push_stats().delivered == n {
			return
		}
		time.sleep(time.millisecond)
	}
}

// cp_shutdown_ms calls drain(grace_ms) and returns how long it blocked.
fn cp_shutdown_ms(srv &server.Server, grace_ms int) i64 {
	sw := time.new_stopwatch()
	srv.drain(grace_ms)
	return sw.elapsed().milliseconds()
}

// cp_shutdown_then_sub calls drain(grace_ms), then has x ask to subscribe.
fn cp_shutdown_then_sub(mut h vtest.Harness, mut x CpClient, grace_ms int) ! {
	h.server_ref().drain(grace_ms)
	x.send('GET /sub HTTP/1.1\r\nHost: x\r\n\r\n')!
}

// A connection that subscribes after drain() was called, on a worker where
// nothing had subscribed (so shutdown found nothing to signal there), still
// gets .shutdown: the worker's late arm wakes itself.
fn check_push_subscribe_after_shutdown_gets_shutdown(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 0, 0))!
	defer {
		h.stop()
	}
	// Accepted before the listener goes: an HTTP/1.1 connection, not subscribed.
	mut x := cp_dial(h.port(), 'GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
	defer {
		x.close()
	}
	assert x.until('\r\n\r\nok', 2000)
	x.acc.clear()
	cp_shutdown_then_sub(mut h, mut x, 0)!
	assert x.until('\r\n\r\nsub ', 2000), x.acc.bytestr()
	assert x.until('shutdown\n', 2000) && x.eof(2000), 'a late subscription missed .shutdown: ${x.acc.bytestr()}'
	c := unsafe { cp }
	assert cp_until(&c.closed, 1, 2000) == 1
}

// A connection that subscribes after its worker has already delivered
// .shutdown (an upgrade on a keep-alive connection during the drain) gets
// .shutdown too, at once, mailbox on or off. Before, it stayed open:
// nothing told it the server was going.
fn check_push_subscribe_after_delivery_gets_shutdown(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	for slots in [0, 64] {
		cp_reset()
		mut h := vtest.start(cp_config(backend, 1, slots, 0))!
		defer {
			h.stop()
		}
		mut a, _, _ := cp_sub(h.port(), '/sub')!
		defer {
			a.close()
		}
		// Accepted before the listener goes: an HTTP/1.1 connection, not subscribed.
		mut x := cp_dial(h.port(), 'GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
		defer {
			x.close()
		}
		assert x.until('\r\n\r\nok', 2000)
		x.acc.clear()
		// drain(2000) returns once the worker delivered .shutdown to A.
		cp_shutdown_then_sub(mut h, mut x, 2000)!
		assert a.until('shutdown\n', 2000) && a.eof(2000)
		assert x.until('\r\n\r\nsub ', 2000), x.acc.bytestr()
		assert x.until('shutdown\n', 2000) && x.eof(2000), 'a subscription after the delivery missed .shutdown (slots ${slots}): ${x.acc.bytestr()}'
		c := unsafe { cp }
		assert cp_until(&c.closed, 2, 2000) == 2
	}
}

// drain(grace) on a server that never ran (or a worker with nothing
// subscribed) has no goodbyes to wait for: it returns at once, mailbox on or
// off. Before, a mailbox held one in-flight count per worker that no worker
// would ever give back, so it waited out the whole grace.
fn check_shutdown_of_a_server_that_never_ran(backend server.IOBackend) ! {
	for slots in [0, 64] {
		mut srv := server.new_server(server.ServerConfig{
			...cp_config(backend, 2, slots, 0)
			port: 0
		})!
		sw := time.new_stopwatch()
		srv.drain(3000)
		waited := sw.elapsed().milliseconds()
		assert waited < 1000, 'drain(3000) of a server that never ran took ${waited} ms (slots ${slots})'
	}
}

// Repro C inverted: a taken-over connection parked on a watch that never
// fires, whose client sends a frame and then its FIN. The connection closes at
// once (it no longer waits for the watch), its watch fd is torn down, the
// continuation never runs, the frame before the FIN is dropped (the
// frame-before-FIN policy: read_while_parked), and its subscription gets
// .closed. Before, only a 1-byte peek looked at a parked connection: it saw
// the frame, never the FIN.
fn check_parked_takeover_sees_fin_behind_a_frame(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	defer {
		cp_close_park()
	}
	mut h := vtest.start(cp_config(backend, 1, 0, 0))!
	defer {
		h.stop()
	}
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	a.send('park\n')!
	time.sleep(50 * time.millisecond) // parked
	a.send('late\n')!
	time.sleep(50 * time.millisecond) // the frame is in, unprocessed
	C.shutdown(a.fd, C.SHUT_WR) // FIN behind it
	sw := time.new_stopwatch()
	assert a.eof(3000), 'a parked connection whose peer left was not closed'
	assert sw.elapsed().milliseconds() < 1000
	assert !a.acc.bytestr().contains('echo:late'), 'a frame reached the ConnHandler while parked'
	assert !a.acc.bytestr().contains('resumed')
	c := unsafe { cp }
	assert cp_until(&c.closed, 1, 2000) == 1
	assert stdatomic.load_i64(&c.park_runs) == 0, 'the continuation of a closed park ran'
	// The watch was torn down with the connection: the runtime closed the
	// pipe's read end (a request-owned watch_fd), so a write finds no reader.
	one := u8(1)
	wrote := C.vanilla_write(int(stdatomic.load_i64(&c.park_w)), &one, 1)
	assert wrote < 0 && C.errno == C.EPIPE, 'the parked watch fd is still open'
}

// The client of a parked, taken-over connection half-closes while pushes still
// wait to go out to it: it gets all of them, then the close, and the
// continuation never runs. The FIN comes on an event of its own, or with
// `one_event` on the one that brings the frame that parks (#429).
fn check_parked_takeover_fin_sends_what_is_owed(backend server.IOBackend, one_event bool) ! {
	$if tinyc {
		return
	}
	cp_reset()
	defer {
		cp_close_park()
	}
	mut h := vtest.start(cp_config(backend, 1, 1024, 8 * 1024 * 1024))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub?small')!
	defer {
		a.close()
	}
	cp_fill(h.server_ref(), cp_reg_get(idx), 2000)
	if one_event {
		mut busy := cp_dial(h.port(), 'GET /busy HTTP/1.1\r\nHost: x\r\n\r\n')!
		time.sleep(50 * time.millisecond) // the worker is in /busy
		a.send('park\n')!
		C.shutdown(a.fd, C.SHUT_WR)
		assert busy.until('busy', 3000)
		busy.close()
	} else {
		a.send('park\n')!
		time.sleep(50 * time.millisecond) // parked
		C.shutdown(a.fd, C.SHUT_WR)
	}
	time.sleep(300 * time.millisecond) // the FIN has ended the park
	c := unsafe { cp }
	one := u8(1)
	wrote := C.vanilla_write(int(stdatomic.load_i64(&c.park_w)), &one, 1)
	assert wrote < 0 && C.errno == C.EPIPE, 'the parked watch outlived its client'
	assert a.eof(10_000), 'the connection did not close'
	got := a.acc.bytestr()
	assert got.count('push:') == 2000, '${got.count('push:')} of 2000 pushes'
	assert cp_until(&c.closed, 1, 2000) == 1
	assert stdatomic.load_i64(&c.park_runs) == 0, 'the continuation of a closed park ran'
}

// The frame that parks has frames behind it that nobody has read yet, and the
// FIN comes with them all. What was answered before the park goes out whole: a
// close with bytes unread in the socket would reset the connection, and drop
// what the client has not taken yet.
fn check_parked_takeover_fin_with_frames_unread(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	defer {
		cp_close_park()
	}
	mut h := vtest.start(cp_config(backend, 1, 1024, 8 * 1024 * 1024))!
	defer {
		h.stop()
	}
	mut a, _, _ := cp_sub(h.port(), '/sub?small')!
	defer {
		a.close()
	}
	small := i32(4096) // most of the answers wait on the server's side
	C.setsockopt(a.fd, C.SOL_SOCKET, C.SO_RCVBUF, &small, 4)
	answers := 8_000 // more than the client takes, less than fills the server's socket
	mut busy := cp_dial(h.port(), 'GET /busy HTTP/1.1\r\nHost: x\r\n\r\n')!
	time.sleep(50 * time.millisecond) // the worker is in /busy
	a.send('x\n'.repeat(answers) + 'park\n' + 'y\n'.repeat(10_000))!
	C.shutdown(a.fd, C.SHUT_WR)
	assert busy.until('busy', 3000)
	busy.close()
	time.sleep(50 * time.millisecond)
	assert a.eof(10_000), 'the connection did not close'
	got := a.acc.bytestr()
	assert got.count('echo:x') == answers, '${got.count('echo:x')} of ${answers} answers'
	c := unsafe { cp }
	assert cp_until(&c.closed, 1, 2000) == 1
	assert stdatomic.load_i64(&c.park_runs) == 0, 'the continuation of a closed park ran'
}

// While parked the connection keeps taking its client's bytes into its
// buffer, and its ConnHandler gets them, in order, once the park ends.
fn check_parked_takeover_buffers_frames_for_the_resume(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	defer {
		cp_close_park()
	}
	mut h := vtest.start(cp_config(backend, 1, 0, 0))!
	defer {
		h.stop()
	}
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	a.send('park\n')!
	time.sleep(50 * time.millisecond)
	a.send('one\ntwo\n')!
	assert !a.until('echo:', 200), 'the ConnHandler ran while parked: ${a.acc.bytestr()}'
	// End the park: its fd becomes readable.
	c := unsafe { cp }
	one := u8(1)
	C.vanilla_write(int(stdatomic.load_i64(&c.park_w)), &one, 1)
	assert a.until('resumed\necho:one\necho:two\n', 2000), a.acc.bytestr()
}

// wake_after again before the timer fired replaces it, and wake_after(0)
// cancels it: one timer per subscription, and only its last arming reports.
fn check_push_wake_after_rearm_and_cancel(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 0, 0))!
	defer {
		h.stop()
	}
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	a.send('wait 150\n')!
	assert a.until('armed\n', 2000)
	a.acc.clear()
	a.send('wait 0\n')!
	assert a.until('armed\n', 2000), 'wake_after(0) reports false on a subscribed connection'
	assert !a.until('timeout', 500), 'a cancelled timer fired: ${a.acc.bytestr()}'
	// A long timer, then a short one in its place: the short one reports, and
	// the wake fn re-arms it (wait_ms is the last, 100), so the second comes
	// 100 ms later and reaps the connection, long before the first deadline.
	a.acc.clear()
	sw := time.new_stopwatch()
	a.send('wait 3000\nwait 100\n')!
	assert a.until('timeout\n', 2000), a.acc.bytestr()
	first := sw.elapsed().milliseconds()
	assert first >= 90 && first < 1500, 'the replaced timer fired after ${first} ms'
	assert a.eof(2000), 'not reaped at the second timeout'
	total := sw.elapsed().milliseconds()
	assert a.acc.bytestr().count('timeout\n') == 2
	assert total >= 190 && total < 2500, 'reaped after ${total} ms: the replaced deadline was kept'
}

// A timer that expires while its worker is busy, after a frame that re-arms
// it arrived: the worker finds both at once, the frame first. The frame moves
// the deadline, so the expiry it then meets is the old arming's and must not
// run the wake fn.
fn check_push_rearm_beats_an_expiry_in_the_same_batch(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 0, 0))!
	defer {
		h.stop()
	}
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	mut b, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		b.close()
	}
	// Long enough for a slow machine to send the next two lines before it expires.
	a.send('wait 400\n')!
	assert a.until('armed\n', 2000)
	a.acc.clear()
	b.send('stall 800\n')! // the worker is held past the timer's deadline
	time.sleep(20 * time.millisecond)
	a.send('wait 3000\n')! // arrives before the timer expires; served after
	assert b.until('stalled\n', 2000)
	assert a.until('armed\n', 2000), a.acc.bytestr()
	assert !a.until('timeout', 500), 'an expiry read before the timer was re-armed ran the wake fn'
	c := unsafe { cp }
	assert stdatomic.load_i64(&c.timeouts) == 0
}

// A connection that closes with its timer armed takes the timer with it: the
// subscribed connection that gets its fd number next, and arms a longer timer
// of its own, gets its own .timeout at its own time, not the closed one's.
fn check_push_timer_dies_with_its_connection(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	testkit.one_cpu()
	defer {
		testkit.all_cpus()
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 0, 0))!
	defer {
		h.stop()
	}
	c := unsafe { cp }
	mut reused := false
	for round in 0 .. 4 {
		mut a, a_idx, _ := cp_sub(h.port(), '/sub')!
		a_fd := cp_reg_get(a_idx).fd
		a.send('wait 150\n')!
		assert a.until('armed\n', 2000)
		a.close()
		assert cp_until(&c.closed, 2 * round + 1, 3000) == 2 * round + 1
		testkit.next_accept_gets(a_fd)
		mut b, b_idx, _ := cp_sub(h.port(), '/sub')!
		reused = reused || cp_reg_get(b_idx).fd == a_fd
		sw := time.new_stopwatch()
		b.send('wait 600\n')!
		assert b.until('armed\n', 2000)
		// a's timer was due 150 ms after it was armed: inside this window.
		assert !b.until('timeout', 400), 'a closed connection timer reached the next one on its fd: ${b.acc.bytestr()}'
		assert b.until('timeout\n', 2000), b.acc.bytestr()
		own := sw.elapsed().milliseconds()
		assert own >= 550, 'the timer of this connection fired after ${own} ms'
		b.close()
		assert cp_until(&c.closed, 2 * round + 2, 3000) == 2 * round + 2
		if reused {
			break
		}
	}
	assert reused, 'no connection got the fd number of the one before it: nothing was checked'
}

// A wake fn's .close on a connection that is parked on a watch: the park
// ends with it. What the wake fn appended goes out, the connection closes,
// the request-owned watch fd is closed, and its continuation never runs.
fn check_push_close_while_parked(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	defer {
		cp_close_park()
	}
	mut h := vtest.start(cp_config(backend, 1, 64, 0))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	a.send('park\n')!
	time.sleep(50 * time.millisecond) // parked
	// A post still reaches a parked connection's wake fn.
	assert cp_reg_get(idx).post_wake(5) == .ok
	assert a.until('wake:5\n', 2000), a.acc.bytestr()
	assert cp_reg_get(idx).post_wake(cp_tag_bye) == .ok
	assert a.until('bye\n', 2000) && a.eof(2000), 'a .close from a wake fn left a parked connection open: ${a.acc.bytestr()}'
	c := unsafe { cp }
	assert cp_until(&c.closed, 1, 2000) == 1
	assert stdatomic.load_i64(&c.park_runs) == 0, 'the continuation of a closed park ran'
	one := u8(1)
	wrote := C.vanilla_write(int(stdatomic.load_i64(&c.park_w)), &one, 1)
	assert wrote < 0 && C.errno == C.EPIPE, 'the parked watch fd is still open'
	// The in-flight count the park held is given back: shutdown has nothing to wait for.
	sw := time.new_stopwatch()
	h.server_ref().drain(3000)
	assert sw.elapsed().milliseconds() < 1000, 'a closed park still holds the drain'
}

// A wake fn that closes the fd its connection is parked on and arms a
// background watch on the number (another file's by then) closes its own
// connection (cp_swap). The connection is closed once: its bytes reach nobody,
// the count of open connections is right, .closed runs once, and the next
// client, whose connection takes the closed one's state, gets its own response
// and nothing else, also after a .close. The background watch works.
fn check_push_wake_fn_closes_its_own_connection(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	testkit.one_cpu() // the numbers it frees are taken again
	defer {
		testkit.all_cpus()
	}
	for tag in [cp_tag_swap, cp_tag_swap_bye, cp_tag_swap_own] {
		if '${backend}' == 'io_uring' && tag == cp_tag_swap_own {
			continue // it closes the connection once the wake fn has returned: the number is not free
		}
		cp_reset()
		mut h := vtest.start(cp_config(backend, 1, 64, 0))!
		defer {
			h.stop()
			cp_close_park()
		}
		mut c := unsafe { cp }
		mut a, idx, _ := cp_sub(h.port(), '/sub')!
		a.send('park\n')!
		assert cp_until(&c.park_r, 0, 2000) >= 0
		time.sleep(50 * time.millisecond) // parked
		assert cp_reg_get(idx).post_wake(tag) == .ok
		assert a.eof(3000), '${backend}, ${tag}: the connection whose fd was given up is still open'
		assert a.acc.len == 0, '${backend}, ${tag}: ${a.acc.bytestr()}'
		a.close()
		assert cp_until(&c.closed, 1, 3000) == 1
		assert cp_until(&c.swap_w, 0, 2000) >= 0
		open := cp_conns_until(mut h, 0, 500)
		assert open == 0, '${backend}, ${tag}: ${open} open connection(s) counted, with none open'
		two := (cp_ok_head + '2\r\n\r\nok').repeat(2)
		next := cp_two_ok(h.port())!
		assert next == two, '${backend}, ${tag}: the next client got ${next}'
		one := u8(1)
		if tag == cp_tag_swap_own {
			// The number's new file is nobody's: what happens on it reaches no
			// continuation, and the worker neither reads nor closes it.
			w := int(stdatomic.load_i64(&c.own_w))
			assert C.vanilla_write(w, &one, 1) == 1
			time.sleep(50 * time.millisecond)
			assert C.vanilla_write(w, &one, 1) == 1, '${backend}: the worker closed a file that is not a connection'
			C.close(w)
			// The read end stays open to the end of the process: closed here, it
			// would race the worker taking it out of its epoll set (-race).
		} else {
			w := int(stdatomic.load_i64(&c.swap_w))
			assert C.vanilla_write(w, &one, 1) == 1
			assert cp_until(&c.swap_runs, 1, 2000) == 1, '${backend}, ${tag}: the background watch is dead'
			C.close(w)
		}
		assert cp_conns_until(mut h, 0, 1000) == 0
		assert stdatomic.load_i64(&c.closed) == 1
		assert stdatomic.load_i64(&c.park_runs) == 0, '${backend}, ${tag}: the continuation of a closed connection ran'
	}
}

// A wake fn that watches the fd its connection is parked on and then another
// one leaves it parked on nothing: the second watch ends the first, and a wake
// fn does not park on the second. Nothing would resume the connection, so it
// closes, after what the wake fn appended; both watched fds are closed with it.
fn check_push_wake_fn_leaves_no_park(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	defer {
		cp_close_park()
	}
	mut h := vtest.start(cp_config(backend, 1, 64, 0))!
	defer {
		h.stop()
	}
	c := unsafe { cp }
	mut a, idx, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	a.send('park\n')!
	assert cp_until(&c.park_r, 0, 2000) >= 0
	time.sleep(50 * time.millisecond) // parked
	assert cp_reg_get(idx).post_wake(cp_tag_two) == .ok
	assert a.eof(3000), '${backend}: a connection parked on nothing is still open: ${a.acc.bytestr()}'
	assert a.acc.bytestr() == 'two\n', '${backend}: ${a.acc.bytestr()}'
	assert cp_until(&c.closed, 1, 3000) == 1
	assert cp_conns_until(mut h, 0, 1000) == 0
	one := u8(1)
	for w in [&c.park_w, &c.swap_w] {
		wrote := C.vanilla_write(int(stdatomic.load_i64(w)), &one, 1)
		assert wrote < 0 && C.errno == C.EPIPE, '${backend}: a watched fd of the closed connection is still open'
	}
	C.close(int(stdatomic.load_i64(&c.swap_w)))
	assert stdatomic.load_i64(&c.park_runs) == 0, '${backend}: the continuation of a closed connection ran'
}

// cp_two_ok asks GET / twice on a fresh connection and returns what came
// back, with whatever followed the two answers.
fn cp_two_ok(port int) !string {
	mut c := cp_dial(port, 'GET / HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n')!
	c.until('ok' + cp_ok_head + '2\r\n\r\nok', 3000)
	c.until(cp_file_data, 150) // what a leaked region would add
	c.close()
	return c.acc.bytestr()
}

// A wake fn cannot hand a file off: nothing takes the worker's
// core.queue_file slot after it (the worker takes it after a core.Handler
// call), so the region would follow the next response that worker writes,
// another client's. queue_file must refuse, for a post and for .closed, and
// the next requests on the worker (there is one) get their own bytes only.
fn check_push_wake_fn_cannot_queue_a_file(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	path := os.join_path(os.temp_dir(), 'vanilla_cp_file_${os.getpid()}.txt')
	os.write_file(path, cp_file_data)!
	mut f := os.open(path)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut c := unsafe { cp }
	stdatomic.store_i64(&c.file_fd, f.fd)
	mut h := vtest.start(cp_config(backend, 1, 64, 0))!
	defer {
		h.stop()
	}
	two := (cp_ok_head + '2\r\n\r\nok').repeat(2)
	mut a, idx, _ := cp_sub(h.port(), '/sub')!
	assert cp_reg_get(idx).post_wake(cp_tag_file) == .ok
	assert a.until('tried\n', 3000), '${backend}: the post was not delivered'
	after_post := cp_two_ok(h.port())!
	assert after_post == two, '${backend}: a region queued by a wake fn (.posted) went out to another connection: ${after_post}'
	a.close()
	assert cp_until(&c.closed, 1, 3000) == 1
	after_closed := cp_two_ok(h.port())!
	assert after_closed == two, '${backend}: a region queued by a wake fn (.closed) went out to another connection: ${after_closed}'
	taken := stdatomic.load_i64(&c.file_taken)
	assert taken == 0, '${backend}: queue_file accepted ${taken} hand-off(s) from a wake fn'
	assert a.acc.bytestr() == 'tried\n', '${backend}: ${a.acc.bytestr()}'
}

// cp_region_len is the file region of check_push_while_a_file_is_going_out:
// well above its push watermark, and more than the two sockets hold.
const cp_region_len = 4 * 1024 * 1024
// The one ahead of the upgrade. On kqueue a request behind more than 1 MiB of
// file waits for all of it (check_upgrade_behind_a_large_file).
const cp_region_ahead_len = $if macos { 1000 * 1024 } $else { cp_region_len }

// cp_region_run sends `reqs`, whose last request subscribes on a connection
// that still owes a file region (reads nothing meanwhile, so the region
// waits for this client), posts to it, and then reads: `before`, the region,
// `between` and the subscription's line, whichever comes first on the wire,
// then the post and one more. The post must neither close the connection
// nor reach the client ahead of the file's last byte.
fn cp_region_run(backend server.IOBackend, port int, reqs string, sub_first bool, before string, region_len int) ! {
	mut c := unsafe { cp }
	stdatomic.store_i64(&c.file_len, region_len)
	idx := cp_reg_next()
	gone := stdatomic.load_i64(&c.closed)
	mut a := cp_dial(port, '')!
	small := 64 * 1024 // Linux: a few KiB would make 4 MiB take minutes
	C.setsockopt(a.fd, C.SOL_SOCKET, C.SO_RCVBUF, &small, 4)
	a.send(reqs)!
	for _ in 0 .. 3000 {
		if cp_reg_next() > idx {
			break
		}
		time.sleep(time.millisecond)
	}
	assert cp_reg_next() == idx + 1, '${backend}: no subscription'
	time.sleep(50 * time.millisecond) // the first flush is done: the rest waits for this client
	handle := cp_reg_get(idx)
	assert handle.post_bytes(1, 'during'.bytes()) == .ok
	time.sleep(200 * time.millisecond) // delivered, with the region still going out
	closed := stdatomic.load_i64(&c.closed)
	assert closed == gone, '${backend}: a post closed a connection whose file region was still going out'
	assert a.until('push:during\n', 15000), '${backend}: ${a.acc.len} bytes, and no post'
	assert handle.post_bytes(1, 'later'.bytes()) == .ok
	assert a.until('push:later\n', 3000), '${backend}: the subscription ended with the region'
	sub_line := cp_101 + 'sub ' + idx.str() + ' 0 y\n'
	region := 'f'.repeat(region_len)
	want := if sub_first { sub_line + region } else { before + region + sub_line }
	got := a.acc.bytestr()
	posts := 'push:during\npush:later\n'
	assert got.len == want.len + posts.len, '${backend}: ${got.len} bytes read, ${want.len + posts.len} expected'
	assert got.ends_with(posts), '${backend}: after the region: ${got#[-60..]}'
	assert got.starts_with(want), '${backend}: the region is not whole, or something is inside it'
	a.close()
	assert cp_until(&c.closed, gone + 1, 3000) == gone + 1
}

// A subscribed connection whose upgrade response hands a file region off
// larger than the push watermark: a post that arrives while the region is
// still going out is delivered behind it. The region is a response's body,
// not answers the subscriber fails to read, so it does not count against the
// watermark. The same with the region owed by a request pipelined ahead of
// the upgrade, but not on epoll, where the upgrade waits for that file (#338).
fn check_push_while_a_file_is_going_out(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	path := os.join_path(os.temp_dir(), 'vanilla_cp_region_${os.getpid()}.bin')
	os.write_file(path, 'f'.repeat(cp_region_len))!
	mut f := os.open(path)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut c := unsafe { cp }
	stdatomic.store_i64(&c.file_fd, f.fd)
	mut h := vtest.start(cp_config(backend, 1, 64, 64 * 1024))!
	defer {
		h.stop()
	}
	end := ' HTTP/1.1\r\nHost: x\r\n\r\n'
	cp_region_run(backend, h.port(), 'GET /sub?small-file' + end, true, '', cp_region_len)!
	$if linux {
		if backend == .epoll {
			idx := cp_reg_next()
			mut a := cp_dial(h.port(), 'GET /file' + end + 'GET /sub?small' + end)!
			time.sleep(200 * time.millisecond)
			assert cp_reg_next() == idx, 'subscribed ahead of the file'
			assert a.until('sub ' + idx.str() + ' 0 y\n', 15000), '${a.acc.len} bytes, and no subscription'
			want := cp_ok_head + cp_region_len.str() + '\r\n\r\n' + 'f'.repeat(cp_region_len) +
				cp_101 + 'sub ' + idx.str() + ' 0 y\n'
			assert a.acc.bytestr() == want, 'the region is not whole, or something is inside it'
			assert cp_reg_get(idx).post_bytes(1, 'after'.bytes()) == .ok
			assert a.until('push:after\n', 3000), 'no post'
			a.close()
			return
		}
	}
	cp_region_run(backend, h.port(), 'GET /file' + end + 'GET /sub?small' + end, false,
		cp_ok_head + cp_region_ahead_len.str() + '\r\n\r\n', cp_region_ahead_len)!
}

// An upgrade that waits for the file ahead of it: the connection is handed over
// once the file is out, with what its client sent behind the upgrade.
fn check_upgrade_behind_a_large_file(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	path := os.join_path(os.temp_dir(), 'vanilla_cp_wait_${os.getpid()}.bin')
	os.write_file(path, 'f'.repeat(cp_region_len))!
	mut f := os.open(path)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut c := unsafe { cp }
	stdatomic.store_i64(&c.file_fd, f.fd)
	stdatomic.store_i64(&c.file_len, cp_region_len)
	mut h := vtest.start(cp_config(backend, 1, 64, 64 * 1024))!
	defer {
		h.stop()
	}
	idx := cp_reg_next()
	mut a := cp_dial(h.port(), '')!
	small := 64 * 1024
	C.setsockopt(a.fd, C.SOL_SOCKET, C.SO_RCVBUF, &small, 4)
	end := ' HTTP/1.1\r\nHost: x\r\n\r\n'
	a.send('GET /file' + end + 'GET /sub?small' + end + 'ping\n')!
	time.sleep(200 * time.millisecond)
	assert cp_reg_next() == idx, '${backend}: the upgrade was answered with the file still owed'
	want := cp_ok_head + cp_region_len.str() + '\r\n\r\n' + 'f'.repeat(cp_region_len) + cp_101 +
		'sub ' + idx.str() + ' 0 y\n' + 'pong\n'
	assert a.until('pong\n', 15000), '${backend}: ${a.acc.len} bytes, and no answer to the ping'
	assert a.acc.bytestr() == want, '${backend}: ${a.acc.len} bytes, not the ${want.len} expected'
	assert cp_reg_get(idx).post_bytes(1, 'later'.bytes()) == .ok
	assert a.until('push:later\n', 3000), '${backend}: no post after it'
	a.close()
	assert cp_until(&c.closed, 1, 3000) == 1
}

// The unsupported paths: a plain EventLoop (unit tests) and an HTTP/1.1
// connection subscribe to nothing; the nil handle and a handle without a
// mailbox post nothing.
// wake_on_flush: one .flushed however often a call asked, after everything
// that call wrote, and none that nobody asked for.
fn check_push_flushed_once_per_ask(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 0, 0))!
	defer {
		h.stop()
	}
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	for _ in 0 .. 3 {
		a.acc.clear()
		a.send('flush\nping\n')!
		assert a.until('flushed\n', 2000), a.acc.bytestr()
		a.send('ping\nping\n')! // a stray .flushed would come before the pongs
		assert a.until('pong\npong\n', 2000), a.acc.bytestr()
		assert a.acc.bytestr() == 'asked\npong\nflushed\npong\npong\n'
	}
	c := unsafe { cp }
	assert stdatomic.load_i64(&c.flushes) == 3
	assert stdatomic.load_i64(&c.nested) == 0
}

// What is sent in pieces, one per .flushed, has no bound but its client's
// patience: 16 MiB, twice what a connection may have unsent, reach a client
// that first reads nothing. Meanwhile no wake comes, and the worker's other
// connections are served.
fn check_push_flushed_waits_for_the_client(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 0, 0))!
	defer {
		h.stop()
	}
	mut slow, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		slow.close()
	}
	mut other, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		other.close()
	}
	c := unsafe { cp }
	pieces := 64
	slow.send('big ${pieces}\n')!
	// The sockets take some pieces, then the connection waits for its client.
	mut seen := i64(-1)
	for _ in 0 .. 100 {
		now := stdatomic.load_i64(&c.flushes)
		if now == seen {
			break
		}
		seen = now
		time.sleep(100 * time.millisecond)
	}
	assert seen < pieces - 1, 'the client read nothing, and all of it went out'
	other.send('ping\n')!
	assert other.until('pong\n', 2000), 'a connection that waits holds the others up'
	assert stdatomic.load_i64(&c.flushes) == seen, 'a .flushed came with bytes still to send'
	assert slow.take(pieces * cp_piece_len, 20_000), 'the connection was cut'
	assert slow.acc.count(it == `\n`) == pieces
	// Every piece but the first came in a wake, and no other wake did.
	slow.acc.clear()
	slow.send('ping\n')!
	assert slow.until('pong\n', 2000)
	assert slow.acc.bytestr() == 'pong\n'
	assert stdatomic.load_i64(&c.flushes) == pieces - 1
	assert stdatomic.load_i64(&c.nested) == 0
	assert stdatomic.load_i64(&c.closed) == 0
}

// The client ends its side in the middle of a frame, which has a deadline by
// then (read_timeout_ms), and begins to read long after it.
fn check_push_flushed_goes_on_after_half_a_frame(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(server.ServerConfig{
		...cp_config(backend, 1, 0, 0)
		limits: server.Limits{
			read_timeout_ms: 500
		}
	})!
	defer {
		h.stop()
	}
	c := unsafe { cp }
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	pieces := 64
	a.send('big ${pieces}\npin')!
	time.sleep(100 * time.millisecond) // the worker has read that much
	C.shutdown(a.fd, C.SHUT_WR)
	time.sleep(1200 * time.millisecond)
	assert a.take(pieces * cp_piece_len, 20_000), 'cut after ${a.acc.len} bytes'
	assert a.eof(5000), 'the connection did not close'
	assert a.acc.len == pieces * cp_piece_len
	assert cp_until(&c.closed, 1, 5000) == 1
}

// The same client never reads: write_timeout_ms ends its connection, also if a
// flush at the FIN had room for all that was left of a piece.
fn check_push_flushed_ends_for_a_client_that_never_reads(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(server.ServerConfig{
		...cp_config(backend, 1, 0, 0)
		limits: server.Limits{
			read_timeout_ms:  500
			write_timeout_ms: 800
		}
	})!
	defer {
		h.stop()
	}
	c := unsafe { cp }
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	a.send('big 64\npin')!
	time.sleep(100 * time.millisecond)
	C.shutdown(a.fd, C.SHUT_WR)
	assert cp_until(&c.closed, 1, 5000) == 1, 'still open'
}

// A client that ends its side after asking, as `nc -N` does, still gets every
// piece, then the end: its FIN comes behind the request in one read, or once
// the connection waits for it to read.
fn check_push_flushed_goes_on_after_a_fin(backend server.IOBackend, late bool) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 0, 0))!
	defer {
		h.stop()
	}
	c := unsafe { cp }
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	mut other, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		other.close()
	}
	if !late {
		other.send('stall 100\n')! // the request and the FIN reach the worker as one
		time.sleep(20 * time.millisecond)
	}
	pieces := 64
	a.send('big ${pieces}\n')!
	if late {
		time.sleep(300 * time.millisecond) // the sockets are full
	}
	C.shutdown(a.fd, C.SHUT_WR)
	time.sleep(300 * time.millisecond)
	assert stdatomic.load_i64(&c.closed) == 0
	$if !windows {
		before := C.clock()
		time.sleep(500 * time.millisecond)
		used := C.clock() - before
		assert used < 100_000, 'spun on the FIN: ${used} us of CPU in 500 ms'
	}
	assert a.take(pieces * cp_piece_len, 20_000), 'cut after ${a.acc.len} bytes'
	assert a.eof(5000), 'the connection did not close'
	assert a.acc.len == pieces * cp_piece_len
	assert cp_until(&c.closed, 1, 5000) == 1
	assert stdatomic.load_i64(&c.flushes) == pieces - 1
	other.send('ping\n')!
	assert other.until('pong\n', 2000)
}

// The same with a request that waits for something behind the one for the parts:
// neither the FIN, read with them or during the wait (late), nor the end of the
// wait is the end of the connection. The frames behind that request are answered
// once it is over, `pings` of them, also more than the read buffer takes. A wait
// that is not over when the last part is out (not released) ends with it.
fn check_push_flushed_goes_on_after_a_park(backend server.IOBackend, late bool, released bool, pings int) ! {
	$if tinyc {
		return
	}
	what := 'late ${late}, released ${released}, ${pings} pings'
	cp_reset()
	defer {
		cp_close_park()
	}
	mut h := vtest.start(server.ServerConfig{
		...cp_config(backend, 1, 0, 0)
		limits: server.Limits{
			max_connections:   4096
			max_request_bytes: 64 * 1024
		}
	})!
	defer {
		h.stop()
	}
	c := unsafe { cp }
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	mut other, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		other.close()
	}
	if !late {
		other.send('stall 100\n')! // the requests and the FIN reach the worker as one
		time.sleep(20 * time.millisecond)
	}
	pieces := 64
	a.send('big ${pieces}\npark\n' + 'ping\n'.repeat(pings))!
	if late {
		time.sleep(300 * time.millisecond) // the sockets are full
	}
	C.shutdown(a.fd, C.SHUT_WR)
	time.sleep(300 * time.millisecond)
	assert stdatomic.load_i64(&c.closed) == 0, '${what}: the FIN closed it'
	$if !windows {
		before := C.clock()
		time.sleep(300 * time.millisecond)
		used := C.clock() - before
		assert used < 60_000, '${what}: spun on the FIN: ${used} us of CPU in 300 ms'
	}
	mut want := pieces * cp_piece_len
	if released {
		x := u8(`x`)
		C.vanilla_write(int(stdatomic.load_i64(&c.park_w)), &x, 1)
		assert cp_until(&c.park_runs, 1, 2000) == 1
		want += 'resumed\n'.len + pings * 'pong\n'.len
	}
	assert a.take(want, 20_000), '${what}: cut after ${a.acc.len} of ${want} bytes'
	assert a.eof(5000), '${what}: the connection did not close'
	assert a.acc.len == want
	assert cp_until(&c.closed, 1, 5000) == 1
	assert stdatomic.load_i64(&c.flushes) == pieces - 1
	assert stdatomic.load_i64(&c.park_runs) == if released { 1 } else { 0 }
}

// The same with two parts, which are out before the worker has read the frames behind
// that request, and the FIN behind those: the wait still ends with the last part.
fn check_push_flushed_ends_a_park_before_the_fin_is_read(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	defer {
		cp_close_park()
	}
	mut h := vtest.start(server.ServerConfig{
		...cp_config(backend, 1, 0, 0)
		limits: server.Limits{
			max_connections:   4096
			max_request_bytes: 64 * 1024
		}
	})!
	defer {
		h.stop()
	}
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	mut other, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		other.close()
	}
	other.send('stall 100\n')! // it all reaches the worker as one
	time.sleep(20 * time.millisecond)
	a.send('big 2\npark\n' + 'ping\n'.repeat(20_000))!
	C.shutdown(a.fd, C.SHUT_WR)
	assert a.take(2 * cp_piece_len, 20_000), 'cut after ${a.acc.len} bytes'
	assert a.eof(5000), 'the connection did not close'
	assert a.acc.len == 2 * cp_piece_len
	c := unsafe { cp }
	assert cp_until(&c.closed, 1, 5000) == 1
	assert stdatomic.load_i64(&c.park_runs) == 0, 'the continuation of a closed park ran'
}

// A client that leaves while its .flushed is due: .closed comes, and no .flushed
// after it, nor for the next connection on the fd number.
fn check_push_flushed_dies_with_its_connection(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 0, 0))!
	defer {
		h.stop()
	}
	c := unsafe { cp }
	mut a, _, _ := cp_sub(h.port(), '/sub')!
	a.send('big 64\n')!
	time.sleep(300 * time.millisecond) // the sockets are full
	mut before := stdatomic.load_i64(&c.flushes)
	a.close()
	assert cp_until(&c.closed, 1, 5000) == 1
	$if windows {
		// The close makes room before it resets the connection: one more piece may
		// go out, and be told, before .closed. None after it.
		before = stdatomic.load_i64(&c.flushes_was)
	}
	mut b, _, _ := cp_sub(h.port(), '/sub')!
	defer {
		b.close()
	}
	b.send('ping\n')!
	assert b.until('pong\n', 2000)
	assert b.acc.bytestr() == 'pong\n', 'another connection was told: ${b.acc.bytestr()}'
	assert stdatomic.load_i64(&c.flushes) == before
	b.send('flush\n')!
	assert b.until('flushed\n', 2000), 'the state of a closed connection kept its ask'
}

fn check_push_unsupported_paths(backend server.IOBackend) ! {
	mut el := core.EventLoop{}
	nh := el.subscribe(cp_wake, unsafe { nil })
	assert nh.is_nil()
	assert nh.post_wake(1) == .unsupported
	assert nh.post_bytes(1, 'x'.bytes()) == .unsupported
	assert !el.wake_after(10)
	assert !el.wake_on_flush()
	assert el.reason() == .ready && el.post_tag() == 0 && el.post_data().len == 0
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 0, 0))!
	defer {
		h.stop()
	}
	mut x := cp_dial(h.port(), 'GET /h1sub HTTP/1.1\r\nHost: x\r\n\r\n')!
	defer {
		x.close()
	}
	assert x.until('\r\n\r\nnn', 2000), 'an HTTP/1.1 connection subscribed: ${x.acc.bytestr()}'
	$if !tinyc {
		// Mailbox off: the subscription works, posts are unsupported.
		mut a, idx, _ := cp_sub(h.port(), '/sub')!
		defer {
			a.close()
		}
		assert cp_reg_get(idx).post_wake(1) == .unsupported
		assert cp_reg_get(idx).post_bytes(1, 'x'.bytes()) == .unsupported
		a.send('ping\n')!
		assert a.until('pong\n', 2000)
	}
}

// The poll reactor (-d vanilla_poll) has no takeover either: the upgrade is
// refused, the server keeps serving, and shutdown has nothing to signal.
fn test_poll_push_unsupported() ! {
	$if !vanilla_poll ? {
		eprintln('[test] built without -d vanilla_poll; skipping')
		return
	}
	$if linux {
		cp_reset()
		mut h := vtest.start(cp_config(.poll, 1, 64, 0))!
		defer {
			h.stop()
		}
		mut x := cp_dial(h.port(), 'GET /sub HTTP/1.1\r\nHost: x\r\n\r\n')!
		defer {
			x.close()
		}
		assert x.until('501', 2000), x.acc.bytestr()
		assert x.eof(2000)
		mut y := cp_dial(h.port(), 'GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
		defer {
			y.close()
		}
		assert y.until('\r\n\r\nok', 2000), y.acc.bytestr()
		assert h.server_ref().push_stats().posted == 0
	}
}

// cp_heap is the bytes malloc has in use.
fn cp_heap() i64 {
	$if linux {
		mi := C.mallinfo2()
		return i64(mi.uordblks) + i64(mi.hblkhd)
	} $else $if macos {
		return i64(C.mstats().bytes_used)
	}
	return 0
}

// cp_read_lines reads until `want` more newlines arrived, into a fixed buffer
// (nothing allocated on the client side either).
fn cp_read_lines(fd int, want int) int {
	mut buf := [16384]u8{}
	mut got := 0
	for got < want {
		n := C.vanilla_recv(fd, &buf[0], 16384, 0)
		if n < 0 && C.errno == C.EAGAIN {
			time.sleep(20 * time.microsecond) // the client fd is non-blocking
			continue
		}
		if n <= 0 {
			break
		}
		for i in 0 .. n {
			if buf[i] == `\n` {
				got++
			}
		}
	}
	return got
}

// cp_send_big asks for 400 pieces.
fn cp_send_big(fd int) {
	line := 'big 400\n'
	C.vanilla_send(fd, line.str, u64(line.len), cp_msg_nosignal)
}

// No allocation per post under -gc none (nothing is freed there): after a
// warm-up, 100k post_wake and 100k post_bytes (64 B) delivered and read move
// the heap by less than a fixed bound. Bytes in use over every arena
// (mallinfo2; mstats on macOS), not RSS (see tests/tls_static_test.v).
fn check_push_posts_allocate_nothing(backend server.IOBackend) ! {
	$if tinyc {
		return
	}
	$if gcboehm ? {
		return // a collector frees a per-post allocation
	}
	$if race ? {
		return // ThreadSanitizer's allocator replaces malloc; mallinfo2 does not see it
	}
	cp_reset()
	mut h := vtest.start(cp_config(backend, 1, 4096, 8 * 1024 * 1024))!
	defer {
		h.stop()
	}
	mut a, idx, _ := cp_sub(h.port(), '/sub')!
	defer {
		a.close()
	}
	handle := cp_reg_get(idx)
	data := []u8{len: 64, init: `z`}
	assert cp_post_and_read(handle, data, a.fd, 20_000) == 20_000 // warm-up
	base := cp_heap()
	assert cp_post_and_read(handle, data, a.fd, 200_000) == 200_000
	grew := cp_heap() - base
	assert grew < 256 * 1024, '200k posts grew the heap by ${grew} bytes'
	// Nor does a .flushed.
	cp_send_big(a.fd)
	assert cp_read_lines(a.fd, 400) == 400
	base2 := cp_heap()
	for _ in 0 .. 10 {
		cp_send_big(a.fd)
		assert cp_read_lines(a.fd, 400) == 400
	}
	assert cp_heap() - base2 < 64 * 1024, '4000 .flushed wakes grew the heap by ${cp_heap() - base2} bytes'
}

// cp_post_and_read posts n times, alternating post_wake and post_bytes, and
// reads every resulting line as it goes: the count read.
fn cp_post_and_read(handle core.ConnHandle, data []u8, fd int, n int) int {
	mut read := 0
	mut posted := 0
	for posted < n {
		r := if posted & 1 == 0 {
			handle.post_wake(u64(posted) + 1_000_000) // never cp_tag_bye
		} else {
			handle.post_bytes(1, data)
		}
		if r == .full {
			read += cp_read_lines(fd, 1)
			continue
		}
		posted++
		if posted - read >= 256 {
			read += cp_read_lines(fd, posted - read)
		}
	}
	read += cp_read_lines(fd, posted - read)
	return read
}

// --- epoll (Linux) -----------------------------------------------------------

fn test_epoll_push_reads_while_subscribed() ! {
	$if linux {
		check_push_reads_while_subscribed(.epoll)!
	}
}

fn test_epoll_push_cross_worker() ! {
	$if linux {
		check_push_cross_worker(.epoll)!
	}
}

fn test_epoll_push_closed_once_then_stale() ! {
	$if linux {
		check_push_closed_once_then_stale(.epoll)!
	}
}

fn test_epoll_push_fd_reuse_is_safe() ! {
	$if linux {
		check_push_fd_reuse_is_safe(.epoll)!
	}
}

fn test_epoll_push_two_producers_keep_order() ! {
	$if linux {
		check_push_two_producers_keep_order(.epoll)!
	}
}

fn test_epoll_push_full_mailbox_reports_full() ! {
	$if linux {
		check_push_full_mailbox_reports_full(.epoll)!
	}
}

fn test_epoll_push_watermark_closes_a_slow_subscriber() ! {
	$if linux {
		check_push_watermark_closes_a_slow_subscriber(.epoll)!
	}
}

fn test_epoll_push_close_with_a_parked_flush() ! {
	$if linux {
		check_push_close_with_a_parked_flush(.epoll)!
	}
}

fn test_epoll_push_wake_after_liveness() ! {
	$if linux {
		check_push_wake_after_liveness(.epoll)!
	}
}

fn test_epoll_push_shutdown_says_goodbye() ! {
	$if linux {
		check_push_shutdown_says_goodbye(.epoll)!
	}
}

fn test_epoll_push_shutdown_says_goodbye_without_mailbox() ! {
	$if linux {
		check_push_shutdown_says_goodbye_without_mailbox(.epoll)!
	}
}

fn test_epoll_push_shutdown_waits_for_a_subscribers_answers() ! {
	$if linux {
		check_push_shutdown_waits_for_a_subscribers_answers(.epoll, 0, 2000)!
		check_push_shutdown_waits_for_a_subscribers_answers(.epoll, 2000, 1)!
	}
}

fn test_epoll_push_shutdown_leaves_a_stalled_subscriber() ! {
	$if linux {
		for client in ['', 'speaks', 'half-closes', 'was answered'] {
			check_push_shutdown_leaves_a_stalled_subscriber(.epoll, client)!
		}
	}
}

fn test_epoll_push_unread_pushes_are_no_response() ! {
	$if linux {
		for client in ['speaks', 'closes', 'half-closes', 'parked and half-closes'] {
			check_push_unread_pushes_are_no_response(.epoll, client)!
		}
	}
}

fn test_epoll_push_after_a_response_in_parts() ! {
	$if linux {
		check_push_after_a_response_in_parts(.epoll)!
	}
}

fn test_epoll_push_watermark_without_another_push() ! {
	$if linux {
		check_push_watermark_without_another_push(.epoll, 2, 900_000)!
		check_push_watermark_without_another_push(.epoll, 1000, 20_000)!
	}
}

fn test_epoll_push_shutdown_tells_all() ! {
	$if linux {
		check_push_shutdown_tells_all(.epoll, 0, false)!
		check_push_shutdown_tells_all(.epoll, 50, true)!
	}
}

fn test_epoll_push_subscribe_after_shutdown_gets_shutdown() ! {
	$if linux {
		check_push_subscribe_after_shutdown_gets_shutdown(.epoll)!
	}
}

fn test_epoll_push_subscribe_after_delivery_gets_shutdown() ! {
	$if linux {
		check_push_subscribe_after_delivery_gets_shutdown(.epoll)!
	}
}

fn test_epoll_shutdown_of_a_server_that_never_ran() ! {
	$if linux {
		check_shutdown_of_a_server_that_never_ran(.epoll)!
	}
}

fn test_epoll_parked_takeover_sees_fin_behind_a_frame() ! {
	$if linux {
		check_parked_takeover_sees_fin_behind_a_frame(.epoll)!
	}
}

fn test_epoll_parked_takeover_buffers_frames_for_the_resume() ! {
	$if linux {
		check_parked_takeover_buffers_frames_for_the_resume(.epoll)!
	}
}

fn test_epoll_push_flushed_once_per_ask() ! {
	$if linux {
		check_push_flushed_once_per_ask(.epoll)!
	}
}

fn test_epoll_push_flushed_waits_for_the_client() ! {
	$if linux {
		check_push_flushed_waits_for_the_client(.epoll)!
	}
}

fn test_epoll_push_flushed_goes_on_after_a_fin() ! {
	$if linux {
		for late in [false, true] {
			check_push_flushed_goes_on_after_a_fin(.epoll, late)!
		}
	}
}

fn test_epoll_push_flushed_goes_on_after_a_park() ! {
	$if linux {
		for late in [false, true] {
			check_push_flushed_goes_on_after_a_park(.epoll, late, true, 2)!
			check_push_flushed_goes_on_after_a_park(.epoll, late, true, 40_000)!
			check_push_flushed_goes_on_after_a_park(.epoll, late, false, 0)!
			// Not 40,000: the worker reads no more than 64 KiB of them, the sockets
			// do not take the rest, and the FIN behind it never reaches the worker.
			check_push_flushed_goes_on_after_a_park(.epoll, late, false, 20_000)!
		}
		check_push_flushed_ends_a_park_before_the_fin_is_read(.epoll)!
	}
}

fn test_epoll_push_flushed_goes_on_after_half_a_frame() ! {
	$if linux {
		check_push_flushed_goes_on_after_half_a_frame(.epoll)!
	}
}

fn test_epoll_push_flushed_ends_for_a_client_that_never_reads() ! {
	$if linux {
		check_push_flushed_ends_for_a_client_that_never_reads(.epoll)!
	}
}

fn test_epoll_push_flushed_dies_with_its_connection() ! {
	$if linux {
		check_push_flushed_dies_with_its_connection(.epoll)!
	}
}

fn test_epoll_push_watermark_spares_a_later_answer() ! {
	$if linux {
		check_push_watermark_spares_a_later_answer(.epoll, 600_000, 2, 0, false)!
		check_push_watermark_spares_a_later_answer(.epoll, 50_000, 2, 0, false)!
		check_push_watermark_spares_a_later_answer(.epoll, 600_000, 3, 0, false)!
		check_push_watermark_spares_a_later_answer(.epoll, 600_000, 2, 10, false)!
		check_push_watermark_spares_a_later_answer(.epoll, 600_000, 2, 10, true)!
		check_push_watermark_spares_a_later_answer(.epoll, 600_000, 4, 0, false)!
		check_push_watermark_spares_a_later_answer(.epoll, 600_000, 2, 600_000, true)!
		check_push_watermark_spares_a_later_answer(.epoll, 600_000, 4, 600_000, false)!
	}
}

fn test_epoll_push_watermark_among_many() ! {
	$if linux {
		check_push_watermark_among_many(.epoll)!
	}
}

fn test_epoll_push_unsupported_paths() ! {
	$if linux {
		check_push_unsupported_paths(.epoll)!
	}
}

fn test_epoll_push_posts_allocate_nothing() ! {
	$if linux {
		check_push_posts_allocate_nothing(.epoll)!
	}
}

fn test_epoll_push_wake_after_rearm_and_cancel() ! {
	$if linux {
		check_push_wake_after_rearm_and_cancel(.epoll)!
	}
}

fn test_epoll_push_rearm_beats_an_expiry_in_the_same_batch() ! {
	$if linux {
		check_push_rearm_beats_an_expiry_in_the_same_batch(.epoll)!
	}
}

fn test_epoll_push_timer_dies_with_its_connection() ! {
	$if linux {
		check_push_timer_dies_with_its_connection(.epoll)!
	}
}

fn test_epoll_push_wake_fn_cannot_queue_a_file() ! {
	$if linux {
		check_push_wake_fn_cannot_queue_a_file(.epoll)!
	}
}

fn test_epoll_push_wake_fn_closes_its_own_connection() ! {
	$if linux {
		check_push_wake_fn_closes_its_own_connection(.epoll)!
	}
}

fn test_epoll_push_wake_fn_leaves_no_park() ! {
	$if linux {
		check_push_wake_fn_leaves_no_park(.epoll)!
	}
}

fn test_epoll_push_while_a_file_is_going_out() ! {
	$if linux {
		check_push_while_a_file_is_going_out(.epoll)!
	}
}

fn test_epoll_parked_takeover_fin_sends_what_is_owed() ! {
	$if linux {
		check_parked_takeover_fin_sends_what_is_owed(.epoll, false)!
		check_parked_takeover_fin_sends_what_is_owed(.epoll, true)!
	}
}

fn test_epoll_parked_takeover_fin_with_frames_unread() ! {
	$if linux {
		check_parked_takeover_fin_with_frames_unread(.epoll)!
	}
}

fn test_epoll_push_close_while_parked() ! {
	$if linux {
		check_push_close_while_parked(.epoll)!
	}
}

// --- io_uring (Linux) --------------------------------------------------------

fn test_iouring_push_reads_while_subscribed() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_reads_while_subscribed(.io_uring)!
	}
}

fn test_iouring_push_cross_worker() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_cross_worker(.io_uring)!
	}
}

fn test_iouring_push_closed_once_then_stale() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_closed_once_then_stale(.io_uring)!
	}
}

fn test_iouring_push_fd_reuse_is_safe() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_fd_reuse_is_safe(.io_uring)!
	}
}

fn test_iouring_push_two_producers_keep_order() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_two_producers_keep_order(.io_uring)!
	}
}

fn test_iouring_push_full_mailbox_reports_full() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_full_mailbox_reports_full(.io_uring)!
	}
}

fn test_iouring_push_watermark_closes_a_slow_subscriber() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_watermark_closes_a_slow_subscriber(.io_uring)!
	}
}

fn test_iouring_push_close_with_a_parked_flush() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_close_with_a_parked_flush(.io_uring)!
	}
}

fn test_iouring_push_wake_after_liveness() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_wake_after_liveness(.io_uring)!
	}
}

fn test_iouring_push_shutdown_says_goodbye() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_shutdown_says_goodbye(.io_uring)!
	}
}

fn test_iouring_push_shutdown_says_goodbye_without_mailbox() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_shutdown_says_goodbye_without_mailbox(.io_uring)!
	}
}

fn test_iouring_push_shutdown_waits_for_a_subscribers_answers() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_shutdown_waits_for_a_subscribers_answers(.io_uring, 0, 2000)!
		check_push_shutdown_waits_for_a_subscribers_answers(.io_uring, 2000, 1)!
	}
}

fn test_iouring_push_shutdown_leaves_a_stalled_subscriber() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		for client in ['', 'speaks', 'half-closes', 'was answered'] {
			check_push_shutdown_leaves_a_stalled_subscriber(.io_uring, client)!
		}
	}
}

fn test_iouring_push_unread_pushes_are_no_response() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		for client in ['speaks', 'closes', 'half-closes', 'parked and half-closes'] {
			check_push_unread_pushes_are_no_response(.io_uring, client)!
		}
	}
}

fn test_iouring_push_after_a_response_in_parts() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_after_a_response_in_parts(.io_uring)!
	}
}

fn test_iouring_push_watermark_without_another_push() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_watermark_without_another_push(.io_uring, 2, 900_000)!
		check_push_watermark_without_another_push(.io_uring, 1000, 20_000)!
	}
}

fn test_iouring_push_shutdown_tells_all() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_shutdown_tells_all(.io_uring, 0, false)!
		check_push_shutdown_tells_all(.io_uring, 50, true)!
	}
}

fn test_iouring_push_flushed_once_per_ask() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_flushed_once_per_ask(.io_uring)!
	}
}

fn test_iouring_push_flushed_waits_for_the_client() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_flushed_waits_for_the_client(.io_uring)!
	}
}

fn test_iouring_push_flushed_goes_on_after_a_fin() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		for late in [false, true] {
			check_push_flushed_goes_on_after_a_fin(.io_uring, late)!
		}
	}
}

fn test_iouring_push_flushed_dies_with_its_connection() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_flushed_dies_with_its_connection(.io_uring)!
	}
}

fn test_iouring_push_flushed_goes_on_after_half_a_frame() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_flushed_goes_on_after_half_a_frame(.io_uring)!
	}
}

fn test_iouring_push_watermark_spares_a_later_answer() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_watermark_spares_a_later_answer(.io_uring, 600_000, 2, 0, false)!
		check_push_watermark_spares_a_later_answer(.io_uring, 50_000, 2, 0, false)!
		check_push_watermark_spares_a_later_answer(.io_uring, 600_000, 3, 0, false)!
		check_push_watermark_spares_a_later_answer(.io_uring, 600_000, 2, 10, false)!
		check_push_watermark_spares_a_later_answer(.io_uring, 600_000, 2, 10, true)!
		check_push_watermark_spares_a_later_answer(.io_uring, 600_000, 4, 0, false)!
		check_push_watermark_spares_a_later_answer(.io_uring, 600_000, 2, 600_000, true)!
		check_push_watermark_spares_a_later_answer(.io_uring, 600_000, 4, 600_000, false)!
	}
}

fn test_iouring_push_watermark_among_many() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_watermark_among_many(.io_uring)!
	}
}

fn test_iouring_push_subscribe_after_shutdown_gets_shutdown() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_subscribe_after_shutdown_gets_shutdown(.io_uring)!
	}
}

fn test_iouring_push_subscribe_after_delivery_gets_shutdown() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_subscribe_after_delivery_gets_shutdown(.io_uring)!
	}
}

fn test_iouring_shutdown_of_a_server_that_never_ran() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_shutdown_of_a_server_that_never_ran(.io_uring)!
	}
}

fn test_iouring_parked_takeover_sees_fin_behind_a_frame() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_parked_takeover_sees_fin_behind_a_frame(.io_uring)!
	}
}

fn test_iouring_parked_takeover_buffers_frames_for_the_resume() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_parked_takeover_buffers_frames_for_the_resume(.io_uring)!
	}
}

fn test_iouring_push_unsupported_paths() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_unsupported_paths(.io_uring)!
	}
}

fn test_iouring_push_posts_allocate_nothing() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_posts_allocate_nothing(.io_uring)!
	}
}

fn test_iouring_push_wake_after_rearm_and_cancel() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_wake_after_rearm_and_cancel(.io_uring)!
	}
}

fn test_iouring_push_rearm_beats_an_expiry_in_the_same_batch() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_rearm_beats_an_expiry_in_the_same_batch(.io_uring)!
	}
}

fn test_iouring_push_timer_dies_with_its_connection() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_timer_dies_with_its_connection(.io_uring)!
	}
}

fn test_iouring_push_wake_fn_cannot_queue_a_file() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_wake_fn_cannot_queue_a_file(.io_uring)!
	}
}

fn test_iouring_push_wake_fn_closes_its_own_connection() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_wake_fn_closes_its_own_connection(.io_uring)!
	}
}

fn test_iouring_push_wake_fn_leaves_no_park() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_wake_fn_leaves_no_park(.io_uring)!
	}
}

fn test_iouring_parked_takeover_fin_sends_what_is_owed() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_parked_takeover_fin_sends_what_is_owed(.io_uring, false)!
		check_parked_takeover_fin_sends_what_is_owed(.io_uring, true)!
	}
}

fn test_iouring_parked_takeover_fin_with_frames_unread() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_parked_takeover_fin_with_frames_unread(.io_uring)!
	}
}

fn test_iouring_push_close_while_parked() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_push_close_while_parked(.io_uring)!
	}
}

// --- kqueue (macOS) ----------------------------------------------------------
// On macOS `IOBackend` has the single member `kqueue` (= 0), so the casts keep
// this file compiling on every OS (tests/backend_behaviors_test.v does the
// same).

fn test_kqueue_push_reads_while_subscribed() ! {
	$if macos {
		check_push_reads_while_subscribed(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_cross_worker() ! {
	$if macos {
		check_push_cross_worker(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_closed_once_then_stale() ! {
	$if macos {
		check_push_closed_once_then_stale(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_fd_reuse_is_safe() ! {
	$if macos {
		check_push_fd_reuse_is_safe(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_two_producers_keep_order() ! {
	$if macos {
		check_push_two_producers_keep_order(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_full_mailbox_reports_full() ! {
	$if macos {
		check_push_full_mailbox_reports_full(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_watermark_closes_a_slow_subscriber() ! {
	$if macos {
		check_push_watermark_closes_a_slow_subscriber(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_close_with_a_parked_flush() ! {
	$if macos {
		check_push_close_with_a_parked_flush(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_wake_after_liveness() ! {
	$if macos {
		check_push_wake_after_liveness(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_shutdown_says_goodbye() ! {
	$if macos {
		check_push_shutdown_says_goodbye(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_shutdown_says_goodbye_without_mailbox() ! {
	$if macos {
		check_push_shutdown_says_goodbye_without_mailbox(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_shutdown_leaves_a_stalled_subscriber() ! {
	$if macos {
		check_push_shutdown_leaves_a_stalled_subscriber(unsafe { server.IOBackend(0) }, '')!
	}
}

fn test_kqueue_push_subscribe_after_shutdown_gets_shutdown() ! {
	$if macos {
		check_push_subscribe_after_shutdown_gets_shutdown(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_subscribe_after_delivery_gets_shutdown() ! {
	$if macos {
		check_push_subscribe_after_delivery_gets_shutdown(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_shutdown_of_a_server_that_never_ran() ! {
	$if macos {
		check_shutdown_of_a_server_that_never_ran(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_parked_takeover_sees_fin_behind_a_frame() ! {
	$if macos {
		check_parked_takeover_sees_fin_behind_a_frame(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_parked_takeover_buffers_frames_for_the_resume() ! {
	$if macos {
		check_parked_takeover_buffers_frames_for_the_resume(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_flushed_once_per_ask() ! {
	$if macos {
		check_push_flushed_once_per_ask(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_flushed_waits_for_the_client() ! {
	$if macos {
		check_push_flushed_waits_for_the_client(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_flushed_goes_on_after_a_fin() ! {
	$if macos {
		for late in [false, true] {
			check_push_flushed_goes_on_after_a_fin(unsafe { server.IOBackend(0) }, late)!
		}
	}
}

fn test_kqueue_push_flushed_goes_on_after_a_park() ! {
	$if macos {
		for late in [false, true] {
			check_push_flushed_goes_on_after_a_park(unsafe { server.IOBackend(0) }, late, true, 2)!
			check_push_flushed_goes_on_after_a_park(unsafe { server.IOBackend(0) }, late, true, 40_000)!
			check_push_flushed_goes_on_after_a_park(unsafe { server.IOBackend(0) }, late, false, 0)!
			check_push_flushed_goes_on_after_a_park(unsafe { server.IOBackend(0) }, late, false, 40_000)!
		}
	}
}

fn test_kqueue_parked_takeover_fin_sends_what_is_owed() ! {
	$if macos {
		check_parked_takeover_fin_sends_what_is_owed(unsafe { server.IOBackend(0) }, false)!
		check_parked_takeover_fin_sends_what_is_owed(unsafe { server.IOBackend(0) }, true)!
	}
}

fn test_kqueue_parked_takeover_fin_with_frames_unread() ! {
	$if macos {
		check_parked_takeover_fin_with_frames_unread(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_flushed_dies_with_its_connection() ! {
	$if macos {
		check_push_flushed_dies_with_its_connection(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_unsupported_paths() ! {
	$if macos {
		check_push_unsupported_paths(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_posts_allocate_nothing() ! {
	$if macos {
		check_push_posts_allocate_nothing(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_wake_after_rearm_and_cancel() ! {
	$if macos {
		check_push_wake_after_rearm_and_cancel(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_rearm_beats_an_expiry_in_the_same_batch() ! {
	$if macos {
		check_push_rearm_beats_an_expiry_in_the_same_batch(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_timer_dies_with_its_connection() ! {
	$if macos {
		check_push_timer_dies_with_its_connection(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_wake_fn_cannot_queue_a_file() ! {
	$if macos {
		check_push_wake_fn_cannot_queue_a_file(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_while_a_file_is_going_out() ! {
	$if macos {
		check_push_while_a_file_is_going_out(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_upgrade_behind_a_large_file() ! {
	$if macos {
		check_upgrade_behind_a_large_file(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_wake_fn_closes_its_own_connection() ! {
	$if macos {
		check_push_wake_fn_closes_its_own_connection(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_wake_fn_leaves_no_park() ! {
	$if macos {
		check_push_wake_fn_leaves_no_park(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_push_close_while_parked() ! {
	$if macos {
		check_push_close_while_parked(unsafe { server.IOBackend(0) })!
	}
}

// --- iocp (Windows) ----------------------------------------------------------

fn test_iocp_push_reads_while_subscribed() ! {
	$if windows {
		check_push_reads_while_subscribed(.iocp)!
	}
}

fn test_iocp_push_cross_worker() ! {
	$if windows {
		check_push_cross_worker(.iocp)!
	}
}

fn test_iocp_push_closed_once_then_stale() ! {
	$if windows {
		check_push_closed_once_then_stale(.iocp)!
	}
}

fn test_iocp_push_fd_reuse_is_safe() ! {
	$if windows {
		check_push_fd_reuse_is_safe(.iocp)!
	}
}

fn test_iocp_push_two_producers_keep_order() ! {
	$if windows {
		check_push_two_producers_keep_order(.iocp)!
	}
}

fn test_iocp_push_full_mailbox_reports_full() ! {
	$if windows {
		check_push_full_mailbox_reports_full(.iocp)!
	}
}

fn test_iocp_push_watermark_closes_a_slow_subscriber() ! {
	$if windows {
		check_push_watermark_closes_a_slow_subscriber(.iocp)!
	}
}

fn test_iocp_push_close_with_a_parked_flush() ! {
	$if windows {
		check_push_close_with_a_parked_flush(.iocp)!
	}
}

fn test_iocp_push_wake_after_liveness() ! {
	$if windows {
		check_push_wake_after_liveness(.iocp)!
	}
}

fn test_iocp_push_shutdown_says_goodbye() ! {
	$if windows {
		check_push_shutdown_says_goodbye(.iocp)!
	}
}

fn test_iocp_push_shutdown_says_goodbye_without_mailbox() ! {
	$if windows {
		check_push_shutdown_says_goodbye_without_mailbox(.iocp)!
	}
}

fn test_iocp_push_shutdown_leaves_a_stalled_subscriber() ! {
	$if windows {
		check_push_shutdown_leaves_a_stalled_subscriber(.iocp, '')!
	}
}

fn test_iocp_push_subscribe_after_shutdown_gets_shutdown() ! {
	$if windows {
		check_push_subscribe_after_shutdown_gets_shutdown(.iocp)!
	}
}

fn test_iocp_push_subscribe_after_delivery_gets_shutdown() ! {
	$if windows {
		check_push_subscribe_after_delivery_gets_shutdown(.iocp)!
	}
}

fn test_iocp_shutdown_of_a_server_that_never_ran() ! {
	$if windows {
		check_shutdown_of_a_server_that_never_ran(.iocp)!
	}
}

fn test_iocp_parked_takeover_sees_fin_behind_a_frame() ! {
	$if windows {
		check_parked_takeover_sees_fin_behind_a_frame(.iocp)!
	}
}

fn test_iocp_parked_takeover_buffers_frames_for_the_resume() ! {
	$if windows {
		check_parked_takeover_buffers_frames_for_the_resume(.iocp)!
	}
}

fn test_iocp_push_flushed_once_per_ask() ! {
	$if windows {
		check_push_flushed_once_per_ask(.iocp)!
	}
}

fn test_iocp_push_flushed_waits_for_the_client() ! {
	$if windows {
		check_push_flushed_waits_for_the_client(.iocp)!
	}
}

fn test_iocp_push_flushed_goes_on_after_half_a_frame() ! {
	$if windows {
		check_push_flushed_goes_on_after_half_a_frame(.iocp)!
	}
}

fn test_iocp_push_flushed_ends_for_a_client_that_never_reads() ! {
	$if windows {
		check_push_flushed_ends_for_a_client_that_never_reads(.iocp)!
	}
}

fn test_iocp_push_flushed_goes_on_after_a_fin() ! {
	$if windows {
		for late in [false, true] {
			check_push_flushed_goes_on_after_a_fin(.iocp, late)!
		}
	}
}

fn test_iocp_push_flushed_goes_on_after_a_park() ! {
	$if windows {
		for late in [false, true] {
			check_push_flushed_goes_on_after_a_park(.iocp, late, true, 2)!
			check_push_flushed_goes_on_after_a_park(.iocp, late, true, 20_000)!
			check_push_flushed_goes_on_after_a_park(.iocp, late, false, 0)!
			check_push_flushed_goes_on_after_a_park(.iocp, late, false, 20_000)!
		}
		check_push_flushed_ends_a_park_before_the_fin_is_read(.iocp)!
	}
}

fn test_iocp_parked_takeover_fin_sends_what_is_owed() ! {
	$if windows {
		check_parked_takeover_fin_sends_what_is_owed(.iocp, false)!
		check_parked_takeover_fin_sends_what_is_owed(.iocp, true)!
	}
}

fn test_iocp_parked_takeover_fin_with_frames_unread() ! {
	$if windows {
		check_parked_takeover_fin_with_frames_unread(.iocp)!
	}
}

fn test_iocp_push_flushed_dies_with_its_connection() ! {
	$if windows {
		check_push_flushed_dies_with_its_connection(.iocp)!
	}
}

fn test_iocp_push_unsupported_paths() ! {
	$if windows {
		check_push_unsupported_paths(.iocp)!
	}
}

fn test_iocp_push_posts_allocate_nothing() ! {
	$if windows {
		check_push_posts_allocate_nothing(.iocp)!
	}
}

fn test_iocp_push_wake_after_rearm_and_cancel() ! {
	$if windows {
		check_push_wake_after_rearm_and_cancel(.iocp)!
	}
}

fn test_iocp_push_rearm_beats_an_expiry_in_the_same_batch() ! {
	$if windows {
		check_push_rearm_beats_an_expiry_in_the_same_batch(.iocp)!
	}
}

fn test_iocp_push_timer_dies_with_its_connection() ! {
	$if windows {
		check_push_timer_dies_with_its_connection(.iocp)!
	}
}

fn test_iocp_push_wake_fn_cannot_queue_a_file() ! {
	$if windows {
		check_push_wake_fn_cannot_queue_a_file(.iocp)!
	}
}

fn test_iocp_push_while_a_file_is_going_out() ! {
	$if windows {
		check_push_while_a_file_is_going_out(.iocp)!
	}
}

fn test_iocp_push_close_while_parked() ! {
	$if windows {
		check_push_close_while_parked(.iocp)!
	}
}

fn test_iocp_push_wake_fn_closes_its_own_connection() ! {
	$if windows {
		check_push_wake_fn_closes_its_own_connection(.iocp)!
	}
}

fn test_iocp_push_wake_fn_leaves_no_park() ! {
	$if windows {
		check_push_wake_fn_leaves_no_park(.iocp)!
	}
}
