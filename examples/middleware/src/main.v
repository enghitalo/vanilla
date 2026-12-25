module main

// Middleware — reference design (the recommended pattern, consolidated).
//
// How cross-cutting concerns compose on vanilla WITHOUT a framework. Two shapes,
// each in its own file:
//
//   chain.v        the composition primitive (Handler/Middleware + chain())
//   decorators.v   GLOBAL middleware: `fn (next) fn` wrappers (security headers)
//                  + insert_after_status_line, an in-place, zero-alloc splice
//   access_log.v   GLOBAL middleware: a buffered, zero-alloc, no-reparse access
//                  log written to a file (efficient under the worker model)
//   auth.v         PER-ROUTE guards (Pattern A): require_auth (+ an inline role
//                  check in the role-gated controller)
//   controllers.v  the router + controllers; each declares its own auth policy
//
// CONTRIBUTING.md rule 2 (keep abstraction to a minimum) holds: no middleware
// registry, no DI, no dynamic dispatch. The handler contract stays
// bytes-in/bytes-out.
//
// WORKS TODAY.
import server
import os
import sync

#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_write(fd int, buf voidptr, count u64) int

// close_app ends the process, once (see examples/graceful_shutdown).
@[noreturn]
fn close_app(log &AccessLog, mut once sync.Mutex) {
	once.lock()
	log.flush()
	exit(0)
}

fn main() {
	// Open the access log once; the pointer is shared across all workers.
	log := new_access_log('access.log') or {
		eprintln('cannot open access log: ${err}')
		return
	}

	// One wrap, every response: security headers + access log on the whole app.
	// Per-route auth lives INSIDE the controllers (Pattern A), so each route
	// declares its own policy explicitly.
	handler := chain(route, with_security_headers, access_log_mw(log))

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
		handler:         handler
	})!

	// The access log is buffered for throughput, so flush on shutdown or the
	// tail is lost. Not inside the signal handler: it runs in async-signal
	// context, on whichever thread the kernel interrupts, possibly a worker in
	// the middle of an fwrite to this very log, and neither fflush nor exit is
	// async-signal-safe. The handler only write(2)s a byte to a pipe; the
	// spawned thread shuts the server down in normal context, and main flushes
	// once run() has returned.
	wake := os.pipe()!
	on_signal := fn [wake] (_ os.Signal) {
		saved := C.errno
		C.vanilla_write(wake.write_fd, c'x', 1)
		C.errno = saved
	}
	os.signal_opt(.int, on_signal)!
	os.signal_opt(.term, on_signal)!
	mut once := sync.new_mutex()
	spawn fn [srv, log, wake, mut once] () {
		os.fd_read(wake.read_fd, 1) // blocks until SIGINT / SIGTERM
		// Stop accepting, let in-flight requests log, end the workers.
		if !srv.shutdown(2000) {
			close_app(log, mut once) // a held worker, or a backend that cannot end its own
		}
	}()

	println('Middleware demo on http://localhost:3000/  (access log -> ./access.log)')
	println('  GET /        public  -> 200')
	println('  GET /me      private -> 401 without "Authorization: Bearer tok-alice"')
	println('  GET /admin   admin   -> 403 for tok-alice, 200 for tok-root')
	srv.run()
	close_app(log, mut once)
}
