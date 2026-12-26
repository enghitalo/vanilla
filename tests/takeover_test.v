// suite: one-at-a-time io_uring
// Connection takeover (core.queue_takeover, issue #136), end to end, on the
// workers that hand a connection over to a core.ConnHandler: epoll and io_uring
// on Linux, kqueue on macOS, IOCP on Windows. The same checks run on all of them.
//
// GET /up upgrades to a line protocol (tk_lines): `ping` -> `pong`, `close`
// -> `bye` and .close, `park` waits on a pipe (.suspend), `nowatch` suspends
// without a watch, `blob` answers 512 KiB and .close, `again` calls
// core.queue_takeover from the ConnHandler and `retake` from the
// continuation of its park, `parkno`, `watchno` and `nofd` watch a fd that is
// none (-1), anything else is echoed. GET /later upgrades from a continuation (its handler parks first),
// POST /up tries to from the head of a streamed upload, and GET /hold
// upgrades to a protocol whose one frame ends at a `!` (tk_hold). GET /upfile
// upgrades with a body: a file region handed off with core.queue_file
// (GET /upfilew arms a watch as well, and does not park; GET /upfull leaves
// the send buffer at its default size, for a region of several MiB). GET
// /uplarge upgrades with tk_large_len bytes behind the 101.
//
// What is checked, as core/takeover_slot.c.v states it:
//   - the switching response goes out first, and what was sent behind the
//     upgrade request, in the same write, goes to the ConnHandler;
//   - a frame that arrives in pieces stays buffered until it is whole, and
//     is never read as HTTP meanwhile (no 100 Continue for what looks like a
//     request head);
//   - .close sends what was appended, all of it, then closes, also for a
//     client that writes all it has before it reads;
//   - an upgrade response larger than the pending-write cap is sent, and the
//     connection goes on;
//   - .suspend parks: nothing reaches the ConnHandler meanwhile, and what the
//     client sent is handed over, in order, once the continuation is done;
//   - a FIN while parked closes at once: the watch goes, its continuation
//     never runs, the frames before the FIN are dropped, also when they are
//     more than the sockets hold;
//   - .suspend without a watch closes, after what was appended;
//   - a bare EOF closes the connection;
//   - an upgrade from a continuation works like one from a handler, and one
//     from a streamed head is refused (400);
//   - a taken-over connection is never idle-reaped; its read deadline covers
//     only a frame that arrived in part, and expires silently (no 408);
//   - a frame larger than a request may be, and a peer that sends frames and
//     reads no answer, are closed;
//   - a file region the upgrade response handed off (core.queue_file) is
//     sent, all of it, before anything the ConnHandler appends, also when
//     the request came with its FIN; it does not count against the
//     pending-write cap, one larger than that cap is sent and the connection
//     closed, and one that comes short leaves no watch behind;
//   - a connection is taken over once: a takeover queued by the continuation
//     of a ConnHandler's park is dropped;
//   - a takeover queued where no request is being answered (a ConnHandler,
//     on_worker_start, a watch with no client) is dropped: the next client
//     stays on HTTP/1.1;
//   - an upgrade request that arrives with its FIN still gets its switching
//     response, and the responses pipelined before it;
//   - the read deadline of a frame that arrived in part ends with that
//     frame: a client whose frames all complete is not reaped;
//   - a burst of small frames buffered behind a park costs its size, not its
//     square: another client of the worker is not held for seconds (#485).
//     Every frame is seen once and in order, across a second park in the
//     middle and a last frame that comes in two parts.
// Takeover is inert under tcc (#173): run with gcc or clang.
import os
import server
import core
import socket
import sync.stdatomic
import time
import transport
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <sys/socket.h>
#include <poll.h>
#include <fcntl.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_send(fd int, buf voidptr, n u64, flags int) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_poll(fds voidptr, nfds u64, timeout int) int
fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int
fn C.pipe(fds &i32) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.close(fd int) int
fn C.shutdown(fd int, how int) int

const tk_msg_nosignal = $if linux { C.MSG_NOSIGNAL } $else { 0 }
const tk_msg_dontwait = C.MSG_DONTWAIT

const tk_101 = 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: lines\r\nConnection: Upgrade\r\n\r\n'
const tk_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'
const tk_501 = 'HTTP/1.1 501 Not Implemented\r\nContent-Length: 0\r\n\r\n'

// `blob`'s answer: larger than a socket buffer, so its .close has to wait
// for the client to read.
const tk_blob_len = 512 * 1024

// POST /up's body: above the 1 MiB past which a body is streamed, so its
// handler sees the head alone.
const tk_big_len = 2 * 1024 * 1024

// What GET /uplarge puts behind its 101: above core.max_pending_write_bytes.
const tk_large_len = 9 * 1024 * 1024

// GET /count's frames: 4 MiB of them, below the bound of what a parked
// connection buffers (Limits.max_request_bytes). Moved once per frame, they
// held a worker for half a minute.
const tk_count_len = 5
const tk_count_frames = 4 * 1024 * 1024 / tk_count_len
const tk_count_ms = 5000

// GET /plainfile's answer: below core.max_pending_write_bytes, so it alone is
// no flood, and more than the socket takes from a client that is not reading.
const tk_ahead_len = 6 * 1024 * 1024
const tk_plain_head = 'HTTP/1.1 200 OK\r\nContent-Length: ${tk_ahead_len}\r\n\r\n'

// TkShared is what the handlers (a worker thread) and the checks (the test
// thread) share: atomics. One check runs at a time.
struct TkShared {
mut:
	park_w    i64 = -1 // the write end of the last `park`'s pipe: the check's to write and close
	park_runs i64 // runs of `park`'s continuation
	file_fd   i64 = -1 // GET /upfile's file, open for the length of its check,
	file_len  i64 // and how much of it the upgrade response hands off
	bg_r      i64 = -1 // the pipe tk_start_takeover watches with no client,
	bg_runs   i64 // and the runs of that watch's continuation
	q_r       i64 = -1 // the pipe `retakeq` parks on, shared by its callers (never blocks),
	q_parked  i64 // and how many are parked there
	count     i64 // the frames of tk_count so far,
	miscount  i64 // and those that did not carry their number
}

const tk = &TkShared{}

fn tk_reset() {
	mut s := unsafe { tk }
	stdatomic.store_i64(&s.park_w, -1)
	stdatomic.store_i64(&s.park_runs, 0)
	stdatomic.store_i64(&s.file_fd, -1)
	stdatomic.store_i64(&s.file_len, 0)
	stdatomic.store_i64(&s.bg_r, -1)
	stdatomic.store_i64(&s.bg_runs, 0)
	stdatomic.store_i64(&s.q_r, -1)
	stdatomic.store_i64(&s.q_parked, 0)
	stdatomic.store_i64(&s.count, 0)
	stdatomic.store_i64(&s.miscount, 0)
}

// tk_close_park closes the last `park` pipe's write end.
fn tk_close_park() {
	mut s := unsafe { tk }
	w := stdatomic.load_i64(&s.park_w)
	if w >= 0 {
		stdatomic.store_i64(&s.park_w, -1)
		C.close(int(w))
	}
}

