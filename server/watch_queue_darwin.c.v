// Several requests parked on one fd, on the kqueue worker: the counterpart of
// the epoll reactor's WatchEntry.queue (backend_epoll/async_linux.c.v). A
// pooled connection that carries pipelined queries (pg_async's
// acquire_pipelined) has one request parked on it per query in flight, and
// their replies come back in the order the queries went out.
//
// The first waiter on a fd is its head and lives in the KqWatch fields, so a
// fd with one waiter (a timer, an SSE stream, one query) costs what it did
// before: no queue, no allocation. Whoever watches the fd while it has a head
// queues behind it (KqWatch.queue, in arrival order). The fd has ONE kqueue
// registration, whoever waits, for what the head waits for (vanilla#445): the
// interest of a waiter behind it is kept in its slot, and counts once its turn
// comes. When the registration reports, on_watch_event runs the head, and for as
// long as heads finish, the next one too (one readiness may carry several
// replies), until one watches the fd again, one waits for something else, or
// nobody is left.
//
// A registration reports once and then stays in the kqueue, disabled
// (EV_DISPATCH), until close(2) takes it out. So a fd with waiters is armed again
// by enabling what is there (arm_kept), which fails when the app closed the file
// under them and the number is another's: they are retired (retire_stale), and
// none takes a reply of the new file (vanilla#461).
//
// A waiter whose client goes away while it waits is not removed: its reply is
// still due, in its place, and taking the slot out would hand that reply to
// the next request. It becomes a tombstone (client_fd kq_watch_orphaned),
// whose continuation runs against the scratch buffer when its turn comes
// (run_orphan).

module server

import kqueue
import core

// KqSlot is one waiter on a fd: its head (KqWatch), or one behind it
// (KqWatch.queue).
struct KqSlot {
mut:
	client_fd int = kq_watch_free // the parked connection, or one of the kq_watch_ constants
	conn      int  // kq_watch_wait: the connection it is a wait of
	writable  bool // waits for EVFILT_WRITE (else EVFILT_READ)
	cont      core.WakeFn = unsafe { nil }
	udata     voidptr     = unsafe { nil }
}

// KqJoin is what became of a watch on a fd that has waiters, or of arming one
// for them (arm_kept).
enum KqJoin {
	queued  // recorded, or armed
	refused // kqueue did not take the fd: nothing changed
	fresh   // they waited on a file that is gone: the fd is free, or to be freed (retire_stale)
}

// kq_filter is the filter of a watch's interest.
@[inline]
fn kq_filter(writable bool) i16 {
	return if writable { kqueue.evfilt_write } else { kqueue.evfilt_read }
}

// head_differs reports whether the head of ext_fd's queue waits for something
// else than what the fd's registration is for: it is new there.
@[direct_array_access; inline]
fn (w &KqWorker) head_differs(ext_fd int) bool {
	return kq_filter(w.watches[ext_fd].writable) != w.watches[ext_fd].filter
}

// next_head ends the head of ext_fd's queue: the waiter behind it becomes the
// head, or the fd is free. The registration is left as it is if it reported:
// on_watch_event runs the new head, or arms the fd for it. One that is armed is
// the new head's, for what that waits for.
@[direct_array_access]
fn (mut w KqWorker) next_head(ext_fd int) {
	if w.watches[ext_fd].queue.len == 0 {
		w.watches[ext_fd].client_fd = kq_watch_free
		return
	}
	w.watches[ext_fd].KqSlot = w.watches[ext_fd].queue[0]
	// In place: the queue's buffer is kept for the next burst. array.delete
	// moves the rest down in a buffer no slice shares, and nothing slices
	// this one (kqueue_watch_queue_test.v holds it to that).
	w.watches[ext_fd].queue.delete(0)
	if w.watches[ext_fd].armed && w.head_differs(ext_fd)
		&& w.arm_kept(ext_fd, w.watches[ext_fd].writable) != .queued {
		w.watches[ext_fd].armed = false // on_watch_event sees to it
	}
}

