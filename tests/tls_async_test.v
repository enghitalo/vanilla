// vtest build: vanilla_tls?
// HTTPS connections on the worker's own state machine and reactor, on the three
// backends that serve TLS: epoll on Linux (backend_epoll/tls_conn_linux.c.v),
// kqueue on macOS (server/tls_darwin.c.v) and IOCP on Windows
// (server/tls_windows.c.v). What the old TLS worker could
// not do, over TLS:
//   * .suspend: a request parked on a watch is answered by its continuation,
//     and the requests pipelined behind it after it, in order;
//   * park deadlines: Limits.park_timeout_ms answers a hung park with 504;
//   * several requests parked on one fd (a pooled connection) are answered
//     in the order they parked, each with its own reply;
//   * a file body (core.queue_file, or the bytes where the worker refuses
//     the hand-off) pipelined behind a parked request goes out whole after
//     the continuation's answer, whether the park completed or timed out;
//   * a parked request's client leaving cleanly (close_notify, then FIN) is
//     noticed at once, while one that pipelined a request and then a FIN is
//     answered when the park ends;
//   * on_worker_start: a clientless timer watch armed on every worker;
//   * takeover and server push: a line protocol over TLS, a post from the
//     test thread delivered through the mailbox, and .closed exactly once;
//   * a .close sends all of its response, then closes, whatever the socket
//     takes per write (vanilla#275: one best-effort write before);
//   * a large upload is streamed (drained) rather than buffered, and
//     Expect: 100-continue gets its interim 100 before the body;
//   * a request pipelined behind a large file the worker could not send at
//     once is held until the file is out (no read deadline meanwhile), and
//     an Expect: 100-continue head held so, or read while parked, gets its
//     100 once it is its turn;
//   * an upgrade request that arrives with the end of the client's stream
//     (a close_notify, or a bare FIN) still gets its switching response, and
//     the response pipelined before it;
//   * a client that dies in the middle of something it was sending (its last
//     bytes and a bare FIN arrive together) is noticed, with no timeout set,
//     and leaves nothing for Server.drain() to wait for;
//   * a client that is always some MiB behind gets every byte, in order: the
//     worker moves what waits in its write buffer (vanilla#479) while Mbed TLS
//     holds a record that has to be retried;
//   * an upload waits, unread, while more than core.max_pending_write_bytes are
//     owed to its client, and is answered once they are out (vanilla#506, kqueue);
//   * event_loop.conn_id (vanilla#350): one id per connection, in its
//     requests and their continuations, and another for the next one.
// Each case runs over userspace Mbed TLS (set_ktls(false)) and, when the
// `tls` kernel module is loaded, over kTLS.
//
// kqueue runs the cases its worker has the features for (test_kqueue_*):
// .suspend, park deadlines, several requests on one fd, a parked request's
// client, on_worker_start, takeover and push, conn_id, a .close, streamed
// uploads and Expect: 100-continue. File regions (core.queue_file) are the
// epoll and IOCP workers' (the kqueue worker refuses one on HTTPS), so their
// cases are test_epoll_* and test_iocp_* alone.
//
//   v -cc gcc -d vanilla_tls test tests/tls_async_test.v
//
// The client is vlib's net.openssl, as in tls_timeouts_test.v (not
// net.mbedtls: its bundled Mbed TLS clashes with the -lmbedtls the server
// links). Its read timeout is only a hang backstop.
import os
import time
import net.openssl
import server
import core
import tls
import sync
import sync.stdatomic
import testkit
import transport
import vtest

$if linux {
	#include <sys/eventfd.h>
	#include <sys/timerfd.h>
}

#flag windows -I @VMODROOT/testkit/windows
#include <fcntl.h>
#include <sys/socket.h>
#include <netinet/tcp.h>
#include <unistd.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.eventfd(initval u32, flags int) int
fn C.timerfd_create(clockid int, flags int) int
fn C.timerfd_settime(fd int, flags int, new_value voidptr, old_value voidptr) int
fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.close(fd int) int
fn C.pipe(fds &i32) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.shutdown(fd int, how int) int

const ta_backstop = time.Duration(5 * time.second)
const ta_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok'
const ta_parked = 'HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: keep-alive\r\n\r\nparked'
const ta_waited = 'HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: keep-alive\r\n\r\nwaited'
const ta_504 = 'HTTP/1.1 504 Gateway Timeout\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n'
const ta_pooled_head = 'HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: keep-alive\r\n\r\n'
const ta_much_len = 5 * 1024 * 1024
const ta_parts = 32
const ta_a_part_len = 256 * 1024 // of `parts`
const ta_much_upload = 1_200_000 // streamed, and small enough to wait in the sockets
const ta_much_head = 'HTTP/1.1 200 OK\r\nContent-Length: ${ta_much_len}\r\n\r\n'
const ta_up = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nup'
const ta_100 = 'HTTP/1.1 100 Continue\r\n\r\n'
const ta_101 = 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: lines\r\nConnection: Upgrade\r\n\r\n'
const ta_count_head = 'HTTP/1.1 200 OK\r\nContent-Length: '
// The body of GET /close: far more than one write of a 4 KiB send buffer.
const ta_close_len = 512 * 1024
const ta_close_head = 'HTTP/1.1 200 OK\r\nContent-Length: 524288\r\nConnection: close\r\n\r\n'
// The answer to `wait` (ta_lines).
const ta_woke_len = 40_000
// The answer to `more` (ta_lines).
const ta_more_len = 1 << 20
// An upload large enough to be streamed (backend_epoll's sm_stream_body_above
// is 1 MiB) rather than buffered.
const ta_upload_len = 3 * 1024 * 1024
// The answer to POST /big: two are more than core.max_pending_write_bytes and
// what the sockets hold.
const ta_big_len = 6 * 1024 * 1024
const ta_big_head = 'HTTP/1.1 200 OK\r\nContent-Length: 6291456\r\n\r\n'
// GET /file: a 12 MiB sparse file handed to the worker (core.queue_file),
// larger than the 8 MiB pending-write cap.
const ta_file_len = 12 << 20
const ta_file_head = 'HTTP/1.1 200 OK\r\nContent-Length: 12582912\r\nConnection: keep-alive\r\n\r\n'
// GET /part: the first 4 MiB of GET /file's file, under the pending-write cap
// (8 MiB) for the worker that is handed the bytes instead of the region.
const ta_part_len = 4 << 20
const ta_part_head = 'HTTP/1.1 200 OK\r\nContent-Length: 4194304\r\nConnection: keep-alive\r\n\r\n'
const ta_expect_head = 'POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n'
// How long a client that stops reading waits for the worker to park (only
// reaching the park depends on it).
const ta_park_wait = time.Duration(200 * time.millisecond)
// GET /nap answers ta_ok after keeping the worker busy this long: what the
// other connections send meanwhile is all there when it next looks at them.
const ta_nap = time.Duration(300 * time.millisecond)
// check_tls_upload_tail_in_its_own_record: the last two TLS records of the
// upload. The first is shorter than any read the worker makes while it
// drains a body, so that read comes back short.
const ta_tail_first = 1000
const ta_tail_last = 10

// TaShared is what the handlers and the test thread share: atomics, and the
// push registry under its mutex.
struct TaShared {
mut:
	hang_r   i64 = -1 // the read end of a pipe nobody writes: GET /hang parks on it
	hang_w   i64 = -1
	wait_w   i64 = -1 // the write end of the pipe the last GET /wait parks on: the test's to write and close
	pool_r   i64 = -1 // the read end of the pipe every GET /pooled parks on, as on a pooled connection
	pooled   i64 // GET /pooled requests that parked
	tick_w   i64 = -1 // off Linux: the write end of the pipe on_worker_start's watch reads (ta_send_ticks)
	file_fd  i64 = -1 // GET /file's sparse file (ta_file)
	resumes  i64 // continuation runs of GET /park
	timeouts i64 // continuation runs of GET /hang with event_loop.timed_out()
	closed   i64 // .closed notifications of push subscriptions
	more     i64 // bytes that `more` lines were answered with
	parts    i64 // left to send, of the last `parts`
	big      i64 // POST /big answered
	mu       &sync.Mutex = sync.new_mutex()
	handle   core.ConnHandle // the latest subscription, for the test to post to
}

const ta = &TaShared{}

// TaWorker is one worker's state: its on_worker_start timer's ticks.
struct TaWorker {
mut:
	ticks i64
}

fn ta_state() voidptr {
	return voidptr(&TaWorker{})
}

