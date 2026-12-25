// suite: one-at-a-time io_uring
// A continuation that watches a fd again after that fd has failed must not
// keep its worker busy (vanilla#153, part 4).
//
// epoll_ctl refuses a closed fd at once, so there the call has no watch and a
// request that suspends is closed. The io_uring worker only queues the poll:
// the refusal comes back as a completion, which runs the continuation with
// ready_fd_error. A continuation that ignores it and watches the fd again
// queued another poll, which failed at once as well, and so on: the worker
// spun at 100% CPU, the request never ended, and Server.shutdown() could not
// drain it.
//
// The checks:
//   - a request that watches a closed fd, whose continuation watches it again
//     whatever it is told: the client gets EOF, after at most one run;
//   - the same from a queue: the head of a shared fd closes it and watches it
//     again. It is closed, and the request parked behind it hears of the error
//     instead of waiting for a reply that cannot come;
//   - the same with two closed fds, each watched when the other fails;
//   - a run that answers no one (a tombstone's, see event_loop.orphaned()) on a
//     closed fd ends too, whether it watches the fd again or nothing, and the
//     next request on that number gets its reply;
//   - what one run was refused does not count for the next one: a request that
//     waits on, though it watched nothing, keeps its place in the queue;
//   - a tombstone that watches the shared fd again, and then a fd that failed
//     to open, still takes the rest of its reply; one that watches two fds of
//     its own has both closed;
//   - the refusal is for a number that names no file: a continuation told of the
//     error that opens another file there (a reconnect gets the lowest free
//     number, that one) and watches it is served.
//
// The fds sit at a high number, so that no socket of the test takes it between
// the close and the poll.
import core
import server
import sync.stdatomic
import time
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <fcntl.h>
#include <unistd.h>
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.close(fd int) int
fn C.dup2(oldfd int, newfd int) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int

const ff_fd = 900 // below the watch table's first size

const ff_tomb = 'GET /tomb-'.bytes()
const ff_closed = 'GET /closed HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ff_reopen = 'GET /reopen HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ff_head = 'GET /head HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ff_behind = 'GET /behind HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ff_pair = 'GET /pair HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ff_pool_pair = 'GET /pool-pair HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ff_quiet = 'GET /quiet HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ff_refused = 'GET /1 HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ff_byte = 'GET /byte HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ff_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'.bytes()
const ff_byte_head = 'HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n'.bytes()
const ff_gone = 'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n'.bytes()

struct FfState {
mut:
	runs   i64 // of the continuation that never gives up
	parked i64
	new_w  i64    // the other end of what ff_reopens opened
	step   [2]i64 // and of the two fds ff_steps watched
}

const ff = &FfState{}

fn ff_reset() {
	mut s := unsafe { ff }
	stdatomic.store_i64(&s.runs, 0)
	stdatomic.store_i64(&s.parked, 0)
	stdatomic.store_i64(&s.new_w, -1)
	stdatomic.store_i64(&s.step[0], -1)
	stdatomic.store_i64(&s.step[1], -1)
}

fn ff_socketpair() (int, int) {
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	return int(sv[0]), int(sv[1])
}

// ff_open puts one end of a new socket pair at ff_fd and returns the other.
fn ff_open() int {
	fd, peer := ff_socketpair()
	assert C.dup2(fd, ff_fd) == ff_fd
	C.close(fd)
	return peer
}

