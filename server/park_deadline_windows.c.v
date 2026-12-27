// Timers on the Windows (IOCP) worker: park deadlines (vanilla#200), the
// wake_after timers of subscribed connections (vanilla#230) and the time a
// client has to close behind the server (staged_close, vanilla#272), the
// counterpart of backend_epoll/park_deadline_linux.c.v. A request parked on a watch
// (.suspend) is bounded by its watch's deadline (watch_fd_deadline) or by
// Limits.park_timeout_ms. When it passes first, the continuation runs ONCE
// with event_loop.timed_out() true (on_park_timeout), so the app answers 504
// and cleans up, instead of the request and its client waiting as long as the
// fd does.
//
// The read, write and idle deadlines live in the connections and are swept;
// these do not: the sweep and its clock run only when a Limits timeout is
// set, and a per-watch deadline must hold with default Limits. So each worker
// keeps the armed ones in a binary min-heap (WinWorker.timers): arming and
// cancelling are O(log n), and the earliest bounds the wait on the port. That
// wait ends on a tick of the system clock, so a timer fires up to about 16 ms
// after its time, and never before it. A worker with nothing armed pays one
// length check per loop iteration, and reads no clock.

module server

import sync.stdatomic
import time

// The kinds of timer. A connection keeps the heap index of each of its own
// (WinConn.park_timer, WinConn.wake_timer, WinConn.close_timer).
const win_timer_park = u8(0) // the deadline of its park
const win_timer_wake = u8(1) // its subscription's wake_after
const win_timer_close = u8(2) // its client's time to close too

// WinTimer is one armed timer: when it is due, whose it is, and of which kind.
struct WinTimer {
	at   u64 // monotonic ns
	fd   int // the connection
	kind u8
}

// arm_park_timer is park's slow path: arm (or move) cs's park deadline, as
// the watch its request just parked on asked for (WinWorker.park_ms: > 0 from
// now; 0 = Limits.park_timeout_ms; < 0 = none). Reads the clock itself: the
// batch clock only runs while a Limits timeout or a timer is armed.
@[direct_array_access; noinline]
fn (mut w WinWorker) arm_park_timer(mut cs WinConn) {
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
	// The watch was armed for connection park_fd by the call that parks cs:
	// they are one connection. Anything else gets no deadline rather than
	// another connection's.
	if ns != 0 && w.park_fd == cs.fd {
		w.timer_add(ns, cs.fd, win_timer_park)
	}
}

// cancel_park_timer drops cs's armed park deadline (park, when the park ends).
@[inline]
fn (mut w WinWorker) cancel_park_timer(mut cs WinConn) {
	i := cs.park_timer
	cs.park_timer = -1
	w.timer_remove(i)
}

// cancel_wake_timer drops cs's wake_after timer.
@[inline]
fn (mut w WinWorker) cancel_wake_timer(mut cs WinConn) {
	i := cs.wake_timer
	cs.wake_timer = -1
	w.timer_remove(i)
}

// cancel_close_timer drops cs's staged close timer (close_conn).
@[inline]
fn (mut w WinWorker) cancel_close_timer(mut cs WinConn) {
	i := cs.close_timer
	cs.close_timer = -1
	w.timer_remove(i)
}

// timer_add arms a timer of connection fd, `ns` from now. The heap grows to
// the worker's high-water mark, then it is reused (len only shrinks): no
// allocation per park once warm.
fn (mut w WinWorker) timer_add(ns u64, fd int, kind u8) {
	t := WinTimer{
		at:   time.sys_mono_now() + ns
		fd:   fd
		kind: kind
	}
	w.timers << t
	w.timer_up(w.timers.len - 1, t)
}

