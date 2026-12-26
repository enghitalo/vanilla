// suite: one-at-a-time io_uring
// Once its listener is gone, an acceptor must stop, not retry (#163).
// Server.drain() shut the listener down, then closed it, from another
// thread (on epoll the acceptor closes it now: tests/listener_owner_test.v;
// the listener's number can still be lost behind the server's back). The
// epoll acceptor retried every accept() error at once except EAGAIN and the
// out-of-fds ones, so when the close landed between its wake and its
// accept() it spun for the rest of the process: on EBADF, then on
// ENOTSOCK or EINVAL once the number was reused, two stderr lines per turn
// (2.5M "Accept failed: Socket operation on non-socket" in one test process,
// CI run 38019823587). Before the close, a shut-down listener reports EPOLLHUP
// (and EPOLLIN, on AF_UNIX) on every wait, which spun it through epoll_wait.
//
// Each check builds one of those states on purpose, then asserts that the
// process stays near idle:
//   - the listener is shut down but not closed yet (TCP and AF_UNIX);
//   - the listener's number is closed (EBADF), or names a file (ENOTSOCK) or
//     a socket that is not listening (EINVAL), connected or not, while the listening socket stays
//     open under another number: epoll watches the socket, not the number, so a
//     client still wakes the acceptor, whose accept() then fails. That is the
//     close landing between the wake and the accept(), every time.
// The poll reactor polls the number itself: a file or a socket that took it
// can poll readable for good, and its accept() fails the same way. io_uring
// stopped re-arming its accept only once Server.drain() had set the
// draining flag: a listener shut down without it spun the worker.
// With no client to wake the epoll acceptor, Server.shutdown() still ends the
// server (#481).
//
// kqueue (macOS) has neither state. shutdown(2) on a listening socket fails
// there with ENOTCONN and the socket goes on accepting, so Server.drain()
// wakes a kqueue acceptor, which closes it. And a kqueue watches the number:
// closing it (dup2 onto it closes it too) drops the filter even while the
// socket lives on under another number, so no client wakes the acceptor
// afterwards. What is left there is the acceptor that is inside its accept()
// burst when the drain comes, and one check builds that:
//   - Server.drain() while a burst of connections is being accepted.
// (An epoll acceptor is woken by the socket, so the checks that lose the
// number already put it there every time.) Those run on kqueue as well, where
// they hold for the reason above.
//
// Windows accepts with a blocking accept(), which the close ends. It has the
// states of a lost number too: a client that connects then ends an accept() that
// was already waiting, and the next one fails. A number that names a file is
// left out there: it is as if it were closed (WSAENOTSOCK). shutdown() on a
// listener does nothing, as on macOS.
import os
import server
import core
import socket
import sync.stdatomic
import testkit
import time
import transport
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <fcntl.h>
#include <sys/socket.h>

fn C.clock() i64 // this process's CPU time, in CLOCKS_PER_SEC (1e6 on POSIX) units
fn C.open(path &char, flags int) int
fn C.close(fd int) int
fn C.dup(fd int) int
fn C.dup2(oldfd int, newfd int) int
fn C.shutdown(fd int, how int) int
fn C.socket(domain int, typ int, protocol int) int
fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.connect(fd int, addr voidptr, len u32) int

const lg_req = 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'
const lg_burst = 64 // connections queued at once; under the listen backlog
const lg_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok'

const lg_stops = &core.Counter{} // on_worker_stop calls

fn lg_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	core.append_str(mut out, lg_ok)
	return .done
}

// What took the listener's number.
enum Lost {
	closed // nothing: accept() fails with EBADF
	file   // /dev/null, readable for good: ENOTSOCK
	socket // a connected socket with a byte to read: EINVAL
	fresh  // a TCP socket that is not connected yet: EINVAL
}

fn lg_start(backend server.IOBackend, path string) !&vtest.Harness {
	return vtest.start(server.ServerConfig{
		io_multiplexing:  backend
		unix_socket_path: path
		handler:          lg_handler
		workers:          4
		on_worker_stop:   fn (_ voidptr) {
			stdatomic.add_i64(&lg_stops.n, 1)
		}
	})!
}

// lg_serves proves the acceptor is up: one request, one response.
fn lg_serves(h &vtest.Harness, path string) ! {
	fd := if path != '' {
		transport.dial_unix(path)!
	} else {
		transport.dial_tcp('127.0.0.1', h.port())!
	}
	defer {
		transport.close_fd(fd)
	}
	assert testkit.fd_write_all(fd, lg_req.bytes(), 2000)
	got := testkit.fd_read_until(fd, lg_ok, 2000)
	assert got == lg_ok, 'the server did not answer: ${got}'
}

// cpu_us_while_idle is the CPU time the whole process used over `ms`, while
// the test thread itself sleeps.
fn cpu_us_while_idle(ms int) i64 {
	cpu0 := C.clock()
	time.sleep(time.Duration(ms) * time.millisecond)
	return C.clock() - cpu0
}