fn ta_prefix(b []u8, p string) bool {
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

// ta_dec appends n's decimal digits (n >= 0).
fn ta_dec(mut out []u8, n i64) {
	if n >= 10 {
		ta_dec(mut out, n / 10)
	}
	out << u8(`0` + n % 10)
}

// ta_ready_fd is an fd that is readable at once, for a request to park on and
// its continuation to close: an eventfd on Linux, elsewhere the read end of a
// pipe that holds a byte.
fn ta_ready_fd() int {
	$if linux {
		return C.eventfd(1, C.EFD_CLOEXEC | C.EFD_NONBLOCK)
	} $else {
		mut fds := [2]i32{}
		C.pipe(&fds[0])
		one := u8(1)
		C.vanilla_write(int(fds[1]), &one, 1)
		C.close(int(fds[1]))
		return int(fds[0])
	}
}

fn ta_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if ta_prefix(req, 'GET /park ') {
		// An fd that is readable at once: the continuation runs on the
		// worker's next pass, after the requests behind this one were read.
		efd := ta_ready_fd()
		event_loop.watch_fd(efd, .readable, ta_park_done, unsafe { nil })
		return .suspend
	}
	if ta_prefix(req, 'GET /parkid ') {
		// GET /park whose continuation reports the connection's id.
		efd := ta_ready_fd()
		event_loop.watch_fd(efd, .readable, ta_parked_id, unsafe { nil })
		return .suspend
	}
	if ta_prefix(req, 'GET /id ') {
		ta_id_report(mut out, event_loop.conn_id(), client_fd)
		return .done
	}
	if ta_prefix(req, 'GET /nap ') {
		time.sleep(ta_nap)
		core.append_str(mut out, ta_ok)
		return .done
	}
	if ta_prefix(req, 'GET /hang ') {
		s := unsafe { ta }
		event_loop.watch_fd(int(stdatomic.load_i64(&s.hang_r)), .readable, ta_hang_done,
			unsafe { nil })
		return .suspend
	}
	if ta_prefix(req, 'GET /pooled ') {
		// Parks on the one fd every such request shares: the app's, kept open
		// across requests (a pooled connection that carries pipelined queries).
		mut s := unsafe { ta }
		stdatomic.add_i64(&s.pooled, 1)
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&s.pool_r)), .readable,
			ta_pooled_done, unsafe { nil })
		return .suspend
	}
	if ta_prefix(req, 'GET /file ') {
		s := unsafe { ta }
		fd := int(stdatomic.load_i64(&s.file_fd))
		core.append_str(mut out, ta_file_head)
		if !core.queue_file(fd, 0, ta_file_len) {
			core.append_file_region(mut out, fd, 0, ta_file_len) // a tcc build
		}
		return .done
	}
	if ta_prefix(req, 'GET /part ') {
		s := unsafe { ta }
		fd := int(stdatomic.load_i64(&s.file_fd))
		core.append_str(mut out, ta_part_head)
		if !core.queue_file(fd, 0, ta_part_len) {
			core.append_file_region(mut out, fd, 0, ta_part_len) // kqueue over TLS, or a tcc build
		}
		return .done
	}
	if ta_prefix(req, 'GET /bytes ') {
		// The size of GET /part, from memory: it waits in the write buffer, and
		// the request behind it is served meanwhile.
		core.append_str(mut out, ta_part_head)
		old := out.len
		unsafe {
			out.grow_len(ta_part_len)
			vmemset(&out[old], `b`, ta_part_len)
		}
		return .done
	}
	if ta_prefix(req, 'GET /wait ') {
		// Parks on a fresh pipe until the test writes it (or the client goes).
		mut fds := [2]i32{}
		C.pipe(&fds[0])
		mut s := unsafe { ta }
		stdatomic.store_i64(&s.wait_w, i64(fds[1]))
		event_loop.watch_fd(int(fds[0]), .readable, ta_wait_done, unsafe { nil })
		return .suspend
	}
	if ta_prefix(req, 'GET /ticks ') {
		// The count as the body, then the close: the client reads to the end.
		w := unsafe { &TaWorker(worker_state) }
		mut body := []u8{cap: 20}
		ta_dec(mut body, w.ticks)
		core.append_str(mut out, ta_count_head)
		ta_dec(mut out, body.len)
		core.append_str(mut out, '\r\nConnection: close\r\n\r\n')
		out << body
		return .close
	}
	if ta_prefix(req, 'GET /close ') {
		// A small send buffer: the response leaves in many writes.
		small := 4096
		C.setsockopt(client_fd, C.SOL_SOCKET, C.SO_SNDBUF, &small, 4)
		core.append_str(mut out, ta_close_head)
		old := out.len
		unsafe {
			out.grow_len(ta_close_len)
			vmemset(&out[old], `c`, ta_close_len)
		}
		return .close
	}
	if ta_prefix(req, 'POST /much ') {
		// A streamed upload with a large answer.
		core.append_str(mut out, ta_much_head)
		unsafe { out.grow_len(ta_much_len) }
		return .done
	}
	if ta_prefix(req, 'POST /up ') {
		// The head of a streamed upload (or a small buffered one): answered
		// once the body is drained.
		core.append_str(mut out, ta_up)
		return .done
	}
	if ta_prefix(req, 'POST /big ') {
		mut s := unsafe { ta }
		stdatomic.add_i64(&s.big, 1)
		core.append_str(mut out, ta_big_head)
		old := out.len
		unsafe {
			out.grow_len(ta_big_len)
			vmemset(&out[old], `u`, ta_big_len)
		}
		return .done
	}
	if ta_prefix(req, 'GET /sub ') {
		if !core.queue_takeover(ta_lines, unsafe { nil }) {
			core.append_str(mut out, 'HTTP/1.1 501 Not Implemented\r\nContent-Length: 0\r\n\r\n')
			return .close
		}
		h := event_loop.subscribe(ta_wake, unsafe { nil })
		mut s := unsafe { ta }
		s.mu.lock()
		s.handle = h
		s.mu.unlock()
		core.append_str(mut out, ta_101)
		core.append_str(mut out, if h.is_nil() { 'nosub\n' } else { 'sub\n' })
		return .done
	}
	core.append_str(mut out, ta_ok)
	return .done
}

fn ta_park_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut tmp := [8]u8{}
	C.vanilla_read(ready_fd, &tmp[0], 8)
	C.close(ready_fd) // the request owns it
	mut s := unsafe { ta }
	stdatomic.add_i64(&s.resumes, 1)
	core.append_str(mut out, ta_parked)
	return .done
}

fn ta_parked_id(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut tmp := [8]u8{}
	C.vanilla_read(ready_fd, &tmp[0], 8)
	C.close(ready_fd) // the request owns it
	ta_id_report(mut out, event_loop.conn_id(), -1)
	return .done
}

// ta_id_report appends a response whose body is `id=<conn_id> fd=<fd>#` (no
// fd for a continuation's).
fn ta_id_report(mut out []u8, id u64, fd int) {
	mut body := []u8{cap: 48}
	core.append_str(mut body, 'id=')
	ta_dec(mut body, i64(id))
	if fd >= 0 {
		core.append_str(mut body, ' fd=')
		ta_dec(mut body, fd)
	}
	body << `#`
	core.append_str(mut out, ta_count_head)
	ta_dec(mut out, body.len)
	core.append_str(mut out, '\r\n\r\n')
	out << body
}

fn ta_wait_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut tmp := [1]u8{}
	C.vanilla_read(ready_fd, &tmp[0], 1)
	C.close(ready_fd) // the request owns the read end
	core.append_str(mut out, ta_waited)
	return .done
}

// ta_file opens GET /file's sparse file once (the fd stays open for the test
// binary's life).
fn ta_file() ! {
	mut s := unsafe { ta }
	if stdatomic.load_i64(&s.file_fd) >= 0 {
		return
	}
	path := os.join_path(os.temp_dir(), 'vanilla_tls_async_${os.getpid()}.bin')
	os.write_file(path, '')!
	os.truncate(path, u64(ta_file_len))!
	fd := C.open(&char(path.str), C.O_RDONLY)
	testkit.remove_open(path, fd)!
	if fd < 0 {
		return error('cannot open ${path}')
	}
	stdatomic.store_i64(&s.file_fd, i64(fd))
}

// ta_slow_dial is ta_dial with the client's receive buffer pinned small, so a
// client that is not reading leaves the worker parked mid-file.
fn ta_slow_dial(port int) !&openssl.SSLConn {
	mut c := ta_dial(port)!
	small := 32 * 1024
	C.setsockopt(c.handle, C.SOL_SOCKET, C.SO_RCVBUF, &small, 4)
	return c
}

// ta_write_together writes `first` and `last`, one TLS record each, so that
// they reach the server in the same segment. On Linux they are corked. On
// macOS the cork is TCP_NOPUSH, and clearing it sends nothing (what it holds
// would wait for a timer): `last`, written after it is cleared, carries
// `first` along. Windows has no cork: the one worker is in another
// connection's GET /nap meanwhile, and finds both when it next looks.
fn ta_write_together(port int, mut c openssl.SSLConn, first []u8, last []u8) ! {
	$if windows {
		mut busy := ta_dial(port)!
		busy.write_string('GET /nap HTTP/1.1\r\nHost: x\r\n\r\n')!
		time.sleep(ta_nap / 3) // the worker is in the nap
		c.write(first)!
		c.write(last)!
		ta_read_n(mut busy, ta_ok.len)
		busy.shutdown() or {}
		return
	}
	mut v := 1
	$if macos {
		C.setsockopt(c.handle, C.IPPROTO_TCP, C.TCP_NOPUSH, &v, sizeof(v))
		c.write(first)!
		v = 0
		C.setsockopt(c.handle, C.IPPROTO_TCP, C.TCP_NOPUSH, &v, sizeof(v))
		c.write(last)!
	} $else $if !windows {
		C.setsockopt(c.handle, C.IPPROTO_TCP, C.TCP_CORK, &v, sizeof(v))
		c.write(first)!
		c.write(last)!
		v = 0
		C.setsockopt(c.handle, C.IPPROTO_TCP, C.TCP_CORK, &v, sizeof(v))
	}
}

// ta_close_wait closes the last GET /wait pipe's write end.
fn ta_close_wait() {
	mut s := unsafe { ta }
	w := stdatomic.load_i64(&s.wait_w)
	if w >= 0 {
		stdatomic.store_i64(&s.wait_w, -1)
		C.close(int(w))
	}
}

// ta_active is the server's count of open connections.
fn ta_active(mut h vtest.Harness) i64 {
	srv := h.server_ref()
	return stdatomic.load_i64(&srv.active_conns.n)
}

// ta_pooled_done reads its reply off the shared fd, one byte, and answers
// with it. With no reply there yet (the one before it took the readiness) it
// keeps waiting, as a pooled query's continuation does.
fn ta_pooled_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut b := [1]u8{}
	if C.vanilla_read(ready_fd, &b[0], 1) != 1 {
		if ready_fd_error {
			core.append_str(mut out, ta_504)
			return .done
		}
		event_loop.watch_fd_persistent(ready_fd, .readable, ta_pooled_done, unsafe { nil })
		return .suspend
	}
	core.append_str(mut out, ta_pooled_head)
	out << b[0]
	return .done
}

fn ta_hang_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if event_loop.timed_out() {
		mut s := unsafe { ta }
		stdatomic.add_i64(&s.timeouts, 1)
		core.append_str(mut out, ta_504)
		return .done
	}
	core.append_str(mut out, ta_ok) // never: nobody writes the pipe
	return .done
}

