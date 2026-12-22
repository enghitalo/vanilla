// The per-worker mailbox on macOS (vanilla#230): how any thread posts to a
// connection a kqueue worker owns (core.ConnHandle.post_wake / post_bytes)
// without touching the connection, and how Server.shutdown() tells the worker
// to deliver .shutdown. Every kqueue worker has one; its ring is opt-in,
// ServerConfig.push_mailbox_slots (0 = off: no ring, posts report
// .unsupported, and the worker's wake event is added only when its first
// connection subscribes, so a server that never subscribes pays nothing).
//
// It is the epoll worker's mailbox (backend_epoll/mailbox_linux.c.v) with
// another wake-up: macOS has no eventfd, so the worker is woken through an
// EVFILT_USER event in its own kqueue, which any thread triggers with one
// kevent(2) and which holds no file descriptor.
//
// A bounded multi-producer, single-consumer ring, preallocated when the
// server is built (new_kq_mailbox) and never freed (handles may outlive the
// server). Producers claim a ticket with a CAS on `tail` and publish their
// slot with its sequence number (Dmitry Vyukov's bounded queue): a slot is
// free for ticket `pos` while its seq is `pos`, and holds a message for the
// worker once seq is `pos + 1`; the worker frees it by storing `pos + slots`.
// A producer that finds the slot of its ticket still holding last lap's
// message reports .full: it never waits. The payload is copied into the slot
// inline (kq_mailbox_inline bytes), so a post allocates nothing; bigger data
// stays in the application's store, the post carries its tag.
//
// The wake-up is announced before EVERY wait that may block (a post must not
// sit out a sweep interval): the worker stores `sleeping` and then looks at
// the slot it reads next; a producer publishes its slot and then looks at
// `sleeping`. Both seq_cst, so at least one sees the other: either the worker
// does not block, or the producer triggers the event. Only the producer whose
// CAS takes `sleeping` from 1 to 0 triggers it, so a burst of posts to a
// sleeping worker costs one kevent(2). A worker with posts waiting announces
// nothing and pays one atomic load per loop iteration to look at the ring.
//
// Shutdown is a handshake on `state` (kq_sig_*). The worker arms its mailbox
// (the wake event in its kqueue, idle -> armed) at start when posts are on,
// else at its first subscription. Server.shutdown() moves an armed mailbox to
// signalled and holds one in-flight count, which the worker gives back once
// it has delivered .shutdown; an idle one (nothing subscribed there yet, or
// the worker never ran) goes to early, and shutdown waits for nothing. A
// worker that arms after that finds early and wakes itself: what subscribed
// on it during the drain gets .shutdown too. So does a connection that
// subscribes after its worker delivered .shutdown (kq_subscribe_conn queues
// it and triggers the event).
//
// Every atomic here is sync.stdatomic's (C11, seq_cst) or the C11 CAS it
// declares; the slot's plain fields are published by the seq store and read
// after the seq load, and wake_kq, written before the arming CAS and before
// the worker's first `sleeping` store, is read after one of them, which
// ThreadSanitizer models.

module server

import core
import kqueue
import sync.stdatomic

// kq_mailbox_inline is the payload a mailbox slot carries inline: post_bytes
// with more reports .too_big.
const kq_mailbox_inline = 240

// kq_mailbox_drain_max bounds how many messages one loop iteration delivers,
// so a flood of posts cannot starve the worker's I/O.
const kq_mailbox_drain_max = 1024

// The mailbox's wake event in its worker's kqueue: an EVFILT_USER ident, and
// the udata its events carry (not nil: nil marks a connection's own event).
const kq_mailbox_ident = u64(1)
const kq_mailbox_udata = voidptr(1)

// KqMailbox.state, the shutdown handshake (see the top of this file).
const kq_sig_idle = u64(0) // not armed: Server.shutdown() has nothing to wait for
const kq_sig_armed = u64(1) // the wake event is in the worker's kqueue: shutdown signals it
const kq_sig_early = u64(2) // shutdown came while idle: no count is owed
const kq_sig_signalled = u64(3) // shutdown signalled an armed worker: it owes one in-flight count

struct KqMailSlot {
mut:
	seq   u64 // the Vyukov sequence (see above)
	epoch u64 // the connection's id when the handle was taken
	tag   u64
	fd    int
	len   int
	data  [kq_mailbox_inline]u8
}

// KqMailbox is one worker's ring. The fields producers and the worker both
// write each sit on their own cache line.
@[heap]
struct KqMailbox {
mut:
	head     u64 // the next ticket the worker reads (the worker only)
	pad0     [56]u8
	tail     u64 // the next ticket a producer claims (CAS)
	pad1     [56]u8
	sleeping u64 // 1: the worker announced a wait (the worker sets it; a producer CASes it to 0)
	pad2     [56]u8
	state    u64 // the shutdown handshake: kq_sig_idle, kq_sig_armed, kq_sig_early or kq_sig_signalled
	pad3     [56]u8
	// Counters (push_stats): posted and full by producers, delivered and stale
	// by the worker; all atomic.
	posted    u64
	full      u64
	delivered u64
	stale     u64
	wake_kq   int = -1 // the worker's kqueue, which holds the wake event (-1 until arm)
	mask      u64
	slots     []KqMailSlot // empty: posts are off
}

