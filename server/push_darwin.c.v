// Subscriptions on the kqueue worker (vanilla#230): a taken-over connection
// registers a wake fn (core.EventLoop.subscribe) that this worker calls
// between client bursts for every event that is not a client byte: a post
// from any thread through the worker's mailbox (mailbox_darwin.c.v), its
// wake_after timer, the server's shutdown, and, last, its close. The
// connection stays in takeover mode the whole time: it keeps reading client
// frames, it is not parked (it holds no in-flight count, so
// Server.shutdown(grace) does not wait for it, unless its wake fn asks for that:
// KqConn.drain_waits), and the wake fn runs on the
// same thread as its ConnHandler, never at the same time. What a wake fn
// appends is sent by the connection's flush, so on an HTTPS connection it
// goes through the TLS session like every other byte.
//
// A ConnHandle carries the fd and the connection's id (KqConn.conn_id, which
// no other connection gets), so a post for a connection that is gone, its
// number maybe reused, is dropped here and counted (KqMailbox.stale), never
// delivered to the new owner.
//
// Two kinds of event in the worker's kqueue are this file's, both with a
// udata that is not nil (nil marks a connection's own event) and a filter
// below EVFILT_TIMER, which is how the worker loop tells them from a watch's
// (on_push_event):
//   - EVFILT_USER, ident kq_mailbox_ident: the mailbox's wake;
//   - EVFILT_TIMER, one-shot, ident a connection's id: its wake_after timer.
//     Its udata is the fd and the timer's generation (KqConn.wake_gen), so an
//     event read before the timer was re-armed or cancelled, or before its
//     connection closed, is recognised and dropped. close(2) does not take a
//     timer out of a kqueue: a connection that closes with one armed deletes
//     it (queue_closed).

module server

import core
import kqueue
import sync.stdatomic

// kq_push_default_watermark bounds what a pushed connection may have pending
// (ServerConfig.push_watermark_bytes, 0 = this): a wake fn that leaves more
// unsent closes it. A subscriber that stops reading would otherwise grow its
// write buffer without bound: no write timeout is armed by default.
const kq_push_default_watermark = 1024 * 1024

// KqClosedNote is a .closed notification due: the subscription that ended,
// and its connection's id (core.EventLoop.conn_id). Or, with `cancelled`, a
// .cancelled one: a watch_fd_stream wait's last call (stream_watch_darwin.c.v).
struct KqClosedNote {
	wake_fn   core.WakeFn = unsafe { nil }
	sub_state voidptr
	conn_id   u64
	stranded  int = -1 // .cancelled: the connection to close after it (strand_wait), if it is still conn_id's
	cancelled bool
}

// KqLateShutdown is a connection that subscribed after its worker delivered
// .shutdown: it is due one too (deliver_late_shutdown), if it is still the
// same connection (its id) by then.
struct KqLateShutdown {
	fd      int
	conn_id u64
}

// init_push sets up the worker's side of subscriptions: its mailbox (posts,
// when its ring is on, and the shutdown signal) and the pending-write bound
// of a pushed connection. With posts on, the mailbox is armed now: producers
// wake this worker through it, and so does Server.shutdown(). With posts off
// the first subscription arms it (kq_subscribe_conn). False when the wake
// event could not be added to the kqueue.
fn (mut w KqWorker) init_push(mbox voidptr, push_watermark int) bool {
	w.mbox = unsafe { &KqMailbox(mbox) }
	w.posts = mbox != unsafe { nil } && w.mbox.slots.len > 0
	w.push_watermark = if push_watermark > 0 && push_watermark < core.max_pending_write_bytes {
		push_watermark
	} else if push_watermark > 0 {
		core.max_pending_write_bytes
	} else {
		kq_push_default_watermark
	}
	if w.posts {
		w.mbox_armed = w.mbox.arm(w.kq)
		return w.mbox_armed
	}
	return true
}