fn tk_prefix(b []u8, p string) bool {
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

fn tk_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if tk_prefix(req, 'GET /up ') || tk_prefix(req, 'POST /up ') {
		if !core.queue_takeover(tk_lines, unsafe { nil }) {
			core.append_str(mut out, tk_501) // not takeover-capable: the check fails on the missing 101
			return .close
		}
		core.append_str(mut out, tk_101)
		return .done
	}
	if tk_prefix(req, 'GET /uplarge ') {
		if !core.queue_takeover(tk_lines, unsafe { nil }) {
			core.append_str(mut out, tk_501)
			return .close
		}
		core.append_str(mut out, tk_101)
		unsafe { out.grow_len(tk_large_len) }
		return .done
	}
	watching := tk_prefix(req, 'GET /upfilew ')
	full := tk_prefix(req, 'GET /upfull ')
	if tk_prefix(req, 'GET /upfile ') || watching || full {
		// An upgrade whose response has a body: a region of a file, handed
		// off where the worker takes one, appended where it does not.
		if !core.queue_takeover(tk_lines, unsafe { nil }) {
			core.append_str(mut out, tk_501)
			return .close
		}
		if watching {
			// A watch, and no park: the worker must take it back, whatever
			// becomes of the upgrade.
			mut fds := [2]i32{}
			if C.pipe(&fds[0]) != 0 {
				return .close
			}
			mut sh := unsafe { tk }
			stdatomic.store_i64(&sh.park_w, i64(fds[1]))
			event_loop.watch_fd(int(fds[0]), .readable, tk_park_done, unsafe { nil })
		}
		core.append_str(mut out, tk_101)
		if !full {
			// A small send buffer, so a large region waits for the client.
			small := 4096
			C.setsockopt(client_fd, C.SOL_SOCKET, C.SO_SNDBUF, &small, 4)
		}
		s := unsafe { tk }
		file_fd := int(stdatomic.load_i64(&s.file_fd))
		file_len := stdatomic.load_i64(&s.file_len)
		if !core.queue_file(file_fd, 0, file_len) {
			core.append_file_region(mut out, file_fd, 0, file_len)
		}
		return .done
	}
	if tk_prefix(req, 'GET /plainfile ') {
		// No upgrade: tk_ahead_len bytes of the same file as a response's body.
		core.append_str(mut out, tk_plain_head)
		file_fd := int(stdatomic.load_i64(&unsafe { tk }.file_fd))
		if !core.queue_file(file_fd, 0, tk_ahead_len) {
			core.append_file_region(mut out, file_fd, 0, tk_ahead_len)
		}
		return .done
	}
	if tk_prefix(req, 'GET /busy ') {
		time.sleep(300 * time.millisecond) // the worker reads nothing meanwhile
		core.append_str(mut out, tk_ok)
		return .done
	}
	if tk_prefix(req, 'GET /hold ') {
		if !core.queue_takeover(tk_hold, unsafe { nil }) {
			core.append_str(mut out, tk_501)
			return .close
		}
		core.append_str(mut out, tk_101)
		return .done
	}
	if tk_prefix(req, 'GET /count ') {
		if !core.queue_takeover(tk_count, unsafe { nil }) {
			core.append_str(mut out, tk_501)
			return .close
		}
		core.append_str(mut out, tk_101)
		return .done
	}
	if tk_prefix(req, 'GET /later ') {
		// The upgrade is decided by a continuation (an auth check against an
		// upstream): park on a pipe that is readable at once.
		mut fds := [2]i32{}
		if C.pipe(&fds[0]) != 0 {
			return .close
		}
		one := u8(1)
		C.vanilla_write(int(fds[1]), &one, 1)
		C.close(int(fds[1]))
		event_loop.watch_fd(int(fds[0]), .readable, tk_later, unsafe { nil })
		return .suspend
	}
	core.append_str(mut out, tk_ok)
	return .done
}

// tk_later is GET /later's continuation: it upgrades.
fn tk_later(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	C.close(ready_fd) // the request owns it
	if !core.queue_takeover(tk_lines, unsafe { nil }) {
		core.append_str(mut out, tk_501)
		return .close
	}
	core.append_str(mut out, tk_101)
	return .done
}

// tk_lines is the line protocol (see the top of the file). It answers one
// line per call, so a burst of lines exercises the worker's drain loop.
fn tk_lines(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	mut end := 0
	for end < buf.len && buf[end] != `\n` {
		end++
	}
	if end == buf.len {
		return 0, core.Step.done // a line arrived in part
	}
	line := unsafe { (&buf[0]).vbytes(end) }
	consumed := end + 1
	if line.len == 4 && tk_prefix(line, 'ping') {
		core.append_str(mut out, 'pong\n')
	} else if line.len == 5 && tk_prefix(line, 'close') {
		core.append_str(mut out, 'bye\n')
		return consumed, core.Step.close
	} else if line.len == 4 && tk_prefix(line, 'park') {
		mut fds := [2]i32{}
		if C.pipe(&fds[0]) != 0 {
			return consumed, core.Step.close
		}
		mut s := unsafe { tk }
		stdatomic.store_i64(&s.park_w, i64(fds[1]))
		event_loop.watch_fd(int(fds[0]), .readable, tk_park_done, unsafe { nil })
		return consumed, core.Step.suspend
	} else if (line.len == 6 && tk_prefix(line, 'parkno'))
		|| (line.len == 7 && tk_prefix(line, 'watchno')) {
		// A watch, then one on a fd that is none (a pipe or a timer that
		// failed to open). `parkno` suspends: the park is on the pipe.
		// `watchno` is done: the pipe's watch ends with the call.
		mut fds := [2]i32{}
		if C.pipe(&fds[0]) != 0 {
			return consumed, core.Step.close
		}
		mut s := unsafe { tk }
		stdatomic.store_i64(&s.park_w, i64(fds[1]))
		event_loop.watch_fd(int(fds[0]), .readable, tk_park_done, unsafe { nil })
		event_loop.watch_fd(-1, .readable, tk_park_done, unsafe { nil })
		if line.len == 6 {
			return consumed, core.Step.suspend
		}
		core.append_str(mut out, 'watchno\n')
	} else if line.len == 4 && tk_prefix(line, 'nofd') {
		// Only a watch on a fd that is none: nothing to park on.
		event_loop.watch_fd(-1, .readable, tk_park_done, unsafe { nil })
		core.append_str(mut out, 'nofd\n')
		return consumed, core.Step.suspend
	} else if line.len == 6 && tk_prefix(line, 'retake') {
		// Park on a pipe that is readable at once: the continuation tries to
		// hand the connection over a second time.
		mut fds := [2]i32{}
		if C.pipe(&fds[0]) != 0 {
			return consumed, core.Step.close
		}
		one := u8(1)
		C.vanilla_write(int(fds[1]), &one, 1)
		C.close(int(fds[1]))
		event_loop.watch_fd(int(fds[0]), .readable, tk_retake, unsafe { nil })
		return consumed, core.Step.suspend
	} else if line.len == 7 && tk_prefix(line, 'retakeq') {
		// The same from a park on a fd several connections wait on, as on a
		// pooled database connection: a second caller queues behind the first.
		mut s := unsafe { tk }
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&s.q_r)), .readable, tk_retake_queued,
			unsafe { nil })
		stdatomic.add_i64(&s.q_parked, 1)
		return consumed, core.Step.suspend
	} else if line.len == 5 && tk_prefix(line, 'again') {
		// Not a request handler: the takeover it queues must go nowhere.
		core.queue_takeover(tk_hold, unsafe { nil })
		core.append_str(mut out, 'again\n')
	} else if line.len == 7 && tk_prefix(line, 'nowatch') {
		core.append_str(mut out, 'nowatch\n')
		return consumed, core.Step.suspend // a contract violation, on purpose
	} else if line.len == 4 && tk_prefix(line, 'blob') {
		// A small send buffer, so most of the blob waits in the write buffer.
		small := 4096
		C.setsockopt(client_fd, C.SOL_SOCKET, C.SO_SNDBUF, &small, 4)
		for _ in 0 .. tk_blob_len / 64 {
			core.append_str(mut out, 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n')
		}
		return consumed, core.Step.close
	} else {
		core.append_str(mut out, 'echo:')
		unsafe { out.push_many(line.data, line.len) }
		out << `\n`
	}
	return consumed, core.Step.done
}

// tk_hold is GET /hold's protocol: one frame, which ends at a `!` and is
// echoed whole. Until then its bytes stay in the connection's buffer.
fn tk_hold(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	if buf.len == 0 || buf[buf.len - 1] != `!` {
		return 0, core.Step.done
	}
	unsafe { out.push_many(buf.data, buf.len) }
	return buf.len, core.Step.done
}

// tk_count is GET /count's protocol: frames of tk_count_len bytes, each its own
// number, then a `;`. The first and the middle one park, as `park` does, and
// the last is answered.
fn tk_count(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	if buf.len < tk_count_len {
		return 0, core.Step.done
	}
	mut s := unsafe { tk }
	n := int(stdatomic.load_i64(&s.count))
	stdatomic.store_i64(&s.count, i64(n) + 1)
	got := int(buf[0]) | int(buf[1]) << 8 | int(buf[2]) << 16 | int(buf[3]) << 24
	if got != n || buf[4] != `;` {
		stdatomic.add_i64(&s.miscount, 1)
	}
	if n == 0 || n == tk_count_frames / 2 {
		mut fds := [2]i32{}
		if C.pipe(&fds[0]) != 0 {
			return tk_count_len, core.Step.close
		}
		stdatomic.store_i64(&s.park_w, i64(fds[1]))
		event_loop.watch_fd(int(fds[0]), .readable, tk_park_done, unsafe { nil })
		return tk_count_len, core.Step.suspend
	}
	if n == tk_count_frames - 1 {
		core.append_str(mut out, 'counted\n')
	}
	return tk_count_len, core.Step.done
}

// tk_park_done is `park`'s continuation: it takes the byte, closes the pipe's
// read end (the request owns it) and answers.
fn tk_park_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { tk }
	stdatomic.add_i64(&s.park_runs, 1)
	mut b := u8(0)
	C.vanilla_read(ready_fd, &b, 1)
	C.close(ready_fd)
	core.append_str(mut out, 'resumed\n')
	return .done
}

// tk_retake is `retake`'s continuation: a connection is taken over once, so
// the takeover it queues must go nowhere.
fn tk_retake(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	C.close(ready_fd) // the request owns it
	core.queue_takeover(tk_hold, unsafe { nil })
	core.append_str(mut out, 'retaken\n')
	return .done
}

