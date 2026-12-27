// Subscriptions on the Windows (IOCP) worker (vanilla#230): the counterpart of
// push_darwin.c.v. A taken-over connection registers a wake fn
// (core.EventLoop.subscribe) that this worker calls between client bursts for
// every event that is not a client byte: a post from any thread through the
// worker's mailbox (mailbox_windows.c.v), its wake_after timer
// (park_deadline_windows.c.v), the server's shutdown, and, last, its close.
// The connection stays in takeover mode the whole time: it keeps reading
// client frames, it is not parked (it holds no in-flight count, so
// Server.shutdown(grace) does not wait for it), and the wake fn runs on the
// same thread as its ConnHandler, never at the same time.
//
// A ConnHandle carries the fd and the connection's id (WinConn.conn_id, which
// no other connection gets), so a post for a connection that is gone, its
// number maybe reused, is dropped here and counted (WinMailbox.stale), never
// delivered to the new owner.

module server

import core
import iocp
import sync.stdatomic

// win_push_default_watermark bounds what a pushed connection may have pending
// (ServerConfig.push_watermark_bytes, 0 = this): a wake fn that leaves more
// unsent closes it. A subscriber that stops reading would otherwise grow its
// write buffer without bound: no write timeout is armed by default.
const win_push_default_watermark = 1024 * 1024

// WinClosedNote is a .closed notification due: the subscription that ended,
// and its connection's id (core.EventLoop.conn_id).
struct WinClosedNote {
	wake_fn   core.WakeFn = unsafe { nil }
	sub_state voidptr
	conn_id   u64
}

// WinLateShutdown is a connection that subscribed after its worker delivered
// .shutdown: it is due one too (deliver_late_shutdown), if it is still the
// same connection (its id) by then.
struct WinLateShutdown {
	fd      int
	conn_id u64
}

// init_push sets up the worker's side of subscriptions: its mailbox (posts,
// when its ring is on, and the shutdown signal) and the pending-write bound
// of a pushed connection. With posts on, the mailbox is armed now: producers
// wake this worker through it, and so does Server.shutdown(). With posts off
// the first subscription arms it (win_subscribe_conn).
fn (mut w WinWorker) init_push(mbox voidptr, push_watermark int) {
	w.mbox = unsafe { &WinMailbox(mbox) }
	w.posts = mbox != unsafe { nil } && w.mbox.slots.len > 0
	w.push_watermark = if push_watermark > 0 && push_watermark < core.max_pending_write_bytes {
		push_watermark
	} else if push_watermark > 0 {
		core.max_pending_write_bytes
	} else {
		win_push_default_watermark
	}
	if w.posts {
		w.mbox.arm(w.port)
		w.mbox_armed = true
	}
}

// win_subscribe_conn is core.EventLoop.subscribe on this worker
// (core.ConnHooks).
@[direct_array_access]
fn win_subscribe_conn(mut el core.EventLoop, wake_fn core.WakeFn, sub_state voidptr) core.ConnHandle {
	mut w := unsafe { &WinWorker(el.reactor) }
	fd := el.client_fd
	if fd < 0 || !w.is_conn(fd) {
		return core.ConnHandle{}
	}
	mut cs := w.conns[win_slot(fd)]
	// Only a taken-over connection, or one whose handler has just queued its
	// takeover: an HTTP/1.1 connection's byte stream belongs to its responses.
	if cs.takeover == unsafe { nil } && !core.takeover_pending() {
		return core.ConnHandle{}
	}
	if w.closed_q.cap == 0 {
		w.closed_q = []WinClosedNote{cap: 64} // once per worker; reused by every close
	}
	if !w.mbox_armed && w.mbox != unsafe { nil } {
		// Posts off: the worker's first subscription arms its mailbox, so
		// Server.shutdown() can reach it (.shutdown).
		w.mbox.arm(w.port)
		w.mbox_armed = true
	}
	if w.shutdown_seen && cs.wake_fn == unsafe { nil } {
		// This worker has delivered .shutdown already (a keep-alive connection
		// upgrading during the drain): the new subscription gets it too, once
		// its takeover is in, at the worker's next wake (on_mailbox_wake).
		w.late_shutdown << WinLateShutdown{
			fd:      fd
			conn_id: cs.conn_id
		}
		w.mbox.wake()
	}
	cs.wake_fn = wake_fn
	cs.sub_state = sub_state
	return core.ConnHandle{
		post:  if w.posts { win_mailbox_post } else { unsafe { nil } }
		mbox:  voidptr(w.mbox)
		fd:    fd
		epoch: cs.conn_id
	}
}