// ta_lines is the taken-over protocol: `ping` -> `pong`, `close` closes,
// `wait` waits on a pipe that the test writes (ta.wait_w) without parking the
// connection, `hold` parks it on one, `more` gets the next ta_more_len bytes of
// a pattern, anything else is echoed.
fn ta_lines(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	mut consumed := 0
	for {
		mut end := consumed
		for end < buf.len && buf[end] != `\n` {
			end++
		}
		if end == buf.len {
			break
		}
		line := unsafe { (&buf[consumed]).vbytes(end - consumed) }
		consumed = end + 1
		if line.len == 4 && ta_prefix(line, 'ping') {
			core.append_str(mut out, 'pong\n')
		} else if line.len == 5 && ta_prefix(line, 'close') {
			core.append_str(mut out, 'bye\n')
			return consumed, core.Step.close
		} else if line.len == 4 && ta_prefix(line, 'wait') {
			mut fds := [2]i32{}
			C.pipe(&fds[0])
			mut s := unsafe { ta }
			stdatomic.store_i64(&s.wait_w, i64(fds[1]))
			ok := event_loop.watch_fd_stream(int(fds[0]), .readable, ta_stream_done, voidptr(ta))
			core.append_str(mut out, if ok { 'waiting\n' } else { 'refused\n' })
		} else if line.len == 4 && ta_prefix(line, 'hold') {
			mut fds := [2]i32{}
			C.pipe(&fds[0])
			mut s := unsafe { ta }
			stdatomic.store_i64(&s.wait_w, i64(fds[1]))
			event_loop.watch_fd(int(fds[0]), .readable, ta_held, unsafe { nil })
			return consumed, core.Step.suspend
		} else if line.len == 5 && ta_prefix(line, 'parts') {
			stdatomic.store_i64(&unsafe { ta }.parts, ta_parts)
			ta_part(mut out, mut event_loop)
		} else if line.len == 4 && ta_prefix(line, 'more') {
			small := 64 * 1024 // what waits does so in the write buffer
			C.setsockopt(client_fd, C.SOL_SOCKET, C.SO_SNDBUF, &small, 4)
			mut s := unsafe { ta }
			at := int(stdatomic.load_i64(&s.more))
			out << []u8{len: ta_more_len, init: u8((at + index) % 251)}
			stdatomic.store_i64(&s.more, i64(at + ta_more_len))
		} else {
			core.append_str(mut out, 'echo:')
			unsafe { out.push_many(line.data, line.len) }
			out << `\n`
		}
	}
	return consumed, core.Step.done
}

// ta_part sends one of the parts that `parts` asked for, and the next one once it
// is out.
fn ta_part(mut out []u8, mut event_loop core.EventLoop) {
	old := out.len
	unsafe {
		out.grow_len(ta_a_part_len)
		vmemset(&out[old], `p`, ta_a_part_len)
	}
	if stdatomic.sub_i64(&unsafe { ta }.parts, 1) > 0 {
		event_loop.wake_on_flush()
	}
}

// ta_held ends a `hold`.
fn ta_held(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	C.close(ready_fd)
	core.append_str(mut out, 'held\n')
	return .done
}

// ta_stream_done answers a `wait`, with more than one TLS record.
fn ta_stream_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if event_loop.reason() == .ready {
		C.close(ready_fd)
		for _ in 0 .. ta_woke_len - 1 {
			out << `w`
		}
		out << `\n`
	}
	return .done
}

// ta_wake is the subscription's wake fn: a post's data goes out as a line.
fn ta_wake(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	match event_loop.reason() {
		.posted {
			core.append_str(mut out, 'push:')
			data := event_loop.post_data()
			unsafe { out.push_many(data.data, data.len) }
			out << `\n`
		}
		.flushed {
			ta_part(mut out, mut event_loop)
		}
		.closed {
			mut s := unsafe { ta }
			stdatomic.add_i64(&s.closed, 1)
		}
		else {}
	}
	return .done
}

// ta_tick is on_worker_start's timer: count its expirations (a busy worker
// reads several at once), re-arm (it is periodic).
fn ta_tick(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut expirations := u64(0)
	C.vanilla_read(ready_fd, &expirations, 8)
	mut w := unsafe { &TaWorker(worker_state) }
	w.ticks += i64(expirations)
	event_loop.watch_fd(ready_fd, .readable, ta_tick, unsafe { nil })
	return .suspend
}

// ta_on_worker_start arms the worker's clientless watch: on Linux a 10 ms
// periodic timerfd. Elsewhere there is no timerfd: the watch is on the read
// end of a pipe, and the check writes the ticks itself (ta_send_ticks), one
// 8-byte count each, as a timerfd's read gives.
fn ta_on_worker_start(worker_state voidptr, mut el core.EventLoop) {
	$if linux {
		tfd := C.timerfd_create(C.CLOCK_MONOTONIC, C.TFD_CLOEXEC | C.TFD_NONBLOCK)
		mut spec := [4]i64{}
		spec[1] = 10_000_000 // it_interval: 10 ms
		spec[3] = 10_000_000 // it_value: first tick in 10 ms
		C.timerfd_settime(tfd, 0, unsafe { voidptr(&spec[0]) }, unsafe { nil })
		el.watch_fd(tfd, .readable, ta_tick, unsafe { nil })
	} $else {
		mut fds := [2]i32{}
		if C.pipe(&fds[0]) != 0 {
			return
		}
		C.fcntl(int(fds[0]), C.F_SETFL, C.fcntl(int(fds[0]), C.F_GETFL, 0) | C.O_NONBLOCK)
		mut s := unsafe { ta }
		stdatomic.store_i64(&s.tick_w, i64(fds[1]))
		el.watch_fd(int(fds[0]), .readable, ta_tick, unsafe { nil })
	}
}

// ta_send_ticks is the timer off Linux: n ticks written to the pipe the one
// worker's on_worker_start watch reads, once that worker has armed it (it
// starts on its own thread, after ta_start returns).
fn ta_send_ticks(n int) {
	$if !linux {
		s := unsafe { ta }
		for _ in 0 .. 2000 {
			if stdatomic.load_i64(&s.tick_w) >= 0 {
				break
			}
			time.sleep(time.millisecond)
		}
		one := u64(1)
		for _ in 0 .. n {
			C.vanilla_write(int(stdatomic.load_i64(&s.tick_w)), &one, 8)
			time.sleep(time.millisecond)
		}
	}
}

// ta_ktls_runs is [false] (userspace Mbed TLS only), or [false, true] when the
// kernel can take record crypto (the `tls` module is loaded).
fn ta_ktls_runs() []bool {
	return if os.exists('/proc/net/tls_stat') { [false, true] } else { [false] }
}

// ta_start serves ta_handler over HTTPS on `workers` workers of `backend`,
// each with its on_worker_start watch and a push mailbox.
fn ta_start(backend server.IOBackend, ktls bool, workers int, limits server.Limits) !&vtest.Harness {
	// The openssl client writes without MSG_NOSIGNAL: a write to a connection
	// the server already closed must fail that call, not end the test binary.
	os.signal_ignore(.pipe)
	cfg := tls.new_self_signed()!
	if !ktls {
		cfg.set_ktls(false)
	}
	mut s := unsafe { ta }
	stdatomic.store_i64(&s.resumes, 0)
	stdatomic.store_i64(&s.timeouts, 0)
	stdatomic.store_i64(&s.closed, 0)
	stdatomic.store_i64(&s.tick_w, -1)
	$if linux {
		return vtest.start(server.ServerConfig{
			io_multiplexing:    backend
			workers:            workers
			tls_config:         cfg
			handler:            ta_handler
			make_state:         ta_state
			on_worker_start:    ta_on_worker_start
			push_mailbox_slots: 64
			limits:             limits
		})
	} $else {
		return vtest.start(server.ServerConfig{
			io_multiplexing:    backend
			workers:            workers
			tls_config:         cfg
			handler:            ta_handler
			make_state:         ta_state
			on_worker_start:    ta_on_worker_start
			push_mailbox_slots: 64
			limits:             limits
		})
	}
}

fn ta_dial(port int) !&openssl.SSLConn {
	mut c := openssl.new_ssl_conn(validate: false)!
	c.dial('127.0.0.1', port)!
	c.set_read_timeout(ta_backstop)
	return c
}

// ta_read_n reads until `n` bytes arrived (fewer if the connection ends or
// the backstop fires) and returns them.
fn ta_read_n(mut c openssl.SSLConn, n int) string {
	return ta_read_bytes(mut c, n).bytestr()
}

// ta_read_bytes is ta_read_n without the string: for the large bodies.
fn ta_read_bytes(mut c openssl.SSLConn, n int) []u8 {
	mut acc := []u8{cap: n}
	mut buf := []u8{len: 64 * 1024}
	for acc.len < n {
		k := c.read(mut buf) or { break }
		if k <= 0 {
			break
		}
		acc << buf[..k]
	}
	return acc
}

// ta_read_until_close reads until the server closes the connection (or the
// backstop fires) and returns what arrived.
fn ta_read_until_close(mut c openssl.SSLConn) string {
	mut acc := []u8{}
	mut buf := []u8{len: 64 * 1024}
	for {
		k := c.read(mut buf) or { break }
		if k <= 0 {
			break
		}
		acc << buf[..k]
	}
	return acc.bytestr()
}

// A parked request is answered by its continuation, and the two requests
// pipelined behind it in the same write are answered after it, in order. A
// second round on the same connection checks it is back at a request
// boundary. (The old TLS worker closed any connection whose handler suspended.)
fn check_tls_suspend_answers_and_pipelined_requests_follow(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_dial(h.port())!
		burst := 'GET /park HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n'
		want := ta_parked + ta_ok + ta_ok
		for round in 0 .. 2 {
			c.write_string(burst)!
			got := ta_read_n(mut c, want.len)
			assert got == want, 'ktls=${ktls} round ${round}: got ${got}'
		}
		s := unsafe { ta }
		resumes := stdatomic.load_i64(&s.resumes)
		c.shutdown() or {}
		h.stop()
		assert resumes == 2, 'ktls=${ktls}: the continuation ran ${resumes} times'
	}
}