// tk_retake_queued is `retakeq`'s continuation: it takes its byte from the
// shared pipe (waiting again if it is not there yet) and does what tk_retake
// does. The pipe is the check's: not closed here.
fn tk_retake_queued(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut b := u8(0)
	if C.vanilla_read(ready_fd, &b, 1) != 1 {
		event_loop.watch_fd_persistent(ready_fd, .readable, tk_retake_queued, unsafe { nil })
		return .suspend
	}
	core.queue_takeover(tk_hold, unsafe { nil })
	core.append_str(mut out, 'retaken\n')
	return .done
}

fn tk_config(backend server.IOBackend, limits server.Limits) server.ServerConfig {
	return server.ServerConfig{
		io_multiplexing: backend
		handler:         tk_handler
		workers:         1
		limits:          server.Limits{
			...limits
			max_connections: 4096 // io_uring counts its connections only for a cap
		}
	}
}

// TkClient is a raw client connection that accumulates what it reads.
struct TkClient {
	fd int
mut:
	acc []u8
}

// tk_dial connects and waits for the connection: macOS refuses a send on a
// socket whose connect is still in flight. The fd stays non-blocking.
fn tk_dial(port int) !TkClient {
	fd := transport.dial_tcp('127.0.0.1', port)!
	mut p := C.pollfd{
		fd:     fd
		events: i16(C.POLLOUT)
	}
	C.vanilla_poll(&p, 1, 5000)
	if transport.socket_error(fd) != 0 {
		transport.close_fd(fd)
		return error('connect to 127.0.0.1:${port} failed')
	}
	socket.set_nosigpipe(fd) // no-op outside darwin
	return TkClient{
		fd: fd
	}
}

// tk_up opens a taken-over connection: GET `path`, then the 101.
fn tk_up(port int, path string) !TkClient {
	mut c := tk_dial(port)!
	c.send('GET ' + path + ' HTTP/1.1\r\nHost: x\r\n\r\n')!
	if !c.until(tk_101, 3000) {
		c.close()
		return error('no upgrade: ${c.acc.bytestr()}')
	}
	c.acc.clear()
	return c
}

// send writes all of s, waiting out a full socket buffer, for at most 10 s.
fn (mut c TkClient) send(s string) ! {
	deadline := time.sys_mono_now() + 10 * u64(time.second)
	mut off := 0
	for off < s.len {
		n := C.vanilla_send(c.fd, unsafe { s.str + off }, u64(s.len - off), tk_msg_nosignal)
		if n > 0 {
			off += n
			continue
		}
		if n < 0 && C.errno != C.EAGAIN && C.errno != C.EWOULDBLOCK {
			return error('send failed after ${off} of ${s.len} bytes (errno ${C.errno})')
		}
		if time.sys_mono_now() > deadline {
			return error('send stalled after ${off} of ${s.len} bytes')
		}
		time.sleep(time.millisecond)
	}
}

