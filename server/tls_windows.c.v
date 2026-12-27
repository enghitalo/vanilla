// TLS on the Windows (IOCP) worker: the counterpart of tls_darwin.c.v
// (kqueue) and of backend_epoll/tls_conn_linux.c.v. An HTTPS connection is
// served by the same worker, connection state and watch runtime as a plain
// one (async_windows.c.v): pipelining, parked writes, .suspend,
// flush-then-close, the timeouts, shutdown. What TLS adds lives here:
//   • reading by notice only: Mbed TLS reads the socket itself, so the receive
//     such a connection has in the kernel is always the one of zero bytes
//     (arm_recv), which says that there is something to read and takes none
//     of it;
//   • the handshake (tls_handshake), driven by those notices before anything
//     is served. A flight that fills the send buffer waits for room
//     (wait_writable), with no receive in the kernel meanwhile. Its deadline
//     is the one the connection got at accept (conn_for): the read deadline,
//     or the idle one, which runs until the first decrypted byte;
//   • record crypto: Windows has no kernel TLS that a socket can be given, so
//     Mbed TLS encrypts and decrypts in userspace for the connection's whole
//     life, and conn_recv / conn_send go through the session (win_tls_recv,
//     win_tls_send). Every read and write of a connection's stream goes
//     through those two;
//   • reading until the session is drained: the plain path takes a short read
//     for an empty socket, but a session hands out one record at a time and
//     keeps what it read ahead. So a TLS connection is read until the session
//     has nothing more (which costs no syscall once a recv came back short),
//     and when reads resume after a park (WinWorker.resume) the session is
//     asked again: no notice comes for what it holds;
//   • the end of the stream is the session's (win_tls_recv returns 0, and
//     keeps returning it): a close_notify is data to the socket;
//   • no 408: a request that times out is closed silently (sweep_timeouts),
//     since the 408 would go out as plaintext, outside the session;
//   • the session ends, with its close_notify, before the server's side of the
//     connection does: once the last response is out (staged_close), or right
//     before the socket is closed (close_conn).
// What only throws bytes away (win_discard_input) reads the socket itself: that is
// ciphertext nobody will decrypt.
//
// A plain-HTTP connection never runs any of it: cs.tls stays win_tls_plain, a
// predictable branch per notice and per recv/send. A file body
// (core.queue_file) needs nothing of its own: it goes out through write_buf
// (sendfile_windows.c.v), so through conn_send.

module server

import tls

fn C.WSASetLastError(err i32)

// WinConn.tls: how the connection's bytes move. Ordered so that the handshake
// is one compare (>= win_tls_handshake).
const win_tls_plain = u8(0) // plain HTTP, or a session that has ended (win_tls_close): recv/send on the socket
const win_tls_user = u8(1) // established: records through Mbed TLS in userspace
const win_tls_handshake = u8(2) // the handshake is running

// First capacities of an HTTPS connection's read and write buffers
// (new_conn): smaller than the plain ones, since its Mbed TLS session already
// takes ~37 KiB; they grow as needed. The other backends' sizes.
const win_tls_read_buf_cap = 4096
const win_tls_write_buf_cap = 4096

const wsaeconnreset = 10054 // WSAECONNRESET

// conn_recv reads from a client connection with recv()'s contract: the byte
// count, 0 at the end of the stream, or -1 with the error set
// (win_would_block: nothing more for now). A TLS connection reads through its
// session (win_tls_recv); a plain one is the syscall, one predictable branch
// away.
@[inline]
fn conn_recv(mut cs WinConn, fd int, ptr &u8, len int) int {
	if cs.tls != win_tls_plain {
		return win_tls_recv(mut cs, ptr, len)
	}
	return C.vanilla_recv(fd, ptr, u64(len), 0)
}

// conn_send writes to a client connection with send()'s contract: the byte
// count, or -1 with the error set (win_would_block: the socket is full). A
// TLS connection writes through its session (win_tls_send).
@[inline]
fn conn_send(mut cs WinConn, fd int, ptr &u8, len int) int {
	if cs.tls != win_tls_plain {
		return win_tls_send(mut cs, ptr, len)
	}
	return C.vanilla_send(fd, ptr, u64(len), 0)
}

