// Park deadlines on the kqueue worker (vanilla#200): the counterpart of
// backend_epoll/park_deadline_linux.c.v. A request parked on a watch
// (.suspend) is bounded by its watch's deadline (watch_fd_deadline) or by
// Limits.park_timeout_ms. When it passes first, the continuation runs ONCE
// with event_loop.timed_out() true (on_park_timeout), so the app answers 504
// and cleans up, instead of the request and its client waiting as long as the
// fd does.
//
// The read, write and idle deadlines live in the connections and are swept;
// these do not: the sweep and its clock run only when a Limits timeout is
// set, and a per-watch deadline must hold with default Limits. So each worker
// keeps the armed deadlines in a binary min-heap (KqWorker.timers, one entry
// per parked connection, its index in KqConn.park_timer, and per wait of
// watch_fd_stream, in KqWait.timer; the staged close of a connection has one too,
// in KqConn.park_timer: it is not parked, close_drained): arming and
// cancelling are O(log n), the earliest deadline bounds the kevent() timeout,
// and a deadline fires within about a millisecond of its time. A worker with
// nothing armed pays one length check per loop iteration, and reads no clock.

module server

import kqueue
import sync.stdatomic
import time

// KqTimer is one armed deadline, of a park or of a watch_fd_stream wait: when
// it is due, and whose it is.
struct KqTimer {
	at u64 // monotonic ns
	fd int // the connection; its KqConn.park_timer (KqWait.timer) is this entry's slot
mut:
	wait int = -1 // which one of KqConn.streams; -1: its park
}

// arm_park_timer is park's slow path: arm (or move) cs's park deadline, as
// the watch its request just parked on asked for (KqWorker.park_ms: > 0 from
// now; 0 = Limits.park_timeout_ms; < 0 = none). Reads the clock itself: the
// batch clock only runs while a Limits timeout or a deadline is armed.
@[direct_array_access; noinline]
fn (mut w KqWorker) arm_park_timer(mut cs KqConn) {
	ns := if w.park_ms > 0 {
		u64(w.park_ms) * 1_000_000
	} else if w.park_ms == 0 {
		w.park_ns
	} else {
		u64(0)
	}
	if cs.park_timer >= 0 {
		w.cancel_park_timer(mut cs)
	}
	fd := w.park_fd
	// The watch was armed for connection park_fd by the call that parks cs:
	// they are one connection. Anything else gets no deadline rather than
	// another connection's.
	if ns == 0 || fd < 0 || fd >= w.conns.len || unsafe { voidptr(w.conns[fd]) != voidptr(cs) } {
		return
	}
	w.push_timer(KqTimer{
		at: time.sys_mono_now() + ns
		fd: fd
	})
}

// push_timer puts t in the heap. It grows to the worker's high-water mark of
// timers, then is reused (len only shrinks): no allocation per park once warm.
@[inline]
fn (mut w KqWorker) push_timer(t KqTimer) {
	w.timers << t
	w.timer_up(w.timers.len - 1, t)
}

// cancel_park_timer drops cs's armed park deadline (park, when the park ends).
@[inline]
fn (mut w KqWorker) cancel_park_timer(mut cs KqConn) {
	i := cs.park_timer
	cs.park_timer = -1
	w.timer_remove(i)
}

// timer_remove takes entry i out of the heap: the last entry fills the hole
// and moves up or down to its place.
@[direct_array_access]
fn (mut w KqWorker) timer_remove(i int) {
	last := w.timers[w.timers.len - 1]
	unsafe {
		w.timers.len = w.timers.len - 1
	}
	if i >= w.timers.len {
		return // it was the last entry
	}
	if i > 0 && last.at < w.timers[(i - 1) / 2].at {
		w.timer_up(i, last)
	} else {
		w.timer_down(i, last)
	}
}

// timer_up places t at slot `start` or above it (sift up).
@[direct_array_access]
fn (mut w KqWorker) timer_up(start int, t KqTimer) {
	mut i := start
	for i > 0 {
		p := (i - 1) / 2
		if w.timers[p].at <= t.at {
			break
		}
		w.timer_set(i, w.timers[p])
		i = p
	}
	w.timer_set(i, t)
}

// timer_down places t at slot `start` or below it (sift down).
@[direct_array_access]
fn (mut w KqWorker) timer_down(start int, t KqTimer) {
	n := w.timers.len
	mut i := start
	for {
		mut c := 2 * i + 1
		if c >= n {
			break
		}
		if c + 1 < n && w.timers[c + 1].at < w.timers[c].at {
			c++
		}
		if w.timers[c].at >= t.at {
			break
		}
		w.timer_set(i, w.timers[c])
		i = c
	}
	w.timer_set(i, t)
}