fn ff_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ff }
	if req.len > ff_tomb.len && req[..ff_tomb.len] == ff_tomb {
		// Answered, and the reply that the watch waits for is left to a run
		// that answers no one.
		event_loop.watch_fd_persistent(ff_fd, .readable, match req[ff_tomb.len] {
			`a` { ff_pool_again }
			`q` { ff_waits_quietly }
			`h` { ff_reads_two }
			`b` { ff_answers_byte }
			`2` { ff_steps }
			else { ff_steps_then_none }
		}, unsafe { nil })
		stdatomic.add_i64(&s.parked, 1)
		out << ff_ok
		return .done
	}
	if req == ff_pair {
		event_loop.watch_fd(ff_fd, .readable, ff_the_other, unsafe { nil })
	} else if req == ff_pool_pair {
		event_loop.watch_fd_persistent(ff_fd, .readable, ff_the_other_pooled, unsafe { nil })
	} else if req[5] == `q` {
		event_loop.watch_fd_persistent(ff_fd, .readable, ff_closes_it_quietly, unsafe { nil })
	} else if req[5] == `1` {
		event_loop.watch_fd_persistent(ff_fd, .readable, ff_is_refused, unsafe { nil })
	} else if req == ff_byte {
		event_loop.watch_fd_persistent(ff_fd, .readable, ff_answers_byte, unsafe { nil })
	} else if req.len == ff_closed.len && req[5] == `c` {
		event_loop.watch_fd(ff_fd, .readable, ff_again, unsafe { nil })
	} else if req[5] == `r` {
		event_loop.watch_fd(ff_fd, .readable, ff_reopens, unsafe { nil })
	} else if req[5] == `h` {
		event_loop.watch_fd_persistent(ff_fd, .readable, ff_closes_it, unsafe { nil })
	} else {
		event_loop.watch_fd_persistent(ff_fd, .readable, ff_hears_of_it, unsafe { nil })
	}
	stdatomic.add_i64(&s.parked, 1)
	return .suspend
}

// ff_again ignores what it is told and watches the fd again.
fn ff_again(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ff }
	stdatomic.add_i64(&s.runs, 1)
	event_loop.watch_fd(ready_fd, .readable, ff_again, unsafe { nil })
	return .suspend
}

// ff_closes_it is the head of the queue: on the fd's readiness it closes it,
// and from then on it is ff_again.
fn ff_closes_it(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ff }
	stdatomic.add_i64(&s.runs, 1)
	if !ready_fd_error {
		C.close(ready_fd)
	}
	event_loop.watch_fd_persistent(ready_fd, .readable, ff_closes_it, unsafe { nil })
	return .suspend
}

fn ff_hears_of_it(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	out << if ready_fd_error { ff_gone } else { ff_ok }
	return .done
}

// ff_reopens answers an error with a new file under the same number, ready at
// once, and watches that one.
fn ff_reopens(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ff }
	stdatomic.add_i64(&s.runs, 1)
	if !ready_fd_error {
		C.close(ready_fd)
		out << ff_ok
		return .done
	}
	w := ff_open()
	C.vanilla_write(w, c'x', 1)
	stdatomic.store_i64(&s.new_w, i64(w)) // closed by the check: a hang-up is an error too
	event_loop.watch_fd(ready_fd, .readable, ff_reopens, unsafe { nil })
	return .suspend
}

// ff_the_other tries the other of two fds, whatever it is told of this one.
fn ff_the_other(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ff }
	stdatomic.add_i64(&s.runs, 1)
	event_loop.watch_fd(2 * ff_fd + 1 - ready_fd, .readable, ff_the_other, unsafe { nil })
	return .suspend
}

fn ff_the_other_pooled(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ff }
	stdatomic.add_i64(&s.runs, 1)
	event_loop.watch_fd_persistent(2 * ff_fd + 1 - ready_fd, .readable, ff_the_other_pooled, unsafe { nil })
	return .suspend
}

fn ff_pool_again(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ff }
	stdatomic.add_i64(&s.runs, 1)
	event_loop.watch_fd_persistent(ready_fd, .readable, ff_pool_again, unsafe { nil })
	return .suspend
}

// ff_waits_quietly suspends and watches nothing.
fn ff_waits_quietly(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ff }
	stdatomic.add_i64(&s.runs, 1)
	return .suspend
}

// ff_closes_it_quietly is ff_closes_it, which watches nothing once it is told.
fn ff_closes_it_quietly(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ff }
	stdatomic.add_i64(&s.runs, 1)
	if !ready_fd_error {
		C.close(ready_fd)
		event_loop.watch_fd_persistent(ready_fd, .readable, ff_closes_it_quietly, unsafe { nil })
	}
	return .suspend
}

fn ff_recv(fd int) u8 {
	mut b := u8(0)
	return if C.vanilla_recv(fd, &b, 1, C.MSG_DONTWAIT) == 1 { b } else { u8(0) }
}

