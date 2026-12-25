// vtest build: linux
// What wakes a request parked on its own client's socket (vanilla#449): the
// thing it waits for, or an error, and no other event of that socket. A
// connection has events of its own there: what the client sends, and the room
// that a flush waits for.
//
//   GET /big   — more than the two sockets hold, so the rest waits for the client
//   GET /pipe  — parks on a pipe that the check makes readable
//   GET /fill  — fills the socket itself, then parks on it for .writable
//   GET /room  — parks on its socket for .writable
//   GET /more  — parks on its socket for .readable
//   GET /nap   — holds the worker, so that what comes meanwhile is one batch
//   other      — answers at once
// The three parks on the socket count their run, and whether the socket was
// ready for it, which poll(2) says.
//
// What is checked:
//   - an event of the connection's own, collected before the watch and in the
//     same batch, does not wake the request: the socket is still full;
//   - nor does what the client sends while bytes of an earlier response wait
//     to go out; the request resumes when there is room, and what the client
//     sent is then served;
//   - room does not wake a request that waits to read, and what was waiting
//     for that room still goes out;
//   - a client that leaves ends the connection in every one of them;
//   - a watch_fd_stream that is refused, because the fd is another watch's,
//     leaves that watch as it was;
//   - a wake fn that watches the socket while a flush waits for room does not
//     stop that flush, whether its connection is parked there or not, or the fn
//     then watches a fd that is refused (#467).
import core
import server
import sync.stdatomic
import testkit
import time
import transport
import vtest

#include <poll.h>
#include <unistd.h>
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.pipe(fds &i32) int
fn C.close(fd int) int
fn C.vanilla_poll(fds voidptr, nfds u64, timeout int) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.vanilla_send(fd int, buf voidptr, n u64, flags int) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int

const os_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'
const os_big_len = 6 * 1024 * 1024
const os_big_head = 'HTTP/1.1 200 OK\r\nContent-Length: 6291456\r\n\r\n'
const os_nap = time.Duration(60 * time.millisecond)

// OsState is what the worker thread and the check share: atomics.
struct OsState {
mut:
	parked  i64
	pipe_w  i64
	runs    i64 // of the parks on the socket
	unready i64 // those that found the socket not ready for what they wait
	failed  i64 // those told of an error
	filled  i64 // bytes that /fill put in the socket
}

const oss = &OsState{}

fn os_poll(fd int, events i16) bool {
	mut p := C.pollfd{
		fd:     fd
		events: events
	}
	return C.vanilla_poll(&p, 1, 0) == 1
}

fn os_run(fd int, failed bool, events i16) {
	mut s := unsafe { oss }
	stdatomic.add_i64(&s.runs, 1)
	if !failed && !os_poll(fd, events) {
		stdatomic.add_i64(&s.unready, 1)
	}
}

// It answers nothing: a flush that waits would change what the socket is
// registered for, and /fill leaves no room for one.
fn os_piped(mut _out []u8, fd int, _failed bool, _payload voidptr, _state voidptr, mut _el core.EventLoop) core.Step {
	C.close(fd)
	return .done
}

fn os_writable(mut out []u8, fd int, failed bool, _payload voidptr, _state voidptr, mut _el core.EventLoop) core.Step {
	os_run(fd, failed, i16(C.POLLOUT))
	core.append_str(mut out, os_ok)
	return .done
}

fn os_readable(mut out []u8, fd int, failed bool, _payload voidptr, _state voidptr, mut _el core.EventLoop) core.Step {
	os_run(fd, failed, i16(C.POLLIN))
	core.append_str(mut out, os_ok)
	return .done
}