// win_wake_after_conn is core.EventLoop.wake_after on this worker
// (core.ConnHooks).
@[direct_array_access]
fn win_wake_after_conn(mut el core.EventLoop, ms int) bool {
	mut w := unsafe { &WinWorker(el.reactor) }
	fd := el.client_fd
	if fd < 0 || !w.is_conn(fd) {
		return false
	}
	mut cs := w.conns[win_slot(fd)]
	if cs.wake_fn == unsafe { nil } {
		return false
	}
	if cs.wake_timer >= 0 {
		w.cancel_wake_timer(mut cs)
	}
	if ms > 0 {
		w.timer_add(u64(ms) * 1_000_000, fd, win_timer_wake)
	}
	return true
}

// WinFlushNote is a connection that may be due .flushed (notify_flushed).
struct WinFlushNote {
	fd      int
	conn_id u64
}

// win_wake_on_flush_conn is core.EventLoop.wake_on_flush on this worker.
@[direct_array_access]
fn win_wake_on_flush_conn(mut el core.EventLoop) bool {
	mut w := unsafe { &WinWorker(el.reactor) }
	fd := el.client_fd
	if fd < 0 || !w.is_conn(fd) {
		return false
	}
	mut cs := w.conns[win_slot(fd)]
	if cs.wake_fn == unsafe { nil } {
		return false
	}
	if !cs.flush_asked {
		cs.flush_asked = true
		w.queue_flushed(fd, mut cs)
	}
	return true
}

fn (mut w WinWorker) queue_flushed(fd int, mut cs WinConn) {
	if cs.flush_queued {
		return
	}
	cs.flush_queued = true
	w.flush_q << WinFlushNote{
		fd:      fd
		conn_id: cs.conn_id
	}
}

// notify_flushed delivers .flushed to the connections queued so far that asked
// for it (flush_asked) and have nothing left to send. One that has leaves the
// queue, and is back in it when its last byte went out (flush). One that
// asks again in its wake is looked at in the next iteration, after a wait that
// does not block: a connection with much to send takes turns with the others.
// Once Server.shutdown() stopped the workers the rest is told nothing: their
// connections close with the worker.
@[direct_array_access]
fn (mut w WinWorker) notify_flushed() {
	n := w.flush_q.len
	for i in 0 .. n {
		if stdatomic.load_i64(&w.life.n) == life_ending {
			break
		}
		note := w.flush_q[i]
		if !w.is_conn(note.fd) {
			continue
		}
		mut cs := w.conns[win_slot(note.fd)]
		if cs.conn_id != note.conn_id {
			continue
		}
		cs.flush_queued = false
		if !cs.flush_asked || cs.write_off < cs.write_buf.len || cs.file_remaining > 0 {
			continue
		}
		cs.flush_asked = false
		w.deliver_wake(note.fd, mut cs, .flushed, 0, unsafe { nil }, 0)
		if !w.is_conn(note.fd) || cs.conn_id != note.conn_id || cs.close_after_flush {
			continue
		}
		if cs.awaiting_fd >= 0 && cs.takeover == unsafe { nil } {
			continue // an HTTP request waits: it has no parts, and is still to be answered
		}
		if cs.eof {
			w.takeover_eof(note.fd, mut cs) // its client ended its side, and waits for the parts
		} else if cs.awaiting_fd >= 0 && cs.awaiting_fd != note.fd && !cs.flush_asked
			&& iocp.peer_ended(note.fd) {
			// So did this one, and no receive has told of it: it comes behind what
			// nobody has read, and with a full read buffer nobody will before the
			// wait ends (arm_recv). As for .close, what is left in the socket is
			// read and dropped: unread, it would reset the connection.
			w.drop_watch(cs.awaiting_fd, note.fd)
			w.park(mut cs, -1)
			w.begin_close(mut cs)
			w.end_burst(note.fd, mut cs)
		}
	}
	// The ones queued meanwhile move up: the queue keeps its buffer.
	rest := w.flush_q.len - n
	for i in 0 .. rest {
		w.flush_q[i] = w.flush_q[n + i]
	}
	unsafe {
		w.flush_q.len = rest
	}
}

