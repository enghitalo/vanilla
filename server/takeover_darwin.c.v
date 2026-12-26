// Connection takeover on the macOS (kqueue) worker: the conn-mode seam of
// core/takeover_slot.c.v, as the epoll worker has it
// (backend_epoll/async_linux.c.v, serve_takeover_conn and drain_takeover).
//
// A handler appends its switching response (a 101), calls
// core.queue_takeover(conn_handler, state) and returns .done. The worker takes
// the queued pair once the handler has returned (take_takeover) and from then
// on feeds every burst the connection reads to that ConnHandler
// (drain_takeover) instead of the HTTP/1.1 framer. WebSocket, h2c and SSE
// streams are consumers of this one seam.
//
// A taken-over connection is served by the same code as an HTTP/1.1 one: the
// read, the write buffer and its flush, EVFILT_WRITE backpressure, the
// write deadline and the watch/park/resume runtime are those of
// async_darwin.c.v (serve, end_burst, flush, resume), which ask
// `cs.takeover != nil` where the two differ. So every byte of a connection
// goes through one recv and one send (conn_recv / conn_send), whoever frames
// it, and an HTTPS connection's new protocol runs inside its TLS session
// (tls_darwin.c.v). The differences:
//   • its bytes are not HTTP: no request framing, no 100 Continue, no 408,
//     no streamed body, and its buffer grows by doubling up to the request
//     ceiling (Limits.max_request_bytes), where a frame that still does not
//     fit closes the connection (grow_takeover_buf);
//   • it is never idle (no idle deadline: the protocol decides how long a
//     connection may stay quiet), and its read deadline covers only a frame
//     that arrived in part: it ends when a frame is consumed (drain_takeover)
//     and starts again for a partial one behind it (update_read_deadline);
//   • a peer's EOF closes it: the protocol has its own close, which its
//     ConnHandler answers with .close. Read by serve, what is already
//     appended goes out first (takeover_eof): the switching response of an
//     upgrade request that arrived with its FIN, the answers to the frames
//     before it. Read while its ConnHandler is parked (on_readable_parked),
//     the connection closes at once: the park ends, the frames ahead of the
//     FIN are dropped, and what was still owed is cut, an answer not yet
//     sent or the rest of the upgrade response's file. That is the rule of
//     both workers for a connection that is parked (the epoll worker's
//     read_while_parked);
//   • a ConnHandler cannot hand anything off: core.queue_file is refused
//     while it runs, and a takeover it queues is dropped after the call
//     (both slots are the thread's, and nothing takes them for it);
//   • it never has a file region pending (sendfile_darwin.c.v): one that the
//     upgrade response itself handed off is read into the write buffer when
//     the connection is taken over (kq_takeover_file), so what the
//     ConnHandler and the wake fns append always follows it. Those bytes,
//     like the rest of what HTTP/1.1 appended before the takeover, are not
//     the protocol's: the limits on a peer that does not read (the
//     pending-write cap, the push watermark) count what follows them only
//     (KqConn.http_end, kq_pending_own). A region of more than kq_takeover_file_max
//     bytes is not read in: the response goes out whole, with sendfile(2),
//     and the connection closes without being taken over;
//   • it is taken over once: a takeover queued by the continuation of its
//     ConnHandler's park is dropped (take_takeover).

module server

import core

// call_conn_handler calls a ConnHandler read from a connection's state. Like
// call_handler and call_wake (callbacks.v), it takes the callback as a
// parameter so that V keeps the caller's EventLoop local on the stack
// (vlang/v#34103).
@[inline]
fn call_conn_handler(h core.ConnHandler, buf []u8, mut out []u8, fd int, takeover_state voidptr, state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	return h(buf, mut out, fd, takeover_state, state, mut event_loop)
}

// kq_takeover_file_max is the largest file region read into the write buffer
// of a connection being taken over (kq_takeover_file): the pending-write
// cap, which is what one connection may hold unsent for its peer.
const kq_takeover_file_max = i64(core.max_pending_write_bytes)

// take_takeover empties this thread's takeover slot after a handler or a
// continuation ran, and installs what it queued when the step is .done. The
// slot is emptied on every step: it is the thread's, so a takeover queued by
// a call that then suspended or closed (a contract violation) would
// otherwise reach the next request this worker serves. A connection is taken
// over once: what the continuation of a ConnHandler's park queued is dropped,
// and the connection keeps its ConnHandler. What is in the write buffer at
// that moment is HTTP/1.1's (the switching response, the responses pipelined
// ahead of it): http_end marks its end.
@[inline]
fn (mut w KqWorker) take_takeover(mut cs KqConn, step core.Step) {
	if qt := core.take_queued_takeover() {
		if step == .done && cs.takeover == unsafe { nil } {
			cs.takeover = qt.cont
			cs.takeover_state = qt.state
			cs.http_end = cs.write_buf.len
		}
	}
}

