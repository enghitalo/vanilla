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

#include <fcntl.h>
#include <unistd.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.pipe(fds &i32) int
fn C.close(fd int) int
fn C.dup2(oldfd int, newfd int) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int

const ff_fd = 900 // below the watch table's first size

const ff_closed = 'GET /closed HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ff_reopen = 'GET /reopen HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ff_head = 'GET /head HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ff_behind = 'GET /behind HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ff_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'.bytes()
const ff_gone = 'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n'.bytes()

struct FfState {
mut:
	runs   i64 // of the continuation that never gives up
	parked i64
	new_w  i64 // write end of the pipe ff_reopens opened
}

const ff = &FfState{}

fn ff_reset() {
	mut s := unsafe { ff }
	stdatomic.store_i64(&s.runs, 0)
	stdatomic.store_i64(&s.parked, 0)
	stdatomic.store_i64(&s.new_w, -1)
}

// ff_open puts the read end of a new pipe at ff_fd and returns the write end.
fn ff_open() int {
	mut fds := [2]i32{}
	assert C.pipe(&fds[0]) == 0
	assert C.dup2(int(fds[0]), ff_fd) == ff_fd
	C.close(int(fds[0]))
	return int(fds[1])
}

fn ff_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut s := unsafe { ff }
	if req.len == ff_closed.len && req[5] == `c` {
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

fn ff_start(backend server.IOBackend) !&vtest.Harness {
	ff_reset()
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
fn check_closed_fd_watched_again(backend server.IOBackend, runs i64) ! {
	mut h := ff_start(backend)!
	defer {
		h.stop()
	}
	o := ff_send(mut h, ff_closed, 1)!
	assert stdatomic.load_i64(&ff.runs) == runs, '${backend}: the continuation of a closed fd kept running'
	done := h.wait(o.group, vtest.frames(1))!
	assert done.conns[0].eof && done.conns[0].raw.len == 0, '${backend}: ${done.conns[0].raw.bytestr()}'
}

fn check_queue_on_a_closed_fd(backend server.IOBackend) ! {
	mut h := ff_start(backend)!
	defer {
		h.stop()
	}
	w := ff_open()
	defer {
		C.close(w)
	}
	head := ff_send(mut h, ff_head, 1)!
	behind := ff_send(mut h, ff_behind, 2)!
	C.vanilla_write(w, c'x', 1)
	time.sleep(100 * time.millisecond)
	assert stdatomic.load_i64(&ff.runs) == 2, '${backend}: the head of a closed fd kept running'
	first := h.wait(head.group, vtest.frames(1))!
	assert first.conns[0].eof && first.conns[0].raw.len == 0, '${backend}: ${first.conns[0].raw.bytestr()}'
	second := h.wait(behind.group, vtest.frames(1))!
	assert second.conns[0].raw == ff_gone, '${backend}: the request behind got ${second.conns[0].raw.bytestr()}'
}

fn check_new_file_under_the_failed_number(backend server.IOBackend) ! {
	mut h := ff_start(backend)!
	defer {
		h.stop()
	}
	o := ff_send(mut h, ff_reopen, 1)!
	done := h.wait(o.group, vtest.frames(1))!
	assert done.conns[0].raw == ff_ok, '${backend}: a new file under the number of a failed fd was refused: ${done.conns[0].raw.bytestr()}'
	assert stdatomic.load_i64(&ff.runs) == 2
	C.close(int(stdatomic.load_i64(&ff.new_w)))
}

fn test_epoll_closed_fd_watched_again() ! {
	$if linux {
		check_closed_fd_watched_again(.epoll, 0)!
	}
}

fn test_iouring_closed_fd_watched_again() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_closed_fd_watched_again(.io_uring, 1)!
	}
}

fn test_iouring_queue_on_a_closed_fd() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_queue_on_a_closed_fd(.io_uring)!
	}
}

fn test_iouring_new_file_under_the_failed_number() ! {
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		check_new_file_under_the_failed_number(.io_uring)!
	}
}