// gave_up reports whether the head of ext_fd's queue, whose continuation is
// running (run_src), is done with that fd, now that the continuation watches
// the number for another caller (watch_fd_background, or a watch_fd_stream
// wait). It is when the head's registration is not armed (it reported, or a park
// deadline took it out) and nobody waits behind it: the continuation closed the
// fd and the number is a new file's (a cancel connection, a re-dial), or it hands
// the fd over. Either way the new watch is a watch of its own. Queued behind the
// head it ran on the head's event, with nothing to read, or waited behind a
// tombstone that took its readiness. The head then loses the slot, and the run
// its fd: a later watch on the number from that run is another caller's too.
// Not when the registration is armed (the head watched the fd again, or a pooled
// fd's park timed out), nor when others wait behind the head: join_watch asks
// the kqueue whether the file is still theirs.
@[direct_array_access; inline]
fn (mut w KqWorker) gave_up(ext_fd int) bool {
	if w.watches[ext_fd].armed || w.watches[ext_fd].queue.len > 0 {
		return false
	}
	w.run_src = -1
	return true
}

// rearm_head arms ext_fd for the head it has, with the interest it had: the
// head's event was served and it waits on without having watched the fd again (a
// tombstone, run_orphan). False when it cannot.
@[direct_array_access]
fn (mut w KqWorker) rearm_head(ext_fd int) bool {
	return w.arm_kept(ext_fd, w.watches[ext_fd].writable) == .queued
}

// arm_fd arms ext_fd as a new generation, whatever file has the number now: for
// a watch that is alone there, or one that keeps its place at the head. False
// when kqueue does not take it: the slot is then as it was.
@[direct_array_access]
fn (mut w KqWorker) arm_fd(ext_fd int, writable bool) bool {
	w.watch_gen++
	if kqueue.change_fd_in_kqueue(w.kq, ext_fd, kq_filter(writable), kqueue.ev_add | kqueue.ev_enable | kqueue.ev_dispatch, unsafe {
		voidptr(w.watch_gen)
	}) < 0 {
		return false
	}
	w.set_armed(ext_fd, writable)
	return true
}

// arm_kept arms ext_fd as a new generation, for the waiters it has, by the
// registration it has: with another interest, that is turned off, and the other
// filter on. One kevent. .fresh: theirs is gone, the app closed the file. That a
// connection which the accept thread registered under the number meanwhile is
// not theirs, the caller must know (is_unseen). .refused: kqueue does not take
// the fd for that interest, and the registration is as it was.
@[direct_array_access]
fn (mut w KqWorker) arm_kept(ext_fd int, writable bool) KqJoin {
	held := w.watches[ext_fd].filter
	want := kq_filter(writable)
	w.watch_gen++
	gen := unsafe { voidptr(w.watch_gen) }
	res := if want == held {
		kqueue.change_fd_in_kqueue(w.kq, ext_fd, want, kqueue.ev_enable, gen)
	} else {
		kqueue.move_fd_in_kqueue(w.kq, ext_fd, held, want, kqueue.ev_add | kqueue.ev_enable | kqueue.ev_dispatch,
			gen)
	}
	if res < 0 {
		if want == held || C.errno == C.ENOENT || C.errno == C.EBADF {
			return .fresh
		}
		if w.watches[ext_fd].armed {
			kqueue.change_fd_in_kqueue(w.kq, ext_fd, held, kqueue.ev_enable, unsafe { voidptr(w.watches[ext_fd].gen) })
		}
		return .refused
	}
	w.set_armed(ext_fd, writable)
	return .queued
}

@[direct_array_access; inline]
fn (mut w KqWorker) set_armed(ext_fd int, writable bool) {
	w.watches[ext_fd].gen = w.watch_gen
	w.watches[ext_fd].filter = kq_filter(writable)
	w.watches[ext_fd].armed = true
}

