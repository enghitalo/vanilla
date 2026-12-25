// vtest build: !windows
// suite: one-at-a-time io_uring
// A listener is closed by the thread that uses it last (#163, #433): on epoll
// and kqueue the server's acceptor, on io_uring and poll the last worker to end its
// accept. (The poll checks need -d vanilla_poll.)
// Server.shutdown() used to shut the listener down and close it from the
// calling thread, while the server's acceptor could still call accept() on
// its number. The next socket() in the process took that number at once: in
// a binary that starts servers one after another (a test binary, where it is
// always fd 3) the next server's listener got it, and the stopped server's
// acceptor accepted that server's connections, which its workers served with
// the stopped server's handler (tests/uds_test.v failed with `expected 5
// responses, got 1`). Now drain() only shuts an epoll listener down while
// the acceptor holds it; the acceptor, woken by that, closes it, and
// drain() waits for the close (socket/listener_state.c.v).
//
// The checks, over TCP and AF_UNIX:
//   * drain() leaves the listener open while its acceptor holds it (held
//     in after_server_start, so it cannot have seen the shutdown yet), and
//     the acceptor closes it once let go;
//   * when drain() returns, the listener's number is free;
//   * a second drain() leaves alone what took that number since, and one
//     made while the first still drains waits as well;
//   * a server that takes the AF_UNIX path while the first still drains keeps
//     its socket file, and so does one that took it before the first was told
//     to end, as in a rolling restart (#481);
//   * drain() before run() closes the listener itself, and run() then
//     returns at once;
//   * the issue's sequence: server A stopped, then server B on the same path,
//     and every connection reaches B's handler.
// Hand-rolled where the test owns the lifecycle (VTEST.md): the held
// acceptor and the run() that must return need their own threads and
// deadlines.
import os
import time
import sync.stdatomic
import server
import core
import testkit
import transport
import vtest

#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.dup2(oldfd int, newfd int) int
fn C.close(fd int) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.vanilla_write(fd int, buf voidptr, n u64) int
fn C.vanilla_read(fd int, buf voidptr, count u64) int

const lo_req = 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const lo_a = 'HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: keep-alive\r\n\r\nA'
const lo_b = 'HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: keep-alive\r\n\r\nB'

// lo_default is the platform's default backend: epoll, or kqueue.
const lo_default = unsafe { server.IOBackend(0) }

fn lo_handler_a(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	core.append_str(mut out, lo_a)
	return .done
}

fn lo_handler_b(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	core.append_str(mut out, lo_b)
	return .done
}

// LoBusy holds lo_handler_slow: it returns once `hold` is 0, or after ten
// seconds.
struct LoBusy {
mut:
	hold i64
}

const lo_busy = &LoBusy{}

// lo_handler_slow keeps its worker busy: a request in flight for the drain.
fn lo_handler_slow(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	sw := time.new_stopwatch()
	for stdatomic.load_i64(&lo_busy.hold) != 0 && sw.elapsed().seconds() < 10 {
		time.sleep(time.millisecond)
	}
	core.append_str(mut out, lo_a)
	return .done
}

fn lo_path(tag string, uds bool) string {
	if !uds {
		return ''
	}
	return os.join_path(os.temp_dir(), 'vanilla_lo_${tag}_${os.getpid()}.sock')
}

// lo_target names the file `fd` refers to in this process ('socket:[inode]'),
// or '' when the number is free. (macOS: 'socket:' for any file.)
fn lo_target(fd int) string {
	$if macos {
		return if C.fcntl(fd, C.F_GETFD, 0) == -1 { '' } else { 'socket:' }
	}
	return os.readlink('/proc/self/fd/${fd}') or { '' }
}

// lo_open reports whether the AF_UNIX socket `inode` still exists: an armed
// accept holds it after its number is closed. (A TCP listener that was shut
// down is in no list.)
fn lo_open(inode string) bool {
	return (os.read_lines('/proc/net/unix') or { []string{} }).any(it.split(' ').contains(inode))
}

// lo_wait_free waits up to `ms` for the number `fd` to be free.
fn lo_wait_free(fd int, ms int) bool {
	for _ in 0 .. ms {
		if lo_target(fd) == '' {
			return true
		}
		time.sleep(time.millisecond)
	}
	return lo_target(fd) == ''
}