// A park whose fd never becomes ready ends at Limits.park_timeout_ms: the
// continuation runs once with timed_out() and its 504 goes out over TLS.
fn check_tls_park_deadline_answers_504(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut fds := [2]i32{}
		assert C.pipe(&fds[0]) == 0
		mut s := unsafe { ta }
		stdatomic.store_i64(&s.hang_r, i64(fds[0]))
		stdatomic.store_i64(&s.hang_w, i64(fds[1]))
		mut h := ta_start(backend, ktls, 1, server.Limits{ park_timeout_ms: 150 })!
		mut c := ta_dial(h.port())!
		sw := time.new_stopwatch()
		c.write_string('GET /hang HTTP/1.1\r\nHost: x\r\n\r\n')!
		got := ta_read_n(mut c, ta_504.len)
		elapsed := sw.elapsed().milliseconds()
		// The connection is still usable: the 504 was a response, not a close.
		c.write_string('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
		next := ta_read_n(mut c, ta_ok.len)
		timeouts := stdatomic.load_i64(&s.timeouts)
		c.shutdown() or {}
		h.stop()
		C.close(fds[0])
		C.close(fds[1])
		assert got == ta_504, 'ktls=${ktls}: got ${got}'
		assert elapsed >= 140 && elapsed < 2000, 'ktls=${ktls}: the 504 came after ${elapsed}ms (deadline 150ms)'
		assert next == ta_ok, 'ktls=${ktls}: after the 504 got ${next}'
		assert timeouts == 1, 'ktls=${ktls}: timed out ${timeouts} times'
	}
}

// Several HTTPS requests park on one fd the app owns (a pooled connection):
// each is answered with its own reply, in the order they parked, whether the
// replies come one by one or two in one readiness, and every connection is
// back at a request boundary afterwards.
fn check_tls_requests_parked_on_one_fd(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut fds := [2]i32{}
		assert C.pipe(&fds[0]) == 0
		C.fcntl(int(fds[0]), C.F_SETFL, C.fcntl(int(fds[0]), C.F_GETFL, 0) | C.O_NONBLOCK)
		mut s := unsafe { ta }
		stdatomic.store_i64(&s.pool_r, i64(fds[0]))
		stdatomic.store_i64(&s.pooled, 0)
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut conns := []&openssl.SSLConn{}
		for i in 0 .. 3 {
			mut c := ta_dial(h.port())!
			c.write_string('GET /pooled HTTP/1.1\r\nHost: x\r\n\r\n')!
			// Parked before the next one asks: that is the order of the line.
			for _ in 0 .. 3000 {
				if stdatomic.load_i64(&s.pooled) > i {
					break
				}
				time.sleep(time.millisecond)
			}
			conns << c
		}
		parked := stdatomic.load_i64(&s.pooled)
		mut got := []string{}
		C.vanilla_write(int(fds[1]), c'A', 1) // the head's reply, alone
		mut c0 := conns[0]
		got << ta_read_n(mut c0, ta_pooled_head.len + 1)
		C.vanilla_write(int(fds[1]), c'BC', 2) // two replies, one readiness
		mut c1 := conns[1]
		got << ta_read_n(mut c1, ta_pooled_head.len + 1)
		mut c2 := conns[2]
		got << ta_read_n(mut c2, ta_pooled_head.len + 1)
		mut after := []string{}
		for i in 0 .. 3 {
			mut c := conns[i]
			c.write_string('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
			after << ta_read_n(mut c, ta_ok.len)
			c.shutdown() or {}
		}
		h.stop()
		C.close(fds[0])
		C.close(fds[1])
		assert parked == 3, 'ktls=${ktls}: ${parked} of 3 requests parked'
		assert got == [ta_pooled_head + 'A', ta_pooled_head + 'B', ta_pooled_head + 'C'], 'ktls=${ktls}: got ${got}'
		assert after == [ta_ok, ta_ok, ta_ok], 'ktls=${ktls}: after their replies got ${after}'
	}
}

// A file body pipelined behind a parked request, in the same write: the
// resume that answers the park serves it too, and all 4 MiB follow the
// continuation's answer. Once behind a park that completes, once behind one
// whose deadline passes, on one connection, which then serves on.
fn check_tls_file_body_behind_a_resumed_request(backend server.IOBackend) ! {
	ta_file()!
	for ktls in ta_ktls_runs() {
		mut fds := [2]i32{}
		assert C.pipe(&fds[0]) == 0
		mut s := unsafe { ta }
		stdatomic.store_i64(&s.hang_r, i64(fds[0]))
		stdatomic.store_i64(&s.hang_w, i64(fds[1]))
		mut h := ta_start(backend, ktls, 1, server.Limits{ park_timeout_ms: 150 })!
		mut c := ta_dial(h.port())!
		mut wrong := []string{}
		for first in ['GET /park', 'GET /hang'] {
			before := if first == 'GET /park' { ta_parked } else { ta_504 }
			c.write_string(first + ' HTTP/1.1\r\nHost: x\r\n\r\nGET /part HTTP/1.1\r\nHost: x\r\n\r\n')!
			want_len := before.len + ta_part_head.len + ta_part_len
			got := ta_read_bytes(mut c, want_len)
			head_len := before.len + ta_part_head.len
			if got.len != want_len {
				wrong << '${first}: ${got.len} bytes of ${want_len}'
			} else if got[..head_len].bytestr() != before + ta_part_head {
				wrong << '${first}: starts with ${got[..head_len].bytestr()}'
			} else if !got[head_len..].all(it == 0) {
				wrong << '${first}: foreign bytes inside the file body'
			}
		}
		c.write_string('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
		next := ta_read_n(mut c, ta_ok.len)
		c.shutdown() or {}
		h.stop()
		C.close(fds[0])
		C.close(fds[1])
		assert wrong == [], 'ktls=${ktls}: ${wrong}'
		assert next == ta_ok, 'ktls=${ktls}: after the file bodies got ${next}'
	}
}

// A client that leaves cleanly while its request is parked (close_notify,
// then FIN) is noticed at once: the connection and the watch's fd are
// released. A raw peek, as on plain HTTP, reads the close_notify as data, and
// the request would wait for its watch, here forever.
fn check_tls_parked_client_close_is_noticed(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_dial(h.port())!
		c.write_string('GET /wait HTTP/1.1\r\nHost: x\r\n\r\n')!
		time.sleep(50 * time.millisecond) // parked
		before := ta_active(mut h)
		c.shutdown() or {} // close_notify, then FIN
		mut after := before
		for _ in 0 .. 200 {
			after = ta_active(mut h)
			if after == 0 {
				break
			}
			time.sleep(5 * time.millisecond)
		}
		h.stop()
		ta_close_wait()
		assert before == 1, 'ktls=${ktls}: ${before} connections open while parked'
		assert after == 0, 'ktls=${ktls}: the parked connection outlived its client'
	}
}

// A client's end of stream that comes with the request that parks, in one
// event (ta_with_end), or while a response is still going out to it: the
// request is dropped at once, its fd closed, and what is owed goes out before
// the close, as on plain HTTP (watch_park_test.v, #429).
fn check_tls_half_close_while_parked(backend server.IOBackend) ! {
	ta_file()!
	for ktls in ta_ktls_runs() {
		for bare in [false, true] {
			what := 'ktls=${ktls}, bare FIN=${bare}'
			mut h := ta_start(backend, ktls, 1, server.Limits{})!
			alone := ta_with_end(h.port(), 'GET /wait HTTP/1.1\r\nHost: x\r\n\r\n', bare)!
			left := ta_until_none(mut h)
			ta_close_wait()
			// A request behind the parked one, in a record of its own but in the
			// same event as the end: both are answered, once the park ends.
			ender := spawn ta_end_wait()
			both := ta_records_with_end(h.port(), ['GET /wait HTTP/1.1\r\nHost: x\r\n\r\n',
				'GET / HTTP/1.1\r\nHost: x\r\n\r\n'],
				bare)!
			ender.wait()
			ta_close_wait()
			mut owed := []int{}
			for path in ['part', 'bytes'] {
				mut c := ta_dial(h.port())!
				c.write_string('GET /${path} HTTP/1.1\r\nHost: x\r\n\r\nGET /wait HTTP/1.1\r\nHost: x\r\n\r\n')!
				time.sleep(100 * time.millisecond) // the response fills the sockets
				if !bare {
					C.SSL_shutdown(voidptr(c.ssl))
				}
				C.shutdown(c.handle, C.SHUT_WR)
				time.sleep(50 * time.millisecond)
				owed << ta_read_until_close(mut c).len
				ta_close_wait()
			}
			gone := ta_until_none(mut h)
			h.stop()
			assert alone == '', '${what}: got ${alone}'
			assert left == 0, '${what}: the parked connection outlived its client'
			assert both == ta_waited + ta_ok, '${what}: got ${both}'
			whole := ta_part_head.len + ta_part_len
			assert owed == [whole, whole], '${what}: ${owed} bytes of ${whole} each'
			assert gone == 0, '${what}: the connection is still open'
		}
	}
}

// A client that pipelines a request behind a parked one, in a later write,
// then half-closes (a bare FIN) gets both answers, in order, then the close:
// what it sent before its FIN is kept for when the park ends, as the plain
// path keeps bytes still in the socket.
fn check_tls_parked_then_pipelined_then_fin(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_dial(h.port())!
		c.write_string('GET /wait HTTP/1.1\r\nHost: x\r\n\r\n')!
		time.sleep(50 * time.millisecond) // parked
		c.write_string('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
		C.shutdown(c.handle, C.SHUT_WR)
		time.sleep(50 * time.millisecond) // read while parked
		open := ta_active(mut h)
		mut s := unsafe { ta }
		one := u8(1)
		C.vanilla_write(int(stdatomic.load_i64(&s.wait_w)), &one, 1) // the park ends
		got := ta_read_until_close(mut c)
		h.stop()
		ta_close_wait()
		assert open == 1, 'ktls=${ktls}: the connection closed while answers were owed'
		assert got == ta_waited + ta_ok, 'ktls=${ktls}: got ${got}'
	}
}