// until reads until `needle` is in what was read, EOF, or `ms` pass.
fn (mut c TkClient) until(needle string, ms int) bool {
	deadline := time.sys_mono_now() + u64(ms) * 1_000_000
	mut buf := [4096]u8{}
	for {
		if c.acc.bytestr().contains(needle) {
			return true
		}
		n := C.vanilla_recv(c.fd, &buf[0], 4096, tk_msg_dontwait)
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

// eof reads until the server closes (true) or `ms` pass.
fn (mut c TkClient) eof(ms int) bool {
	deadline := time.sys_mono_now() + u64(ms) * 1_000_000
	mut buf := [65536]u8{}
	for time.sys_mono_now() < deadline {
		n := C.vanilla_recv(c.fd, &buf[0], 65536, tk_msg_dontwait)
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
		if n < 0 && C.errno != C.EAGAIN && C.errno != C.EWOULDBLOCK {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

fn (mut c TkClient) close() {
	transport.close_fd(c.fd)
}

// tk_conns_until waits until the server has `want` open connections, for at
// most ms, and returns the count.
fn tk_conns_until(mut h vtest.Harness, want i64, ms int) i64 {
	srv := h.server_ref()
	for _ in 0 .. ms {
		if stdatomic.load_i64(&srv.active_conns.n) == want {
			break
		}
		time.sleep(time.millisecond)
	}
	return stdatomic.load_i64(&srv.active_conns.n)
}

// --- the checks -----------------------------------------------------------------

// The 101 first, then the answer to a line sent in the same write as the
// upgrade request; a line that arrives in two pieces; several lines in one
// write; HTTP/1.1 on another connection of the same server; and .close.
fn check_takeover_serves_frames(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_dial(h.port())!
	defer {
		c.close()
	}
	c.send('GET /up HTTP/1.1\r\nHost: x\r\n\r\none\n')!
	assert c.until('echo:one\n', 3000), '${backend}: the line behind the upgrade request was lost: ${c.acc.bytestr()}'
	assert c.acc.bytestr() == tk_101 + 'echo:one\n', '${backend}: ${c.acc.bytestr()}'
	c.acc.clear()
	c.send('tw')!
	// With one worker, this request is answered after the worker read `tw`.
	mut plain := tk_dial(h.port())!
	plain.send('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
	assert plain.until('\r\n\r\nok', 3000), '${backend}: HTTP/1.1 beside a taken-over connection: ${plain.acc.bytestr()}'
	plain.close()
	assert !c.until('echo:', 100), '${backend}: a line was answered before it was whole: ${c.acc.bytestr()}'
	c.send('o\n')!
	assert c.until('echo:two\n', 3000), '${backend}: ${c.acc.bytestr()}'
	c.acc.clear()
	c.send('ping\nthree\nping\n')!
	assert c.until('pong\necho:three\npong\n', 3000), '${backend}: ${c.acc.bytestr()}'
	c.acc.clear()
	c.send('close\nnever\n')!
	assert c.eof(3000), '${backend}: .close did not close'
	assert c.acc.bytestr() == 'bye\n', '${backend}: ${c.acc.bytestr()}'
	assert tk_conns_until(mut h, 0, 3000) == 0
}

// A taken-over connection's bytes are its protocol's: a frame still arriving
// that reads as an HTTP request head asking for a 100 Continue gets none.
fn check_takeover_bytes_are_not_http(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_up(h.port(), '/hold')!
	defer {
		c.close()
	}
	head := 'POST /x HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\n'
	c.send(head)!
	assert !c.until('HTTP/', 300), '${backend}: HTTP spoken into a taken-over connection: ${c.acc.bytestr()}'
	c.send('!')!
	assert c.until('!', 3000), '${backend}: the frame was not handed over'
	assert c.acc.bytestr() == head + '!', '${backend}: ${c.acc.bytestr()}'
}

// A ConnHandler's .close behind 512 KiB the socket cannot take at once: all
// of it arrives, then the orderly close.
fn check_takeover_close_backpressure(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	c.send('blob\n')!
	time.sleep(100 * time.millisecond) // the blob is appended; its flush waits for this client
	assert c.eof(10_000), '${backend}: the connection did not close'
	assert c.acc.len == tk_blob_len, '${backend}: ${c.acc.len} of ${tk_blob_len} bytes before the close'
	assert tk_conns_until(mut h, 0, 3000) == 0
}

// While parked nothing reaches the ConnHandler; what the client sent is
// handed over, in order, once the continuation is done.
fn check_takeover_park_buffers_frames(backend server.IOBackend) ! {
	tk_reset()
	defer {
		tk_close_park()
	}
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	c.send('first\npark\nbehind\n')!
	assert c.until('echo:first\n', 3000), '${backend}: ${c.acc.bytestr()}'
	time.sleep(50 * time.millisecond)
	c.send('one\ntwo\n')!
	assert !c.until('echo:behind', 200), '${backend}: the ConnHandler ran while parked: ${c.acc.bytestr()}'
	s := unsafe { tk }
	one := u8(1)
	assert C.vanilla_write(int(stdatomic.load_i64(&s.park_w)), &one, 1) == 1
	assert c.until('resumed\necho:behind\necho:one\necho:two\n', 3000), '${backend}: ${c.acc.bytestr()}'
	assert stdatomic.load_i64(&s.park_runs) == 1
	// The socket is the ConnHandler's again.
	c.send('ping\n')!
	assert c.until('two\npong\n', 3000), '${backend}: ${c.acc.bytestr()}'
}

// A parked connection whose client sends a frame and then its FIN closes at
// once: its watch is torn down (the request-owned pipe end closed), the
// continuation never runs, and the frame before the FIN is dropped.
fn check_takeover_fin_while_parked(backend server.IOBackend) ! {
	tk_reset()
	defer {
		tk_close_park()
	}
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	c.send('park\n')!
	time.sleep(50 * time.millisecond) // parked
	c.send('late\n')!
	time.sleep(50 * time.millisecond) // the frame is in, unprocessed
	C.shutdown(c.fd, C.SHUT_WR) // FIN behind it
	sw := time.new_stopwatch()
	assert c.eof(3000), '${backend}: a parked connection whose peer left was not closed'
	assert sw.elapsed().milliseconds() < 1000
	assert c.acc.len == 0, '${backend}: ${c.acc.bytestr()}'
	assert tk_conns_until(mut h, 0, 3000) == 0
	s := unsafe { tk }
	assert stdatomic.load_i64(&s.park_runs) == 0, '${backend}: the continuation of a closed park ran'
	one := u8(1)
	wrote := C.vanilla_write(int(stdatomic.load_i64(&s.park_w)), &one, 1)
	assert wrote < 0 && C.errno == C.EPIPE, '${backend}: the parked watch fd is still open'
}

// The same with more in front of the FIN than the sockets hold: the worker has to
// read it to meet the FIN.
fn check_takeover_fin_behind_many_frames(backend server.IOBackend) ! {
	tk_reset()
	defer {
		tk_close_park()
	}
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	small := 16384
	C.setsockopt(c.fd, C.SOL_SOCKET, C.SO_SNDBUF, &small, 4)
	c.send('park\n')!
	time.sleep(50 * time.millisecond) // parked
	c.send('late\n'.repeat(1024 * 1024))!
	C.shutdown(c.fd, C.SHUT_WR)
	assert c.eof(5000), '${backend}: a parked connection whose peer left was not closed'
	assert c.acc.len == 0, '${backend}: ${c.acc.bytestr()}'
	assert tk_conns_until(mut h, 0, 3000) == 0
	assert stdatomic.load_i64(&unsafe { tk }.park_runs) == 0, '${backend}: the continuation of a closed park ran'
}

// Many frames sent while the connection is parked, more behind them while the
// ConnHandler takes those, and parks among them: each is answered once, in order.
fn check_takeover_frames_across_parks(backend server.IOBackend) ! {
	tk_reset()
	defer {
		tk_close_park()
	}
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	s := unsafe { tk }
	one := u8(1)
	mut want := []u8{}
	mut n := 0
	for round in 0 .. 20 {
		mut frames := []u8{}
		core.append_str(mut frames, 'park\n')
		core.append_str(mut want, 'resumed\n')
		for _ in 0 .. 1500 {
			line := 'line ${n} ' + 'x'.repeat(n % 41)
			core.append_str(mut frames, line + '\n')
			core.append_str(mut want, 'echo:' + line + '\n')
			n++
		}
		runs := stdatomic.load_i64(&s.park_runs)
		assert runs == round
		// Cut anywhere: a line arrives in two pieces.
		cut := frames.len - 700 - round * 13
		c.send(frames[..cut].bytestr())!
		for _ in 0 .. 3000 {
			if stdatomic.load_i64(&s.park_w) >= 0 {
				break
			}
			time.sleep(time.millisecond)
		}
		w := int(stdatomic.load_i64(&s.park_w))
		assert w >= 0, '${backend}: round ${round} did not park'
		if round % 2 == 0 {
			time.sleep(5 * time.millisecond) // the frames are in
		}
		stdatomic.store_i64(&s.park_w, -1)
		assert C.vanilla_write(w, &one, 1) == 1
		C.close(w)
		c.send(frames[cut..].bytestr())!
		last := 'echo:line ${n - 1} ' + 'x'.repeat((n - 1) % 41) + '\n'
		assert c.until(last, 5000), '${backend}: round ${round}: ${c.acc.len} bytes of ${want.len}'
	}
	assert c.acc == want, '${backend}: the answers are not those of the frames, in order'
}

// A .close behind what the socket cannot take at once, for a client that writes
// 16 MiB before it reads: the worker reads on, and the client gets all of it.
fn check_takeover_close_reads_on(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	c.send('blob\n')!
	c.send('never\n'.repeat(16 * 1024 * 1024 / 6))!
	assert c.eof(10_000), '${backend}: the connection did not close'
	assert c.acc.len == tk_blob_len, '${backend}: ${c.acc.len} of ${tk_blob_len} bytes before the close'
	assert tk_conns_until(mut h, 0, 3000) == 0
}

// The upgrade response's own size is no flood.
fn check_takeover_large_upgrade(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_dial(h.port())!
	defer {
		c.close()
	}
	c.send('GET /uplarge HTTP/1.1\r\nHost: x\r\n\r\nping\n')!
	total := tk_101.len + tk_large_len + 'pong\n'.len
	mut buf := [65536]u8{}
	deadline := time.sys_mono_now() + 10 * u64(time.second)
	for c.acc.len < total && time.sys_mono_now() < deadline {
		n := C.vanilla_recv(c.fd, &buf[0], 65536, tk_msg_dontwait)
		if n > 0 {
			unsafe { c.acc.push_many(&buf[0], n) }
		} else if n == 0 {
			break
		} else {
			time.sleep(time.millisecond)
		}
	}
	assert c.acc.len == total, '${backend}: ${c.acc.len} of ${total} bytes'
	c.acc.clear()
	c.send('ping\n')!
	assert c.until('pong\n', 3000), '${backend}: closed after its upgrade'
}

// .suspend without a watch: nothing would resume the connection, so what was
// appended goes out, then the close.
fn check_takeover_suspend_without_watch(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	c.send('before\nnowatch\nafter\n')!
	assert c.eof(3000), '${backend}: a suspend that armed no watch left the connection open'
	assert c.acc.bytestr() == 'echo:before\nnowatch\n', '${backend}: ${c.acc.bytestr()}'
	assert tk_conns_until(mut h, 0, 3000) == 0
}

// A bare EOF from the peer closes a taken-over connection.
fn check_takeover_peer_eof(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	c.send('ping\n')!
	assert c.until('pong\n', 3000)
	C.shutdown(c.fd, C.SHUT_WR)
	assert c.eof(3000), '${backend}: the peer left and the connection stayed'
	assert tk_conns_until(mut h, 0, 3000) == 0
}

// An upgrade decided by a continuation (the handler parked first): the 101,
// then the line sent behind the request goes to the ConnHandler. And a
// takeover queued from the head of a streamed upload is refused with a 400.
fn check_takeover_from_continuation_and_streamed_head(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_dial(h.port())!
	defer {
		c.close()
	}
	c.send('GET /later HTTP/1.1\r\nHost: x\r\n\r\nbehind\n')!
	assert c.until('echo:behind\n', 3000), '${backend}: ${c.acc.bytestr()}'
	assert c.acc.bytestr() == tk_101 + 'echo:behind\n', '${backend}: ${c.acc.bytestr()}'
	c.send('ping\n')!
	assert c.until('pong\n', 3000)
	mut u := tk_dial(h.port())!
	defer {
		u.close()
	}
	head := 'POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: ' + tk_big_len.str() + '\r\n\r\n'
	u.send(head)!
	// Enough of the body to fill the read buffer (8 KiB on every backend), so
	// the head is streamed, and no more: what arrives after the close is answered
	// with a reset, and a Windows client then loses even the 400 it has already
	// received.
	u.send('b'.repeat(8 * 1024 - head.len))!
	assert u.eof(5000), '${backend}: a takeover from a streamed head left the connection open'
	got := u.acc.bytestr()
	assert got.contains(' 400 '), '${backend}: ${got#[..200]}'
	// The handler's 101 is on the wire ahead of the 400 (the worker cannot
	// take it back), but the connection is not taken over: nothing is echoed.
	assert !got.contains('echo:'), '${backend}: ${got#[..200]}'
}

// With read_timeout_ms 300 (the idle budget too): a taken-over connection is
// not idle-reaped; a frame that arrives in two pieces arms a deadline that
// goes once the frame is whole; and a frame stalled half-way is closed,
// silently (a 408 would be garbage in its protocol).
fn check_takeover_deadlines(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{
		read_timeout_ms: 300
	}))!
	defer {
		h.stop()
	}
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	time.sleep(900 * time.millisecond) // three idle budgets
	c.send('ping\n')!
	assert c.until('pong\n', 3000), '${backend}: a taken-over connection was idle-reaped'
	c.acc.clear()
	c.send('par')!
	time.sleep(100 * time.millisecond)
	c.send('tial\n')!
	assert c.until('echo:partial\n', 3000), '${backend}: ${c.acc.bytestr()}'
	c.acc.clear()
	time.sleep(900 * time.millisecond) // the partial frame's deadline has long passed
	c.send('ping\n')!
	assert c.until('pong\n', 3000), '${backend}: closed by the deadline of a frame that completed'
	c.acc.clear()
	c.send('stalled')!
	sw := time.new_stopwatch()
	assert c.eof(3000), '${backend}: a frame stalled half-way was not reaped'
	took := sw.elapsed().milliseconds()
	assert took >= 250 && took < 2000, '${backend}: reaped after ${took} ms'
	assert c.acc.len == 0, '${backend}: bytes for a reaped taken-over connection: ${c.acc.bytestr()}'
}

// A frame larger than a request may be (Limits.max_request_bytes) can never
// complete: the connection is closed, as HTTP answers 413.
fn check_takeover_frame_over_ceiling(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{
		max_request_bytes: 64 * 1024
	}))!
	defer {
		h.stop()
	}
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	c.send('x'.repeat(256 * 1024)) or {} // no line end; the server closes under it
	assert c.eof(5000), '${backend}: a frame past the ceiling kept its connection'
	assert !c.acc.bytestr().contains('echo:')
	assert tk_conns_until(mut h, 0, 3000) == 0
}

// A peer that sends frames and never reads an answer: once more than
// core.max_pending_write_bytes are owed to it, it is closed.
fn check_takeover_flood(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	// 4 KiB lines, each echoed with 5 bytes more: nothing is read here.
	line := 'f'.repeat(4095) + '\n'
	chunk := line.repeat(16)
	srv := h.server_ref()
	deadline := time.sys_mono_now() + 20 * u64(time.second)
	mut sent := 0
	for stdatomic.load_i64(&srv.active_conns.n) > 0 && time.sys_mono_now() < deadline {
		n := C.vanilla_send(c.fd, chunk.str, u64(chunk.len), tk_msg_nosignal)
		if n > 0 {
			sent += n
			continue
		}
		if n < 0 && C.errno != C.EAGAIN && C.errno != C.EWOULDBLOCK {
			break // reset under the send: closed
		}
		time.sleep(time.millisecond)
	}
	assert tk_conns_until(mut h, 0, 3000) == 0, '${backend}: a flooding peer kept its connection after ${sent} bytes'
	assert sent > core.max_pending_write_bytes
}

// --- kqueue (macOS) ----------------------------------------------------------
// On macOS `IOBackend` has the single member `kqueue` (= 0), so the casts keep
// this file compiling on every OS (tests/backend_behaviors_test.v does the
// same).

// A takeover queued by a ConnHandler is dropped: the slot is the worker's,
// and nothing but a request's answer hands a connection over. Left there, it
// would be installed on the connection of the next request that worker
// answers, another client's, whose bytes would then be read as this
// protocol's. That client gets its answers and stays on HTTP/1.1.
fn check_takeover_queued_by_conn_handler_is_dropped(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut a := tk_up(h.port(), '/up')!
	defer {
		a.close()
	}
	a.send('again\n')!
	assert a.until('again\n', 3000), '${backend}: ${a.acc.bytestr()}'
	a.acc.clear()
	mut b := tk_dial(h.port())!
	defer {
		b.close()
	}
	b.send('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
	assert b.until(tk_ok, 3000), '${backend}: ${b.acc.bytestr()}'
	b.send('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
	assert b.until(tk_ok + tk_ok, 2000), "${backend}: a takeover queued by a ConnHandler took the next client's connection over: ${b.acc.bytestr()}"
	assert b.acc.bytestr() == tk_ok + tk_ok, '${backend}: ${b.acc.bytestr()}'
	// And the connection that called it keeps its own protocol.
	a.send('ping\n')!
	assert a.until('pong\n', 3000), '${backend}: ${a.acc.bytestr()}'
}

fn check_takeover_burst_behind_a_park(backend server.IOBackend) ! {
	tk_reset()
	mut s := unsafe { tk }
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut burst := []u8{cap: tk_count_frames * tk_count_len}
	for n in 0 .. tk_count_frames {
		burst << u8(n)
		burst << u8(n >> 8)
		burst << u8(n >> 16)
		burst << u8(n >> 24)
		burst << `;`
	}
	mut c := tk_up(h.port(), '/count')!
	defer {
		c.close()
	}
	mut other := tk_dial(h.port())!
	defer {
		other.close()
	}
	c.send(burst[..burst.len - 2].bytestr())!
	for resumed in 1 .. 3 {
		sw := time.new_stopwatch()
		for stdatomic.load_i64(&s.park_w) < 0 && sw.elapsed().milliseconds() < tk_count_ms {
			time.sleep(time.millisecond)
		}
		time.sleep(50 * time.millisecond) // what the client sent is buffered
		b := u8(1)
		w := int(stdatomic.load_i64(&s.park_w))
		stdatomic.store_i64(&s.park_w, -1) // before the write: the worker may park again right after it
		assert C.vanilla_write(w, &b, 1) == 1, '${backend}: no park ${resumed}'
		C.close(w)
		time.sleep(5 * time.millisecond) // the worker is in the burst
		other.acc.clear()
		other.send('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
		assert other.until(tk_ok, tk_count_ms), '${backend}: a burst of small frames held the worker'
	}
	c.send(burst[burst.len - 2..].bytestr())!
	assert c.until('counted\n', tk_count_ms), '${backend}: ${stdatomic.load_i64(&s.count)} frames of ${tk_count_frames}'
	assert stdatomic.load_i64(&s.miscount) == 0
}

// tk_start_takeover is an on_worker_start that queues a takeover: no request
// is being answered, so it must go nowhere. It also watches the check's pipe
// with no client (tk_bg_takeover).
fn tk_start_takeover(worker_state voidptr, mut event_loop core.EventLoop) {
	core.queue_takeover(tk_hold, unsafe { nil })
	s := unsafe { tk }
	event_loop.watch_fd(int(stdatomic.load_i64(&s.bg_r)), .readable, tk_bg_takeover,
		unsafe { nil })
}

// tk_bg_takeover is that clientless watch's continuation: it queues a
// takeover too, and is done (the worker closes the pipe's read end).
fn tk_bg_takeover(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	core.queue_takeover(tk_hold, unsafe { nil })
	mut s := unsafe { tk }
	stdatomic.add_i64(&s.bg_runs, 1)
	return .done
}

// The same where no request is being answered at all: in on_worker_start,
// and in the continuation of a watch with no client. The next client of that
// worker stays on HTTP/1.1 after each.
fn check_takeover_queued_with_no_client_is_dropped(backend server.IOBackend) ! {
	tk_reset()
	mut fds := [2]i32{}
	assert C.pipe(&fds[0]) == 0
	mut s := unsafe { tk }
	stdatomic.store_i64(&s.bg_r, i64(fds[0]))
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         tk_handler
		workers:         1
		on_worker_start: tk_start_takeover
	})!
	defer {
		h.stop()
		C.close(int(fds[1]))
	}
	two := 'GET / HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n'
	mut b := tk_dial(h.port())!
	defer {
		b.close()
	}
	b.send(two)!
	assert b.until(tk_ok + tk_ok, 3000), "${backend}: a takeover queued by on_worker_start took the first client's connection over: ${b.acc.bytestr()}"
	// The watch armed there runs now, with no client.
	one := [u8(`x`)]!
	assert C.vanilla_write(int(fds[1]), &one[0], 1) == 1
	for _ in 0 .. 3000 {
		if stdatomic.load_i64(&s.bg_runs) == 1 {
			break
		}
		time.sleep(time.millisecond)
	}
	assert stdatomic.load_i64(&s.bg_runs) == 1, '${backend}: the clientless watch did not run'
	mut c := tk_dial(h.port())!
	defer {
		c.close()
	}
	c.send(two)!
	assert c.until(tk_ok + tk_ok, 3000), "${backend}: a takeover queued by a clientless watch took the next client's connection over: ${c.acc.bytestr()}"
}

// tk_with_fin sends `reqs` and the FIN while the worker is busy with another
// client's request, so it reads both in one pass, and returns what came back
// before the close.
fn tk_with_fin(backend server.IOBackend, port int, reqs string) !string {
	mut busy := tk_dial(port)!
	defer {
		busy.close()
	}
	busy.send('GET /busy HTTP/1.1\r\nHost: x\r\n\r\n')!
	time.sleep(100 * time.millisecond) // the worker is inside /busy
	mut c := tk_dial(port)!
	defer {
		c.close()
	}
	c.send(reqs)!
	C.shutdown(c.fd, C.SHUT_WR)
	assert c.eof(3000), '${backend}: the connection of a peer that left stayed open'
	assert busy.until(tk_ok, 3000)
	return c.acc.bytestr()
}

// An upgrade request whose FIN arrives with it gets its switching response
// before the close, and so does a request pipelined ahead of it: what is
// already appended goes out, as on an HTTP connection (RFC 9112 section 9.6).
fn check_takeover_request_with_fin(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	up := 'GET /up HTTP/1.1\r\nHost: x\r\n\r\n'
	alone := tk_with_fin(backend, h.port(), up)!
	assert alone == tk_101, '${backend}: an upgrade request with its FIN: ${alone}'
	behind := tk_with_fin(backend, h.port(), 'GET / HTTP/1.1\r\nHost: x\r\n\r\n' + up)!
	assert behind == tk_ok + tk_101, '${backend}: a GET, an upgrade and the FIN: ${behind}'
	lines := tk_with_fin(backend, h.port(), up + 'one\n')!
	assert lines == tk_101 + 'echo:one\n', '${backend}: an upgrade, a line and the FIN: ${lines}'
	assert tk_conns_until(mut h, 0, 3000) == 0
}

// With read_timeout_ms 300: a client that keeps sending, each write ending
// one frame and starting the next, never leaves the buffer empty. Every
// frame completes well inside its budget, so the connection lives on past
// several of them; the deadline is the frame's, not the stream's.
fn check_takeover_deadline_is_per_frame(backend server.IOBackend) ! {
	tk_reset()
	mut h := vtest.start(tk_config(backend, server.Limits{
		read_timeout_ms: 300
	}))!
	defer {
		h.stop()
	}
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	c.send('a')!
	for _ in 0 .. 12 { // 1.2 s: four budgets
		time.sleep(100 * time.millisecond)
		c.send('a\na') or { break }
	}
	c.send('a\n') or {}
	assert c.until('echo:aa\n'.repeat(13), 3000), '${backend}: reaped while its frames completed: ${c.acc.len} bytes, ${c.acc.bytestr().count('echo:')} frames answered'
	// The deadline still reaps a frame that stalls.
	c.send('stalled')!
	assert c.eof(3000), '${backend}: a frame stalled half-way was not reaped'
}

// tk_file_run asks GET `path` for `length` bytes of the fixture and sends a
// line behind the upgrade: with `apart`, once the server has had time to
// start on the file (which then waits for the client, who has read only the
// 101 so far); otherwise in the same write as the request. The answer must
// be the 101, the region and the line's echo, in that order and nothing else.
fn tk_file_run(backend server.IOBackend, port int, path string, length int, apart bool) ! {
	mut s := unsafe { tk }
	stdatomic.store_i64(&s.file_len, length)
	mut c := tk_dial(port)!
	defer {
		c.close()
	}
	req := 'GET ' + path + ' HTTP/1.1\r\nHost: x\r\n\r\n'
	if apart {
		c.send(req)!
		time.sleep(200 * time.millisecond)
		c.send('one\n')!
		time.sleep(200 * time.millisecond)
	} else {
		c.send(req + 'one\n')!
	}
	want := tk_101.len + length + 'echo:one\n'.len
	deadline := time.sys_mono_now() + u64(30) * 1_000_000_000
	mut buf := []u8{len: 64 * 1024}
	mut quiet := 0
	for quiet < 100 && time.sys_mono_now() < deadline {
		n := C.vanilla_recv(c.fd, buf.data, u64(buf.len), tk_msg_dontwait)
		if n > 0 {
			unsafe { c.acc.push_many(buf.data, n) }
			quiet = 0
			continue
		}
		if n == 0 {
			break
		}
		if c.acc.len >= want {
			quiet++ // all of it is here: anything more would follow at once
		}
		time.sleep(time.millisecond)
	}
	assert c.acc.len == want, '${backend}: ${length} bytes of file, apart=${apart}: ${c.acc.len} bytes read, ${want} expected'
	assert c.acc[..tk_101.len].bytestr() == tk_101
	mut at := tk_101.len
	for at < tk_101.len + length && c.acc[at] == `f` {
		at++
	}
	assert at == tk_101.len + length, "${backend}: ${length} bytes of file, apart=${apart}: byte ${at - tk_101.len} of the region is not the file's: ${c.acc[at..].bytestr().limit(40)}"
	assert c.acc[at..].bytestr() == 'echo:one\n', '${backend}: after the region: ${c.acc[at..].bytestr().limit(40)}'
}

// The upgrade response's file region goes out whole before what the
// ConnHandler appends: with the line in the same write as the request (its
// echo is appended before the first flush), and with a region too large for
// the socket, still on its way when the line arrives.
fn check_takeover_follows_its_file_region(backend server.IOBackend) ! {
	tk_reset()
	path := os.join_path(os.temp_dir(), 'vanilla_tk_file_${os.getpid()}.bin')
	os.write_file(path, 'f'.repeat(tk_big_len))!
	mut f := os.open(path)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut s := unsafe { tk }
	stdatomic.store_i64(&s.file_fd, f.fd)
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	tk_file_run(backend, h.port(), '/upfile', 64, false)!
	tk_file_run(backend, h.port(), '/upfile', tk_big_len, false)!
	tk_file_run(backend, h.port(), '/upfile', tk_big_len, true)!
}

// tk_fixture writes a file of `length` bytes, all `f`, opens it and makes it
// GET /upfile's. The caller closes it and removes it.
fn tk_fixture(length int) !(os.File, string) {
	path := os.join_path(os.temp_dir(), 'vanilla_tk_file_${os.getpid()}_${length}.bin')
	os.write_file(path, 'f'.repeat(length))!
	f := os.open(path)!
	mut s := unsafe { tk }
	stdatomic.store_i64(&s.file_fd, f.fd)
	return f, path
}

// tk_file_then_close asks for an upgrade whose response the worker sends and
// then closes: GET `path` for `length` bytes of the fixture (`have` of which
// exist), with a line behind it. What comes back is the 101 and the bytes
// that exist, then the close; the line is never answered.
fn tk_file_then_close(backend server.IOBackend, port int, path string, length int, have int) ! {
	mut s := unsafe { tk }
	stdatomic.store_i64(&s.file_len, length)
	mut c := tk_dial(port)!
	defer {
		c.close()
	}
	c.send('GET ' + path + ' HTTP/1.1\r\nHost: x\r\n\r\none\n')!
	assert c.eof(15000), '${backend}: ${path}, ${length} bytes: still open after ${c.acc.len} bytes'
	got := c.acc.bytestr()
	assert got.len == tk_101.len + have, '${backend}: ${path}, ${length} bytes: ${got.len} bytes read, ${tk_101.len + have} expected'
	assert got == tk_101 + 'f'.repeat(have), '${backend}: ${path}, ${length} bytes: not the 101 and the file'
}

// The file region of an upgrade's response and the limits on a peer that
// does not read (the worker reads the region into the write buffer, where
// those limits look). A region of the largest size it reads in,
// core.max_pending_write_bytes, with a frame in the same read as the
// request: the frame is answered behind the region, which is a response's
// body and not answers left unread. A region one byte larger is not read
// in: the response goes out whole, then the connection closes, and it was
// never taken over. The send buffer keeps its default size here (GET
// /upfull): 8 MiB through 4 KiB of it took seconds. A worker that sends
// before it runs the ConnHandler may have less than the cap left by then;
// check_takeover_file_behind_a_response holds it above the cap.
fn check_takeover_file_region_and_the_limits(backend server.IOBackend) ! {
	tk_reset()
	max := core.max_pending_write_bytes
	mut f, path := tk_fixture(max + 1)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	tk_file_run(backend, h.port(), '/upfull', max, false)!
	tk_file_then_close(backend, h.port(), '/upfull', max + 1, max + 1)!
	assert tk_conns_until(mut h, 0, 3000) == 0
}

// An upgrade with a file region of the largest size, pipelined behind a
// response that is still going out, with a frame in the same write, from a
// client that reads nothing at first: far more than
// core.max_pending_write_bytes is unsent when the ConnHandler runs, and all
// of it is HTTP's. The frame is answered, behind every byte of it.
fn check_takeover_file_behind_a_response(backend server.IOBackend) ! {
	tk_reset()
	max := core.max_pending_write_bytes
	mut f, path := tk_fixture(max)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut s := unsafe { tk }
	stdatomic.store_i64(&s.file_len, max)
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut c := tk_dial(h.port())!
	defer {
		c.close()
	}
	c.send('GET /plainfile HTTP/1.1\r\nHost: x\r\n\r\nGET /upfull HTTP/1.1\r\nHost: x\r\n\r\none\n')!
	time.sleep(300 * time.millisecond)
	want := tk_plain_head + 'f'.repeat(tk_ahead_len) + tk_101 + 'f'.repeat(max) + 'echo:one\n'
	deadline := time.sys_mono_now() + u64(30) * 1_000_000_000
	for c.acc.len < want.len && time.sys_mono_now() < deadline {
		if c.eof(50) {
			break
		}
	}
	assert c.acc.len == want.len, '${backend}: a file upgrade behind a response: ${c.acc.len} bytes read, ${want.len} expected'
	assert c.acc.bytestr() == want, '${backend}: a file upgrade behind a response: the bytes are out of order'
}

// An upgrade whose response hands a file region off and whose request
// arrives with its FIN: the region goes out whole before the close, as an
// HTTP response's does (RFC 9112 section 9.6).
fn check_takeover_file_with_fin(backend server.IOBackend) ! {
	tk_reset()
	mut f, path := tk_fixture(tk_big_len)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut s := unsafe { tk }
	stdatomic.store_i64(&s.file_len, tk_big_len)
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	got := tk_with_fin(backend, h.port(), 'GET /upfile HTTP/1.1\r\nHost: x\r\n\r\n')!
	assert got.len == tk_101.len + tk_big_len, '${backend}: an upgrade with a file and its FIN: ${got.len} bytes read, ${tk_101.len + tk_big_len} expected'
	assert got == tk_101 + 'f'.repeat(tk_big_len)
	assert tk_conns_until(mut h, 0, 3000) == 0
}

// A connection is taken over once. The continuation of a ConnHandler's park
// that queues a takeover changes nothing: the connection keeps its
// ConnHandler (tk_hold would answer nothing to `ping`). The same for two
// connections parked on one shared fd and resumed by one write, the second
// from behind the first.
fn check_takeover_happens_once(backend server.IOBackend) ! {
	tk_reset()
	mut fds := [2]i32{}
	assert C.pipe(&fds[0]) == 0
	C.fcntl(int(fds[0]), C.F_SETFL, C.O_NONBLOCK) // a continuation that finds no byte parks again
	mut s := unsafe { tk }
	stdatomic.store_i64(&s.q_r, i64(fds[0]))
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
		C.close(int(fds[0]))
		C.close(int(fds[1]))
	}
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	c.send('retake\n')!
	assert c.until('retaken\n', 3000), '${backend}: the park did not resume: ${c.acc.bytestr()}'
	c.send('ping\n')!
	assert c.until('retaken\npong\n', 3000), "${backend}: a parked ConnHandler's continuation handed its connection over again: ${c.acc.bytestr()}"
	mut a := tk_up(h.port(), '/up')!
	defer {
		a.close()
	}
	mut b := tk_up(h.port(), '/up')!
	defer {
		b.close()
	}
	tk_park_queued(mut a, 1)!
	tk_park_queued(mut b, 2)!
	two := [u8(`a`), `b`]!
	assert C.vanilla_write(int(fds[1]), &two[0], 2) == 2
	tk_still_lines(backend, mut a)!
	tk_still_lines(backend, mut b)!
}

// tk_park_queued parks q's ConnHandler on the shared pipe (`retakeq`) and
// waits until `want` connections are parked there.
fn tk_park_queued(mut q TkClient, want i64) ! {
	mut s := unsafe { tk }
	q.send('retakeq\n')!
	for _ in 0 .. 3000 {
		if stdatomic.load_i64(&s.q_parked) == want {
			break
		}
		time.sleep(time.millisecond)
	}
	assert stdatomic.load_i64(&s.q_parked) == want
}

// tk_still_lines: after its park on the shared pipe ended, q still speaks the
// line protocol.
fn tk_still_lines(backend server.IOBackend, mut q TkClient) ! {
	assert q.until('retaken\n', 3000), '${backend}: a park on the shared fd did not resume: ${q.acc.bytestr()}'
	q.send('ping\n')!
	assert q.until('retaken\npong\n', 3000), '${backend}: the continuation of a park on a shared fd handed its connection over again: ${q.acc.bytestr()}'
}

// An upgrade's handler that armed a watch and returned .done, with a file
// region that comes short (the file ends before it): the connection closes
// once what is there is out, and the watch goes with the request: the worker
// closes the fd it watched (the request's own), which the pipe's other end
// sees as a hang-up, and its continuation never runs.
fn check_takeover_short_file_takes_its_watch_back(backend server.IOBackend) ! {
	tk_reset()
	mut f, path := tk_fixture(64 * 1024)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	tk_file_then_close(backend, h.port(), '/upfilew', 64 * 1024 + 100, 64 * 1024)!
	assert tk_conns_until(mut h, 0, 3000) == 0
	s := unsafe { tk }
	gone := tk_park_pipe_gone()
	runs := stdatomic.load_i64(&s.park_runs)
	tk_close_park()
	assert gone, '${backend}: the watch of a request that was over is still there, with its fd open'
	assert runs == 0, '${backend}: a watch armed by a request that was over fired ${runs} time(s)'
}

// tk_park_pipe_gone reports whether the worker closed the read end of the
// last `park` pipe, which is how it ends a watch on a fd the request owns:
// the write end then reports a hang-up.
fn tk_park_pipe_gone() bool {
	s := unsafe { tk }
	mut p := C.pollfd{
		fd:     int(stdatomic.load_i64(&s.park_w))
		events: i16(C.POLLOUT)
	}
	C.vanilla_poll(&p, 1, 1000)
	return int(p.revents) & (C.POLLHUP | C.POLLERR) != 0
}

// A watch on a fd that is none (-1) is no watch (#415): a
// ConnHandler that watched a pipe before it in the same call still has that
// watch, and the worker reads it after the call as if the second call had not
// been made.
//   - .suspend: the connection parks on the pipe, and resumes from it;
//   - .done: the pipe's watch ends with the call (its fd is closed), and the
//     continuation never runs;
//   - nothing carries from one call of a burst to the next: a call that only
//     watches -1 and suspends, right behind one that watched a pipe, has
//     nothing to park on, and the connection closes.
fn check_takeover_watch_then_no_fd(backend server.IOBackend) ! {
	tk_reset()
	defer {
		tk_close_park()
	}
	mut h := vtest.start(tk_config(backend, server.Limits{}))!
	defer {
		h.stop()
	}
	mut s := unsafe { tk }
	mut c := tk_up(h.port(), '/up')!
	defer {
		c.close()
	}
	c.send('first\nparkno\nbehind\n')!
	assert c.until('echo:first\n', 3000), '${backend}: ${c.acc.bytestr()}'
	assert !c.eof(300), '${backend}: parked on a pipe, then a watch on -1: the connection closed (${c.acc.bytestr()})'
	assert c.acc.bytestr() == 'echo:first\n', '${backend}: the ConnHandler ran while parked: ${c.acc.bytestr()}'
	assert !tk_park_pipe_gone(), '${backend}: the watch on -1 ended the park on the pipe'
	one := u8(1)
	assert C.vanilla_write(int(stdatomic.load_i64(&s.park_w)), &one, 1) == 1
	assert c.until('resumed\necho:behind\n', 3000), '${backend}: ${c.acc.bytestr()}'
	assert stdatomic.load_i64(&s.park_runs) == 1
	tk_close_park()
	// .done: the watch on the pipe ends, and the socket is still the
	// ConnHandler's.
	c.send('watchno\nping\n')!
	assert c.until('watchno\npong\n', 3000), '${backend}: ${c.acc.bytestr()}'
	assert tk_park_pipe_gone(), '${backend}: a watch its ConnHandler did not park on is still there, with its fd open'
	assert stdatomic.load_i64(&s.park_runs) == 1
	tk_close_park()
	// The next call of the same burst starts with no watch.
	c.send('watchno\nnofd\nafter\n')!
	assert c.eof(3000), '${backend}: a suspend with only a watch on -1 left the connection open'
	assert c.acc.bytestr().ends_with('pong\nwatchno\nnofd\n'), '${backend}: ${c.acc.bytestr()}'
	assert tk_park_pipe_gone()
	assert stdatomic.load_i64(&s.park_runs) == 1
	assert tk_conns_until(mut h, 0, 3000) == 0
}

fn tk_skip() bool {
	$if tinyc {
		eprintln('[test] takeover is inert under tcc; skipping')
		return true
	}
	return false
}

fn test_kqueue_takeover_serves_frames() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_serves_frames(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_bytes_are_not_http() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_bytes_are_not_http(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_close_backpressure() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_close_backpressure(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_park_buffers_frames() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_park_buffers_frames(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_burst_behind_a_park() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_burst_behind_a_park(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_fin_while_parked() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_fin_while_parked(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_suspend_without_watch() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_suspend_without_watch(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_peer_eof() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_peer_eof(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_from_continuation_and_streamed_head() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_from_continuation_and_streamed_head(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_deadlines() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_deadlines(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_frame_over_ceiling() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_frame_over_ceiling(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_follows_its_file_region() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_follows_its_file_region(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_queued_by_conn_handler_is_dropped() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_queued_by_conn_handler_is_dropped(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_queued_with_no_client_is_dropped() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_queued_with_no_client_is_dropped(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_request_with_fin() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_request_with_fin(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_deadline_is_per_frame() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_deadline_is_per_frame(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_flood() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_flood(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_file_region_and_the_limits() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_file_region_and_the_limits(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_file_behind_a_response() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_file_behind_a_response(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_file_with_fin() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_file_with_fin(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_happens_once() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_happens_once(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_watch_then_no_fd() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_watch_then_no_fd(unsafe { server.IOBackend(0) })!
		}
	}
}

fn test_kqueue_takeover_short_file_takes_its_watch_back() ! {
	$if macos {
		if !tk_skip() {
			check_takeover_short_file_takes_its_watch_back(unsafe { server.IOBackend(0) })!
		}
	}
}

// --- epoll (Linux) -----------------------------------------------------------

fn test_epoll_takeover_serves_frames() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_serves_frames(.epoll)!
		}
	}
}

fn test_epoll_takeover_bytes_are_not_http() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_bytes_are_not_http(.epoll)!
		}
	}
}

fn test_epoll_takeover_close_backpressure() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_close_backpressure(.epoll)!
		}
	}
}

fn test_epoll_takeover_park_buffers_frames() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_park_buffers_frames(.epoll)!
		}
	}
}

fn test_epoll_takeover_burst_behind_a_park() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_burst_behind_a_park(.epoll)!
		}
	}
}

fn test_epoll_takeover_fin_while_parked() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_fin_while_parked(.epoll)!
		}
	}
}

fn test_epoll_takeover_fin_behind_many_frames() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_fin_behind_many_frames(.epoll)!
		}
	}
}