// lo_answers fires `n` connections at h and returns how many were answered
// with `want`, the only response its handler gives.
fn lo_answers(mut h vtest.Harness, n int, want string) !int {
	out := h.fire(vtest.repeat(n, vtest.Script{
		rounds: [
			vtest.Round{
				send: lo_req
			},
		]
	}))!
	mut ok := 0
	for c in out.conns {
		if c.connect_err == '' && c.frames.len == 1 && c.frames[0].bytestr() == want {
			ok++
		}
	}
	return ok
}

// lo_start_busy starts a one-worker server whose worker is inside a request,
// until lo_busy.hold is 0.
fn lo_start_busy(backend server.IOBackend, path string) !&vtest.Harness {
	stdatomic.store_i64(&lo_busy.hold, 1)
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing:  backend
		unix_socket_path: path
		workers:          1
		handler:          lo_handler_slow
	})!
	h.fire([vtest.Script{
		rounds: [vtest.Round{
			send: lo_req
			want: 0
		}]
	}])!
	for _ in 0 .. 2000 {
		if stdatomic.load_i64(&h.server_ref().inflight[0].n) == 1 {
			return h
		}
		time.sleep(time.millisecond)
	}
	return error('the request did not reach its handler')
}

// lo_central reports whether the thread in run() accepts.
fn lo_central(backend server.IOBackend) bool {
	$if linux {
		return backend == .epoll
	}
	return true
}

fn check_listener_left_to_acceptor(backend server.IOBackend, uds bool) ! {
	entered := chan bool{cap: 1}
	release := chan bool{cap: 1}
	// The acceptor holds the listener, and waits on it only once this returns:
	// on epoll and kqueue the thread in run(), elsewhere the worker.
	central := lo_central(backend)
	hold := fn [entered, release] () {
		entered <- true
		_ := <-release
	}
	hold_worker := fn [hold] () voidptr {
		hold()
		return unsafe { nil }
	}
	mut srv := server.new_server(server.ServerConfig{
		io_multiplexing:    backend
		port:               0
		unix_socket_path:   lo_path('held', uds)
		workers:            1
		handler:            lo_handler_a
		make_state:         if central { unsafe { nil } } else { hold_worker }
		after_server_start: if central { hold } else { unsafe { nil } }
	})!
	lfd := srv.socket_fd
	listener := lo_target(lfd)
	spawn fn [mut srv] () {
		srv.run()
	}()
	mut started := false
	select {
		_ := <-entered {
			started = true
		}
		2000 * time.millisecond {
		}
	}
	// The wait for the acceptor's close runs out: the acceptor is held.
	sw := time.new_stopwatch()
	srv.drain(0)
	waited := sw.elapsed().milliseconds()
	kept := lo_target(lfd)
	release <- true
	freed := lo_wait_free(lfd, 2000)
	assert started, 'uds ${uds}: the acceptor did not start within 2 s'
	assert listener.starts_with('socket:'), 'uds ${uds}: ${listener}'
	assert kept == listener, 'uds ${uds}: drain() closed the listener while its acceptor held it (the number now names "${kept}")'
	assert waited >= 900 && waited < 3000, 'uds ${uds}: drain(0) waited ${waited} ms for a held acceptor, not one second'
	assert freed, 'uds ${uds}: the acceptor did not close the listener once let go'
}

// With no grace too: the wait for the close is not the drain.
fn check_listener_number_free_on_return(backend server.IOBackend, uds bool, grace_ms int) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing:  backend
		unix_socket_path: lo_path('free', uds)
		workers:          1
		handler:          lo_handler_a
	})!
	lfd := h.server_ref().socket_fd
	inode := lo_target(lfd).all_after('[').all_before(']')
	served := lo_answers(mut h, 1, lo_a)!
	h.server_ref().drain(grace_ms)
	left := lo_target(lfd)
	open := lo_open(inode)
	assert served == 1, 'uds ${uds}: the server did not answer'
	h.stop()
	assert left == '', 'uds ${uds}: the listener was still open when drain(${grace_ms}) returned (${left})'
	assert !open, 'uds ${uds}: something still held the listening socket when drain(${grace_ms}) returned'
}

