// The Windows server: run(), the accept loop and the shutdown of the IOCP
// backend — the counterpart of server_darwin.c.v. The calling thread accepts
// and hands every connection to one worker, round-robin; each worker thread
// serves its connections over its own completion port (process_iocp_worker,
// async_windows.c.v). A connection never leaves its worker, so its state needs
// no locks.
module server

import iocp
import os
import socket
import time
import sync.stdatomic
import core
import tls

// IOBackend selects the event loop a Server runs on Windows
// (ServerConfig.io_multiplexing): IOCP, the only one.
pub enum IOBackend {
	iocp = 0 // a blocking acceptor + one completion port per worker
}

#include <winsock2.h>
#include <windows.h>

// Accept-loop errno values that mean the LISTENER itself is gone (closed by
// shutdown()/test teardown), as opposed to a per-connection failure.
const wsaeintr = 10004 // WSAEINTR: blocking accept canceled
const wsaeinval = 10022 // WSAEINVAL: socket no longer listening
const wsaenotsock = 10038 // WSAENOTSOCK: listener handle already closed

// win_accept_loop blocks in accept() on the main thread and distributes new
// connections round-robin to the worker ports: associate the socket with the
// worker's IOCP, then hand the fd over as a message — the worker allocates
// all per-connection state itself, so nothing is shared.
fn win_accept_loop(socket_fd int, ports []voidptr, limits core.Limits, active_conns &core.Counter, draining &core.Counter) {
	mut next := 0
	// Asked before every accept(): once Server.shutdown has closed the listener,
	// another one of the process may get its number.
	for stdatomic.load_i64(&draining.n) == 0 {
		client_fd := socket.accept_client(socket_fd)
		if client_fd < 0 {
			err := C.WSAGetLastError()
			if err == wsaenotsock || err == wsaeintr || err == wsaeinval {
				break // the listener is gone
			}
			// Transient per-connection failure (e.g. WSAECONNRESET on a
			// half-open connection): keep accepting, but never spin hot.
			time.sleep(10 * time.millisecond)
			continue
		}
		// Enforce max_connections: refuse (close immediately) once at the cap.
		if limits.max_connections > 0
			&& stdatomic.load_i64(&active_conns.n) >= i64(limits.max_connections) {
			socket.close_socket(client_fd)
			continue
		}
		// Disable Nagle so small responses are not delayed.
		socket.set_tcp_nodelay(client_fd)
		port := ports[next]
		next = (next + 1) % ports.len
		if !iocp.associate(port, client_fd, u64(client_fd)) {
			eprintln('[iocp] failed to associate accepted socket: WSA ${C.WSAGetLastError()}')
			socket.close_socket(client_fd)
			continue
		}
		// Registered successfully — count it (released at close).
		stdatomic.add_i64(&active_conns.n, 1)
		if !iocp.post(port, u64(client_fd)) {
			stdatomic.add_i64(&active_conns.n, -1)
			socket.close_socket(client_fd)
		}
	}
}

// maybe_pin_worker pins the calling worker thread to `cpu` when VANILLA_PIN_CPUS
// is set, as on Linux: off by default, and a failure is no error, the thread
// then runs anywhere.
fn maybe_pin_worker(cpu int) {
	if cpu < 64 && os.getenv('VANILLA_PIN_CPUS') != '' {
		iocp.pin_thread(cpu)
	}
}