fn os_handler(req []u8, mut out []u8, client_fd int, _state voidptr, mut el core.EventLoop) core.Step {
	mut s := unsafe { oss }
	match req.bytestr().all_after(' ').all_before(' ') {
		'/big' {
			core.append_str(mut out, os_big_head)
			out << []u8{len: os_big_len, init: `b`}
			return .done
		}
		'/pipe' {
			mut fds := [2]i32{}
			C.pipe(&fds[0])
			stdatomic.store_i64(&s.pipe_w, i64(fds[1]))
			el.watch_fd(int(fds[0]), .readable, os_piped, unsafe { nil })
		}
		'/fill' {
			chunk := []u8{len: 65536, init: `f`}
			mut n := 0
			for {
				put := C.vanilla_send(client_fd, chunk.data, u64(chunk.len), C.MSG_NOSIGNAL | C.MSG_DONTWAIT)
				if put <= 0 {
					break
				}
				n += put
			}
			stdatomic.store_i64(&s.filled, n)
			el.watch_fd(client_fd, .writable, os_writable, unsafe { nil })
		}
		'/room' {
			el.watch_fd(client_fd, .writable, os_writable, unsafe { nil })
		}
		'/more' {
			el.watch_fd(client_fd, .readable, os_readable, unsafe { nil })
		}
		'/nap' {
			time.sleep(os_nap)
			core.append_str(mut out, os_ok)
			return .done
		}
		else {
			core.append_str(mut out, os_ok)
			return .done
		}
	}

	stdatomic.add_i64(&s.parked, 1)
	return .suspend
}

fn os_start() !&vtest.Harness {
	mut s := unsafe { oss }
	for p in [&s.parked, &s.pipe_w, &s.runs, &s.unready, &s.filled] {
		stdatomic.store_i64(p, 0)
	}
	return vtest.start(server.ServerConfig{
		io_multiplexing: .epoll
		workers:         1
		handler:         os_handler
	})
}

fn os_dial(h &vtest.Harness) !int {
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	if !testkit.fd_wait_writable(fd, 5000) {
		return error('no connection')
	}
	return fd
}

fn os_send(fd int, paths ...string) {
	mut req := []u8{}
	for p in paths {
		req << 'GET ${p} HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
	}
	assert testkit.fd_write_all(fd, req, 5000)
}

