module backend_epoll

// Park deadlines (vanilla#200): a request parked on a watch (.suspend) is
// bounded by its watch's deadline (watch_fd_deadline) or by
// Limits.park_timeout_ms. When it passes first, the continuation runs ONCE
// with event_loop.timed_out() true (on_park_timeout), so the app answers 504
// and cleans up, instead of the request and its client waiting as long as the
// fd does: a hung database or upstream, a pipe whose writer died.
//
// The read, write and idle deadlines live in the connections themselves and
// are swept; these do not, for two reasons. The sweep and its clock run only
// when a Limits timeout is set, and a per-watch deadline must hold with
// default Limits. And a scan per interval over every connection would be the
// cost of every park. So each worker keeps the armed deadlines in a binary
// min-heap (PlainState.timers, one entry per parked connection, its index in
// ConnState.park_timer): arming and cancelling (every park and every resume)
// are O(log n), the earliest deadline bounds the epoll_wait timeout, and a
// deadline fires within about a millisecond of its time. A worker with
// nothing armed pays one length check per loop iteration. The same heap holds
// the wake_after timers of subscribed connections (vanilla#230, timer_wake,
// ConnState.wake_timer), which wake their wake fn with .timeout.
import core
import epoll
import sync.stdatomic
import time

// The heap holds four kinds of timers, each a connection's own: the deadline
// of its park (timer_park), the wake_after timer of its subscription
// (timer_wake, vanilla#230: its wake fn runs with .timeout), the deadlines
// of its watch_fd_stream waits (timer_wait, vanilla#141), and the time that its
// client has to close behind the server (timer_close, vanilla#272), which never
// is with a park. A connection keeps the index of each (ConnState.park_timer, for
// the first and the last, wake_timer, StreamWait.timer).
const timer_park = u8(0)
const timer_wake = u8(1)
const timer_wait = u8(2)
const timer_close = u8(3)

// ParkTimer is one armed timer: when it is due, whose it is, and of which kind.
struct ParkTimer {
	at   u64 // monotonic ns
	fd   int // the client connection; its ConnState index of this kind is this entry's slot
	kind u8  // timer_park, timer_wake, timer_wait or timer_close
mut:
	wait u16 // timer_wait: which one of ConnState.streams
}

// arm_park_timer is park_conn's slow path: arm (or move) cs's park deadline,
// timeout_ms from now (0 = Limits.park_timeout_ms; < 0 = none). Reads the
// clock itself: the batch clock only runs while a Limits timeout or a
// deadline is armed.
@[direct_array_access; noinline]
fn (mut st PlainState) arm_park_timer(mut cs ConnState, fd int, timeout_ms int) {
	if cs.park_timer >= 0 {
		st.cancel_park_timer(mut cs)
	}
	if timeout_ms < 0 || (timeout_ms == 0 && st.park_ns == 0) {
		return
	}
	st.push_timer(ParkTimer{
		at: st.park_deadline(timeout_ms)
		fd: fd
	})
}

// park_deadline is when a wait of timeout_ms from now is over (0 =
// Limits.park_timeout_ms).
@[inline]
fn (st &PlainState) park_deadline(timeout_ms int) u64 {
	return time.sys_mono_now() +
		if timeout_ms > 0 { u64(timeout_ms) * 1_000_000 } else { st.park_ns }
}

// push_timer puts t in the heap. It grows to the worker's high-water mark of
// timers, then is reused (len only shrinks): no allocation per park once warm.
@[inline]
fn (mut st PlainState) push_timer(t ParkTimer) {
	st.timers << t
	st.timer_up(st.timers.len - 1, t)
}

// cancel_park_timer drops cs's armed park deadline (unpark_conn), or the time of
// its staged close (close_conn).
@[inline]
fn (mut st PlainState) cancel_park_timer(mut cs ConnState) {
	i := cs.park_timer
	cs.park_timer = -1
	st.timer_remove(i)
}

// timer_remove takes entry i out of the heap: the last entry fills the hole
// and moves up or down to its place.
@[direct_array_access]
fn (mut st PlainState) timer_remove(i int) {
	last := st.timers[st.timers.len - 1]
	unsafe {
		st.timers.len = st.timers.len - 1
	}
	if i >= st.timers.len {
		return // it was the last entry
	}
	if i > 0 && last.at < st.timers[(i - 1) / 2].at {
		st.timer_up(i, last)
	} else {
		st.timer_down(i, last)
	}
}

// timer_up places t at slot i or above it (sift up).
@[direct_array_access]
fn (mut st PlainState) timer_up(start int, t ParkTimer) {
	mut i := start
	for i > 0 {
		p := (i - 1) / 2
		if st.timers[p].at <= t.at {
			break
		}
		st.timer_set(i, st.timers[p])
		i = p
	}
	st.timer_set(i, t)
}

