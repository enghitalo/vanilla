module server

// The ONLY file that imports backend_poll on Linux (issue #122 step 4).
// Imports cannot be conditional in V, so without this flag-suffix split the
// portability reactor would be compiled into every Linux build; with it, a
// plain build never sees backend_poll, and `-d vanilla_poll` swaps this in
// for the notd stub — the same mechanism as the tls _d_vanilla_tls pair.
import core
import poll
import server.backend_poll
import socket
import sync.stdatomic
import time

// run_poll_backend_impl runs the poll backend, and keeps for shutdown() what
// ends it.
fn run_poll_backend_impl(srv Server, mut threads []thread) {
	// From here on only the workers close the listener. A drain() that came
	// first closed it already: there is nothing to serve.
	if !socket.hold_listener(&srv.listener_state.n) {
		return
	}
	stop_fd, write_end := poll.wake_pipe()
	stdatomic.store_i64(&srv.stop_fd.n, write_end)
	stdatomic.store_i64(&srv.life.n, life_serving)
	backend_poll.run_poll_backend(srv.socket_fd, srv.listener_state, srv.handler, srv.make_state,
		srv.on_worker_stop, srv.after_server_start, srv.limits, srv.inflight, srv.active_conns,
		stop_fd, srv.stop_fd, listener_lost, unsafe { &srv }, mut threads)
	poll.take_wake(stop_fd)
	// shutdown() drains first, but maybe on another thread than the one that
	// ended the workers: that one closes the listener they gave back.
	for !socket.listener_released(&srv.listener_state.n) {
		time.sleep(100 * time.microsecond)
	}
	socket.close_socket(stop_fd)
	socket.close_socket(write_end)
	stdatomic.store_i64(&srv.life.n, life_ended)
}

// end_poll_workers_impl tells the workers to end.
fn end_poll_workers_impl(stop &core.Counter) {
	write_end := int(stdatomic.load_i64(&stop.n))
	stdatomic.store_i64(&stop.n, -1)
	poll.wake(write_end)
}
