// suite: one-at-a-time io_uring
// How a watch holds its fd and is told of it, where one watch follows another
// on the same number (vanilla#153): on io_uring every watch is a poll request
// of its own, which holds the file until it completes, so one that is replaced
// or given up has to be taken back. epoll replaces the registration, and is the
// reference: each check_*(backend) runs on both.
//
//   * a watch made twice in one call, for reading and then for writing: once it
//     is done and its fd closed, the peer hears of it;
//   * a request that watched its own client's socket, went on on another fd and
//     then closes: the client hears of it;
//   * a watch whose fd the runtime closes at once (the call that made it did not
//     suspend), and another request's on a new file, which gets the number before
//     the first poll reaches the kernel: only its own readiness runs it;
//   * a clientless watch on a number whose file the app has replaced: the old
//     file is let go of (its peer hears of the close), and the new continuation
//     never runs on the old file's readiness;
//   * a request parked on a fd whose number the app gave to another file: it is
//     closed, for nothing can resume it;
//   * a request that watched a fd and, in the same call, gave it to a clientless
//     watch: it is answered or closed, never left waiting, and not closed if it
//     then waits on that fd again, or on another;
//   * a clientless watch at the head of a pooled fd's queue, which watches the
//     fd again: the request behind it keeps its place;
//   * a watch of on_worker_start's that found no room in the ring: it runs
//     without waiting for the first client;
//   * a request that timed out, and put a new connection under the number of the
//     pooled one it gave up: that one's peer hears of it, and the next request
//     gets its own reply;
//   * a peer that closed its half and does not read: a request that waits for
//     room to write to it is not told of any before there is;
//   * a client that closed its half with requests unanswered, and then resets:
//     its parked request ends at once;
//   * a client that closes its half while a handler runs, on a connection that
//     has parked before: it hears of the server's close;
//   * a pooled fd whose queue never empties: a reply runs the continuations
//     that wait for it, however many requests went before.
import core
import server
import sync.stdatomic
import testkit
import time
import transport
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <sys/socket.h>
#include <unistd.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.dup2(from int, to int) int
fn C.dup(fd int) int
fn C.close(fd int) int
fn C.shutdown(fd int, how int) int
fn C.setsockopt(fd int, level int, name int, val voidptr, len u32) int
fn C.vanilla_send(fd int, buf voidptr, n u64, flags int) int
fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int

const wq_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok'

// Wq is what the handler (the one worker) and the checks share.
struct Wq {
mut:
	fd      i64 // what the routes watch
	fresh   i64 // the file /n and /r put under that number
	parked  i64
	old     i64 // runs of the continuation of the first watch
	new     i64 // and of the one that followed
	replies i64 // runs of the continuation that reads
	redials i64 // and of the one that puts a new connection under the number
}

const wq = &Wq{}

