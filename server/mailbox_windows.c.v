// The per-worker mailbox on Windows (vanilla#230): how any thread posts to a
// connection an IOCP worker owns (core.ConnHandle.post_wake / post_bytes)
// without touching the connection, and how Server.shutdown() tells the worker
// to deliver .shutdown. Every worker has one; its ring is opt-in,
// ServerConfig.push_mailbox_slots (0 = off: no ring, and posts report
// .unsupported).
//
// It is the kqueue worker's mailbox (mailbox_darwin.c.v, which explains the
// ring, the wake-up and the shutdown handshake at length) with another
// wake-up: a message posted to the worker's completion port
// (win_key_mailbox), from any thread. In short:
//   • a bounded multi-producer, single-consumer ring (Dmitry Vyukov's bounded
//     queue), preallocated when the server is built and never freed (handles
//     may outlive the server). A producer that finds the slot of its ticket
//     still holding last lap's message reports .full: it never waits;
//   • the worker announces every wait that may block (`sleeping`), then looks
//     at the ring once more; a producer publishes its slot, then looks at
//     `sleeping`. Both are seq_cst, so at least one sees the other, and only
//     the producer whose CAS takes `sleeping` from 1 to 0 posts the wake;
//   • `state` is the shutdown handshake (win_sig_*): Server.shutdown() moves
//     an armed mailbox to signalled and holds one in-flight count, which the
//     worker gives back once it has delivered .shutdown.

module server

import core
import iocp
import sync.stdatomic

// win_mailbox_inline is the payload a mailbox slot carries inline: post_bytes
// with more reports .too_big.
const win_mailbox_inline = 240

// win_mailbox_drain_max bounds how many messages one loop iteration delivers,
// so a flood of posts cannot starve the worker's I/O.
const win_mailbox_drain_max = 1024

// WinMailbox.state, the shutdown handshake (see the top of this file).
const win_sig_idle = u64(0) // not armed: Server.shutdown() has nothing to wait for
const win_sig_armed = u64(1) // the worker listens: shutdown signals it
const win_sig_early = u64(2) // shutdown came while idle: no count is owed
const win_sig_signalled = u64(3) // shutdown signalled an armed worker: it owes one in-flight count

struct WinMailSlot {
mut:
	seq   u64 // the Vyukov sequence (mailbox_darwin.c.v)
	epoch u64 // the connection's id when the handle was taken
	tag   u64
	fd    int
	len   int
	data  [win_mailbox_inline]u8
}

// WinMailbox is one worker's ring. The fields producers and the worker both
// write each sit on their own cache line.
@[heap]
struct WinMailbox {
mut:
	head     u64 // the next ticket the worker reads (the worker only)
	pad0     [56]u8
	tail     u64 // the next ticket a producer claims (CAS)
	pad1     [56]u8
	sleeping u64 // 1: the worker announced a wait (the worker sets it; a producer CASes it to 0)
	pad2     [56]u8
	state    u64 // the shutdown handshake: win_sig_idle, win_sig_armed, win_sig_early or win_sig_signalled
	pad3     [56]u8
	// Counters (push_stats): posted and full by producers, delivered and stale
	// by the worker; all atomic.
	posted    u64
	full      u64
	delivered u64
	stale     u64
	wake_port voidptr // the worker's completion port (nil until arm)
	mask      u64
	slots     []WinMailSlot // empty: posts are off
}

// new_win_mailbox builds a worker's mailbox. With `slots` > 0 it has a ring of
// at least that many slots (rounded up to a power of two, at least 2); with 0
// it has none, only the shutdown handshake. Called once per worker when the
// server is built; never freed.
fn new_win_mailbox(slots int) voidptr {
	if slots <= 0 {
		return voidptr(&WinMailbox{})
	}
	mut n := 2
	for n < slots {
		n *= 2
	}
	mut m := &WinMailbox{
		mask:  u64(n - 1)
		slots: []WinMailSlot{len: n}
	}
	for i in 0 .. n {
		m.slots[i].seq = u64(i)
	}
	return voidptr(m)
}

// arm lets producers and Server.shutdown() wake this worker (the worker only,
// once). If shutdown came first (win_sig_early), the worker wakes itself: its
// next wait returns and delivers .shutdown to what has subscribed since.
fn (mut m WinMailbox) arm(port voidptr) {
	m.wake_port = port
	mut was := win_sig_idle
	if !C.atomic_compare_exchange_strong_u64(voidptr(&m.state), &was, win_sig_armed) {
		m.wake()
	}
}

// wake makes the worker's wait return. From any thread, once the mailbox is
// armed.
@[inline]
fn (m &WinMailbox) wake() {
	iocp.post(m.wake_port, win_key_mailbox)
}