// timer_down places t at slot i or below it (sift down).
@[direct_array_access]
fn (mut st PlainState) timer_down(start int, t ParkTimer) {
	n := st.timers.len
	mut i := start
	for {
		mut c := 2 * i + 1
		if c >= n {
			break
		}
		if c + 1 < n && st.timers[c + 1].at < st.timers[c].at {
			c++
		}
		if st.timers[c].at >= t.at {
			break
		}
		st.timer_set(i, st.timers[c])
		i = c
	}
	st.timer_set(i, t)
}

// timer_set stores t at slot i and tells its connection where it is. Every
// armed entry's connection exists: close_conn cancels every kind (the park's
// through unpark_conn, the waits' through end_waits) before it clears the slot.
@[direct_array_access; inline]
fn (mut st PlainState) timer_set(i int, t ParkTimer) {
	st.timers[i] = t
	if t.kind == timer_park || t.kind == timer_close {
		st.conns[t.fd].park_timer = i
	} else if t.kind == timer_wake {
		st.conns[t.fd].wake_timer = i
	} else {
		st.conns[t.fd].streams[t.wait].timer = i
	}
}

// arm_wake_timer arms (or moves) cs's wake_after timer, ms from now.
@[noinline]
fn (mut st PlainState) arm_wake_timer(mut cs ConnState, fd int, ms int) {
	if cs.wake_timer >= 0 {
		st.cancel_wake_timer(mut cs)
	}
	st.push_timer(ParkTimer{
		at:   st.park_deadline(ms)
		fd:   fd
		kind: timer_wake
	})
}

// cancel_wake_timer drops cs's wake_after timer.
@[inline]
fn (mut st PlainState) cancel_wake_timer(mut cs ConnState) {
	i := cs.wake_timer
	cs.wake_timer = -1
	st.timer_remove(i)
}

// park_wait_ms is how long the worker may block before the earliest park
// deadline is due: whole ms, rounded up, from a fresh clock (it runs only
// when the worker is about to block with a deadline armed).
@[direct_array_access]
fn (st &PlainState) park_wait_ms() int {
	now := time.sys_mono_now()
	at := st.timers[0].at
	if at <= now {
		return 0
	}
	return int((at - now) / 1_000_000) + 1
}

// fire_timers runs every timer due by the batch clock, earliest first: a park
// times out (on_park_timeout), so does a stream's wait (on_wait_timeout), a
// wake_after timer wakes its subscription with .timeout (deliver_wake), and a
// connection whose client did not close in time is closed (end_staged_close).
// Whatever they re-arm is due later than st.now, so the loop ends. It ends
// early once Server.shutdown() stopped the workers, as the batch of events
// does: with many due at once, each slow, it would run long past the grace
// (#452). What is left ends with the worker (end_worker).
@[direct_array_access]
fn fire_timers(h core.Handler, mut reactor Reactor, epoll_fd int, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, state voidptr, stop &core.Counter) {
	mut budget := discard_last
	for st.timers.len > 0 && st.timers[0].at <= st.now && stdatomic.load_i64(&stop.n) >= 0 {
		fd := st.timers[0].fd
		kind := st.timers[0].kind
		mut cs := st.conns[fd]
		if kind == timer_park {
			cs.park_timer = -1
			st.timer_remove(0)
			on_park_timeout(h, mut reactor, epoll_fd, fd, limits, counter, active_conns, mut st, mut
				cs, state)
		} else if kind == timer_wait {
			i := int(st.timers[0].wait)
			cs.streams[i].timer = -1
			st.timer_remove(0)
			on_wait_timeout(mut reactor, epoll_fd, fd, i, limits, counter, active_conns, mut st,
				state)
		} else if kind == timer_close {
			budget = end_staged_close(epoll_fd, fd, active_conns, mut st, mut cs, budget)
		} else {
			cs.wake_timer = -1
			st.timer_remove(0)
			deliver_wake(mut reactor, epoll_fd, fd, .timeout, 0, unsafe { nil }, 0, limits, counter,
				active_conns, mut st, mut cs, state)
		}
	}
}

