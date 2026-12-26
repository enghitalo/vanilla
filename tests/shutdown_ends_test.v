// suite: one-at-a-time io_uring
// Server.shutdown() ends the server: when it gives true nothing of it is left,
// so a process can run one server after another, and a program can clean up
// after run(). Server.drain() only stops serving.
//
//   * a client that is idle, one that never sent a byte and one whose request
//     is parked for good see the end; a timer stops; subscriptions get
//     .shutdown, then .closed, and then on_worker_stop runs, last and once per
//     worker, with the worker's own fd still open; run() returns;
//   * a response nobody reads, an upload that stalls, half a request, a request
//     parked on its own socket and one on a fd of its own are cut, and a client
//     whose parked request was answered does not hold its worker (not Windows);
//   * parks that all time out at once are cut like a batch of requests;
//   * a clientless watch on another socket that has the server's port, or on the
//     application's own unix listener, is closed; a fd of the application's own
//     that a request waits on is not (not Windows);
//   * a fd that the application closed under a watch, whose number a client has
//     now, of the same worker or of another: that client sees the end too (not
//     Windows);
//   * 20 servers, one after another, with such clients: the process has as many
//     threads and fds after the last as after the first (Linux: /proc);
//   * drain() alone leaves the workers serving, and shutdown() after it ends
//     them;
//   * a handler that does not return: false a second after the grace, true once
//     it has returned; a shutdown() called by a handler gives false, and the
//     server ends once that handler returns;
//   * forty slow requests that wait for one worker do not hold it past the grace,
//     nor do a hundred posts, nor a hundred connections due .flushed;
//   * calls made at once: none gives true before the end;
//   * a post through a handle that outlived its server writes to no fd;
//   * a forked child, which has a copy of every fd, keeps no worker from ending
//     (Linux);
//   * shutdown() with no run(), or before it, gives true, leaves no fd (Linux),
//     and run() returns; run() returns after a drain() too;
//   * a listener that dies with no drain() or shutdown() ends the server (not
//     macOS, where shutdown(2) does nothing to a listener).
// Each on the platform's default backend and, on Linux, on io_uring; and with
// `-d vanilla_poll` on the poll reactor, but for what needs a watch. There a
// client in the middle of an upload stands in for the parked one.
// Hand-rolled where the test owns the lifecycle (VTEST.md): the clients stay
// connected while the test, or a second thread, ends the server.
import os
import core
import server
import socket
import sync.stdatomic
import testkit
import time
import transport
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.close(fd int) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int
fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.socket(domain int, typ int, protocol int) int
fn C.bind(fd int, addr voidptr, len u32) int
fn C.pause() int
fn C.shutdown(fd int, how int) int

const se_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'
const se_workers = 2
const se_slow_post = u64(99) // its wake fn takes 20 ms
const se_big = 6 * 1024 * 1024 // more than the sockets take

// io_uring counts connections only where there is a limit.
const se_limits = core.Limits{
	max_connections: 1000
}

// SeState is what the server of one check counts. Atomic: workers and the test
// both use it.
@[heap]
struct SeState {
mut:
	states   i64             // make_state calls
	started  i64             // workers that have opened every fd of theirs
	stops    i64             // on_worker_stop calls
	late     i64             // on_worker_stop calls that were not the worker's last thing, or whose fd was gone
	ticks    i64             // runs of the workers' timers
	shutdown i64             // .shutdown wakes
	closed   i64             // .closed wakes
	entered  i64             // requests inside /hold, /park or /subscribe
	hold     i64             // /hold returns once this is 0, or after ten seconds
	pair     i64             // what /pair, /watch and /keep watch
	inside   i64             // 1 + what a handler's own shutdown() gave
	handle   core.ConnHandle // of the one /subscribe-keep, set before `entered`
	server   &server.Server = unsafe { nil }
}

// SeWorker is one worker's state.
struct SeWorker {
mut:
	st    &SeState = unsafe { nil }
	own   int      = -1 // an fd that only on_worker_stop closes
	subs  int // subscriptions still open
	ended bool
}

// se_default is the platform's default backend.
const se_default = unsafe { server.IOBackend(0) }

// se_lanes are the backends a check runs on.
fn se_lanes() ![]server.IOBackend {
	mut lanes := se_watch_lanes()!
	$if vanilla_poll ? {
		lanes << .poll
	}
	return lanes
}

// se_watch_lanes are those of a check that needs watches: not poll.
fn se_watch_lanes() ![]server.IOBackend {
	$if linux {
		if vtest.iouring_ready()! {
			return [se_default, .io_uring]
		}
	}
	return [se_default]
}

fn se_watches(backend server.IOBackend) bool {
	$if linux {
		return backend != .poll
	}
	return true
}

