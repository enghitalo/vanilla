// TLS on the kqueue worker: the counterpart of
// backend_epoll/tls_conn_linux.c.v. An HTTPS connection is served by the same
// worker, connection state and watch runtime as a plain one
// (async_darwin.c.v): pipelining, parked writes, .suspend, flush-then-close,
// the timeouts, shutdown. What TLS adds lives here:
//   • the handshake (tls_on_event), driven across kqueue events before
//     anything is served: WANT_READ waits on the connection's EVFILT_READ,
//     WANT_WRITE arms a one-shot EVFILT_WRITE (a flight can fill the send
//     buffer). Its deadline is the one the connection got at accept
//     (conn_for): the read deadline, or the idle one, which runs until the
//     first decrypted byte;
//   • record crypto: macOS has no kernel TLS, so Mbed TLS encrypts and
//     decrypts in userspace for the connection's whole life, and conn_recv /
//     conn_send go through the session (kq_tls_recv, kq_tls_send). Every read
//     and write of a connection's stream goes through those two;
//   • reading until the session is drained: the plain path reads once per
//     event and takes a short read for an empty socket, but a session hands
//     out one record at a time and keeps what it read ahead. So a TLS
//     connection is read until the session answers EAGAIN (which costs no
//     syscall once a recv came back short), and when reads resume after a
//     park (KqWorker.resume) the session is asked again: what it holds
//     raises no kqueue event;
//   • the end of the stream: a close_notify is data to the socket, so the
//     event's EV_EOF says nothing about the session. A TLS connection's EOF
//     is the session's (kq_tls_recv returns 0, and keeps returning it);
//   • no 408: a request that times out is closed silently (sweep_timeouts),
//     since the 408 would go out as plaintext, outside the session;
//   • the session ends, with its close_notify, before the server's side of the
//     connection does: once the last response is out (close_drained), or right
//     before the fd is closed (close_conn).
// What only throws bytes away (kq_discard) reads the socket itself: it empties
// its receive queue, and that is ciphertext nobody will decrypt.
//
// A plain-HTTP connection never runs any of it: cs.tls stays kq_tls_plain, a
// predictable branch per event and per recv/send.
//
// Not here: file bodies. sendfile(2) would write plaintext, so
// core.queue_file is refused on an HTTPS connection (kq_may_sendfile,
// sendfile_darwin.c.v): its handlers append the body, which goes out through
// conn_send with the rest of the response. The epoll worker's userspace-TLS
// path takes the region instead and sends it a chunk at a time. Whatever
// else writes to a client socket must go through conn_send too. A taken-over
// connection and a pushed write do: they use the connection's read and flush
// (takeover_darwin.c.v, push_darwin.c.v).

module server

import kqueue
import tls

#include <errno.h>

fn C.__error() &i32

// KqConn.tls: how the connection's bytes move. Ordered so that the handshake
// is one compare (>= kq_tls_handshake).
const kq_tls_plain = u8(0) // plain HTTP, or a session that has ended (kq_tls_close): recv/send on the socket
const kq_tls_user = u8(1) // established: records through Mbed TLS in userspace
const kq_tls_handshake = u8(2) // handshake running, waiting to read
const kq_tls_handshake_out = u8(3) // handshake running, waiting to write (EVFILT_WRITE armed, EVFILT_READ off)

// First capacities of an HTTPS connection's read and write buffers
// (conn_for): smaller than the plain ones (kq_read_buf_cap, kq_write_buf_cap),
// since its Mbed TLS session already takes ~37 KiB; they grow as needed, and a
// closed connection's keep what they grew to up to kq_read_buf_keep and
// kq_write_buf_keep. The epoll worker's sizes.
const kq_tls_read_buf_cap = 4096
const kq_tls_write_buf_cap = 4096

// kq_set_errno sets errno, so that kq_tls_recv and kq_tls_send fail the way
// recv(2) and send(2) do. __error() is what Darwin's errno expands to; not
// `C.errno = e`, which has crashed the V compiler (see set_errno in
// backend_epoll/tls_conn_linux.c.v). errno is a C int, so i32.
@[inline]
fn kq_set_errno(e i32) {
	unsafe {
		p := C.__error()
		*p = e
	}
}

// conn_recv reads from a client connection with recv(2)'s contract: the byte
// count, 0 at the end of the stream, or -1 with errno set (EAGAIN: nothing
// more for now). A TLS connection reads through its session (kq_tls_recv); a
// plain one is the syscall, one predictable branch away.
@[inline]
fn conn_recv(mut cs KqConn, fd int, ptr &u8, len int) int {
	if cs.tls != kq_tls_plain {
		return kq_tls_recv(mut cs, ptr, len)
	}
	return C.vanilla_recv(fd, ptr, u64(len), 0)
}

// conn_send writes to a client connection with send(2)'s contract: the byte
// count, or -1 with errno set (EAGAIN: the socket is full). Never a SIGPIPE:
// the socket has SO_NOSIGPIPE (accept_client). A TLS connection writes
// through its session (kq_tls_send).
@[inline]
fn conn_send(mut cs KqConn, fd int, ptr &u8, len int) int {
	if cs.tls != kq_tls_plain {
		return kq_tls_send(mut cs, ptr, len)
	}
	return C.vanilla_send(fd, ptr, u64(len), 0)
}

