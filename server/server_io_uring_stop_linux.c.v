module server

// How an io_uring server stops accepting (Server.drain()) and ends
// (Server.shutdown()).
//
// Only the thread that owns a ring may post to it, so the caller cannot end an
// accept or a wait: it writes an eventfd that every worker polls (op_wake), one
// for each of the two. Nobody reads them before the workers have ended, so a
// worker that polls late is told at once.
//
// The workers hold the listeners together (socket.Listeners.hold): each ends its
// own accept, and the last one to do so closes them, so none of their numbers
// is freed while an accept may still be posted with it (#433).
//
// A worker ends on its own thread. The kernel may write to the buffer of a
// posted recv, and an armed poll holds its file open, until their completions
// have come: iou_end_worker cancels everything, takes those completions, and
// only then closes and frees. Of the application, the wake fns that are due a
// .shutdown run before, their .closed after, and on_worker_stop last.
import core
import io_uring
import server.backend_epoll
import socket
import sync.stdatomic
import time

fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.getsockname(fd int, addr voidptr, addrlen &u32) int

// IouLife is what the workers of one server, and the thread in run(), share to
// stop and to end.
@[heap]
struct IouLife {
	server      &Server = unsafe { nil }
	drain_fd    int               // the eventfd that Server.drain() writes
	stop_fd     int               // the eventfd that Server.shutdown() writes
	stop        &core.Counter     // Server.stop_fd: < 0 once the workers have to end
	drain       &core.Counter     // Server.draining: != 0 once they have to stop accepting
	listeners   &socket.Listeners // Server.listeners
	listen_name [128]u8           // the listeners' local address, or what of it tells their clients (accepted)
	listen_len  u32
mut:
	accepting core.Counter // the workers that may still accept
}

@[inline]
fn (l &IouLife) draining() bool {
	return stdatomic.load_i64(&l.drain.n) != 0
}

// accepted reports whether fd is a client of this server's (a connected stream
// socket with the listeners' local address), or is not open: nothing of a
// watch's to close. An application's own socket may have the port too: a UDP
// one, or another listener.
fn (l &IouLife) accepted(fd int) bool {
	mut name := [128]u8{}
	mut len := u32(128)
	if C.getsockname(fd, voidptr(&name[0]), &len) != 0 {
		return C.errno == C.EBADF
	}
	if (len != l.listen_len && l.listen_len != 4)
		|| unsafe { C.memcmp(&name[0], &l.listen_name[0], l.listen_len) } != 0 {
		return false
	}
	mut kind := i32(C.SOCK_STREAM) // as is if fd was closed just now
	mut listening := i32(0)
	mut n := u32(4)
	C.getsockopt(fd, C.SOL_SOCKET, C.SO_TYPE, &kind, &n)
	n = 4
	C.getsockopt(fd, C.SOL_SOCKET, C.SO_ACCEPTCONN, &listening, &n)
	return kind == C.SOCK_STREAM && listening == 0
}

// iou_begin takes the listeners for the workers, and makes the eventfds that
// stop them. None when drain() or shutdown() came first: nothing to serve.
fn iou_begin(srv &Server, workers int) ?&IouLife {
	// Known to drain() before the listeners are held: from then on it relies on
	// the workers.
	drain_fd := backend_epoll.new_stop_fd()
	stdatomic.store_i64(&srv.drain_fd.n, drain_fd + 1) // 0 is a fd, and no fd yet
	if !srv.listeners.hold() {
		socket.close_socket(drain_fd)
		return none
	}
	stop_fd := backend_epoll.new_stop_fd()
	mut name := [128]u8{} // sizeof(struct sockaddr_storage)
	mut len := u32(128)
	C.getsockname(srv.socket_fd, voidptr(&name[0]), &len)
	if srv.unix_socket_path == '' {
		len = 4 // the family and the port: a client's address is not 0.0.0.0
	}
	life := &IouLife{
		server:      unsafe { srv }
		listen_name: name
		listen_len:  len
		drain_fd:    drain_fd
		stop_fd:     stop_fd
		stop:        srv.stop_fd
		drain:       srv.draining
		listeners:   srv.listeners
		accepting:   core.Counter{
			n: workers
		}
	}
	stdatomic.store_i64(&srv.stop_fd.n, stop_fd)
	stdatomic.store_i64(&srv.life.n, life_serving)
	return life
}

// iou_signal_drain wakes the workers for their part of drain(), or epoll's
// accept thread. If there is no fd, run() was not called yet, or is over: one
// that comes later looks at `draining`.
fn iou_signal_drain(drain_fd &core.Counter) {
	fd := int(stdatomic.load_i64(&drain_fd.n)) - 1
	if fd >= 0 {
		one := u64(1)
		C.vanilla_write(fd, &one, 8)
	}
}

