// core.queue_file on the macOS (kqueue) worker: a handler appends its headers
// and hands the body off as a region of a file, and the worker sends it with
// sendfile(2) once the headers are out, instead of copying it through the
// write buffer. The counterpart of the file path in
// backend_epoll/conn_state_linux.c.v, with the same rules:
//   • the region is taken after every core.Handler call, whatever its step
//     (the slot is the thread's, not the connection's): kept on .done and
//     .close, dropped on .suspend and for a streamed head the worker rejects;
//   • nothing is appended while a region is pending. What must follow it (the
//     next pipelined response, an error response, an interim 100 Continue) waits
//     until the region is out, and the connection is not read meanwhile
//     (out_first): the region keeps sendfile(2), and none of it is buffered.
//     Small regions are read in instead, for the batch to stay one (file_ahead);
//   • a watch continuation cannot queue a file: nothing takes the slot after
//     one, so the gate is closed around it (core.set_queue_file_allowed).
//     Every call that is not a core.Handler call has the same: a ConnHandler
//     (takeover_darwin.c.v), a wake fn (push_darwin.c.v);
//   • a connection taken over by the request that queued the region has it
//     read into the write buffer at once (kq_takeover_file), so the
//     ConnHandler's bytes follow the file's.
//
// macOS's sendfile(2) is not Linux's:
//   int sendfile(int fd, int s, off_t offset, off_t *len, struct sf_hdtr *hdtr, int flags)
//   • the file comes first, then the socket, and the offset is passed by
//     value: the worker advances its own;
//   • it returns 0 or -1, and reports what it sent through *len, also when it
//     fails: a socket that fills midway gives -1 and EAGAIN with the part
//     that went out in *len;
//   • it raises no SIGPIPE (and the socket has SO_NOSIGPIPE);
//   • it copies the file's pages into the socket's buffers in the kernel: no
//     copy to userspace and back, but not zero-copy as on Linux.
// The headers go out with send(2) first, not through hdtr: the kernel writes
// hdtr's headers with a writev whose short count it does not check, so on a
// non-blocking socket the file could follow half a header block.

module server

import kqueue
import core

#include <sys/types.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_sendfile_darwin(file_fd int, sock_fd int, offset i64, len &i64, hdtr voidptr, flags int) int

// The most one sendfile(2) call is asked to send (the epoll worker's
// sm_sendfile_chunk): it bounds the time a worker spends inside one call.
const kq_sendfile_chunk = 1024 * 1024

// kq_may_sendfile reports whether sendfile(2) may write to this connection's
// socket. It writes the file's bytes as they are, so only a plain-HTTP
// connection answers true: on an HTTPS one (tls_darwin.c.v) they would land
// in the TLS stream as plaintext. Its handlers' core.queue_file is refused
// instead (file_gate), and they write the body themselves, through
// conn_send like every other byte. The one place that decides it.
@[inline]
fn kq_may_sendfile(cs &KqConn) bool {
	return cs.tls == kq_tls_plain
}

// file_gate closes the core.queue_file hand-off for the handler calls of a
// connection that sendfile(2) must not write to, and file_gate_end opens it
// again after them (the gate is the thread's, and open by default). Nothing
// on a connection that may sendfile.
@[inline]
fn file_gate(cs &KqConn) {
	if !kq_may_sendfile(cs) {
		core.set_queue_file_allowed(false)
	}
}

@[inline]
fn file_gate_end(cs &KqConn) {
	if !kq_may_sendfile(cs) {
		core.set_queue_file_allowed(true)
	}
}

// kq_take_file empties the thread's core.queue_file slot after a handler
// call and, with `keep`, makes the region the connection's: flush sends it
// after the bytes the handler appended. Always called, whatever the step: a
// region left in the slot would be taken after the next handler call on this
// worker, and sent to that client.
@[inline]
fn kq_take_file(mut cs KqConn, keep bool) {
	if qf := core.take_queued_file() {
		if keep && qf.len > 0 {
			cs.file_fd = qf.file_fd
			cs.file_off = qf.off
			cs.file_remaining = qf.len
		}
	}
}

// The most that waits in write_buf for a batch of responses with files in it to
// go out in one send (file_ahead). Up to this, reading a file in costs no more than
// a sendfile(2) of its own; the pool keeps a buffer of this size too.
const kq_file_batch = kq_write_buf_keep