// Two calls at once: neither returns while the request is still running, and
// the one with no grace does not wait for it.
fn check_calls_meanwhile(backend server.IOBackend, uds bool) ! {
	mut h := lo_start_busy(backend, lo_path('meanwhile', uds))!
	inflight := h.server_ref().inflight[0]
	srv := h.server_ref()
	done := chan i64{cap: 2}
	for _ in 0 .. 2 {
		spawn fn [srv, done, inflight] () {
			srv.drain(5000)
			done <- stdatomic.load_i64(&inflight.n)
		}()
	}
	sw := time.new_stopwatch()
	srv.drain(0)
	at_once := sw.elapsed().milliseconds()
	stdatomic.store_i64(&lo_busy.hold, 0)
	left := [<-done, <-done]
	h.stop()
	assert at_once < 3000, 'uds ${uds}: drain(0) waited ${at_once} ms'
	assert left == [i64(0), 0], 'uds ${uds}: a drain(5000) returned with the request still running'
}

fn check_second_drain_on(backend server.IOBackend, uds bool) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing:  backend
		unix_socket_path: lo_path('twice', uds)
		workers:          1
		handler:          lo_handler_a
	})!
	lfd := h.server_ref().socket_fd
	// Made while the listener holds its number, so neither end can take it.
	mut sv := [i32(-1), -1]! // C ints
	paired := C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	h.server_ref().drain(500)
	// What takes the number now: in the issue, the next server's listener.
	moved := paired && C.dup2(sv[0], lfd) == lfd
	if paired {
		C.close(sv[0])
	}
	h.stop() // drain() again, and shutdown()
	// Still open, and not shut down: a byte written on the other end reads.
	sent := moved && C.vanilla_write(sv[1], c'x', 1) == 1
	mut got := u8(0)
	read := sent && C.vanilla_read(lfd, &got, 1) == 1 && got == `x`
	if moved {
		C.close(lfd)
	}
	if paired {
		C.close(sv[1])
	}
	assert paired, 'uds ${uds}: socketpair failed'
	assert moved, 'uds ${uds}: dup2 onto the freed listener number failed'
	assert read, 'uds ${uds}: a second drain() shut down or closed what took the listener number'
}

fn check_drain_leaves_listener_to_its_acceptor(backend server.IOBackend) ! {
	check_listener_left_to_acceptor(backend, false)!
	check_listener_left_to_acceptor(backend, true)!
}

fn test_default_drain_leaves_listener_to_its_acceptor() ! {
	check_drain_leaves_listener_to_its_acceptor(lo_default)!
}

fn test_iouring_drain_leaves_listener_to_its_acceptor() ! {
	$if linux {
		if vtest.iouring_ready()! {
			check_drain_leaves_listener_to_its_acceptor(.io_uring)!
		}
	}
}

fn test_poll_drain_leaves_listener_to_its_acceptor() ! {
	$if vanilla_poll ? {
		check_drain_leaves_listener_to_its_acceptor(.poll)!
	}
}

fn check_listener_number_free_when_drain_returns(backend server.IOBackend) ! {
	for grace_ms in [0, 500] {
		check_listener_number_free_on_return(backend, false, grace_ms)!
		check_listener_number_free_on_return(backend, true, grace_ms)!
	}
}

fn test_default_listener_number_free_when_drain_returns() ! {
	check_listener_number_free_when_drain_returns(lo_default)!
}

fn test_iouring_listener_number_free_when_drain_returns() ! {
	$if linux {
		if vtest.iouring_ready()! {
			check_listener_number_free_when_drain_returns(.io_uring)!
		}
	}
}

fn test_poll_listener_number_free_when_drain_returns() ! {
	$if vanilla_poll ? {
		check_listener_number_free_when_drain_returns(.poll)!
	}
}

fn check_drain_calls_meanwhile_wait_too(backend server.IOBackend) ! {
	check_calls_meanwhile(backend, false)!
	check_calls_meanwhile(backend, true)!
}

fn test_default_drain_calls_meanwhile_wait_too() ! {
	check_drain_calls_meanwhile_wait_too(lo_default)!
}

fn test_iouring_drain_calls_meanwhile_wait_too() ! {
	$if linux {
		if vtest.iouring_ready()! {
			check_drain_calls_meanwhile_wait_too(.io_uring)!
		}
	}
}

fn test_poll_drain_calls_meanwhile_wait_too() ! {
	$if vanilla_poll ? {
		check_drain_calls_meanwhile_wait_too(.poll)!
	}
}