// arm_again arms ext_fd for a watch that its head's run makes there, and that
// is a new one: a wait's (it gave its place up, run_wait), or a clientless one's.
// With `others` on the fd, their registration tells whether it is still the file
// they wait on. If it is not, and the number is a new file's, that run closed it
// under them and the new file is the watch's alone: they are retired
// (vanilla#461).
@[direct_array_access]
fn (mut w KqWorker) arm_again(ext_fd int, writable bool, others bool) bool {
	if others {
		armed := w.arm_kept(ext_fd, writable)
		if armed != .fresh {
			return armed == .queued
		}
	}
	if !w.arm_fd(ext_fd, writable) {
		return false
	}
	if others {
		w.retire_stale(ext_fd)
		w.watches[ext_fd].armed = true
	}
	return true
}

// stays_head keeps connection fd's request at the head of ext_fd's queue
// when its continuation suspended without watching anything (not: having
// tried to, and been refused; resume tells, by KqWorker.watch_tried) while
// others wait behind it: its reply is not there yet, so no later one is, and its place
// given up would hand that reply to the next waiter. The fd is armed again
// for it, with the continuation it had, as for a tombstone (run_orphan), and
// as the epoll worker's drain_pipelined keeps such a head parked. It gets
// Limits.park_timeout_ms: it asked for no deadline of its own.
// False in every other case, and the request then ends as any that suspends
// with no watch (resume): nobody behind it, a park deadline (a tombstone
// takes the reply: leave_watch), a fd that failed (armed again it would
// report at once, for ever), or one kqueue refuses.
// Out of line: a contract violation, and rare.
@[direct_array_access; noinline]
fn (mut w KqWorker) stays_head(ext_fd int, fd int, timed_out bool, ready_err bool) bool {
	if timed_out || ready_err || w.watches[ext_fd].queue.len == 0
		|| w.watches[ext_fd].client_fd != fd || !w.rearm_head(ext_fd) {
		return false
	}
	w.park_fd = fd
	w.park_ms = 0
	return true
}

// queued_slot is the index of client_fd's slot behind the head of ext_fd's
// queue, -1 when it has none. A tombstone never matches: it has lost its
// connection's number, which may be another connection's by now.
@[direct_array_access]
fn (w &KqWorker) queued_slot(ext_fd int, client_fd int) int {
	for i in 0 .. w.watches[ext_fd].queue.len {
		if w.watches[ext_fd].queue[i].client_fd == client_fd {
			return i
		}
	}
	return -1
}

// orphan_queued turns client_fd's slot behind the head of ext_fd's queue into
// a tombstone: its client is gone, or stopped waiting after a park deadline,
// and its reply is still due in its place.
@[direct_array_access]
fn (mut w KqWorker) orphan_queued(ext_fd int, client_fd int) {
	i := w.queued_slot(ext_fd, client_fd)
	if i >= 0 {
		w.watches[ext_fd].queue[i].client_fd = kq_watch_orphaned
	}
}

// join_watch records a watch for slot_client on ext_fd, which has a head
// already: the newcomer waits behind it, on the registration the fd has
// (join_fd). A connection that is queued already (its park timed out behind the
// head, and its continuation keeps waiting) keeps its place.
@[direct_array_access]
fn (mut w KqWorker) join_watch(ext_fd int, slot_client int, writable bool, cont core.WakeFn, udata voidptr) KqJoin {
	joined := w.join_fd(ext_fd, writable, false)
	if joined != .queued {
		if joined == .fresh {
			w.retire_stale(ext_fd)
		}
		return joined
	}
	if slot_client >= 0 {
		i := w.queued_slot(ext_fd, slot_client)
		if i >= 0 {
			w.watches[ext_fd].queue[i].cont = cont
			w.watches[ext_fd].queue[i].udata = udata
			w.watches[ext_fd].queue[i].writable = writable
			return .queued
		}
	}
	// Grows to the deepest pipeline the fd has carried, then reused.
	w.watches[ext_fd].queue << KqSlot{
		client_fd: slot_client
		writable:  writable
		cont:      cont
		udata:     udata
	}
	return .queued
}

