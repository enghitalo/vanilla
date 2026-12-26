// Waits that do not park their connection, on the kqueue worker
// (core/stream_watch.v has the contract; vanilla#141). The counterpart of
// backend_epoll/stream_watch_linux.c.v.
//
// A wait is in two places while it is open: a place on its fd, at the head or
// behind it (KqSlot, watch_queue_darwin.c.v), and an entry in its connection's
// list (KqConn.streams). Whatever ends it takes the entry off the list; what
// becomes of the place depends on the fd:
//   - its run gives the place up before the continuation is called, and a
//     registration during the run takes it again, at the head;
//   - cancelled, or its connection closed: the place of a wait alone on a fd of
//     its own goes, with the fd, and .cancelled is queued. On a persistent fd,
//     or with others there, it stays as a tombstone (kq_watch_dead_wait), which
//     keeps the replies in step; its run is the last call.
// The connection of an open wait is therefore open, and its number is its own.
// A tombstone's may be anybody's by now, and is never looked up.
//
// Requests that parked, of this connection or another, may wait on the same
// fd: a database pool serves both. What looks for one of those by its
// connection's number never finds a wait, whose client_fd is one of the
// kq_watch_ constants.

module server

import core
import kqueue
import sync.stdatomic
import time

// KqWait is an open wait, in its connection's list.
struct KqWait {
mut:
	fd    int     // the fd its place is on
	timer int     // its deadline's entry in KqWorker.timers, -1 = none
	key   voidptr // the payload: what names it on the connection
}

// kq_max_stream_waits is how many waits one connection may have open: the epoll
// worker's bound.
const kq_max_stream_waits = 1 << 16

// What a registration may do with the payload whose continuation runs now
// (KqWorker.wait_run).
const kq_run_none = u8(0) // no wait's continuation runs
const kq_run_ready = u8(1) // it has no place: a new one, which on the same fd is at the head again
const kq_run_expired = u8(2) // .timeout, and its place is a tombstone's already, which on the same fd is live again
const kq_run_orphan = u8(3) // a tombstone's: only the same wait can be registered, as a tombstone

// kq_orphan_hooks: a dead wait has no connection to subscribe, or to wake.
const kq_orphan_hooks = core.ConnHooks{
	watch: kq_watch_stream
}