// The same, with two requests in two TLS records before the FIN, and all of
// it waiting when the worker next looks at the parked connection (it was
// busy in another connection's handler): both are kept and answered when the
// park ends. The socket reports its end of file with that one event, but a
// session hands out one record per read: a worker that stopped at the first
// one, taking the socket's EOF for the stream's, would lose the second.
fn check_tls_parked_then_two_records_then_fin(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_dial(h.port())!
		mut busy := ta_dial(h.port())!
		c.write_string('GET /wait HTTP/1.1\r\nHost: x\r\n\r\n')!
		time.sleep(50 * time.millisecond) // parked
		busy.write_string('GET /nap HTTP/1.1\r\nHost: x\r\n\r\n')!
		time.sleep(ta_nap / 3) // the worker is in the nap
		c.write_string('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
		c.write_string('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
		C.shutdown(c.handle, C.SHUT_WR)
		napped := ta_read_n(mut busy, ta_ok.len) // the nap is over
		time.sleep(50 * time.millisecond) // read while parked
		mut s := unsafe { ta }
		one := u8(1)
		C.vanilla_write(int(stdatomic.load_i64(&s.wait_w)), &one, 1) // the park ends
		got := ta_read_until_close(mut c)
		busy.shutdown() or {}
		h.stop()
		ta_close_wait()
		assert napped == ta_ok, 'ktls=${ktls}: got ${napped}'
		assert got == ta_waited + ta_ok + ta_ok, 'ktls=${ktls}: got ${got}'
	}
}

// A request in a TLS record of its own right behind one that parks, both there
// when the worker looks (it was busy in another connection's handler): the
// session takes both from the socket at once, and the second stays inside it
// while the first is parked. Nothing more arrives, so nothing tells the worker
// of it: once the park ends it must ask the session, or the request waits for
// ever.
fn check_tls_record_behind_a_parked_request(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_dial(h.port())!
		mut busy := ta_dial(h.port())!
		busy.write_string('GET /nap HTTP/1.1\r\nHost: x\r\n\r\n')!
		time.sleep(ta_nap / 3) // the worker is in the nap
		c.write_string('GET /wait HTTP/1.1\r\nHost: x\r\n\r\n')!
		c.write_string('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
		napped := ta_read_n(mut busy, ta_ok.len) // the nap is over
		time.sleep(50 * time.millisecond) // parked
		mut s := unsafe { ta }
		one := u8(1)
		C.vanilla_write(int(stdatomic.load_i64(&s.wait_w)), &one, 1) // the park ends
		sw := time.new_stopwatch()
		got := ta_read_n(mut c, ta_waited.len + ta_ok.len)
		elapsed := sw.elapsed().milliseconds()
		c.shutdown() or {}
		busy.shutdown() or {}
		h.stop()
		ta_close_wait()
		assert napped == ta_ok, 'ktls=${ktls}: got ${napped}'
		assert got == ta_waited + ta_ok, 'ktls=${ktls}: got ${got}'
		assert elapsed < 3000, 'ktls=${ktls}: took ${elapsed}ms'
	}
}

// The last bytes of a streamed upload in a TLS record of their own, sent
// with the short record before it: the session takes both from the socket in
// one read, hands out the first, and the read of it comes back short. That
// is not an empty socket: the second record is already inside the session,
// and nothing more will arrive to raise an event for it. The worker must ask
// the session until it has nothing, or the upload never completes.
fn check_tls_upload_tail_in_its_own_record(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_dial(h.port())!
		c.write_string('POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: ${ta_upload_len}\r\n\r\n')!
		chunk := []u8{len: 64 * 1024, init: `u`}
		bulk := ta_upload_len - ta_tail_first - ta_tail_last
		mut sent := 0
		for sent < bulk {
			n := if bulk - sent < chunk.len { bulk - sent } else { chunk.len }
			sent += c.write(chunk[..n])!
		}
		time.sleep(100 * time.millisecond) // the worker has drained it all
		sw := time.new_stopwatch()
		ta_write_together(h.port(), mut c, chunk[..ta_tail_first], chunk[..ta_tail_last])!
		got := ta_read_n(mut c, ta_up.len)
		elapsed := sw.elapsed().milliseconds()
		c.shutdown() or {}
		h.stop()
		assert got == ta_up, 'ktls=${ktls}: the upload was not answered (${elapsed}ms), got ${got}'
		assert elapsed < 3000, 'ktls=${ktls}: took ${elapsed}ms'
	}
}

// An Expect: 100-continue head pipelined behind a file the worker could not
// send at once (in the same write, or while the worker is mid-file) gets its
// 100 once the file is out, and the upload then completes. The 100 must not
// land inside the file's body, so the connection is held behind the file;
// the 100 used to be lost then: it was queued only after a read that brought
// the head, and on resume the head was already buffered.
fn check_tls_expect_100_behind_held_file(backend server.IOBackend) ! {
	ta_file()!
	for ktls in ta_ktls_runs() {
		for same_write in [true, false] {
			mut h := ta_start(backend, ktls, 1, server.Limits{})!
			mut c := ta_slow_dial(h.port())!
			mut got := []u8{}
			if same_write {
				c.write_string('GET /file HTTP/1.1\r\nHost: x\r\n\r\n' + ta_expect_head)!
			} else {
				c.write_string('GET /file HTTP/1.1\r\nHost: x\r\n\r\n')!
				got << ta_read_bytes(mut c, 1024) // the worker is in the file now
				c.write_string(ta_expect_head)!
			}
			time.sleep(ta_park_wait) // not reading: the worker parks mid-file
			file_total := ta_file_head.len + ta_file_len
			got << ta_read_bytes(mut c, file_total - got.len)
			interim := ta_read_n(mut c, ta_100.len)
			c.write_string('hello')!
			answer := ta_read_n(mut c, ta_up.len)
			c.shutdown() or {}
			h.stop()
			assert got.len == file_total, 'ktls=${ktls} same_write=${same_write}: ${got.len} of ${file_total} bytes of the file'
			assert got[ta_file_head.len..].all(it == 0), 'ktls=${ktls} same_write=${same_write}: foreign bytes inside the file body'
			assert interim == ta_100, 'ktls=${ktls} same_write=${same_write}: no 100 Continue after the file, got ${interim}'
			assert answer == ta_up, 'ktls=${ktls} same_write=${same_write}: got ${answer}'
		}
	}
}

// A request held behind a file runs on no read deadline: the file runs on
// write_timeout_ms, and a download slower than read_timeout_ms must not reap
// the request waiting behind it. Here that request arrives in two writes, the
// first of which armed its read deadline before the second completed it.
fn check_tls_held_request_has_no_read_deadline(backend server.IOBackend) ! {
	ta_file()!
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{
			read_timeout_ms: 300
		})!
		mut c := ta_slow_dial(h.port())!
		c.write_string('GET /file HTTP/1.1\r\nHost: x\r\n\r\n')!
		mut got := ta_read_bytes(mut c, 1024) // the worker is in the file now
		c.write_string('GET / HTTP/1.1\r\nHo')!
		time.sleep(50 * time.millisecond)
		c.write_string('st: x\r\n\r\n')!
		time.sleep(700 * time.millisecond) // a slow download: past read_timeout_ms
		total := ta_file_head.len + ta_file_len + ta_ok.len
		got << ta_read_bytes(mut c, total - got.len)
		c.shutdown() or {}
		h.stop()
		assert got.len == total, 'ktls=${ktls}: ${got.len} of ${total} bytes: the held request was reaped'
		assert got[got.len - ta_ok.len..] == ta_ok.bytes(), 'ktls=${ktls}: the held request was not answered after the file'
	}
}

// An Expect: 100-continue head sent while the request before it is parked
// gets its 100 once the parked one is answered (the head is read while
// parked, so no later read brings it).
fn check_tls_expect_100_after_park(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_dial(h.port())!
		c.write_string('GET /wait HTTP/1.1\r\nHost: x\r\n\r\n')!
		time.sleep(50 * time.millisecond) // parked
		c.write_string(ta_expect_head)!
		time.sleep(50 * time.millisecond) // read while parked
		mut s := unsafe { ta }
		one := u8(1)
		C.vanilla_write(int(stdatomic.load_i64(&s.wait_w)), &one, 1) // the park ends
		got := ta_read_n(mut c, ta_waited.len + ta_100.len)
		c.write_string('hello')!
		answer := ta_read_n(mut c, ta_up.len)
		c.shutdown() or {}
		h.stop()
		ta_close_wait()
		assert got == ta_waited + ta_100, 'ktls=${ktls}: got ${got}'
		assert answer == ta_up, 'ktls=${ktls}: got ${answer}'
	}
}

// on_worker_start arms a clientless watch on a TLS server's worker (it was
// refused with TLS): its 10 ms timer ticks while the worker serves HTTPS.
fn check_tls_on_worker_start_timer_ticks(backend server.IOBackend) ! {
	mut h := ta_start(backend, false, 1, server.Limits{})!
	ta_send_ticks(10) // off Linux, where no timerfd ticks by itself
	time.sleep(150 * time.millisecond)
	mut c := ta_dial(h.port())!
	c.write_string('GET /ticks HTTP/1.1\r\nHost: x\r\n\r\n')!
	got := ta_read_until_close(mut c)
	h.stop()
	assert got.starts_with(ta_count_head), got
	body := got.all_after('\r\n\r\n')
	assert body.int() >= 10, 'the worker timer expired ${body} times in 150ms (every 10ms expected)'
}

// A connection taken over by a line protocol over TLS subscribes; a post from
// the test thread reaches it through the worker's mailbox, between the lines
// it reads; its close delivers .closed once. (The old TLS worker had no takeover,
// no mailbox and no subscriptions.)
fn check_tls_takeover_and_push(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 2, server.Limits{})!
		mut c := ta_dial(h.port())!
		c.write_string('GET /sub HTTP/1.1\r\nHost: x\r\n\r\n')!
		greet := ta_read_n(mut c, ta_101.len + 'sub\n'.len)
		assert greet == ta_101 + 'sub\n', 'ktls=${ktls}: got ${greet}'
		c.write_string('ping\nhello\n')!
		assert ta_read_n(mut c, 'pong\necho:hello\n'.len) == 'pong\necho:hello\n'
		mut s := unsafe { ta }
		s.mu.lock()
		hd := s.handle
		s.mu.unlock()
		res := hd.post_bytes(1, 'news'.bytes())
		assert res == .ok, 'ktls=${ktls}: post_bytes said ${res}'
		assert ta_read_n(mut c, 'push:news\n'.len) == 'push:news\n'
		c.write_string('close\n')!
		rest := ta_read_until_close(mut c)
		assert rest == 'bye\n', 'ktls=${ktls}: got ${rest}'
		c.shutdown() or {} // the server may wait for that (core.staged_close_ms)
		// .closed runs at the end of the worker's loop iteration.
		for _ in 0 .. 100 {
			if stdatomic.load_i64(&s.closed) > 0 {
				break
			}
			time.sleep(5 * time.millisecond)
		}
		closed := stdatomic.load_i64(&s.closed)
		h.stop()
		assert closed == 1, 'ktls=${ktls}: .closed ran ${closed} times'
	}
}