fn test_epoll_takeover_frames_across_parks() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_frames_across_parks(.epoll)!
		}
	}
}

fn test_epoll_takeover_close_reads_on() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_close_reads_on(.epoll)!
		}
	}
}

fn test_epoll_takeover_large_upgrade() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_large_upgrade(.epoll)!
		}
	}
}

fn test_epoll_takeover_suspend_without_watch() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_suspend_without_watch(.epoll)!
		}
	}
}

fn test_epoll_takeover_peer_eof() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_peer_eof(.epoll)!
		}
	}
}

fn test_epoll_takeover_from_continuation_and_streamed_head() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_from_continuation_and_streamed_head(.epoll)!
		}
	}
}

fn test_epoll_takeover_deadlines() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_deadlines(.epoll)!
		}
	}
}

fn test_epoll_takeover_frame_over_ceiling() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_frame_over_ceiling(.epoll)!
		}
	}
}

fn test_epoll_takeover_queued_by_conn_handler_is_dropped() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_queued_by_conn_handler_is_dropped(.epoll)!
		}
	}
}

fn test_epoll_takeover_queued_with_no_client_is_dropped() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_queued_with_no_client_is_dropped(.epoll)!
		}
	}
}

fn test_epoll_takeover_watch_then_no_fd() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_watch_then_no_fd(.epoll)!
		}
	}
}