// kq_watch_stream is core.EventLoop.watch_fd_stream on this worker and, with a
// nil continuation, cancel_stream (core.ConnHooks).
@[direct_array_access]
fn kq_watch_stream(mut el core.EventLoop, ext_fd int, interest core.WatchInterest, cont core.WakeFn, key voidptr, opts core.StreamWatch) bool {
	mut w := unsafe { &KqWorker(el.reactor) }
	own := w.wait_run != kq_run_none && key == w.wait_key
	writable := interest == .writable
	if w.wait_run == kq_run_orphan {
		if cont == unsafe { nil } || !own || ext_fd != w.wait_fd {
			return false
		}
		if w.wait_again {
			// Twice in one run: still one wait.
			if w.join_fd(ext_fd, writable, true) != .queued {
				return false
			}
			w.watches[ext_fd].cont = cont
			w.watches[ext_fd].writable = writable
			return true
		}
		if !w.arm_again(ext_fd, writable, w.watches[ext_fd].client_fd != kq_watch_free) {
			return false
		}
		w.take_place(ext_fd, KqSlot{
			client_fd: kq_watch_dead_wait
			writable:  writable
			cont:      cont
			udata:     key
		}, true, true)
		w.wait_again = true
		return true
	}
	// One that closed in this very call is the dead mark: no waits, no takeover.
	fd := el.client_fd
	mut cs := w.conns[fd]
	i := cs.wait_index(key)
	if cont == unsafe { nil } {
		if i >= 0 {
			w.end_wait(fd, mut cs, i)
		}
		return false
	}
	if ext_fd < 0 || w.is_conn(ext_fd) || cs.takeover == unsafe { nil } || cs.close_after_flush
		|| (cs.stranded && w.is_over(cs, key)) {
		return false
	}
	if i >= 0 || (own && w.wait_run == kq_run_expired) {
		// It has its place, open or a tombstone: this updates it. Not on another
		// fd, where it has none: a tombstone's payload is owed the reply of its
		// own. Nor if the app closed the fd under it.
		mut place := w.wait_place(ext_fd, fd, key, if i >= 0 {
			kq_watch_wait
		} else {
			kq_watch_dead_wait
		})
		if place == unsafe { nil } {
			return false
		}
		leads := voidptr(place) == unsafe { voidptr(&w.watches[ext_fd].KqSlot) }
		if w.join_fd(ext_fd, writable, leads) != .queued {
			return false
		}
		place.writable = writable
		place.cont = cont
		place.client_fd = kq_watch_wait
		if opts.persistent {
			w.watches[ext_fd].persistent = true
		}
		if i >= 0 {
			w.arm_wait_timer(mut cs, fd, i, opts.timeout_ms)
		} else {
			w.open_wait(mut cs, fd, ext_fd, key, opts.timeout_ms)
		}
		return true
	}
	if cs.streams.len >= kq_max_stream_waits {
		return false
	}
	if ext_fd >= w.watches.len {
		w.grow_watches(ext_fd)
	}
	again := own && ext_fd == w.wait_fd
	if ext_fd == w.run_src && w.gave_up(ext_fd) {
		// The fd of the park whose continuation runs, which is done with it.
		w.watches[ext_fd].client_fd = kq_watch_free
	}
	if w.watches[ext_fd].client_fd != kq_watch_free
		&& (!opts.persistent || !w.watches[ext_fd].persistent)
		&& !w.closed_under(ext_fd) {
		return false // one wait's own fd, and another's: whose would it be to close?
	}
	mut armed := false
	if w.watches[ext_fd].client_fd != kq_watch_free && !again {
		match w.join_fd(ext_fd, writable, false) {
			.queued {
				armed = true
			}
			.refused {
				return false
			}
			.fresh {
				w.retire_stale(ext_fd)
				if unsafe { voidptr(w.conns[fd]) != voidptr(cs) } {
					return false // this very connection was parked on the closed file
				}
				if ext_fd == w.run_src {
					w.run_src = -1 // the park's own run closed it (gave_up)
				}
			}
		}
	}
	if !armed && !w.arm_again(ext_fd, writable, w.watches[ext_fd].client_fd != kq_watch_free) {
		return false
	}
	if unsafe { voidptr(w.conns[fd]) != voidptr(cs) } {
		return false // as above, by its own run
	}
	w.take_place(ext_fd, KqSlot{
		client_fd: kq_watch_wait
		conn:      fd
		writable:  writable
		cont:      cont
		udata:     key
	}, opts.persistent, again)
	w.open_wait(mut cs, fd, ext_fd, key, opts.timeout_ms)
	return true
}

// take_place gives a wait its place on ext_fd: the last one, or the head's when
// it had that before its run.
@[direct_array_access]
fn (mut w KqWorker) take_place(ext_fd int, slot KqSlot, persistent bool, at_head bool) {
	if w.watches[ext_fd].client_fd == kq_watch_free {
		w.watches[ext_fd].KqSlot = slot
		w.watches[ext_fd].persistent = persistent
		return
	}
	if persistent {
		w.watches[ext_fd].persistent = true
	}
	if !at_head {
		w.watches[ext_fd].queue << slot
		return
	}
	head := w.watches[ext_fd].KqSlot
	w.watches[ext_fd].queue << head
	n := w.watches[ext_fd].queue.len
	if n > 1 {
		// Not array.insert: V copies its argument to the heap, at every call.
		unsafe {
			q := &w.watches[ext_fd].queue[0]
			vmemmove(&q[1], q, (n - 1) * int(sizeof(KqSlot)))
			q[0] = head
		}
	}
	w.watches[ext_fd].KqSlot = slot
}

