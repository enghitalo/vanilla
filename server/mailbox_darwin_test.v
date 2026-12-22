// vtest build: macos
module server

import core
import kqueue

// Unit tests for the kqueue worker's push mailbox ring (mailbox_darwin.c.v):
// the size rounding, .full without blocking, .too_big, FIFO order across many
// laps, the sleep announcement's re-check and the wake it triggers, and the
// shutdown handshake. Delivery to connections and producer threads are
// tests/conn_push_test.v.

// mb_take is the worker's side, as drain_mailbox does it: the next message's
// tag and first data byte, then the slot is freed.
fn mb_take(mut m KqMailbox) ?(u64, int) {
	if !m.ready() {
		return none
	}
	pos := m.head
	slot := unsafe { &m.slots[int(pos & m.mask)] }
	tag := slot.tag
	first := if slot.len > 0 { int(slot.data[0]) } else { -1 }
	unsafe {
		slot.seq = pos + m.mask + 1
	}
	m.head = pos + 1
	return tag, first
}

// mb_wakes counts the mailbox wake events waiting in kq (and takes them): 0
// when nothing triggered it, 1 after any number of triggers.
fn mb_wakes(kq int) int {
	mut evs := [4]C.kevent{}
	n := kqueue.wait_kqueue(kq, &evs[0], 4, 0)
	for i in 0 .. n {
		assert evs[i].filter == kqueue.evfilt_user && evs[i].ident == kq_mailbox_ident
		assert evs[i].udata == kq_mailbox_udata, 'the worker loop tells this event by its udata'
	}
	return n
}

fn test_mailbox_rounds_up_and_reports_full() {
	mut m := unsafe { &KqMailbox(new_kq_mailbox(3)) }
	assert m.slots.len == 4
	for i in 0 .. 4 {
		assert kq_mailbox_post(voidptr(m), 5, 1, u64(i), []u8{}) == .ok
	}
	assert kq_mailbox_post(voidptr(m), 5, 1, 99, []u8{}) == .full
	tag, _ := mb_take(mut m) or { panic('empty') }
	assert tag == 0
	assert kq_mailbox_post(voidptr(m), 5, 1, 4, []u8{}) == .ok // a slot came back
	stats := push_stats_darwin([voidptr(m)])
	assert stats.posted == 5 && stats.full == 1
	assert kq_mailbox_post(voidptr(m), 5, 1, 0, []u8{len: kq_mailbox_inline + 1}) == .too_big
	assert kq_mailbox_post(voidptr(m), 5, 1, 0, []u8{len: kq_mailbox_inline}) == .full // fits, but no room
}

fn test_mailbox_keeps_fifo_order_over_many_laps() {
	mut m := unsafe { &KqMailbox(new_kq_mailbox(8)) }
	mut next := u64(0)
	mut want := u64(0)
	for round in 0 .. 1000 {
		for _ in 0 .. 1 + round % 8 {
			b := [u8(next & 0xff)]
			if kq_mailbox_post(voidptr(m), 1, 2, next, b[..]) == .ok {
				next++
			}
		}
		for _ in 0 .. round % 5 {
			tag, first := mb_take(mut m) or { break }
			assert tag == want
			assert first == int(want & 0xff)
			want++
		}
	}
	for {
		tag, _ := mb_take(mut m) or { break }
		assert tag == want
		want++
	}
	assert want == next
}

// A post to a worker that announced its wait takes the announcement and
// triggers the mailbox's event in the worker's kqueue, once for a burst; a
// post to a worker that did not announce triggers nothing.
fn test_mailbox_announce_sees_a_ready_post() {
	kq := kqueue.create_kqueue_fd()
	assert kq >= 0
	defer {
		C.close(kq)
	}
	mut m := unsafe { &KqMailbox(new_kq_mailbox(4)) }
	armed := m.arm(kq)
	assert armed && m.wake_kq == kq
	assert mb_wakes(kq) == 0
	assert !m.announce() // nothing posted: the worker may block
	assert m.sleeping == 1
	assert kq_mailbox_post(voidptr(m), 1, 0, 7, []u8{}) == .ok // takes the announcement, triggers the event
	assert m.sleeping == 0
	assert kq_mailbox_post(voidptr(m), 1, 0, 8, []u8{}) == .ok // the worker is awake: no second trigger
	assert mb_wakes(kq) == 1
	assert m.announce() // a post is ready: do not block
	assert m.sleeping == 0
	tag, _ := mb_take(mut m) or { panic('empty') }
	assert tag == 7
	mb_take(mut m) or { panic('empty') }
	assert kq_mailbox_post(voidptr(m), 1, 0, 9, []u8{}) == .ok // no announcement: no trigger
	assert mb_wakes(kq) == 0
	// A nil handle and a handle without a mailbox post nothing.
	assert core.ConnHandle{}.post_wake(1) == .unsupported
	assert core.ConnHandle{
		fd: 3
	}.post_bytes(1, [u8(1)]) == .unsupported
}

// The shutdown handshake. A mailbox has no wake event until it is armed.
// Server.shutdown() on an idle one (nothing subscribed on its worker, or the
// worker never ran) holds no in-flight count, and the worker that arms it
// afterwards wakes itself. On an armed one it holds one count (the worker
// gives it back after delivering .shutdown) and triggers the event, once.
fn test_mailbox_shutdown_handshake() {
	mut inflight := &core.Counter{}
	// Idle, then armed late.
	kq_a := kqueue.create_kqueue_fd()
	assert kq_a >= 0
	defer {
		C.close(kq_a)
	}
	mut idle := unsafe { &KqMailbox(new_kq_mailbox(0)) }
	assert idle.slots.len == 0 && idle.wake_kq == -1
	kq_mailbox_signal_shutdown(voidptr(idle), inflight)
	assert idle.state == kq_sig_early
	assert inflight.n == 0, 'shutdown waits for a worker with nothing to tell'
	idle_armed := idle.arm(kq_a)
	assert idle_armed
	assert idle.state == kq_sig_early
	assert mb_wakes(kq_a) == 1, 'a late arm must wake its own worker'
	// Armed, then signalled (twice).
	kq_b := kqueue.create_kqueue_fd()
	assert kq_b >= 0
	defer {
		C.close(kq_b)
	}
	mut armed := unsafe { &KqMailbox(new_kq_mailbox(0)) }
	armed_ok := armed.arm(kq_b)
	assert armed_ok
	assert armed.state == kq_sig_armed
	assert mb_wakes(kq_b) == 0
	kq_mailbox_signal_shutdown(voidptr(armed), inflight)
	assert armed.state == kq_sig_signalled
	assert inflight.n == 1, 'the armed worker owes one count'
	kq_mailbox_signal_shutdown(voidptr(armed), inflight)
	assert inflight.n == 1, 'a second shutdown takes nothing more'
	assert mb_wakes(kq_b) == 1
	// A kqueue that is gone: the worker gets no wake event, and says so.
	mut lost := unsafe { &KqMailbox(new_kq_mailbox(0)) }
	lost_armed := lost.arm(-1)
	assert !lost_armed && lost.state == kq_sig_idle
}
