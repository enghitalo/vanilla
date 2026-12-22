// vtest build: macos
module server

import core

// Unit tests for the kqueue worker's park-deadline heap
// (park_deadline_darwin.c.v): the min-heap order, and the back-index every
// entry keeps in its connection (KqConn.park_timer), through arms, re-arms,
// cancels from the middle and pops. The epoll worker's twin is
// backend_epoll/park_timer_test.v; the e2e behaviour (what a timed-out park
// does) is tests/park_deadline_test.v.

fn kt_worker(n int) &KqWorker {
	mut w := &KqWorker{
		conns:    []&KqConn{len: n, init: unsafe { nil }}
		dead:     &KqConn{}
		inflight: &core.Counter{}
	}
	for fd in 0 .. n {
		w.conns[fd] = &KqConn{}
	}
	return w
}

fn kt_push(mut w KqWorker, fd int, at u64) {
	t := KqTimer{
		at: at
		fd: fd
	}
	w.timers << t
	w.timer_up(w.timers.len - 1, t)
}

// kt_ok: the heap order holds, and every entry's connection knows its slot.
fn kt_ok(w &KqWorker) bool {
	for i, t in w.timers {
		if i > 0 && w.timers[(i - 1) / 2].at > t.at {
			return false
		}
		if w.conns[t.fd].park_timer != i {
			return false
		}
	}
	return true
}

fn test_heap_keeps_order_and_back_indexes() {
	mut w := kt_worker(64)
	mut x := u64(12345)
	for fd in 0 .. 64 {
		x = x * 6364136223846793005 + 1442695040888963407 // an LCG: duplicates included
		kt_push(mut w, fd, (x >> 33) % 50)
		assert kt_ok(w)
	}
	// Cancel every third connection: most sit in the middle of the heap.
	for fd := 0; fd < 64; fd += 3 {
		mut cs := w.conns[fd]
		w.cancel_park_timer(mut cs)
		assert cs.park_timer == -1
		assert kt_ok(w)
	}
	assert w.timers.len == 64 - 22
	// Pop in deadline order, as fire_timers does.
	mut last := u64(0)
	for w.timers.len > 0 {
		t := w.timers[0]
		assert t.at >= last
		last = t.at
		w.conns[t.fd].park_timer = -1
		w.timer_remove(0)
		assert kt_ok(w)
	}
	for fd in 0 .. 64 {
		assert w.conns[fd].park_timer == -1
	}
}

// kt_watch is what kqueue_async_register records for the park that follows:
// the connection, and the deadline its watch asked for.
fn kt_watch(mut w KqWorker, fd int, timeout_ms int) {
	w.park_fd = fd
	w.park_ms = timeout_ms
}

fn test_arm_resolves_the_deadline() {
	mut w := kt_worker(4)
	mut cs := w.conns[1]
	// No default and none of its own: nothing armed.
	kt_watch(mut w, 1, 0)
	w.arm_park_timer(mut cs)
	assert w.timers.len == 0 && cs.park_timer == -1
	// Its own.
	kt_watch(mut w, 1, 50)
	w.arm_park_timer(mut cs)
	assert w.timers.len == 1 && cs.park_timer == 0
	first := w.timers[0].at
	// Re-armed: moved, never duplicated.
	kt_watch(mut w, 1, 5000)
	w.arm_park_timer(mut cs)
	assert w.timers.len == 1 && w.timers[0].at > first
	// 0 takes Limits.park_timeout_ms; a negative timeout exempts the park.
	w.park_ns = 100 * 1_000_000
	mut cs2 := w.conns[2]
	kt_watch(mut w, 2, 0)
	w.arm_park_timer(mut cs2)
	assert w.timers.len == 2 && cs2.park_timer >= 0
	assert kt_ok(w)
	assert w.timers[0].fd == 2 // 100 ms is due before 5000 ms
	kt_watch(mut w, 2, -1)
	w.arm_park_timer(mut cs2)
	assert w.timers.len == 1 && cs2.park_timer == -1
	assert kt_ok(w)
	// A deadline recorded for another connection than the one that parks is
	// never armed: no connection gets another one's deadline.
	kt_watch(mut w, 3, 50)
	w.arm_park_timer(mut cs2)
	assert w.timers.len == 1 && cs2.park_timer == -1
}

// park arms the deadline with the park and cancels it with the resume, and
// the in-flight count moves with them; with no deadline anywhere a park
// touches no heap.
fn test_park_arms_and_cancels() {
	mut w := kt_worker(8)
	mut cs := w.conns[3]
	kt_watch(mut w, 3, 0)
	w.park(mut cs, 7)
	assert cs.awaiting_fd == 7 && cs.park_timer == -1 && w.timers.len == 0
	assert w.inflight.n == 1
	w.park(mut cs, -1)
	assert cs.awaiting_fd == -1 && w.inflight.n == 0
	kt_watch(mut w, 3, 200)
	w.park(mut cs, 7)
	assert cs.park_timer == 0 && w.timers.len == 1 && w.timers[0].fd == 3
	w.park(mut cs, -1)
	assert cs.park_timer == -1 && w.timers.len == 0 && w.inflight.n == 0
	// With Limits.park_timeout_ms, every park has one. Two parks, one resumes:
	// the other's entry stays, re-indexed.
	w.park_ns = 50 * 1_000_000
	mut cs5 := w.conns[5]
	kt_watch(mut w, 3, 0)
	w.park(mut cs, 7)
	kt_watch(mut w, 5, 0)
	w.park(mut cs5, 7)
	assert w.timers.len == 2 && kt_ok(w)
	w.park(mut cs, -1)
	assert w.timers.len == 1 && w.timers[0].fd == 5 && cs5.park_timer == 0
}