// A taken-over connection over TLS goes on reading while a wait of its own is
// open (watch_fd_stream), and the answer goes out when the fd is ready: with
// the connection idle, and with the client's next line already on its way.
fn check_tls_wait_does_not_park(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_dial(h.port())!
		c.write_string('GET /sub HTTP/1.1\r\nHost: x\r\n\r\n')!
		ta_read_n(mut c, ta_101.len + 'sub\n'.len)
		mut s := unsafe { ta }
		for _ in 0 .. 2 {
			c.write_string('wait\nping\n')!
			got := ta_read_n(mut c, 'waiting\npong\n'.len)
			assert got == 'waiting\npong\n', 'ktls=${ktls}: got ${got}'
			C.close(int(stdatomic.load_i64(&s.wait_w)))
			woke := ta_read_n(mut c, ta_woke_len)
			assert woke == 'w'.repeat(ta_woke_len - 1) + '\n', 'ktls=${ktls}: got ${woke.len} bytes'
		}
		c.write_string('wait\nclose\n')!
		assert ta_read_until_close(mut c) == 'waiting\nbye\n'
		C.close(int(stdatomic.load_i64(&s.wait_w)))
		h.stop()
	}
}

// A taken-over, subscribed client that leaves (a close_notify, then the FIN)
// is noticed at once: over TLS the end of the stream is the session's, which
// the socket reports as data. Its subscription gets .closed once and its
// connection is released, without waiting for a timeout (none is set).
fn check_tls_taken_over_client_close_is_noticed(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_dial(h.port())!
		c.write_string('GET /sub HTTP/1.1\r\nHost: x\r\n\r\n')!
		greet := ta_read_n(mut c, ta_101.len + 'sub\n'.len)
		assert greet == ta_101 + 'sub\n', 'ktls=${ktls}: got ${greet}'
		before := ta_active(mut h)
		c.shutdown() or {}
		mut s := unsafe { ta }
		mut after := before
		for _ in 0 .. 400 {
			after = ta_active(mut h)
			if after == 0 && stdatomic.load_i64(&s.closed) > 0 {
				break
			}
			time.sleep(5 * time.millisecond)
		}
		time.sleep(20 * time.millisecond) // a second .closed would have run by now
		closed := stdatomic.load_i64(&s.closed)
		h.stop()
		assert before == 1, 'ktls=${ktls}: ${before} connections open while subscribed'
		assert after == 0, 'ktls=${ktls}: the taken-over connection outlived its client'
		assert closed == 1, 'ktls=${ktls}: .closed ran ${closed} times'
	}
}

// A taken-over client dies (a FIN, no close_notify) while its connection is
// parked behind a full buffer, with more in the socket: the connection ends then,
// not with the park, and nothing of what it had sent is served.
fn check_tls_client_dies_behind_a_full_buffer(backend server.IOBackend) ! {
	limit := 8192
	for ktls in ta_ktls_runs() {
		for more in [100, 3000, 12_000, 40_000] {
			mut h := ta_start(backend, ktls, 1, server.Limits{ max_request_bytes: limit })!
			mut s := unsafe { ta }
			stdatomic.store_i64(&s.wait_w, -1)
			mut c := ta_dial(h.port())!
			c.write_string('GET /sub HTTP/1.1\r\nHost: x\r\n\r\n')!
			greet := ta_read_n(mut c, ta_101.len + 'sub\n'.len)
			c.write_string('hold\n' + 'line\n'.repeat((limit + more) / 5))!
			time.sleep(100 * time.millisecond) // the buffer is full
			C.shutdown(c.handle, C.SHUT_WR)
			left := ta_until_none(mut h)
			one := u8(1)
			C.vanilla_write(int(stdatomic.load_i64(&s.wait_w)), &one, 1)
			got := ta_read_until_close(mut c)
			h.stop()
			C.close(int(stdatomic.load_i64(&s.wait_w)))
			assert greet == ta_101 + 'sub\n', 'ktls=${ktls}: got ${greet}'
			assert left == 0, 'ktls=${ktls}, ${more} more: the connection outlived its client'
			assert got == '', 'ktls=${ktls}, ${more} more: served after its client died: ${got.len} bytes'
		}
	}
}

// ta_with_end sends `reqs` and then the end of the stream (a close_notify,
// or with `bare` a FIN and no close_notify) while the one worker naps in
// another client's request, so it reads both in one pass. Returns what came
// back before the server closed.
fn ta_with_end(port int, reqs string, bare bool) !string {
	return ta_records_with_end(port, [reqs], bare)
}

// ta_records_with_end is ta_with_end for `reqs` sent in a TLS record each.
fn ta_records_with_end(port int, reqs []string, bare bool) !string {
	mut c := ta_dial(port)! // before the nap: its handshake needs the worker
	mut busy := ta_dial(port)!
	busy.write_string('GET /nap HTTP/1.1\r\nHost: x\r\n\r\n')!
	time.sleep(ta_nap / 3) // the worker is inside /nap
	for r in reqs {
		c.write_string(r)!
	}
	if !bare {
		C.SSL_shutdown(voidptr(c.ssl)) // sends the close_notify; the read half stays
	}
	C.shutdown(c.handle, C.SHUT_WR)
	got := ta_read_until_close(mut c)
	napped := ta_read_n(mut busy, ta_ok.len)
	busy.shutdown() or {}
	assert napped == ta_ok
	return got
}

// An upgrade request read together with the end of its client's stream gets
// its switching response before the close, and so does a request pipelined
// ahead of it: what is already appended goes out (RFC 9112 section 9.6).
// The stream ends with a close_notify, and then with a FIN alone.
fn check_tls_upgrade_with_end_of_stream(backend server.IOBackend) ! {
	up := 'GET /sub HTTP/1.1\r\nHost: x\r\n\r\n'
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		for bare in [false, true] {
			alone := ta_with_end(h.port(), up, bare)!
			assert alone == ta_101 + 'sub\n', 'ktls=${ktls} bare=${bare}: an upgrade with the end of its stream: ${alone}'
			behind := ta_with_end(h.port(), 'GET / HTTP/1.1\r\nHost: x\r\n\r\n' + up, bare)!
			assert behind == ta_ok + ta_101 + 'sub\n', 'ktls=${ktls} bare=${bare}: a GET, an upgrade and the end: ${behind}'
		}
		left := ta_until_none(mut h)
		h.stop()
		assert left == 0, 'ktls=${ktls}: ${left} connections left open'
	}
}

// ta_end_wait ends the next GET /wait's park, 100 ms after it began.
fn ta_end_wait() {
	mut s := unsafe { ta }
	for _ in 0 .. 5000 {
		w := int(stdatomic.load_i64(&s.wait_w))
		if w >= 0 {
			time.sleep(100 * time.millisecond)
			one := u8(1)
			C.vanilla_write(w, &one, 1)
			return
		}
		time.sleep(time.millisecond)
	}
}

// ta_until_none waits, for at most 2 s, until the server has no connection
// open, and returns how many it has.
fn ta_until_none(mut h vtest.Harness) i64 {
	mut left := i64(-1)
	for _ in 0 .. 400 {
		left = ta_active(mut h)
		if left == 0 {
			break
		}
		time.sleep(5 * time.millisecond)
	}
	return left
}

// A client that dies while it is sending: its last bytes and the FIN its
// kernel sends for it (no close_notify) are in the socket when the worker
// looks. A read that takes those bytes says nothing about a FIN behind them,
// and nothing else is coming: the connection stayed open for good, with no
// timeout set, and a streamed upload held Server.drain() for the whole
// grace, its reply waiting for the rest of the body. It dies in the middle of
// a request's head, of a streamed body, and of its ClientHello.
fn check_tls_dead_client_is_noticed(backend server.IOBackend) ! {
	upload := 'POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: ${ta_upload_len}\r\n\r\n' +
		'u'.repeat(100_000)
	for ktls in ta_ktls_runs() {
		for reqs in ['GET / HTTP/1.1\r\nHo', upload, ''] {
			what := 'ktls=${ktls}: ${reqs.len} bytes and a FIN'
			mut h := ta_start(backend, ktls, 1, server.Limits{})!
			if reqs == '' {
				ta_half_hello(h.port())!
			} else {
				got := ta_with_end(h.port(), reqs, true)!
				assert got == '', '${what}: answered ${got}'
			}
			left := ta_until_none(mut h)
			sw := time.new_stopwatch()
			h.server_ref().drain(3000)
			waited := sw.elapsed().milliseconds()
			h.stop()
			assert left == 0, '${what}: ${left} connections left open'
			assert waited < 1500, '${what}: held drain(3000) for ${waited} ms'
		}
	}
}

// ta_half_hello sends the first bytes of a ClientHello and a FIN while the one
// worker naps in another client's request.
fn ta_half_hello(port int) ! {
	mut busy := ta_dial(port)!
	busy.write_string('GET /nap HTTP/1.1\r\nHost: x\r\n\r\n')!
	time.sleep(ta_nap / 3) // the worker is inside /nap
	fd := transport.dial_tcp('127.0.0.1', port)!
	assert testkit.fd_write_all(fd, [u8(0x16), 0x03, 0x01, 0x00, 0xc8, 0x01], 2000)
	transport.close_fd(fd)
	assert ta_read_n(mut busy, ta_ok.len) == ta_ok
	busy.shutdown() or {}
}

// A .close whose response is far larger than one write of the socket (4 KiB
// send buffer, a reader that waits before it reads) sends all of it, then
// closes. The old TLS worker made one best-effort write and dropped the rest
// (vanilla#275).
fn check_tls_close_sends_everything(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_dial(h.port())!
		c.write_string('GET /close HTTP/1.1\r\nHost: x\r\n\r\n')!
		time.sleep(200 * time.millisecond) // let the send buffer fill
		got := ta_read_until_close(mut c)
		h.stop()
		assert got.len == ta_close_head.len + ta_close_len, 'ktls=${ktls}: ${got.len} of ${ta_close_head.len +
			ta_close_len} bytes before the close'
		assert got.starts_with(ta_close_head)
		assert got[got.len - 1] == `c`
	}
}

