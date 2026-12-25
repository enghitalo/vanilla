// Darwin (macOS)-specific HTTP server implementation using kqueue

module server

import kqueue
import socket
import core
import time
import tls
import sync.stdatomic

#include <unistd.h>
#include <fcntl.h>

// IOBackend selects the event loop a Server runs on macOS
// (ServerConfig.io_multiplexing): kqueue, the only one.
pub enum IOBackend {
	kqueue = 0 // an acceptor + one kqueue per worker
}

fn C.perror(s &char)
fn C.close(fd int) int
fn C.open(path &char, flags int) int
fn C.pause() int

// handle_accept_loop is the accept thread: it takes every pending connection
// when the listener is readable and hands each one, round-robin, to a
// worker's kqueue. Limits.max_connections is enforced here (a connection over
// the cap is closed unanswered), and a connection is counted in active_conns
// before its worker can see it, so the worker's close can never run ahead of
// the count. Returns only when waiting on main_kq fails.
fn handle_accept_loop(socket_fd int, main_kq int, worker_kqs []int, limits Limits, active_conns &core.Counter) {
	// With a read or an idle timeout on, a connection is registered with a
	// birth event (kqueue.add_conn_to_kqueue): its worker starts the deadline
	// at accept, for a client that never sends a byte too. Decided once.
	birth := limits.read_timeout_ms > 0 || limits.idle_ms() > 0
	mut worker_idx := 0
	mut next_log := u64(0) // rate limit of the accept-pause notice
	mut events := [1]C.kevent{}

	for {
		// A listener that Server.shutdown() shut down and closed reports
		// nothing here (the close takes it out of this kqueue), so the thread
		// then blocks for good.
		if kqueue.wait_kqueue(main_kq, &events[0], 1, -1) < 0 {
			if C.errno == C.EINTR {
				continue
			}
			C.perror(c'kevent accept')
			return
		}
		for {
			// Non-blocking fd + SO_NOSIGPIPE (no MSG_NOSIGNAL on macOS).
			client_fd := socket.accept_client(socket_fd)
			if client_fd < 0 {
				err := C.errno
				if err == C.EINTR || err == C.ECONNABORTED {
					continue // that one connection, or a signal: take the next
				}
				if err == C.EAGAIN || err == C.EWOULDBLOCK {
					break // the backlog is empty
				}
				if socket.listener_gone(err) {
					// Closed while this burst ran (Server.shutdown closes it
					// from another thread): the number is free, or already
					// names another file. Stop.
					stop_accepting(main_kq)
				}
				// Out of fds, socket buffers or memory (socket.accept_starved),
				// or an error accept() should not return: pause before the
				// next try.
				if socket.accept_starved(err) {
					next_log = socket.note_accept_pause(err, next_log)
				} else {
					C.perror(c'accept')
				}
				time.sleep(socket.accept_pause)
				// Out of fds, macOS closes the connection accept() had no fd
				// for, where Linux keeps it queued: every failed try costs a
				// waiting client. So no accept() until an fd can be had, and
				// the clients in the backlog wait there, as on Linux. The
				// probe opens a file of its own: the listener is not touched,
				// since Server.shutdown() may close it meanwhile.
				for err == C.EMFILE || err == C.ENFILE {
					spare := C.open(c'/dev/null', C.O_RDONLY)
					if spare >= 0 {
						C.close(spare)
						break
					}
					if C.errno != C.EMFILE && C.errno != C.ENFILE {
						break
					}
					next_log = socket.note_accept_pause(err, next_log)
					time.sleep(socket.accept_pause)
				}
				break
			}
			// Enforce max_connections: refuse (close immediately) once at the cap.
			if limits.max_connections > 0
				&& stdatomic.load_i64(&active_conns.n) >= i64(limits.max_connections) {
				socket.close_socket(client_fd)
				continue
			}
			// Disable Nagle so small responses are not delayed (parity with Linux).
			socket.set_tcp_nodelay(client_fd)

			target_kq := worker_kqs[worker_idx]
			worker_idx = (worker_idx + 1) % worker_kqs.len

			// Count BEFORE registering: once the fd is in the worker's kqueue
			// that worker may serve and close it (decrementing) at any moment.
			stdatomic.add_i64(&active_conns.n, 1)
			if kqueue.add_conn_to_kqueue(target_kq, client_fd, birth) < 0 {
				// Nothing was registered: the connection is still this thread's.
				stdatomic.add_i64(&active_conns.n, -1)
				socket.close_socket(client_fd)
			}
		}
	}
}

// stop_accepting ends the accept loop once the listener is gone. run() still
// blocks: the workers cannot be ended here yet, so the documented way out is
// exit() from the thread whose Server.shutdown() gave false, and run()
// returning on the main thread would end the process before the drain. So it
// closes the acceptor's kqueue and parks the thread, with no wake-ups.
@[noreturn]
fn stop_accepting(main_kq int) {
	C.close(main_kq)
	for {
		C.pause()
	}
}

