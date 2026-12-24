module core

// V interface to the per-thread sendfile hand-off slot (see sendfile_slot.h).
//
// This is the backend-agnostic bridge that lets a pure `(req, fd, out)` handler
// ask the running worker to emit a file body with sendfile(2) instead of
// copying it through the response buffer. Only a worker that can (the epoll
// worker on Linux, the kqueue worker on macOS, the IOCP worker on Windows)
// calls enable_sendfile(); everywhere else queue_file() returns false and the
// caller writes the bytes itself, so this is a no-op on the other backends. The
// kqueue worker takes a region on a plain-HTTP connection only: macOS has no
// kernel TLS, so on an HTTPS connection queue_file() returns false and the
// handler writes the bytes. The epoll worker takes a region on every
// connection: a plain or kernel-TLS one gets it with sendfile(2), a
// userspace-TLS one (where sendfile would write plaintext) as bytes, read and
// encrypted a chunk at a time. So does the IOCP worker, plain or HTTPS: it reads
// the file a chunk at a time (sendfile_windows.c.v says why not TransmitFile),
// so a body costs memory for one chunk, whatever its size.
//
// A worker closes the hand-off with set_queue_file_allowed() around a call
// whose region it would never take: a watch continuation, a wake fn or a
// ConnHandler. For the same reason it calls enable_sendfile() only after
// ServerConfig.on_worker_start has run.

#include "@VMODROOT/core/sendfile_slot.h"
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_sf_enable()
fn C.vanilla_sf_set_allowed(allowed bool)
fn C.vanilla_sf_queue(file_fd int, off i64, len i64) bool
fn C.vanilla_sf_take(out_fd &i32, out_off &i64, out_len &i64) bool

// QueuedFile is a borrowed file region a worker should send after the headers
// already appended to the write buffer. The fd is NOT owned by the worker.
pub struct QueuedFile {
pub:
	file_fd int
	off     i64
	len     i64
}

// enable_sendfile marks the calling worker thread as able to consume a queued
// file. Call once per capable worker (epoll, kqueue, IOCP), after its
// on_worker_start has run: no response is being written there, and the
// worker's first request would take a region queued by it. It also allows
// every request until set_queue_file_allowed says otherwise.
@[inline]
pub fn enable_sendfile() {
	C.vanilla_sf_enable()
}

// set_queue_file_allowed gates queue_file for the call about to run, on a
// worker that called enable_sendfile: false around a call whose queued region
// the worker never takes (watch continuations, wake fns and ConnHandlers,
// on every worker that enabled it), then true again. A no-op on a worker that
// never enabled sendfile, and under tcc.
@[inline]
pub fn set_queue_file_allowed(allowed bool) {
	C.vanilla_sf_set_allowed(allowed)
}

// queue_file hands a file region to the current worker, to be sent right after
// the bytes the handler appended to `out`. Returns false when the running
// backend can't take it (a worker that never enabled it, a call it is not
// allowed in, a backend other than epoll, kqueue and IOCP, or a build with
// tcc) — the caller MUST then write the body bytes itself
// (core.append_file_region reads them into `out` without allocating). The epoll
// worker takes it on plain HTTP and on HTTPS alike: sendfile(2) on a plain or
// kernel-TLS connection, and on a userspace-TLS one the file read and sent
// through Mbed TLS a chunk at a time.
// It drains the slot after every core.Handler call (a
// pipelined request, or the head of a streamed large body), whatever the step:
// a region queued by a step that returns .suspend is dropped, and one queued
// by a step that returns .close is still sent after the bytes appended to
// `out`, the connection closing once all of it is out. A streamed-body head
// the worker rejects (any step but .done) has its region dropped, and the
// worker's 400 follows whatever the handler appended. Watch continuations, wake fns and ConnHandlers
// (core.ConnHandler) cannot queue a file: queue_file returns false while one
// runs, so it writes its bytes itself. In on_worker_start, which answers no
// request, it returns false too. The kqueue worker (macOS) follows the
// same rules on a plain-HTTP connection with macOS's sendfile(2), which
// copies the file's pages into the socket buffer inside the kernel, and
// refuses the hand-off on an HTTPS one. The IOCP worker (Windows) follows them
// too, on plain HTTP and HTTPS, and reads the file a chunk at a time. A
// response that also hands its connection over (core.queue_takeover) may queue
// a region there of up to max_pending_write_bytes: the kqueue and IOCP workers
// read it into memory, so that the new protocol's bytes follow it. A larger one
// is sent whole, and the connection then closes without being taken over. That
// bound is on a region handed off, not on the response: a handler that appends
// the bytes itself, as it must where queue_file returns false (every HTTPS
// connection on kqueue), is taken over whatever their size. The fd must stay
// open and is never closed by the worker (assets keep one fd open for their
// whole life; sendfile() with an explicit offset never touches the fd's own
// position, so the same fd is safe to send concurrently from many
// connections/threads. On Windows, where one opened for ordinary reads lets a
// single thread read at a time, open it for overlapped reads, as static_assets
// does: file_sig.h).
@[inline]
pub fn queue_file(file_fd int, off i64, len i64) bool {
	return C.vanilla_sf_queue(file_fd, off, len)
}

// take_queued_file returns the file region a handler queued during the request
// just handled, or none. Always clears the slot, so it never leaks into the
// next request.
@[inline]
pub fn take_queued_file() ?QueuedFile {
	mut fd := i32(0) // a C int
	mut off := i64(0)
	mut len := i64(0)
	if C.vanilla_sf_take(&fd, &off, &len) {
		return QueuedFile{
			file_fd: int(fd)
			off:     off
			len:     len
		}
	}
	return none
}