// timer_set stores t at slot i and tells its connection where it is. Every
// armed entry's connection exists: close_conn ends the park, which cancels
// its deadline, and its waits (end_waits), before it gives the slot up.
@[direct_array_access; inline]
fn (mut w KqWorker) timer_set(i int, t KqTimer) {
	w.timers[i] = t
	if t.wait < 0 {
		w.conns[t.fd].park_timer = i
	} else {
		w.conns[t.fd].streams[t.wait].timer = i
	}
}

// park_wait_ms is how long the worker may block before the earliest park
// deadline is due: whole ms, rounded up, from a fresh clock (it runs only
// when the worker is about to block with a deadline armed).
@[direct_array_access]
fn (w &KqWorker) park_wait_ms() int {
	now := time.sys_mono_now()
	at := w.timers[0].at
	if at <= now {
		return 0
	}
	return int((at - now) / 1_000_000) + 1
}

// fire_timers times out every park whose deadline is due by the batch clock,
// earliest first (on_park_timeout), every wait that did not park
// (on_wait_timeout), and every staged close, which ends the connection
// (close_drained). Whatever they re-arm is due later than w.now, so the loop
// ends. It ends early once Server.shutdown() stopped the
// workers, as the batch of events does: with many due at once, each slow, it
// would run long past the grace. What is left ends with the worker (stop).
@[direct_array_access]
fn (mut w KqWorker) fire_timers() {
	for w.timers.len > 0 && w.timers[0].at <= w.now && stdatomic.load_i64(&w.life.n) != life_ending {
		fd := w.timers[0].fd
		wait := w.timers[0].wait
		mut cs := w.conns[fd]
		if wait >= 0 {
			cs.streams[wait].timer = -1
			w.timer_remove(0)
			w.on_wait_timeout(fd, mut cs, wait)
			continue
		}
		cs.park_timer = -1
		w.timer_remove(0)
		if cs.fin_sent {
			// Its client did not end its side in time (close_drained).
			kq_discard(fd, mut cs, kq_discard_last)
			w.close_conn(fd, mut cs)
			continue
		}
		w.on_park_timeout(fd, mut cs)
	}
}

// on_park_timeout runs the continuation of connection fd's park, whose
// deadline passed, with the timeout reason (event_loop.timed_out()): the
// watched fd is not ready. resume runs it and settles what it returns, as
// for a readiness; what differs is the watch it stops waiting on:
//   • a request-owned fd (watch_fd, watch_fd_deadline) nobody else waits on
//     leaves the kqueue BEFORE the continuation runs: the fd is the continuation's, and its
//     timed_out() branch may close it. An EV_DELETE after that, by number,
//     could only hit whatever has the number by then, maybe a connection the
//     accept thread just registered here, whose request would never be read
//     (vanilla#337). Deleted first, the number is never touched again: the
//     continuation may close the fd, keep it, or watch it again (a new
//     registration);
//   • any other watch stays in place while the continuation runs, so a watch
//     on the same fd (keep waiting, with a new deadline) is its re-arm. Once
//     it stopped waiting there, leave_watch retires it: a caller-owned fd,
//     or one others wait on too, keeps a tombstone in the request's place
//     for the reply still due; the client's own socket only loses the watch.
// Out of line, like run_orphan: a park times out rarely.
@[direct_array_access; noinline]
fn (mut w KqWorker) on_park_timeout(fd int, mut cs KqConn) {
	ext_fd := cs.awaiting_fd
	// The park's watch: the head of ext_fd's queue, or a slot behind it.
	head := ext_fd >= 0 && ext_fd < w.watches.len && w.watches[ext_fd].client_fd == fd
	if !head && (ext_fd < 0 || ext_fd >= w.watches.len || w.queued_slot(ext_fd, fd) < 0) {
		// A park always has its watch, so this does not happen; if it did,
		// nothing could ever resume the request: close it.
		w.close_conn(fd, mut cs)
		return
	}
	if head && ext_fd != fd && !w.watches[ext_fd].persistent && w.watches[ext_fd].queue.len == 0 {
		// The events this batch read are all handled by now (fire_timers runs
		// after them), so none of this registration's is still to come.
		kqueue.change_fd_in_kqueue(w.kq, ext_fd, w.watches[ext_fd].filter, kqueue.ev_delete,
			unsafe { nil })
		w.watches[ext_fd].armed = false
	}
	w.timing_out = true
	w.resume(fd, mut cs, ext_fd, false)
}