// closed_under reports whether the app closed ext_fd under its waiters: its
// registration, armed, or disabled while on_watch_event runs them, is out of the
// kqueue (close(2) took it). The probe carries the registration's own udata:
// kevent stores the udata of every change, one that changes nothing included.
@[direct_array_access]
fn (w &KqWorker) closed_under(ext_fd int) bool {
	return (w.watches[ext_fd].armed || w.drain_fd == ext_fd)
		&& kqueue.change_fd_in_kqueue(w.kq, ext_fd, w.watches[ext_fd].filter, 0, unsafe { voidptr(w.watches[ext_fd].gen) }) < 0
}

// join_fd makes ext_fd's registration serve one more watch, of the head
// (`leads`) or of one behind it. It is probed first (one kevent, as epoll's MOD):
//   • it is gone: the app closed the fd under its waiters, and ext_fd is a new
//     file under the number (.fresh; the caller retires them, retire_stale);
//   • the watch is behind the head: the registration is the head's, and stays as
//     it is. The caller keeps the interest in the slot;
//   • it is the head's: the fd is armed for its interest.
// While on_watch_event runs the fd's waiters (drain_fd) none is armed: the loop
// runs each when its turn comes, or arms the fd for it.
@[direct_array_access]
fn (mut w KqWorker) join_fd(ext_fd int, writable bool, leads bool) KqJoin {
	if w.closed_under(ext_fd) {
		return .fresh
	}
	want := if leads { writable } else { w.watches[ext_fd].writable }
	if !w.watches[ext_fd].armed {
		// With no loop about to run its waiters, it is armed.
		return if w.drain_fd == ext_fd || w.arm_fd(ext_fd, want) { .queued } else { .refused }
	}
	return if kq_filter(want) == w.watches[ext_fd].filter {
		.queued
	} else {
		w.arm_kept(ext_fd, want)
	}
}

// retire_stale frees fd's watch slot, whose file the app closed under its
// waiters (vanilla#342): the close took the file out of the kqueue, and fd
// names another file now, which the caller has just met (a connection the
// accept thread registered, or a fd being watched). The waiters wait on the
// closed file, which reports nothing any more, so none of them runs: a
// tombstone goes without its run (no reply can come), and a request parked
// there is closed, as nothing can resume it. Out of line: only an app that
// closes a watched fd gets here. The waits first: a connection may be parked
// there too, and closes after its waits' last calls.
@[direct_array_access; noinline]
fn (mut w KqWorker) retire_stale(fd int) {
	for i in -1 .. w.watches[fd].queue.len {
		slot := if i < 0 { w.watches[fd].KqSlot } else { w.watches[fd].queue[i] }
		if slot.client_fd == kq_watch_wait || slot.client_fd == kq_watch_dead_wait {
			w.strand_wait(slot)
		}
	}
	w.close_stranded(fd, w.watches[fd].client_fd)
	for i in 0 .. w.watches[fd].queue.len {
		w.close_stranded(fd, w.watches[fd].queue[i].client_fd)
	}
	w.watches[fd].client_fd = kq_watch_free
	w.watches[fd].persistent = false
	w.watches[fd].armed = false
	unsafe {
		w.watches[fd].queue.len = 0
	}
}

// close_stranded closes connection c if it is parked on fd, a watched fd that
// was closed under it (retire_stale). The unpark comes first, so the close
// leaves fd, another file's number now, alone. Never c == fd: a connection's
// own socket is closed by the runtime only, and that close ends its watch.
@[direct_array_access]
fn (mut w KqWorker) close_stranded(fd int, c int) {
	if c < 0 || c == fd || c >= w.conns.len {
		return
	}
	mut cs := w.conns[c]
	if unsafe { cs == nil } || w.is_dead(cs) || cs.awaiting_fd != fd {
		return
	}
	w.park(mut cs, -1)
	w.close_conn(c, mut cs)
}