fn se_config(st &SeState, backend server.IOBackend) server.ServerConfig {
	make_state := fn [st] () voidptr {
		mut s := unsafe { st }
		stdatomic.add_i64(&s.states, 1)
		return voidptr(&SeWorker{
			st:  s
			own: testkit.signal_fd(false)
		})
	}
	if !se_watches(backend) {
		return server.ServerConfig{
			io_multiplexing: backend
			port:            0
			workers:         se_workers
			handler:         se_handler
			make_state:      make_state
			on_worker_stop:  se_worker_stop
		}
	}
	return server.ServerConfig{
		io_multiplexing:    backend
		port:               0
		limits:             se_limits
		workers:            se_workers
		handler:            se_handler
		push_mailbox_slots: 8
		make_state:         make_state
		on_worker_start:    fn (state voidptr, mut el core.EventLoop) {
			w := unsafe { &SeWorker(state) }
			el.watch_fd_persistent(w.own, .readable, se_never, unsafe { nil })
			el.watch_fd_background(testkit.timer_fd(2, 2, true), .readable, se_tick, unsafe { nil })
			mut st := unsafe { w.st }
			stdatomic.add_i64(&st.started, 1)
		}
		on_worker_stop:     se_worker_stop
	}
}

fn se_worker_stop(state voidptr) {
	mut w := unsafe { &SeWorker(state) }
	mut s := unsafe { w.st }
	if w.subs != 0 || w.ended || C.close(w.own) != 0 {
		stdatomic.add_i64(&s.late, 1)
	}
	w.ended = true
	stdatomic.add_i64(&s.stops, 1)
}

fn se_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut el core.EventLoop) core.Step {
	mut w := unsafe { &SeWorker(worker_state) }
	mut st := unsafe { w.st }
	path := req.bytestr().all_after(' ').all_before(' ')
	match path {
		'/hold' {
			stdatomic.add_i64(&st.entered, 1)
			sw := time.new_stopwatch()
			for stdatomic.load_i64(&st.hold) != 0 && sw.elapsed().seconds() < 10 {
				time.sleep(time.millisecond)
			}
		}
		'/slow' {
			time.sleep(60 * time.millisecond)
			stdatomic.add_i64(&st.ticks, 1)
		}
		'/shutdown' {
			gave := st.server.shutdown(100)
			stdatomic.store_i64(&st.inside, if gave { i64(2) } else { i64(1) })
		}
		'/park' {
			el.watch_fd(testkit.signal_fd(false), .readable, se_never, unsafe { nil })
			stdatomic.add_i64(&st.entered, 1)
			return .suspend
		}
		'/nap' {
			el.watch_fd(testkit.timer_fd(5, 0, true), .readable, se_answer, unsafe { nil })
			return .suspend
		}
		'/late' { // its park times out after a second
			el.watch_fd_deadline(testkit.signal_fd(false), .readable, se_late, unsafe { nil },
				1000)
			stdatomic.add_i64(&st.entered, 1)
			return .suspend
		}
		'/watch' {
			el.watch_fd_background(int(stdatomic.load_i64(&st.pair)), .readable, se_never, unsafe { nil })
		}
		'/keep' { // its fd stays the application's
			el.watch_fd_persistent(int(stdatomic.load_i64(&st.pair)), .readable, se_never, unsafe { nil })
			stdatomic.add_i64(&st.entered, 1)
			return .suspend
		}
		'/own' {
			el.watch_fd(client_fd, .readable, se_never, unsafe { nil })
			stdatomic.add_i64(&st.entered, 1)
			return .suspend
		}
		'/pair' {
			el.watch_fd(int(stdatomic.load_i64(&st.pair)), .readable, se_never, unsafe { nil })
			stdatomic.add_i64(&st.entered, 1)
			return .suspend
		}
		'/big' {
			core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Length: ${se_big}\r\n\r\n')
			out << []u8{len: se_big, init: `x`}
			stdatomic.add_i64(&st.entered, 1)
			return .done
		}
		'/subscribe', '/subscribe-keep', '/subscribe-flush' {
			if !core.queue_takeover(se_conn, unsafe { nil }) {
				return .close
			}
			handle := el.subscribe(se_wake, unsafe { nil })
			if path == '/subscribe-keep' {
				st.handle = handle
			}
			if path == '/subscribe-flush' {
				el.wake_on_flush()
			}
			w.subs++
			stdatomic.add_i64(&st.entered, 1)
		}
		else {}
	}
	core.append_str(mut out, se_ok)
	return .done
}

fn se_never(mut out []u8, fd int, failed bool, payload voidptr, worker_state voidptr, mut el core.EventLoop) core.Step {
	return .close
}

fn se_answer(mut out []u8, fd int, failed bool, payload voidptr, worker_state voidptr, mut el core.EventLoop) core.Step {
	C.close(fd)
	core.append_str(mut out, se_ok)
	return .done
}