// The path is free as soon as the listener is closed: the server that takes it
// then must not lose its socket file when the first one's drain ends.
fn test_default_drain_leaves_the_next_servers_path() ! {
	path := lo_path('next', true)
	mut a := lo_start_busy(lo_default, path)!
	lfd := a.server_ref().socket_fd
	srv := a.server_ref()
	done := chan bool{cap: 1}
	spawn fn [srv, done] () {
		srv.drain(5000)
		done <- true
	}()
	freed := lo_wait_free(lfd, 2000)
	mut b := vtest.start(server.ServerConfig{
		unix_socket_path: path
		workers:          1
		handler:          lo_handler_b
	})!
	draining := stdatomic.load_i64(&srv.inflight[0].n)
	stdatomic.store_i64(&lo_busy.hold, 0)
	_ := <-done
	served := lo_answers(mut b, 4, lo_b)!
	a.stop()
	b.stop()
	assert freed
	assert draining == 1, 'server A was done before server B started: nothing was tested'
	assert served == 4, 'server B answered ${served} of 4 after server A had drained'
}

// B takes A's path while A serves, and then A ends.
fn check_rolling_restart(backend server.IOBackend) ! {
	path := lo_path('rolling', true)
	for only_drain in [true, false] {
		mut a := vtest.start(server.ServerConfig{
			io_multiplexing:  backend
			unix_socket_path: path
			workers:          1
			handler:          lo_handler_a
		})!
		mut b := vtest.start(server.ServerConfig{
			io_multiplexing:  backend
			unix_socket_path: path
			workers:          1
			handler:          lo_handler_b
		})!
		if only_drain {
			a.server_ref().drain(500)
		} else {
			assert a.server_ref().shutdown(500)
		}
		kept := os.exists(path)
		served := if kept { lo_answers(mut b, 4, lo_b)! } else { 0 }
		a.stop()
		b.stop()
		assert kept, '${backend}, only drained ${only_drain}: server A removed the socket file of server B'
		assert served == 4, '${backend}, only drained ${only_drain}: server B answered ${served} of 4'
		assert !os.exists(path), '${backend}: server B left its socket file'
	}
}

fn test_default_rolling_restart() ! {
	check_rolling_restart(lo_default)!
}

fn test_iouring_rolling_restart() ! {
	$if linux {
		if vtest.iouring_ready()! {
			check_rolling_restart(.io_uring)!
		}
	}
}

fn test_poll_rolling_restart() ! {
	$if vanilla_poll ? {
		check_rolling_restart(.poll)!
	}
}

// The program closed A's listener, so its inode is free, and the file system may
// give it to B's socket file (ext4 does): the inode alone does not tell them
// apart.
fn test_a_lost_listener_leaves_the_next_servers_path() ! {
	path := lo_path('lost', true)
	a := server.new_server(server.ServerConfig{
		unix_socket_path: path
		workers:          1
		handler:          lo_handler_a
	})!
	C.close(a.socket_fd)
	mut b := vtest.start(server.ServerConfig{
		unix_socket_path: path
		workers:          1
		handler:          lo_handler_b
	})!
	a.drain(0)
	kept := os.exists(path)
	b.stop()
	assert kept, 'server A removed the socket file of server B'
}

fn check_second_drain_leaves_number_alone(backend server.IOBackend) ! {
	check_second_drain_on(backend, false)!
	check_second_drain_on(backend, true)!
}

fn test_default_second_drain_leaves_number_alone() ! {
	check_second_drain_leaves_number_alone(lo_default)!
}

fn test_iouring_second_drain_leaves_number_alone() ! {
	$if linux {
		if vtest.iouring_ready()! {
			check_second_drain_leaves_number_alone(.io_uring)!
		}
	}
}

fn test_poll_second_drain_leaves_number_alone() ! {
	$if vanilla_poll ? {
		check_second_drain_leaves_number_alone(.poll)!
	}
}