// iou_end is the last part of run(), on its thread: it waits for
// Server.shutdown(), then for each worker, and closes what they shared.
fn iou_end(srv Server, life &IouLife, workers []thread) {
	mut taken := u64(0)
	for C.vanilla_read(life.stop_fd, &taken, 8) < 0 {
		// interrupted (a GC signal): read again
	}
	for w in workers {
		w.wait()
	}
	// shutdown() drains first, but maybe on another thread than the one that
	// ended the workers: it writes drain_fd, then has the listeners closed.
	for !srv.listeners.released() {
		time.sleep(100 * time.microsecond)
	}
	socket.close_socket(life.drain_fd)
	socket.close_socket(life.stop_fd)
	unsafe { free(life) }
	stdatomic.store_i64(&srv.life.n, life_ended)
}

// iou_arm_wakes polls the two eventfds, for the life of the worker.
fn (mut env IouEnv) iou_arm_wakes() {
	ring := &env.worker.ring
	for fd in [env.life.drain_fd, env.life.stop_fd]! {
		if !io_uring.prepare_wake(ring, fd) {
			io_uring.submit(ring)
			io_uring.prepare_wake(ring, fd)
		}
	}
}

// iou_stop_accepting ends this worker's accepts. An armed one is cancelled, and
// its last completion gets back here: until then it holds the listener, whose
// close would refuse no one.
@[noinline]
fn (mut env IouEnv) iou_stop_accepting() {
	if env.worker.accept_armed {
		if !io_uring.prepare_accept_cancel(&env.worker.ring) {
			io_uring.submit(&env.worker.ring)
			io_uring.prepare_accept_cancel(&env.worker.ring)
		}
		return
	}
	if env.accept_over {
		return
	}
	env.accept_over = true
	if stdatomic.add_i64(&env.life.accepting.n, -1) == 0 {
		env.life.listeners.release()
	}
}

// IouEnding counts what a worker that ends still has in its ring.
struct IouEnding {
mut:
	transfers int // recvs and sends that are posted
	polls     int // armed polls, of watches and for hangups
	idle      int // waits in a row that no completion ended
}

fn (e &IouEnding) over(w &io_uring.Worker) bool {
	return e.transfers <= 0 && e.polls <= 0 && !w.accept_armed
}

// iou_end_worker is a worker's last step, on its own thread: its connections
// are closed, whatever they were doing, and its request-owned and clientless
// watches; on_worker_stop runs; its ring and its memory go. A caller-owned fd
// (watch_fd_persistent) stays open: on_worker_stop closes it.
@[direct_array_access; manualfree]
fn iou_end_worker(mut env IouEnv, limits Limits, active_conns &core.Counter, on_worker_stop core.WorkerStopFn) {
	mut w := env.worker
	if env.mbox_fd >= 0 {
		// Whoever has not had .shutdown yet: its wake may be behind the stop.
		iou_deliver_shutdown(mut env, limits, active_conns)
		io_uring.submit(&w.ring) // the goodbyes
	}
	clean := env.iou_empty_ring()
	w.accept_armed = false
	env.iou_stop_accepting()

	if env.pushing {
		env.iou_cancel_all_waits()
	}

	// The sockets of connections, which a watch may be on too: closed once.
	mut is_conn := []bool{len: env.watches.len}
	for i in w.used_lo .. w.conns.len {
		if unsafe { w.conns[i].owner != nil } && w.conns[i].fd < is_conn.len {
			is_conn[w.conns[i].fd] = true
		}
	}
	for fd in 0 .. env.watches.len {
		// Not a number that the application closed under the watch, and that
		// another worker's client has now (#342).
		if env.watches[fd].active && !env.watches[fd].persistent && !is_conn[fd]
			&& !env.life.accepted(fd) {
			C.close(fd)
		}
	}
	for i in w.used_lo .. w.conns.len {
		if unsafe { w.conns[i].owner != nil } {
			w.conns[i].hangup_armed = false
			iou_release(w, mut w.conns[i], active_conns, limits.max_connections > 0)
		}
	}
	iou_notify_closed(mut env, limits, active_conns)
	if on_worker_stop != unsafe { nil } {
		on_worker_stop(env.state)
	}
	if env.mbox_fd >= 0 {
		env.mbox.retire()
	}
	// The requests that were cut are not in flight any more.
	stdatomic.store_i64(&w.inflight.n, 0)

	io_uring.queue_exit(&w.ring)
	iou_note_ring_closed()
	unsafe {
		is_conn.free()
		for i in 0 .. env.watches.len {
			env.watches[i].queue.free()
		}
		env.watches.free()
		env.pending_polls.free()
		env.stranded.free()
		env.scratch.free()
		env.late_shutdown.free()
		env.piled.free()
		env.flush_q.free()
		if clean {
			io_uring.pool_free(mut w)
			free(w)
		}
		free(env)
	}
}

