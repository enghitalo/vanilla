module backend_epoll

// Subscriptions on the epoll worker (vanilla#230): a taken-over
// connection registers a wake fn (core.EventLoop.subscribe) that this worker
// calls between client bursts for every event that is not a client byte —
// a post from any thread through the worker's mailbox (mailbox_linux.c.v),
// its wake_after timer (the park-deadline heap, timer_wake), the server's
// shutdown, and, last, its close. The connection stays in takeover mode the
// whole time: it keeps reading client frames, it is not parked (it holds no
// in-flight count, so Server.shutdown(grace) does not wait for it, except for
// what its ConnHandler answered: count_response), and the wake fn runs on the
// same thread as its ConnHandler, never at the same time.
//
// A ConnHandle carries the fd and the worker's close stamp for it
// (PlainState.closed_at, the generation every close of the number moves), so
// a post for a connection that is gone, its number maybe reused, is dropped
// here and counted (Mailbox.stale), never delivered to the new owner.
import core
import epoll
import sync.stdatomic

#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int

// push_default_watermark bounds what a pushed connection may have pending
// (ServerConfig.push_watermark_bytes, 0 = this): a wake fn that leaves more
// unsent closes it. A subscriber that stops reading would otherwise grow its
// write buffer without bound — no write timeout is armed by default.
const push_default_watermark = 1024 * 1024

// ClosedNote is a .closed notification due: the subscription that ended, and
// its connection's id (core.EventLoop.conn_id). Or, with `cancelled`, a
// .cancelled one: a watch_fd_stream wait's last call (stream_watch_linux.c.v).
struct ClosedNote {
	wake_fn   core.WakeFn = unsafe { nil }
	sub_state voidptr
	conn_id   u64
	stranded  int = -1 // .cancelled: the connection to close after it (strand_wait), if it is still conn_id's
	cancelled bool
}

// LateShutdown is a connection that subscribed after its worker delivered
// .shutdown: it is due one too (deliver_late_shutdown), if it is still the
// same connection (its close stamp) by then.
struct LateShutdown {
	fd    int
	epoch u64
}

const conn_hooks = core.ConnHooks{
	subscribe:  subscribe_conn
	wake_after: wake_after_conn
	on_flush:   wake_on_flush_conn
	watch:      watch_stream
}

// conn_loop is the EventLoop a handler, ConnHandler, continuation or wake fn
// of connection fd runs with; conn_id is the connection's (ConnState).
@[inline]
fn conn_loop(mut reactor Reactor, epoll_fd int, fd int, conn_id u64) core.EventLoop {
	return core.EventLoop{
		client_fd:  fd
		loop_fd:    epoll_fd
		reactor:    unsafe { voidptr(&reactor) }
		register:   register_watch
		conn_hooks: unsafe { &conn_hooks }
		conn_id:    conn_id
	}
}

// stamp_of is fd's close stamp: the generation a ConnHandle records.
@[direct_array_access; inline]
fn (st &PlainState) stamp_of(fd int) u64 {
	return if fd < st.closed_at.len { st.closed_at[fd] } else { u64(0) }
}