// kq_takeover_file is for the request that handed the connection over and a
// file region off (core.queue_file) at once: the region is read into the
// write buffer (kq_materialise_file), behind the switching response. From
// here on a ConnHandler and wake fns append to that buffer, and none of
// their bytes may go out ahead of the file's or in the middle of them; they
// cannot queue a region themselves (the gate is closed around their calls),
// so a taken-over connection never has one pending. http_end moves to where
// the region ends in the buffer (kq_pending_own).
//
// False when the connection must close once what it owes is out:
//   • a short read (the file shrank after queue_file): what is there goes;
//   • a region of more than kq_takeover_file_max bytes, which is not read
//     into memory: it stays pending, so the response goes out whole with
//     sendfile(2), and the takeover is undone (the ConnHandler never runs; a
//     subscription the handler made gets its .closed).
fn kq_takeover_file(mut cs KqConn) bool {
	if cs.file_remaining <= 0 {
		return true
	}
	if cs.file_remaining > kq_takeover_file_max {
		cs.takeover = unsafe { nil }
		cs.takeover_state = unsafe { nil }
		cs.http_end = 0 // not taken over: nothing in the buffer is a protocol's
		return false
	}
	if !kq_materialise_file(mut cs) {
		return false
	}
	cs.http_end = cs.write_buf.len
	return true
}

// kq_pending_own is how many unsent bytes count against the limits on a peer
// that does not read (core.max_pending_write_bytes, the push watermark). On
// a taken-over connection that is what its ConnHandler and wake fns
// appended: not what HTTP/1.1 left in the buffer before the takeover (up to
// http_end), where the upgrade response's file region is. That region is a
// response's body, owed whatever its size, as the one sendfile(2) sends for
// an HTTP connection is, and the epoll worker counts neither. On an HTTP
// connection whose request is parked it is what that request appended, not the
// responses before it (vanilla#512).
@[inline]
fn kq_pending_own(cs &KqConn) int {
	from := if cs.write_off > cs.http_end { cs.write_off } else { cs.http_end }
	return cs.write_buf.len - from
}

// takeover_eof ends a taken-over connection whose peer sent its EOF: the
// protocol has its own close, so a bare EOF is a peer that is gone. What is
// already appended still goes out first, on the open write half, as for an
// HTTP connection (RFC 9112 section 9.6): the switching response of an
// upgrade request read together with its FIN, the responses pipelined
// before it, the answers to the frames that came ahead of the FIN. A park
// ends here (its continuation never runs). With more of it to come
// (wake_on_flush), the connection stays for that: notify_flushed calls this
// again after each part, until none asks for another. Returns false when the
// connection was closed, true when it is closing or stays (the caller's
// end_burst flushes it).
fn (mut w KqWorker) takeover_eof(fd int, mut cs KqConn) bool {
	if cs.flush_asked {
		cs.eof = true
		if cs.awaiting_fd < 0 {
			// What is left is half a frame, and the rest cannot come. Kept, it
			// would be given a read deadline again (update_read_deadline, in the
			// caller's end_burst), which would close the connection in the middle
			// of the parts (#500). Behind a park there may be whole frames.
			unsafe {
				cs.read_buf.len = 0
			}
		}
		if !cs.read_off {
			w.read_filter(fd, mut cs, false) // it would report the EOF on every wait
		}
		return true
	}
	if cs.write_off == cs.write_buf.len {
		w.close_conn(fd, mut cs)
		return false
	}
	if cs.awaiting_fd >= 0 {
		w.drop_watch(cs.awaiting_fd, fd)
		w.park(mut cs, -1)
	}
	w.begin_close(fd, mut cs)
	cs.eof = true
	return true
}

// drop_queued_takeover empties this thread's takeover slot after a call that
// has no connection to hand over (a tombstone's run, a streamed head).
// Returns whether one was queued.
@[inline]
fn (mut w KqWorker) drop_queued_takeover() bool {
	if _ := core.take_queued_takeover() {
		return true
	}
	return false
}

