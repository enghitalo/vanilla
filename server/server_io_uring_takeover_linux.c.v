module server

// Connection takeover on the io_uring worker (core.queue_takeover, vanilla#267):
// the twin of backend_epoll's serve_takeover_conn and drain_takeover.
//
// A taken-over connection reads and writes at the same time, which one that
// speaks HTTP/1.1 never does. Its recv (op_takeover_read) is posted all the time,
// also while it is parked: the bytes wait in read_buf, and the recv meets the FIN
// behind them. What its ConnHandler appends goes out as a parked request's
// output does, from a second buffer (server_io_uring_stream_linux.c.v). So it may
// have both in flight, and each ends it in turn: the slot is released by the
// completion that leaves none (iou_end_takeover, iou_cut).
//
// The kernel writes at read_buf.len while the ConnHandler runs over what came
// before, once a park ends: read_buf keeps its place until the recv completes,
// and read_head is where the bytes not consumed yet begin.
import core
import io_uring
import time

// call_conn_handler calls a ConnHandler read from a connection's state. Like
// call_handler and call_wake (callbacks.v), it takes the callback as a
// parameter so that V keeps the caller's EventLoop local on the stack
// (vlang/v#34103).
@[inline]
fn call_conn_handler(h core.ConnHandler, buf []u8, mut out []u8, fd int, takeover_state voidptr, state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	return h(buf, mut out, fd, takeover_state, state, mut event_loop)
}

// iou_take_takeover empties this thread's takeover slot after a handler or a
// continuation queued one (core.takeover_pending), and installs it when the
// step is .done. A connection is taken over once: what the continuation of a
// ConnHandler's park queued is dropped.
@[noinline]
fn iou_take_takeover(mut conn io_uring.Connection, step core.Step) {
	if qt := core.take_queued_takeover() {
		if step == .done && conn.takeover == unsafe { nil } {
			conn.takeover = qt.cont
			conn.takeover_state = qt.state
			conn.read_deadline = 0 // the request's: it is answered
		}
	}
}

// iou_drop_takeover empties the slot after a call that has no connection to
// hand over.
@[inline]
fn iou_drop_takeover() {
	if core.takeover_pending() {
		core.take_queued_takeover() or { return }
	}
}

// iou_serve_takeover goes on with a taken-over connection: it has just been
// taken over, has read something, or its park ended. What is buffered goes to
// the ConnHandler, what that appended goes out in one send, and the next recv is
// posted, unless the connection ends.
@[noinline]
fn iou_serve_takeover(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) {
	if conn.read_buf.len > conn.read_head && !iou_drain_takeover(mut env, mut conn, limits, active_conns) {
		return
	}
	if conn.response_buffer.len > 0 {
		iou_send_parked(mut env, mut conn, limits, active_conns)
		if conn.close_after_send {
			return // it was cut
		}
	}
	// Between messages there is no deadline: a quiet connection is not idle.
	if conn.read_buf.len == conn.read_head {
		conn.read_deadline = 0
	} else if limits.read_timeout_ms > 0 && conn.read_deadline == 0 {
		conn.read_deadline = time.sys_mono_now() + u64(limits.read_timeout_ms) * 1_000_000
	}
	iou_takeover_recv(mut env, mut conn, limits, active_conns)
}