// subscribe_conn is core.EventLoop.subscribe on this worker (core.ConnHooks).
fn subscribe_conn(mut el core.EventLoop, wake_fn core.WakeFn, sub_state voidptr) core.ConnHandle {
	mut r := unsafe { &Reactor(el.reactor) }
	fd := el.client_fd
	if r.st == unsafe { nil } || fd < 0 || fd >= r.st.conns.len {
		return core.ConnHandle{}
	}
	mut st := r.st
	mut cs := st.conns[fd]
	if unsafe { cs == nil } {
		return core.ConnHandle{}
	}
	// Only a taken-over connection, or one whose handler has just queued its
	// takeover: an HTTP/1.1 connection's byte stream belongs to its responses.
	if cs.takeover == unsafe { nil } && !core.takeover_pending() {
		return core.ConnHandle{}
	}
	if st.closed_q.cap == 0 {
		st.closed_q = []ClosedNote{cap: 64} // once per worker; reused by every close
	}
	if !st.mbox_armed && st.mbox != unsafe { nil } {
		// Posts off: the worker's first subscription arms its mailbox, so
		// Server.shutdown() can reach it (.shutdown). Retried by the next
		// subscription if no eventfd could be made.
		st.mbox_armed = st.mbox.arm(el.loop_fd)
		wake := st.mbox.wake_fd
		if st.mbox_armed && wake < r.watches.len && r.watches[wake].active
			&& !r.waits_on(wake, fd) {
			// The eventfd took the number of a watch fd the app closed under
			// its slot (#342), which would get its wakes: see register_watch.
			r.retire_stale(el.loop_fd, wake)
		}
	}
	if st.shutdown_seen && cs.wake_fn == unsafe { nil } {
		// This worker has delivered .shutdown already (a keep-alive connection
		// upgrading during the drain): the new subscription gets it too, once
		// its takeover is in, at the worker's next wake (on_mailbox_wake).
		st.late_shutdown << LateShutdown{
			fd:    fd
			epoch: st.stamp_of(fd)
		}
		one := u64(1)
		C.vanilla_write(st.mbox.wake_fd, &one, 8)
	}
	cs.wake_fn = wake_fn
	cs.sub_state = sub_state
	return core.ConnHandle{
		post:  if st.posts { mailbox_post } else { unsafe { nil } }
		mbox:  voidptr(st.mbox)
		fd:    fd
		epoch: st.stamp_of(fd)
	}
}

// wake_after_conn is core.EventLoop.wake_after on this worker.
fn wake_after_conn(mut el core.EventLoop, ms int) bool {
	mut r := unsafe { &Reactor(el.reactor) }
	fd := el.client_fd
	if r.st == unsafe { nil } || fd < 0 || fd >= r.st.conns.len {
		return false
	}
	mut st := r.st
	mut cs := st.conns[fd]
	if unsafe { cs == nil } || cs.wake_fn == unsafe { nil } {
		return false
	}
	if ms <= 0 {
		if cs.wake_timer >= 0 {
			st.cancel_wake_timer(mut cs)
		}
		return true
	}
	st.arm_wake_timer(mut cs, fd, ms)
	return true
}

// FlushNote is a connection that may be due .flushed (notify_flushed).
struct FlushNote {
	fd      int
	conn_id u64
}

// wake_on_flush_conn is core.EventLoop.wake_on_flush on this worker.
fn wake_on_flush_conn(mut el core.EventLoop) bool {
	mut r := unsafe { &Reactor(el.reactor) }
	fd := el.client_fd
	if r.st == unsafe { nil } || fd < 0 || fd >= r.st.conns.len {
		return false
	}
	mut st := r.st
	mut cs := st.conns[fd]
	if unsafe { cs == nil } || cs.wake_fn == unsafe { nil } {
		return false
	}
	if cs.flush_fd < 0 {
		cs.flush_fd = fd
		st.queue_flushed(mut cs)
	}
	return true
}

fn (mut st PlainState) queue_flushed(mut cs ConnState) {
	if cs.flush_queued {
		return
	}
	cs.flush_queued = true
	st.has_notes = true
	st.flush_q << FlushNote{
		fd:      cs.flush_fd
		conn_id: cs.conn_id
	}
}