// kq_materialise_file reads the connection's pending file region into
// write_buf (core.append_file_region) and clears it, for a connection that is
// taken over (kq_takeover_file), or for the next response of a batch
// (file_ahead). Returns false on a short
// read (the file shrank after queue_file, or the read failed): the
// Content-Length already in write_buf then promises bytes that do not exist,
// and anything appended next would be read as the rest of that body, so the
// caller sends what is there and closes.
@[inline]
fn kq_materialise_file(mut cs KqConn) bool {
	want := cs.file_remaining
	got := core.append_file_region(mut cs.write_buf, cs.file_fd, cs.file_off, want)
	cs.file_fd = -1
	cs.file_remaining = 0
	return got == want
}

// send_file sends the connection's pending file region with sendfile(2),
// once write_buf is out (flush calls it). Returns:
//   1  the whole region is out
//   0  the socket is full with part of the region still to go: a one-shot
//      EVFILT_WRITE resumes it (on_writable), under the write deadline,
//      armed once
//  -1  a hard error, or the file ends before the region does (the
//      Content-Length sent can no longer be met): the caller must close
@[direct_array_access]
fn (mut w KqWorker) send_file(fd int, mut cs KqConn) int {
	for cs.file_remaining > 0 {
		want := if cs.file_remaining > kq_sendfile_chunk {
			i64(kq_sendfile_chunk)
		} else {
			cs.file_remaining
		}
		mut sent := want // in: how much to send; out: how much went out
		rc := C.vanilla_sendfile_darwin(cs.file_fd, fd, cs.file_off, &sent, unsafe { nil },
			0)
		cs.file_off += sent
		cs.file_remaining -= sent
		if cs.file_remaining <= 0 {
			// All of it is out, whatever rc says. Asked for exactly the room
			// the socket has, macOS sends every byte and still answers
			// EAGAIN: taken for a full socket, that would arm a write
			// deadline nothing clears, and leave out_first holding the
			// connection for a region that is gone.
			break
		}
		if rc == 0 {
			if sent < want {
				return -1 // end of file
			}
			continue
		}
		if C.errno == C.EINTR {
			continue
		}
		if C.errno != C.EAGAIN && C.errno != C.EWOULDBLOCK {
			return -1
		}
		if !cs.write_armed {
			if kqueue.change_fd_in_kqueue(w.kq, fd, kqueue.evfilt_write, kqueue.ev_add | kqueue.ev_oneshot,
				unsafe { nil }) < 0 {
				return -1
			}
			cs.write_armed = true
		}
		if w.limits.write_timeout_ms > 0 && cs.write_deadline == 0 {
			cs.write_deadline = w.now + u64(w.limits.write_timeout_ms) * 1_000_000
			w.parked++
		}
		return 0
	}
	cs.file_fd = -1 // borrowed: never closed here
	return 1
}

// file_ahead makes room behind the pending file region for the next response of a
// batch. As long as no more than kq_file_batch waits with it, the region is read
// into write_buf, and one send takes the whole batch; else it goes out first
// (out_first, whose result this returns). -1 after a short read too: what is there
// goes out, then the close.
fn (mut w KqWorker) file_ahead(fd int, mut cs KqConn) int {
	if cs.write_buf.len - cs.write_off + cs.file_remaining > kq_file_batch {
		return w.out_first(fd, mut cs)
	}
	return if kq_materialise_file(mut cs) { 1 } else { -1 }
}

// out_first sends what the client is owed before anything is added to it:
//   • a file region an earlier response still owes, and what is buffered ahead
//     of it: a response, an error or an interim 100 Continue may not land inside
//     that body, and read into write_buf the region would have no cap (#410);
//   • more than core.max_pending_write_bytes, before the next request is
//     answered (drain_requests, start_body_drain).
// Returns:
//   1  no file is left, and at most that cap waits
//   0  the socket did not take enough: the connection is held (KqConn.held). It
//      is not read or served until on_writable has sent all of it. The request
//      that waits has no read deadline meanwhile (its client waits too; what it
//      is owed runs on write_timeout_ms)
//  -1  a hard error: the caller must close
@[noinline]
fn (mut w KqWorker) out_first(fd int, mut cs KqConn) int {
	sent := w.flush(fd, mut cs)
	if sent != 0 || (cs.file_remaining == 0
		&& cs.write_buf.len - cs.write_off <= core.max_pending_write_bytes) {
		return if sent < 0 { -1 } else { 1 }
	}
	cs.held = true
	w.read_filter(fd, mut cs, false)
	if cs.read_deadline != 0 {
		cs.read_deadline = 0
		w.parked--
	}
	return 0
}