// iou_takeover_recv posts the recv of a taken-over connection, if there is none.
// Two parked ones have none. One that waits on its own socket for room is not
// ended by a FIN: the client may still be reading. And one that has buffered as
// much as a request may be leaves the rest in the socket, and a poll tells of the
// FIN behind it, once the client could send that (iou_arm_hangup).
@[noinline]
fn iou_takeover_recv(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) {
	if conn.recv_armed || conn.awaiting_fd == conn.fd {
		return
	}
	if conn.read_head > 0 {
		leftover := conn.read_buf.len - conn.read_head
		unsafe {
			if leftover > 0 {
				C.vanilla_memmove(conn.read_buf.data, &u8(conn.read_buf.data) + conn.read_head,
					u64(leftover))
			}
			conn.read_buf.len = leftover
		}
		conn.read_head = 0
	}
	if conn.read_buf.len == conn.read_buf.cap {
		req_cap := if limits.max_request_bytes > 0 {
			limits.max_request_bytes
		} else {
			core.default_max_request_bytes
		}
		if conn.read_buf.cap >= req_cap {
			if conn.awaiting_fd >= 0 {
				if !conn.hangup_armed || conn.fin {
					iou_arm_hangup(env.worker, mut conn)
				}
				return
			}
			// A frame larger than a request may be can never complete.
			iou_cut(mut env, mut conn, limits, active_conns)
			return
		}
		room := req_cap - conn.read_buf.cap
		unsafe {
			conn.read_buf.grow_cap(if conn.read_buf.cap < room { conn.read_buf.cap } else { room })
		}
	}
	if !io_uring.prepare_takeover_recv(&env.worker.ring, mut conn) {
		iou_cut(mut env, mut conn, limits, active_conns)
	}
}

// iou_drain_takeover feeds the buffered bytes to the connection's ConnHandler
// until it consumes nothing (a partial frame) or they run out. It reports false
// if the connection parked, which is then all done, or ends.
//
// The bytes stay where they are (read_head), as a recv may be posted.
@[direct_array_access; manualfree]
fn iou_drain_takeover(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) bool {
	env.cur_conn = unsafe { &conn }
	mut event_loop := iou_event_loop(mut env, conn.fd, conn.conn_id)
	core.set_queue_buf_allowed(false)
	for conn.read_buf.len > conn.read_head {
		pending := conn.read_buf.len - conn.read_head
		event_loop.last_watched = -1
		mut consumed, step := call_conn_handler(conn.takeover, buf_view(conn.read_buf,
			conn.read_head, pending), mut conn.response_buffer, conn.fd, conn.takeover_state, env.state, mut
			event_loop)
		iou_drop_takeover()
		if step != .suspend && event_loop.last_watched >= 0 {
			// It watched, but did not park: see iou_drain_requests.
			env.iou_detach_rejected_watch(event_loop.last_watched, env.cur_conn)
		}
		if consumed > pending {
			consumed = pending
		}
		if consumed > 0 {
			conn.read_head += consumed
			// The deadline is that of the frame which is now whole: a partial one
			// behind it gets its own.
			conn.read_deadline = 0
		}
		match step {
			.done {
				if consumed == 0 {
					return true
				}
			}
			.suspend {
				if event_loop.last_watched < 0 {
					// Nothing would ever resume it: send what was appended, then close.
					iou_mark_response(mut conn)
					conn.close_after_send = true
					iou_end_takeover(mut env, mut conn, limits, active_conns)
					return false
				}
				iou_park(env.worker, mut conn, event_loop.last_watched, event_loop.timeout_ms)
				conn.read_deadline = 0
				if conn.response_buffer.len > 0 {
					iou_send_parked(mut env, mut conn, limits, active_conns)
					if conn.close_after_send {
						return false // it was cut
					}
				}
				iou_takeover_recv(mut env, mut conn, limits, active_conns)
				return false
			}
			.close {
				iou_mark_response(mut conn)
				conn.close_after_send = true
				iou_end_takeover(mut env, mut conn, limits, active_conns)
				return false
			}
		}

		// The answers of one burst do not pile up without a bound: they are sent,
		// or the client, which sends frames and does not read, is cut.
		if conn.response_buffer.len > core.max_pending_write_bytes {
			iou_send_parked(mut env, mut conn, limits, active_conns)
			if conn.close_after_send {
				return false
			}
		}
	}
	return true
}