fn test_epoll_takeover_request_with_fin() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_request_with_fin(.epoll)!
		}
	}
}

fn test_epoll_takeover_deadline_is_per_frame() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_deadline_is_per_frame(.epoll)!
		}
	}
}

fn test_epoll_takeover_flood() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_flood(.epoll)!
		}
	}
}

fn test_epoll_takeover_follows_its_file_region() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_follows_its_file_region(.epoll)!
		}
	}
}

fn test_epoll_takeover_file_region_and_the_limits() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_file_region_and_the_limits(.epoll)!
		}
	}
}

fn test_epoll_takeover_short_file_takes_its_watch_back() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_short_file_takes_its_watch_back(.epoll)!
		}
	}
}

fn test_epoll_takeover_file_behind_a_response() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_file_behind_a_response(.epoll)!
		}
	}
}

fn test_epoll_takeover_file_with_fin() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_file_with_fin(.epoll)!
		}
	}
}

fn test_epoll_takeover_happens_once() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_happens_once(.epoll)!
		}
	}
}

// --- iocp (Windows) ----------------------------------------------------------

fn test_iocp_takeover_serves_frames() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_serves_frames(.iocp)!
		}
	}
}

fn test_iocp_takeover_bytes_are_not_http() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_bytes_are_not_http(.iocp)!
		}
	}
}