// notify_flushed delivers .flushed to the connections queued so far that asked
// for it (flush_fd) and have nothing left to send. One that has leaves the
// queue, and is back in it when its last byte went out (end_write_wait). One
// that asks again in its wake is looked at in the next iteration, after a wait
// that does not block: a connection with much to send takes turns with the
// others. Once Server.shutdown() stopped the workers the rest is told nothing:
// their connections close with the worker.
@[direct_array_access]
fn notify_flushed(mut reactor Reactor, epoll_fd int, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, state voidptr, stop &core.Counter) {
	n := st.flush_q.len
	for i in 0 .. n {
		if stdatomic.load_i64(&stop.n) < 0 {
			break
		}
		note := st.flush_q[i]
		mut cs := st.conns[note.fd]
		if unsafe { cs == nil } || cs.conn_id != note.conn_id {
			continue
		}
		cs.flush_queued = false
		if cs.flush_fd < 0 || cs.write_off < cs.write_buf.len || cs.file_remaining > 0 {
			continue
		}
		cs.flush_fd = -1
		deliver_wake(mut reactor, epoll_fd, note.fd, .flushed, 0, unsafe { nil }, 0, limits,
			counter, active_conns, mut st, mut cs, state)
		if cs.conn_id != note.conn_id || cs.close_after_flush || cs.takeover == unsafe { nil } {
			continue // gone, closing, or an HTTP request's: no .flushed ends its wait
		}
		if cs.awaiting_fd < 0 {
			if cs.eof {
				takeover_eof(epoll_fd, note.fd, limits, active_conns, mut st, mut cs)
			}
		} else if cs.flush_fd < 0 && (cs.fin || cs.eof) && cs.awaiting_fd != note.fd {
			// That was the last part, and its client has ended its side: the
			// connection closes, and the wait ends without its continuation. The
			// FIN may be unread, behind frames that found the buffer full.
			read_while_parked(mut reactor, epoll_fd, note.fd, limits, active_conns, mut st, mut
				cs)
		}
	}
	// The ones queued meanwhile move up: the queue keeps its buffer.
	rest := st.flush_q.len - n
	for i in 0 .. rest {
		st.flush_q[i] = st.flush_q[n + i]
	}
	unsafe {
		st.flush_q.len = rest
	}
}

// deliver_wake runs connection fd's wake fn for `reason` (.posted with the
// post's tag and data view, .timeout, .flushed, .shutdown) and carries out its step:
//   .close  — what it appended goes out, then the connection closes
//             (flush_then_close, as for any other .close);
//   .suspend, to .shutdown — the connection counts as in flight until it closes
//             (ConnState.drain_waits), and the rest as for .done;
//   else    — over the push watermark (pending_own) the connection is closed
//             (a subscriber that does not read); otherwise what was appended
//             is flushed, unless a flush is already parked on EPOLLOUT, which
//             sends it.
// Skipped (false) for a connection that is closing (close_after_flush) or not
// taken over (a subscription whose takeover never happened).
//
// A wake fn is the only app code that runs while its own connection is parked
// (resumes unpark first; handlers and ConnHandlers run unparked), so its watch
// calls are the only ones that can end that park under it:
//   • it closed the fd the connection is parked on, and gives the number,
//     another file's now, to a clientless watch: the runtime closes whoever
//     was parked on the old file (retire_stale), this connection included.
//     Nothing of it is touched after that (wake_closed_conn, #416);
//   • its watches left the park without one (it watched the park's fd, then
//     another, which ends the first; or its re-arm was refused): nothing would
//     resume the connection, so it ends as for .close. This looks at the
//     watch entry, not at the epoll set: a wake fn that closes the park's fd
//     and does not watch the number again leaves the connection parked on a
//     closed file until its client leaves or its park deadline passes.
fn deliver_wake(mut reactor Reactor, epoll_fd int, fd int, reason core.WakeReason, tag u64, data voidptr, data_len int, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, mut cs ConnState, state voidptr) bool {
	if cs.wake_fn == unsafe { nil } || cs.takeover == unsafe { nil } || cs.close_after_flush {
		return false
	}
	stdatomic.add_i64(&counter.n, 1) // running app code counts as in flight
	defer {
		stdatomic.add_i64(&counter.n, -1)
	}
	parked_flush := cs.write_off < cs.write_buf.len
	mut el := conn_loop(mut reactor, epoll_fd, fd, cs.conn_id)
	el.reason = reason
	el.post_tag = tag
	el.post_ptr = data
	el.post_len = data_len
	core.set_queue_file_allowed(false) // no file from a wake fn: it writes its bytes
	step := call_wake(cs.wake_fn, mut cs.write_buf, fd, false, cs.sub_state, state, mut el)
	core.set_queue_file_allowed(true)
	if _ := core.take_queued_takeover() {
	}
	if unsafe { voidptr(st.conns[fd]) != voidptr(cs) } {
		// A watch of the wake fn closed the connection. (No other state can be
		// in the slot: only the worker loop makes one.)
		wake_closed_conn(mut reactor, epoll_fd, fd, mut cs, el.last_watched)
		return true
	}
	if el.last_watched >= 0 && el.last_watched != cs.awaiting_fd {
		// A wake fn does not park: tear down a watch it armed.
		detach_rejected_watch(mut reactor, epoll_fd, el.last_watched, fd)
	}
	mut ending := step == .close
	if step == .suspend && reason == .shutdown && !cs.drain_waits {
		cs.drain_waits = true
		stdatomic.add_i64(&st.inflight.n, 1)
	}
	if cs.awaiting_fd >= 0 && !reactor.holds_watch(cs.awaiting_fd, fd) {
		// Unparked first, so that the close leaves the number alone: it may be
		// another watch's by now.
		unpark_conn(mut st, mut cs)
		ending = true
	}
	// What a wake fn writes is no response: if it has to wait, the drain of
	// Server.shutdown() does not wait for it (count_response). A stream has no
	// end, and a subscriber that stopped reading would hold the drain for the
	// whole grace.
	if parked_flush {
		cs.resp_seen = cs.write_buf.len
		if ending {
			flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
		} else if pending_own(cs) > st.push_watermark {
			close_conn(epoll_fd, fd, active_conns, mut st) // not reading: no point flushing
		} else if el.last_watched == fd && cs.awaiting_fd == fd {
			// It made the watch that its connection is parked on again, on the
			// client's own socket, which is registered for the watch's event alone
			// now: the flush asks for room again (#467).
			epoll.mod_fd_in_epoll(epoll_fd, fd, client_in() | u32(C.EPOLLOUT))
		}
		return true // else the parked flush sends it
	}
	if ending {
		if cs.streams.len > 0 {
			end_waits(mut reactor, epoll_fd, fd, mut cs)
		}
		begin_close(mut st, mut cs) // what was appended goes out, then the close
	} else if pending_own(cs) > st.push_watermark {
		close_conn(epoll_fd, fd, active_conns, mut st)
		return true
	} else if cs.write_off >= cs.write_buf.len {
		return true
	}
	if flush_batch(epoll_fd, fd, limits, active_conns, mut st, mut cs) && cs.write_counted {
		cs.resp_end = 0 // nothing waited before it: all that waits is the wake fn's
		count_response(mut st, mut cs)
	}
	return true
}