// register_orphan_watch is kqueue_async_register while a tombstone's
// continuation runs (run_orphan, on run_src). Its request is gone, so none of
// its watches is a request's:
//   • the fd it is draining: the tombstone stays the head there, with the new
//     continuation and payload (the reply came in part, or the exchange has
//     more steps), and the fd is armed again. By its number: a run that
//     closed that fd and watches a fd of its own that got the number (plain
//     watch_fd) cannot be told from that re-arm, so the new fd is the
//     tombstone's, resumed when ready and not closed by the runtime as
//     another request-owned fd is. The continuation closes it;
//   • another caller-owned fd (watch_fd_persistent: a retry on a second
//     pooled connection): a tombstone there too, behind whoever waits on it.
//     A second watch on it in the same run is that tombstone's, with the
//     interest it asks for now;
//   • a request-owned fd (watch_fd: a backoff timer): not armed, and closed
//     once the continuation returns (close_orphan_fd), as the fd of any
//     request whose client is gone.
// A number that is a connection of this worker is refused: the run answers no
// one, and arming it would take that connection's own registration.
// Out of line, like run_orphan: tombstones are rare.
@[direct_array_access; noinline]
fn (mut w KqWorker) register_orphan_watch(mut ev core.EventLoop, ext_fd int, writable bool, cont core.WakeFn, udata voidptr) {
	if w.is_conn(ext_fd) {
		return
	}
	if ext_fd != w.run_src && !ev.persistent {
		if w.orphan_fd != ext_fd {
			w.close_orphan_fd()
		}
		w.orphan_fd = ext_fd
		ev.last_watched = ext_fd
		return
	}
	if ext_fd != w.run_src && ext_fd == w.orphan_step {
		// The tombstone this run left there: the last in line, or the head
		// when nobody was ahead.
		last := w.watches[ext_fd].queue.len - 1
		if w.join_fd(ext_fd, writable, last < 0) != .queued {
			return
		}
		mut slot := unsafe {
			if last < 0 { &w.watches[ext_fd].KqSlot } else { &w.watches[ext_fd].queue[last] }
		}
		slot.cont = cont
		slot.udata = udata
		slot.writable = writable
		ev.last_watched = ext_fd
		return
	}
	if ext_fd != w.run_src && w.watches[ext_fd].client_fd != kq_watch_free {
		match w.join_watch(ext_fd, kq_watch_orphaned, writable, cont, udata) {
			.queued {
				w.watches[ext_fd].persistent = true
				w.orphan_step = ext_fd
				ev.last_watched = ext_fd
				return
			}
			.refused {
				return
			}
			.fresh {}
		}
	}
	if !w.arm_fd(ext_fd, writable) {
		return
	}
	w.watches[ext_fd].client_fd = kq_watch_orphaned
	w.watches[ext_fd].cont = cont
	w.watches[ext_fd].udata = udata
	w.watches[ext_fd].writable = writable
	if ext_fd != w.run_src {
		w.watches[ext_fd].persistent = true
		w.orphan_step = ext_fd
	}
	ev.last_watched = ext_fd
}

// close_orphan_fd closes the request-owned fd a tombstone's continuation
// watched (orphan_fd), unless the number is somebody's: a fd with waiters, or
// a connection of this worker. Then nothing is closed: at worst a fd the
// continuation made stays open, never a fd of someone else's is closed.
@[direct_array_access]
fn (mut w KqWorker) close_orphan_fd() {
	fd := w.orphan_fd
	w.orphan_fd = -1
	if fd < 0 || (fd < w.watches.len && w.watches[fd].client_fd != kq_watch_free) || w.is_conn(fd) {
		return
	}
	C.close(fd)
}

// is_conn reports whether fd is an open connection of this worker. The mark
// of one closed during the batch is not: its number is free, and often the
// next fd a continuation makes gets it.
@[direct_array_access; inline]
fn (w &KqWorker) is_conn(fd int) bool {
	return fd < w.conns.len && unsafe { w.conns[fd] != nil } && !w.is_dead(w.conns[fd])
}