fn se_late(mut out []u8, fd int, failed bool, payload voidptr, worker_state voidptr, mut el core.EventLoop) core.Step {
	mut w := unsafe { &SeWorker(worker_state) }
	mut st := unsafe { w.st }
	stdatomic.add_i64(&st.ticks, 1)
	time.sleep(60 * time.millisecond)
	return se_answer(mut out, fd, failed, payload, worker_state, mut el)
}

fn se_tick(mut out []u8, fd int, failed bool, payload voidptr, worker_state voidptr, mut el core.EventLoop) core.Step {
	w := unsafe { &SeWorker(worker_state) }
	mut st := unsafe { w.st }
	if failed || w.ended {
		return .close
	}
	testkit.signal_fd_drain(fd)
	stdatomic.add_i64(&st.ticks, 1)
	el.watch_fd(fd, .readable, se_tick, payload)
	return .suspend
}

fn se_conn(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut el core.EventLoop) (int, core.Step) {
	return buf.len, core.Step.done
}

fn se_wake(mut out []u8, fd int, failed bool, payload voidptr, worker_state voidptr, mut el core.EventLoop) core.Step {
	mut w := unsafe { &SeWorker(worker_state) }
	mut st := unsafe { w.st }
	match el.reason() {
		.shutdown {
			stdatomic.add_i64(&st.shutdown, 1)
		}
		.posted {
			if el.post_tag() == se_slow_post {
				stdatomic.add_i64(&st.ticks, 1)
				time.sleep(20 * time.millisecond)
			}
		}
		.flushed {
			stdatomic.add_i64(&st.ticks, 1)
			time.sleep(20 * time.millisecond)
		}
		.closed {
			w.subs--
			stdatomic.add_i64(&st.closed, 1)
		}
		else {}
	}
	return .done
}

// se_client connects to the server and, unless `path` is '', sends one request.
fn se_client(h &vtest.Harness, path string) !int {
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	socket.set_nosigpipe(fd)
	if !testkit.fd_wait_writable(fd, 5000) {
		return error('no connection')
	}
	if path != '' && !testkit.fd_write_all(fd, 'GET ${path} HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000) {
		return error('no request sent')
	}
	return fd
}

// se_ended reports whether the connection is over, and closes it.
fn se_ended(fd int) bool {
	sw := time.new_stopwatch()
	testkit.fd_read_until(fd, 'no response has this', 5000)
	C.close(fd)
	return sw.elapsed().milliseconds() < 5000
}