// ff_answers_byte answers with the byte it reads, and waits on, watching
// nothing, while there is none.
fn ff_answers_byte(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	b := ff_recv(ready_fd)
	if b == 0 {
		return .suspend
	}
	out << ff_byte_head
	out << b
	return .done
}

// ff_is_refused reads its byte, and then needs a fd that failed to open.
fn ff_is_refused(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	ff_recv(ready_fd)
	event_loop.watch_fd(-1, .readable, ff_is_refused, unsafe { nil })
	return .suspend
}

// ff_reads_two takes a reply of two bytes. Between them it asks for a fd that
// failed to open, too (a timer for the rest).
fn ff_reads_two(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ff }
	stdatomic.add_i64(&s.runs, 1)
	if ff_recv(ready_fd) == `2` {
		return .done
	}
	event_loop.watch_fd_persistent(ready_fd, .readable, ff_reads_two, unsafe { nil })
	event_loop.watch_fd(-1, .readable, ff_reads_two, unsafe { nil })
	return .suspend
}

// ff_steps goes on on a fd of its own, and changes its mind to another one;
// ff_steps_then_none to one that failed to open.
fn ff_steps(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ff }
	ff_recv(ready_fd)
	for i in 0 .. 2 {
		fd, peer := ff_socketpair()
		event_loop.watch_fd(fd, .readable, ff_again, unsafe { nil })
		stdatomic.store_i64(&s.step[i], i64(peer))
	}
	return .suspend
}

fn ff_steps_then_none(mut out []u8, ready_fd int, ready_fd_error bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ff }
	ff_recv(ready_fd)
	fd, peer := ff_socketpair()
	event_loop.watch_fd(fd, .readable, ff_again, unsafe { nil })
	event_loop.watch_fd(-1, .readable, ff_again, unsafe { nil })
	stdatomic.store_i64(&s.step[0], i64(peer))
	return .suspend
}

fn ff_start(backend server.IOBackend) !&vtest.Harness {
	return vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         ff_handler
		workers:         1
	})
}

fn ff_send(mut h vtest.Harness, req []u8, parked i64) !vtest.Outcome {
	o := h.fire([vtest.Script{
		rounds: [vtest.Round{
			send: req
			want: 0
		}]
	}])!
	for _ in 0 .. 2000 {
		if stdatomic.load_i64(&ff.parked) >= parked {
			break
		}
		time.sleep(time.millisecond)
	}
	// Time for a continuation that never gives up to run many times: vtest's own
	// waits have no deadline, so a spinning worker is caught by the count.
	time.sleep(50 * time.millisecond)
	return o
}

// runs: how often the continuation may run. None on epoll, where the first
// watch is refused already; once on io_uring, to be told.
fn check_closed_fd_watched_again(mut h vtest.Harness, backend server.IOBackend, req []u8, runs i64) ! {
	ff_reset()
	o := ff_send(mut h, req, 1)!
	assert stdatomic.load_i64(&ff.runs) == runs, '${backend}: the continuation of a closed fd kept running'
	done := h.wait(o.group, vtest.frames(1))!
	assert done.conns[0].eof && done.conns[0].raw.len == 0, '${backend}: ${done.conns[0].raw.bytestr()}'
}

fn check_queue_on_a_closed_fd(mut h vtest.Harness, backend server.IOBackend, head_req []u8) ! {
	ff_reset()
	w := ff_open()
	defer {
		C.close(w)
	}
	head := ff_send(mut h, head_req, 1)!
	behind := ff_send(mut h, ff_behind, 2)!
	C.vanilla_write(w, c'x', 1)
	time.sleep(100 * time.millisecond)
	assert stdatomic.load_i64(&ff.runs) == 2, '${backend}: the head of a closed fd kept running'
	first := h.wait(head.group, vtest.frames(1))!
	assert first.conns[0].eof && first.conns[0].raw.len == 0, '${backend}: ${first.conns[0].raw.bytestr()}'
	second := h.wait(behind.group, vtest.frames(1))!
	assert second.conns[0].raw == ff_gone, '${backend}: the request behind got ${second.conns[0].raw.bytestr()}'
}