// check_listener_shut_down does what Server.drain() does first, without
// the close that follows it.
fn check_listener_shut_down(backend server.IOBackend, uds bool) ! {
	path := if uds { os.join_path(os.temp_dir(), 'vanilla_lg_${os.getpid()}.sock') } else { '' }
	mut h := lg_start(backend, path)!
	defer {
		h.stop()
	}
	lg_serves(h, path)!
	assert C.shutdown(h.server_ref().socket_fd, C.SHUT_RDWR) == 0
	cpu := cpu_us_while_idle(300)
	assert cpu < 60_000, '${backend}, uds ${uds}: spun on a shut-down listener: ${cpu} us of CPU in 300 ms'
}

// check_listener_number_lost has `lost` take the listener's number while the
// socket stays open as `keep`, then connects a client.
fn check_listener_number_lost(backend server.IOBackend, lost Lost) ! {
	testkit.one_cpu() // for the listener to get its number back
	defer {
		testkit.all_cpus()
	}
	mut h := lg_start(backend, '')!
	defer {
		h.stop()
	}
	lg_serves(h, '')!
	lfd := h.server_ref().socket_fd
	keep := C.dup(lfd)
	assert keep >= 0
	// Made before the number is freed, so the client can't take it.
	client := C.socket(C.AF_INET, C.SOCK_STREAM, 0)
	assert client >= 0
	mut other := [i32(-1), -1]! // C ints
	match lost {
		.closed {
			C.close(lfd)
		}
		.file {
			other[0] = i32(C.open(c'/dev/null', C.O_RDONLY))
			assert other[0] >= 0
			assert C.dup2(other[0], lfd) == lfd
		}
		.socket {
			assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &other[0]) == 0
			assert testkit.fd_write_all(other[1], [u8(`x`)], 2000)
			assert C.dup2(other[0], lfd) == lfd
		}
		.fresh {
			other[0] = i32(C.socket(C.AF_INET, C.SOCK_STREAM, 0))
			assert other[0] >= 0
			assert C.dup2(other[0], lfd) == lfd
		}
	}
	addr := transport.ip_addr('127.0.0.1', h.port()) or { return error('no address') }
	connected := C.connect(client, voidptr(&addr.data[0]), addr.len) == 0
	cpu := cpu_us_while_idle(300)
	// The server ended by itself (#470; on kqueue it ends here), and left alone
	// what took the number: closing it works, and a connection still carries a
	// byte each way.
	assert h.server_ref().shutdown(2000), '${backend}, ${lost}: the server did not end'
	if lost == .socket {
		for fd in [lfd, int(other[1])] {
			assert testkit.fd_write_all(fd, [u8(`y`)], 2000), '${backend}: the server shut down what took the number'
		}
	}
	assert (C.close(lfd) == 0) == (lost != .closed), '${backend}, ${lost}: the server closed what took the number'
	C.close(keep)
	C.close(client)
	for fd in other {
		if fd >= 0 {
			C.close(fd)
		}
	}
	assert connected, '${backend}, ${lost}: the client could not connect'
	assert cpu < 60_000, '${backend}, ${lost}: spun once the listener number was lost: ${cpu} us of CPU in 300 ms'
}

// check_no_client_after_the_number_is_lost ends a server whose listener's number
// was closed, or taken by another socket, with no client to wake its acceptor
// (#481).
fn check_no_client_after_the_number_is_lost(backend server.IOBackend, uds bool, taken bool) ! {
	path := if uds { os.join_path(os.temp_dir(), 'vanilla_lg_${os.getpid()}.sock') } else { '' }
	mut h := lg_start(backend, path)!
	defer {
		h.stop()
	}
	lg_serves(h, path)!
	stops := stdatomic.load_i64(&lg_stops.n)
	lfd := h.server_ref().socket_fd
	mut sv := [i32(-1), -1]!
	if taken {
		assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
		assert C.dup2(sv[0], lfd) == lfd
	} else {
		C.close(lfd)
	}
	assert h.server_ref().shutdown(200), '${backend}, uds ${uds}, taken ${taken}: the server did not end'
	assert stdatomic.load_i64(&lg_stops.n) == stops + 4
	if uds {
		os.rm(path)! // with the number lost, the server leaves the path alone
	}
	if taken {
		assert testkit.fd_write_all(lfd, [u8(`y`)], 2000), '${backend}: the server shut down what took the number'
		for fd in [lfd, int(sv[0]), int(sv[1])] {
			assert C.close(fd) == 0
		}
	}
}