// deliver_wake runs connection fd's wake fn for `reason` (.posted with the
// post's tag and data view, .timeout, .flushed, .shutdown) and carries out its step:
//   .close  — what it appended goes out, then the connection closes, as for
//             any other .close. A watch the connection was parked on ends
//             here: nothing would resume a closing connection;
//   else    — over the push watermark the connection is closed (a subscriber
//             that does not read); otherwise what was appended is flushed,
//             unless a flush is already waiting for room, which sends it.
// Skipped (false) for a connection that is closing (close_after_flush) or not
// taken over (a subscription whose takeover never happened).
//
// A wake fn is the only app code that runs while its connection is parked
// (resume unparks first; handlers and ConnHandlers run unparked), so its
// watch calls are the only ones that can end that park under it. The two ways
// are described at the kqueue worker's deliver_wake (push_darwin.c.v): the
// new watch finds the park's fd closed, and the worker closes whoever was
// parked on it, this connection included (retire_stale); or the wake fn's
// watches leave the park without one, and the connection ends as for .close.
@[direct_array_access]
fn (mut w WinWorker) deliver_wake(fd int, mut cs WinConn, reason core.WakeReason, tag u64, data voidptr, data_len int) bool {
	if cs.wake_fn == unsafe { nil } || cs.takeover == unsafe { nil } || cs.close_after_flush {
		return false
	}
	stdatomic.add_i64(&w.inflight.n, 1) // running app code counts as in flight
	defer {
		stdatomic.add_i64(&w.inflight.n, -1)
	}
	parked_flush := cs.write_off < cs.write_buf.len
	mut el := w.conn_loop(fd, cs)
	el.reason = reason
	el.post_tag = tag
	el.post_ptr = data
	el.post_len = data_len
	core.set_queue_file_allowed(false) // no file from a wake fn: it writes its bytes
	step := call_wake(cs.wake_fn, mut cs.write_buf, fd, false, cs.sub_state, w.state, mut el)
	core.set_queue_file_allowed(true)
	w.drop_queued_takeover()
	if cs.fd != fd {
		// A watch of the wake fn closed the connection (close_conn), and the
		// state may be in the pool already. What is left is what the wake fn did
		// afterwards: a watch it armed in the connection's name ends, and the
		// bytes it appended go, with a buffer they grew. The fd is not touched:
		// it is closed, and may be another connection's.
		if el.last_watched >= 0 {
			w.drop_watch(el.last_watched, fd)
		}
		unsafe {
			cs.write_buf.len = 0
		}
		win_trim_buf(mut cs.write_buf, w.write_buf_cap())
		return true
	}
	if el.last_watched >= 0 && el.last_watched != cs.awaiting_fd {
		// A wake fn does not park: tear down a watch it armed.
		w.drop_watch(el.last_watched, fd)
	}
	mut ending := step == .close
	if cs.awaiting_fd >= 0 {
		if ending {
			w.drop_watch(cs.awaiting_fd, fd)
		} else {
			ending = !w.holds_watch(cs.awaiting_fd, fd)
		}
		if ending {
			w.park(mut cs, -1)
		}
	}
	if ending {
		w.begin_close(mut cs)
		w.end_burst(fd, mut cs)
		return true
	}
	if win_pending_own(cs) > w.push_watermark {
		w.close_conn(fd, mut cs) // not reading: no point flushing
		return true
	}
	if !parked_flush && cs.write_off < cs.write_buf.len && w.flush(fd, mut cs) < 0 {
		w.close_conn(fd, mut cs)
	}
	return true
}

// holds_watch reports whether connection fd still has a watch on ext_fd, the
// fd it is parked on: as the head there, or queued behind it.
@[direct_array_access]
fn (w &WinWorker) holds_watch(ext_fd int, fd int) bool {
	i := win_slot(ext_fd)
	return i < w.watches.len
		&& (w.watches[i].client_fd == fd || w.queued_slot(ext_fd, fd) >= 0)
}

// drain_mailbox delivers up to win_mailbox_drain_max posts, in order. A post
// goes to its connection only if that is still the connection the handle was
// taken for (same id), still subscribed and not closing; otherwise it is
// dropped and counted as stale. Each slot is freed after its delivery: the
// wake fn's post_data() is a view into it. Once Server.shutdown() stopped the
// workers what is left is not delivered: a ring of slow wake fns would run long
// past the grace (#458).
@[direct_array_access]
fn (mut w WinWorker) drain_mailbox() {
	mut m := w.mbox
	for n := 0; n < win_mailbox_drain_max && m.ready() && stdatomic.load_i64(&w.life.n) != life_ending; n++ {
		pos := m.head
		mut slot := unsafe { &m.slots[int(pos & m.mask)] }
		fd := slot.fd
		mut delivered := false
		if fd >= 0 && w.is_conn(fd) {
			mut cs := w.conns[win_slot(fd)]
			if cs.conn_id == slot.epoch {
				delivered = w.deliver_wake(fd, mut cs, .posted, slot.tag, unsafe { &slot.data[0] },
					slot.len)
			}
		}
		stdatomic.add_u64(if delivered { &m.delivered } else { &m.stale }, 1)
		stdatomic.store_u64(&slot.seq, pos + m.mask + 1) // free the slot for the next lap
		m.head = pos + 1
	}
}