// No acceptor holds the listener: drain() closes it. A run() after it has
// nothing to serve, and returns (it used to register the closed number with
// epoll, which then failed, and end the process with exit(1)).
fn check_drain_before_run_closes_listener(backend server.IOBackend) ! {
	mut srv := server.new_server(server.ServerConfig{
		io_multiplexing: backend
		port:            0
		workers:         1
		handler:         lo_handler_a
	})!
	lfd := srv.socket_fd
	srv.drain(0)
	left := lo_target(lfd)
	done := chan bool{cap: 1}
	spawn fn [mut srv, done] () {
		srv.run()
		done <- true
	}()
	mut returned := false
	select {
		_ := <-done {
			returned = true
		}
		2000 * time.millisecond {
		}
	}
	assert left == '', 'drain() before run() left the listener open (${left})'
	assert returned, 'run() after drain() did not return within 2 s'
}

fn test_default_drain_before_run_closes_listener() ! {
	check_drain_before_run_closes_listener(lo_default)!
}

fn test_iouring_drain_before_run_closes_listener() ! {
	$if linux {
		if vtest.iouring_ready()! {
			check_drain_before_run_closes_listener(.io_uring)!
		}
	}
}

fn test_poll_drain_before_run_closes_listener() ! {
	$if vanilla_poll ? {
		check_drain_before_run_closes_listener(.poll)!
	}
}

// The issue's sequence, many times over: each server B gets the number of the
// listener server A had, and every connection must reach B's handler, none a
// stopped server's acceptor.
// The old race hit only now and then, so this one is a smoke test:
// the held acceptor and the second call above always caught it.
fn check_stopped_server_takes_no_connection_of_the_next(backend server.IOBackend) ! {
	path := lo_path('ab', true)
	rounds := 16
	conns := 16
	mut reused := 0
	for round in 0 .. rounds {
		mut a := vtest.start(server.ServerConfig{
			io_multiplexing:  backend
			unix_socket_path: path
			workers:          2
			handler:          lo_handler_a
		})!
		a_fd := a.server_ref().socket_fd
		// Clients right before the shutdown: the acceptor was just busy.
		served_a := lo_answers(mut a, 4, lo_a)!
		a.stop()
		mut b := vtest.start(server.ServerConfig{
			io_multiplexing:  backend
			unix_socket_path: path
			workers:          2
			handler:          lo_handler_b
		})!
		if b.server_ref().socket_fd == a_fd {
			reused++
		}
		served_b := lo_answers(mut b, conns, lo_b)!
		b.stop()
		assert served_a == 4, 'round ${round}: server A answered ${served_a} of 4'
		assert served_b == conns, 'round ${round}: server B answered ${served_b} of ${conns} itself'
	}
	assert reused > 0, 'no server B got the number of A`s listener: the sequence was not exercised'
}

fn test_default_stopped_server_takes_no_connection_of_the_next() ! {
	check_stopped_server_takes_no_connection_of_the_next(lo_default)!
}

fn test_iouring_stopped_server_takes_no_connection_of_the_next() ! {
	$if linux {
		if vtest.iouring_ready()! {
			check_stopped_server_takes_no_connection_of_the_next(.io_uring)!
		}
	}
}

fn test_poll_stopped_server_takes_no_connection_of_the_next() ! {
	$if vanilla_poll ? {
		check_stopped_server_takes_no_connection_of_the_next(.poll)!
	}
}

// Another server's listener takes the number of A's, which A's worker polls and
// accepts on: once A is drained it leaves it alone. Nobody else accepts there, so
// an answer would be A's.
fn test_poll_drained_server_leaves_the_listener_that_took_the_number() ! {
	$if vanilla_poll ? {
		config := server.ServerConfig{
			io_multiplexing: .poll
			port:            0
			workers:         1
			handler:         lo_handler_a
		}
		mut a := vtest.start(config)!
		b := server.new_server(config)!
		lfd := a.server_ref().socket_fd
		own := transport.dial_tcp('127.0.0.1', a.port())!
		for _ in 0 .. 2 {
			// The second time the worker polls B's listener from then on.
			assert testkit.fd_write_all(own, lo_req, 2000)
			assert testkit.fd_read_until(own, 'A', 2000).ends_with('A')
			assert C.dup2(b.socket_fd, lfd) == lfd
		}
		time.sleep(20 * time.millisecond)
		a.server_ref().drain(0)
		client := transport.dial_tcp('127.0.0.1', b.port)!
		assert testkit.fd_write_all(client, lo_req, 2000)
		got := testkit.fd_read_until(client, 'A', 200)
		a.stop()
		for fd in [client, own, lfd, b.socket_fd] {
			C.close(fd)
		}
		assert got == '', 'the drained server answered: ${got}'
	}
}