// wake_closed_conn is deliver_wake's end when a watch of the wake fn closed
// the connection it ran for. close_conn has done everything a close does, so
// the connection is not closed, flushed or counted again. What is left is what
// the wake fn did with a state that is in the pool by then: a watch it armed
// in the connection's name ends, and the bytes it appended go, or the next
// connection to take the state would send them to its own client. Its fd number
// is not touched: it may be another connection's already, on this worker or on
// another. Out of line: only an app that closes a watched fd gets here.
@[noinline]
fn wake_closed_conn(mut reactor Reactor, epoll_fd int, fd int, mut cs ConnState, armed int) {
	if armed == fd {
		// A watch on its own number: only the record goes, never the fd. If it is
		// still registered, its first event finds no watch and the loop detaches it.
		reactor.reactor_clear(fd)
	} else if armed >= 0 && reactor.holds_watch(armed, fd) {
		// Not when the number is another watch's by now: the background one that
		// closed the connection, made after a re-arm of the park.
		detach_rejected_watch(mut reactor, epoll_fd, armed, fd)
	}
	unsafe {
		cs.write_buf.len = 0
	}
}

// holds_watch reports whether connection fd still has a live watch on ext_fd,
// the fd it is parked on: the single one there, or a slot in its queue.
@[direct_array_access]
fn (r &Reactor) holds_watch(ext_fd int, fd int) bool {
	return ext_fd < r.watches.len && r.watches[ext_fd].active && r.waits_on(ext_fd, fd)
}

