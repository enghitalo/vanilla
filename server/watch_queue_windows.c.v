// Several requests parked on one fd, on the Windows (IOCP) worker: the
// counterpart of watch_queue_darwin.c.v, which has the rationale, and of the
// epoll reactor's WatchEntry.queue. A pooled connection that carries pipelined
// queries (pg_async's acquire_pipelined) has one request parked on it per
// query in flight, and their replies come back in the order the queries went
// out.
//
// The first waiter on a fd is its head and lives in the WinWatch fields, so a
// fd with one waiter costs no queue and no allocation. Whoever watches the fd
// while it has a head queues behind it (WinWatch.queue, in arrival order). The
// fd has ONE poll in the kernel, whoever waits, for what the head waits for
// (vanilla#445): when it reports, on_watch_event runs the head, and for as
// long as heads finish, the next one too, until one watches the fd again, the
// next one waits for something else, or nobody is left.
//
// A waiter whose client goes away while it waits is not removed: its reply is
// still due, in its place, and taking the slot out would hand that reply to
// the next request. It becomes a tombstone (client_fd win_watch_orphaned),
// whose continuation runs against the scratch buffer when its turn comes
// (run_orphan).

module server

import iocp
import core
import socket

// WinSlot is one waiter behind the head of a fd's queue (WinWatch.queue).
struct WinSlot {
mut:
	client_fd int  // the parked connection, win_watch_orphaned (a tombstone) or win_watch_background
	writable  bool // what the fd is polled for once this one is the head (WinWatch.writable)
	cont      core.WakeFn = unsafe { nil }
	udata     voidptr     = unsafe { nil }
}

// WinJoin is what join_watch made of a watch on a fd that has a head.
enum WinJoin {
	queued  // recorded behind the head
	refused // the kernel did not take the fd: nothing recorded
	fresh   // the head waited on a socket that is closed: the fd is free again
}

// next_head ends the head of ext_fd's queue: the waiter behind it becomes the
// head, or the fd is free. The fd's poll is gone if it reported
// (on_watch_event then runs the new head, or arms the fd for it). One still in
// the kernel (the head watched the fd again and is done all the same) is the
// new head's from here on, for what that one waits for.
@[direct_array_access]
fn (mut w WinWorker) next_head(ext_fd int) {
	i := win_slot(ext_fd)
	if w.watches[i].queue.len == 0 {
		w.watches[i].client_fd = win_watch_free
		return
	}
	w.watches[i].client_fd = w.watches[i].queue[0].client_fd
	w.watches[i].cont = w.watches[i].queue[0].cont
	w.watches[i].udata = w.watches[i].queue[0].udata
	writable := w.watches[i].queue[0].writable
	// In place: the queue's buffer is kept for the next burst. array.delete
	// moves the rest down in a buffer no slice shares, and nothing slices
	// this one.
	w.watches[i].queue.delete(0)
	if w.watches[i].writable != writable {
		w.watches[i].writable = writable
		if unsafe { w.watches[i].poll != nil } && w.watches[i].poll.ov.Internal == status_pending {
			w.arm_watch(ext_fd, writable)
		}
	}
}

// gave_up reports whether the head of ext_fd's queue, whose continuation is
// running (run_src), is done with that fd, now that the continuation watches
// the number for another caller (watch_fd_background). It is when the fd's
// poll is gone (it reported, or a park deadline took it out) and nobody waits
// behind it: the continuation closed the fd and the number is a new socket's
// (a cancel connection, a re-dial), or it hands the fd over. Either way the
// new watch is a watch of its own. The head then loses the slot, and the run
// its fd: a later watch on the number from that run is another caller's too.
// Not when the poll is still in the kernel: join_watch tells a closed socket.
// Not when others wait behind the head either: after a report nothing can
// tell a new socket from the old one there, and the newcomer queues.
@[direct_array_access; inline]
fn (mut w WinWorker) gave_up(ext_fd int) bool {
	i := win_slot(ext_fd)
	if unsafe { w.watches[i].poll != nil } || w.watches[i].queue.len > 0 {
		return false
	}
	w.run_src = -1
	return true
}