// wait_place finds a wait's place on ext_fd, open (kq_watch_wait) or a
// tombstone's (kq_watch_dead_wait). nil: it has none. From the tail: a stream
// that is reset is mostly a new one, and its place is then behind all the
// replies still due to nobody.
@[direct_array_access]
fn (w &KqWorker) wait_place(ext_fd int, conn int, key voidptr, kind int) &KqSlot {
	if ext_fd >= w.watches.len {
		return unsafe { nil }
	}
	for i := w.watches[ext_fd].queue.len - 1; i >= 0; i-- {
		s := unsafe { &w.watches[ext_fd].queue[i] }
		if s.client_fd == kind && s.conn == conn && s.udata == key {
			return s
		}
	}
	head := unsafe { &w.watches[ext_fd].KqSlot }
	if head.client_fd == kind && head.conn == conn && head.udata == key {
		return head
	}
	return unsafe { nil }
}

// wait_index finds a wait in its connection's list by its payload. -1: none is
// open.
@[direct_array_access]
fn (cs &KqConn) wait_index(key voidptr) int {
	for i in 0 .. cs.streams.len {
		if cs.streams[i].key == key {
			return i
		}
	}
	return -1
}

// open_wait lists a new wait on its connection. It is in flight from here on
// (Server.drain).
fn (mut w KqWorker) open_wait(mut cs KqConn, fd int, ext_fd int, key voidptr, timeout_ms int) {
	if cs.streams.cap == 0 {
		cs.streams = []KqWait{cap: 8}
		// Nothing slices it: it frees what it outgrows, also under -gc none.
		unsafe { cs.streams.flags.set(.noslices) }
	}
	if w.closed_q.cap == 0 {
		w.closed_q = []KqClosedNote{cap: 64} // as kq_subscribe_conn
	}
	cs.streams << KqWait{
		fd:    ext_fd
		timer: -1
		key:   key
	}
	stdatomic.add_i64(&w.inflight.n, 1)
	w.arm_wait_timer(mut cs, fd, cs.streams.len - 1, timeout_ms)
}

// close_wait takes wait i off its connection's list, with its deadline. The
// last one takes its place.
@[direct_array_access]
fn (mut w KqWorker) close_wait(mut cs KqConn, i int) {
	if cs.streams[i].timer >= 0 {
		w.cancel_wait_timer(mut cs, i)
	}
	last := cs.streams.len - 1
	if i != last {
		cs.streams[i] = cs.streams[last]
		if cs.streams[i].timer >= 0 {
			w.timers[cs.streams[i].timer].wait = i
		}
	}
	unsafe {
		cs.streams.len = last
	}
	stdatomic.add_i64(&w.inflight.n, -1)
}

// arm_wait_timer arms, moves or drops the deadline of wait i, as
// arm_park_timer does a park's.
@[direct_array_access]
fn (mut w KqWorker) arm_wait_timer(mut cs KqConn, fd int, i int, timeout_ms int) {
	if cs.streams[i].timer >= 0 {
		w.cancel_wait_timer(mut cs, i)
	}
	if timeout_ms < 0 || (timeout_ms == 0 && w.park_ns == 0) {
		return
	}
	w.push_timer(KqTimer{
		at:   time.sys_mono_now() +
			if timeout_ms > 0 { u64(timeout_ms) * 1_000_000 } else { w.park_ns }
		fd:   fd
		wait: i
	})
}

@[direct_array_access]
fn (mut w KqWorker) cancel_wait_timer(mut cs KqConn, i int) {
	t := cs.streams[i].timer
	cs.streams[i].timer = -1
	w.timer_remove(t)
}

// end_wait ends wait i of connection fd before its fd was ready: cancelled, or
// the connection closes. No app code runs here.
@[direct_array_access; noinline]
fn (mut w KqWorker) end_wait(fd int, mut cs KqConn, i int) {
	ext_fd := cs.streams[i].fd
	mut place := w.wait_place(ext_fd, fd, cs.streams[i].key, kq_watch_wait)
	w.close_wait(mut cs, i)
	if place == unsafe { nil } {
		return // an open wait always has its place
	}
	if w.watches[ext_fd].persistent || w.watches[ext_fd].queue.len > 0 {
		place.client_fd = kq_watch_dead_wait
		return
	}
	w.note_cancelled(*place, cs.conn_id, -1)
	w.watches[ext_fd].client_fd = kq_watch_free
	w.watches[ext_fd].armed = false
	C.close(ext_fd) // which takes it out of the kqueue
}