fn ff_answered(mut h vtest.Harness, o vtest.Outcome, want []u8, what string) ! {
	done := h.wait(o.group, vtest.frames(1))!
	assert done.conns[0].raw == want, '${what}: got ${done.conns[0].raw.bytestr()}'
}

fn ff_with(head []u8, b u8) []u8 {
	mut r := head.clone()
	r << b
	return r
}

// A run that answers no one, on a closed fd: `runs` times, and never in the way
// of the next request on the number.
fn check_orphaned_run_on_a_closed_fd(mut h vtest.Harness, backend server.IOBackend, req string, runs i64) ! {
	ff_reset()
	ff_answered(mut h, ff_send(mut h, req.bytes(), 1)!, ff_ok, '${backend}: ${req}')!
	assert stdatomic.load_i64(&ff.runs) == runs, '${backend}: an orphaned run on a closed fd kept running'
	w := ff_open()
	defer {
		C.close(ff_fd)
		C.close(w)
	}
	next := ff_send(mut h, ff_byte, 2)!
	C.vanilla_write(w, c'n', 1)
	ff_answered(mut h, next, ff_with(ff_byte_head, `n`), '${backend}: the next request')!
}

// The first of a queue asks for a watch that is refused, and is closed. The
// second, whose reply is not there yet, waits on; it gets its reply, and the
// third the third. `left`: the second is answered already, and an orphaned run
// waits in its place.
fn check_refusal_is_of_one_run(mut h vtest.Harness, backend server.IOBackend, left bool) ! {
	ff_reset()
	// The last failure of this number is of another file too.
	gone := ff_send(mut h, ff_closed, 1)!
	h.wait(gone.group, vtest.frames(1))!
	w := ff_open()
	defer {
		C.close(ff_fd)
		C.close(w)
	}
	first := ff_send(mut h, ff_refused, 2)!
	second := ff_send(mut h, if left {
		'GET /tomb-byte HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
	} else {
		ff_byte
	}, 3)!
	third := ff_send(mut h, ff_byte, 4)!
	C.vanilla_write(w, c'a', 1)
	ff_answered(mut h, first, []u8{}, '${backend}: the refused one')!
	C.vanilla_write(w, c'b', 1)
	ff_answered(mut h, second, if left { ff_ok } else { ff_with(ff_byte_head, `b`) },
		'${backend}: the second')!
	time.sleep(20 * time.millisecond)
	C.vanilla_write(w, c'c', 1)
	ff_answered(mut h, third, ff_with(ff_byte_head, `c`), '${backend}: the third')!
}

fn check_orphaned_run_takes_the_rest(mut h vtest.Harness, backend server.IOBackend) ! {
	ff_reset()
	w := ff_open()
	defer {
		C.close(ff_fd)
		C.close(w)
	}
	ff_answered(mut h, ff_send(mut h, 'GET /tomb-half HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(),
		1)!, ff_ok, '${backend}')!
	next := ff_send(mut h, ff_byte, 2)!
	C.vanilla_write(w, c'1', 1)
	for _ in 0 .. 2000 {
		if stdatomic.load_i64(&ff.runs) > 0 {
			break
		}
		time.sleep(time.millisecond)
	}
	C.vanilla_write(w, c'2', 1)
	C.vanilla_write(w, c'n', 1)
	ff_answered(mut h, next, ff_with(ff_byte_head, `n`), '${backend}: the request behind')!
}