// run_iocp_backend is the Windows backend behind Server.run (call that
// instead): the calling thread accepts and hands each connection round-robin
// to one completion port per worker thread (threads.len). It prints the
// listening line and calls after_server_start, then blocks until
// Server.shutdown closes the listener, and returns once that call has drained
// what was in flight and the workers are joined. exit(1) when a completion
// port cannot be created.
pub fn run_iocp_backend(srv Server, mut threads []thread) {
	if srv.socket_fd < 0 {
		return
	}
	iocp.init_thread()
	// One IOCP port per worker (concurrency 1: a single thread services each),
	// mirroring the epoll backend's one-epoll-per-worker fan-out.
	n_workers := threads.len
	mut ports := []voidptr{len: n_workers, init: unsafe { nil }}
	for i in 0 .. n_workers {
		ports[i] = iocp.create_iocp(1) or {
			eprintln('[iocp] ${err}')
			for j in 0 .. i {
				iocp.close_handle(ports[j])
			}
			socket.close_socket(srv.socket_fd)
			exit(1)
		}
	}
	// workers is the run-thread-OWNED copy of the spawn handles. The shutdown
	// epilogue below must join from THIS array, never from `threads`: callers
	// commonly spawn run() with a stack-allocated Server (the tests do), and
	// once shutdown() returns they may unwind — `threads` points into that
	// possibly-dead struct, while `workers` lives in this frame for as long as
	// the epilogue needs it.
	mut workers := []thread{len: n_workers, cap: n_workers}
	for i in 0 .. n_workers {
		counter := srv.inflight[i] // this worker's own in-flight counter
		mbox := if i < srv.mailboxes.len { srv.mailboxes[i] } else { unsafe { nil } }
		t := spawn process_iocp_worker(i, ports[i], srv.handler, srv.make_state,
			srv.on_worker_start, srv.limits, counter, srv.active_conns, srv.tls_config, mbox,
			srv.push_watermark, srv.on_worker_stop, srv.life)
		threads[i] = t // caller-visible handle (same contract as the other backends)
		workers[i] = t
	}
	if srv.tls_config != unsafe { nil } && n_workers > 1 && !tls.parallel_crypto() {
		// Correct either way (the shim serializes calls into Mbed TLS), but the
		// workers take turns in the crypto library: say how to lift that.
		eprintln('[tls] Mbed TLS was built without MBEDTLS_THREADING_C: the ${n_workers} TLS workers take turns in the crypto library (handshakes and record crypto). Build Mbed TLS with MBEDTLS_THREADING_C to run it in parallel.')
	}
	scheme := if srv.tls_config != unsafe { nil } { 'https' } else { 'http' }
	println('listening on ${scheme}://localhost:${srv.port}/ (IOCP)')
	// Server is accepting (listeners bound, workers spawned); fire the one-shot
	// lifecycle hook on this (main) thread right before we block in the accept
	// loop. Same contract as the epoll/io_uring/kqueue backends.
	if srv.after_server_start != unsafe { nil } {
		srv.after_server_start()
	}
	win_accept_loop(srv.socket_fd, ports, srv.limits, srv.active_conns, srv.draining)
	// The accept loop only returns when the listener is gone. After
	// Server.drain, the workers go on until Server.shutdown ends them
	// (life_ending): requests that are parked still get their answer. After a
	// test teardown (the listener closed with no drain) there is nothing to
	// wait for.
	for stdatomic.load_i64(&srv.draining.n) != 0
		&& stdatomic.load_i64(&srv.life.n) == life_serving {
		time.sleep(time.millisecond)
	}
	// End every worker (win_key_exit), join them, and release the ports — so a
	// process that starts and stops servers in-process (the test binaries do)
	// leaks neither threads nor port handles. The message is the last on its
	// port. After Server.shutdown a worker serves nothing more of what is before
	// it; after a teardown it still does (the port is FIFO).
	for i in 0 .. n_workers {
		iocp.post(ports[i], win_key_exit)
	}
	for i in 0 .. n_workers {
		workers[i].wait()
	}
	// With posts on, a port stays open for good: a ConnHandle may outlive the
	// server, and a late post_wake would otherwise wake whatever has its port's
	// number by then.
	if srv.push_mailbox_on() {
		return
	}
	for i in 0 .. n_workers {
		iocp.close_handle(ports[i])
	}
}

// push_mailbox_on reports whether the server's workers take posts
// (ServerConfig.push_mailbox_slots).
fn (srv &Server) push_mailbox_on() bool {
	return srv.mailboxes.len > 0 && unsafe { &WinMailbox(srv.mailboxes[0]) }.slots.len > 0
}

// run_selected_backend dispatches to the configured Windows backend. Defined
// per OS so the all-platform facade (server.c.v) needs no
// platform-specific backend import. Blocks in the accept loop.
fn run_selected_backend(srv Server, mut threads []thread) {
	match srv.io_multiplexing {
		.iocp {
			run_iocp_backend(srv, mut threads)
		}
	}
}

// run starts the IOCP workers and accepts on the calling thread: it prints
// the listening line, calls after_server_start, then blocks until shutdown()
// has ended the workers, or returns at once when drain() or shutdown() came
// first. exit(1) when a completion port cannot be created.
pub fn (mut srv Server) run() {
	mut life := srv.life // srv may be gone at the end (see run_iocp_backend)
	stdatomic.store_i64(&life.n, life_serving)
	// Looked at after that store, while shutdown() sets draining and then looks
	// at life: one of the two sees the other.
	if stdatomic.load_i64(&srv.draining.n) == 0 {
		run_selected_backend(srv, mut srv.threads)
	}
	stdatomic.store_i64(&life.n, life_ended)
}

// ends_workers reports whether shutdown() can end the workers of `_backend`.
fn ends_workers(_backend IOBackend) bool {
	return true
}

// end_workers has nothing to add: run_iocp_backend looks at Server.life.
fn (s Server) end_workers() {}

// never_ran has nothing to do: run() makes the ports.
fn (s Server) never_ran() {}