// kq_subscribe_conn is core.EventLoop.subscribe on this worker
// (core.ConnHooks).
@[direct_array_access]
fn kq_subscribe_conn(mut el core.EventLoop, wake_fn core.WakeFn, sub_state voidptr) core.ConnHandle {
	mut w := unsafe { &KqWorker(el.reactor) }
	fd := el.client_fd
	if fd < 0 || fd >= w.conns.len {
		return core.ConnHandle{}
	}
	mut cs := w.conns[fd]
	if unsafe { cs == nil } || w.is_dead(cs) {
		return core.ConnHandle{}
	}
	// Only a taken-over connection, or one whose handler has just queued its
	// takeover: an HTTP/1.1 connection's byte stream belongs to its responses.
	if cs.takeover == unsafe { nil } && !core.takeover_pending() {
		return core.ConnHandle{}
	}
	if w.closed_q.cap == 0 {
		w.closed_q = []KqClosedNote{cap: 64} // once per worker; reused by every close
	}
	if !w.mbox_armed && w.mbox != unsafe { nil } {
		// Posts off: the worker's first subscription arms its mailbox, so
		// Server.shutdown() can reach it (.shutdown). Retried by the next
		// subscription if the wake event could not be added.
		w.mbox_armed = w.mbox.arm(w.kq)
	}
	if w.shutdown_seen && cs.wake_fn == unsafe { nil } {
		// This worker has delivered .shutdown already (a keep-alive connection
		// upgrading during the drain): the new subscription gets it too, once
		// its takeover is in, at the worker's next wake (on_mailbox_wake).
		w.late_shutdown << KqLateShutdown{
			fd:      fd
			conn_id: cs.conn_id
		}
		w.mbox.wake()
	}
	cs.wake_fn = wake_fn
	cs.sub_state = sub_state
	return core.ConnHandle{
		post:  if w.posts { kq_mailbox_post } else { unsafe { nil } }
		mbox:  voidptr(w.mbox)
		fd:    fd
		epoch: cs.conn_id
	}
}

// kq_wake_after_conn is core.EventLoop.wake_after on this worker.
@[direct_array_access]
fn kq_wake_after_conn(mut el core.EventLoop, ms int) bool {
	mut w := unsafe { &KqWorker(el.reactor) }
	fd := el.client_fd
	if fd < 0 || fd >= w.conns.len {
		return false
	}
	mut cs := w.conns[fd]
	if unsafe { cs == nil } || w.is_dead(cs) || cs.wake_fn == unsafe { nil } {
		return false
	}
	if ms <= 0 {
		if cs.wake_armed {
			w.cancel_wake_timer(mut cs)
		}
		return true
	}
	return w.arm_wake_timer(mut cs, fd, ms)
}

// arm_wake_timer arms (or moves) cs's wake_after timer, ms from now: a
// one-shot EVFILT_TIMER whose ident is the connection's id. A new generation
// each time, so the event of an earlier arming that was already read is not
// this one's. False when the kqueue refuses the timer.
fn (mut w KqWorker) arm_wake_timer(mut cs KqConn, fd int, ms int) bool {
	cs.wake_gen++
	if cs.wake_gen == 0 {
		cs.wake_gen = 1 // its udata is never nil
	}
	udata := (u64(cs.wake_gen) << 32) | u64(u32(fd))
	cs.wake_armed = kqueue.arm_timer(w.kq, cs.conn_id, ms, voidptr(udata)) == 0
	return cs.wake_armed
}

// cancel_wake_timer drops cs's wake_after timer. One that has just reported
// is gone already (the delete finds nothing), and its event, if it was read,
// is an earlier generation's.
fn (mut w KqWorker) cancel_wake_timer(mut cs KqConn) {
	cs.wake_armed = false
	cs.wake_gen++
	kqueue.delete_timer(w.kq, cs.conn_id)
}

// on_push_event is an event of one of this file's two filters (see the top):
// a connection's wake_after timer, or the mailbox's wake. The stop event
// (stop_darwin.c.v) comes here too: the worker's loop looks for what it says.
fn (mut w KqWorker) on_push_event(filter i16, ident u64, udata u64) {
	if filter == kqueue.evfilt_timer {
		w.on_wake_timer(ident, udata)
	} else if ident == kq_mailbox_ident {
		w.on_mailbox_wake()
	}
}