// ff_ended reports whether the runtime closed the other end of `peer`.
fn ff_ended(peer &i64) bool {
	for _ in 0 .. 2000 {
		fd := int(stdatomic.load_i64(peer))
		mut b := u8(0)
		if fd >= 0 && C.vanilla_recv(fd, &b, 1, C.MSG_DONTWAIT) == 0 {
			C.close(fd)
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

fn check_orphaned_run_that_steps_twice(mut h vtest.Harness, backend server.IOBackend, req string, fds int) ! {
	ff_reset()
	w := ff_open()
	defer {
		C.close(ff_fd)
		C.close(w)
	}
	ff_answered(mut h, ff_send(mut h, req.bytes(), 1)!, ff_ok, '${backend}')!
	C.vanilla_write(w, c'1', 1)
	for i in 0 .. fds {
		assert ff_ended(&ff.step[i]), '${backend}: fd ${i + 1} of ${fds} of an orphaned run is still open'
	}
}

fn check_new_file_under_the_failed_number(mut h vtest.Harness, backend server.IOBackend) ! {
	ff_reset()
	o := ff_send(mut h, ff_reopen, 1)!
	done := h.wait(o.group, vtest.frames(1))!
	assert done.conns[0].raw == ff_ok, '${backend}: a new file under the number of a failed fd was refused: ${done.conns[0].raw.bytestr()}'
	assert stdatomic.load_i64(&ff.runs) == 2
	C.close(int(stdatomic.load_i64(&ff.new_w)))
}

// One server per test: the rings of a stopped one stay with the process.
fn test_epoll_a_closed_fd() ! {
	$if linux {
		mut h := ff_start(.epoll)!
		defer {
			h.stop()
		}
		check_closed_fd_watched_again(mut h, .epoll, ff_closed, 0)!
		check_closed_fd_watched_again(mut h, .epoll, ff_pair, 0)!
		check_closed_fd_watched_again(mut h, .epoll, ff_pool_pair, 0)!
	}
}

fn test_epoll_a_shared_fd() ! {
	$if linux {
		mut h := ff_start(.epoll)!
		defer {
			h.stop()
		}
		check_refusal_is_of_one_run(mut h, .epoll, false)!
		check_refusal_is_of_one_run(mut h, .epoll, true)!
	}
}

fn test_epoll_orphaned_runs() ! {
	$if linux {
		mut h := ff_start(.epoll)!
		defer {
			h.stop()
		}
		check_orphaned_run_on_a_closed_fd(mut h, .epoll, 'GET /tomb-again HTTP/1.1\r\nHost: x\r\n\r\n', 0)!
		check_orphaned_run_on_a_closed_fd(mut h, .epoll, 'GET /tomb-quiet HTTP/1.1\r\nHost: x\r\n\r\n', 0)!
		check_orphaned_run_takes_the_rest(mut h, .epoll)!
		check_orphaned_run_that_steps_twice(mut h, .epoll, 'GET /tomb-2 HTTP/1.1\r\nHost: x\r\n\r\n', 2)!
		check_orphaned_run_that_steps_twice(mut h, .epoll, 'GET /tomb-none HTTP/1.1\r\nHost: x\r\n\r\n', 1)!
	}
}

fn test_iouring_a_closed_fd() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		mut h := ff_start(.io_uring)!
		defer {
			h.stop()
		}
		check_closed_fd_watched_again(mut h, .io_uring, ff_closed, 1)!
		check_closed_fd_watched_again(mut h, .io_uring, ff_pair, 1)!
		check_closed_fd_watched_again(mut h, .io_uring, ff_pool_pair, 1)!
		check_new_file_under_the_failed_number(mut h, .io_uring)!
	}
}

fn test_iouring_a_shared_fd() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		mut h := ff_start(.io_uring)!
		defer {
			h.stop()
		}
		check_refusal_is_of_one_run(mut h, .io_uring, false)!
		check_refusal_is_of_one_run(mut h, .io_uring, true)!
		check_queue_on_a_closed_fd(mut h, .io_uring, ff_head)!
		check_queue_on_a_closed_fd(mut h, .io_uring, ff_quiet)!
	}
}

fn test_iouring_orphaned_runs() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		mut h := ff_start(.io_uring)!
		defer {
			h.stop()
		}
		check_orphaned_run_on_a_closed_fd(mut h, .io_uring, 'GET /tomb-again HTTP/1.1\r\nHost: x\r\n\r\n', 1)!
		check_orphaned_run_on_a_closed_fd(mut h, .io_uring, 'GET /tomb-quiet HTTP/1.1\r\nHost: x\r\n\r\n', 1)!
		check_orphaned_run_takes_the_rest(mut h, .io_uring)!
		check_orphaned_run_that_steps_twice(mut h, .io_uring, 'GET /tomb-2 HTTP/1.1\r\nHost: x\r\n\r\n', 2)!
		check_orphaned_run_that_steps_twice(mut h, .io_uring, 'GET /tomb-none HTTP/1.1\r\nHost: x\r\n\r\n', 1)!
	}
}
