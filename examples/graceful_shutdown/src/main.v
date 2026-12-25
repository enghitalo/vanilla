module main

// Graceful shutdown: Server.shutdown().
//
// On SIGTERM/SIGINT (what `docker stop` / k8s send) the server must not drop
// in-flight requests. A normal thread, woken by the signal, calls
// `srv.shutdown(grace_ms)`, which:
//   1. closes the listening socket -> the kernel refuses NEW connections;
//   2. waits up to grace_ms for in-flight request handling to finish;
//   3. ends the workers, closing the idle keep-alive connections (they hold no
//      in-flight work); srv.run() returns, and main() with it.
// Without this, rolling deploys / autoscaling / spot reclamation emit a burst
// of 502s; with it, deploys are invisible to users.
//
// The end of the process is close_app(), after srv.run(). shutdown() gives false
// when run() may never return: a handler that is stuck, or a backend whose
// workers it cannot end yet (io_uring, kqueue). Only then does the thread call
// close_app() itself. The stuck handler may still return, and run() with it, so
// close_app() is made for two callers: the first one ends the process.
//
// The signal handler itself does NOT call shutdown() or exit(). It runs in
// async-signal context, on whichever thread the kernel interrupts (possibly a
// worker), where only async-signal-safe calls are allowed: exit() runs atexit
// handlers and flushes stdio (it can deadlock on a lock the interrupted thread
// holds), and a worker spinning in shutdown() could not finish its own
// request. So the handler only write(2)s one byte to a pipe, and a spawned
// thread blocked on that pipe does the shutdown in normal context.
//
// The drain is PRECISE: shutdown sums per-worker in-flight counters and returns
// the instant the last request finishes (so an idle server ends in ~ms, not the
// full 2s grace; the grace is just the cap). The counters are per-worker and
// cache-line-padded, so the per-request increment is free on the hot path.
import server
import core
import os
import sync

#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_write(fd int, buf voidptr, count u64) int

// A static response is a const string, appended with core.append_str: no
// per-request copy (docs/BEST_PRACTICES.md §3a).
const ok_response = 'HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n'

fn handle(_req_buffer []u8, mut out []u8, _client_fd int, _worker_state voidptr, mut _event_loop core.EventLoop) core.Step {
	core.append_str(mut out, ok_response)
	return .done
}

// close_app is the program's last act: flush a log, close a database pool, and
// exit. The lock is never given back, so a second caller waits in it while the
// first exits: two exit() at once can crash a process on a glibc older than
// 2.41. (Not `cleanup`: V runs a function of that name by itself as the process
// exits.)
@[noreturn]
fn close_app(mut once sync.Mutex) {
	once.lock()
	eprintln('server ended')
	exit(0)
}

fn main() {
	// Explicit per-OS backend selection (other OSes keep the default = 0).
	mut backend := unsafe { server.IOBackend(0) }
	$if linux {
		backend = server.IOBackend.epoll
	}
	$if darwin {
		backend = server.IOBackend.kqueue
	}
	mut srv := server.new_server(server.ServerConfig{
		port:            3000
		io_multiplexing: backend
		handler:         handle
	})!

	// Signal handler: async-signal-safe work only, one write(2) to a pipe.
	// (write may set errno; restore it for the code the signal interrupted.)
	wake := os.pipe()!
	on_signal := fn [wake] (_ os.Signal) {
		saved := C.errno
		C.vanilla_write(wake.write_fd, c'x', 1)
		C.errno = saved
	}
	os.signal_opt(.term, on_signal)!
	os.signal_opt(.int, on_signal)!

	mut once := sync.new_mutex()
	// Normal thread: wait for the byte, then stop accepting, drain briefly and
	// end the workers. (Captures `srv` by value — shutdown only needs the
	// listener fds and the shared counters.)
	spawn fn [srv, wake, mut once] () {
		os.fd_read(wake.read_fd, 1) // blocks until SIGTERM / SIGINT
		eprintln('signal received: stop accepting, draining (2s)...')
		if !srv.shutdown(2000) {
			close_app(mut once)
		}
	}()

	println('Graceful-shutdown demo on http://localhost:3000/  (send SIGTERM to drain & exit)')
	srv.run()
	close_app(mut once)
}