fn wq_handler(req []u8, mut out []u8, client_fd int, _ voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { wq }
	fd := int(stdatomic.load_i64(&s.fd))
	match req[5] {
		`t` { // /t: watched twice
			event_loop.watch_fd(fd, .readable, wq_old, unsafe { nil })
			event_loop.watch_fd(fd, .writable, wq_new, unsafe { nil })
			return .suspend
		}
		`c` { // /c: its client's socket, then another fd
			event_loop.watch_fd(client_fd, .readable, wq_old, unsafe { nil })
			event_loop.watch_fd(fd, .readable, wq_bye, unsafe { nil })
			stdatomic.add_i64(&s.parked, 1)
			return .suspend
		}
		`d` { // /d: a watch and no park, so the runtime closes the fd
			event_loop.watch_fd(fd, .readable, wq_old, unsafe { nil })
		}
		`n` { // /n: another file under the number, and a park on it
			C.dup2(int(stdatomic.load_i64(&s.fresh)), fd)
			event_loop.watch_fd(fd, .readable, wq_two, unsafe { nil })
			stdatomic.add_i64(&s.parked, 1)
			return .suspend
		}
		`b` { // /b: a clientless watch
			event_loop.watch_fd_background(fd, .readable, wq_old, unsafe { nil })
		}
		`r` { // /r: another file under the number, and a clientless watch on it
			C.dup2(int(stdatomic.load_i64(&s.fresh)), fd)
			event_loop.watch_fd_background(fd, .readable, wq_ran, unsafe { nil })
		}
		`u` { // /u: a clientless watch, twice
			event_loop.watch_fd_background(fd, .readable, wq_old, unsafe { nil })
			event_loop.watch_fd_background(fd, .writable, wq_ran, unsafe { nil })
		}
		`h` { // /h: parks on it, and hands it to a clientless watch
			event_loop.watch_fd(fd, .readable, wq_old, unsafe { nil })
			event_loop.watch_fd_background(fd, .readable, wq_ran, unsafe { nil })
			stdatomic.add_i64(&s.parked, 1)
			return .suspend
		}
		`x`, `y` { // the same, and then parks on it after all (/x), or on another (/y)
			event_loop.watch_fd(fd, .readable, wq_old, unsafe { nil })
			event_loop.watch_fd_background(fd, .readable, wq_ran, unsafe { nil })
			next := if req[5] == `x` { fd } else { int(stdatomic.load_i64(&s.fresh)) }
			event_loop.watch_fd(next, .readable, wq_bye, unsafe { nil })
			stdatomic.add_i64(&s.parked, 1)
			return .suspend
		}
		`w` { // /w: parks on it
			event_loop.watch_fd(fd, .readable, wq_old, unsafe { nil })
			stdatomic.add_i64(&s.parked, 1)
			return .suspend
		}
		`e` { // /e: closes the connection, a while later
			stdatomic.add_i64(&s.parked, 1)
			time.sleep(30 * time.millisecond)
			return .close
		}
		`v` { // /v: parks on it, for room to write
			event_loop.watch_fd(fd, .writable, wq_new, unsafe { nil })
			stdatomic.add_i64(&s.parked, 1)
			return .suspend
		}
		`q` { // /q: parks on it, the app's, for a tenth of a second at most
			event_loop.watch_fd_persistent_deadline(fd, .readable, wq_redial, unsafe { nil }, 100)
			return .suspend
		}
		`p` { // /p: parks on it, the app's
			event_loop.watch_fd_persistent(fd, .readable, wq_reply, unsafe { nil })
			stdatomic.add_i64(&s.parked, 1)
			return .suspend
		}
		else {}
	}
	core.append_str(mut out, wq_ok)
	return .done
}

fn wq_old(mut out []u8, _ int, _ bool, _ voidptr, _ voidptr, mut _ core.EventLoop) core.Step {
	mut s := unsafe { wq }
	stdatomic.add_i64(&s.old, 1)
	return .done
}

fn wq_new(mut out []u8, fd int, _ bool, _ voidptr, _ voidptr, mut _ core.EventLoop) core.Step {
	mut s := unsafe { wq }
	stdatomic.add_i64(&s.new, 1)
	C.close(fd)
	core.append_str(mut out, wq_ok)
	return .done
}

// wq_ran is wq_new of a clientless watch, whose fd the runtime closes.
fn wq_ran(mut out []u8, _ int, _ bool, _ voidptr, _ voidptr, mut _ core.EventLoop) core.Step {
	mut s := unsafe { wq }
	stdatomic.add_i64(&s.new, 1)
	return .done
}

// wq_redial gives up on the connection, and puts a new one under its number.
fn wq_redial(mut out []u8, fd int, _ bool, _ voidptr, _ voidptr, mut _ core.EventLoop) core.Step {
	mut s := unsafe { wq }
	if stdatomic.load_i64(&s.redials) > 0 { // taken for one that still has a reply to come
		b := u8(0)
		C.vanilla_read(fd, &b, 1)
		return .done
	}
	stdatomic.add_i64(&s.redials, 1)
	C.dup2(int(stdatomic.load_i64(&s.fresh)), fd)
	core.append_str(mut out, wq_ok)
	return .done
}

// wq_ran_twice is wq_ran that waits for a second byte, and leaves the fd, the
// app's, open.
fn wq_ran_twice(mut out []u8, fd int, _ bool, _ voidptr, _ voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { wq }
	mut b := [1]u8{}
	C.vanilla_read(fd, &b[0], 1)
	if stdatomic.add_i64(&s.new, 1) == 1 {
		event_loop.watch_fd(fd, .readable, wq_ran_twice, unsafe { nil })
		return .suspend
	}
	return .done
}

fn wq_bye(mut out []u8, fd int, _ bool, _ voidptr, _ voidptr, mut _ core.EventLoop) core.Step {
	C.close(fd)
	core.append_str(mut out, wq_ok)
	return .close
}