// run_kqueue_backend is the macOS backend behind Server.run (call that
// instead): the calling thread accepts and hands each connection round-robin
// to one kqueue per worker thread (threads.len). Each worker calls
// on_worker_start once, on its own thread, before it serves. It prints the
// listening line and calls after_server_start, then blocks for good: after Server.shutdown
// the acceptor parks. It returns only if waiting on the acceptor's kqueue
// fails; exit(1), after perror, when a kqueue cannot be created or the
// listener cannot be registered. With tls_config (nil for plain HTTP) the
// workers serve HTTPS.
pub fn run_kqueue_backend(socket_fd int, handler core.Handler, make_state fn () voidptr, on_worker_start core.WorkerStartFn, after_server_start core.AfterStartFn, port int, limits Limits, inflight []&core.Counter, active_conns &core.Counter, tls_config &tls.Config, mailboxes []voidptr, push_watermark int, mut threads []thread) {
	// create_kqueue_fd and add_fd_to_kqueue report their own failure (perror).
	main_kq := kqueue.create_kqueue_fd()
	if main_kq < 0 {
		socket.close_socket(socket_fd)
		exit(1)
	}
	if kqueue.add_fd_to_kqueue(main_kq, socket_fd, kqueue.evfilt_read) < 0 {
		C.close(main_kq)
		socket.close_socket(socket_fd)
		exit(1)
	}

	// Worker count = the thread array new_server sized from config.workers.
	n_workers := threads.len
	mut worker_kqs := []int{len: n_workers}

	for i in 0 .. n_workers {
		kq := kqueue.create_kqueue_fd()
		if kq < 0 {
			for j in 0 .. i {
				C.close(worker_kqs[j])
			}
			C.close(main_kq)
			socket.close_socket(socket_fd)
			exit(1)
		}
		worker_kqs[i] = kq

		// One worker loop for every handler: it owns its connections' state and
		// a watch registry, and resumes parked requests when a watched fd fires
		// (see async_darwin.c.v); a handler that never suspends just appends
		// and returns .done.
		// Its push mailbox (mailbox_darwin.c.v); none for a Server that was
		// not built by new_server.
		mbox := if i < mailboxes.len { mailboxes[i] } else { unsafe { nil } }
		threads[i] = spawn process_kqueue_worker(kq, handler, make_state, on_worker_start,
			limits, inflight[i], active_conns, tls_config, mbox, push_watermark)
	}

	if tls_config != unsafe { nil } && n_workers > 1 && !tls.parallel_crypto() {
		// Correct either way (the shim serializes calls into Mbed TLS), but the
		// workers take turns in the crypto library: say how to lift that.
		eprintln('[tls] Mbed TLS was built without MBEDTLS_THREADING_C: the ${n_workers} TLS workers take turns in the crypto library (handshakes and record crypto). Build Mbed TLS with MBEDTLS_THREADING_C and MBEDTLS_THREADING_PTHREAD to run it in parallel.')
	}
	scheme := if tls_config != unsafe { nil } { 'https' } else { 'http' }
	println('listening on ${scheme}://localhost:${port}/ (kqueue)')
	// Server is accepting (listener + worker kqueues up); fire the one-shot
	// lifecycle hook on this (main) thread right before we block in the accept loop.
	if after_server_start != unsafe { nil } {
		after_server_start()
	}
	handle_accept_loop(socket_fd, main_kq, worker_kqs, limits, active_conns)
}

// run_selected_backend dispatches to the configured macOS backend. Defined per
// OS so the all-platform facade (server.c.v) needs no platform-specific
// backend import. Blocks in the accept loop.
fn run_selected_backend(srv Server, mut threads []thread) {
	match srv.io_multiplexing {
		.kqueue {
			run_kqueue_backend(srv.socket_fd, srv.handler, srv.make_state, srv.on_worker_start,
				srv.after_server_start, srv.port, srv.limits, srv.inflight, srv.active_conns,
				srv.tls_config, srv.mailboxes, srv.push_watermark, mut threads)
		}
	}
}

// run starts the kqueue workers and serves on the calling thread: it prints
// the listening line, calls after_server_start, then accepts, and never
// returns: shutdown() gives false here, so end the process with exit() then
// (see Server.shutdown). It ends the process itself, with exit(1) after
// reporting why, when a kqueue cannot be created.
pub fn (mut srv Server) run() {
	run_selected_backend(srv, mut srv.threads)
}

// ends_workers reports whether shutdown() can end the workers of `_backend`:
// not yet on kqueue.
fn ends_workers(_backend IOBackend) bool {
	return false
}

// end_workers is never called here (ends_workers).
fn (s Server) end_workers() {}

// never_ran is never called here either.
fn (s Server) never_ran() {}
