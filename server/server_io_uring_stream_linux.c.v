module server

// What a parked request has written so far goes out at once (vanilla#453): the
// answers to the requests ahead of it, and a response sent piece by piece, each
// before the park that waits for the next (core.WakeFn).
//
// The kernel reads the bytes of a send until its completion, and the request
// may write more before that, which may move them. So a connection has two write
// buffers: the one being sent (Connection.out_buf), which nothing writes to, and
// response_buffer. The two change places when a send is posted, so nothing is
// copied, and the second one gets memory only if the request writes while the
// send is in flight.
//
// One such send is in flight at most. What is written meanwhile waits behind it
// and goes out in one send when it completes, whether the connection is still
// parked by then or not (handle_io_uring_parked_write). A request resumes all
// the same: held until the client has read, it would hold up those that wait
// behind it on a shared fd (watch_fd_persistent).
//
// A connection that writes faster than its client reads is cut when it writes more
// while over core.max_pending_write_bytes wait behind the send in flight. Only
// they count: how much of the send the socket has taken is not known until it
// completes, and then the client is reading. The newest piece does not count
// either: however large, it may be the last.
import core
import io_uring
import time

// iou_send_parked sends what conn, which is parked, has written, or leaves it
// for the completion of the send in flight. Out of line: a request that parks
// with nothing written does not get here.
@[noinline]
fn iou_send_parked(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) {
	iou_mark_response(mut conn)
	if conn.out_buf.len > 0 {
		iou_count_output(env.worker, mut conn)
		if conn.out_waiting > core.max_pending_write_bytes
			&& conn.response_buffer.len > conn.out_waiting {
			iou_cut(mut env, mut conn, limits, active_conns)
			return
		}
		conn.out_waiting = conn.response_buffer.len
		return
	}
	iou_post_output(mut env, mut conn, limits)
}

// iou_post_output posts the send of all that conn has written, with none in
// flight. Not posted, for want of an SQE, it waits for the next piece or for the
// end of the park.
fn iou_post_output(mut env IouEnv, mut conn io_uring.Connection, limits Limits) {
	if io_uring.prepare_parked_send(&env.worker.ring, mut conn) {
		if limits.write_timeout_ms > 0 {
			conn.write_deadline = time.sys_mono_now() + u64(limits.write_timeout_ms) * 1_000_000
		}
	}
	iou_count_output(env.worker, mut conn)
}

// iou_mark_response counts what was appended to response_buffer since its last run
// as a response's. What a wake fn appended is passed over (iou_deliver_wake).
@[inline]
fn iou_mark_response(mut conn io_uring.Connection) {
	if conn.response_buffer.len > conn.resp_seen {
		conn.resp_seen = conn.response_buffer.len
		conn.resp_len = conn.response_buffer.len
	}
}

// iou_count_output holds one in-flight count while bytes of a response are on
// their way out, so that Server.shutdown() waits for them, and gives it back once
// the last of them is sent. What a wake fn wrote behind them does not count: a
// stream has no end, and a subscriber that stopped reading would hold the
// shutdown for the whole grace (epoll's count_response).
fn iou_count_output(worker &io_uring.Worker, mut conn io_uring.Connection) {
	waits := conn.out_sent < conn.out_resp || conn.resp_len > 0
	if waits != conn.out_counted {
		conn.out_counted = waits
		iou_inflight_add(worker, if waits { 1 } else { -1 })
	}
}

// iou_cut ends a connection that can answer nobody any more, parked or taken
// over: its watch is torn down as for a client that left, and what it wrote is
// dropped.
@[noinline]
fn iou_cut(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) {
	if conn.streams.len > 0 {
		env.iou_end_waits(mut conn)
	}
	ext_fd := conn.awaiting_fd
	iou_unpark(env.worker, mut conn)
	env.iou_detach_rejected_watch(ext_fd, unsafe { &conn })
	if conn.out_buf.len == 0 && !conn.recv_armed {
		iou_release(env.worker, mut conn, active_conns, limits.max_connections > 0)
		return
	}
	// The kernel still reads out_buf, or writes to read_buf: the shutdown
	// completes both, and the connection is released by the last of them.
	conn.read_deadline = 0
	conn.response_buffer.clear()
	conn.resp_len = 0
	conn.resp_seen = 0
	conn.close_after_send = true
	C.shutdown(conn.fd, C.SHUT_RDWR)
}

// handle_io_uring_parked_write runs when the send of iou_send_parked completes.
// The connection may have resumed since, and be waiting for this to send the
// rest and go on.
@[noinline]
fn handle_io_uring_parked_write(cqe &io_uring.Cqe, mut env IouEnv, limits Limits, active_conns &core.Counter) {
	c_ptr := io_uring.decode_connection_ptr(cqe.user_data)
	if unsafe { c_ptr == nil } {
		return
	}
	mut conn := unsafe { &io_uring.Connection(c_ptr) }
	// The send's count goes on return: what follows it may be counted by then.
	counted := conn.out_counted
	conn.out_counted = false
	defer {
		if counted {
			iou_inflight_add(env.worker, -1)
		}
	}
	if cqe.res > 0 {
		conn.out_sent += cqe.res
		if conn.out_sent < conn.out_buf.len {
			if io_uring.prepare_parked_send_rest(&env.worker.ring, mut *conn) {
				iou_count_output(env.worker, mut *conn)
				return
			}
		}
	}
	failed := conn.out_sent < conn.out_buf.len
	io_uring.parked_send_done(mut *conn)
	conn.write_deadline = 0
	if failed {
		// The client is gone, or nothing would ever send the rest.
		iou_cut(mut env, mut *conn, limits, active_conns)
		return
	}
	if conn.awaiting_fd < 0 && (conn.takeover == unsafe { nil } || conn.close_after_send) {
		iou_finish_resume(mut env, mut *conn, limits, active_conns)
	} else if conn.response_buffer.len > 0 {
		iou_post_output(mut env, mut *conn, limits)
	} else if conn.flush_asked {
		env.iou_queue_flushed(mut *conn)
	}
}

// iou_uncount_output gives back the count of a response that will not go out
// that way: it goes with the HTTP/1.1 responses behind it, or the connection
// ends. Out of line: only a full SQ, or the end of the worker, gets here.
@[noinline]
fn iou_uncount_output(worker &io_uring.Worker, mut conn io_uring.Connection) {
	conn.resp_len = 0
	conn.resp_seen = 0
	conn.out_resp = 0
	iou_count_output(worker, mut conn)
}
