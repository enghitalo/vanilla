module backend_epoll

// What the io_uring worker needs of the Mailbox (mailbox_linux.c.v): it waits on
// the eventfd in its ring, where the epoll worker has it in its epoll set.
import sync.stdatomic

// has_ring reports whether posts are on (ServerConfig.push_mailbox_slots).
@[inline]
pub fn (m &Mailbox) has_ring() bool {
	return m.slots.len > 0
}

// open is arm for a worker without an epoll: it returns the eventfd that the
// worker has to poll from then on (readable already if shutdown came first), or
// -1 when none can be made: it may try again. The worker only.
pub fn (mut m Mailbox) open() int {
	if m.wake_fd < 0 {
		m.wake_fd = C.eventfd(0, C.EFD_NONBLOCK | C.EFD_CLOEXEC)
		if m.wake_fd < 0 {
			return -1
		}
	}
	mut was := sig_idle
	if !C.atomic_compare_exchange_strong_u64(voidptr(&m.state), &was, sig_armed) {
		m.wake()
	}
	return m.wake_fd
}

// wake writes the eventfd: the worker's next wait on it returns.
pub fn (m &Mailbox) wake() {
	one := u64(1)
	C.vanilla_write(m.wake_fd, &one, 8)
}

// woken takes what was written to the eventfd.
pub fn (m &Mailbox) woken() {
	mut n := u64(0)
	C.vanilla_read(m.wake_fd, &n, 8)
}

// awake withdraws an announcement: the wait is over.
@[inline]
pub fn (mut m Mailbox) awake() {
	stdatomic.store_u64(&m.sleeping, 0)
}

// shutdown_due reports whether Server.shutdown() was called, and whether the
// worker holds the count of it (mailbox_signal_shutdown), to give back once it
// has delivered .shutdown.
pub fn (m &Mailbox) shutdown_due() (bool, bool) {
	sig := stdatomic.load_u64(&m.state)
	return sig == sig_signalled || sig == sig_early, sig == sig_signalled
}

// front is the next message, nil if none is published. It stays valid until
// pop.
@[direct_array_access; inline]
pub fn (m &Mailbox) front() &MailSlot {
	if !m.ready() {
		return unsafe { nil }
	}
	return unsafe { &m.slots[int(m.head & m.mask)] }
}

// pop frees the slot of front, which was delivered or has no one to go to any
// more.
@[direct_array_access]
pub fn (mut m Mailbox) pop(delivered bool) {
	mut slot := unsafe { &m.slots[int(m.head & m.mask)] }
	stdatomic.add_u64(if delivered { &m.delivered } else { &m.stale }, 1)
	stdatomic.store_u64(&slot.seq, m.head + m.mask + 1)
	m.head++
}
