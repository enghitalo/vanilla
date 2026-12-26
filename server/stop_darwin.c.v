module server

// How a kqueue server ends (Server.shutdown(), once its drain is over).
//
// Server.life says it (life_ending), and each kqueue has a user event that
// wakes the thread waiting on it, to look: that of the thread in run(), which
// accepts, is triggered by drain() and by shutdown() (kq_signal_stop), a
// worker's by that thread. A worker looks at Server.life between two events, two
// timers and two posts too.
// Every fd is closed by the thread that uses it: a worker closes its
// connections and its request-owned watches (KqWorker.stop); the acceptor, the
// listener and, once it has joined the workers, the kqueues. A worker held by a
// handler keeps everything it has until the handler returns.
//
// A post through a ConnHandle that outlived the server wakes nobody: `sleeping`
// is 0. One that was between its look at that and its kevent(2) finds the
// kqueue closed, or its number another file's, which kevent(2) refuses.
import core
import kqueue
import socket
import sync.stdatomic

fn C.getsockopt(fd int, level int, optname int, optval voidptr, optlen &u32) int
fn C.getsockname(fd int, addr voidptr, addrlen &u32) int
fn C.getpeername(fd int, addr voidptr, addrlen &u32) int

// The event that wakes a thread to look whether it is to stop: an EVFILT_USER
// ident that is not the mailbox's, and the udata its events carry (not nil: nil
// marks a connection's own event).
const kq_stop_ident = u64(2)
const kq_stop_udata = voidptr(1)

// new_stoppable_kqueue makes a kqueue with the stop event in it. exit(1), after
// perror, when it cannot.
fn new_stoppable_kqueue() int {
	kq := kqueue.create_kqueue_fd() // reports its own failure
	if kq < 0 {
		exit(1)
	}
	if kqueue.add_user_event(kq, kq_stop_ident, kq_stop_udata) < 0 {
		C.perror(c'kevent stop')
		exit(1)
	}
	return kq
}

// kq_signal_stop wakes the thread in run() for its part of drain() (shutdown(2)
// does nothing to a listener on macOS) and of shutdown(). If run() was not
// called yet there is none to wake, and it will look at `draining`. After the
// end of run() the number is closed, or another file's, which kevent(2) refuses,
// or another server's kqueue, whose thread looks and goes on.
fn kq_signal_stop(drain_fd &core.Counter) {
	kq := int(stdatomic.load_i64(&drain_fd.n)) - 1
	if kq >= 0 {
		kqueue.trigger_user_event(kq, kq_stop_ident, kq_stop_udata)
	}
}

// stop is a worker's last step but on_worker_stop, on its own thread: its
// connections are closed, whatever they were doing, its watch_fd_stream waits
// get .cancelled and its subscriptions their .closed, and its clientless
// watch_fd watches end. A caller-owned fd (watch_fd_persistent) stays open:
// on_worker_stop closes it.
@[direct_array_access]
fn (mut w KqWorker) stop() {
	if w.mbox_armed {
		// What subscribed since .shutdown was delivered is due one: its wake
		// may be behind the stop.
		w.on_mailbox_wake()
	}
	for fd in 0 .. w.watches.len {
		if (w.watches[fd].armed || w.watches[fd].client_fd != kq_watch_free) && w.is_unseen(fd) {
			w.retire_stale(fd) // nothing waits on that: close_unseen closes it
		}
	}
	w.cancel_all_waits()
	for fd in 0 .. w.conns.len {
		if w.is_conn(fd) {
			mut cs := w.conns[fd]
			if cs.fin_sent {
				kq_discard(fd, mut cs, kq_discard_last)
			}
			w.close_conn(fd, mut cs)
		}
	}
	w.notify_closed()
	// What is left in the kqueue: out, so that close_unseen finds connections
	// only. An idle fd of the program's, which it watched before, is there too.
	for fd in 0 .. w.watches.len {
		if w.watches[fd].gen == 0 || w.is_unseen(fd) {
			continue
		}
		if w.watches[fd].armed && w.watches[fd].client_fd == kq_watch_background
			&& !w.watches[fd].persistent && w.watches[fd].queue.len == 0 && !w.closed_under(fd) {
			C.close(fd)
			continue
		}
		for filter in [kqueue.evfilt_read, kqueue.evfilt_write]! {
			kqueue.change_fd_in_kqueue(w.kq, fd, filter, kqueue.ev_delete, unsafe { nil })
		}
	}
}