// drain_mailbox delivers up to mailbox_drain_max posts, in order. A post goes
// to its connection only if that is still the connection the handle was taken
// for (same close stamp), still subscribed and not closing; otherwise it is
// dropped and counted as stale. Each slot is freed after its delivery: the
// wake fn's post_data() is a view into it. Once Server.shutdown() stopped the
// workers what is left is not delivered: a ring of slow wake fns would run long
// past the grace (#460).
@[direct_array_access]
fn drain_mailbox(mut reactor Reactor, epoll_fd int, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, state voidptr, stop &core.Counter) {
	mut m := st.mbox
	for n := 0; n < mailbox_drain_max && m.ready() && stdatomic.load_i64(&stop.n) >= 0; n++ {
		pos := m.head
		mut slot := unsafe { &m.slots[int(pos & m.mask)] }
		fd := slot.fd
		mut delivered := false
		if fd >= 0 && fd < st.conns.len && st.stamp_of(fd) == slot.epoch {
			mut cs := st.conns[fd]
			if unsafe { cs != nil } {
				delivered = deliver_wake(mut reactor, epoll_fd, fd, .posted, slot.tag, unsafe { &slot.data[0] },
					slot.len, limits, counter, active_conns, mut st, mut cs, state)
			}
		}
		stdatomic.add_u64(if delivered { &m.delivered } else { &m.stale }, 1)
		stdatomic.store_u64(&slot.seq, pos + m.mask + 1) // free the slot for the next lap
		m.head = pos + 1
	}
}

// on_mailbox_wake handles the mailbox eventfd's event: reset it (the drain at
// the top of every loop iteration takes the posts), and deliver .shutdown
// once Server.shutdown() has signalled (sig_signalled), or came before the
// mailbox was armed (sig_early, a wake arm wrote itself), and afterwards to
// the connections that subscribed since (subscribe_conn wrote it).
fn on_mailbox_wake(mut reactor Reactor, epoll_fd int, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, state voidptr) {
	mut n := u64(0)
	C.vanilla_read(st.mbox.wake_fd, &n, 8)
	if st.shutdown_seen {
		if st.late_shutdown.len > 0 {
			deliver_late_shutdown(mut reactor, epoll_fd, limits, counter, active_conns, mut
				st, state)
		}
		return
	}
	sig := stdatomic.load_u64(&st.mbox.state)
	if sig == sig_signalled || sig == sig_early {
		st.shutdown_seen = true
		deliver_shutdown(mut reactor, epoll_fd, limits, counter, active_conns, mut st, state)
		if sig == sig_signalled {
			stdatomic.add_i64(&counter.n, -1) // mailbox_signal_shutdown's count
		}
	}
}

// deliver_shutdown wakes every subscribed connection with .shutdown, so it
// can say goodbye (a WebSocket close 1001) before the process exits.
@[direct_array_access]
fn deliver_shutdown(mut reactor Reactor, epoll_fd int, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, state voidptr) {
	for fd in 0 .. st.conns.len {
		mut cs := st.conns[fd]
		if unsafe { cs != nil } && cs.wake_fn != unsafe { nil } {
			deliver_wake(mut reactor, epoll_fd, fd, .shutdown, 0, unsafe { nil }, 0, limits,
				counter, active_conns, mut st, mut cs, state)
		}
	}
}

// deliver_late_shutdown wakes, with .shutdown, the connections that subscribed
// after this worker delivered it (subscribe_conn), each still the same
// connection and still subscribed. No in-flight count: shutdown() may have
// returned already.
@[direct_array_access]
fn deliver_late_shutdown(mut reactor Reactor, epoll_fd int, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, state voidptr) {
	for i := 0; i < st.late_shutdown.len; i++ {
		note := st.late_shutdown[i]
		if note.fd < st.conns.len && st.stamp_of(note.fd) == note.epoch {
			mut cs := st.conns[note.fd]
			if unsafe { cs != nil } && cs.wake_fn != unsafe { nil } {
				deliver_wake(mut reactor, epoll_fd, note.fd, .shutdown, 0, unsafe { nil }, 0,
					limits, counter, active_conns, mut st, mut cs, state)
			}
		}
	}
	unsafe {
		st.late_shutdown.len = 0
	}
}