// on_mailbox_wake handles the mailbox's wake (the drain at the top of every
// loop iteration takes the posts): deliver .shutdown once Server.shutdown()
// has signalled (win_sig_signalled), or came before the mailbox was armed
// (win_sig_early, a wake arm posted itself), and afterwards to the connections
// that subscribed since (win_subscribe_conn posted it).
fn (mut w WinWorker) on_mailbox_wake() {
	if w.shutdown_seen {
		if w.late_shutdown.len > 0 {
			w.deliver_late_shutdown()
		}
		return
	}
	sig := stdatomic.load_u64(&w.mbox.state)
	if sig == win_sig_signalled || sig == win_sig_early {
		w.shutdown_seen = true
		w.deliver_shutdown()
		if sig == win_sig_signalled {
			stdatomic.add_i64(&w.inflight.n, -1) // win_mailbox_signal_shutdown's count
		}
	}
}

// deliver_shutdown wakes every subscribed connection with .shutdown, so it
// can say goodbye (a WebSocket close 1001) before the process exits.
@[direct_array_access]
fn (mut w WinWorker) deliver_shutdown() {
	for i in 0 .. w.conns.len {
		mut cs := w.conns[i]
		if unsafe { cs != nil } && cs.wake_fn != unsafe { nil } {
			w.deliver_wake(cs.fd, mut cs, .shutdown, 0, unsafe { nil }, 0)
		}
	}
}

// deliver_late_shutdown wakes, with .shutdown, the connections that
// subscribed after this worker delivered it (win_subscribe_conn), each still
// the same connection and still subscribed. No in-flight count of its own:
// shutdown() may have returned already.
@[direct_array_access]
fn (mut w WinWorker) deliver_late_shutdown() {
	for i := 0; i < w.late_shutdown.len; i++ {
		note := w.late_shutdown[i]
		if w.is_conn(note.fd) {
			mut cs := w.conns[win_slot(note.fd)]
			if cs.conn_id == note.conn_id && cs.wake_fn != unsafe { nil } {
				w.deliver_wake(note.fd, mut cs, .shutdown, 0, unsafe { nil }, 0)
			}
		}
	}
	unsafe {
		w.late_shutdown.len = 0
	}
}

// queue_closed ends cs's subscription as its connection closes (close_conn):
// its wake fn gets .closed at the end of this loop iteration (notify_closed),
// and its timer goes. Into a queue that is reused, so a close allocates
// nothing once it has grown to the most closes one iteration has seen.
@[inline]
fn (mut w WinWorker) queue_closed(mut cs WinConn) {
	if cs.wake_timer >= 0 {
		w.cancel_wake_timer(mut cs)
	}
	w.closed_q << WinClosedNote{
		wake_fn:   cs.wake_fn
		sub_state: cs.sub_state
		conn_id:   cs.conn_id
	}
	cs.wake_fn = unsafe { nil }
	cs.sub_state = unsafe { nil }
	cs.flush_asked = false
	cs.flush_queued = false
}

// notify_closed runs the .closed notifications queued this iteration, after
// every close of it: each wake fn exactly once, with a scratch response, no
// connection (ready_fd -1, but the closed connection's conn_id) and no
// watches. Called before the worker waits again.
@[direct_array_access]
fn (mut w WinWorker) notify_closed() {
	for i := 0; i < w.closed_q.len; i++ {
		note := w.closed_q[i]
		unsafe {
			w.scratch.len = 0
		}
		mut el := core.EventLoop{
			loop_fd:  int(u64(w.port))
			reactor:  unsafe { voidptr(w) }
			register: core.reject_register
			reason:   .closed
			conn_id:  note.conn_id
		}
		core.set_queue_file_allowed(false)
		call_wake(note.wake_fn, mut w.scratch, -1, false, note.sub_state, w.state, mut el)
		core.set_queue_file_allowed(true)
		w.drop_queued_takeover()
	}
	unsafe {
		w.closed_q.len = 0
	}
}