// is_unseen reports whether fd is a connection of the server that this worker
// did not hear of (close_unseen): a watch on it is on a file that the program
// closed, whose number the accept thread got. As epoll's leftover_fd tells. A
// dup(2) of a client's socket that the program watches looks the same.
fn (w &KqWorker) is_unseen(fd int) bool {
	mut kind := i32(0)
	mut len := u32(4)
	if w.is_conn(fd) || C.getsockopt(fd, C.SOL_SOCKET, C.SO_TYPE, &kind, &len) != 0
		|| kind != C.SOCK_STREAM {
		return false
	}
	// macOS has no SO_ACCEPTCONN to ask a listener with (ENOPROTOOPT). But a
	// listener has no peer (ENOTCONN), and a connection either has one or is
	// over: reset, or shut down both ways (EINVAL).
	mut peer := [16]u8{} // cut to what fits: nobody reads it
	len = 16
	if C.getpeername(fd, voidptr(&peer[0]), &len) != 0 && C.errno == C.ENOTCONN {
		return false // the program's own listener
	}
	if w.listen_path == '' {
		return socket.local_port(fd) == w.listen_port
	}
	// Accepted on a unix socket: it has the listener's path. sockaddr_un: a byte
	// of length, one of family, the path.
	mut name := [128]u8{}
	len = 127
	return C.getsockname(fd, voidptr(&name[0]), &len) == 0 && int(name[1]) == C.AF_UNIX
		&& unsafe { cstring_to_vstring(&char(&name[2])) } == w.listen_path
}

// cancel_all_waits gives every wait of a worker that ends its last call, for
// persistent fds too: no reply will be read any more. The fds that were the
// waits' own are closed.
@[direct_array_access]
fn (mut w KqWorker) cancel_all_waits() {
	for ext_fd in 0 .. w.watches.len {
		alone := !w.watches[ext_fd].persistent && w.watches[ext_fd].queue.len == 0
		mut i := -1 // the head, then those behind it
		for w.watches[ext_fd].client_fd != kq_watch_free && i < w.watches[ext_fd].queue.len {
			slot := if i < 0 { w.watches[ext_fd].KqSlot } else { w.watches[ext_fd].queue[i] }
			mut conn_id := u64(0)
			if slot.client_fd == kq_watch_wait {
				mut cs := w.conns[slot.conn]
				conn_id = cs.conn_id
				w.close_wait(mut cs, cs.wait_index(slot.udata))
			} else if slot.client_fd != kq_watch_dead_wait {
				i++
				continue
			}
			w.note_cancelled(slot, conn_id, -1)
			if i >= 0 {
				w.watches[ext_fd].queue.delete(i)
				continue
			}
			w.next_head(ext_fd)
			if alone && !w.closed_under(ext_fd) {
				w.watches[ext_fd].armed = false
				C.close(ext_fd)
			}
		}
	}
}

// close_unseen closes the connections that no worker knows: with no timeout to
// arm, nothing told the worker about one that never sent a byte, and only its
// kqueue has it. It is asked for each number up to last_fd, the highest a
// connection had, by a change that changes nothing; nothing but connections is
// left there (KqWorker.stop). The workers have ended.
fn close_unseen(worker_kqs []int, last_fd int, active_conns &core.Counter) {
	for kq in worker_kqs {
		for fd := 0; fd <= last_fd && stdatomic.load_i64(&active_conns.n) > 0; fd++ {
			if kqueue.change_fd_in_kqueue(kq, fd, kqueue.evfilt_read, kqueue.ev_enable, unsafe { nil }) == 0 {
				stdatomic.add_i64(&active_conns.n, -1)
				socket.close_socket(fd)
			}
		}
	}
}