// wq_two answers once it has read two bytes, one a run.
fn wq_two(mut out []u8, fd int, _ bool, _ voidptr, _ voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { wq }
	stdatomic.add_i64(&s.replies, 1)
	mut b := u8(0)
	if C.vanilla_recv(fd, &b, 1, C.MSG_DONTWAIT) == 1 && b == `2` {
		C.close(fd)
		core.append_str(mut out, wq_ok)
		return .done
	}
	event_loop.watch_fd(fd, .readable, wq_two, unsafe { nil })
	return .suspend
}

fn wq_reply(mut out []u8, fd int, _ bool, _ voidptr, _ voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { wq }
	stdatomic.add_i64(&s.replies, 1)
	mut b := u8(0)
	if C.vanilla_recv(fd, &b, 1, C.MSG_DONTWAIT) != 1 {
		event_loop.watch_fd_persistent(fd, .readable, wq_reply, unsafe { nil })
		return .suspend
	}
	core.append_str(mut out, wq_ok)
	return .done
}

fn wq_pair() (int, int) {
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	return int(sv[0]), int(sv[1])
}

fn wq_reset() {
	mut s := unsafe { wq }
	stdatomic.store_i64(&s.parked, 0)
	stdatomic.store_i64(&s.old, 0)
	stdatomic.store_i64(&s.new, 0)
	stdatomic.store_i64(&s.replies, 0)
	stdatomic.store_i64(&s.redials, 0)
}

fn wq_start(backend server.IOBackend) !&vtest.Harness {
	wq_reset()
	return wq_serve(backend, unsafe { nil })
}

fn wq_serve(backend server.IOBackend, on_worker_start core.WorkerStartFn) !&vtest.Harness {
	return vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         wq_handler
		on_worker_start: on_worker_start
		workers:         1
	})
}