// queue_closed ends cs's subscription as its connection closes (close_conn):
// its wake fn gets .closed at the end of this loop iteration (notify_closed),
// and its timer goes. Into a queue that is reused, so a close allocates
// nothing once it has grown to the most closes one iteration has seen.
@[inline]
fn (mut st PlainState) queue_closed(mut cs ConnState) {
	if cs.wake_timer >= 0 {
		st.cancel_wake_timer(mut cs)
	}
	st.has_notes = true
	st.closed_q << ClosedNote{
		wake_fn:   cs.wake_fn
		sub_state: cs.sub_state
		conn_id:   cs.conn_id
	}
	cs.wake_fn = unsafe { nil }
	cs.sub_state = unsafe { nil }
	cs.flush_fd = -1
	cs.flush_queued = false
}

// run_notes ends an iteration that queued notes, before the worker waits again:
// .flushed first, since a wake may close its connection. True when some asked to
// be told again: the next wait does not block.
@[noinline]
fn run_notes(mut reactor Reactor, epoll_fd int, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, state voidptr, stop &core.Counter) bool {
	if st.flush_q.len > 0 {
		notify_flushed(mut reactor, epoll_fd, limits, counter, active_conns, mut st, state,
			stop)
	}
	// Subscriptions that ended this iteration, whatever closed them.
	if st.closed_q.len > 0 {
		notify_closed(mut reactor, epoll_fd, mut st, state)
	}
	st.has_notes = st.flush_q.len > 0
	return st.has_notes
}

// notify_closed runs the .closed notifications queued this iteration, after
// every close of it: each wake fn exactly once, with a scratch response, no
// connection (ready_fd -1, but the closed connection's conn_id) and no
// watches. The last calls of the waits that ended (.cancelled) are in the same
// queue: one that ended with its connection comes before that .closed. Called
// before the worker waits again.
@[direct_array_access]
fn notify_closed(mut reactor Reactor, epoll_fd int, mut st PlainState, state voidptr) {
	for i := 0; i < st.closed_q.len; i++ {
		note := st.closed_q[i]
		unsafe {
			reactor.scratch.len = 0
		}
		mut el := core.EventLoop{
			loop_fd:  epoll_fd
			reactor:  unsafe { voidptr(&reactor) }
			register: core.reject_register
			reason:   if note.cancelled {
				core.WakeReason.cancelled
			} else {
				core.WakeReason.closed
			}
			conn_id:  note.conn_id
		}
		core.set_queue_file_allowed(false)
		call_wake(note.wake_fn, mut reactor.scratch, -1, false, note.sub_state, state, mut el)
		core.set_queue_file_allowed(true)
		if _ := core.take_queued_takeover() {
		}
		if note.stranded >= 0 {
			cs := st.conns[note.stranded]
			if unsafe { cs != nil } && cs.conn_id == note.conn_id {
				close_client(mut reactor, epoll_fd, note.stranded, st.active_conns, mut st)
			}
		}
	}
	unsafe {
		st.closed_q.len = 0
	}
}

// discard_while_closing reads and drops what a closing connection
// (close_after_flush: its last bytes still going out, or out, and its client's
// end awaited, close_drained) receives: nothing more reaches its handler or
// ConnHandler, and unread bytes would turn the close into a reset that can cut
// those last bytes off. Closes on error, and on EOF once nothing is left to send:
// a peer that half-closed still reads (RFC 9112 §9.6), so with bytes owed
// handle_writable_plain sends them, then closes. One event drops discard_most
// bytes: what is left is reported again, after the other connections' events.
@[noinline]
fn discard_while_closing(epoll_fd int, fd int, active_conns &core.Counter, mut st PlainState, mut cs ConnState) {
	unsafe {
		cs.read_buf.len = 0
	}
	owes := cs.write_off < cs.write_buf.len || cs.file_remaining > 0 || cs.tls_ending
	got := discard(fd, mut cs, discard_most)
	if got == 2 {
		epoll.mod_fd_in_epoll(epoll_fd, fd, if owes {
			client_in() | u32(C.EPOLLOUT)
		} else {
			client_in()
		})
	} else if got < 0 || (got == 0 && !owes) {
		close_conn(epoll_fd, fd, active_conns, mut st)
	}
}
