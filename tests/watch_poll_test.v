// How a watch holds its fd and is told of it, where one watch follows another
// on the same number (vanilla#153): on io_uring every watch is a poll request
// of its own, which holds the file until it completes, so one that is replaced
// or given up has to be taken back. epoll replaces the registration, and is the
// reference: each check_*(backend) runs on both.
//
//   * a clientless watch on a number whose file the app has replaced: the old
//     file is let go of (its peer hears of the close), and the new continuation
//     never runs on the old file's readiness;
//   * a watch made twice in one call, for reading and then for writing: once it
//     is done and its fd closed, the peer hears of it;
//   * a request parked on a fd whose number the app gave to another file: it is
//     closed, for nothing can resume it;
//   * a pooled fd whose queue never empties: a reply runs the continuations
//     that wait for it, however many requests went before.
import core
import server
import sync.stdatomic
import testkit
import time
import transport
import vtest

#include <sys/socket.h>
#include <unistd.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.dup2(from int, to int) int
fn C.close(fd int) int
fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int

const wq_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok'

// Wq is what the handler (the one worker) and the checks share.
struct Wq {
mut:
	fd      i64 // what the routes watch
	fresh   i64 // the file /reopen puts under that number
	parked  i64
	old     i64 // runs of the continuation of the first watch
	new     i64 // and of the one that followed
	replies i64 // runs of a pooled fd's continuation
}

const wq = &Wq{}

fn wq_handler(req []u8, mut out []u8, client_fd int, _ voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { wq }
	fd := int(stdatomic.load_i64(&s.fd))
	match req[5] {
		`b` { // /b: a clientless watch
			event_loop.watch_fd_background(fd, .readable, wq_old, unsafe { nil })
		}
		`r` { // /r: another file under the number, and a watch on it
			C.dup2(int(stdatomic.load_i64(&s.fresh)), fd)
			event_loop.watch_fd_background(fd, .readable, wq_new, unsafe { nil })
		}
		`t` { // /t: watched twice
			event_loop.watch_fd_background(fd, .readable, wq_old, unsafe { nil })
			event_loop.watch_fd_background(fd, .writable, wq_new, unsafe { nil })
		}
		`w` { // /w: parks on it
			event_loop.watch_fd(fd, .readable, wq_old, unsafe { nil })
			stdatomic.add_i64(&s.parked, 1)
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

fn wq_new(mut out []u8, _ int, _ bool, _ voidptr, _ voidptr, mut _ core.EventLoop) core.Step {
	mut s := unsafe { wq }
	stdatomic.add_i64(&s.new, 1)
	return .done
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

fn wq_start(backend server.IOBackend) !&vtest.Harness {
	mut s := unsafe { wq }
	stdatomic.store_i64(&s.parked, 0)
	stdatomic.store_i64(&s.old, 0)
	stdatomic.store_i64(&s.new, 0)
	stdatomic.store_i64(&s.replies, 0)
	return vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         wq_handler
		workers:         1
	})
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

fn test_epoll_clientless_watch_on_a_replaced_file() ! {
	$if linux {
		check_clientless_watch_on_a_replaced_file(.epoll)!
	}
}

fn test_epoll_watched_twice_then_closed() ! {
	$if linux {
		check_watched_twice_then_closed(.epoll)!
	}
}

fn test_epoll_parked_on_a_replaced_file() ! {
	$if linux {
		check_parked_on_a_replaced_file(.epoll)!
	}
}

fn test_epoll_a_queue_that_never_empties() ! {
	$if linux {
		check_a_queue_that_never_empties(.epoll)!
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

fn test_iouring_watched_twice_then_closed() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_watched_twice_then_closed(.io_uring)!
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

fn test_iouring_a_queue_that_never_empties() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_a_queue_that_never_empties(.io_uring)!
	}
}