// win_tls_recv is conn_recv for a TLS connection: the session decrypts
// (Session.read_into, `len` > 0). The peer's close, with or without a
// close_notify, is the end of the stream, and stays so on every later read,
// as after a FIN; any other failure is an error. A want_write lands there
// too: a TLS 1.3 server's read writes only an alert ahead of a fatal error.
@[noinline]
fn win_tls_recv(mut cs WinConn, ptr &u8, len int) int {
	if cs.sess.peer_closed() {
		return 0
	}
	n := cs.sess.read_into(ptr, len)
	if n > 0 {
		return n
	}
	if n == tls.want {
		C.WSASetLastError(wsaewouldblock)
		return -1
	}
	if cs.sess.peer_closed() {
		return 0
	}
	C.WSASetLastError(wsaeconnreset)
	return -1
}

// win_tls_send is conn_send for a TLS connection: the session encrypts
// (Session.write_from), at most one record per call. A record that cannot go
// out yet (want_write) stays inside Mbed TLS, which must then be called again
// with the same length: tls_pend keeps it, because the caller's next call may
// pass more (responses appended to write_buf meanwhile), and Mbed TLS would
// report that many bytes sent while it only flushed the record it held.
@[noinline]
fn win_tls_send(mut cs WinConn, ptr &u8, len int) int {
	n := if cs.tls_pend > 0 { cs.tls_pend } else { len }
	r := cs.sess.write_from(ptr, n)
	if r > 0 {
		cs.tls_pend = 0
		return r
	}
	if r == tls.want_write || r == tls.want {
		cs.tls_pend = n
		C.WSASetLastError(wsaewouldblock)
		return -1
	}
	cs.tls_pend = 0
	C.WSASetLastError(wsaeconnreset)
	return -1
}

// tls_on_notice runs first on every notice of a TLS connection: its socket has
// something to read, or its stream has ended. Returns true when the worker
// goes on to handle the notice as it would a plain connection's, false when
// there is nothing more to do with it: the handshake waits, or it failed and
// the connection was closed.
//
// Established, the session is told that its socket may hold new bytes
// (Session.mark_readable): after a short read it answers "drained" from its
// own state, until then. Handshaking, this is the handshake's next step, and
// the one that completes it goes on to serve: a request may already be
// waiting.
@[inline]
fn (mut w WinWorker) tls_on_notice(fd int, mut cs WinConn) bool {
	if cs.tls == win_tls_user {
		cs.sess.mark_readable()
		return true
	}
	return w.tls_handshake(fd, mut cs)
}

// tls_handshake takes a connection's handshake as far as its socket allows,
// creating the session on the first call, and leaves the worker to be told
// when it can go on: by the next notice, or once there is room for the flight
// that did not fit. Returns true once the handshake is complete, false while
// it waits, or when it failed and the connection was closed.
@[noinline]
fn (mut w WinWorker) tls_handshake(fd int, mut cs WinConn) bool {
	if cs.sess.active() {
		cs.sess.mark_readable()
	} else {
		cs.sess = w.tls_cfg.new_session(fd) or {
			w.close_conn(fd, mut cs)
			return false
		}
	}
	r := cs.sess.handshake()
	if r == 0 {
		// There is no kernel TLS to move to here: the call only ends the
		// handshake's exact reads, and the session reads ahead from now on (one
		// recv for a burst of records, and a short one tells it the socket is
		// drained).
		cs.sess.enable_ktls(fd)
		cs.tls = win_tls_user
		return true
	}
	if r == tls.want {
		w.arm_recv(fd, mut cs)
	} else if r != tls.want_write || !w.wait_writable(fd, mut cs) {
		w.close_conn(fd, mut cs) // tls.closed: the handshake failed
	}
	return false
}

// win_tls_close ends a TLS connection's session (staged_close, before the
// shutdown; close_conn, before the socket is closed): its close_notify goes first
// (best effort, the socket does not block), then the session is freed. A
// connection closed before its first notice has no session yet. The state goes
// back to plain: nothing of the session is left to ask. conn_for sets it again for
// an HTTPS server's next connection.
@[noinline]
fn win_tls_close(mut cs WinConn) {
	if cs.sess.active() {
		cs.sess.free()
		cs.sess = tls.Session{}
	}
	cs.tls = win_tls_plain
	cs.tls_pend = 0
}