// iou_takeover_eof ends a taken-over connection whose client ended its side. The
// client is gone: a protocol says goodbye in its own way before it closes. What
// was answered to the frames ahead of the FIN goes out. With more of it to come
// (wake_on_flush) the connection stays for that, and has no recv any more:
// iou_notify_flushed calls this again after each part, until none asks for
// another.
@[noinline]
fn iou_takeover_eof(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) {
	if conn.flush_asked {
		conn.eof = true
		conn.read_deadline = 0 // no rest of a frame is to come
		return
	}
	conn.close_after_send = true
	iou_end_takeover(mut env, mut conn, limits, active_conns)
}

// iou_close_taken ends a taken-over connection whose wake fn, or a continuation of
// a wait, returned .close. A park ends here: nothing would resume a closing
// connection.
@[noinline]
fn iou_close_taken(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) {
	if conn.awaiting_fd >= 0 {
		ext_fd := conn.awaiting_fd
		iou_unpark(env.worker, mut conn)
		env.iou_detach_rejected_watch(ext_fd, unsafe { &conn })
	}
	conn.close_after_send = true
	iou_end_takeover(mut env, mut conn, limits, active_conns)
}

// iou_end_takeover takes a connection that is over (close_after_send) a step
// further: what it owes goes out, then its recv ends, then it is closed. Each
// of the first two comes back here when it completes. While something goes out,
// what the client sends is read and dropped: one that writes all it has before
// it reads would otherwise wait for this end, and this end for it.
@[noinline]
fn iou_end_takeover(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) {
	if conn.streams.len > 0 {
		env.iou_end_waits(mut conn)
	}
	conn.read_deadline = 0
	if conn.out_buf.len == 0 && conn.response_buffer.len > 0 {
		iou_post_output(mut env, mut conn, limits)
	}
	if conn.out_buf.len > 0 {
		iou_count_output(env.worker, mut conn)
		if !conn.recv_armed && !conn.fin {
			conn.read_head = 0
			unsafe {
				conn.read_buf.len = 0
			}
			io_uring.prepare_takeover_recv(&env.worker.ring, mut conn) // or the write goes on without
		}
		return
	}
	if conn.recv_armed {
		C.shutdown(conn.fd, C.SHUT_RDWR) // all of it is in the socket, and goes out before the FIN
		return
	}
	iou_release_closing(env.worker, mut conn, active_conns, limits.max_connections > 0)
}

// handle_io_uring_takeover_read runs when the recv of a taken-over connection
// completes.
@[noinline]
fn handle_io_uring_takeover_read(cqe &io_uring.Cqe, mut env IouEnv, limits Limits, active_conns &core.Counter) {
	c_ptr := io_uring.decode_connection_ptr(cqe.user_data)
	if unsafe { c_ptr == nil } {
		return
	}
	mut conn := unsafe { &io_uring.Connection(c_ptr) }
	conn.recv_armed = false
	// In flight while its handler runs, as a request is: held until this
	// returns, by which time what it answered is counted by its send.
	iou_inflight_add(env.worker, 1)
	defer {
		iou_inflight_add(env.worker, -1)
	}
	if cqe.res < 0 {
		iou_cut(mut env, mut *conn, limits, active_conns)
		return
	}
	if cqe.res == 0 {
		conn.fin = true
		if conn.awaiting_fd == conn.fd {
			return // see iou_takeover_recv: the next recv says it again
		}
		if conn.awaiting_fd >= 0 {
			iou_client_left(mut env, mut *conn, false, limits, active_conns)
			return
		}
	}
	if conn.close_after_send {
		iou_end_takeover(mut env, mut *conn, limits, active_conns)
		return
	}
	if cqe.res == 0 {
		iou_takeover_eof(mut env, mut *conn, limits, active_conns)
		return
	}
	unsafe {
		conn.read_buf.len += cqe.res
	}
	if conn.awaiting_fd >= 0 {
		iou_takeover_recv(mut env, mut *conn, limits, active_conns)
		return
	}
	iou_serve_takeover(mut env, mut *conn, limits, active_conns)
}
