// Connection takeover on the Windows (IOCP) worker: the conn-mode seam of
// core/takeover_slot.c.v, as the other workers have it (takeover_darwin.c.v,
// backend_epoll/async_linux.c.v).
//
// A handler appends its switching response (a 101), calls
// core.queue_takeover(conn_handler, state) and returns .done. The worker takes
// the queued pair once the handler has returned (take_takeover) and from then
// on feeds every burst the connection reads to that ConnHandler
// (drain_takeover) instead of the HTTP/1.1 framer. WebSocket, h2c and SSE
// streams are consumers of this one seam.
//
// A taken-over connection is served by the same code as an HTTP/1.1 one
// (async_windows.c.v), which asks `cs.takeover != nil` where the two differ.
// The differences are listed at the top of takeover_darwin.c.v: no request
// framing, a read buffer that doubles up to the request ceiling, no idle
// deadline and a read deadline only for a frame that arrived in part, a peer's
// EOF that closes, and no hand-off (a file, another takeover) from a
// ConnHandler.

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

// win_takeover_file_max is the largest file region read into the write buffer
// of a connection being taken over (win_takeover_file): the pending-write
// cap, which is what one connection may hold unsent for its peer.
const win_takeover_file_max = i64(core.max_pending_write_bytes)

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
fn (mut w WinWorker) take_takeover(mut cs WinConn, step core.Step) {
	if qt := core.take_queued_takeover() {
		if step == .done && cs.takeover == unsafe { nil } {
			cs.takeover = qt.cont
			cs.takeover_state = qt.state
			cs.http_end = cs.write_buf.len
		}
	}
}

// win_takeover_file is for the request that handed the connection over and a
// file region off (core.queue_file) at once: the region is read into the
// write buffer (win_materialise_file), behind the switching response, since a
// ConnHandler and wake fns append to that buffer from here on. http_end moves
// to where the region ends in the buffer (win_pending_own).
//
// False when the connection must close once what it owes is out:
//   • a short read (the file shrank after queue_file): what is there goes;
//   • a region of more than win_takeover_file_max bytes, which is not read
//     into memory: it stays pending, so the response goes out whole, and the
//     takeover is undone (the ConnHandler never runs; a subscription the
//     handler made gets its .closed).
fn win_takeover_file(mut cs WinConn) bool {
	if cs.file_remaining <= 0 {
		return true
	}
	if cs.file_remaining > win_takeover_file_max {
		cs.takeover = unsafe { nil }
		cs.takeover_state = unsafe { nil }
		cs.http_end = 0 // not taken over: nothing in the buffer is a protocol's
		return false
	}
	if !win_materialise_file(mut cs) {
		return false
	}
	cs.http_end = cs.write_buf.len
	return true
}

// win_pending_own is how many unsent bytes count against the limits on a peer
// that does not read (core.max_pending_write_bytes, the push watermark). On
// a taken-over connection that is what its ConnHandler and wake fns
// appended: not what HTTP/1.1 left in the buffer before the takeover (up to
// http_end), where the upgrade response's file region is. On an HTTP
// connection http_end is 0 and this is write_buf.len - write_off.
@[inline]
fn win_pending_own(cs &WinConn) int {
	from := if cs.write_off > cs.http_end { cs.write_off } else { cs.http_end }
	return cs.write_buf.len - from
}

// takeover_eof ends a taken-over connection whose peer sent its EOF: the
// protocol has its own close, so a bare EOF is a peer that is gone. What is
// already appended still goes out first, on the open write half, as for an
// HTTP connection (RFC 9112 section 9.6). A park ends here (its continuation
// never runs). With more of it to come (wake_on_flush), the connection stays for
// that, and its park goes on: notify_flushed calls this again after each part,
// until none asks for another. Returns false when the connection was closed,
// true when it is closing or stays (the caller's end_pass flushes it).
fn (mut w WinWorker) takeover_eof(fd int, mut cs WinConn) bool {
	if cs.flush_asked {
		cs.eof = true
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
	w.begin_close(mut cs)
	cs.eof = true
	return true
}

// drop_queued_takeover empties this thread's takeover slot after a call that
// has no connection to hand over (a tombstone's run, a streamed head).
// Returns whether one was queued.
@[inline]
fn (mut w WinWorker) drop_queued_takeover() bool {
	if _ := core.take_queued_takeover() {
		return true
	}
	return false
}

// grow_takeover_buf makes room in a taken-over connection's full read buffer:
// it doubles, up to the request ceiling. A frame that does not fit there can
// never complete, so the connection is closed (false), as the HTTP path
// answers 413.
fn (mut w WinWorker) grow_takeover_buf(fd int, mut cs WinConn) bool {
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

// drain_takeover feeds the buffered bytes to the connection's ConnHandler
// until it stops consuming (a frame arrived in part), parks on a watch
// (.suspend), closes (.close) or the buffer is empty. What it consumed leaves
// the buffer, its output batches in write_buf, and the caller sends it
// (end_pass). Its step settles as on the other workers:
//   .done    — consumed > 0: there may be another frame, call again;
//              consumed 0: wait for more bytes;
//   .suspend — park on the watch it armed: resume runs the continuation,
//              whose .done comes back here with what was buffered meanwhile.
//              With no watch armed nothing would resume it: close;
//   .close   — what it appended goes out, then the close.
// Returns false when the connection is now closing (begin_close).
@[direct_array_access]
fn (mut w WinWorker) drain_takeover(fd int, mut cs WinConn) bool {
	mut event_loop := w.conn_loop(fd, cs)
	// Where the unconsumed bytes start. They move to the front on the way out,
	// but not into a park, which keeps the place (read_off): with a burst of
	// frames that each park, that would cost the square of the burst (#498).
	mut pos := cs.read_off
	cs.read_off = 0
	mut alive := true
	mut flood := false
	for pos < cs.read_buf.len {
		rest := cs.read_buf.len - pos
		event_loop.last_watched = -1
		// A ConnHandler cannot queue a file (core.queue_file): nothing takes
		// the slot after it, so the region would go out after the next
		// response on this worker, another client's. It writes its bytes.
		core.set_queue_file_allowed(false)
		mut consumed, step := call_conn_handler(cs.takeover, win_buf_view(cs.read_buf,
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
				if pos < cs.read_buf.len {
					cs.read_off = pos // the leftover stays where it is for the resume
				} else {
					unsafe {
						cs.read_buf.len = 0
					}
				}
				w.park(mut cs, armed)
				return true
			}
			alive = false
			break
		}
		if step == .close {
			alive = false
			break
		}
		if consumed <= 0 {
			break // a frame arrived in part: wait for more bytes
		}
		if win_pending_own(cs) > core.max_pending_write_bytes {
			flood = true // the peer sends frames and reads no answer
			break
		}
	}
	if pos > 0 {
		win_consume(mut cs, pos)
	}
	if flood {
		// One flush, then the close: a flush that waited for room would let a
		// peer that reads nothing hold the connection, and its 8 MiB, open.
		// What the one flush could not send is dropped, and its deadline with
		// it, so the caller's end_pass finds nothing owed and closes
		// (staged_close).
		w.begin_close(mut cs)
		if w.flush(fd, mut cs) != 1 {
			cs.write_buf.clear()
			cs.write_off = 0
			if cs.write_deadline != 0 {
				cs.write_deadline = 0
				w.parked--
			}
		}
		return false
	}
	if !alive {
		w.begin_close(mut cs)
	}
	return alive
}