fn test_iocp_takeover_close_backpressure() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_close_backpressure(.iocp)!
		}
	}
}

fn test_iocp_takeover_park_buffers_frames() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_park_buffers_frames(.iocp)!
		}
	}
}

fn test_iocp_takeover_burst_behind_a_park() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_burst_behind_a_park(.iocp)!
		}
	}
}

fn test_iocp_takeover_fin_while_parked() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_fin_while_parked(.iocp)!
		}
	}
}

fn test_iocp_takeover_suspend_without_watch() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_suspend_without_watch(.iocp)!
		}
	}
}

fn test_iocp_takeover_peer_eof() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_peer_eof(.iocp)!
		}
	}
}

fn test_iocp_takeover_from_continuation_and_streamed_head() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_from_continuation_and_streamed_head(.iocp)!
		}
	}
}

fn test_iocp_takeover_deadlines() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_deadlines(.iocp)!
		}
	}
}

fn test_iocp_takeover_frame_over_ceiling() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_frame_over_ceiling(.iocp)!
		}
	}
}

fn test_iocp_takeover_follows_its_file_region() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_follows_its_file_region(.iocp)!
		}
	}
}

fn test_iocp_takeover_queued_by_conn_handler_is_dropped() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_queued_by_conn_handler_is_dropped(.iocp)!
		}
	}
}

