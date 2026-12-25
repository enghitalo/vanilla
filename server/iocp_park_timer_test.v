// vtest build: windows
module server

import core

// Unit tests for the IOCP worker's timer heap (park_deadline_windows.c.v): the
// min-heap order, and the back-index every entry keeps in its connection
// (WinConn.park_timer), through arms, re-arms, cancels from the middle and
// pops. The kqueue worker's twin is kqueue_park_timer_test.v; the e2e
// behaviour (what a timed-out park does) is tests/park_deadline_test.v.
// The connections are made up: number n is fd n * 4, as a socket's is.

fn kt_worker(n int) &WinWorker {
	mut w := &WinWorker{
		conns:    []&WinConn{len: n, init: unsafe { nil }}
		inflight: &core.Counter{}
	}
	for i in 0 .. n {
		w.conns[i] = &WinConn{
			fd: i * 4
		}
	}
	return w
}

fn kt_push(mut w WinWorker, fd int, at u64) {
	t := WinTimer{
		at: at
		fd: fd
	}
	w.timers << t
	w.timer_up(w.timers.len - 1, t)
}

// kt_ok: the heap order holds, and every entry's connection knows its slot.
fn kt_ok(w &WinWorker) bool {
	for i, t in w.timers {
		if i > 0 && w.timers[(i - 1) / 2].at > t.at {
			return false
		}
		if w.conns[win_slot(t.fd)].park_timer != i {
			return false
		}
	}
	return true
}

fn test_heap_keeps_order_and_back_indexes() {
	mut w := kt_worker(64)
	mut x := u64(12345)
	for n in 0 .. 64 {
		x = x * 6364136223846793005 + 1442695040888963407 // an LCG: duplicates included
		kt_push(mut w, n * 4, (x >> 33) % 50)
		assert kt_ok(w)
	}
	// Cancel every third connection: most sit in the middle of the heap.
	for n := 0; n < 64; n += 3 {
		mut cs := w.conns[n]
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
		w.conns[win_slot(t.fd)].park_timer = -1
		w.timer_remove(0)
		assert kt_ok(w)
	}
	for n in 0 .. 64 {
		assert w.conns[n].park_timer == -1
	}
}

// kt_watch is what iocp_async_register records for the park that follows: the
// connection, and the deadline its watch asked for.
fn kt_watch(mut w WinWorker, fd int, timeout_ms int) {
	w.park_fd = fd
	w.park_ms = timeout_ms
}

fn test_arm_resolves_the_deadline() {
	mut w := kt_worker(4)
	mut cs := w.conns[1]
	// No default and none of its own: nothing armed.
	kt_watch(mut w, cs.fd, 0)
	w.arm_park_timer(mut cs)
	assert w.timers.len == 0 && cs.park_timer == -1
	// Its own.
	kt_watch(mut w, cs.fd, 50)
	w.arm_park_timer(mut cs)
	assert w.timers.len == 1 && cs.park_timer == 0
	first := w.timers[0].at
	// Re-armed: moved, never duplicated.
	kt_watch(mut w, cs.fd, 5000)
	w.arm_park_timer(mut cs)
	assert w.timers.len == 1 && w.timers[0].at > first
	// 0 takes Limits.park_timeout_ms; a negative timeout exempts the park.
	w.park_ns = 100 * 1_000_000
	mut cs2 := w.conns[2]
	kt_watch(mut w, cs2.fd, 0)
	w.arm_park_timer(mut cs2)
	assert w.timers.len == 2 && cs2.park_timer >= 0
	assert kt_ok(w)
	assert w.timers[0].fd == cs2.fd // 100 ms is due before 5000 ms
	kt_watch(mut w, cs2.fd, -1)
	w.arm_park_timer(mut cs2)
	assert w.timers.len == 1 && cs2.park_timer == -1
	assert kt_ok(w)
	// A deadline recorded for another connection than the one that parks is
	// never armed: no connection gets another one's deadline.
	kt_watch(mut w, w.conns[3].fd, 50)
	w.arm_park_timer(mut cs2)
	assert w.timers.len == 1 && cs2.park_timer == -1
}

// park arms the deadline with the park and cancels it with the resume, and
// the in-flight count moves with them; with no deadline anywhere a park
// touches no heap.
fn test_park_arms_and_cancels() {
	mut w := kt_worker(8)
	mut cs := w.conns[3]
	watched := 28
	kt_watch(mut w, cs.fd, 0)
	w.park(mut cs, watched)
	assert cs.awaiting_fd == watched && cs.park_timer == -1 && w.timers.len == 0
	assert w.inflight.n == 1
	w.park(mut cs, -1)
	assert cs.awaiting_fd == -1 && w.inflight.n == 0
	kt_watch(mut w, cs.fd, 200)
	w.park(mut cs, watched)
	assert cs.park_timer == 0 && w.timers.len == 1 && w.timers[0].fd == cs.fd
	w.park(mut cs, -1)
	assert cs.park_timer == -1 && w.timers.len == 0 && w.inflight.n == 0
	// With Limits.park_timeout_ms, every park has one. Two parks, one resumes:
	// the other's entry stays, re-indexed.
	w.park_ns = 50 * 1_000_000
	mut cs5 := w.conns[5]
	kt_watch(mut w, cs.fd, 0)
	w.park(mut cs, watched)
	kt_watch(mut w, cs5.fd, 0)
	w.park(mut cs5, watched)
	assert w.timers.len == 2 && kt_ok(w)
	w.park(mut cs, -1)
	assert w.timers.len == 1 && w.timers[0].fd == cs5.fd && cs5.park_timer == 0
}