// wq_idle waits until the server has no request in flight.
fn wq_idle(mut h vtest.Harness) bool {
	for _ in 0 .. 2000 {
		if stdatomic.load_i64(&h.server_ref().inflight[0].n) == 0 {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

fn wq_until(p &i64, want i64) bool {
	for _ in 0 .. 2000 {
		if stdatomic.load_i64(p) >= want {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

fn wq_ask(fd int, route string) ! {
	assert testkit.fd_write_all(fd, 'GET /${route} HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 2000)
}

// wq_get asks for `route` and reads its answer.
fn wq_get(fd int, route string) ! {
	wq_ask(fd, route)!
	assert testkit.fd_read_until(fd, '\r\n\r\nok', 2000).ends_with('ok')
}

// wq_hears_close reports whether the peer end of a pair reads its end of file.
fn wq_hears_close(peer int) bool {
	mut b := u8(0)
	for _ in 0 .. 1000 {
		if C.vanilla_recv(peer, &b, 1, C.MSG_DONTWAIT) == 0 {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

fn check_watched_twice_then_closed(backend server.IOBackend) ! {
	mut h := wq_start(backend)!
	mut s := unsafe { wq }
	fd, peer := wq_pair()
	stdatomic.store_i64(&s.fd, i64(fd))
	c := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(c)
		h.stop()
		C.close(peer)
	}
	wq_get(c, 't')!
	assert wq_hears_close(peer), '${backend}: the fd its request closed is still open'
	assert stdatomic.load_i64(&s.old) == 0 && stdatomic.load_i64(&s.new) == 1
}

fn check_watched_its_client_then_closed(backend server.IOBackend) ! {
	mut h := wq_start(backend)!
	mut s := unsafe { wq }
	fd, peer := wq_pair()
	stdatomic.store_i64(&s.fd, i64(fd))
	c := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(c)
		h.stop()
		C.close(peer)
	}
	wq_ask(c, 'c')!
	assert wq_until(&s.parked, 1)
	x := u8(`x`)
	assert C.vanilla_write(peer, &x, 1) == 1
	assert testkit.fd_read_until(c, '\r\n\r\nok', 2000).ends_with('ok')
	assert wq_hears_close(c), '${backend}: a connection that was closed is still open'
}

fn check_the_number_of_a_dropped_watch(backend server.IOBackend) ! {
	mut h := wq_start(backend)!
	mut s := unsafe { wq }
	fd, old_peer := wq_pair()
	fresh, new_peer := wq_pair()
	stdatomic.store_i64(&s.fd, i64(fd))
	stdatomic.store_i64(&s.fresh, i64(fresh))
	c := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(c)
		h.stop()
		C.close(fresh)
		C.close(old_peer)
		C.close(new_peer)
	}
	// Both in one write: the worker answers them in one pass.
	assert testkit.fd_write_all(c, 'GET /d HTTP/1.1\r\nHost: x\r\n\r\nGET /n HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(),
		2000)
	assert wq_until(&s.parked, 1)
	x := u8(`1`)
	assert C.vanilla_write(new_peer, &x, 1) == 1
	assert wq_until(&s.replies, 1)
	time.sleep(50 * time.millisecond)
	runs := stdatomic.load_i64(&s.replies)
	assert runs == 1, '${backend}: ${runs} runs for one byte: a watch that was dropped ran the next one'
	y := u8(`2`)
	assert C.vanilla_write(new_peer, &y, 1) == 1
	assert testkit.fd_read_until(c, '\r\n\r\nokHTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok',
		2000).ends_with('ok')
	assert stdatomic.load_i64(&s.old) == 0, '${backend}: the dropped watch ran'
}

fn check_clientless_watch_on_a_replaced_file(backend server.IOBackend) ! {
	mut h := wq_start(backend)!
	mut s := unsafe { wq }
	fd, old_peer := wq_pair()
	fresh, new_peer := wq_pair()
	stdatomic.store_i64(&s.fd, i64(fd))
	stdatomic.store_i64(&s.fresh, i64(fresh))
	c := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(c)
		h.stop()
		C.close(fresh)
		C.close(old_peer)
		C.close(new_peer)
	}
	wq_get(c, 'b')!
	wq_get(c, 'r')!
	assert wq_hears_close(old_peer), '${backend}: the replaced file is still open'
	assert stdatomic.load_i64(&s.new) == 0, '${backend}: the new watch ran on the old file'
	x := u8(`x`)
	assert C.vanilla_write(new_peer, &x, 1) == 1
	assert wq_until(&s.new, 1), '${backend}: the new watch never ran'
	assert stdatomic.load_i64(&s.old) == 0, '${backend}: the old watch ran'
}

fn check_clientless_watched_twice_then_closed(backend server.IOBackend) ! {
	mut h := wq_start(backend)!
	mut s := unsafe { wq }
	fd, peer := wq_pair()
	stdatomic.store_i64(&s.fd, i64(fd))
	c := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(c)
		h.stop()
		C.close(peer)
	}
	wq_get(c, 'u')!
	assert wq_until(&s.new, 1), '${backend}: the watch never ran'
	assert wq_hears_close(peer), '${backend}: the fd the runtime closed is still open'
	assert stdatomic.load_i64(&s.old) == 0, '${backend}: the first watch ran'
}

fn check_parked_on_a_replaced_file(backend server.IOBackend) ! {
	mut h := wq_start(backend)!
	mut s := unsafe { wq }
	fd, old_peer := wq_pair()
	fresh, new_peer := wq_pair()
	stdatomic.store_i64(&s.fd, i64(fd))
	stdatomic.store_i64(&s.fresh, i64(fresh))
	parked := transport.dial_tcp('127.0.0.1', h.port())!
	c := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(parked)
		transport.close_fd(c)
		h.stop()
		C.close(fd)
		C.close(fresh)
		C.close(old_peer)
		C.close(new_peer)
	}
	wq_ask(parked, 'w')!
	assert wq_until(&s.parked, 1)
	wq_get(c, 'r')!
	assert wq_hears_close(parked), '${backend}: a request that nothing can resume is still open'
	wq_get(c, 'ok')!
	assert wq_idle(mut h), '${backend}: it is still in flight'
}

fn check_a_fd_handed_to_a_clientless_watch(backend server.IOBackend) ! {
	mut h := wq_start(backend)!
	mut s := unsafe { wq }
	fd, peer := wq_pair()
	stdatomic.store_i64(&s.fd, i64(fd))
	c := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(c)
		h.stop()
		C.close(peer)
	}
	wq_ask(c, 'h')!
	assert wq_until(&s.parked, 1)
	x := u8(`x`)
	assert C.vanilla_write(peer, &x, 1) == 1
	assert wq_until(&s.new, 1), '${backend}: the clientless watch never ran'
	assert wq_idle(mut h), '${backend}: the request waits for good'
}

fn check_a_timed_out_request_that_redials(backend server.IOBackend) ! {
	mut h := wq_start(backend)!
	mut s := unsafe { wq }
	fd, old_peer := wq_pair()
	fresh, new_peer := wq_pair()
	stdatomic.store_i64(&s.fd, i64(fd))
	stdatomic.store_i64(&s.fresh, i64(fresh))
	c := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(c)
		h.stop()
		C.close(fd)
		C.close(fresh)
		C.close(old_peer)
		C.close(new_peer)
	}
	wq_get(c, 'q')!
	assert wq_hears_close(old_peer), '${backend}: the connection it gave up is still open'
	wq_ask(c, 'p')!
	assert wq_until(&s.parked, 1)
	x := u8(`x`)
	assert C.vanilla_write(new_peer, &x, 1) == 1
	assert testkit.fd_read_until(c, '\r\n\r\nok', 2000).ends_with('ok'), '${backend}: the reply on the new connection went to someone else'
	assert stdatomic.load_i64(&s.redials) == 1, '${backend}: the timed out request ran again, on the new connection'
}

fn check_no_room_to_write_after_the_peers_fin(backend server.IOBackend) ! {
	mut h := wq_start(backend)!
	mut s := unsafe { wq }
	fd, peer := wq_pair()
	stdatomic.store_i64(&s.fd, i64(fd))
	c := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(c)
		h.stop()
		C.close(peer)
	}
	mut b := []u8{len: 65536}
	mut full := 0
	for {
		n := C.vanilla_send(fd, b.data, u64(b.len), C.MSG_DONTWAIT)
		if n <= 0 {
			break
		}
		full += n
	}
	C.shutdown(peer, C.SHUT_WR)
	wq_ask(c, 'v')!
	assert wq_until(&s.parked, 1)
	time.sleep(50 * time.millisecond)
	assert stdatomic.load_i64(&s.new) == 0, '${backend}: told of room to write that there is not'
	for full > 0 {
		n := C.vanilla_recv(peer, b.data, u64(b.len), 0)
		assert n > 0
		full -= n
	}
	assert testkit.fd_read_until(c, '\r\n\r\nok', 2000).ends_with('ok'), '${backend}: not told of the room there is'
	assert stdatomic.load_i64(&s.new) == 1
	// The poll that waited was a lasting one: left armed, it would hold the file.
	C.close(fd)
	assert wq_hears_close(peer), '${backend}: a poll outlived its watch'
}

fn check_a_reset_after_the_fin(backend server.IOBackend) ! {
	mut h := wq_start(backend)!
	mut s := unsafe { wq }
	fd, peer := wq_pair()
	stdatomic.store_i64(&s.fd, i64(fd))
	c := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		h.stop()
		C.close(peer)
	}
	// A request that parks for good, one behind it, and a FIN: the client may
	// still read, so both are to be answered.
	wq_ask(c, 'w')!
	assert wq_until(&s.parked, 1)
	wq_ask(c, 'ok')!
	C.shutdown(c, C.SHUT_WR)
	time.sleep(50 * time.millisecond)
	assert stdatomic.load_i64(&h.server_ref().inflight[0].n) == 1, '${backend}: dropped with a request behind it'
	hard := [i32(1), 0]! // l_onoff, l_linger: close(2) resets
	assert C.setsockopt(c, C.SOL_SOCKET, C.SO_LINGER, &hard[0], 8) == 0
	C.close(c)
	assert wq_idle(mut h), '${backend}: the client is gone, and its request still waits'
}

