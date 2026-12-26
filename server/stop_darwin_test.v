// vtest build: macos
module server

import core
import kqueue
import os
import socket
import testkit
import transport

#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

fn C.fcntl(fd int, cmd int, arg int) int
fn C.dup2(oldfd int, newfd int) int
fn C.shutdown(fd int, how int) int
fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int

// A worker that ends, and a watch whose fd the program closed: an accept got
// the number (KqWorker.stop, is_unseen). The kqueue has the connection under it,
// which the worker never heard of. Only what macOS says of the fd tells the two
// apart, and it says something else of a connection once its client reset it.
// tests/shutdown_ends_test.v runs a whole server into this, with live clients.

enum SdClient {
	silent
	half_closed
	closed
	reset
}

fn sd_never(mut out []u8, fd int, failed bool, payload voidptr, worker_state voidptr, mut el core.EventLoop) core.Step {
	return .close
}

fn sd_path() string {
	return os.join_path(os.temp_dir(), 'sd_${os.getpid()}.sock')
}

fn sd_listen(path string) !int {
	return if path == '' {
		socket.create_server_socket(0)!
	} else {
		socket.create_unix_server_socket(path)!
	}
}

// sd_worker is a worker of the server that listens on `listener`, with a
// clientless watch on fd.
fn sd_worker(listener int, path string, fd int) &KqWorker {
	mut w := &KqWorker{
		kq:          kqueue.create_kqueue_fd()
		conns:       []&KqConn{len: kq_table_min, init: unsafe { nil }}
		dead:        &KqConn{}
		inflight:    &core.Counter{}
		active:      &core.Counter{}
		listen_port: socket.local_port(listener)
		listen_path: path
	}
	mut el := core.EventLoop{
		loop_fd:  w.kq
		reactor:  unsafe { voidptr(w) }
		register: kqueue_async_register
	}
	assert el.watch_fd_background(fd, .readable, sd_never, unsafe { nil })
	return w
}

fn sd_is_open(fd int) bool {
	return C.fcntl(fd, C.F_GETFD, 0) >= 0
}

fn test_a_stale_watch_hides_no_connection() ! {
	for path in ['', sd_path()] {
		for kind in [SdClient.silent, .half_closed, .closed, .reset] {
			sd_check_a_stale_watch_hides_no_connection(path, kind)!
		}
	}
}

fn sd_check_a_stale_watch_hides_no_connection(path string, kind SdClient) ! {
	what := '${if path == '' { 'tcp' } else { 'unix' }}, ${kind}'
	listener := sd_listen(path)!
	client := if path == '' {
		transport.dial_tcp('127.0.0.1', socket.local_port(listener))!
	} else {
		transport.dial_unix(path)!
	}
	assert testkit.fd_wait_writable(client, 5000), what
	mut accepted := -1
	for _ in 0 .. 5000 {
		accepted = socket.accept_client(listener)
		if accepted >= 0 {
			break
		}
		C.usleep(1000)
	}
	assert accepted >= 0, what
	fd := testkit.signal_fd(false)
	mut w := sd_worker(listener, path, fd)
	// The program closes the watched fd, and the connection has its number.
	assert C.dup2(accepted, fd) == fd, what
	C.close(accepted)
	w.active.n = 1
	assert kqueue.add_conn_to_kqueue(w.kq, fd, false) == 0, what
	match kind {
		.silent {}
		.half_closed {
			C.shutdown(client, C.SHUT_WR)
		}
		.closed {
			C.close(client)
		}
		.reset {
			linger := [i32(1), 0]! // struct linger: on, no time
			C.setsockopt(client, C.SOL_SOCKET, C.SO_LINGER, &linger[0], 8)
			C.close(client)
		}
	}
	if kind != .silent {
		// Its event is due: the worker, which ends, did not get to it.
		mut event := C.kevent{}
		assert kqueue.wait_kqueue(w.kq, &event, 1, 5000) == 1, what
		assert int(event.ident) == fd, what
	}
	assert w.is_unseen(fd), what
	w.stop()
	close_unseen([w.kq], fd, w.active)
	assert w.active.n == 0, '${what}: the connection is still counted'
	assert !sd_is_open(fd), '${what}: the connection is still open'
	if kind in [.silent, .half_closed] {
		C.close(client)
	}
	C.close(listener)
	C.close(w.kq)
	if path != '' {
		os.rm(path)!
	}
}

// Its address is the connections' own, and it is a stream socket too.
fn test_a_watched_listener_is_no_connection() ! {
	for path in ['', sd_path()] {
		listener := sd_listen(path)!
		mut w := sd_worker(listener, path, listener)
		assert !w.is_unseen(listener), path
		w.active.n = 1 // somebody else's
		w.stop()
		assert !sd_is_open(listener), '${path}: the watch ended, and its fd is open'
		close_unseen([w.kq], listener, w.active)
		assert w.active.n == 1, path
		C.close(w.kq)
		if path != '' {
			os.rm(path)!
		}
	}
}
