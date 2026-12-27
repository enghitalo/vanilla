module backend_epoll

// How an epoll server ends (Server.shutdown(), once its drain is over).
//
// The server has one stop eventfd, in every worker's epoll, which wakes them
// all. Its number is in a core.Counter (Server.stop_fd), -1 once shutdown()
// signalled: what a busy worker looks at between two events, two timers or two
// posts. (Not between two requests that one client pipelined, which are one
// event.)
// Every fd is closed by the thread that uses it: a worker closes its
// connections and its request-owned watches on its own thread (end_worker);
// what the accept thread uses too (the workers' epoll fds and birth queues) is
// closed by that thread, once it has joined them (end_workers). A worker held
// by a handler keeps everything it has until the handler returns.
import core
import epoll
import socket
import sync.stdatomic
import time

#include <sys/eventfd.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int

// new_stop_fd makes a server's stop eventfd. EFD_SEMAPHORE: a read takes one
// from its count, not all of it (signal_stop).
pub fn new_stop_fd() int {
	fd := C.eventfd(0, C.EFD_CLOEXEC | C.EFD_SEMAPHORE)
	if fd < 0 {
		C.perror(c'eventfd')
		exit(1)
	}
	return fd
}

// signal_stop tells the workers and the accept thread to end. The accept
// thread takes one of the two; the other keeps the fd readable for the
// workers. Call it once: the accept thread closes the fd after that.
pub fn signal_stop(stop &core.Counter) {
	stop_fd := int(stdatomic.load_i64(&stop.n))
	stdatomic.store_i64(&stop.n, -1)
	two := u64(2)
	C.vanilla_write(stop_fd, &two, 8)
}

// end_worker is a worker's last step, on its own thread: its connections are
// closed, whatever they were doing, its watch_fd_stream waits get .cancelled
// and its subscriptions their .closed, its clientless watch_fd watches end, and on_worker_stop runs. A caller-owned fd
// (watch_fd_persistent) stays open: on_worker_stop closes it.
@[direct_array_access; manualfree]
fn end_worker(mut reactor Reactor, epoll_fd int, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, state voidptr, on_worker_stop core.WorkerStopFn) {
	if st.mbox_armed {
		// What subscribed since .shutdown was delivered is due one: its wake
		// may be behind the stop.
		on_mailbox_wake(mut reactor, epoll_fd, limits, counter, active_conns, mut st, state)
	}
	if reactor.armed {
		cancel_all_waits(mut reactor, epoll_fd, mut st)
	}
	mut budget := discard_last
	for fd in 0 .. st.conns.len {
		mut cs := st.conns[fd]
		if unsafe { cs == nil } {
			continue
		}
		if cs.fin_sent {
			budget = end_staged_close(epoll_fd, fd, active_conns, mut st, mut cs, budget)
		} else {
			close_client(mut reactor, epoll_fd, fd, active_conns, mut st)
		}
	}
	notify_closed(mut reactor, epoll_fd, mut st, state)
	for fd in 0 .. reactor.watches.len {
		w := &reactor.watches[fd]
		// Only an fd that is still the watch's (detach_watch_fd).
		if w.active && w.client_fd < 0 && !w.persistent && w.queue.len == 0 && st.leftover_fd(fd) {
			epoll.remove_fd_from_epoll(epoll_fd, fd)
		}
	}
	if on_worker_stop != unsafe { nil } {
		on_worker_stop(state)
	}
	if st.mbox_armed {
		st.mbox.retire()
	}
	unsafe {
		st.free_conns << st.free_grown
		for cs in st.free_conns {
			cs.read_buf.free()
			cs.write_buf.free()
			cs.streams.free()
			free(cs)
		}
		st.free_conns.free()
		st.free_grown.free()
		st.conns.free()
		st.closed_at.free()
		st.timers.free()
		st.closed_q.free()
		st.flush_q.free()
		st.late_shutdown.free()
		for i in 0 .. reactor.watches.len {
			reactor.watches[i].queue.free()
		}
		reactor.watches.free()
		reactor.scratch.free()
	}
}

// end_workers is the accept thread's part, once it has released the listener:
// it waits for signal_stop, joins each worker and closes what the two shared.
@[manualfree]
fn end_workers(stop_fd int, workers []thread, epoll_fds []int, queues []&BirthQueue, active_conns &core.Counter) {
	mut taken := u64(0)
	for C.vanilla_read(stop_fd, &taken, 8) < 0 {
		// interrupted (a GC signal): read again
	}
	for i, w in workers {
		w.wait()
		// A connection that never sent a byte has no state in its worker (with no
		// timeout to arm, nothing told the worker about it): only the epoll set
		// knows it.
		for fd in epoll.tagged_fds(epoll_fds[i]) {
			release_conn(epoll_fds[i], fd, active_conns)
		}
		socket.close_socket(epoll_fds[i])
		if queues[i] != unsafe { nil } {
			socket.close_socket(queues[i].wake_fd)
			unsafe { free(queues[i]) }
		}
	}
}

// discard_mailboxes closes the eventfds of the mailboxes of a server that never
// ran: no worker armed them, and nothing has a handle to post with.
pub fn discard_mailboxes(mailboxes []voidptr) {
	for m in mailboxes {
		mut mbox := unsafe { &Mailbox(m) }
		if mbox.wake_fd >= 0 {
			mbox.retire()
		}
	}
}

// retire ends the mailbox with its worker: from here on nothing writes its
// eventfd, which is closed, and a post is never delivered. The mailbox itself
// stays: a ConnHandle may outlive the server.
pub fn (mut m Mailbox) retire() {
	stdatomic.store_u64(&m.state, sig_early) // Server.shutdown() has nothing to signal
	stdatomic.store_u64(&m.sleeping, 0) // a producer has no one to wake
	for stdatomic.load_u64(&m.writers) != 0 {
		time.sleep(10 * time.microsecond) // one is between its look and its write(2)
	}
	C.close(m.wake_fd)
}
