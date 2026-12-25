module socket

import sync.stdatomic

// The states of a server's listener: they say which thread may close it
// (#163). An acceptor calls accept() on the listener's number until it stops,
// and a number closed under it can be reused at once: by the next server's
// listener, whose connections the stopped server's acceptor then took and
// served with its own handler. So the thread that accepts closes it, or no
// thread does any more.
const listener_idle = i64(0) // no thread accepts on it: shut_listeners closes it
const listener_held = i64(1) // an acceptor calls accept() on it
const listener_shut = i64(2) // shut down; its acceptor, or shut_listeners, is closing it
const listener_closed = i64(3)

// move_listener moves `state` from `from` to `to`, if it still holds `from`.
fn move_listener(state &i64, from i64, to i64) bool {
	return stdatomic.compare_and_swap_u64(unsafe { &u64(state) }, u64(from), u64(to))
}

// hold_listener is an acceptor's first step: from here until its
// release_listener no other thread closes the listener. It reports false when
// there is nothing to accept on: the listener was shut before, or another
// thread holds it.
pub fn hold_listener(state &i64) bool {
	return move_listener(state, listener_idle, listener_held)
}

// release_listener is the acceptor's last step. If shut_listeners shut the
// listener, it is closed here. Otherwise (its number was lost, or someone else
// shut it down) the next shut_listeners closes it.
pub fn release_listener(fd int, state &i64) {
	if move_listener(state, listener_held, listener_idle) {
		return
	}
	close_listener(fd)
	stdatomic.store_i64(state, listener_closed)
}

// release_listeners is release_listener for a server with several listeners,
// under one state: the last step of the last of the threads that accept on
// them.
pub fn release_listeners(fds []int, state &i64) {
	if move_listener(state, listener_held, listener_idle) {
		return
	}
	for fd in fds {
		close_listener(fd)
	}
	stdatomic.store_i64(state, listener_closed)
}

// shut_listeners makes the kernel refuse new connections on the listeners, and
// has them closed: by their acceptor, which shutdown(2) wakes (EPOLLHUP), or
// here when no thread holds them. A second call does nothing.
pub fn shut_listeners(fds []int, state &i64) {
	for stdatomic.load_i64(state) < listener_shut {
		if stdatomic.load_i64(state) == listener_held {
			// Before the state says so: a held listener is not closed, so the
			// number is still its own.
			for fd in fds {
				C.shutdown(fd, 2) // SHUT_RDWR
			}
			if move_listener(state, listener_held, listener_shut) {
				return
			}
			// The acceptor woke first and released it: closed below.
		}
		if move_listener(state, listener_idle, listener_shut) {
			for fd in fds {
				close_listener(fd)
			}
			stdatomic.store_i64(state, listener_closed)
		}
	}
}

// close_listener shuts a listener down and closes it, unless its number is no
// longer its own: closed behind the server's back, or a file's or a
// connection's by now, which stays open.
fn close_listener(fd int) {
	mut peer := [128]u8{} // sizeof(struct sockaddr_storage)
	mut len := u32(128)
	if C.getpeername(fd, voidptr(&peer[0]), &len) == 0 {
		return // a connection
	}
	$if windows {
		if C.WSAGetLastError() == C.WSAENOTSOCK {
			return
		}
	} $else {
		if C.errno in [C.EBADF, C.ENOTSOCK] {
			return
		}
	}
	shutdown_socket(fd)
}

// listener_released reports whether the listener is closed, so its number is
// free.
pub fn listener_released(state &i64) bool {
	return stdatomic.load_i64(state) == listener_closed
}