fn check_a_fin_while_the_handler_runs(backend server.IOBackend) ! {
	mut h := wq_start(backend)!
	mut s := unsafe { wq }
	fd, peer := wq_pair()
	stdatomic.store_i64(&s.fd, i64(fd))
	c := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(c)
		h.stop()
		C.close(peer)
	}
	wq_get(c, 'v')!
	wq_ask(c, 'e')!
	assert wq_until(&s.parked, 2)
	C.shutdown(c, C.SHUT_WR)
	assert wq_hears_close(c), '${backend}: the server closed it, and the client does not hear of it'
}

fn check_a_request_that_waits_elsewhere(backend server.IOBackend) ! {
	for route in ['x', 'y'] {
		mut h := wq_start(backend)!
		mut s := unsafe { wq }
		fd, peer := wq_pair()
		fresh, new_peer := wq_pair()
		stdatomic.store_i64(&s.fd, i64(fd))
		stdatomic.store_i64(&s.fresh, i64(fresh))
		c := transport.dial_tcp('127.0.0.1', h.port())!
		defer {
			transport.close_fd(c)
			h.stop()
			C.close(peer)
			C.close(new_peer)
		}
		wq_ask(c, route)!
		assert wq_until(&s.parked, 1)
		time.sleep(20 * time.millisecond) // time enough to close it by mistake
		x := u8(`x`)
		assert C.vanilla_write(if route == 'x' { peer } else { new_peer }, &x, 1) == 1
		assert testkit.fd_read_until(c, '\r\n\r\nok', 2000).ends_with('ok'), '${backend}: /${route} was closed while it could go on'
	}
}

