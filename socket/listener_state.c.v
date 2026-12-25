module socket

import os
import sync.stdatomic

fn C.getsockopt(fd int, level int, optname int, optval voidptr, optlen &u32) int

// The states of a server's listeners: they say which thread may close them
// (#163). An acceptor calls accept() on a listener's number until it stops,
// and a number closed under it can be reused at once: by the next server's
// listener, whose connections the stopped server's acceptor then took and
// served with its own handler. So the thread that accepts closes it, or no
// thread does any more.
const listener_idle = i64(0) // no thread accepts on them: shut closes them
const listener_held = i64(1) // an acceptor calls accept() on them
const listener_shut = i64(2) // shut down; their acceptor, or shut, is closing them
const listener_closed = i64(3)

// Listeners are a server's listeners, one or several, under one state.
@[heap]
pub struct Listeners {
	fds  []int
	ids  []u64  // listener_id of each when the server got it
	path string // the unix socket's, '' on TCP
	file [2]u64 // file_id of path, as bind made it
mut:
	state i64 // listener_idle, and the ones after it
}

// new_listeners takes the listeners that fds are, just bound: to `path`, if it
// is a unix socket ('' on TCP).
pub fn new_listeners(fds []int, path string) &Listeners {
	return &Listeners{
		fds:  fds
		ids:  fds.map(listener_id(it))
		path: path
		file: file_id(path)
	}
}

// file_id is the device and the inode of what `path` names; zeros for nothing.
// On Windows the inode always is 0.
fn file_id(path string) [2]u64 {
	st := os.lstat(path) or { return [u64(0), 0]! }
	return [st.dev, st.inode]!
}

// unlink_path removes the unix socket's file, unless another server has taken
// the path since: in a rolling restart the new one binds it before the old one
// ends (#481). Call it before shut: a file system may give the next file the
// inode of a closed socket's, so the comparison says something only while the
// listener is open, and is the server's. If its number was lost the file stays,
// for the next bind to remove. On Windows, with no inode to compare, the file of
// the server that took the path is removed too. So is that of one that takes it
// between the comparison and the unlink, microseconds: only a lock file would
// tell.
pub fn (l &Listeners) unlink_path() {
	if l.path != '' && listener_id(l.fds[0]) == l.ids[0] && file_id(l.path) == l.file {
		unlink_socket_path(l.path)
	}
}

// move moves the state from `from` to `to`, if it still is `from`.
fn (l &Listeners) move(from i64, to i64) bool {
	return stdatomic.compare_and_swap_u64(unsafe { &u64(&l.state) }, u64(from), u64(to))
}

// hold is an acceptor's first step: from here until its release no other
// thread closes the listeners. It reports false when there is nothing to accept
// on: they were shut before, or another thread holds them.
pub fn (l &Listeners) hold() bool {
	return l.move(listener_idle, listener_held)
}

// release is the last step of the acceptor, or of the last of the threads that
// accept. If shut has shut the listeners, they are closed here. Otherwise (a
// number was lost, or someone else shut one down) the next shut closes them.
pub fn (l &Listeners) release() {
	if !l.move(listener_held, listener_idle) {
		l.close()
	}
}

// shut makes the kernel refuse new connections on the listeners, and has them
// closed: by their acceptor, which shutdown(2) wakes (EPOLLHUP), or here when no
// thread holds them. (On macOS shutdown(2) does nothing to a listener: its
// acceptor is woken by kq_signal_stop, and only the close refuses clients.) A
// second call does nothing.
pub fn (l &Listeners) shut() {
	for stdatomic.load_i64(&l.state) < listener_shut {
		if stdatomic.load_i64(&l.state) == listener_held {
			// Before the state says so: a held listener is closed by none of ours.
			for i, fd in l.fds {
				if listener_id(fd) == l.ids[i] {
					C.shutdown(fd, 2) // SHUT_RDWR
				}
			}
			if l.move(listener_held, listener_shut) {
				return
			}
			// The acceptor woke first and released them: closed below.
		}
		if l.move(listener_idle, listener_shut) {
			l.close()
		}
	}
}

// close closes the listeners, but not what has the number of one that was
// closed behind the server's back: a file, or another socket.
fn (l &Listeners) close() {
	for i, fd in l.fds {
		if listener_id(fd) == l.ids[i] {
			shutdown_socket(fd)
		}
	}
	stdatomic.store_i64(&l.state, listener_closed)
}

// is_shut reports whether shut was called: nothing more is to be accepted.
pub fn (l &Listeners) is_shut() bool {
	return stdatomic.load_i64(&l.state) >= listener_shut
}

// released reports whether the listeners are closed, so their numbers are free.
pub fn (l &Listeners) released() bool {
	return stdatomic.load_i64(&l.state) == listener_closed
}

// listener_id tells a listener from what may have its number later; 0 is no
// socket. On Linux it is the kernel's cookie, which no other socket ever has.
// Elsewhere it is a hash of the address it listens on, so another listener on
// that very address is not told apart. An accepted connection, which may have
// the same one (AF_UNIX), has a peer: 0.
fn listener_id(fd int) u64 {
	$if linux {
		mut cookie := u64(0)
		mut len := u32(sizeof(cookie))
		C.getsockopt(fd, C.SOL_SOCKET, C.SO_COOKIE, &cookie, &len)
		return cookie
	} $else {
		mut addr := [128]u8{} // sizeof(struct sockaddr_storage)
		mut len := u32(128)
		if C.getpeername(fd, voidptr(&addr[0]), &len) == 0 {
			return 0
		}
		len = 128
		if C.getsockname(fd, voidptr(&addr[0]), &len) != 0 {
			return 0
		}
		mut hash := u64(14695981039346656037) // FNV-1a
		for i in 0 .. int(len) {
			hash = (hash ^ addr[i]) * 1099511628211
		}
		return hash
	}
}
