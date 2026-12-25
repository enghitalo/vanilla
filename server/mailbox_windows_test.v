// vtest build: windows
module server

import core
import iocp

// Unit tests for the IOCP worker's push mailbox ring (mailbox_windows.c.v):
// the size rounding, .full without blocking, .too_big, FIFO order across many
// laps, the sleep announcement's re-check and the wake it posts, and the
// shutdown handshake. The kqueue worker's twin is mailbox_darwin_test.v;
// delivery to connections and producer threads are tests/conn_push_test.v.

// mb_take is the worker's side, as drain_mailbox does it: the next message's
// tag and first data byte, then the slot is freed.
fn mb_take(mut m WinMailbox) ?(u64, int) {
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

// mb_wakes counts the mailbox wakes waiting in the port, and takes them.
fn mb_wakes(port voidptr) int {
	mut got := [4]iocp.Completion{}
	n := iocp.wait(port, &got[0], 4, 0)
	for i in 0 .. n {
		assert unsafe { got[i].overlapped == nil } && got[i].key == win_key_mailbox
	}
	return n
}

fn test_mailbox_rounds_up_and_reports_full() {
	mut m := unsafe { &WinMailbox(new_win_mailbox(3)) }
	assert m.slots.len == 4
	for i in 0 .. 4 {
		assert win_mailbox_post(voidptr(m), 4, 1, u64(i), []u8{}) == .ok
	}
	assert win_mailbox_post(voidptr(m), 4, 1, 99, []u8{}) == .full
	tag, _ := mb_take(mut m) or { panic('empty') }
	assert tag == 0
	assert win_mailbox_post(voidptr(m), 4, 1, 4, []u8{}) == .ok // a slot came back
	stats := push_stats_windows([voidptr(m)])
	assert stats.posted == 5 && stats.full == 1
	assert win_mailbox_post(voidptr(m), 4, 1, 0, []u8{len: win_mailbox_inline + 1}) == .too_big
	assert win_mailbox_post(voidptr(m), 4, 1, 0, []u8{len: win_mailbox_inline}) == .full // fits, but no room
}

fn test_mailbox_keeps_fifo_order_over_many_laps() {
	mut m := unsafe { &WinMailbox(new_win_mailbox(8)) }
	mut next := u64(0)
	mut want := u64(0)
	for round in 0 .. 1000 {
		for _ in 0 .. 1 + round % 8 {
			b := [u8(next & 0xff)]
			if win_mailbox_post(voidptr(m), 4, 2, next, b[..]) == .ok {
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

// A post to a worker that announced its wait takes the announcement and wakes
// the worker's port, once for a burst; a post to a worker that did not
// announce wakes nothing.
fn test_mailbox_announce_sees_a_ready_post() ! {
	port := iocp.create_iocp(1)!
	defer {
		iocp.close_handle(port)
	}
	mut m := unsafe { &WinMailbox(new_win_mailbox(4)) }
	m.arm(port)
	assert m.wake_port == port
	assert mb_wakes(port) == 0
	assert !m.announce() // nothing posted: the worker may block
	assert m.sleeping == 1
	assert win_mailbox_post(voidptr(m), 4, 0, 7, []u8{}) == .ok // takes the announcement, posts the wake
	assert m.sleeping == 0
	assert win_mailbox_post(voidptr(m), 4, 0, 8, []u8{}) == .ok // the worker is awake: no second wake
	assert mb_wakes(port) == 1
	assert m.announce() // a post is ready: do not block
	assert m.sleeping == 0
	tag, _ := mb_take(mut m) or { panic('empty') }
	assert tag == 7
	mb_take(mut m) or { panic('empty') }
	assert win_mailbox_post(voidptr(m), 4, 0, 9, []u8{}) == .ok // no announcement: no wake
	assert mb_wakes(port) == 0
	// A nil handle and a handle without a mailbox post nothing.
	assert core.ConnHandle{}.post_wake(1) == .unsupported
	assert core.ConnHandle{
		fd: 4
	}.post_bytes(1, [u8(1)]) == .unsupported
}

// The shutdown handshake. Server.shutdown() on an idle mailbox (nothing
// subscribed on its worker, or the worker never ran) holds no in-flight count,
// and the worker that arms it afterwards wakes itself. On an armed one it holds
// one count (the worker gives it back after delivering .shutdown) and wakes the
// worker, once.
fn test_mailbox_shutdown_handshake() ! {
	mut inflight := &core.Counter{}
	// Idle, then armed late.
	port_a := iocp.create_iocp(1)!
	defer {
		iocp.close_handle(port_a)
	}
	mut idle := unsafe { &WinMailbox(new_win_mailbox(0)) }
	assert idle.slots.len == 0 && unsafe { idle.wake_port == nil }
	win_mailbox_signal_shutdown(voidptr(idle), inflight)
	assert idle.state == win_sig_early
	assert inflight.n == 0, 'shutdown waits for a worker with nothing to tell'
	idle.arm(port_a)
	assert idle.state == win_sig_early
	assert mb_wakes(port_a) == 1, 'a late arm must wake its own worker'
	// Armed, then signalled (twice).
	port_b := iocp.create_iocp(1)!
	defer {
		iocp.close_handle(port_b)
	}
	mut armed := unsafe { &WinMailbox(new_win_mailbox(0)) }
	armed.arm(port_b)
	assert armed.state == win_sig_armed
	assert mb_wakes(port_b) == 0
	win_mailbox_signal_shutdown(voidptr(armed), inflight)
	assert armed.state == win_sig_signalled
	assert inflight.n == 1, 'the armed worker owes one count'
	win_mailbox_signal_shutdown(voidptr(armed), inflight)
	assert inflight.n == 1, 'a second shutdown takes nothing more'
	assert mb_wakes(port_b) == 1
}