// end_waits ends every open wait of a connection that closes, or that is to
// close once its last bytes are out.
fn (mut w KqWorker) end_waits(fd int, mut cs KqConn) {
	for cs.streams.len > 0 {
		w.end_wait(fd, mut cs, cs.streams.len - 1)
	}
}

// note_cancelled queues a wait's last call, .cancelled (notify_closed).
// stranded is a connection to close after it, -1 = none.
fn (mut w KqWorker) note_cancelled(slot KqSlot, conn_id u64, stranded int) {
	w.closed_q << KqClosedNote{
		wake_fn:   slot.cont
		sub_state: slot.udata
		conn_id:   conn_id
		stranded:  stranded
		cancelled: true
	}
}

// strand_wait ends the wait whose fd the app closed under it (retire_stale):
// nothing will come for it, open or not. Its connection is closed too, as a
// parked request's is, since the stream would never be answered; but not here:
// that connection's own code may be what runs.
@[direct_array_access]
fn (mut w KqWorker) strand_wait(slot KqSlot) {
	if slot.client_fd == kq_watch_dead_wait {
		w.note_cancelled(slot, 0, -1)
		return
	}
	mut cs := w.conns[slot.conn]
	w.close_wait(mut cs, cs.wait_index(slot.udata))
	cs.stranded = true
	w.note_cancelled(slot, cs.conn_id, slot.conn)
}

// is_over reports whether the last call of connection cs's wait with this
// payload is queued: another wait with it would get a second one. The
// connection's other waits go on until it closes: one that has read a part of
// its reply on a shared fd must be able to wait for the rest, or the wait
// behind it, maybe another connection's, gets that (vanilla#486).
@[direct_array_access; noinline]
fn (w &KqWorker) is_over(cs &KqConn, key voidptr) bool {
	for i in 0 .. w.closed_q.len {
		if w.closed_q[i].cancelled && w.closed_q[i].sub_state == key
			&& w.closed_q[i].conn_id == cs.conn_id {
			return true
		}
	}
	return false
}

// kq_register_beside is EventLoop.register in a wait's continuation. A plain
// watch parks its connection, which no wait can do: it arms nothing. The
// clientless ones (watch_fd_background, client_fd -1) are not the connection's.
fn kq_register_beside(mut el core.EventLoop, ext_fd int, interest core.WatchInterest, cont core.WakeFn, udata voidptr) {
	if el.client_fd != -1 {
		el.last_watched = -1
		return
	}
	kqueue_async_register(mut el, ext_fd, interest, cont, udata)
}

@[inline]
fn (mut w KqWorker) begin_wait_run(run u8, ext_fd int, key voidptr) {
	w.wait_run = run
	w.wait_fd = ext_fd
	w.wait_key = key
	w.wait_again = false
}

// run_wait runs the wait at the head of ext_fd, which is ready (or failed:
// ready_err). It gives its place up first: on_watch_event runs whoever is
// behind it next, unless the fd was armed again.
@[direct_array_access; noinline]
fn (mut w KqWorker) run_wait(ext_fd int, ready_err bool) {
	slot := w.watches[ext_fd].KqSlot
	w.next_head(ext_fd)
	if slot.client_fd == kq_watch_dead_wait {
		w.run_dead_wait(ext_fd, slot, ready_err)
		return
	}
	stdatomic.add_i64(&w.inflight.n, 1)
	defer {
		stdatomic.add_i64(&w.inflight.n, -1)
	}
	mut cs := w.conns[slot.conn]
	w.close_wait(mut cs, cs.wait_index(slot.udata))
	w.call_wait(ext_fd, slot, ready_err, kq_run_ready, .ready, mut cs)
}