fn check_a_clientless_head_that_waits_on(backend server.IOBackend) ! {
	mut s := unsafe { wq }
	fd, peer := wq_pair()
	wq_reset()
	stdatomic.store_i64(&s.fd, i64(fd))
	mut h := wq_serve(backend, fn (_ voidptr, mut event_loop core.EventLoop) {
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&wq.fd)), .readable, wq_ran_twice, unsafe { nil })
	})!
	c := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(c)
		h.stop()
		C.close(fd)
		C.close(peer)
	}
	wq_ask(c, 'p')!
	assert wq_until(&s.parked, 1)
	for i, b in 'xyz'.bytes() {
		assert C.vanilla_write(peer, &b, 1) == 1
		if i < 2 {
			assert wq_until(&s.new, i + 1), '${backend}: the clientless watch did not run for byte ${i}'
		}
	}
	assert testkit.fd_read_until(c, '\r\n\r\nok', 2000).ends_with('ok'), '${backend}: the request behind it lost its place'
}

fn check_more_watches_than_the_ring_takes(backend server.IOBackend) ! {
	mut s := unsafe { wq }
	fd, peer := wq_pair()
	wq_reset()
	stdatomic.store_i64(&s.fd, i64(fd))
	x := u8(`x`)
	assert C.vanilla_write(peer, &x, 1) == 1 // ready before it is watched
	mut h := wq_serve(backend, fn (_ voidptr, mut event_loop core.EventLoop) {
		// The ring takes 16384 at once: this is more than twice that. Nothing makes these ready. (With a lower
		// limit of open files the ring takes them all, and the check says less.)
		quiet := testkit.signal_fd(false)
		for _ in 0 .. 40_000 {
			event_loop.watch_fd(C.dup(quiet), .readable, wq_old, unsafe { nil })
		}
		event_loop.watch_fd(int(stdatomic.load_i64(&wq.fd)), .readable, wq_ran, unsafe { nil })
	})!
	defer {
		h.stop()
		C.close(peer)
	}
	assert wq_until(&s.new, 1), '${backend}: the last watch waits for something else to happen'
}

fn check_a_queue_that_never_empties(backend server.IOBackend) ! {
	mut h := wq_start(backend)!
	mut s := unsafe { wq }
	fd, peer := wq_pair()
	stdatomic.store_i64(&s.fd, i64(fd))
	mut c := [transport.dial_tcp('127.0.0.1', h.port())!, transport.dial_tcp('127.0.0.1', h.port())!]
	defer {
		transport.close_fd(c[0])
		transport.close_fd(c[1])
		h.stop()
		C.close(fd)
		C.close(peer)
	}
	wq_ask(c[0], 'p')!
	assert wq_until(&s.parked, 1)
	wq_ask(c[1], 'p')!
	assert wq_until(&s.parked, 2)
	rounds := 100
	x := u8(`x`)
	for i in 0 .. rounds {
		assert C.vanilla_write(peer, &x, 1) == 1
		assert testkit.fd_read_until(c[i % 2], '\r\n\r\nok', 2000).ends_with('ok'), '${backend}: round ${i}'
		wq_ask(c[i % 2], 'p')!
		assert wq_until(&s.parked, i + 3)
	}
	// One run answers, one finds nothing yet for the request behind.
	runs := stdatomic.load_i64(&s.replies)
	assert runs <= 3 * rounds, '${backend}: ${runs} runs for ${rounds} replies'
}