fn test_iocp_takeover_queued_with_no_client_is_dropped() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_queued_with_no_client_is_dropped(.iocp)!
		}
	}
}

fn test_iocp_takeover_request_with_fin() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_request_with_fin(.iocp)!
		}
	}
}

fn test_iocp_takeover_deadline_is_per_frame() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_deadline_is_per_frame(.iocp)!
		}
	}
}

fn test_iocp_takeover_flood() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_flood(.iocp)!
		}
	}
}

fn test_iocp_takeover_file_region_and_the_limits() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_file_region_and_the_limits(.iocp)!
		}
	}
}

fn test_iocp_takeover_file_with_fin() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_file_with_fin(.iocp)!
		}
	}
}

fn test_iocp_takeover_happens_once() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_happens_once(.iocp)!
		}
	}
}

fn test_iocp_takeover_watch_then_no_fd() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_watch_then_no_fd(.iocp)!
		}
	}
}

fn test_iocp_takeover_short_file_takes_its_watch_back() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_short_file_takes_its_watch_back(.iocp)!
		}
	}
}

fn test_iocp_takeover_file_behind_a_response() ! {
	$if windows {
		if !tk_skip() {
			check_takeover_file_behind_a_response(.iocp)!
		}
	}
}

// --- io_uring (Linux) ---------------------------------------------------------
// Without the checks of a file region that waits behind the upgrade response:
// core.queue_file answers false there.

fn test_iouring_takeover_serves_frames() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_serves_frames(.io_uring)!
		}
	}
}

fn test_iouring_takeover_bytes_are_not_http() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_bytes_are_not_http(.io_uring)!
		}
	}
}

fn test_iouring_takeover_close_backpressure() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_close_backpressure(.io_uring)!
		}
	}
}

fn test_iouring_takeover_park_buffers_frames() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_park_buffers_frames(.io_uring)!
		}
	}
}

fn test_iouring_takeover_fin_while_parked() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_fin_while_parked(.io_uring)!
		}
	}
}

fn test_iouring_takeover_fin_behind_many_frames() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_fin_behind_many_frames(.io_uring)!
		}
	}
}

fn test_iouring_takeover_frames_across_parks() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_frames_across_parks(.io_uring)!
		}
	}
}

fn test_iouring_takeover_close_reads_on() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_close_reads_on(.io_uring)!
		}
	}
}

fn test_iouring_takeover_large_upgrade() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_large_upgrade(.io_uring)!
		}
	}
}

fn test_iouring_takeover_suspend_without_watch() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_suspend_without_watch(.io_uring)!
		}
	}
}

fn test_iouring_takeover_peer_eof() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_peer_eof(.io_uring)!
		}
	}
}

fn test_iouring_takeover_from_continuation_and_streamed_head() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_from_continuation_and_streamed_head(.io_uring)!
		}
	}
}

fn test_iouring_takeover_deadlines() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_deadlines(.io_uring)!
		}
	}
}

fn test_iouring_takeover_frame_over_ceiling() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_frame_over_ceiling(.io_uring)!
		}
	}
}

fn test_iouring_takeover_queued_by_conn_handler_is_dropped() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_queued_by_conn_handler_is_dropped(.io_uring)!
		}
	}
}

fn test_iouring_takeover_queued_with_no_client_is_dropped() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_queued_with_no_client_is_dropped(.io_uring)!
		}
	}
}

fn test_iouring_takeover_watch_then_no_fd() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_watch_then_no_fd(.io_uring)!
		}
	}
}

fn test_iouring_takeover_request_with_fin() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_request_with_fin(.io_uring)!
		}
	}
}

fn test_iouring_takeover_deadline_is_per_frame() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_deadline_is_per_frame(.io_uring)!
		}
	}
}

fn test_iouring_takeover_flood() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_flood(.io_uring)!
		}
	}
}

fn test_iouring_takeover_file_with_fin() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_file_with_fin(.io_uring)!
		}
	}
}

fn test_iouring_takeover_happens_once() ! {
	$if linux {
		if !tk_skip() {
			check_takeover_happens_once(.io_uring)!
		}
	}
}