// run_dead_wait consumes the reply of a wait that nobody waits for any more,
// into the scratch buffer: its last call, unless it registers again for the
// rest of that reply.
fn (mut w KqWorker) run_dead_wait(ext_fd int, slot KqSlot, ready_err bool) {
	unsafe {
		w.scratch.len = 0
	}
	mut el := core.EventLoop{
		client_fd:  kq_watch_orphaned
		loop_fd:    w.kq
		reactor:    unsafe { voidptr(w) }
		register:   kq_register_beside
		conn_hooks: unsafe { &kq_orphan_hooks }
		reason:     .orphaned
	}
	w.begin_wait_run(kq_run_orphan, ext_fd, slot.udata)
	core.set_queue_file_allowed(false) // no file from a continuation (resume)
	call_wake(slot.cont, mut w.scratch, ext_fd, ready_err, slot.udata, w.state, mut el)
	core.set_queue_file_allowed(true)
	w.wait_run = kq_run_none
	w.drop_queued_takeover()
}

// call_wait calls an open wait's continuation, for .ready or .timeout, and
// carries out what it returned. The wait is off its connection's list; what the
// continuation registers is on it again. The caller holds an in-flight count.
// The connection may be closed on return.
@[direct_array_access]
fn (mut w KqWorker) call_wait(ext_fd int, slot KqSlot, ready_err bool, run u8, reason core.WakeReason, mut cs KqConn) {
	fd := slot.conn
	mut el := w.conn_loop(fd, cs)
	el.register = kq_register_beside
	el.reason = reason
	w.begin_wait_run(run, ext_fd, slot.udata)
	core.set_queue_file_allowed(false) // no file from a continuation (resume)
	step := call_wake(slot.cont, mut cs.write_buf, ext_fd, ready_err, slot.udata, w.state, mut el)
	core.set_queue_file_allowed(true)
	w.wait_run = kq_run_none
	w.drop_queued_takeover() // taken over already, once
	if unsafe { voidptr(w.conns[fd]) != voidptr(cs) } {
		// A clientless watch it made closed the connection, which was parked
		// too, on a closed file (see deliver_wake).
		w.wake_closed_conn(fd, mut cs, -1)
		return
	}
	if step == .close {
		if cs.awaiting_fd >= 0 {
			w.drop_watch(cs.awaiting_fd, fd)
			w.park(mut cs, -1)
		}
		w.begin_close(fd, mut cs)
		w.end_burst(fd, mut cs)
		return
	}
	if cs.write_off < cs.write_buf.len && !cs.write_armed {
		if reason == .ready && !w.watches[ext_fd].armed
			&& w.watches[ext_fd].client_fd == kq_watch_wait && w.watches[ext_fd].conn == fd
			&& !w.head_differs(ext_fd) {
			// The next reply on this fd is for this connection too, and its run
			// comes now: one send for both.
			return
		}
		if w.flush(fd, mut cs) < 0 {
			w.close_conn(fd, mut cs)
			return
		}
	}
	if kq_pending_own(cs) > core.max_pending_write_bytes {
		w.close_conn(fd, mut cs) // as drain_takeover
	}
}

// on_wait_timeout runs the continuation of a wait whose deadline passed, with
// .timeout. The fd of its own leaves the kqueue first, and is the
// continuation's (as on_park_timeout); on a persistent one its place is a
// tombstone's from here on, which the continuation may undo by waiting on.
@[direct_array_access; noinline]
fn (mut w KqWorker) on_wait_timeout(fd int, mut cs KqConn, i int) {
	stdatomic.add_i64(&w.inflight.n, 1)
	defer {
		stdatomic.add_i64(&w.inflight.n, -1)
	}
	ext_fd := cs.streams[i].fd
	mut place := w.wait_place(ext_fd, fd, cs.streams[i].key, kq_watch_wait)
	w.close_wait(mut cs, i)
	if place == unsafe { nil } {
		return // an open wait always has its place
	}
	slot := *place
	mut run := kq_run_ready
	if w.watches[ext_fd].persistent || w.watches[ext_fd].queue.len > 0 {
		place.client_fd = kq_watch_dead_wait
		run = kq_run_expired
	} else {
		kqueue.change_fd_in_kqueue(w.kq, ext_fd, w.watches[ext_fd].filter, kqueue.ev_delete,
			unsafe { nil })
		w.watches[ext_fd].client_fd = kq_watch_free
		w.watches[ext_fd].armed = false
	}
	w.call_wait(ext_fd, slot, false, run, .timeout, mut cs)
}