// kq_tls_recv is conn_recv for a TLS connection: the session decrypts
// (Session.read_into, `len` > 0). The peer's close, with or without a
// close_notify, is the end of the stream, and stays so on every later read,
// as after a FIN; any other failure is an error. A want_write lands there
// too: a TLS 1.3 server's read writes only an alert ahead of a fatal error.
@[noinline]
fn kq_tls_recv(mut cs KqConn, ptr &u8, len int) int {
	if cs.sess.peer_closed() {
		return 0
	}
	n := cs.sess.read_into(ptr, len)
	if n > 0 {
		return n
	}
	if n == tls.want {
		kq_set_errno(C.EAGAIN)
		return -1
	}
	if cs.sess.peer_closed() {
		return 0
	}
	kq_set_errno(C.ECONNRESET)
	return -1
}

// kq_tls_send is conn_send for a TLS connection: the session encrypts
// (Session.write_from), at most one record per call. A record that cannot go
// out yet (WANT_WRITE) stays inside Mbed TLS, which must then be called again
// with the same length: tls_pend keeps it, because the caller's next call may
// pass more (responses appended to write_buf meanwhile), and Mbed TLS would
// report that many bytes sent while it only flushed the record it held.
@[noinline]
fn kq_tls_send(mut cs KqConn, ptr &u8, len int) int {
	n := if cs.tls_pend > 0 { cs.tls_pend } else { len }
	r := cs.sess.write_from(ptr, n)
	if r > 0 {
		cs.tls_pend = 0
		return r
	}
	if r == tls.want_write || r == tls.want {
		cs.tls_pend = n
		kq_set_errno(C.EAGAIN)
		return -1
	}
	cs.tls_pend = 0
	kq_set_errno(C.EPIPE)
	return -1
}

// tls_on_event runs first on every event of a TLS connection (`writable`:
// its EVFILT_WRITE, else its EVFILT_READ). Returns true when the worker goes
// on to handle the event as it would a plain connection's, false when there
// is nothing more to do with it: the handshake waits, or it failed and the
// connection was closed.
//
// Established, a readable event tells the session that its socket may hold
// new bytes (Session.mark_readable): after a short read the session answers
// "drained" from its own state, until the next event says otherwise.
//
// Handshaking, it is the handshake's next step; the session is created on the
// first one (a new session starts out readable: the ClientHello may have come
// with the connect). While the handshake waits to write, EVFILT_READ is off:
// it is level-triggered, and bytes the handshake cannot read yet would
// otherwise be reported on every wait. Once established, a readable event
// goes on to serve (a request may already be waiting); after a writable one
// the re-enabled EVFILT_READ reports it.
@[noinline]
fn (mut w KqWorker) tls_on_event(fd int, mut cs KqConn, writable bool) bool {
	if cs.tls == kq_tls_user {
		if !writable {
			cs.sess.mark_readable()
		}
		return true
	}
	if writable {
		cs.write_armed = false // one-shot: it is gone
		if cs.tls != kq_tls_handshake_out {
			// The accept-time birth event: conn_for has started the deadline,
			// and the handshake waits for the ClientHello.
			return false
		}
	}
	if cs.sess.active() {
		cs.sess.mark_readable()
	} else {
		cs.sess = w.tls_cfg.new_session(fd) or {
			w.close_conn(fd, mut cs)
			return false
		}
	}
	r := cs.sess.handshake()
	if r == tls.want_write {
		if !cs.write_armed {
			if kqueue.change_fd_in_kqueue(w.kq, fd, kqueue.evfilt_write, kqueue.ev_add | kqueue.ev_oneshot,
				unsafe { nil }) < 0 {
				w.close_conn(fd, mut cs)
				return false
			}
			cs.write_armed = true
		}
		if cs.tls != kq_tls_handshake_out {
			cs.tls = kq_tls_handshake_out
			w.read_filter(fd, mut cs, false)
		}
		return false
	}
	if r == tls.want {
		if cs.tls == kq_tls_handshake_out {
			cs.tls = kq_tls_handshake
			w.read_filter(fd, mut cs, true)
		}
		return false
	}
	if r != 0 {
		w.close_conn(fd, mut cs) // tls.closed: the handshake failed
		return false
	}
	// Established. There is no kernel TLS to move to here: the call only ends
	// the handshake's exact reads, and the session reads ahead from now on
	// (one recv for a burst of records, and a short one tells it the socket
	// is drained).
	cs.sess.enable_ktls(fd)
	if cs.tls == kq_tls_handshake_out {
		w.read_filter(fd, mut cs, true)
	}
	cs.tls = kq_tls_user
	return !writable
}

// kq_tls_close ends a TLS connection's session (close_drained, before the
// shutdown; close_conn, before the fd is closed): its close_notify goes first
// (best effort, the socket does not block), then the session is freed. A
// connection closed before its first event's handshake step has no session yet.
// The state goes back to plain: nothing of the session is left to ask.
// conn_for sets it again for an HTTPS server's next connection.
@[noinline]
fn kq_tls_close(mut cs KqConn) {
	if cs.sess.active() {
		cs.sess.free()
		cs.sess = tls.Session{}
	}
	cs.tls = kq_tls_plain
	cs.tls_pend = 0
}