fn test_epoll_watched_twice_then_closed() ! {
	$if linux {
		check_watched_twice_then_closed(.epoll)!
	}
}

fn test_epoll_watched_its_client_then_closed() ! {
	$if linux {
		check_watched_its_client_then_closed(.epoll)!
	}
}

fn test_epoll_the_number_of_a_dropped_watch() ! {
	$if linux {
		check_the_number_of_a_dropped_watch(.epoll)!
	}
}

fn test_epoll_a_queue_that_never_empties() ! {
	$if linux {
		check_a_queue_that_never_empties(.epoll)!
	}
}

fn test_iouring_watched_twice_then_closed() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_watched_twice_then_closed(.io_uring)!
	}
}

fn test_iouring_watched_its_client_then_closed() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_watched_its_client_then_closed(.io_uring)!
	}
}

fn test_iouring_the_number_of_a_dropped_watch() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_the_number_of_a_dropped_watch(.io_uring)!
	}
}

fn test_iouring_a_queue_that_never_empties() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_a_queue_that_never_empties(.io_uring)!
	}
}

fn test_epoll_clientless_watch_on_a_replaced_file() ! {
	$if linux {
		check_clientless_watch_on_a_replaced_file(.epoll)!
	}
}

fn test_iouring_clientless_watch_on_a_replaced_file() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_clientless_watch_on_a_replaced_file(.io_uring)!
	}
}

fn test_epoll_clientless_watched_twice_then_closed() ! {
	$if linux {
		check_clientless_watched_twice_then_closed(.epoll)!
	}
}

fn test_iouring_clientless_watched_twice_then_closed() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_clientless_watched_twice_then_closed(.io_uring)!
	}
}

fn test_epoll_parked_on_a_replaced_file() ! {
	$if linux {
		check_parked_on_a_replaced_file(.epoll)!
	}
}

fn test_iouring_parked_on_a_replaced_file() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_parked_on_a_replaced_file(.io_uring)!
	}
}

fn test_epoll_a_fd_handed_to_a_clientless_watch() ! {
	$if linux {
		check_a_fd_handed_to_a_clientless_watch(.epoll)!
	}
}

fn test_iouring_a_fd_handed_to_a_clientless_watch() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_a_fd_handed_to_a_clientless_watch(.io_uring)!
	}
}

fn test_epoll_a_clientless_head_that_waits_on() ! {
	$if linux {
		check_a_clientless_head_that_waits_on(.epoll)!
	}
}

fn test_iouring_a_clientless_head_that_waits_on() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_a_clientless_head_that_waits_on(.io_uring)!
	}
}

fn test_epoll_more_watches_than_the_ring_takes() ! {
	$if linux {
		check_more_watches_than_the_ring_takes(.epoll)!
	}
}

fn test_iouring_more_watches_than_the_ring_takes() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_more_watches_than_the_ring_takes(.io_uring)!
	}
}

fn test_epoll_a_request_that_waits_elsewhere() ! {
	$if linux {
		check_a_request_that_waits_elsewhere(.epoll)!
	}
}

fn test_iouring_a_request_that_waits_elsewhere() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_a_request_that_waits_elsewhere(.io_uring)!
	}
}

fn test_epoll_a_timed_out_request_that_redials() ! {
	$if linux {
		check_a_timed_out_request_that_redials(.epoll)!
	}
}

fn test_iouring_a_timed_out_request_that_redials() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_a_timed_out_request_that_redials(.io_uring)!
	}
}

fn test_epoll_no_room_to_write_after_the_peers_fin() ! {
	$if linux {
		check_no_room_to_write_after_the_peers_fin(.epoll)!
	}
}

fn test_iouring_no_room_to_write_after_the_peers_fin() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_no_room_to_write_after_the_peers_fin(.io_uring)!
	}
}

fn test_epoll_a_reset_after_the_fin() ! {
	$if linux {
		check_a_reset_after_the_fin(.epoll)!
	}
}

fn test_iouring_a_reset_after_the_fin() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_a_reset_after_the_fin(.io_uring)!
	}
}

fn test_epoll_a_fin_while_the_handler_runs() ! {
	$if linux {
		check_a_fin_while_the_handler_runs(.epoll)!
	}
}

fn test_iouring_a_fin_while_the_handler_runs() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_a_fin_while_the_handler_runs(.io_uring)!
	}
}