// grow_takeover_buf makes room in a taken-over connection's full read buffer:
// it doubles, up to the request ceiling. A frame that does not fit there can
// never complete, so the connection is closed (false), as the HTTP path
// answers 413.
fn (mut w KqWorker) grow_takeover_buf(fd int, mut cs KqConn) bool {
	if cs.read_buf.cap >= w.req_cap {
		w.close_conn(fd, mut cs)
		return false
	}
	growth := if cs.read_buf.cap > w.req_cap - cs.read_buf.cap {
		w.req_cap - cs.read_buf.cap
	} else {
		cs.read_buf.cap
	}
	unsafe { cs.read_buf.grow_cap(growth) }
	return true
}

// kq_drop_consumed moves what is behind the first `consumed` bytes of a
// taken-over connection's read buffer to its front.
fn kq_drop_consumed(mut cs KqConn, consumed int) {
	leftover := cs.read_buf.len - consumed
	if leftover > 0 {
		unsafe { C.vanilla_memmove(cs.read_buf.data, &u8(cs.read_buf.data) + consumed, u64(leftover)) }
	}
	unsafe {
		cs.read_buf.len = leftover
	}
}

// drain_takeover feeds the buffered bytes to the connection's ConnHandler
// until it stops consuming (a frame arrived in part), parks on a watch
// (.suspend), closes (.close) or the buffer is empty. What it consumed leaves
// the buffer, once, on the way out. Not on the way into a park, which keeps the
// place (KqConn.read_at): with a burst of small frames that each park, that would
// cost the square of its size (#498). Its output batches in write_buf, and the
// caller sends it (end_burst). Its step settles as the epoll worker's does:
//   .done    — consumed > 0: there may be another frame, call again;
//              consumed 0: wait for more bytes;
//   .suspend — park on the watch it armed: resume runs the continuation,
//              whose .done comes back here with what was buffered meanwhile.
//              With no watch armed nothing would resume it: close;
//   .close   — what it appended goes out, then the close.
// Returns false when the connection is now closing (begin_close).
@[direct_array_access]
fn (mut w KqWorker) drain_takeover(fd int, mut cs KqConn) bool {
	mut event_loop := w.conn_loop(fd, cs)
	mut pos := cs.read_at
	cs.read_at = 0
	mut alive := true
	mut flood := false
	for pos < cs.read_buf.len {
		rest := cs.read_buf.len - pos
		event_loop.last_watched = -1
		// A ConnHandler cannot queue a file (core.queue_file): nothing takes
		// the slot after it, so the region would go out after the next
		// response on this worker, another client's. It writes its bytes.
		core.set_queue_file_allowed(false)
		mut consumed, step := call_conn_handler(cs.takeover, kq_buf_view(cs.read_buf,
			pos, rest), mut cs.write_buf, fd, cs.takeover_state, w.state, mut event_loop)
		core.set_queue_file_allowed(true)
		// Nor hand a connection over: a takeover it queued would be installed
		// on the connection of the next request this worker answers.
		w.drop_queued_takeover()
		armed := event_loop.last_watched
		if step != .suspend && armed >= 0 {
			// A watch, but no park (.done/.close after watch_fd): it must not
			// fire later against this connection.
			w.drop_watch(armed, fd)
		}
		if consumed > rest {
			consumed = rest // never past the buffer
		}
		if consumed > 0 {
			pos += consumed
			// A frame is done: its read deadline ends with it. A partial one
			// behind it gets its own (update_read_deadline), as the request
			// behind a completed one does (dispatch).
			if cs.read_deadline != 0 {
				cs.read_deadline = 0
				w.parked--
			}
		}
		if step == .suspend {
			if armed >= 0 {
				w.park(mut cs, armed) // the leftover stays buffered for the resume
			} else {
				alive = false
			}
			break
		}
		if step == .close {
			alive = false
			break
		}
		if consumed <= 0 {
			break // a frame arrived in part: wait for more bytes
		}
		if kq_pending_own(cs) > core.max_pending_write_bytes {
			flood = true // the peer sends frames and reads no answer
			break
		}
	}
	if cs.awaiting_fd >= 0 && pos < cs.read_buf.len {
		cs.read_at = pos
	} else if pos > 0 {
		kq_drop_consumed(mut cs, pos)
	}
	if flood {
		// One flush, then the close: a flush that waited for room would let a
		// peer that reads nothing hold the connection, and its 8 MiB, open.
		// What the one flush could not send is dropped, so the caller's
		// end_burst finds nothing owed and closes.
		w.begin_close(fd, mut cs)
		if w.flush(fd, mut cs) != 1 {
			unsafe {
				cs.write_buf.len = cs.write_off
			}
		}
		return false
	}
	if !alive {
		w.begin_close(fd, mut cs)
	}
	return alive
}
