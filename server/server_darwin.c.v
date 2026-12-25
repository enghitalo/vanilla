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

// handle_accept_loop is the accept thread: it takes every pending connection
// when the listener is readable and hands each one, round-robin, to a
// worker's kqueue. Limits.max_connections is enforced here (a connection over
// the cap is closed unanswered), and a connection is counted in active_conns
// before its worker can see it, so the worker's close can never run ahead of
// the count. Returns when Server.drain() says so (draining; kq_signal_stop
// wakes it), when the listener is gone, or when waiting on main_kq fails: the
// highest number a connection had, -1 for none.
fn handle_accept_loop(socket_fd int, main_kq int, worker_kqs []int, limits Limits, active_conns &core.Counter, draining &core.Counter) int {
	// With a read or an idle timeout on, a connection is registered with a
	// birth event (kqueue.add_conn_to_kqueue): its worker starts the deadline
	// at accept, for a client that never sends a byte too. Decided once.
	birth := limits.read_timeout_ms > 0 || limits.idle_ms() > 0
	mut worker_idx := 0
	mut next_log := u64(0) // rate limit of the accept-pause notice
	mut last_fd := -1
	mut events := [1]C.kevent{}

	// shutdown(2) does nothing to a listener here: until this thread closes it,
	// it goes on taking connections. So the flag is looked at before each.
	for stdatomic.load_i64(&draining.n) == 0 {
		if kqueue.wait_kqueue(main_kq, &events[0], 1, -1) < 0 {
			if C.errno == C.EINTR {
				continue
			}
			C.perror(c'kevent accept')
			return last_fd
		}
		for stdatomic.load_i64(&draining.n) == 0 {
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
					// Closed behind the server's back while this burst ran: the
					// number is free, or already names another file. (With no
					// burst running that goes unnoticed: the close takes the
					// listener out of this kqueue, which reports nothing.)
					return last_fd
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
				// probe opens a file of its own.
				for (err == C.EMFILE || err == C.ENFILE) && stdatomic.load_i64(&draining.n) == 0 {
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
			if client_fd > last_fd {
				last_fd = client_fd
			}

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
	return last_fd
}

// run_kqueue_backend is the macOS backend behind Server.run (call that
// instead): the calling thread accepts and hands each connection round-robin
// to one kqueue per worker thread (threads.len). Each worker calls
// on_worker_start once, on its own thread, before it serves. It prints the
// listening line and calls after_server_start, then blocks: once drain() has
// it stop accepting, or the listener is lost, it gives the listener back, and
// after Server.shutdown it joins the workers (each runs on_worker_stop) and
// returns; at once when drain() came first. exit(1), after perror, when a
// kqueue cannot be created or the listener cannot be registered.
pub fn run_kqueue_backend(srv Server, mut threads []thread) {
	mut life := srv.life // srv may be gone at the end, once shutdown() has returned
	if !srv.listeners.hold() {
		return
	}
	main_kq := new_stoppable_kqueue()
	// A drain() that came before this wakes nobody: handle_accept_loop looks at
	// `draining` after it, while drain() sets that and then looks here.
	stdatomic.store_i64(&srv.drain_fd.n, main_kq + 1) // 0 is a fd, and no fd yet
	if kqueue.add_fd_to_kqueue(main_kq, srv.socket_fd, kqueue.evfilt_read) < 0 {
		exit(1)
	}
	stdatomic.store_i64(&life.n, life_serving)

	// Worker count = the thread array new_server sized from config.workers.
	n_workers := threads.len
	mut worker_kqs := []int{len: n_workers}
	// This thread's own copy of the handles: `threads` may point into a Server
	// that is gone once shutdown() has returned.
	mut workers := []thread{len: n_workers, cap: n_workers}
	for i in 0 .. n_workers {
		worker_kqs[i] = new_stoppable_kqueue()
	}
	for i in 0 .. n_workers {
		// One worker loop for every handler: it owns its connections' state and
		// a watch registry, and resumes parked requests when a watched fd fires
		// (see async_darwin.c.v); a handler that never suspends just appends
		// and returns .done.
		// Its push mailbox (mailbox_darwin.c.v); none for a Server that was
		// not built by new_server.
		mbox := if i < srv.mailboxes.len { srv.mailboxes[i] } else { unsafe { nil } }
		t := spawn process_kqueue_worker(worker_kqs[i], srv.handler, srv.make_state,
			srv.on_worker_start, srv.limits, srv.inflight[i], srv.active_conns, srv.tls_config, mbox,
			srv.push_watermark, srv.on_worker_stop,
			if srv.unix_socket_path == '' { srv.port } else { 0 }, life)
		threads[i] = t
		workers[i] = t
	}

	if srv.tls_config != unsafe { nil } && n_workers > 1 && !tls.parallel_crypto() {
		// Correct either way (the shim serializes calls into Mbed TLS), but the
		// workers take turns in the crypto library: say how to lift that.
		eprintln('[tls] Mbed TLS was built without MBEDTLS_THREADING_C: the ${n_workers} TLS workers take turns in the crypto library (handshakes and record crypto). Build Mbed TLS with MBEDTLS_THREADING_C and MBEDTLS_THREADING_PTHREAD to run it in parallel.')
	}
	scheme := if srv.tls_config != unsafe { nil } { 'https' } else { 'http' }
	println('listening on ${scheme}://localhost:${srv.port}/ (kqueue)')
	// Server is accepting (listener + worker kqueues up); fire the one-shot
	// lifecycle hook on this (main) thread right before we block in the accept loop.
	if srv.after_server_start != unsafe { nil } {
		srv.after_server_start()
	}
	last_fd := handle_accept_loop(srv.socket_fd, main_kq, worker_kqs, srv.limits, srv.active_conns,
		srv.draining)
	srv.listeners.release()
	listener_lost(unsafe { &srv })
	// After Server.drain the workers go on until Server.shutdown ends them.
	mut event := C.kevent{}
	for stdatomic.load_i64(&life.n) == life_serving {
		if kqueue.wait_kqueue(main_kq, &event, 1, -1) < 0 {
			time.sleep(time.millisecond)
		}
	}
	for kq in worker_kqs {
		kqueue.trigger_user_event(kq, kq_stop_ident, kq_stop_udata)
	}
	for w in workers {
		w.wait()
	}
	close_unseen(worker_kqs, last_fd, srv.active_conns)
	// shutdown() drains first, but maybe on another thread than the one that
	// ended the workers: it triggers main_kq, then has the listener closed.
	for !srv.listeners.released() {
		time.sleep(100 * time.microsecond)
	}
	for kq in worker_kqs {
		C.close(kq)
	}
	C.close(main_kq)
	stdatomic.store_i64(&life.n, life_ended)
}

// run_selected_backend dispatches to the configured macOS backend. Defined per
// OS so the all-platform facade (server.c.v) needs no platform-specific
// backend import. Blocks in the accept loop.
fn run_selected_backend(srv Server, mut threads []thread) {
	match srv.io_multiplexing {
		.kqueue {
			run_kqueue_backend(srv, mut threads)
		}
	}
}

// run starts the kqueue workers and serves on the calling thread: it prints
// the listening line, calls after_server_start, then accepts. It returns once
// shutdown() has ended the workers, or at once when drain() or shutdown() came
// first. It also returns, the workers ended as by shutdown(0) and a line on
// stderr, when the listener is found dead with neither (only while connections
// are being accepted: otherwise a close(2) of its number goes unnoticed). It
// ends the process itself, with exit(1) after reporting why, when a kqueue
// cannot be created.
pub fn (mut srv Server) run() {
	run_selected_backend(srv, mut srv.threads)
}

// end_workers wakes the thread in run(), which looks at Server.life and ends
// them.
fn (s Server) end_workers() {
	kq_signal_stop(s.drain_fd)
}

// never_ran has nothing to do: run() makes the kqueues.
fn (s Server) never_ran() {}
