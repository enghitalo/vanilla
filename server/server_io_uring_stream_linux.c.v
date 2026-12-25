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
// A request that goes on writing to a client that takes less is cut once more
// than core.max_pending_write_bytes are unsent. How much of the send in flight
// the socket has taken is only known when it completes: that is when both are
// counted together (iou_over_cap). Until then only what waits behind the send is,
// which is unsent for certain, so a client that reads is not cut for bytes that
// it has got, and one that does not may leave as much as the send had, and the
// cap, unsent.
import core
import io_uring
import time

// iou_send_parked sends what conn, which is parked, has written, or leaves it
// for the completion of the send in flight. Out of line: a request that parks
// with nothing written does not get here.
@[noinline]
fn iou_send_parked(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) {
	if conn.out_buf.len > 0 {
		if conn.response_buffer.len > core.max_pending_write_bytes {
			iou_cut_parked(mut env, mut conn, limits, active_conns)
		}
		return
	}
	// Not posted, for want of an SQE, it waits for the next piece or for the
	// end of the park.
	if io_uring.prepare_parked_send(&env.worker.ring, mut conn) {
		iou_inflight_add(env.worker, 1)
		if limits.write_timeout_ms > 0 {
			conn.write_deadline = time.sys_mono_now() + u64(limits.write_timeout_ms) * 1_000_000
		}
	}
}

// iou_cut_parked ends the connection of a parked request that can answer nobody
// any more: its watch is torn down as for a client that left, and what it wrote
// is dropped.
@[noinline]
fn iou_cut_parked(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) {
	ext_fd := conn.awaiting_fd
	iou_unpark(env.worker, mut conn)
	env.iou_detach_rejected_watch(ext_fd, unsafe { &conn })
	if conn.out_buf.len == 0 {
		iou_release(env.worker, mut conn, active_conns, limits.max_connections > 0)
		return
	}
	// The kernel still reads out_buf: the shutdown completes the send, and the
	// connection is released there.
	conn.response_buffer.clear()
	conn.close_after_send = true
	C.shutdown(conn.fd, C.SHUT_RDWR)
}

// iou_over_cap reports whether a request that is not done has written more than
// its client may leave unsent, as a send completes, which says how much is. A
// single piece may be larger than the cap: only one with more behind it counts.
@[inline]
fn iou_over_cap(conn &io_uring.Connection) bool {
	return conn.response_buffer.len > 0 && conn.awaiting_fd >= 0
		&& conn.out_buf.len - conn.out_sent + conn.response_buffer.len > core.max_pending_write_bytes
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
	defer {
		iou_inflight_add(env.worker, -1)
	}
	if cqe.res > 0 {
		conn.out_sent += cqe.res
		if conn.out_sent < conn.out_buf.len && !iou_over_cap(conn) {
			if io_uring.prepare_parked_send_rest(&env.worker.ring, mut *conn) {
				iou_inflight_add(env.worker, 1)
				return
			}
		}
	}
	failed := conn.out_sent < conn.out_buf.len
	io_uring.parked_send_done(mut *conn)
	conn.write_deadline = 0
	if failed {
		// The client is gone or too slow, or nothing would ever send the rest.
		if conn.awaiting_fd >= 0 {
			iou_cut_parked(mut env, mut *conn, limits, active_conns)
		} else {
			iou_release(env.worker, mut *conn, active_conns, limits.max_connections > 0)
		}
		return
	}
	if conn.awaiting_fd < 0 {
		iou_finish_resume(mut env, mut *conn, limits, active_conns)
	} else if conn.response_buffer.len > 0 {
		iou_send_parked(mut env, mut *conn, limits, active_conns)
	}
}
