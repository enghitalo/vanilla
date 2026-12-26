module server

import core
import server.backend_epoll
import socket
import sync.stdatomic

// IOBackend selects the event loop a Server runs on Linux
// (ServerConfig.io_multiplexing).
pub enum IOBackend {
	epoll    = 0 // the default: an acceptor + one epoll loop per worker; the only one with TLS, takeover and push
	io_uring = 1 // one shared-nothing ring + SO_REUSEPORT listener per worker; iou_backend_available() says if it can run
	// The pure-POSIX poll(2) portability floor (QNX/VxWorks tier). Compiled
	// on Linux ONLY under `-d vanilla_poll` (new_server rejects it otherwise)
	// so CI can exercise the RTOS reactor at zero cost to normal builds.
	poll = 2
}

// run_selected_backend dispatches to the configured Linux backend. Defined per
// OS (here, darwin, windows) so the all-platform facade (server.c.v) needs
// no platform-specific backend import. Blocks in the accept loop.
fn run_selected_backend(srv Server, mut threads []thread) {
	match srv.io_multiplexing {
		.epoll {
			run_epoll(srv, mut threads)
		}
		.io_uring {
			run_io_uring_backend(srv, mut threads)
		}
		.poll {
			// Implemented in run_poll_d_vanilla_poll.c.v; the notd twin stub
			// keeps this arm linkable when the flag is off (new_server already
			// rejected the config by then).
			run_poll_backend_impl(srv, mut threads)
		}
	}
}

// run starts the workers and serves on the calling thread, which it keeps:
// it prints the listening line, calls after_server_start, then accepts
// (epoll) or sleeps (io_uring, poll). It returns once shutdown() has ended the
// workers, or at once when drain() or shutdown() came first. It also returns, the
// workers ended as by shutdown(0) and a line on stderr, when the listener dies
// with neither (what goes unnoticed: a close(2) of its number on epoll and
// io_uring, and on io_uring a unix socket's shutdown(2)): the
// caller may exit and be started again. A failed epoll/eventfd/pipe setup or
// io_uring ring ends the process with exit(1).
pub fn (mut srv Server) run() {
	run_selected_backend(srv, mut srv.threads)
}

// run_epoll runs the epoll backend, and keeps for shutdown() what ends it.
fn run_epoll(srv Server, mut threads []thread) {
	// From here on only this thread closes the listener. A drain() that came
	// first closed it already: there is nothing to serve.
	if !srv.listeners.hold() {
		return
	}
	drain_fd := backend_epoll.new_stop_fd()
	stdatomic.store_i64(&srv.drain_fd.n, drain_fd + 1) // 0 is a fd, and no fd yet
	// Looked at after that store, while drain() sets `draining` and then looks
	// for the fd: one of the two writes it.
	if stdatomic.load_i64(&srv.draining.n) != 0 {
		iou_signal_drain(srv.drain_fd)
	}
	stop_fd := backend_epoll.new_stop_fd()
	stdatomic.store_i64(&srv.stop_fd.n, stop_fd)
	stdatomic.store_i64(&srv.life.n, life_serving)
	backend_epoll.run_epoll_backend(srv.socket_fd, srv.handler, srv.make_state, srv.on_worker_start,
		srv.after_server_start, srv.port, srv.limits, srv.inflight, srv.active_conns, srv.listeners,
		srv.tls_config, srv.mailboxes, srv.push_watermark, drain_fd, srv.stop_fd, srv.on_worker_stop, listener_lost, unsafe { &srv }, mut threads)
	// signal_stop was called, once, and every worker saw it.
	socket.close_socket(stop_fd)
	stdatomic.store_i64(&srv.drain_fd.n, 0)
	socket.close_socket(drain_fd)
	stdatomic.store_i64(&srv.life.n, life_ended)
}

// end_workers tells the workers to end (life has just left life_serving).
fn (s Server) end_workers() {
	if s.io_multiplexing == .poll {
		end_poll_workers_impl(s.stop_fd)
		return
	}
	backend_epoll.signal_stop(s.stop_fd)
}

// never_ran closes what new_server opened for the workers of a server that
// will have none.
fn (s Server) never_ran() {
	backend_epoll.discard_mailboxes(s.mailboxes)
}

// new_push_mailboxes builds one push mailbox per epoll or io_uring worker, with a ring of
// ServerConfig.push_mailbox_slots (none for 0: only the shutdown signal),
// vanilla#230.
fn new_push_mailboxes(workers int, slots int) []voidptr {
	mut out := []voidptr{cap: workers}
	for _ in 0 .. workers {
		out << backend_epoll.new_mailbox(slots)
	}
	return out
}

// signal_push_shutdown tells every epoll or io_uring worker to deliver .shutdown to its
// subscribed connections; each armed one (posts on, or something subscribed
// there) holds one count of its in-flight counter until it has.
fn signal_push_shutdown(mailboxes []voidptr, inflight []&core.Counter) {
	for i, m in mailboxes {
		if i < inflight.len {
			backend_epoll.mailbox_signal_shutdown(m, inflight[i])
		}
	}
}

fn push_stats_linux(mailboxes []voidptr) PushStats {
	mut posted, mut full, mut delivered, mut stale := u64(0), u64(0), u64(0), u64(0)
	for m in mailboxes {
		p, f, d, st := backend_epoll.mailbox_counters(m)
		posted += p
		full += f
		delivered += d
		stale += st
	}
	return PushStats{
		posted:    posted
		full:      full
		delivered: delivered
		stale:     stale
	}
}