// stays_head keeps connection fd's request at the head of ext_fd's queue
// when its continuation suspended without watching anything (not: having
// tried to, and been refused; resume tells, by WinWorker.watch_tried) while
// others wait behind it: its reply is not there yet, so no later one is, and
// its place given up would hand that reply to the next waiter. The fd is
// armed again for it, with the continuation it had, as for a tombstone
// (run_orphan). It gets Limits.park_timeout_ms: it asked for no deadline of
// its own.
// False in every other case, and the request then ends as any that suspends
// with no watch (resume): nobody behind it, a park deadline (a tombstone
// takes the reply: leave_watch), a fd that failed (armed again it would
// report at once, for ever), or one the kernel refuses.
// Out of line: a contract violation, and rare.
@[direct_array_access; noinline]
fn (mut w WinWorker) stays_head(ext_fd int, fd int, timed_out bool, ready_err bool) bool {
	i := win_slot(ext_fd)
	if timed_out || ready_err || w.watches[i].queue.len == 0 || w.watches[i].client_fd != fd
		|| !w.arm_watch(ext_fd, w.watches[i].writable) {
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
fn (w &WinWorker) queued_slot(ext_fd int, client_fd int) int {
	i := win_slot(ext_fd)
	for q in 0 .. w.watches[i].queue.len {
		if w.watches[i].queue[q].client_fd == client_fd {
			return q
		}
	}
	return -1
}

// orphan_queued turns client_fd's slot behind the head of ext_fd's queue into
// a tombstone: its client is gone, or stopped waiting after a park deadline,
// and its reply is still due in its place.
@[direct_array_access]
fn (mut w WinWorker) orphan_queued(ext_fd int, client_fd int) {
	q := w.queued_slot(ext_fd, client_fd)
	if q >= 0 {
		w.watches[win_slot(ext_fd)].queue[q].client_fd = win_watch_orphaned
	}
}

// closed_under reports whether the app closed ext_fd, whose poll is armed,
// under its waiters: ext_fd is then a new socket under the number. The close
// completes the poll, before closesocket() returns, but the worker reads that
// off the port only: what waits there is taken now, for the next batch
// (WinWorker.early). A poll that completed for any other reason is ready, and
// its waiters are served when the loop gets to it.
@[direct_array_access]
fn (mut w WinWorker) closed_under(ext_fd int) bool {
	op := w.watches[win_slot(ext_fd)].poll
	if op.ov.Internal == status_pending {
		w.take_early()
	}
	return op.ov.Internal != status_pending && op.poll.events & iocp.afd_local_close != 0
}

// take_early takes every completion that waits in the port, without blocking,
// for the next batch.
fn (mut w WinWorker) take_early() {
	for {
		if w.early.cap - w.early.len < win_max_completions {
			unsafe { w.early.grow_cap(win_max_completions) }
		}
		taken := iocp.wait(w.port, unsafe { &iocp.Completion(w.early.data) + w.early.len },
			win_max_completions, 0)
		if taken <= 0 {
			return
		}
		unsafe {
			w.early.len += taken
		}
		if taken < win_max_completions {
			return
		}
	}
}

// join_watch records a watch for slot_client on ext_fd, which has a head
// already: the newcomer waits behind it, on the poll the fd has.
//   • the poll is in the kernel, or has reported and is not served yet: the
//     newcomer is queued. The poll stays the head's: what the newcomer waits
//     for counts once its turn comes (vanilla#445);
//   • the app closed the fd under its waiters, and ext_fd is a new socket
//     under the number (retire_stale). The caller then arms it as a fresh
//     watch.
// A fd that has reported and whose queue is being served (drain_fd) is not
// armed at all: the loop runs the newcomer when its turn comes, or arms the fd
// for it. A connection that is queued already (its park timed out behind the
// head, and its continuation keeps waiting) keeps its place.
@[direct_array_access]
fn (mut w WinWorker) join_watch(ext_fd int, slot_client int, writable bool, cont core.WakeFn, udata voidptr) WinJoin {
	i := win_slot(ext_fd)
	if unsafe { w.watches[i].poll != nil } {
		if w.closed_under(ext_fd) {
			w.retire_stale(ext_fd)
			return .fresh
		}
	} else if w.watches[i].gone {
		w.retire_stale(ext_fd)
		return .fresh
	} else if w.drain_fd != ext_fd && !w.arm_watch(ext_fd, w.watches[i].writable) {
		return .refused // unarmed, and no loop is about to run its waiters
	}
	if slot_client >= 0 {
		q := w.queued_slot(ext_fd, slot_client)
		if q >= 0 {
			w.watches[i].queue[q].writable = writable
			w.watches[i].queue[q].cont = cont
			w.watches[i].queue[q].udata = udata
			return .queued
		}
	}
	// Grows to the deepest pipeline the fd has carried, then reused.
	w.watches[i].queue << WinSlot{
		client_fd: slot_client
		writable:  writable
		cont:      cont
		udata:     udata
	}
	return .queued
}

// retire_stale frees fd's watch slot, whose socket the app closed under its
// waiters (vanilla#342): fd names another socket now, which the caller has
// just met (a connection the accept thread handed over, or a fd being
// watched). The waiters wait on the closed one, which reports nothing any
// more, so none of them runs: a tombstone goes without its run (no reply can
// come), and a request parked there is closed, as nothing can resume it. Out
// of line: only an app that closes a watched fd gets here.
@[direct_array_access; noinline]
fn (mut w WinWorker) retire_stale(fd int) {
	i := win_slot(fd)
	w.close_stranded(fd, w.watches[i].client_fd)
	for q in 0 .. w.watches[i].queue.len {
		w.close_stranded(fd, w.watches[i].queue[q].client_fd)
	}
	w.watches[i].client_fd = win_watch_free
	w.watches[i].persistent = false
	w.watches[i].gone = false
	w.watches[i].poll = unsafe { nil } // completed by the close: stale
	unsafe {
		w.watches[i].queue.len = 0
	}
}

// close_stranded closes connection c if it is parked on fd, a watched fd that
// was closed under it (retire_stale). The unpark comes first, so the close
// leaves fd, another socket's number now, alone. Never c == fd: a
// connection's own socket is closed by the runtime only, and that close ends
// its watch.
@[direct_array_access]
fn (mut w WinWorker) close_stranded(fd int, c int) {
	if c < 0 || c == fd || win_slot(c) >= w.conns.len {
		return
	}
	mut cs := w.conns[win_slot(c)]
	if unsafe { cs == nil } || cs.awaiting_fd != fd {
		return
	}
	w.park(mut cs, -1)
	w.close_conn(c, mut cs)
}

// register_orphan_watch is iocp_async_register while a tombstone's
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
// one, and it must not take that connection's own watch.
// Out of line, like run_orphan: tombstones are rare.
@[direct_array_access; noinline]
fn (mut w WinWorker) register_orphan_watch(mut ev core.EventLoop, ext_fd int, writable bool, cont core.WakeFn, udata voidptr) {
	i := win_slot(ext_fd)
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
		last := w.watches[i].queue.len - 1
		if last < 0 && w.watches[i].writable != writable && !w.arm_watch(ext_fd, writable) {
			return
		}
		if last >= 0 {
			w.watches[i].queue[last].writable = writable
			w.watches[i].queue[last].cont = cont
			w.watches[i].queue[last].udata = udata
		} else {
			w.watches[i].cont = cont
			w.watches[i].udata = udata
		}
		ev.last_watched = ext_fd
		return
	}
	if ext_fd != w.run_src && w.watches[i].client_fd != win_watch_free {
		match w.join_watch(ext_fd, win_watch_orphaned, writable, cont, udata) {
			.queued {
				w.watches[i].persistent = true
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
	if !w.arm_watch(ext_fd, writable) {
		return
	}
	w.watches[i].client_fd = win_watch_orphaned
	w.watches[i].cont = cont
	w.watches[i].udata = udata
	if ext_fd != w.run_src {
		w.watches[i].persistent = true
		w.orphan_step = ext_fd
	}
	ev.last_watched = ext_fd
}

// close_orphan_fd closes the request-owned fd a tombstone's continuation
// watched (orphan_fd), unless the number is somebody's: a fd with waiters, or
// a connection of this worker. Then nothing is closed: at worst a fd the
// continuation made stays open, never a fd of someone else's is closed.
@[direct_array_access]
fn (mut w WinWorker) close_orphan_fd() {
	fd := w.orphan_fd
	w.orphan_fd = -1
	if fd < 0 || w.watches[win_slot(fd)].client_fd != win_watch_free || w.is_conn(fd) {
		return
	}
	socket.close_socket(fd)
}

// is_conn reports whether fd is an open connection of this worker.
@[direct_array_access; inline]
fn (w &WinWorker) is_conn(fd int) bool {
	i := win_slot(fd)
	return i < w.conns.len && unsafe { w.conns[i] != nil }
}