// A body past the streaming threshold is drained, not buffered, and the
// answer comes after it; the connection then serves the next request. With
// Expect: 100-continue the 100 comes first, before any of the body is sent.
fn check_tls_large_upload_and_expect_100(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_dial(h.port())!
		c.write_string('POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: ${ta_upload_len}\r\n\r\n')!
		chunk := []u8{len: 64 * 1024, init: `u`}
		mut sent := 0
		for sent < ta_upload_len {
			sent += c.write(chunk)!
		}
		assert ta_read_n(mut c, ta_up.len) == ta_up, 'ktls=${ktls}: the streamed upload was not answered'
		c.write_string('POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n')!
		interim := ta_read_n(mut c, ta_100.len)
		assert interim == ta_100, 'ktls=${ktls}: got ${interim}'
		c.write_string('hello')!
		assert ta_read_n(mut c, ta_up.len) == ta_up
		c.write_string('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
		assert ta_read_n(mut c, ta_ok.len) == ta_ok
		c.shutdown() or {}
		h.stop()
	}
}

// The third upload finds more than the write buffer's cap (8 MiB) waiting: its
// connection is held until the client has read that, and is not cut.
fn check_tls_uploads_wait_for_the_client(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_slow_dial(h.port())!
		body := []u8{len: ta_much_upload, init: `u`}
		for _ in 0 .. 3 {
			c.write_string('POST /much HTTP/1.1\r\nHost: x\r\nContent-Length: ${ta_much_upload}\r\n\r\n')!
			for sent := 0; sent < body.len; {
				sent += c.write(body[sent..])!
			}
		}
		time.sleep(100 * time.millisecond)
		want := 3 * (ta_much_head.len + ta_much_len)
		got := ta_read_bytes(mut c, want).len
		assert got == want, 'ktls=${ktls}: cut after ${got} bytes'
		c.write_string('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
		assert ta_read_n(mut c, ta_ok.len) == ta_ok
		c.shutdown() or {}
		h.stop()
	}
}

// A connection that sends in parts and waits for something meanwhile, whose client
// ends its side: it gets every part, what the wait gives and the answer to the line
// behind it, and then the connection closes (vanilla#536).
fn check_tls_parts_go_on_after_a_park(backend server.IOBackend, bare bool) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_slow_dial(h.port())!
		c.write_string('GET /sub HTTP/1.1\r\nHost: x\r\n\r\n')!
		ta_read_n(mut c, ta_101.len + 'sub\n'.len)
		c.write_string('parts\nhold\nping\n')!
		time.sleep(200 * time.millisecond) // the sockets are full
		if !bare {
			C.SSL_shutdown(voidptr(c.ssl)) // the close_notify ahead of the FIN
		}
		C.shutdown(c.handle, C.SHUT_WR)
		time.sleep(100 * time.millisecond)
		C.close(int(stdatomic.load_i64(&unsafe { ta }.wait_w)))
		time.sleep(100 * time.millisecond)
		got := ta_read_until_close(mut c)
		h.stop()
		want := ta_parts * ta_a_part_len + 'held\n'.len + 'pong\n'.len
		assert got.len == want, 'ktls=${ktls}, bare ${bare}: ${got.len} of ${want} bytes before the close'
		assert got.contains('held\npong\n')
	}
}

// The client ends its side in the middle of an upload: the answer before it, still
// going out, arrives whole, and then the connection closes (vanilla#538).
fn check_tls_cut_upload_keeps_the_answer_before_it(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_slow_dial(h.port())!
		c.write_string('POST /much HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n')!
		c.write_string('POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: ${ta_upload_len}\r\n\r\n')!
		c.write([]u8{len: 10_000})!
		C.shutdown(c.handle, C.SHUT_WR)
		time.sleep(200 * time.millisecond)
		got := ta_read_until_close(mut c)
		h.stop()
		want := ta_much_head.len + ta_much_len
		assert got.len == want, 'ktls=${ktls}: ${got.len} of ${want} bytes before the close'
		assert got.starts_with(ta_much_head)
	}
}

// The client is always 7 MiB behind, less than the cap: the write buffer is
// never empty, and the socket is full in the middle of a record.
fn check_tls_slow_reader_gets_every_byte(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut s := unsafe { ta }
		stdatomic.store_i64(&s.more, 0)
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_slow_dial(h.port())!
		c.write_string('GET /sub HTTP/1.1\r\nHost: x\r\n\r\n')!
		greeting := ta_101 + 'sub\n'
		assert ta_read_n(mut c, greeting.len) == greeting
		for _ in 0 .. 6 {
			c.write_string('more\n')!
		}
		mut buf := []u8{len: 64 * 1024}
		mut got := 0
		for step in 1 .. 41 {
			c.write_string('more\n')!
			for got < step * ta_more_len {
				n := c.read(mut buf) or { 0 }
				assert n > 0, 'ktls=${ktls}: cut after ${got} bytes'
				same := buf[..n] == []u8{len: n, init: u8((got + index) % 251)}
				assert same, 'ktls=${ktls}: not the bytes at ${got}'
				got += n
			}
		}
		c.shutdown() or {}
		h.stop()
	}
}

// Three uploads whose answers the client does not read: the third waits, with
// part of its body in the TLS session and part in the socket.
fn check_tls_upload_waits_for_the_answers_before_it(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut s := unsafe { ta }
		stdatomic.store_i64(&s.big, 0)
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut c := ta_slow_dial(h.port())!
		chunk := []u8{len: 64 * 1024, init: `u`}
		head := 'POST /big HTTP/1.1\r\nHost: x\r\nContent-Length: ${ta_upload_len}\r\n\r\n'
		for _ in 0 .. 2 {
			c.write_string(head)!
			for sent := 0; sent < ta_upload_len; sent += chunk.len {
				c.write(chunk)!
			}
		}
		c.write_string(head)!
		c.write(chunk)!
		time.sleep(300 * time.millisecond)
		answered := stdatomic.load_i64(&s.big)
		assert answered == 2, 'ktls=${ktls}: ${answered} uploads were answered, with none of it read'
		answer := ta_big_head + 'u'.repeat(ta_big_len)
		mut same := ta_read_n(mut c, 2 * answer.len) == answer + answer
		assert same, 'ktls=${ktls}: not the two answers'
		for sent := chunk.len; sent < ta_upload_len; sent += chunk.len {
			c.write(chunk)!
		}
		same = ta_read_n(mut c, answer.len) == answer
		assert same, 'ktls=${ktls}: not the answer to the one that waited'
		c.write_string('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
		assert ta_read_n(mut c, ta_ok.len) == ta_ok
		c.shutdown() or {}
		h.stop()
	}
}

// ta_ids reads until `n` id reports (`#`-terminated) arrived, or the
// connection ends, and returns the ids and the fds in them, in order.
fn ta_ids(mut c openssl.SSLConn, n int) ([]u64, []u64, string) {
	mut acc := []u8{}
	mut buf := []u8{len: 4096}
	for acc.bytestr().count('#') < n {
		k := c.read(mut buf) or { break }
		if k <= 0 {
			break
		}
		acc << buf[..k]
	}
	s := acc.bytestr()
	mut ids := []u64{}
	mut fds := []u64{}
	for part in s.split('#') {
		if part.contains('id=') {
			ids << part.all_after('id=').all_before(' ').u64()
		}
		if part.contains(' fd=') {
			fds << part.all_after(' fd=').u64()
		}
	}
	return ids, fds, s
}

// The connection identity (vanilla#350) over TLS, on the worker's one
// connection table: a keep-alive connection's requests, and the continuation
// of the one that parked between them, report one id, never 0; the next
// connection, whose fd is likely the number the first one freed, another.
fn check_tls_conn_id_names_the_connection(backend server.IOBackend) ! {
	for ktls in ta_ktls_runs() {
		mut h := ta_start(backend, ktls, 1, server.Limits{})!
		mut first := u64(0)
		mut first_fd := u64(0)
		for round in 0 .. 2 {
			mut c := ta_dial(h.port())!
			c.write_string('GET /id HTTP/1.1\r\nHost: x\r\n\r\nGET /parkid HTTP/1.1\r\nHost: x\r\n\r\nGET /id HTTP/1.1\r\nHost: x\r\n\r\n')!
			ids, fds, got := ta_ids(mut c, 3)
			c.shutdown() or {}
			assert ids.len == 3 && fds.len == 2, 'ktls=${ktls} round ${round}: ${got}'
			assert ids[0] != 0, 'ktls=${ktls}: the worker knows its TLS connections: ${got}'
			assert ids[1] == ids[0] && ids[2] == ids[0], 'ktls=${ktls}: one connection, two ids: ${got}'
			if round == 0 {
				first, first_fd = ids[0], fds[0]
				// Wait for the server to close it, so its number is free.
				for _ in 0 .. 3000 {
					if ta_active(mut h) == 0 {
						break
					}
					time.sleep(time.millisecond)
				}
			} else {
				assert ids[0] != first, 'ktls=${ktls}: two connections (fds ${first_fd} and ${fds[0]}), one id: ${got}'
			}
		}
		h.stop()
	}
}

// --- kqueue (macOS) ----------------------------------------------------------
// On macOS `IOBackend` has the single member `kqueue` (= 0), so the casts keep
// this file compiling on every OS (tests/backend_behaviors_test.v does the
// same).