// on_wake_timer is a wake_after timer's event: its wake fn runs with
// .timeout, unless the event is stale (the connection closed, or re-armed or
// cancelled the timer, after the event was read).
@[direct_array_access]
fn (mut w KqWorker) on_wake_timer(conn_id u64, udata u64) {
	fd := int(udata & 0xffff_ffff)
	if fd >= w.conns.len {
		return
	}
	mut cs := w.conns[fd]
	if unsafe { cs == nil } || w.is_dead(cs) || cs.conn_id != conn_id || !cs.wake_armed
		|| cs.wake_gen != u32(udata >> 32) {
		return
	}
	cs.wake_armed = false // one-shot: it is gone
	w.deliver_wake(fd, mut cs, .timeout, 0, unsafe { nil }, 0)
}

// KqFlushNote is a connection that may be due .flushed (notify_flushed).
struct KqFlushNote {
	fd      int
	conn_id u64
}

// kq_wake_on_flush_conn is core.EventLoop.wake_on_flush on this worker.
@[direct_array_access]
fn kq_wake_on_flush_conn(mut el core.EventLoop) bool {
	mut w := unsafe { &KqWorker(el.reactor) }
	fd := el.client_fd
	if fd < 0 || fd >= w.conns.len {
		return false
	}
	mut cs := w.conns[fd]
	if unsafe { cs == nil } || w.is_dead(cs) || cs.wake_fn == unsafe { nil } {
		return false
	}
	if !cs.flush_asked {
		cs.flush_asked = true
		w.queue_flushed(fd, mut cs)
	}
	return true
}

fn (mut w KqWorker) queue_flushed(fd int, mut cs KqConn) {
	if cs.flush_queued {
		return
	}
	cs.flush_queued = true
	w.flush_q << KqFlushNote{
		fd:      fd
		conn_id: cs.conn_id
	}
}