// on_park_timeout runs the continuation of connection fd's park, whose
// deadline passed, with the timeout reason (event_loop.timed_out()): the
// watched fd is not ready. What it returns is handled as for a readiness
// resume (resume_step). The watch it stops waiting on is retired, so a
// readiness that comes later never runs it for this request again: a
// request-owned one before the continuation runs, which may then close the
// fd (#337), any other once it has returned (retire_watch). Out of line,
// like run_tombstone: a park times out rarely, and the worker loop, into
// which fire_timers is inlined, then carries none of this cold code.
@[direct_array_access; manualfree; noinline]
fn on_park_timeout(h core.Handler, mut reactor Reactor, epoll_fd int, fd int, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, mut cs ConnState, state voidptr) {
	// Held across the continuation, as by on_watch_ready: the park's own count
	// goes at the unpark below, and a .done response counts only while it is
	// written, so without it Server.shutdown() could see zero in between.
	stdatomic.add_i64(&counter.n, 1)
	defer {
		stdatomic.add_i64(&counter.n, -1)
	}
	ext_fd := cs.awaiting_fd
	// The parked request: the fd's single watch, or this client's live slot in
	// its pipelined queue (not necessarily the head: each slot has its own
	// deadline).
	mut cont := core.WakeFn(unsafe { nil })
	mut udata := voidptr(unsafe { nil })
	mut owned := false // a request-owned single watch on another fd than the client's
	if ext_fd >= 0 && ext_fd < reactor.watches.len && reactor.watches[ext_fd].active {
		if reactor.watches[ext_fd].queue.len == 0 {
			if reactor.watches[ext_fd].client_fd == fd {
				cont = reactor.watches[ext_fd].cont
				udata = reactor.watches[ext_fd].udata
				owned = ext_fd != fd && !reactor.watches[ext_fd].persistent
			}
		} else {
			for i in 0 .. reactor.watches[ext_fd].queue.len {
				if !reactor.watches[ext_fd].queue[i].dead
					&& !reactor.watches[ext_fd].queue[i].stream
					&& reactor.watches[ext_fd].queue[i].client_fd == fd {
					cont = reactor.watches[ext_fd].queue[i].cont
					udata = reactor.watches[ext_fd].queue[i].udata
					break
				}
			}
		}
	}
	if cont == unsafe { nil } {
		// A park always has its watch, so this does not happen; if it did,
		// nothing could ever resume the request: close it.
		close_client(mut reactor, epoll_fd, fd, active_conns, mut st)
		return
	}
	unpark_conn(mut st, mut cs)
	if owned {
		// A request-owned watch leaves the epoll set BEFORE the continuation
		// runs (#337): the fd is the continuation's, and its timed_out() branch
		// may close it. A DEL after that, by number, could only hit whatever has
		// the number by then, maybe a connection the accept thread just
		// registered here. Detached first, the number is never touched again:
		// the continuation may close the fd, keep it, or watch it again (a new
		// registration, as for any fd: register_watch).
		reactor.reactor_clear(ext_fd)
		epoll.detach_fd_from_epoll(epoll_fd, ext_fd)
	}
	mut event_loop := conn_loop(mut reactor, epoll_fd, fd, cs.conn_id)
	event_loop.reason = .timeout
	// Any other watch stays in place while the continuation runs, so a re-arm
	// of the same fd (keep waiting, with a new deadline) updates it in place:
	// a slot in a pipelined queue, a caller-owned fd, the client's own socket.
	core.set_queue_file_allowed(false) // no file from a continuation (on_watch_ready)
	step := call_wake(cont, mut cs.write_buf, ext_fd, false, udata, state, mut event_loop)
	core.set_queue_file_allowed(true)
	if !owned && (step != .suspend || event_loop.last_watched != ext_fd) {
		retire_watch(mut reactor, epoll_fd, ext_fd, fd)
	}
	resume_step(h, mut reactor, epoll_fd, if owned { -1 } else { ext_fd }, fd, step, mut
		event_loop, limits, active_conns, mut st, mut cs, state)
}

// retire_watch takes connection fd's timed-out park off ext_fd once its
// continuation stopped waiting there:
//   - its own socket (parked on its writability): the watch goes and the
//     socket gets its connection registration back;
//   - a pipelined queue, or a caller-owned (persistent) single watch: the
//     reply still due belongs to this request, so its slot becomes a
//     tombstone, as on a client disconnect (close_client): drain_pipelined
//     runs the continuation against the scratch buffer when that reply
//     arrives, consuming it in order, and the fd stays open for reuse.
// A request-owned single watch on another fd never gets here:
// on_park_timeout cleared it and took the fd out of the epoll set before the
// continuation ran (never closed: the continuation owns it, as on readiness).
fn retire_watch(mut reactor Reactor, epoll_fd int, ext_fd int, fd int) {
	if ext_fd < 0 || ext_fd >= reactor.watches.len || !reactor.watches[ext_fd].active {
		return
	}
	if reactor.watches[ext_fd].queue.len > 0 {
		reactor.reactor_mark_dead(ext_fd, fd)
		return
	}
	if reactor.watches[ext_fd].client_fd != fd {
		return // not this park's watch (the continuation armed another one on the number)
	}
	if ext_fd == fd {
		reactor.reactor_clear(ext_fd)
		epoll.mod_fd_in_epoll(epoll_fd, fd, client_in())
		return
	}
	if !reactor.reactor_orphan_single(ext_fd, fd) {
		// Not reached by a park that timed out request-owned (see above); like
		// every detach after a continuation, it goes through the guard.
		reactor.reactor_clear(ext_fd)
		reactor.detach_watch_fd(epoll_fd, ext_fd)
	}
}