fn test_kqueue_tls_suspend_answers_and_pipelined_requests_follow() ! {
	$if macos {
		check_tls_suspend_answers_and_pipelined_requests_follow(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_park_deadline_answers_504() ! {
	$if macos {
		check_tls_park_deadline_answers_504(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_requests_parked_on_one_fd() ! {
	$if macos {
		check_tls_requests_parked_on_one_fd(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_file_body_behind_a_resumed_request() ! {
	$if macos {
		check_tls_file_body_behind_a_resumed_request(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_parked_client_close_is_noticed() ! {
	$if macos {
		check_tls_parked_client_close_is_noticed(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_on_worker_start_timer_ticks() ! {
	$if macos {
		check_tls_on_worker_start_timer_ticks(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_parked_then_pipelined_then_fin() ! {
	$if macos {
		check_tls_parked_then_pipelined_then_fin(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_expect_100_after_park() ! {
	$if macos {
		check_tls_expect_100_after_park(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_takeover_and_push() ! {
	$if macos {
		check_tls_takeover_and_push(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_wait_does_not_park() ! {
	$if macos {
		check_tls_wait_does_not_park(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_taken_over_client_close_is_noticed() ! {
	$if macos {
		check_tls_taken_over_client_close_is_noticed(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_client_dies_behind_a_full_buffer() ! {
	$if macos {
		check_tls_client_dies_behind_a_full_buffer(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_upgrade_with_end_of_stream() ! {
	$if macos {
		check_tls_upgrade_with_end_of_stream(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_dead_client_is_noticed() ! {
	$if macos {
		check_tls_dead_client_is_noticed(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_conn_id_names_the_connection() ! {
	$if macos {
		check_tls_conn_id_names_the_connection(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_close_sends_everything() ! {
	$if macos {
		check_tls_close_sends_everything(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_large_upload_and_expect_100() ! {
	$if macos {
		check_tls_large_upload_and_expect_100(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_parts_go_on_after_a_park() ! {
	$if macos {
		check_tls_parts_go_on_after_a_park(unsafe { server.IOBackend(0) }, true)!
		check_tls_parts_go_on_after_a_park(unsafe { server.IOBackend(0) }, false)!
	}
}

fn test_kqueue_tls_cut_upload_keeps_the_answer_before_it() ! {
	$if macos {
		check_tls_cut_upload_keeps_the_answer_before_it(unsafe { server.IOBackend(0) })!
	}
}

fn test_iocp_tls_parts_go_on_after_a_park() ! {
	$if windows {
		check_tls_parts_go_on_after_a_park(.iocp, true)!
		check_tls_parts_go_on_after_a_park(.iocp, false)!
	}
}

fn test_iocp_tls_cut_upload_keeps_the_answer_before_it() ! {
	$if windows {
		check_tls_cut_upload_keeps_the_answer_before_it(.iocp)!
	}
}

fn test_kqueue_tls_slow_reader_gets_every_byte() ! {
	$if macos {
		check_tls_slow_reader_gets_every_byte(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_tls_upload_waits_for_the_answers_before_it() ! {
	$if macos {
		check_tls_upload_waits_for_the_answers_before_it(unsafe { server.IOBackend(0) })!
	}
}

// --- epoll (Linux) -----------------------------------------------------------

fn test_epoll_tls_suspend_answers_and_pipelined_requests_follow() ! {
	$if linux {
		check_tls_suspend_answers_and_pipelined_requests_follow(.epoll)!
	}
}

fn test_epoll_tls_park_deadline_answers_504() ! {
	$if linux {
		check_tls_park_deadline_answers_504(.epoll)!
	}
}

fn test_epoll_tls_requests_parked_on_one_fd() ! {
	$if linux {
		check_tls_requests_parked_on_one_fd(.epoll)!
	}
}

fn test_epoll_tls_file_body_behind_a_resumed_request() ! {
	$if linux {
		check_tls_file_body_behind_a_resumed_request(.epoll)!
	}
}

fn test_epoll_tls_parked_client_close_is_noticed() ! {
	$if linux {
		check_tls_parked_client_close_is_noticed(.epoll)!
	}
}

fn test_epoll_tls_half_close_while_parked() ! {
	$if linux {
		check_tls_half_close_while_parked(.epoll)!
	}
}

fn test_epoll_tls_parked_then_pipelined_then_fin() ! {
	$if linux {
		check_tls_parked_then_pipelined_then_fin(.epoll)!
	}
}

fn test_epoll_tls_expect_100_behind_held_file() ! {
	$if linux {
		check_tls_expect_100_behind_held_file(.epoll)!
	}
}

fn test_epoll_tls_held_request_has_no_read_deadline() ! {
	$if linux {
		check_tls_held_request_has_no_read_deadline(.epoll)!
	}
}

fn test_epoll_tls_expect_100_after_park() ! {
	$if linux {
		check_tls_expect_100_after_park(.epoll)!
	}
}

fn test_epoll_tls_on_worker_start_timer_ticks() ! {
	$if linux {
		check_tls_on_worker_start_timer_ticks(.epoll)!
	}
}

fn test_epoll_tls_takeover_and_push() ! {
	$if linux {
		check_tls_takeover_and_push(.epoll)!
	}
}

fn test_epoll_tls_wait_does_not_park() ! {
	$if linux {
		check_tls_wait_does_not_park(.epoll)!
	}
}

fn test_epoll_tls_taken_over_client_close_is_noticed() ! {
	$if linux {
		check_tls_taken_over_client_close_is_noticed(.epoll)!
	}
}

fn test_epoll_tls_upgrade_with_end_of_stream() ! {
	$if linux {
		check_tls_upgrade_with_end_of_stream(.epoll)!
	}
}

fn test_epoll_tls_dead_client_is_noticed() ! {
	$if linux {
		check_tls_dead_client_is_noticed(.epoll)!
	}
}

fn test_epoll_tls_close_sends_everything() ! {
	$if linux {
		check_tls_close_sends_everything(.epoll)!
	}
}

fn test_epoll_tls_parts_go_on_after_a_park() ! {
	$if linux {
		check_tls_parts_go_on_after_a_park(.epoll, true)!
		check_tls_parts_go_on_after_a_park(.epoll, false)!
	}
}

fn test_epoll_tls_cut_upload_keeps_the_answer_before_it() ! {
	$if linux {
		check_tls_cut_upload_keeps_the_answer_before_it(.epoll)!
	}
}

fn test_epoll_tls_slow_reader_gets_every_byte() ! {
	$if linux {
		check_tls_slow_reader_gets_every_byte(.epoll)!
	}
}

fn test_epoll_tls_uploads_wait_for_the_client() ! {
	$if linux {
		check_tls_uploads_wait_for_the_client(.epoll)!
	}
}

fn test_epoll_tls_large_upload_and_expect_100() ! {
	$if linux {
		check_tls_large_upload_and_expect_100(.epoll)!
	}
}

fn test_epoll_tls_conn_id_names_the_connection() ! {
	$if linux {
		check_tls_conn_id_names_the_connection(.epoll)!
	}
}

fn test_kqueue_tls_parked_then_two_records_then_fin() ! {
	$if macos {
		check_tls_parked_then_two_records_then_fin(unsafe { server.IOBackend(0) })!
	}
}

fn test_epoll_tls_parked_then_two_records_then_fin() ! {
	$if linux {
		check_tls_parked_then_two_records_then_fin(.epoll)!
	}
}

fn test_kqueue_tls_upload_tail_in_its_own_record() ! {
	$if macos {
		check_tls_upload_tail_in_its_own_record(unsafe { server.IOBackend(0) })!
	}
}

fn test_epoll_tls_upload_tail_in_its_own_record() ! {
	$if linux {
		check_tls_upload_tail_in_its_own_record(.epoll)!
	}
}

// --- iocp (Windows) ----------------------------------------------------------

fn test_iocp_tls_suspend_answers_and_pipelined_requests_follow() ! {
	$if windows {
		check_tls_suspend_answers_and_pipelined_requests_follow(.iocp)!
	}
}

fn test_iocp_tls_park_deadline_answers_504() ! {
	$if windows {
		check_tls_park_deadline_answers_504(.iocp)!
	}
}

fn test_iocp_tls_requests_parked_on_one_fd() ! {
	$if windows {
		check_tls_requests_parked_on_one_fd(.iocp)!
	}
}

fn test_iocp_tls_file_body_behind_a_resumed_request() ! {
	$if windows {
		check_tls_file_body_behind_a_resumed_request(.iocp)!
	}
}

fn test_iocp_tls_parked_client_close_is_noticed() ! {
	$if windows {
		check_tls_parked_client_close_is_noticed(.iocp)!
	}
}

fn test_iocp_tls_on_worker_start_timer_ticks() ! {
	$if windows {
		check_tls_on_worker_start_timer_ticks(.iocp)!
	}
}

fn test_iocp_tls_parked_then_pipelined_then_fin() ! {
	$if windows {
		check_tls_parked_then_pipelined_then_fin(.iocp)!
	}
}

fn test_iocp_tls_expect_100_after_park() ! {
	$if windows {
		check_tls_expect_100_after_park(.iocp)!
	}
}

fn test_iocp_tls_takeover_and_push() ! {
	$if windows {
		check_tls_takeover_and_push(.iocp)!
	}
}

fn test_iocp_tls_taken_over_client_close_is_noticed() ! {
	$if windows {
		check_tls_taken_over_client_close_is_noticed(.iocp)!
	}
}

fn test_iocp_tls_upgrade_with_end_of_stream() ! {
	$if windows {
		check_tls_upgrade_with_end_of_stream(.iocp)!
	}
}

fn test_iocp_tls_dead_client_is_noticed() ! {
	$if windows {
		check_tls_dead_client_is_noticed(.iocp)!
	}
}

fn test_iocp_tls_conn_id_names_the_connection() ! {
	$if windows {
		check_tls_conn_id_names_the_connection(.iocp)!
	}
}

fn test_iocp_tls_close_sends_everything() ! {
	$if windows {
		check_tls_close_sends_everything(.iocp)!
	}
}

fn test_iocp_tls_slow_reader_gets_every_byte() ! {
	$if windows {
		check_tls_slow_reader_gets_every_byte(.iocp)!
	}
}

fn test_iocp_tls_large_upload_and_expect_100() ! {
	$if windows {
		check_tls_large_upload_and_expect_100(.iocp)!
	}
}

fn test_iocp_tls_parked_then_two_records_then_fin() ! {
	$if windows {
		check_tls_parked_then_two_records_then_fin(.iocp)!
	}
}

fn test_iocp_tls_upload_tail_in_its_own_record() ! {
	$if windows {
		check_tls_upload_tail_in_its_own_record(.iocp)!
	}
}

fn test_iocp_tls_expect_100_behind_held_file() ! {
	$if windows {
		check_tls_expect_100_behind_held_file(.iocp)!
	}
}

fn test_iocp_tls_held_request_has_no_read_deadline() ! {
	$if windows {
		check_tls_held_request_has_no_read_deadline(.iocp)!
	}
}

fn test_kqueue_tls_record_behind_a_parked_request() ! {
	$if macos {
		check_tls_record_behind_a_parked_request(unsafe { server.IOBackend(0) })!
	}
}

fn test_epoll_tls_record_behind_a_parked_request() ! {
	$if linux {
		check_tls_record_behind_a_parked_request(.epoll)!
	}
}

fn test_iocp_tls_record_behind_a_parked_request() ! {
	$if windows {
		check_tls_record_behind_a_parked_request(.iocp)!
	}
}