// notify_flushed delivers .flushed to the connections queued so far that asked
// for it (flush_asked) and have nothing left to send. One that has leaves the
// queue, and is back in it when its last byte went out (on_writable). One that
// asks again in its wake is looked at in the next iteration, after a wait that
// does not block: a connection with much to send takes turns with the others.
// Once Server.shutdown() stopped the workers the rest is told nothing: their
// connections close with the worker.
@[direct_array_access]
fn (mut w KqWorker) notify_flushed() {
	n := w.flush_q.len
	for i in 0 .. n {
		if stdatomic.load_i64(&w.life.n) == life_ending {
			break
		}
		note := w.flush_q[i]
		mut cs := w.conns[note.fd]
		if unsafe { cs == nil } || w.is_dead(cs) || cs.conn_id != note.conn_id {
			continue
		}
		cs.flush_queued = false
		if !cs.flush_asked || cs.write_off < cs.write_buf.len || cs.file_remaining > 0 {
			continue
		}
		cs.flush_asked = false
		w.deliver_wake(note.fd, mut cs, .flushed, 0, unsafe { nil }, 0)
		if cs.eof && !w.is_dead(cs) && cs.conn_id == note.conn_id && !cs.close_after_flush
			&& cs.awaiting_fd < 0 {
			w.takeover_eof(note.fd, mut cs) // its client ended its side, and waits for the parts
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
//   .suspend, to .shutdown — the connection counts as in flight until it closes
//             (KqConn.drain_waits), and the rest as for .done;
//   else    — over the push watermark the connection is closed (a subscriber
//             that does not read); otherwise what was appended is flushed,
//             unless a flush is already waiting on EVFILT_WRITE, which sends it.
// Skipped (false) for a connection that is closing (close_after_flush) or not
// taken over (a subscription whose takeover never happened).
//
// A wake fn is the only app code that runs while its connection is parked
// (resume unparks first; handlers and ConnHandlers run unparked), so its
// watch calls are the only ones that can end that park under it:
//   • it closed the fd the connection is parked on and watches the number,
//     which is another file's now: the worker finds the file gone and closes
//     whoever was parked on it (retire_stale), this connection included.
//     Nothing of it is touched after that (wake_closed_conn). Not when the
//     fd's event is already in the batch being served (posts are delivered
//     before a batch's events): the new watch then queues behind the park
//     (join_watch, event_pending), and that event resumes the connection;
//   • its watches left the park without one (it watched the park's fd, then
//     another: the second watch ends the first, and the second is ended
//     below; or its re-arm was refused): nothing would resume the
//     connection, so it ends as for .close. This looks at the watch slot
//     (holds_watch), not at the kqueue registration, so it is no guarantee:
//     a wake fn that closes the park's fd and watches nothing, or only
//     another fd, leaves the slot naming the connection, which stays parked
//     on a closed file until its client leaves or its park deadline passes.
//     That is an app error, as closing any watched fd is, and a probe of the
//     registration on every wake of a parked connection is not worth it.
@[direct_array_access]
fn (mut w KqWorker) deliver_wake(fd int, mut cs KqConn, reason core.WakeReason, tag u64, data voidptr, data_len int) bool {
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
	if unsafe { voidptr(w.conns[fd]) != voidptr(cs) } {
		// The slot holds the dead mark: a watch of the wake fn closed the
		// connection. (A connection's first event comes from the loop, never
		// from inside this call, so no other state can be in the slot.)
		w.wake_closed_conn(fd, mut cs, el.last_watched)
		return true
	}
	if el.last_watched >= 0 && el.last_watched != cs.awaiting_fd {
		// A wake fn does not park: tear down a watch it armed.
		w.drop_watch(el.last_watched, fd)
	}
	mut ending := step == .close
	if step == .suspend && reason == .shutdown && !cs.drain_waits {
		cs.drain_waits = true
		stdatomic.add_i64(&w.inflight.n, 1)
	}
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
		w.begin_close(fd, mut cs)
		w.end_burst(fd, mut cs)
		return true
	}
	if kq_pending_own(cs) > w.push_watermark {
		w.close_conn(fd, mut cs) // not reading: no point flushing
		return true
	}
	if !parked_flush && cs.write_off < cs.write_buf.len && w.flush(fd, mut cs) < 0 {
		w.close_conn(fd, mut cs)
	}
	return true
}

// wake_closed_conn is deliver_wake's end when a watch of the wake fn closed
// the connection it ran for. close_conn has done everything a close does, so
// the connection is not closed, flushed or counted again. What is left is
// what the wake fn did afterwards, with a state that is in the pool by then:
// a watch it armed in the connection's name ends (on a caller-owned fd it
// stays as a tombstone, as any closed connection's does), and the bytes it
// appended go, with a buffer they grew past kq_write_buf_keep. Its fd number
// is not touched: it is closed, and may be another connection's already. A
// subscribe, a wake_after or a watch on that number after the close was
// refused (the dead mark: kq_subscribe_conn, kq_wake_after_conn,
// kqueue_async_register). Out of line: only an app that closes a watched fd
// gets here.
@[noinline]
fn (mut w KqWorker) wake_closed_conn(fd int, mut cs KqConn, armed int) {
	if armed >= 0 {
		w.drop_watch(armed, fd)
	}
	unsafe {
		cs.write_buf.len = 0
	}
	kq_trim_buf(mut cs.write_buf, kq_write_buf_keep, if w.tls_cfg == unsafe { nil } {
		kq_write_buf_cap
	} else {
		kq_tls_write_buf_cap
	})
}

// holds_watch reports whether connection fd still has a watch on ext_fd, the
// fd it is parked on: as the head there, or queued behind it. By the watch
// slot: whether the kqueue still holds the fd's registration is not probed.
@[direct_array_access]
fn (w &KqWorker) holds_watch(ext_fd int, fd int) bool {
	return ext_fd < w.watches.len
		&& (w.watches[ext_fd].client_fd == fd || w.queued_slot(ext_fd, fd) >= 0)
}

// drain_mailbox delivers up to kq_mailbox_drain_max posts, in order. A post
// goes to its connection only if that is still the connection the handle was
// taken for (same id), still subscribed and not closing; otherwise it is
// dropped and counted as stale. Each slot is freed after its delivery: the
// wake fn's post_data() is a view into it. Once Server.shutdown() stopped the
// workers what is left is not delivered: a ring of slow wake fns would run long
// past the grace.
@[direct_array_access]
fn (mut w KqWorker) drain_mailbox() {
	mut m := w.mbox
	for n := 0; n < kq_mailbox_drain_max && m.ready() && stdatomic.load_i64(&w.life.n) != life_ending; n++ {
		pos := m.head
		mut slot := unsafe { &m.slots[int(pos & m.mask)] }
		fd := slot.fd
		mut delivered := false
		if fd >= 0 && fd < w.conns.len {
			mut cs := w.conns[fd]
			if unsafe { cs != nil } && !w.is_dead(cs) && cs.conn_id == slot.epoch {
				delivered = w.deliver_wake(fd, mut cs, .posted, slot.tag, unsafe { &slot.data[0] },
					slot.len)
			}
		}
		stdatomic.add_u64(if delivered { &m.delivered } else { &m.stale }, 1)
		stdatomic.store_u64(&slot.seq, pos + m.mask + 1) // free the slot for the next lap
		m.head = pos + 1
	}
}

// on_mailbox_wake handles the mailbox's wake event (the drain at the top of
// every loop iteration takes the posts): deliver .shutdown once
// Server.shutdown() has signalled (kq_sig_signalled), or came before the
// mailbox was armed (kq_sig_early, a wake arm triggered itself), and
// afterwards to the connections that subscribed since (kq_subscribe_conn
// triggered it).
fn (mut w KqWorker) on_mailbox_wake() {
	if w.shutdown_seen {
		if w.late_shutdown.len > 0 {
			w.deliver_late_shutdown()
		}
		return
	}
	sig := stdatomic.load_u64(&w.mbox.state)
	if sig == kq_sig_signalled || sig == kq_sig_early {
		w.shutdown_seen = true
		w.deliver_shutdown()
		if sig == kq_sig_signalled {
			stdatomic.add_i64(&w.inflight.n, -1) // kq_mailbox_signal_shutdown's count
		}
	}
}

// deliver_shutdown wakes every subscribed connection with .shutdown, so it
// can say goodbye (a WebSocket close 1001) before the process exits.
@[direct_array_access]
fn (mut w KqWorker) deliver_shutdown() {
	for fd in 0 .. w.conns.len {
		mut cs := w.conns[fd]
		if unsafe { cs != nil } && !w.is_dead(cs) && cs.wake_fn != unsafe { nil } {
			w.deliver_wake(fd, mut cs, .shutdown, 0, unsafe { nil }, 0)
		}
	}
}

// deliver_late_shutdown wakes, with .shutdown, the connections that
// subscribed after this worker delivered it (kq_subscribe_conn), each still
// the same connection and still subscribed. No in-flight count of its own:
// shutdown() may have returned already.
@[direct_array_access]
fn (mut w KqWorker) deliver_late_shutdown() {
	for i := 0; i < w.late_shutdown.len; i++ {
		note := w.late_shutdown[i]
		if note.fd < w.conns.len {
			mut cs := w.conns[note.fd]
			if unsafe { cs != nil } && !w.is_dead(cs) && cs.conn_id == note.conn_id
				&& cs.wake_fn != unsafe { nil } {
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
fn (mut w KqWorker) queue_closed(mut cs KqConn) {
	if cs.wake_armed {
		w.cancel_wake_timer(mut cs)
	}
	w.closed_q << KqClosedNote{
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
// watches. The last calls of the waits that ended (.cancelled) are in the same
// queue: one that ended with its connection comes before that .closed. Called
// before the worker waits again.
@[direct_array_access]
fn (mut w KqWorker) notify_closed() {
	for i := 0; i < w.closed_q.len; i++ {
		note := w.closed_q[i]
		unsafe {
			w.scratch.len = 0
		}
		mut el := core.EventLoop{
			loop_fd:  w.kq
			reactor:  unsafe { voidptr(w) }
			register: core.reject_register
			reason:   if note.cancelled {
				core.WakeReason.cancelled
			} else {
				core.WakeReason.closed
			}
			conn_id:  note.conn_id
		}
		core.set_queue_file_allowed(false)
		call_wake(note.wake_fn, mut w.scratch, -1, false, note.sub_state, w.state, mut el)
		core.set_queue_file_allowed(true)
		w.drop_queued_takeover()
		if note.stranded >= 0 {
			mut cs := w.conns[note.stranded]
			if unsafe { cs != nil } && !w.is_dead(cs) && cs.conn_id == note.conn_id {
				w.close_conn(note.stranded, mut cs)
			}
		}
	}
	unsafe {
		w.closed_q.len = 0
	}
}