// win_mailbox_post is core.PostFn for the IOCP worker: enqueue, never block,
// from any thread.
fn win_mailbox_post(mbox voidptr, fd int, epoch u64, tag u64, data []u8) core.PostResult {
	mut m := unsafe { &WinMailbox(mbox) }
	if data.len > win_mailbox_inline {
		return .too_big
	}
	mut pos := stdatomic.load_u64(&m.tail)
	for {
		mut slot := unsafe { &m.slots[int(pos & m.mask)] }
		seq := stdatomic.load_u64(&slot.seq)
		if seq == pos {
			mut expected := pos
			if C.atomic_compare_exchange_weak_u64(voidptr(&m.tail), &expected, pos + 1) {
				slot.fd = fd
				slot.epoch = epoch
				slot.tag = tag
				slot.len = data.len
				if data.len > 0 {
					unsafe { vmemcpy(&slot.data[0], data.data, data.len) }
				}
				stdatomic.store_u64(&slot.seq, pos + 1) // publish
				stdatomic.add_u64(&m.posted, 1)
				if stdatomic.load_u64(&m.sleeping) != 0 {
					mut was := u64(1)
					if C.atomic_compare_exchange_strong_u64(voidptr(&m.sleeping), &was, 0) {
						m.wake()
					}
				}
				return .ok
			}
			pos = expected // another producer took the ticket: try the current tail
		} else if seq < pos {
			// The slot still holds the message of the previous lap: full.
			stdatomic.add_u64(&m.full, 1)
			return .full
		} else {
			pos = stdatomic.load_u64(&m.tail) // claimed meanwhile: catch up
		}
	}
	return .full
}

// ready reports whether the next message is published (the worker only).
@[inline]
fn (m &WinMailbox) ready() bool {
	return stdatomic.load_u64(unsafe { &m.slots[int(m.head & m.mask)].seq }) == m.head + 1
}

// announce is the worker's last look before a wait that may block: it
// announces the wait, then re-checks the ring. True: a message is ready (the
// announcement is withdrawn), so do not block.
@[inline]
fn (mut m WinMailbox) announce() bool {
	stdatomic.store_u64(&m.sleeping, 1)
	if m.ready() {
		stdatomic.store_u64(&m.sleeping, 0)
		return true
	}
	return false
}

// win_mailbox_signal_shutdown tells the worker that owns `mbox` that
// Server.shutdown() was called (once; a second call does nothing). An armed
// worker gets one count of its in-flight counter, which it gives back once it
// has delivered .shutdown to its subscribed connections (deliver_shutdown):
// the shutdown drain then waits for those goodbyes, and no longer. An idle
// one (nothing subscribed there, or the worker never ran) holds nothing.
fn win_mailbox_signal_shutdown(mbox voidptr, inflight &core.Counter) {
	mut m := unsafe { &WinMailbox(mbox) }
	stdatomic.add_i64(&inflight.n, 1) // before the signal: the worker may act on it at once
	for {
		mut was := stdatomic.load_u64(&m.state)
		if was == win_sig_armed {
			if C.atomic_compare_exchange_strong_u64(voidptr(&m.state), &was, win_sig_signalled) {
				m.wake()
				return
			}
			continue
		}
		if was == win_sig_idle
			&& !C.atomic_compare_exchange_strong_u64(voidptr(&m.state), &was, win_sig_early) {
			continue // armed meanwhile
		}
		stdatomic.add_i64(&inflight.n, -1) // idle, or signalled already: nothing to wait for
		return
	}
}

// new_push_mailboxes builds one push mailbox per IOCP worker, with a ring of
// ServerConfig.push_mailbox_slots (none for 0: only the shutdown signal),
// vanilla#230.
fn new_push_mailboxes(workers int, slots int) []voidptr {
	mut out := []voidptr{cap: workers}
	for _ in 0 .. workers {
		out << new_win_mailbox(slots)
	}
	return out
}

// signal_push_shutdown tells every IOCP worker to deliver .shutdown to its
// subscribed connections; each armed one (posts on, or something subscribed
// there) holds one count of its in-flight counter until it has.
fn signal_push_shutdown(mailboxes []voidptr, inflight []&core.Counter) {
	for i, m in mailboxes {
		if i < inflight.len {
			win_mailbox_signal_shutdown(m, inflight[i])
		}
	}
}

// push_stats_windows sums the counters of every worker's mailbox: posted,
// full, delivered, stale (a post whose connection was gone, or no longer
// subscribed).
fn push_stats_windows(mailboxes []voidptr) PushStats {
	mut posted, mut full, mut delivered, mut stale := u64(0), u64(0), u64(0), u64(0)
	for mbox in mailboxes {
		m := unsafe { &WinMailbox(mbox) }
		posted += stdatomic.load_u64(&m.posted)
		full += stdatomic.load_u64(&m.full)
		delivered += stdatomic.load_u64(&m.delivered)
		stale += stdatomic.load_u64(&m.stale)
	}
	return PushStats{
		posted:    posted
		full:      full
		delivered: delivered
		stale:     stale
	}
}