fn os_until(counter &i64, want i64) bool {
	for _ in 0 .. 5000 {
		if stdatomic.load_i64(counter) == want {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

// os_take reads n bytes, or what comes in five seconds.
fn os_take(fd int, n int) []u8 {
	mut got := []u8{len: n}
	mut have := 0
	sw := time.new_stopwatch()
	for have < n && sw.elapsed().seconds() < 5 {
		r := C.vanilla_recv(fd, unsafe { &u8(got.data) + have }, u64(n - have), C.MSG_DONTWAIT)
		if r > 0 {
			have += r
		} else if r == 0 {
			break
		} else {
			time.sleep(time.millisecond)
		}
	}
	return got[..have].clone()
}

// The end of every check: the client leaves, and its connection with it.
fn os_end(mut h vtest.Harness, fd int) {
	mut srv := h.server_ref()
	transport.close_fd(fd)
	assert os_until(&srv.active_conns.n, 0), 'the connection outlived its client'
	h.stop()
}

fn test_an_event_older_than_the_watch() ! {
	mut s := unsafe { oss }
	mut h := os_start()!
	fd := os_dial(h)!
	// A watch on the socket ends: its registration is the worker's from here on.
	os_send(fd, '/room')
	assert os_take(fd, os_ok.len).bytestr() == os_ok
	os_send(fd, '/pipe', '/fill')
	assert os_until(&s.parked, 2)
	busy := os_dial(h)!
	os_send(busy, '/nap')
	time.sleep(os_nap / 3) // the worker is in the nap
	b := u8(1)
	C.vanilla_write(int(stdatomic.load_i64(&s.pipe_w)), &b, 1) // first: /pipe ends, /fill parks
	time.sleep(5 * time.millisecond)
	os_send(fd, '/last') // then the socket's own event, in the same batch
	assert os_until(&s.parked, 3)
	time.sleep(50 * time.millisecond)
	assert stdatomic.load_i64(&s.runs) == 1, 'the request was woken with the socket full'
	filled := int(stdatomic.load_i64(&s.filled))
	assert filled > 0
	got := os_take(fd, filled + 2 * os_ok.len)
	assert got.len == filled + 2 * os_ok.len
	assert got[filled..].bytestr() == os_ok + os_ok
	assert stdatomic.load_i64(&s.runs) == 2 && stdatomic.load_i64(&s.unready) == 0
	transport.close_fd(busy)
	os_end(mut h, fd)
}

// The same with an event that has the bit the watch waits for, though what it
// told of is gone: the bytes were read before the request parked.
fn test_an_event_of_bytes_already_read() ! {
	mut s := unsafe { oss }
	mut h := os_start()!
	fd := os_dial(h)!
	os_send(fd, '/room')
	assert os_take(fd, os_ok.len).bytestr() == os_ok
	os_send(fd, '/pipe')
	assert os_until(&s.parked, 2)
	busy := os_dial(h)!
	os_send(busy, '/nap')
	time.sleep(os_nap / 3)
	b := u8(1)
	C.vanilla_write(int(stdatomic.load_i64(&s.pipe_w)), &b, 1) // first: it goes on to read /more
	time.sleep(5 * time.millisecond)
	os_send(fd, '/more')
	assert os_until(&s.parked, 3)
	time.sleep(50 * time.millisecond)
	assert stdatomic.load_i64(&s.runs) == 1, 'the request was woken with nothing to read'
	os_send(fd, '/last')
	assert os_take(fd, 2 * os_ok.len).bytestr() == os_ok + os_ok
	assert stdatomic.load_i64(&s.runs) == 2 && stdatomic.load_i64(&s.unready) == 0
	transport.close_fd(busy)
	os_end(mut h, fd)
}

fn test_bytes_from_the_client_while_a_flush_waits() ! {
	mut s := unsafe { oss }
	mut h := os_start()!
	fd := os_dial(h)!
	os_send(fd, '/big', '/room')
	assert os_until(&s.parked, 1)
	time.sleep(30 * time.millisecond) // the flush has filled the socket
	os_send(fd, '/last')
	time.sleep(50 * time.millisecond)
	assert stdatomic.load_i64(&s.runs) == 0, 'the request was woken with the socket full'
	got := os_take(fd, os_big_head.len + os_big_len + 2 * os_ok.len)
	assert got.len == os_big_head.len + os_big_len + 2 * os_ok.len
	assert got[os_big_head.len + os_big_len..].bytestr() == os_ok + os_ok
	assert stdatomic.load_i64(&s.runs) == 1 && stdatomic.load_i64(&s.unready) == 0
	os_end(mut h, fd)
}

fn test_room_while_a_request_waits_to_read() ! {
	mut s := unsafe { oss }
	mut h := os_start()!
	fd := os_dial(h)!
	os_send(fd, '/big', '/more')
	assert os_until(&s.parked, 1)
	// All of /big comes, though the client sends nothing.
	assert os_take(fd, os_big_head.len + os_big_len).len == os_big_head.len + os_big_len
	time.sleep(50 * time.millisecond)
	assert stdatomic.load_i64(&s.runs) == 0, 'the request was woken with nothing to read'
	os_send(fd, '/last')
	assert os_take(fd, 2 * os_ok.len).bytestr() == os_ok + os_ok
	assert stdatomic.load_i64(&s.runs) == 1 && stdatomic.load_i64(&s.unready) == 0
	os_end(mut h, fd)
}

// The client resets the connection: nothing it waits for comes any more.
fn test_a_reset_ends_either_wait() ! {
	mut s := unsafe { oss }
	for path in ['/room', '/more'] {
		mut h := os_start()!
		mut srv := h.server_ref()
		fd := os_dial(h)!
		os_send(fd, '/big', path)
		assert os_until(&s.parked, 1)
		time.sleep(30 * time.millisecond)
		transport.close_fd(fd) // with bytes unread: a reset
		assert os_until(&srv.active_conns.n, 0), '${path}: the connection outlived its client'
		h.stop()
	}
}

// A connection taken over: one watch_fd_background on a fd that never blocks a
// write, then the same fd again, for .writable, as a stream's own.
struct OsSpare {
mut:
	fd   int
	runs i64
	took i64 // 1 + whether the second one was accepted
}

const os_spare = &OsSpare{}

fn os_spare_ready(mut _out []u8, fd int, _failed bool, _payload voidptr, _state voidptr, mut _el core.EventLoop) core.Step {
	mut s := unsafe { os_spare }
	stdatomic.add_i64(&s.runs, 1)
	return .done
}

fn os_lines(buf []u8, mut _out []u8, _fd int, _takeover voidptr, _state voidptr, mut el core.EventLoop) (int, core.Step) {
	mut s := unsafe { os_spare }
	el.watch_fd_background(s.fd, .readable, os_spare_ready, unsafe { nil })
	took := el.watch_fd_stream(s.fd, .writable, os_spare_ready, voidptr(s))
	stdatomic.store_i64(&s.took, if took { i64(2) } else { i64(1) })
	return buf.len, core.Step.done
}

fn os_upgrade(_req []u8, mut out []u8, _fd int, _state voidptr, mut _el core.EventLoop) core.Step {
	if !core.queue_takeover(os_lines, unsafe { nil }) {
		return .close
	}
	core.append_str(mut out, os_ok)
	return .done
}

fn test_a_refused_wait_leaves_the_watch() ! {
	$if tinyc {
		return // takeover is inert there (#173)
	}
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	mut s := unsafe { os_spare }
	s.fd = int(sv[0])
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: .epoll
		workers:         1
		handler:         os_upgrade
	})!
	fd := os_dial(h)!
	os_send(fd, '/up')
	assert os_take(fd, os_ok.len).bytestr() == os_ok
	assert testkit.fd_write_all(fd, 'x'.bytes(), 5000)
	assert os_until(&s.took, 1), 'the fd was given to a second watch'
	b := u8(1)
	assert C.vanilla_send(int(sv[1]), &b, 1, 0) == 1
	assert os_until(&s.runs, 1), 'the watch lost its interest to the one refused'
	os_end(mut h, fd)
	C.close(int(sv[1]))
}

// A connection taken over, which writes more than the sockets hold and then
// parks on its own socket ('p'), or not. Its wake fn watches that socket.
struct OsWoken {
mut:
	handle core.ConnHandle
	big    i64 // big replies written
	wakes  i64
}

const os_no_fd = 900_000 // open nowhere: epoll refuses it
const os_woken = &OsWoken{}

fn os_wake_again(mut _out []u8, fd int, _failed bool, _payload voidptr, _state voidptr, mut el core.EventLoop) core.Step {
	mut s := unsafe { os_woken }
	if el.reason() == .posted {
		el.watch_fd(fd, .readable, os_readable, unsafe { nil })
		if el.post_tag() == 2 {
			el.watch_fd(os_no_fd, .readable, os_readable, unsafe { nil })
		}
		stdatomic.add_i64(&s.wakes, 1)
	}
	return .suspend
}

fn os_big_lines(buf []u8, mut out []u8, fd int, _takeover voidptr, _state voidptr, mut el core.EventLoop) (int, core.Step) {
	mut s := unsafe { os_woken }
	s.handle = el.subscribe(os_wake_again, unsafe { nil })
	out << []u8{len: os_big_len, init: `b`}
	parks := buf[0] == `p`
	if parks {
		el.watch_fd(fd, .readable, os_readable, unsafe { nil })
	}
	stdatomic.add_i64(&s.big, 1)
	return buf.len, if parks { core.Step.suspend } else { core.Step.done }
}

fn os_upgrade_big(_req []u8, mut out []u8, _fd int, _state voidptr, mut _el core.EventLoop) core.Step {
	if !core.queue_takeover(os_big_lines, unsafe { nil }) {
		return .close
	}
	core.append_str(mut out, os_ok)
	return .done
}

fn test_a_wake_fn_that_watches_the_socket_of_a_flush() ! {
	$if tinyc {
		return // takeover is inert there (#173)
	}
	mut s := unsafe { os_woken }
	for how in ['parked', 'open', 'refused'] {
		stdatomic.store_i64(&s.big, 0)
		stdatomic.store_i64(&s.wakes, 0)
		mut h := vtest.start(server.ServerConfig{
			io_multiplexing:      .epoll
			push_mailbox_slots:   16
			push_watermark_bytes: os_big_len + 1024 // above what may wait, or the wake fn cuts its connection
			workers:              1
			handler:              os_upgrade_big
		})!
		fd := os_dial(h)!
		os_send(fd, '/up')
		assert os_take(fd, os_ok.len).bytestr() == os_ok
		assert testkit.fd_write_all(fd, how.bytes(), 5000)
		assert os_until(&s.big, 1)
		time.sleep(30 * time.millisecond) // the flush has filled the socket
		assert s.handle.post_wake(if how == 'refused' { u64(2) } else { 1 }) == .ok
		assert os_until(&s.wakes, 1)
		got := os_take(fd, os_big_len).len
		assert got == os_big_len, '${how}: the flush stopped at ${got} bytes'
		os_end(mut h, fd)
	}
}
