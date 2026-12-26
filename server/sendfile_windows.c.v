// core.queue_file on the Windows (IOCP) worker: a handler appends its headers
// and hands the body off as a region of a file, and the worker sends it once
// the headers are out. The rules are those of sendfile_darwin.c.v:
//   • the region is taken after every core.Handler call, whatever its step
//     (the slot is the thread's, not the connection's): kept on .done and
//     .close, dropped on .suspend and for a streamed head the worker rejects;
//   • nothing is appended while a region is pending. What must follow it (the
//     next pipelined response, an error, an interim 100 Continue) has the last
//     of it read into the write buffer first, or waits for the file to be out
//     (file_first);
//   • only a core.Handler call may queue one: the gate is closed around every
//     other callback (core.set_queue_file_allowed);
//   • a connection taken over by the request that queued the region has it
//     read into the write buffer at once (win_takeover_file).
//
// The file goes through the connection's write buffer, win_file_chunk bytes
// at a time: read, sent, and the next piece read once the last is out. So a
// response of any size holds one piece in memory, and a client that reads
// slowly holds nothing else up. Windows' own call for this, TransmitFile, was
// not used: the client editions (Windows 10 and 11) run two at a time, in the
// whole system, so two clients that do not read stop every other file.

module server

import core

// The most of a file region read into the write buffer at a time. Measured with
// files of 300 KiB to 8 MB: 64 KiB costs more calls per byte, and 512 KiB or more
// is slower too, for the piece no longer stays in the CPU's cache between the
// read and the send.
const win_file_chunk = i64(128 * 1024)

// win_take_file empties the thread's core.queue_file slot after a handler
// call and, with `keep`, makes the region the connection's: flush sends it
// after the bytes the handler appended. Always called, whatever the step: a
// region left in the slot would be taken after the next handler call on this
// worker, and sent to that client.
@[inline]
fn win_take_file(mut cs WinConn, keep bool) {
	if qf := core.take_queued_file() {
		if keep && qf.len > 0 {
			cs.file_fd = qf.file_fd
			cs.file_off = qf.off
			cs.file_remaining = qf.len
		}
	}
}

// win_read_file appends the next piece of the connection's pending file
// region to write_buf (flush calls it). False when there is none: the file ends
// before the region does, or cannot be read.
fn win_read_file(mut cs WinConn) bool {
	want := if cs.file_remaining > win_file_chunk { win_file_chunk } else { cs.file_remaining }
	got := core.append_file_region(mut cs.write_buf, cs.file_fd, cs.file_off, want)
	cs.file_off += got
	cs.file_remaining -= got
	if cs.file_remaining == 0 {
		cs.file_fd = -1 // borrowed: never closed here
	}
	return got > 0
}

// win_materialise_file reads the connection's pending file region into
// write_buf (core.append_file_region) and clears it, for when its bytes must
// go out ahead of something about to be appended. Returns false on a short
// read (the file shrank after queue_file, or the read failed): the
// Content-Length already in write_buf then promises bytes that do not exist,
// and anything appended next would be read as the rest of that body, so the
// caller sends what is there and closes.
@[inline]
fn win_materialise_file(mut cs WinConn) bool {
	want := cs.file_remaining
	got := core.append_file_region(mut cs.write_buf, cs.file_fd, cs.file_off, want)
	cs.file_fd = -1
	cs.file_remaining = 0
	return got == want
}

// file_first gets the file region an earlier response still owes out of the way
// of what is about to be appended behind it: the next response, an error, a
// 100 Continue. A region that leaves no more than `keep` bytes unsent goes into
// write_buf; a larger one is sent first, as is a write_buf with more than `keep`
// unsent and no region behind it (drain_requests, start_body_drain). The caller
// passes core.max_pending_write_bytes, past which the next request waits for the
// peer to read, or 0 when what follows must not be waiting in write_buf while its
// request's read deadline runs (the 100). Returns:
//   1  append away
//   0  the socket did not take it all: the connection is held (WinConn.held).
//      Nothing more is read or served, and the request that waits has no read
//      deadline (its client waits too; the file runs on write_timeout_ms), until
//      on_writable has sent the rest
//  -1  the file is shorter than its region, or the connection failed: the caller
//      has what is there sent, then the connection closed (begin_close)
@[noinline]
fn (mut w WinWorker) file_first(fd int, mut cs WinConn, keep int) int {
	if i64(cs.write_buf.len - cs.write_off) + cs.file_remaining <= keep {
		return if win_materialise_file(mut cs) { 1 } else { -1 }
	}
	sent := w.flush(fd, mut cs)
	if sent == 0 {
		cs.held = true
		if cs.read_deadline != 0 {
			cs.read_deadline = 0
			w.parked--
		}
	}
	return sent
}
