// vtest build: linux || windows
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
//     whose parked request was answered does not hold its worker (Linux);
//   * parks that all time out at once are cut like a batch of requests;
//   * a clientless watch on a UDP socket that has the server's port is closed
//     (Linux);
//   * a fd that the application closed under a clientless watch, whose number
//     another worker's client has now: that client's worker closes it (Linux);
//   * 20 servers, one after another, with such clients: the process has as many
//     threads and fds after the last as after the first (Linux: /proc);
//   * drain() alone leaves the workers serving, and shutdown() after it ends
//     them;
//   * a handler that does not return: false a second after the grace, true once
//     it has returned; a shutdown() called by a handler gives false, and the
//     server ends once that handler returns;
//   * a hundred requests that wait for one worker do not hold it past the grace;
//   * calls made at once: none gives true before the end;
//   * a post through a handle that outlived its server writes to no fd;
//   * shutdown() with no run(), or before it, gives true, leaves no fd (Linux),
//     and run() returns;
// Each on the platform's default backend and, on Linux, on io_uring, but for
// what needs a subscription.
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

const se_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'
const se_workers = 2
const se_big = 6 * 1024 * 1024 // more than the sockets take

// SeState is what the server of one check counts. Atomic: workers and the test
// both use it.
@[heap]
struct SeState {
mut:
	states   i64             // make_state calls
	stops    i64             // on_worker_stop calls
	late     i64             // on_worker_stop calls that were not the worker's last thing, or whose fd was gone
	ticks    i64             // runs of the workers' timers
	shutdown i64             // .shutdown wakes
	closed   i64             // .closed wakes
	entered  i64             // requests inside /hold, /park or /subscribe
	hold     i64             // /hold returns once this is 0, or after ten seconds
	pair     i64             // what /pair watches: the server's end of a pair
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

// se_lanes are the backends each check runs on: the platform's default, and
// io_uring (true).
fn se_lanes() ![]bool {
	$if linux {
		if vtest.iouring_ready()! {
			return [false, true]
		}
	}
	return [false]
}

fn se_backend(uring bool) server.IOBackend {
	$if linux {
		if uring {
			return .io_uring
		}
	}
	return unsafe { server.IOBackend(0) }
}

fn se_config(st &SeState, uring bool) server.ServerConfig {
	return server.ServerConfig{
		io_multiplexing:    se_backend(uring)
		port:               0
		// io_uring counts connections only where there is a limit.
		limits:             core.Limits{
			max_connections: 1000
		}
		workers:            se_workers
		handler:            se_handler
		push_mailbox_slots: if uring { 0 } else { 8 }
		make_state:         fn [st] () voidptr {
			mut s := unsafe { st }
			stdatomic.add_i64(&s.states, 1)
			return voidptr(&SeWorker{
				st:  s
				own: testkit.signal_fd(false)
			})
		}
		on_worker_start:    fn (state voidptr, mut el core.EventLoop) {
			w := unsafe { &SeWorker(state) }
			el.watch_fd_persistent(w.own, .readable, se_never, unsafe { nil })
			el.watch_fd_background(testkit.timer_fd(2, 2, true), .readable, se_tick, unsafe { nil })
		}
		on_worker_stop:     fn (state voidptr) {
			mut w := unsafe { &SeWorker(state) }
			mut s := unsafe { w.st }
			if w.subs != 0 || w.ended || C.close(w.own) != 0 {
				stdatomic.add_i64(&s.late, 1)
			}
			w.ended = true
			stdatomic.add_i64(&s.stops, 1)
		}
	}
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
			time.sleep(20 * time.millisecond)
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
		'/late' { // its park times out after a quarter of a second
			el.watch_fd_deadline(testkit.signal_fd(false), .readable, se_late, unsafe { nil },
				250)
			stdatomic.add_i64(&st.entered, 1)
			return .suspend
		}
		'/watch' {
			el.watch_fd_background(int(stdatomic.load_i64(&st.pair)), .readable, se_never, unsafe { nil })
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
		'/subscribe', '/subscribe-keep' {
			if !core.queue_takeover(se_conn, unsafe { nil }) {
				return .close
			}
			handle := el.subscribe(se_wake, unsafe { nil })
			if path == '/subscribe-keep' {
				st.handle = handle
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
	time.sleep(20 * time.millisecond)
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
// parked for good and, but on io_uring, subscribed.
fn se_clients(h &vtest.Harness, st &SeState, uring bool) ![]int {
	mut fds := []int{}
	for path in ['/', '', '/park', '/subscribe'] {
		if uring && path == '/subscribe' {
			break
		}
		for _ in 0 .. se_workers {
			fds << se_client(h, path)!
		}
	}
	for fd in fds[..se_workers] {
		assert testkit.fd_read_until(fd, 'ok', 5000).ends_with('ok')
	}
	assert se_wait(&st.entered, if uring { se_workers } else { 2 * se_workers })
	assert se_wait(&h.server_ref().active_conns.n, fds.len)
	return fds
}

fn test_shutdown_ends_everything() ! {
	$if tinyc {
		eprintln('[test] no server push under tcc; skipping') // core/takeover_slot.h
		return
	}
	for uring in se_lanes()! {
		se_check_shutdown_ends_everything(uring)!
	}
}

fn se_check_shutdown_ends_everything(uring bool) ! {
	mut st := &SeState{}
	mut h := vtest.start(se_config(st, uring))!
	fds := se_clients(h, st, uring)!
	assert se_wait(&st.ticks, 4)
	assert h.server_ref().shutdown(50), 'shutdown() gave false'
	ticks := stdatomic.load_i64(&st.ticks)
	assert stdatomic.load_i64(&st.states) == se_workers
	assert stdatomic.load_i64(&st.stops) == se_workers
	subscribed := if uring { 0 } else { se_workers }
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
	$if linux {
		for uring in se_lanes()! {
			se_check_work_in_every_state_is_cut(uring)!
		}
	}
}

// Each of these has the kernel, or the worker, wait for something else.
fn se_check_work_in_every_state_is_cut(uring bool) ! {
	mut st := &SeState{}
	mut sv := [i32(-1), -1]! // C ints
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	st.pair = sv[0]
	mut h := vtest.start(se_config(st, uring))!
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
	assert h.server_ref().shutdown(50), 'uring ${uring}: shutdown() gave false'
	took := sw.elapsed().milliseconds()
	// The request's own fd was closed, for good: its peer is told.
	mut b := [1]u8{}
	told := C.vanilla_recv(sv[1], &b[0], 1, C.MSG_DONTWAIT)
	assert told == 0, 'uring ${uring}: the fd of a parked request is still open'
	C.close(sv[1])
	for i, fd in [unread, own, pair, upload, napped, partial] {
		assert se_ended(fd), 'uring ${uring}: client ${i} was left open'
	}
	assert took < 450, 'uring ${uring}: ${took} ms to end the workers'
	assert stdatomic.load_i64(&st.stops) == se_workers
	h.stop()
}

fn test_a_watch_on_another_workers_client() ! {
	$if linux {
		for uring in se_lanes()! {
			se_check_a_watch_on_another_workers_client(uring)!
		}
	}
}

fn se_check_a_watch_on_another_workers_client(uring bool) ! {
	mut st := &SeState{
		hold: 1
	}
	mut h := vtest.start(se_config(st, uring))!
	mut peers := []int{}
	mut clients := []int{}
	mut taken := 0
	for _ in 0 .. 16 {
		asker := se_client(h, '/')!
		assert testkit.fd_read_until(asker, 'ok', 5000).ends_with('ok')
		clients << asker
		hole := testkit.signal_fd(false) // the lowest free number, and then the pair's
		mut sv := [i32(-1), -1]! // C ints
		assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
		peers << sv[1]
		stdatomic.store_i64(&st.pair, sv[0])
		assert testkit.fd_write_all(asker, 'GET /watch HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
		assert testkit.fd_read_until(asker, 'ok', 5000).ends_with('ok')
		C.close(sv[0])
		C.close(hole)
		next := se_client(h, '/')! // takes the hole, and its accept the pair's
		assert testkit.fd_read_until(next, 'ok', 5000).ends_with('ok')
		clients << next
		target := os.readlink('/proc/self/fd/${sv[0]}') or { '' }
		if next == hole && target.starts_with('socket:') {
			taken++
		}
	}
	// One worker is held, and the other ends first, with its watches.
	clients << se_client(h, '/hold')!
	assert se_wait(&st.entered, 1)
	assert !h.server_ref().shutdown(50)
	stdatomic.store_i64(&st.hold, 0)
	sw := time.new_stopwatch()
	assert h.server_ref().shutdown(1000), 'uring ${uring}: shutdown() gave false'
	took := sw.elapsed().milliseconds()
	assert taken > 0, 'uring ${uring}: no client got a closed number'
	assert took < 450, 'uring ${uring}: ${took} ms to end the workers'
	for fd in clients {
		assert se_ended(fd), 'uring ${uring}: a client was left open'
	}
	for fd in peers {
		C.close(fd)
	}
	h.stop()
}

fn test_a_watch_on_the_ports_udp_socket() ! {
	$if linux {
		for uring in se_lanes()! {
			mut st := &SeState{}
			mut h := vtest.start(se_config(st, uring))!
			udp := C.socket(C.AF_INET, C.SOCK_DGRAM, 0)
			mut addr := [16]u8{} // sockaddr_in: 0.0.0.0, the server's port
			unsafe {
				*(&u16(&addr[0])) = u16(C.AF_INET)
			}
			addr[2], addr[3] = u8(h.port() >> 8), u8(h.port())
			assert C.bind(udp, voidptr(&addr[0]), 16) == 0
			stdatomic.store_i64(&st.pair, udp)
			c := se_client(h, '/watch')!
			assert testkit.fd_read_until(c, 'ok', 5000).ends_with('ok')
			assert h.server_ref().shutdown(50)
			assert !os.exists('/proc/self/fd/${udp}'), 'uring ${uring}: the watched socket is still open'
			assert se_ended(c)
			h.stop()
		}
	}
}

fn test_servers_one_after_another_leave_nothing() ! {
	$if tinyc {
		eprintln('[test] no server push under tcc; skipping') // core/takeover_slot.h
		return
	}
	for uring in se_lanes()! {
		se_check_servers_one_after_another_leave_nothing(uring)!
	}
}

fn se_check_servers_one_after_another_leave_nothing(uring bool) ! {
	$if linux {
		mut first := []int{}
		mut last := []int{}
		for i in 0 .. 20 {
			mut st := &SeState{}
			mut h := vtest.start(se_config(st, uring))!
			fds := se_clients(h, st, uring)!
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
	for uring in se_lanes()! {
		se_check_drain_leaves_the_workers_serving(uring)!
	}
}

fn se_check_drain_leaves_the_workers_serving(uring bool) ! {
	mut st := &SeState{}
	mut h := vtest.start(se_config(st, uring))!
	idle := se_client(h, '/')!
	assert testkit.fd_read_until(idle, 'ok', 5000).ends_with('ok')
	h.server_ref().drain(1000)
	ticks := stdatomic.load_i64(&st.ticks)
	assert se_wait(&st.ticks, ticks + 4), 'the timers stopped'
	assert testkit.fd_write_all(idle, 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
	assert testkit.fd_read_until(idle, 'ok', 5000).ends_with('ok'), 'no answer after drain()'
	assert stdatomic.load_i64(&st.stops) == 0
	assert h.server_ref().shutdown(1000)
	assert stdatomic.load_i64(&st.stops) == se_workers
	assert se_ended(idle)
	h.stop()
}

fn test_a_held_worker_gives_false() ! {
	for uring in se_lanes()! {
		se_check_a_held_worker_gives_false(uring)!
	}
}

fn se_check_a_held_worker_gives_false(uring bool) ! {
	mut st := &SeState{
		hold: 1
	}
	mut h := vtest.start(se_config(st, uring))!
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

// They all wait while the worker is held, so it takes them in one batch: two
// seconds of handlers.
fn test_a_batch_of_slow_requests_is_cut() ! {
	for uring in se_lanes()! {
		se_check_a_batch_of_slow_requests_is_cut(uring, '/slow')!
	}
}

// Two seconds of timeouts, due at about the same time.
fn test_a_batch_of_timeouts_is_cut() ! {
	for uring in se_lanes()! {
		if !uring {
			continue // #452: there all of them run first
		}
		se_check_a_batch_of_slow_requests_is_cut(uring, '/late')!
	}
}

fn se_check_a_batch_of_slow_requests_is_cut(uring bool, path string) ! {
	mut st := &SeState{
		hold: 1
	}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: se_backend(uring)
		workers:         1
		handler:         se_handler
		make_state:      fn [st] () voidptr {
			return voidptr(&SeWorker{
				st: st
			})
		}
	})!
	mut fds := [se_client(h, '/hold')!]
	assert se_wait(&st.entered, 1)
	for _ in 0 .. 100 {
		fds << se_client(h, path)!
	}
	stdatomic.store_i64(&st.hold, 0)
	if path == '/late' {
		// Held until every deadline has passed, so they are all due at once.
		assert se_wait(&st.entered, 101)
		stdatomic.store_i64(&st.hold, 1)
		fds << se_client(h, '/hold')!
		assert se_wait(&st.entered, 102)
		time.sleep(300 * time.millisecond)
		stdatomic.store_i64(&st.hold, 0)
		assert se_wait(&st.ticks, 1)
	}
	gave := h.server_ref().shutdown(100)
	served := stdatomic.load_i64(&st.ticks)
	assert gave, 'false, with no handler stuck: ${served} requests were served'
	assert served < 100, 'none was cut'
	for fd in fds {
		assert se_ended(fd)
	}
	h.stop()
}

fn test_shutdown_from_a_handler() ! {
	for uring in se_lanes()! {
		se_check_shutdown_from_a_handler(uring)!
	}
}

fn se_check_shutdown_from_a_handler(uring bool) ! {
	mut st := &SeState{}
	mut h := vtest.start(se_config(st, uring))!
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
	for uring in se_lanes()! {
		se_check_calls_at_once(uring)!
	}
}

fn se_check_calls_at_once(uring bool) ! {
	mut st := &SeState{
		hold: 1
	}
	mut h := vtest.start(se_config(st, uring))!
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
	for _ in 0 .. 10 {
		mut st := &SeState{}
		mut h := vtest.start(se_config(st, false))!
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
		assert wrote == 0, 'a post wrote to a fd that is no longer the server`s'
		assert stdatomic.load_i64(&st.closed) == 1
	}
}

fn test_shutdown_without_run() ! {
	for uring in se_lanes()! {
		se_check_shutdown_without_run(uring)!
	}
}

fn se_check_shutdown_without_run(uring bool) ! {
	st := &SeState{}
	fds := se_fds()
	mut srv := server.new_server(se_config(st, uring))!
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