// se_wait waits up to five seconds for a count to reach `want`.
fn se_wait(n &i64, want i64) bool {
	for _ in 0 .. 5000 {
		if stdatomic.load_i64(n) >= want {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

// se_clients connects two clients of each kind (one per worker: the acceptor
// deals them out in turn; on io_uring the kernel does, by hash): idle, silent,
// parked for good, and subscribed. On poll, where a worker takes what it gets:
// idle, silent, uploading.
fn se_clients(h &vtest.Harness, st &SeState, backend server.IOBackend) ![]int {
	paths := if se_watches(backend) {
		['/', '', '/park', '/subscribe']
	} else {
		['/', '', '']
	}
	mut fds := []int{}
	for path in paths {
		for _ in 0 .. se_workers {
			fds << se_client(h, path)!
		}
	}
	for fd in fds[..se_workers] {
		assert testkit.fd_read_until(fd, 'ok', 5000).ends_with('ok')
	}
	if se_watches(backend) {
		assert se_wait(&st.entered, (paths.len - 2) * se_workers)
	} else {
		for fd in fds[2 * se_workers..] {
			assert testkit.fd_write_all(fd, 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 9\r\n\r\nabc'.bytes(),
				5000)
		}
	}
	assert se_wait(&h.server_ref().active_conns.n, fds.len)
	return fds
}

fn test_shutdown_ends_everything() ! {
	$if tinyc {
		eprintln('[test] no server push under tcc; skipping') // core/takeover_slot.h
		return
	}
	for backend in se_lanes()! {
		se_check_shutdown_ends_everything(backend)!
	}
}

fn se_check_shutdown_ends_everything(backend server.IOBackend) ! {
	mut st := &SeState{}
	mut h := vtest.start(se_config(st, backend))!
	fds := se_clients(h, st, backend)!
	assert !se_watches(backend) || se_wait(&st.ticks, 4)
	assert h.server_ref().shutdown(50), 'shutdown() gave false'
	ticks := stdatomic.load_i64(&st.ticks)
	assert stdatomic.load_i64(&st.states) == se_workers
	assert stdatomic.load_i64(&st.stops) == se_workers
	subscribed := if se_watches(backend) { se_workers } else { 0 }
	assert stdatomic.load_i64(&st.shutdown) == subscribed
	assert stdatomic.load_i64(&st.closed) == subscribed
	assert stdatomic.load_i64(&st.late) == 0
	for i, fd in fds {
		assert se_ended(fd), 'client ${i} was left open'
	}
	time.sleep(20 * time.millisecond)
	assert stdatomic.load_i64(&st.ticks) == ticks, 'a timer ran after the end'
	assert h.server_ref().shutdown(0), 'a second shutdown() gave false'
	h.stop()
	assert stdatomic.load_i64(&st.stops) == se_workers
}

fn test_work_in_every_state_is_cut() ! {
	$if !windows {
		for backend in se_watch_lanes()! {
			se_check_work_in_every_state_is_cut(backend)!
		}
	}
}

// Each of these has the kernel, or the worker, wait for something else.
fn se_check_work_in_every_state_is_cut(backend server.IOBackend) ! {
	mut st := &SeState{}
	mut sv := [i32(-1), -1]! // C ints
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	st.pair = sv[0]
	mut h := vtest.start(se_config(st, backend))!
	unread := se_client(h, '/big')! // a response that it does not read
	own := se_client(h, '/own')! // parked on its own socket
	pair := se_client(h, '/pair')! // parked on a fd of its own
	upload := se_client(h, '')! // an upload that has not all come
	assert testkit.fd_write_all(upload, 'POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: 2000000\r\n\r\nabc'.bytes(),
		5000)
	napped := se_client(h, '/nap')! // idle, after a request that parked
	assert testkit.fd_read_until(napped, 'ok', 5000).ends_with('ok')
	partial := se_client(h, '')! // half a request
	assert testkit.fd_write_all(partial, 'GET / HT'.bytes(), 5000)
	assert se_wait(&st.entered, 3)
	time.sleep(20 * time.millisecond)
	sw := time.new_stopwatch()
	assert h.server_ref().shutdown(50), '${backend}: shutdown() gave false'
	took := sw.elapsed().milliseconds()
	// The request's own fd was closed, for good: its peer is told.
	mut b := [1]u8{}
	told := C.vanilla_recv(sv[1], &b[0], 1, C.MSG_DONTWAIT)
	assert told == 0, '${backend}: the fd of a parked request is still open'
	C.close(sv[1])
	for i, fd in [unread, own, pair, upload, napped, partial] {
		assert se_ended(fd), '${backend}: client ${i} was left open'
	}
	assert took < 450, '${backend}: ${took} ms to end the workers'
	assert stdatomic.load_i64(&st.stops) == se_workers
	h.stop()
}

// The program closed a watched fd, and an accept got its number.
fn test_a_watch_whose_number_a_client_got() ! {
	$if !windows {
		for backend in se_watch_lanes()! {
			se_check_a_watch_whose_number_a_client_got(backend)!
		}
	}
}

fn se_check_a_watch_whose_number_a_client_got(backend server.IOBackend) ! {
	mut st := &SeState{
		hold: 1
	}
	mut h := vtest.start(se_config(st, backend))!
	assert se_wait(&st.started, se_workers) // no fd of theirs takes a number below
	mut peers := []int{}
	mut clients := []int{}
	mut taken := []int{} // the kinds of round (i % 8) in which it happened
	mut parked := 0
	for i in 0 .. 16 {
		asker := se_client(h, '/')!
		assert testkit.fd_read_until(asker, 'ok', 5000).ends_with('ok')
		clients << asker
		if i % 4 > 1 {
			// The acceptor deals them out in turn: with one between, the asker's
			// own worker gets the next. (On io_uring the kernel picks the worker.)
			clients << se_client(h, '/')!
			assert testkit.fd_read_until(clients.last(), 'ok', 5000).ends_with('ok')
		}
		hole := testkit.signal_fd(false) // the lowest free number, and then the pair's
		mut sv := [i32(-1), -1]! // C ints
		assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
		peers << sv[1]
		stdatomic.store_i64(&st.pair, sv[0])
		if i % 8 == 7 {
			assert testkit.fd_write_all(asker, 'GET /keep HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
			parked++
			assert se_wait(&st.entered, parked)
		} else {
			assert testkit.fd_write_all(asker, 'GET /watch HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
			assert testkit.fd_read_until(asker, 'ok', 5000).ends_with('ok')
		}
		C.close(sv[0])
		C.close(hole)
		// Takes the hole, and its accept the pair's. Every other one is silent: no
		// worker hears of it.
		next := se_client(h, if i % 2 == 0 { '/' } else { '' })!
		if i % 2 == 0 {
			assert testkit.fd_read_until(next, 'ok', 5000).ends_with('ok')
		}
		clients << next
		for _ in 0 .. 1000 { // until it is accepted
			if next != hole || socket.local_port(sv[0]) == h.port() {
				break
			}
			time.sleep(time.millisecond)
		}
		if next == hole && socket.local_port(sv[0]) == h.port() {
			taken << i % 8
		}
	}
	// One worker is held, and the other ends first: with one client more, that of
	// the watches whose number the held one's clients have.
	clients << se_client(h, '/')!
	assert testkit.fd_read_until(clients.last(), 'ok', 5000).ends_with('ok')
	clients << se_client(h, '/hold')!
	assert se_wait(&st.entered, parked + 1)
	assert !h.server_ref().shutdown(50)
	stdatomic.store_i64(&st.hold, 0)
	sw := time.new_stopwatch()
	assert h.server_ref().shutdown(1000), '${backend}: shutdown() gave false'
	took := sw.elapsed().milliseconds()
	assert taken.len > 0, '${backend}: no client got a closed number'
	// Silent, and on the watch's own worker: what only the stop can tell apart.
	assert backend != se_default || (3 in taken && 7 in taken), '${backend}: only ${taken}'
	assert took < 450, '${backend}: ${took} ms to end the workers'
	for fd in clients {
		assert se_ended(fd), '${backend}: a client was left open'
	}
	for fd in peers {
		C.close(fd)
	}
	h.stop()
}

// A UDP socket and, on Linux (SO_REUSEPORT), a listener: neither is a connection
// of the server.
fn test_a_watch_on_the_ports_other_sockets() ! {
	$if !windows {
		for backend in se_watch_lanes()! {
			se_check_a_watch_on_the_ports_other_socket(backend, se_udp_socket)!
			$if linux {
				se_check_a_watch_on_the_ports_other_socket(backend, socket.create_server_socket)!
			}
		}
	}
}

fn se_udp_socket(port int) !int {
	fd := C.socket(C.AF_INET, C.SOCK_DGRAM, 0)
	mut addr := [16]u8{} // sockaddr_in: 0.0.0.0 and the port
	$if macos {
		addr[0], addr[1] = 16, u8(C.AF_INET) // its length, its family
	} $else {
		unsafe {
			*(&u16(&addr[0])) = u16(C.AF_INET)
		}
	}
	addr[2], addr[3] = u8(port >> 8), u8(port)
	assert C.bind(fd, voidptr(&addr[0]), 16) == 0, 'the UDP port ${port} is taken'
	return fd
}

fn se_check_a_watch_on_the_ports_other_socket(backend server.IOBackend, open fn (int) !int) ! {
	mut st := &SeState{}
	mut h := vtest.start(se_config(st, backend))!
	c := se_client(h, '/')! // before the listener, which could get it
	assert testkit.fd_read_until(c, 'ok', 5000).ends_with('ok')
	own := open(h.port())!
	stdatomic.store_i64(&st.pair, own)
	assert testkit.fd_write_all(c, 'GET /watch HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
	assert testkit.fd_read_until(c, 'ok', 5000).ends_with('ok')
	assert h.server_ref().shutdown(50)
	assert C.fcntl(own, C.F_GETFD, 0) < 0, '${backend}: the watched socket is still open'
	assert se_ended(c)
	h.stop()
}

// It is not a connection of the server, though it is a unix socket too.
fn test_a_watch_on_the_programs_own_listener() ! {
	$if !windows {
		for backend in se_watch_lanes()! {
			path := os.join_path(os.temp_dir(), 'se_${os.getpid()}.sock')
			own := socket.create_unix_server_socket(path + '2')!
			kept := testkit.signal_fd(false)
			mut st := &SeState{
				pair: own
			}
			mut h := vtest.start(server.ServerConfig{
				...se_config(st, backend)
				unix_socket_path: path
			})!
			c := transport.dial_unix(path)!
			assert testkit.fd_write_all(c, 'GET /watch HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
			assert testkit.fd_read_until(c, 'ok', 5000).ends_with('ok')
			stdatomic.store_i64(&st.pair, kept)
			assert testkit.fd_write_all(c, 'GET /keep HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
			assert se_wait(&st.entered, 1)
			silent := transport.dial_unix(path)!
			assert se_wait(&h.server_ref().active_conns.n, 2)
			assert h.server_ref().shutdown(50)
			assert C.fcntl(own, C.F_GETFD, 0) < 0, '${backend}: the watched listener is still open'
			assert C.close(kept) == 0, '${backend}: a fd of the program was closed'
			assert se_ended(c)
			assert se_ended(silent), '${backend}: a client was left open'
			h.stop()
			os.rm(path + '2')!
		}
	}
}

fn test_servers_one_after_another_leave_nothing() ! {
	$if tinyc {
		eprintln('[test] no server push under tcc; skipping') // core/takeover_slot.h
		return
	}
	for backend in se_lanes()! {
		se_check_servers_one_after_another_leave_nothing(backend)!
	}
}

fn se_check_servers_one_after_another_leave_nothing(backend server.IOBackend) ! {
	$if linux {
		mut first := []int{}
		mut last := []int{}
		for i in 0 .. 20 {
			mut st := &SeState{}
			mut h := vtest.start(se_config(st, backend))!
			fds := se_clients(h, st, backend)!
			assert h.server_ref().shutdown(10), 'server ${i}'
			for fd in fds {
				C.close(fd)
			}
			h.stop()
			// The thread the harness gave to run() ends right after it.
			for _ in 0 .. 1000 {
				last = [os.ls('/proc/self/task')!.len, os.ls('/proc/self/fd')!.len]
				if i == 0 || last == first {
					break
				}
				time.sleep(time.millisecond)
			}
			if i == 0 {
				time.sleep(50 * time.millisecond)
				first = [os.ls('/proc/self/task')!.len, os.ls('/proc/self/fd')!.len]
			}
		}
		assert last == first, 'threads and fds'
	}
}

// se_fds is how many fds the process has (Linux; 0 elsewhere).
fn se_fds() int {
	return (os.ls('/proc/self/fd') or { []string{} }).len
}

fn test_drain_leaves_the_workers_serving() ! {
	for backend in se_lanes()! {
		se_check_drain_leaves_the_workers_serving(backend)!
	}
}

fn se_check_drain_leaves_the_workers_serving(backend server.IOBackend) ! {
	mut st := &SeState{}
	mut h := vtest.start(se_config(st, backend))!
	idle := se_client(h, '/')!
	assert testkit.fd_read_until(idle, 'ok', 5000).ends_with('ok')
	h.server_ref().drain(1000)
	ticks := stdatomic.load_i64(&st.ticks)
	assert !se_watches(backend) || se_wait(&st.ticks, ticks + 4), 'the timers stopped'
	assert testkit.fd_write_all(idle, 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
	assert testkit.fd_read_until(idle, 'ok', 5000).ends_with('ok'), 'no answer after drain()'
	assert stdatomic.load_i64(&st.stops) == 0
	assert h.server_ref().shutdown(1000)
	assert stdatomic.load_i64(&st.stops) == se_workers
	assert se_ended(idle)
	h.stop()
}

fn test_a_held_worker_gives_false() ! {
	for backend in se_lanes()! {
		se_check_a_held_worker_gives_false(backend)!
	}
}

fn se_check_a_held_worker_gives_false(backend server.IOBackend) ! {
	mut st := &SeState{
		hold: 1
	}
	mut h := vtest.start(se_config(st, backend))!
	held := se_client(h, '/hold')!
	assert se_wait(&st.entered, 1)
	sw := time.new_stopwatch()
	gave := h.server_ref().shutdown(1500)
	waited := sw.elapsed().milliseconds()
	stops := stdatomic.load_i64(&st.stops)
	stdatomic.store_i64(&st.hold, 0)
	assert !gave
	assert waited >= 2490 && waited < 3800, '${waited} ms, not 1500 and a second'
	assert stops == se_workers - 1, 'the free worker waits for the held one'
	assert h.server_ref().shutdown(5000), 'false once the handler had returned'
	assert stdatomic.load_i64(&st.stops) == se_workers
	assert stdatomic.load_i64(&st.late) == 0
	assert se_ended(held)
	h.stop()
}

// Their requests come while the worker is held, so it takes them in one batch:
// 2.4 s of handlers. (Few and slow: a macOS shell allows 256 fds, and each may
// take four.)
fn test_a_batch_of_slow_requests_is_cut() ! {
	for backend in se_lanes()! {
		se_check_a_batch_of_slow_requests_is_cut(backend, '/slow')!
	}
}

// As many timeouts, due at about the same time.
fn test_a_batch_of_timeouts_is_cut() ! {
	for backend in se_watch_lanes()! {
		se_check_a_batch_of_slow_requests_is_cut(backend, '/late')!
	}
}

fn se_check_a_batch_of_slow_requests_is_cut(backend server.IOBackend, path string) ! {
	mut st := &SeState{
		hold: 1
	}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		limits:          se_limits
		workers:         1
		handler:         se_handler
		make_state:      fn [st] () voidptr {
			return voidptr(&SeWorker{
				st: st
			})
		}
	})!
	// Connected before: a poll or io_uring worker is its own acceptor, and the
	// drain refuses what it did not accept yet.
	mut fds := []int{}
	for _ in 0 .. 41 {
		fds << se_client(h, '')!
	}
	assert se_wait(&h.server_ref().active_conns.n, 41)
	for i, fd in fds {
		target := if i == 0 { '/hold' } else { path }
		assert testkit.fd_write_all(fd, 'GET ${target} HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
		assert se_wait(&st.entered, 1)
	}
	stdatomic.store_i64(&st.hold, 0)
	if path == '/late' {
		// Held until every deadline has passed, so they are all due at once.
		assert se_wait(&st.entered, 41)
		stdatomic.store_i64(&st.hold, 1)
		fds << se_client(h, '/hold')!
		assert se_wait(&st.entered, 42)
		time.sleep(1100 * time.millisecond)
		stdatomic.store_i64(&st.hold, 0)
		assert se_wait(&st.ticks, 1)
	}
	gave := h.server_ref().shutdown(100)
	served := stdatomic.load_i64(&st.ticks)
	assert gave, 'false, with no handler stuck: ${served} requests were served'
	assert served < 40, 'none was cut'
	for fd in fds {
		assert se_ended(fd)
	}
	h.stop()
}

// Two seconds of posts, all in the worker's mailbox when it looks (#460).
fn test_a_batch_of_posts_is_cut() ! {
	$if tinyc {
		return // no server push under tcc (core/takeover_slot.h)
	}
	for backend in se_watch_lanes()! {
		se_check_a_batch_of_posts_is_cut(backend)!
	}
}

fn se_check_a_batch_of_posts_is_cut(backend server.IOBackend) ! {
	mut st := &SeState{
		hold: 1
	}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing:    backend
		workers:            1
		handler:            se_handler
		push_mailbox_slots: 128
		make_state:         fn [st] () voidptr {
			return voidptr(&SeWorker{
				st: st
			})
		}
	})!
	sub := se_client(h, '/subscribe-keep')!
	assert se_wait(&st.entered, 1)
	held := se_client(h, '/hold')!
	assert se_wait(&st.entered, 2)
	for _ in 0 .. 100 {
		assert st.handle.post_wake(se_slow_post) == .ok
	}
	stdatomic.store_i64(&st.hold, 0)
	assert se_wait(&st.ticks, 1)
	gave := h.server_ref().shutdown(100)
	served := stdatomic.load_i64(&st.ticks)
	assert gave, 'false, with no handler stuck: ${served} posts were delivered'
	assert served < 100, 'none was cut'
	assert stdatomic.load_i64(&st.closed) == 1
	assert se_ended(sub) && se_ended(held)
	h.stop()
}

// Two seconds of .flushed, asked for by a hundred connections in one batch.
fn test_a_batch_of_flushed_is_cut() ! {
	$if tinyc {
		return // no server push under tcc (core/takeover_slot.h)
	}
	for backend in se_watch_lanes()! {
		se_check_a_batch_of_flushed_is_cut(backend)!
	}
}

fn se_check_a_batch_of_flushed_is_cut(backend server.IOBackend) ! {
	mut st := &SeState{
		hold: 1
	}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing:    backend
		workers:            1
		handler:            se_handler
		push_mailbox_slots: 8
		make_state:         fn [st] () voidptr {
			return voidptr(&SeWorker{
				st: st
			})
		}
	})!
	mut fds := [se_client(h, '/hold')!]
	assert se_wait(&st.entered, 1)
	for _ in 0 .. 100 {
		fds << se_client(h, '/subscribe-flush')!
	}
	stdatomic.store_i64(&st.hold, 0)
	assert se_wait(&st.ticks, 1)
	gave := h.server_ref().shutdown(100)
	served := stdatomic.load_i64(&st.ticks)
	assert gave, 'false, with no handler stuck: ${served} were told'
	assert served < 100, 'none was cut'
	// All that subscribed (IOCP takes the hundred in more than one batch).
	assert stdatomic.load_i64(&st.closed) == stdatomic.load_i64(&st.entered) - 1
	for fd in fds {
		assert se_ended(fd)
	}
	h.stop()
}

fn test_shutdown_from_a_handler() ! {
	for backend in se_lanes()! {
		se_check_shutdown_from_a_handler(backend)!
	}
}

fn se_check_shutdown_from_a_handler(backend server.IOBackend) ! {
	mut st := &SeState{}
	mut h := vtest.start(se_config(st, backend))!
	st.server = h.server_ref()
	caller := se_client(h, '/shutdown')!
	assert se_wait(&st.inside, 1)
	assert stdatomic.load_i64(&st.inside) == 1, 'true while its own handler ran'
	assert se_wait(&st.stops, se_workers), 'the server did not end by itself'
	assert h.server_ref().shutdown(1000)
	assert se_ended(caller)
	h.stop()
}

fn test_calls_at_once() ! {
	for backend in se_lanes()! {
		se_check_calls_at_once(backend)!
	}
}

fn se_check_calls_at_once(backend server.IOBackend) ! {
	mut st := &SeState{
		hold: 1
	}
	mut h := vtest.start(se_config(st, backend))!
	held := se_client(h, '/hold')!
	assert se_wait(&st.entered, 1)
	srv := h.server_ref()
	stops := chan i64{cap: 4}
	for _ in 0 .. 4 {
		spawn fn [srv, stops, st] () {
			gave := srv.shutdown(8000)
			stops <- if gave { stdatomic.load_i64(&st.stops) } else { i64(-1) }
		}()
	}
	time.sleep(50 * time.millisecond)
	stdatomic.store_i64(&st.hold, 0)
	for _ in 0 .. 4 {
		at_return := <-stops
		assert at_return == se_workers
	}
	assert testkit.fd_read_until(held, 'ok', 5000).ends_with('ok'), 'the drain cut a request'
	C.close(held)
	h.stop()
}

// Another thread posts all along: before, while and after the server ends.
fn test_a_post_after_the_end_writes_nothing() ! {
	$if tinyc {
		eprintln('[test] no server push under tcc; skipping') // core/takeover_slot.h
		return
	}
	for backend in se_watch_lanes()! {
		se_check_a_post_after_the_end_writes_nothing(backend)!
	}
}

fn se_check_a_post_after_the_end_writes_nothing(backend server.IOBackend) ! {
	for _ in 0 .. 10 {
		mut st := &SeState{}
		mut h := vtest.start(se_config(st, backend))!
		sub := se_client(h, '/subscribe-keep')!
		assert se_wait(&st.entered, 1)
		poster := spawn fn [mut st] () {
			for stdatomic.load_i64(&st.hold) == 0 {
				st.handle.post_wake(1)
				time.sleep(20 * time.microsecond)
			}
		}()
		time.sleep(2 * time.millisecond)
		h.stop()
		C.close(sub)
		// These take the numbers the server gave back, its mailboxes' among them.
		mut fds := []int{}
		for _ in 0 .. 64 {
			fds << testkit.signal_fd(false)
		}
		for _ in 0 .. 20 {
			st.handle.post_wake(1)
		}
		stdatomic.store_i64(&st.hold, 1)
		poster.wait()
		mut wrote := 0
		for fd in fds {
			if testkit.signal_fd_drain(fd) > 0 {
				wrote++
			}
			C.close(fd)
		}
		assert wrote == 0, '${backend}: a post wrote to a fd that is no longer the server`s'
		assert stdatomic.load_i64(&st.closed) == 1
	}
}

fn test_shutdown_without_run() ! {
	for backend in se_lanes()! {
		se_check_shutdown_without_run(backend)!
	}
}

fn se_check_shutdown_without_run(backend server.IOBackend) ! {
	st := &SeState{}
	fds := se_fds()
	mut srv := server.new_server(se_config(st, backend))!
	assert srv.shutdown(0)
	assert se_fds() == fds
	done := chan bool{cap: 1}
	spawn fn [mut srv, done] () {
		srv.run()
		done <- true
	}()
	select {
		_ := <-done {
		}
		5000 * time.millisecond {
			assert false, 'run() after shutdown() did not return'
		}
	}
	assert srv.shutdown(0)
	assert stdatomic.load_i64(&st.states) == 0
}

// drain() before run(): it returns at once, and leaves no fd.
fn test_run_after_drain() ! {
	for backend in se_lanes()! {
		st := &SeState{}
		fds := se_fds()
		mut srv := server.new_server(se_config(st, backend))!
		srv.drain(0)
		srv.run()
		assert srv.shutdown(0)
		assert se_fds() == fds, '${backend}'
		assert stdatomic.load_i64(&st.states) == 0
	}
}

// The drain comes first, so that the workers are idle, and nothing but the end
// wakes them.
fn test_a_forked_child() ! {
	$if linux {
		for backend in se_lanes()! {
			mut h := vtest.start(se_config(&SeState{}, backend))!
			child := os.fork()
			if child == 0 {
				C.pause()
				C._exit(0)
			}
			h.server_ref().drain(0)
			time.sleep(50 * time.millisecond)
			gave := h.server_ref().shutdown(100)
			C.kill(child, C.SIGKILL)
			os.wait()
			assert gave, '${backend}'
			h.stop()
		}
	}
}

// The listener is shut down behind the server's back (Windows: closed, as its
// shutdown() does nothing to a listener): with nobody there to call shutdown(),
// the server must end, not go on with its port closed (#470).
fn test_a_lost_listener_ends_the_server() ! {
	$if macos {
		return
	}
	for backend in se_lanes()! {
		mut st := &SeState{}
		mut h := vtest.start(se_config(st, backend))!
		idle := se_client(h, '/')!
		assert testkit.fd_read_until(idle, 'ok', 5000).ends_with('ok')
		lfd := h.server_ref().socket_fd
		$if windows {
			C.close(lfd)
		} $else {
			assert C.shutdown(lfd, C.SHUT_RDWR) == 0
		}
		assert se_wait(&st.stops, se_workers), '${backend}: the server went on'
		assert se_ended(idle)
		assert h.server_ref().shutdown(1000), '${backend}: run() did not return'
		assert stdatomic.load_i64(&st.late) == 0
		h.stop()
	}
}