// new_kq_mailbox builds a worker's mailbox. With `slots` > 0 it has a ring of
// at least that many slots (rounded up to a power of two, at least 2); with 0
// it has none, only the shutdown handshake. Called once per worker when the
// server is built; never freed.
fn new_kq_mailbox(slots int) voidptr {
	if slots <= 0 {
		return voidptr(&KqMailbox{})
	}
	mut n := 2
	for n < slots {
		n *= 2
	}
	mut m := &KqMailbox{
		mask:  u64(n - 1)
		slots: []KqMailSlot{len: n}
	}
	for i in 0 .. n {
		m.slots[i].seq = u64(i)
	}
	return voidptr(m)
}

// arm adds the mailbox's wake event to the worker's kqueue, so producers and
// Server.shutdown() can wake this worker (the worker only, once). False when
// the event cannot be added: the worker then gets no .shutdown. If shutdown
// came first (kq_sig_early), the worker triggers its own event: its next wake
// delivers .shutdown to what has subscribed since.
fn (mut m KqMailbox) arm(kq int) bool {
	if kqueue.add_user_event(kq, kq_mailbox_ident, kq_mailbox_udata) < 0 {
		return false
	}
	m.wake_kq = kq
	mut was := kq_sig_idle
	if !C.atomic_compare_exchange_strong_u64(voidptr(&m.state), &was, kq_sig_armed) {
		m.wake()
	}
	return true
}

// wake triggers the mailbox's event: its worker's wait returns. From any
// thread, once the mailbox is armed.
@[inline]
fn (m &KqMailbox) wake() {
	kqueue.trigger_user_event(m.wake_kq, kq_mailbox_ident, kq_mailbox_udata)
}

// kq_mailbox_post is core.PostFn for the kqueue worker: enqueue, never block,
// from any thread.
fn kq_mailbox_post(mbox voidptr, fd int, epoch u64, tag u64, data []u8) core.PostResult {
	mut m := unsafe { &KqMailbox(mbox) }
	if data.len > kq_mailbox_inline {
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
fn (m &KqMailbox) ready() bool {
	return stdatomic.load_u64(unsafe { &m.slots[int(m.head & m.mask)].seq }) == m.head + 1
}

// announce is the worker's last look before a wait that may block: it
// announces the wait, then re-checks the ring. True: a message is ready (the
// announcement is withdrawn), so do not block.
@[inline]
fn (mut m KqMailbox) announce() bool {
	stdatomic.store_u64(&m.sleeping, 1)
	if m.ready() {
		stdatomic.store_u64(&m.sleeping, 0)
		return true
	}
	return false
}

// kq_mailbox_signal_shutdown tells the worker that owns `mbox` that
// Server.shutdown() was called (once; a second call does nothing). An armed
// worker gets one count of its in-flight counter, which it gives back once it
// has delivered .shutdown to its subscribed connections (deliver_shutdown):
// the shutdown drain then waits for those goodbyes, and no longer. An idle
// one (nothing subscribed there, or the worker never ran) holds nothing.
fn kq_mailbox_signal_shutdown(mbox voidptr, inflight &core.Counter) {
	mut m := unsafe { &KqMailbox(mbox) }
	stdatomic.add_i64(&inflight.n, 1) // before the signal: the worker may act on it at once
	for {
		mut was := stdatomic.load_u64(&m.state)
		if was == kq_sig_armed {
			if C.atomic_compare_exchange_strong_u64(voidptr(&m.state), &was, kq_sig_signalled) {
				m.wake()
				return
			}
			continue
		}
		if was == kq_sig_idle
			&& !C.atomic_compare_exchange_strong_u64(voidptr(&m.state), &was, kq_sig_early) {
			continue // armed meanwhile
		}
		stdatomic.add_i64(&inflight.n, -1) // idle, or signalled already: nothing to wait for
		return
	}
}

// new_push_mailboxes builds one push mailbox per kqueue worker, with a ring
// of ServerConfig.push_mailbox_slots (none for 0: only the shutdown signal),
// vanilla#230.
fn new_push_mailboxes(workers int, slots int) []voidptr {
	mut out := []voidptr{cap: workers}
	for _ in 0 .. workers {
		out << new_kq_mailbox(slots)
	}
	return out
}

// signal_push_shutdown tells every kqueue worker to deliver .shutdown to its
// subscribed connections; each armed one (posts on, or something subscribed
// there) holds one count of its in-flight counter until it has.
fn signal_push_shutdown(mailboxes []voidptr, inflight []&core.Counter) {
	for i, m in mailboxes {
		if i < inflight.len {
			kq_mailbox_signal_shutdown(m, inflight[i])
		}
	}
}

// push_stats_darwin sums the counters of every worker's mailbox: posted,
// full, delivered, stale (a post whose connection was gone, or no longer
// subscribed).
fn push_stats_darwin(mailboxes []voidptr) PushStats {
	mut posted, mut full, mut delivered, mut stale := u64(0), u64(0), u64(0), u64(0)
	for mbox in mailboxes {
		m := unsafe { &KqMailbox(mbox) }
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