// iou_empty_ring cancels what the worker has in its ring and takes the
// completions, none of which is acted on. It reports false if some did not
// come, half a second after the last one: the kernel may still write to a
// connection's buffer then.
@[direct_array_access]
fn (mut env IouEnv) iou_empty_ring() bool {
	mut w := env.worker
	ring := &w.ring
	mut left := IouEnding{}
	for p in env.pending_polls {
		if env.watches[p.fd].armed && env.watches[p.fd].tag == p.tag {
			env.watches[p.fd].armed = false // it never reached the ring
		}
	}
	// Counted before anything is taken from the ring.
	for i in w.used_lo .. w.conns.len {
		c := unsafe { &w.conns[i] }
		if unsafe { c.owner == nil } {
			continue
		}
		if c.hangup_armed {
			left.polls++
		}
		if c.takeover != unsafe { nil } {
			left.transfers += int(c.recv_armed) + int(c.out_buf.len > 0)
			C.shutdown(c.fd, C.SHUT_RDWR)
		} else if c.awaiting_fd < 0 || c.out_buf.len > 0 {
			left.transfers++
			C.shutdown(c.fd, C.SHUT_RDWR) // completes it (see iou_sweep_timeouts)
		}
	}
	for fd in 0 .. env.watches.len {
		if env.watches[fd].active && env.watches[fd].armed {
			left.polls++
		}
	}
	for w.accept_armed && !io_uring.prepare_accept_cancel(ring) {
		if !env.iou_take_completions(mut left) {
			return false
		}
	}
	for fd in 0 .. env.watches.len {
		for env.watches[fd].active && env.watches[fd].armed
			&& !io_uring.prepare_poll_remove(ring, fd, env.watches[fd].tag) {
			if !env.iou_take_completions(mut left) {
				return false
			}
		}
	}
	for i in w.used_lo .. w.conns.len {
		for unsafe { w.conns[i].owner != nil } && w.conns[i].hangup_armed
			&& !io_uring.prepare_hangup_remove(w, &w.conns[i]) {
			if !env.iou_take_completions(mut left) {
				return false
			}
		}
	}
	for !left.over(w) {
		if !env.iou_take_completions(mut left) {
			return false
		}
	}
	return true
}

// iou_take_completions submits what is queued, waits for completions and takes
// them. It reports false after five waits of a tenth of a second without any.
@[direct_array_access]
fn (mut env IouEnv) iou_take_completions(mut left IouEnding) bool {
	mut w := env.worker
	ts := io_uring.KernelTimespec{
		tv_nsec: 100_000_000
	}
	if !left.over(w) {
		io_uring.submit_and_wait_timeout(&w.ring, 1, &ts)
	}
	mut cqes := unsafe { [io_uring.drain_batch]&io_uring.Cqe{} }
	n := io_uring.peek_batch_cqe(&w.ring, &cqes[0], u32(io_uring.drain_batch))
	for i in 0 .. int(n) {
		cqe := cqes[i]
		more := cqe.flags & io_uring.ioring_cqe_f_more != 0 // its request is still armed
		match io_uring.decode_op_type(cqe.user_data) {
			io_uring.op_read, io_uring.op_write, io_uring.op_parked_write, io_uring.op_takeover_read {
				left.transfers--
			}
			io_uring.op_poll {
				if more {
					continue
				}
				fd := io_uring.decode_ext_fd(cqe.user_data)
				if fd < env.watches.len && env.watches[fd].active && env.watches[fd].armed
					&& env.watches[fd].tag == io_uring.decode_poll_tag(cqe.user_data) {
					env.watches[fd].armed = false
					left.polls--
					if cqe.res == -C.EBADF {
						env.watches[fd].active = false // closed before it was polled: not ours to close
					}
				}
			}
			io_uring.op_hangup {
				mut conn := io_uring.hangup_connection(w, cqe.user_data)
				if unsafe { conn != nil } && conn.hangup_armed && !more {
					conn.hangup_armed = false
					left.polls--
				}
			}
			io_uring.op_accept {
				if cqe.res >= 0 {
					C.close(cqe.res)
				}
				if !more {
					w.accept_armed = false
				}
			}
			else {}
		}
	}
	io_uring.cq_advance(&w.ring, n)
	left.idle = if n == 0 { left.idle + 1 } else { 0 }
	return left.idle < 5
}