// timer_remove takes entry i out of the heap: the last entry fills the hole
// and moves up or down to its place.
@[direct_array_access]
fn (mut w WinWorker) timer_remove(i int) {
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
fn (mut w WinWorker) timer_up(start int, t WinTimer) {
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
fn (mut w WinWorker) timer_down(start int, t WinTimer) {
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
// armed entry's connection exists: close_conn cancels every kind before it
// gives the slot up.
@[direct_array_access; inline]
fn (mut w WinWorker) timer_set(i int, t WinTimer) {
	w.timers[i] = t
	mut cs := w.conns[win_slot(t.fd)]
	if t.kind == win_timer_park {
		cs.park_timer = i
	} else if t.kind == win_timer_wake {
		cs.wake_timer = i
	} else {
		cs.close_timer = i
	}
}

// timer_wait_ms is how long the worker may block before the earliest timer is
// due: whole ms, rounded up, from a fresh clock (it runs only when the worker
// is about to block with a timer armed).
@[direct_array_access]
fn (w &WinWorker) timer_wait_ms() int {
	now := time.sys_mono_now()
	at := w.timers[0].at
	if at <= now {
		return 0
	}
	return int((at - now) / 1_000_000) + 1
}

// fire_timers runs every timer due by the batch clock, earliest first: a park
// times out (on_park_timeout), a wake_after timer wakes its subscription with
// .timeout (deliver_wake), and a connection whose client did not close in time is
// closed. Whatever they re-arm is due later than w.now, so
// the loop ends. It ends early once Server.shutdown() stopped the workers, as
// the batch of completions does: with many due at once, each slow, it would
// run long past the grace (#458). What is left ends with the worker (stop).
@[direct_array_access]
fn (mut w WinWorker) fire_timers() {
	mut budget := win_discard_last
	for w.timers.len > 0 && w.timers[0].at <= w.now && stdatomic.load_i64(&w.life.n) != life_ending {
		t := w.timers[0]
		mut cs := w.conns[win_slot(t.fd)]
		if t.kind == win_timer_park {
			w.cancel_park_timer(mut cs)
			w.on_park_timeout(t.fd, mut cs)
		} else if t.kind == win_timer_close {
			budget = w.end_staged_close(t.fd, mut cs, budget)
		} else {
			w.cancel_wake_timer(mut cs)
			w.deliver_wake(t.fd, mut cs, .timeout, 0, unsafe { nil }, 0)
		}
	}
}

// on_park_timeout runs the continuation of connection fd's park, whose
// deadline passed, with the timeout reason (event_loop.timed_out()): the
// watched fd is not ready. resume runs it and settles what it returns, as
// for a readiness; what differs is the watch it stops waiting on:
//   • a request-owned fd (watch_fd, watch_fd_deadline) nobody else waits on
//     is disarmed BEFORE the continuation runs: the fd is the continuation's,
//     and its timed_out() branch may close it, keep it, or watch it again
//     (vanilla#337);
//   • any other watch stays in place while the continuation runs, so a watch
//     on the same fd (keep waiting, with a new deadline) is its re-arm. Once
//     it stopped waiting there, leave_watch retires it: a caller-owned fd,
//     or one others wait on too, keeps a tombstone in the request's place
//     for the reply still due; the client's own socket only loses the watch.
// Out of line, like run_orphan: a park times out rarely.
@[direct_array_access; noinline]
fn (mut w WinWorker) on_park_timeout(fd int, mut cs WinConn) {
	ext_fd := cs.awaiting_fd
	i := win_slot(ext_fd)
	// The park's watch: the head of ext_fd's queue, or a slot behind it.
	head := ext_fd >= 0 && i < w.watches.len && w.watches[i].client_fd == fd
	if !head && (ext_fd < 0 || i >= w.watches.len || w.queued_slot(ext_fd, fd) < 0) {
		// A park always has its watch, so this does not happen; if it did,
		// nothing could ever resume the request: close it.
		w.close_conn(fd, mut cs)
		return
	}
	if head && ext_fd != fd && !w.watches[i].persistent && w.watches[i].queue.len == 0 {
		w.disarm(ext_fd)
	}
	w.timing_out = true
	w.resume(fd, mut cs, ext_fd, false)
}