// check_listener_closed_mid_burst calls Server.drain() under an acceptor that
// is busy accepting. On Windows that closes the listener, and its next accept()
// then fails. Each round queues `lg_burst` connections at once and closes the
// listener as soon as the first of them is counted, with the rest still in
// the backlog. Whether the close lands before the acceptor is through is up
// to the scheduler (about every other round, measured on the kqueue worker),
// hence the rounds. Each one is measured on its own: an acceptor that retries
// spins only until the next server's listener takes the number. With `by_us` the
// close is the test's own instead, and a server that notices ends by itself
// (#470): one of the rounds must.
fn check_listener_closed_mid_burst(backend server.IOBackend, by_us bool) ! {
	mut ended := 0
	for round in 0 .. if by_us { 40 } else { 8 } {
		if ended > 0 {
			break
		}
		stops := stdatomic.load_i64(&lg_stops.n)
		mut h := lg_start(backend, '')!
		lg_serves(h, '')!
		addr := transport.ip_addr('127.0.0.1', h.port()) or { return error('no address') }
		mut fds := []int{cap: lg_burst}
		for _ in 0 .. lg_burst {
			fd := C.socket(C.AF_INET, C.SOCK_STREAM, 0)
			assert fd >= 0
			socket.set_blocking(fd, false) // connect() only queues the connection
			fds << fd
		}
		srv := h.server_ref()
		// lg_serves' connection is closed: wait for the worker to count it out.
		mut sw := time.new_stopwatch()
		for stdatomic.load_i64(&srv.active_conns.n) != 0 && sw.elapsed().milliseconds() < 2000 {
			time.sleep(time.millisecond)
		}
		for fd in fds {
			C.connect(fd, voidptr(&addr.data[0]), addr.len)
		}
		sw = time.new_stopwatch()
		for stdatomic.load_i64(&srv.active_conns.n) == 0 && sw.elapsed().milliseconds() < 2000 {
		}
		if by_us {
			C.close(srv.socket_fd)
			time.sleep(20 * time.millisecond)
			if stdatomic.load_i64(&lg_stops.n) > stops {
				ended++
			}
		}
		h.stop() // Server.drain()
		for fd in fds {
			C.close(fd)
		}
		time.sleep(50 * time.millisecond) // the workers drop what was accepted
		cpu := cpu_us_while_idle(150)
		assert cpu < 60_000, '${backend}, round ${round}: spun once the listener was closed under a burst: ${cpu} us of CPU in 150 ms'
	}
	assert !by_us || ended > 0, 'no server ended by itself once its listener was closed'
}

fn test_epoll_acceptor_stops_on_shut_down_listener() ! {
	$if linux {
		check_listener_shut_down(.epoll, false)!
		check_listener_shut_down(.epoll, true)!
	}
}

fn test_epoll_acceptor_stops_when_listener_number_is_lost() ! {
	$if linux {
		check_listener_number_lost(.epoll, .closed)!
		check_listener_number_lost(.epoll, .file)!
		check_listener_number_lost(.epoll, .socket)!
		check_listener_number_lost(.epoll, .fresh)!
	}
}

fn test_epoll_server_ends_when_listener_number_is_lost() ! {
	$if linux {
		for uds in [false, true] {
			check_no_client_after_the_number_is_lost(.epoll, uds, false)!
			check_no_client_after_the_number_is_lost(.epoll, uds, true)!
		}
	}
}

// On macOS `IOBackend` has the single member `kqueue` (= 0), so the casts keep
// this file compiling on every OS.
fn test_kqueue_acceptor_stops_when_listener_number_is_lost() ! {
	$if macos {
		check_listener_number_lost(unsafe { server.IOBackend(0) }, .closed)!
		check_listener_number_lost(unsafe { server.IOBackend(0) }, .file)!
		check_listener_number_lost(unsafe { server.IOBackend(0) }, .socket)!
		check_listener_number_lost(unsafe { server.IOBackend(0) }, .fresh)!
	}
}

fn test_kqueue_acceptor_stops_when_listener_closes_mid_burst() ! {
	$if macos {
		check_listener_closed_mid_burst(unsafe { server.IOBackend(0) }, false)!
		check_listener_closed_mid_burst(unsafe { server.IOBackend(0) }, true)!
	}
}

fn test_iocp_acceptor_stops_when_listener_number_is_lost() ! {
	$if windows {
		check_listener_number_lost(.iocp, .closed)!
		check_listener_number_lost(.iocp, .socket)!
		check_listener_number_lost(.iocp, .fresh)!
	}
}

fn test_iocp_acceptor_stops_when_listener_closes_mid_burst() ! {
	$if windows {
		check_listener_closed_mid_burst(.iocp, false)!
	}
}

// TCP only: shutdown(2) on an AF_UNIX listener completes no accept on io_uring
// (docs/LOCAL_IPC.md).
fn test_iouring_acceptor_stops_on_shut_down_listener() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_listener_shut_down(.io_uring, false)!
	}
}

fn test_poll_acceptor_stops_on_shut_down_listener() ! {
	$if linux {
		$if vanilla_poll ? {
			check_listener_shut_down(.poll, false)!
			check_listener_shut_down(.poll, true)!
		}
	}
}

fn test_poll_acceptor_stops_when_listener_number_is_lost() ! {
	$if linux {
		$if vanilla_poll ? {
			check_listener_number_lost(.poll, .closed)!
			check_listener_number_lost(.poll, .file)!
			check_listener_number_lost(.poll, .socket)!
			check_listener_number_lost(.poll, .fresh)!
		}
	}
}
