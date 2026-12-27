module backend_poll

// Pure-POSIX level-triggered poll(2) reactor — the portability floor for the
// OSes that have nothing better (QNX before ionotify, VxWorks, any Unix), per
// issue #122 step 4. On Linux it is compiled only under `-d vanilla_poll`
// (the import lives in server/run_poll_d_vanilla_poll.c.v), so the whole
// vtest behaviour suite can exercise this reactor in CI at zero cost to
// normal builds.
//
// DELIBERATELY NOT A DEFAULT: poll(2) is O(nfds) per wake, and every worker
// polls the ONE shared listener (no SO_REUSEPORT here — the floor cannot
// assume it), so accept wake-order across workers is kernel-defined (herd
// skew). Same request semantics as the epoll backend — pipelining, split
// framing, limits (400/413/431), Expect: 100-continue, streamed large-body
// drain, half-close, read/write/idle timeouts (deadlines start at accept, so
// a silent connection is reaped too), graceful shutdown drain — minus
// the extras: no watch reactor (`.suspend` drops the connection, like
// Windows/IOCP), no sendfile/queue_buf hand-offs (never enabled, so
// `core.queue_file` returns false and handlers append bytes instead), no TLS.
import core
import socket
import poll
import time
import sync.stdatomic
import http1_1.request_parser
import http1_1.response

#include <errno.h>
#include <string.h>
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_recv(__fd int, __buf voidptr, __n u64, __flags int) int
fn C.vanilla_send(__fd int, __buf voidptr, __n u64, __flags int) int
fn C.vanilla_memmove(__dest voidptr, __src voidptr, __n u64) voidptr

const pl_stream_body_above = 1024 * 1024
const pl_read_buf_cap = 8 * 1024
const pl_write_buf_cap = 16 * 1024
// The most one event reads of what a closing connection's client sends, to drop
// it: one that sends without a pause must not keep the worker from the others.
const pl_discard_most = 64 * 1024
// The same right before the socket is closed, when what is left unread resets the
// connection: as much as a socket holds by default (Linux: tcp_rmem). Only a
// client that sends without a pause has more. It is one budget for all the
// connections that end in one pass: with one for each, many such clients would
// hold the worker that many times as long.
const pl_discard_last = 32 * 1024 * 1024

// MSG_NOSIGNAL doesn't exist on the BSDs/macOS (SIGPIPE is suppressed per
// socket via SO_NOSIGPIPE in socket.accept_client instead).
const msg_nosignal = $if linux { C.MSG_NOSIGNAL } $else { 0 }

// Per-connection state — the poll twin of the epoll backend's ConnState,
// minus the watch/sendfile fields. Level-triggered poll derives interest from
// this state each iteration (write pending ⇒ POLLOUT), so there is no
// explicit park/re-arm step.
struct PollConn {
mut:
	fd                int = -1
	read_buf          []u8
	write_buf         []u8
	write_off         int
	read_deadline     u64 // monotonic ns; >0 while waiting on a request: from accept for the first, from its first byte for a later one, or an idle deadline (see idle)
	write_deadline    u64 // monotonic ns; >0 while a batch is pending
	body_drain        i64 // >0 while a streamed large body is being discarded
	drain_off         int // while body_drain > 0: where the streamed request's own held output (its reply, after its interim 100 if that is all that is unsent) starts in write_buf
	close_after_flush bool
	sent_100          bool
	idle              bool // read_deadline is an idle deadline (nothing of a request has arrived yet): the first byte clears it, expiry closes silently
	held              bool // a request waits until all that is unsent to its client is out (hold_past_cap): nothing is read or served meanwhile, and POLLIN is not asked for
	close_at          u64  // monotonic ns; >0 once the server's side is shut down (staged_close): the client has until then to close too
	eof               bool // closing, and the peer's EOF was read: POLLIN is no longer asked for (level-triggered, it would report that EOF on every poll)
}

// SharedListener is the one listener that every worker polls. The last worker
// to stop accepting closes it, so its number is not freed while another may
// still call accept() on it.
@[heap]
struct SharedListener {
	fd     int
	owner  &socket.Listeners // Server.listeners
	lost   fn (voidptr) = unsafe { nil } // called with server by a worker that can accept no more
	server voidptr
mut:
	accepting core.Counter // the workers that may still accept
}

struct WorkerState {
mut:
	conns      []&PollConn        // live connections (dense — index is NOT the fd)
	free_conns []&PollConn        // closed connections' states, with buffers of their first size
	pfds       []C.vanilla_pollfd // rebuilt each iteration: the stop pipe + [listener?] + conns
	parked     int                // armed deadlines, read + write (gates the sweep)
	idle_ns    u64                // Limits.idle_ms() in ns; 0 = no idle deadlines
	now        u64                // monotonic ns, read once per wake (only when a timeout is set) and reused by the sweep and by the read and idle deadlines
	next_sweep u64                // monotonic ns; the sweep is rate-limited to one scan per sweep interval
	accepting  bool = true
	// monotonic ns; >0 while accepting is paused because accept() ran out of
	// fds (socket.accept_starved, #256): the listener stays polled, without POLLIN
	accept_resume u64
	accept_log    u64 // socket.note_accept_pause's rate limit
	closing       int // connections whose server side is shut down (PollConn.close_at)
	next_close    u64 // while there are any: monotonic ns, no later than the first of them is due
}

fn (mut w WorkerState) conn_for(fd int) &PollConn {
	mut cs := if w.free_conns.len > 0 {
		w.free_conns.pop()
	} else {
		&PollConn{
			read_buf:  conn_buf(pl_read_buf_cap)
			write_buf: conn_buf(pl_write_buf_cap)
		}
	}
	cs.fd = fd
	w.conns << cs
	return cs
}

// stop_accepting is the end of this worker's use of the listener.
fn (mut w WorkerState) stop_accepting(mut l SharedListener) {
	if !w.accepting {
		return
	}
	w.accepting = false
	if stdatomic.add_i64(&l.accepting.n, -1) == 0 {
		l.owner.release()
	}
	l.lost(l.server)
}

// accept_pause_wait runs before each poll while accepting is paused because
// accept() ran out of fds (see the accept burst, #256). It keeps the listener
// at pfds[1], so a shutdown still shows (POLLHUP is reported
// whatever the events), but drops POLLIN until the pause ends, and returns
// the poll timeout capped at what is left of the pause. Out of line: the
// serving loop pays one compare for it.
@[noinline]
fn (mut w WorkerState) accept_pause_wait(wait_ms int) int {
	now := time.sys_mono_now()
	if !w.accepting || now >= w.accept_resume {
		w.accept_resume = 0
		return wait_ms
	}
	w.pfds[1].events = 0
	left := int((w.accept_resume - now + 999_999) / 1_000_000)
	return if wait_ms < 0 || left < wait_ms { left } else { wait_ms }
}

// close_conn_at closes w.conns[i] and recycles its state (swap-remove keeps
// the table dense; iteration order is per-worker private, so it may change).
//
// The slot is released BEFORE the close: once the peer can observe the close,
// its max_connections slot is already free, so a client that reconnects on
// EOF is never refused by a count that has not caught up.
fn (mut w WorkerState) close_conn_at(i int, active_conns &core.Counter) {
	mut cs := w.conns[i]
	if cs.read_deadline != 0 {
		w.parked--
	}
	if cs.write_deadline != 0 {
		w.parked--
	}
	if cs.close_at != 0 {
		w.closing--
	}
	stdatomic.add_i64(&active_conns.n, -1)
	socket.close_socket(cs.fd)
	unsafe {
		cs.read_buf.len = 0
		cs.write_buf.len = 0
	}
	trim_buf(mut cs.read_buf, pl_read_buf_cap)
	trim_buf(mut cs.write_buf, pl_write_buf_cap)
	cs.fd = -1
	cs.write_off = 0
	cs.read_deadline = 0
	cs.write_deadline = 0
	cs.close_at = 0
	cs.body_drain = 0
	cs.close_after_flush = false
	cs.sent_100 = false
	cs.idle = false
	cs.held = false
	cs.eof = false
	w.conns.delete(i)
	w.free_conns << cs
}

// trim_buf replaces a buffer that grew past `size`, its first capacity, with an
// empty one, and frees the old one: a pooled state would keep it for the life of
// the process (vanilla#296).
@[inline]
fn trim_buf(mut buf []u8, size int) {
	if buf.cap > size {
		unsafe { buf.free() }
		buf = conn_buf(size)
	}
}

// conn_buf is an empty buffer of a connection. As it grows it frees the block it
// had (.noslices), which V otherwise leaves to the garbage collector: without
// one, every connection that needs a larger buffer would leak a block.
@[inline]
fn conn_buf(size int) []u8 {
	mut buf := []u8{len: 0, cap: size}
	$if !gcboehm ? {
		unsafe { buf.flags.set(.noslices) }
	}
	return buf
}

// staged_close ends the server's side of a closing connection once its last
// response has been handed to the kernel. The connection stays open until the
// client ends its side too, for core.staged_close_ms at most, and what comes
// meanwhile is read and dropped (discard_while_closing): a byte that nobody reads
// makes the kernel answer with a reset, which costs the client what it has not
// read of the response yet (RFC 9112 §9.6, vanilla#272). A client that has ended
// its side already is closed at once. Nothing more is served, so buffers that
// grew go back now.
fn (mut w WorkerState) staged_close(i int, active_conns &core.Counter) {
	mut cs := w.conns[i]
	if discard_input(mut cs, pl_discard_most) <= 0 {
		w.close_conn_at(i, active_conns)
		return
	}
	socket.shutdown_write(cs.fd)
	trim_buf(mut cs.read_buf, pl_read_buf_cap)
	trim_buf(mut cs.write_buf, pl_write_buf_cap)
	// Its own clock: the batch clock only runs while a Limits timeout is set.
	cs.close_at = time.sys_mono_now() + u64(core.staged_close_ms) * 1_000_000
	if w.closing == 0 {
		w.next_close = cs.close_at // all get the same time, so none is due before
	}
	w.closing++
}

// close_wait is the poll timeout, capped at what the first staged close has
// left.
@[noinline]
fn (w &WorkerState) close_wait(wait_ms int) int {
	now := time.sys_mono_now()
	left := if now >= w.next_close { 0 } else { int((w.next_close - now + 999_999) / 1_000_000) }
	return if wait_ms < 0 || left < wait_ms { left } else { wait_ms }
}

// end_staged_closes closes the connections whose client did not end its side in
// time (staged_close), or, when the worker ends, all that still wait for that. One
// scan of the table when one may be due.
@[noinline]
fn (mut w WorkerState) end_staged_closes(all bool, active_conns &core.Counter) {
	now := time.sys_mono_now()
	if now < w.next_close && !all {
		return
	}
	mut next := u64(0)
	mut budget := pl_discard_last
	mut i := 0
	for i < w.conns.len {
		at := w.conns[i].close_at
		if at != 0 && (all || at <= now) {
			budget = w.end_staged_close(i, budget, active_conns)
			continue // swap-remove: re-check index i
		}
		if at != 0 && (next == 0 || at < next) {
			next = at
		}
		i++
	}
	w.next_close = next
}

// end_staged_close closes a connection whose client did not end its side: its time
// is up, or the worker ends. What has arrived is read first: unread, it would
// reset the connection. That is as much as one event reads, and more while there is
// something left of `budget` (pl_discard_last), which it returns for the next one.
fn (mut w WorkerState) end_staged_close(i int, budget int, active_conns &core.Counter) int {
	mut left := budget
	for discard_input(mut w.conns[i], pl_discard_most) == 2 && left > 0 {
		left -= pl_discard_most
	}
	w.close_conn_at(i, active_conns)
	return left
}

// discard_input reads and drops what a closing connection's client sent, up to
// `most` bytes. Returns 2 when it has read that much, 1 when nothing is there now
// (either way the connection goes on, and poll reports what is left or comes), 0 at
// the client's EOF, -1 on an error.
fn discard_input(mut cs PollConn, most int) int {
	mut left := most
	for left > 0 {
		n := C.vanilla_recv(cs.fd, cs.read_buf.data, u64(int_min(cs.read_buf.cap, left)),
			0)
		if n == 0 {
			return 0
		}
		if n < 0 {
			return if C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK { 1 } else { -1 }
		}
		left -= n
	}
	return 2
}

// buf_view — the same non-owning window as the epoll backend's (see the
// rationale in server/backend_epoll/conn_state_linux.c.v). It does not own the
// block, so an append to a copy of it must not free that (.noslices).
@[inline]
fn buf_view(buf []u8, start int, length int) []u8 {
	mut v := unsafe { buf }
	unsafe {
		v.data = &u8(buf.data) + start
		v.len = length
		v.cap = length
		v.flags.clear(.managed | .noslices)
	}
	return v
}

@[direct_array_access; inline]
fn compact_read_buf(mut cs PollConn, pos int) {
	if pos <= 0 {
		return
	}
	leftover := cs.read_buf.len - pos
	if leftover > 0 {
		unsafe { C.vanilla_memmove(cs.read_buf.data, &u8(cs.read_buf.data) + pos, u64(leftover)) }
	}
	unsafe {
		cs.read_buf.len = leftover
	}
}

// flush_pending sends buffered response bytes. Returns:
//   1  fully drained
//   0  partial — POLLOUT will resume it (write deadline armed once)
//  -1  hard error — caller must close
fn flush_pending(mut w WorkerState, mut cs PollConn, limits core.Limits) int {
	for cs.write_off < cs.write_buf.len {
		n := C.vanilla_send(cs.fd, unsafe { &u8(cs.write_buf.data) + cs.write_off },
			u64(cs.write_buf.len - cs.write_off), msg_nosignal)
		if n > 0 {
			cs.write_off += n
			continue
		}
		if n < 0 && (C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK) {
			if limits.write_timeout_ms > 0 && cs.write_deadline == 0 {
				// From now, not from w.now, which is older by what the handlers
				// of this batch took: the client had nothing to read yet.
				cs.write_deadline = time.sys_mono_now() + u64(limits.write_timeout_ms) * 1_000_000
				w.parked++
			}
			drop_sent(mut cs)
			return 0
		}
		return -1
	}
	cs.write_buf.clear()
	cs.write_off = 0
	if cs.write_deadline != 0 {
		cs.write_deadline = 0
		w.parked--
	}
	return 1
}

// drop_sent moves the bytes that wait in write_buf to its front, over the sent
// ones (flush_pending, at a full socket): the epoll worker's drop_sent, which has
// the reasons (#479). Only past core.max_pending_write_bytes, with at least as
// much sent as waits, and no more than that cap waiting: to a larger rest nothing
// is added, since the next request waits for it (held).
@[inline]
fn drop_sent(mut cs PollConn) {
	waits := cs.write_buf.len - cs.write_off
	if cs.write_buf.len > core.max_pending_write_bytes && cs.write_off >= waits
		&& waits <= core.max_pending_write_bytes {
		move_unsent(mut cs)
	}
}

// move_unsent is drop_sent's move. drain_off, a place in write_buf too, moves
// with it.
@[noinline]
fn move_unsent(mut cs PollConn) {
	sent := cs.write_off
	unsafe {
		C.vanilla_memmove(cs.write_buf.data, &u8(cs.write_buf.data) + sent, u64(cs.write_buf.len - sent))
		cs.write_buf.len -= sent
	}
	cs.write_off = 0
	cs.drain_off = int_max(cs.drain_off - sent, 0)
}

// update_read_deadline — armed once while a request is mid-read (partial
// bytes buffered or a body mid-drain), cleared once the read side is empty.
// Never refreshed by progress: an accept-time or mid-request deadline keeps
// its total-time budget, the same semantics as every other backend. Only a
// completed request ends it (serve_readable clears it then), so a pipelined
// partial behind that request is re-armed here with a fresh budget. An idle
// deadline is left alone — only the first byte of the next request clears it
// (serve_readable). A held request has none: its client waits too, and what it
// waits for runs on the write deadline.
@[inline]
fn update_read_deadline(limits core.Limits, mut w WorkerState, mut cs PollConn) {
	if !cs.held && (cs.read_buf.len > 0 || cs.body_drain > 0) {
		if limits.read_timeout_ms > 0 && cs.read_deadline == 0 {
			cs.read_deadline = w.now + u64(limits.read_timeout_ms) * 1_000_000
			w.parked++
		}
	} else if cs.read_deadline != 0 && !cs.idle {
		cs.read_deadline = 0
		w.parked--
	}
}

// begin_close puts the connection in the closing state (close_after_flush),
// the epoll worker's twin: what is already appended still goes out, then the
// connection closes. No further request is served, so the buffered leftover
// goes, and so does a read deadline (an idle one too), which would cut the
// flush short (the write deadline bounds it).
@[inline]
fn begin_close(mut w WorkerState, mut cs PollConn) {
	unsafe {
		cs.read_buf.len = 0
	}
	if cs.read_deadline != 0 {
		cs.read_deadline = 0
		cs.idle = false
		w.parked--
	}
	cs.close_after_flush = true
}

// cut_upload ends a connection whose client ended its side in the middle of a
// streamed body. That request cannot complete: its held answer is dropped. The
// answers before it are still owed (RFC 9112 §9.6, vanilla#538). Returns false when
// they are out: nothing is left to wait for.
@[noinline]
fn cut_upload(mut w WorkerState, mut cs PollConn) bool {
	if cs.write_off >= cs.drain_off {
		return false
	}
	unsafe {
		cs.write_buf.len = cs.drain_off
	}
	cs.body_drain = 0
	begin_close(mut w, mut cs)
	cs.eof = true
	return true
}

// discard_while_closing reads and drops what a closing connection receives,
// while its last bytes go out (close_after_flush), and then until the client ends
// its side (staged_close): nothing more is served, and unread bytes would turn
// the close into a reset that can cut those last bytes off. Closes on error, and
// on EOF once nothing is left to send. With bytes owed, a peer that half-closed
// still reads (RFC 9112 §9.6): handle_writable sends them, then closes, and
// meanwhile the connection asks for POLLOUT only (eof). Returns false if the
// connection was closed.
fn discard_while_closing(mut w WorkerState, i int, active_conns &core.Counter) bool {
	mut cs := w.conns[i]
	got := discard_input(mut cs, pl_discard_most)
	if got > 0 {
		return true
	}
	if got == 0 && cs.write_off < cs.write_buf.len {
		cs.eof = true
		return true
	}
	w.close_conn_at(i, active_conns)
	return false
}

// arm_idle starts the keep-alive idle clock at a request boundary: the
// response is fully handed to the kernel (callers only reach it after a full
// flush, or when nothing was owed) and nothing of the next request is
// buffered or mid-drain, so no read deadline governs. An armed idle deadline
// is never extended (read_deadline != 0). Closing connections never get here.
@[inline]
fn arm_idle(mut w WorkerState, mut cs PollConn) {
	if w.idle_ns != 0 && cs.read_deadline == 0 && cs.read_buf.len == 0 && cs.body_drain == 0 {
		cs.read_deadline = w.now + w.idle_ns
		cs.idle = true
		w.parked++
	}
}

// drain_requests answers every complete buffered request into write_buf.
// Mirrors the epoll drain minus the watch runtime: `.suspend` cannot park
// (no reactor on the portability floor), so it drops the connection — the
// Windows/IOCP precedent. A request that finds more than the cap unsent waits,
// with those behind it (hold_past_cap). Returns false if the connection must
// close NOW (framing error / .close); the caller closes it after flushing.
@[direct_array_access]
fn drain_requests(h core.Handler, mut w WorkerState, mut cs PollConn, limits core.Limits, state voidptr) bool {
	mut pos := 0
	mut event_loop := core.EventLoop{
		client_fd: cs.fd
		register:  core.reject_register
	}
	mut alive := true
	for pos < cs.read_buf.len {
		total := request_parser.frame_request_length_lim_idx(buf_view(cs.read_buf, pos,
			cs.read_buf.len - pos), limits.max_header_bytes, limits.max_body_bytes)
		if total == -1 {
			break // incomplete — wait for more bytes
		}
		sent := hold_past_cap(mut w, mut cs, limits)
		if sent <= 0 {
			alive = sent == 0
			break
		}
		if total < -1 {
			match -total {
				413 { cs.write_buf << response.status_413_response }
				431 { cs.write_buf << response.status_431_response }
				else { cs.write_buf << response.tiny_bad_request_response }
			}

			alive = false
			pos = cs.read_buf.len // closing; discard the rest of the burst
			break
		}
		req := buf_view(cs.read_buf, pos, total)
		step := h(req, mut cs.write_buf, cs.fd, state, mut event_loop)
		pos += total
		match step {
			.done {}
			.suspend {
				eprintln('[poll] handler returned .suspend but the poll backend has no watch reactor; dropping the connection')
				alive = false
			}
			.close {
				alive = false
			}
		}

		if !alive {
			break
		}
	}
	compact_read_buf(mut cs, pos)
	return alive
}

// hold_past_cap is asked before a request is answered. With more than
// core.max_pending_write_bytes unsent it sends, and what the socket does not
// take holds the connection (PollConn.held): a client that sends more requests
// than it reads answers would grow the write buffer without bound. It may well
// be reading, so it is not cut (#506, #512). Returns 1 answer away, 0 held, -1
// the send failed.
@[inline]
fn hold_past_cap(mut w WorkerState, mut cs PollConn, limits core.Limits) int {
	if cs.write_buf.len - cs.write_off <= core.max_pending_write_bytes {
		return 1
	}
	sent := flush_pending(mut w, mut cs, limits)
	cs.held = sent == 0
	return sent
}

// start_body_drain — the streamed large-body path (drain-then-respond),
// mirroring the epoll backend: answer from the complete HEAD, hold the
// response, discard the body as it arrives. Returns 1 drained/started,
// 2 must-close, 0 head incomplete (grow + recv more), or held (PollConn.held):
// it is called again.
fn start_body_drain(h core.Handler, mut w WorkerState, mut cs PollConn, limits core.Limits, state voidptr, total int) int {
	head_len := request_parser.frame_head_len(cs.read_buf)
	if head_len <= 0 || head_len > cs.read_buf.len {
		return 0
	}
	content_length := total - head_len
	sent := hold_past_cap(mut w, mut cs, limits)
	if sent <= 0 {
		return if sent < 0 { 2 } else { 0 }
	}
	if limits.max_body_bytes > 0 && content_length > limits.max_body_bytes {
		cs.write_buf << response.status_413_response
		return 2
	}
	head := buf_view(cs.read_buf, 0, head_len)
	mut event_loop := core.EventLoop{
		client_fd: cs.fd
		register:  core.reject_register
	}
	// The reply appended here is held until the body drains; while it is, the
	// sweep may answer a stalled body with a 408 in its place (sweep_timeouts).
	// When the head came in one burst with body bytes, this request's own
	// interim 100 is still queued and unsent too — it is not an earlier
	// response, so the boundary is where that 100 starts: the 408 replaces both.
	cs.drain_off = cs.write_buf.len
	cont := response.status_100_continue_response
	if cs.sent_100 && cs.drain_off - cs.write_off == cont.len
		&& unsafe { vmemcmp(&u8(cs.write_buf.data) + cs.write_off, cont.data, cont.len) } == 0 {
		cs.drain_off = cs.write_off
	}
	if h(head, mut cs.write_buf, cs.fd, state, mut event_loop) != .done {
		cs.write_buf << response.tiny_bad_request_response
		return 2
	}
	body_in_buf := cs.read_buf.len - head_len
	cs.body_drain = i64(content_length) - i64(body_in_buf)
	if cs.body_drain <= 0 {
		cs.body_drain = 0
		cs.sent_100 = false // the whole body was buffered: complete
	} else if cs.write_deadline != 0 {
		// An earlier response is still going out. Nothing is sent until the body
		// is in, so it is not the client that is late; the flush after it starts a
		// new deadline, and the read deadline bounds the body.
		cs.write_deadline = 0
		w.parked--
	}
	unsafe {
		cs.read_buf.len = 0
	}
	return 1
}

// answer_buffered answers the complete requests buffered in read_buf
// (drain_requests) and keeps the per-request state in step. Returns false when
// nothing more is to be read: the connection is closing now, or held.
@[direct_array_access]
fn answer_buffered(h core.Handler, mut w WorkerState, mut cs PollConn, limits core.Limits, req_cap int, state voidptr) bool {
	buffered := cs.read_buf.len
	if !drain_requests(h, mut w, mut cs, limits, state) {
		begin_close(mut w, mut cs) // nothing behind it is answered
		return false
	}
	if cs.read_deadline != 0 && cs.read_buf.len < buffered {
		// A request completed (drain_requests consumed it): what is still
		// buffered is the NEXT request, whose clock starts at its first
		// byte — now; update_read_deadline re-arms it below — not at accept
		// or at the completed request's first byte.
		cs.read_deadline = 0
		w.parked--
	}
	if cs.read_buf.len < buffered {
		cs.sent_100 = false // the head request completed; the next gets its own 100
	}
	if cs.held {
		return false // what is still buffered waits
	}
	if cs.read_buf.len > req_cap {
		cs.write_buf << response.status_413_response
		begin_close(mut w, mut cs)
		return false
	}
	// Expect: 100-continue — prompt exactly once per mid-read request.
	if cs.read_buf.len == 0 {
		if cs.sent_100 {
			cs.sent_100 = false
		}
	} else if !cs.sent_100 && cs.body_drain == 0 {
		head_len := request_parser.frame_head_len(cs.read_buf)
		if head_len > 0 && request_parser.head_expects_100_continue(cs.read_buf, head_len) {
			cs.write_buf << response.status_100_continue_response
			cs.sent_100 = true
		}
	}
	return true
}

// serve_readable drains the socket, answers complete requests (pipelining),
// and flushes the batch at the end; what the socket cannot take waits for
// POLLOUT (handle_writable). resumed: the connection was held. Returns false if
// the connection was closed, or the server's side of it (staged_close).
@[direct_array_access]
fn serve_readable(h core.Handler, mut w WorkerState, i int, limits core.Limits, counter &core.Counter, active_conns &core.Counter, state voidptr, resumed bool) bool {
	stdatomic.add_i64(&counter.n, 1)
	defer {
		stdatomic.add_i64(&counter.n, -1)
	}
	mut cs := w.conns[i]
	// Closing, its last bytes still going out (a must-close, or a reply owed
	// to a peer that half-closed): nothing more is served.
	if cs.close_after_flush {
		return discard_while_closing(mut w, i, active_conns)
	}
	req_cap := if limits.max_request_bytes > 0 {
		limits.max_request_bytes
	} else {
		core.default_max_request_bytes
	}
	// What held it is out: first what waited behind it, which is in read_buf.
	mut more := !resumed || answer_buffered(h, mut w, mut cs, limits, req_cap, state)
	for more {
		// Streamed large body: consume + discard (head already answered).
		if cs.body_drain > 0 {
			want := if cs.body_drain < i64(cs.read_buf.cap) {
				int(cs.body_drain)
			} else {
				cs.read_buf.cap
			}
			dn := C.vanilla_recv(cs.fd, cs.read_buf.data, u64(want), 0)
			if dn < 0 {
				if C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK {
					break
				}
				w.close_conn_at(i, active_conns)
				return false
			}
			if dn == 0 {
				if cut_upload(mut w, mut cs) {
					break
				}
				w.close_conn_at(i, active_conns)
				return false
			}
			cs.body_drain -= dn
			if cs.body_drain == 0 {
				cs.sent_100 = false // the streamed request is complete: its 100 was its own
			}
			if cs.body_drain == 0 && cs.read_deadline != 0 {
				// The streamed request is complete: bytes that follow start the
				// next request's own clock (as after drain_requests below).
				cs.read_deadline = 0
				w.parked--
			}
			continue
		}
		if cs.read_buf.len == cs.read_buf.cap {
			target := request_parser.frame_expected_total(cs.read_buf)
			if target > pl_stream_body_above && target <= req_cap {
				match start_body_drain(h, mut w, mut cs, limits, state, target) {
					1 { continue } // draining started; keep consuming the body
					2 { begin_close(mut w, mut cs) }
					else {}
				}

				// head incomplete — fall through to grow

				if cs.close_after_flush || cs.held {
					break
				}
			}
			if target > cs.read_buf.cap && target <= req_cap {
				unsafe { cs.read_buf.grow_cap(target - cs.read_buf.cap) }
			} else {
				unsafe { cs.read_buf.grow_cap(cs.read_buf.cap) }
			}
		}
		spare := cs.read_buf.cap - cs.read_buf.len
		n := C.vanilla_recv(cs.fd, unsafe { &u8(cs.read_buf.data) + cs.read_buf.len }, u64(spare), 0)
		if n < 0 {
			if C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK {
				break
			}
			w.close_conn_at(i, active_conns)
			return false
		}
		if n == 0 {
			// Half-close (EOF). A pending response is still owed on the open write
			// half (RFC 9112 §9.6): it goes out, then the close, and a partial
			// request behind it can never complete. With nothing pending, close
			// now.
			if cs.body_drain == 0 && cs.write_buf.len > cs.write_off {
				begin_close(mut w, mut cs)
				cs.eof = true
				break
			}
			w.close_conn_at(i, active_conns)
			return false
		}
		unsafe {
			cs.read_buf.len += n
		}
		if cs.idle {
			// First byte of the next request: drop the idle deadline;
			// update_read_deadline below arms a fresh read deadline if the
			// request is still incomplete.
			cs.idle = false
			cs.read_deadline = 0
			w.parked--
		}
		more = answer_buffered(h, mut w, mut cs, limits, req_cap, state)
	}
	update_read_deadline(limits, mut w, mut cs)
	if cs.held {
		return true // for POLLOUT to end, also if all of it would go out now
	}
	// End-of-burst flush — held while a streamed body is still draining.
	if cs.body_drain == 0 && cs.write_buf.len > cs.write_off {
		match flush_pending(mut w, mut cs, limits) {
			-1 {
				w.close_conn_at(i, active_conns)
				return false
			}
			0 {
				// Parked on POLLOUT. A closing connection (a must-close, or a
				// peer that half-closed) closes once the batch drains.
				return true
			}
			else {}
		}
	}
	if cs.close_after_flush {
		w.staged_close(i, active_conns)
		return false
	}
	// Keep-alive: everything answered is flushed (a parked batch returned
	// above), including an empty-response cycle — wait for the next request.
	arm_idle(mut w, mut cs)
	return true
}

// handle_writable resumes a parked batch. Returns false if the connection
// was closed, or the server's side of it (staged_close).
@[direct_array_access]
fn handle_writable(mut w WorkerState, i int, limits core.Limits, active_conns &core.Counter) bool {
	mut cs := w.conns[i]
	if cs.body_drain > 0 {
		// Drain-then-respond gate: never emit a held head-response mid-body.
		return true
	}
	match flush_pending(mut w, mut cs, limits) {
		-1 {
			w.close_conn_at(i, active_conns)
			return false
		}
		0 {
			return true // still parked
		}
		else {}
	}

	if cs.close_after_flush {
		w.staged_close(i, active_conns)
		return false
	}
	// The parked batch drained: back to waiting for the next request.
	arm_idle(mut w, mut cs)
	return true
}

// sweep_timeouts reaps every connection whose deadline passed (w.now). A read
// deadline sends 408 only when part of a request is buffered and the 408 is
// the next response on the wire; an idle wait, a peer that never spoke, or a
// request stuck behind a response still being sent closes silently.
@[direct_array_access]
fn sweep_timeouts(mut w WorkerState, active_conns &core.Counter) {
	now := w.now
	mut i := 0
	for i < w.conns.len {
		cs := w.conns[i]
		if cs.read_deadline > 0 && now > cs.read_deadline {
			// The 408 goes straight to the socket, so it must not land inside or
			// ahead of an earlier response still pending (a parked batch): only
			// with nothing left to write, or — for a streamed body — when every
			// earlier response is out and what is held for the timed-out
			// request itself (its reply, and its interim 100 if still unsent;
			// the 408 replaces both) has not started (the flush is held for
			// the whole drain).
			at_boundary := if cs.body_drain > 0 {
				cs.write_off == cs.drain_off
			} else {
				cs.write_off == cs.write_buf.len
			}
			if (cs.read_buf.len > 0 || cs.body_drain > 0) && at_boundary {
				response.send_status_408_response(cs.fd)
			}
			w.close_conn_at(i, active_conns)
			continue // swap-remove: re-check index i
		}
		if cs.write_deadline > 0 && now > cs.write_deadline {
			w.close_conn_at(i, active_conns)
			continue
		}
		i++
	}
}

// poll_worker is one shared-nothing worker loop: every worker polls the ONE
// shared listener plus its own accepted connections, level-triggered. It ends
// once Server.shutdown() stored -1 in `stop`, which a busy worker looks at
// between two connections (not between two requests that one client
// pipelined); an idle one is woken by stop_fd, the read end of a
// pipe (poll.wake_pipe), readable from then on.
@[direct_array_access; manualfree]
fn poll_worker(mut listener SharedListener, handler core.Handler, make_state fn () voidptr, on_worker_stop core.WorkerStopFn, limits core.Limits, counter &core.Counter, active_conns &core.Counter, stop_fd int, stop &core.Counter) {
	mut state := voidptr(unsafe { nil })
	if make_state != unsafe { nil } {
		state = make_state()
	}
	mut w := WorkerState{}
	idle_ms := limits.idle_ms()
	if idle_ms > 0 {
		w.idle_ns = u64(idle_ms) * 1_000_000
	}
	// sweep_ms > 0 iff any timeout (read, write, idle) is on. With none set
	// there is no sweep, and but for a staged close (close_wait) no clock read
	// and no end to the poll.
	sweep_ms := limits.sweep_interval_ms()
	sweep_on := sweep_ms > 0
	sweep_ns := u64(sweep_ms) * 1_000_000
	for stdatomic.load_i64(&stop.n) >= 0 {
		// Rebuild the pollfd set from connection state — O(nfds), the floor's
		// documented cost (poll(2) itself is O(nfds) anyway). Interest derives
		// from state: write pending ⇒ POLLOUT, everything but a held
		// connection and a closing one whose peer's EOF was read ⇒ POLLIN
		// (POLLERR and POLLHUP are reported whatever the events).
		w.pfds.clear()
		w.pfds << C.vanilla_pollfd{
			fd:     stop_fd
			events: poll.pollin
		}
		if w.accepting {
			w.pfds << C.vanilla_pollfd{
				fd:     listener.fd
				events: poll.pollin
			}
		}
		for cs in w.conns {
			mut ev := if cs.eof || cs.held { i16(0) } else { poll.pollin }
			if cs.write_off < cs.write_buf.len && cs.body_drain == 0 {
				ev |= poll.pollout
			}
			w.pfds << C.vanilla_pollfd{
				fd:     cs.fd
				events: ev
			}
		}
		// With a deadline armed, block only until the next scan is due (at most
		// one interval): a traffic wake just before next_sweep skips the scan,
		// and waiting a full interval after it would make expiry up to two
		// intervals late. w.now is the clock read after the last poll return,
		// an EINTR included (no extra read); rounding up lands the wake at/after
		// next_sweep.
		mut wait_ms := if !(sweep_on && w.parked > 0) {
			-1
		} else if w.now >= w.next_sweep {
			0
		} else {
			int((w.next_sweep - w.now + 999_999) / 1_000_000)
		}
		if w.accept_resume != 0 {
			wait_ms = w.accept_pause_wait(wait_ms)
		}
		if w.closing > 0 {
			wait_ms = w.close_wait(wait_ms)
		}
		num := poll.wait(&w.pfds[0], u64(w.pfds.len), wait_ms)
		if num < 0 {
			if C.errno == C.EINTR {
				// poll(2) is never restarted after a signal handler (whatever
				// SA_RESTART says), so refresh the clock before the retry: the
				// wait above then shrinks to what is left of the interval and
				// reaches 0. A stale w.now would re-issue the full wait on every
				// signal, and a steady stream of them (e.g. GC stop-the-world)
				// would keep the scan from ever running on an idle worker.
				if sweep_on {
					w.now = time.sys_mono_now()
				}
				continue
			}
			C.perror(c'poll')
			break
		}
		if sweep_on {
			w.now = time.sys_mono_now()
		}
		mut idx := 1
		if w.accepting {
			rl := w.pfds[1].revents
			if rl & (poll.pollnval | poll.pollhup | poll.pollerr) != 0
				|| (rl != 0 && listener.owner.is_shut()) {
				// Server.drain() shut the listener down, and Linux flags that on
				// EVERY worker. Not every OS does (macOS: ENOTCONN, and it goes on
				// accepting): a port to one needs its own wake here. Shut with no
				// flag: another server's listener has the number. Stop accepting;
				// drain what's live.
				w.stop_accepting(mut listener)
			} else if rl & poll.pollin != 0 {
				// EAGAIN-tolerant accept burst: every worker may wake for the
				// same connection (shared listener, herd) — whoever accepts
				// first wins, the rest see EAGAIN and move on.
				for {
					client_fd := socket.accept_client(listener.fd)
					if client_fd < 0 {
						// EAGAIN/EWOULDBLOCK or a racing worker won. Out of fds (or
						// socket buffers, or memory) the connection stays in the
						// backlog and the listener readable, so polling it again
						// at once would spin every worker (#256): pause instead.
						err := C.errno
						if socket.accept_starved(err) {
							w.accept_resume = time.sys_mono_now() + u64(socket.accept_pause)
							w.accept_log = socket.note_accept_pause(err, w.accept_log)
						} else if socket.listener_gone(err) {
							// Shut down after this poll returned (Server.drain).
							w.stop_accepting(mut listener)
						}
						break
					}
					if limits.max_connections > 0
						&& stdatomic.load_i64(&active_conns.n) >= i64(limits.max_connections) {
						socket.close_socket(client_fd)
						continue
					}
					socket.set_tcp_nodelay(client_fd)
					mut cs := w.conn_for(client_fd)
					stdatomic.add_i64(&active_conns.n, 1)
					// Birth: the connection waits for its first request from now
					// on. read_timeout_ms bounds that whole first request (not
					// refreshed by its first bytes); with no read timeout, a
					// connection that has sent nothing is idle.
					if limits.read_timeout_ms > 0 {
						cs.read_deadline = w.now + u64(limits.read_timeout_ms) * 1_000_000
						w.parked++
					} else if w.idle_ns != 0 {
						cs.read_deadline = w.now + w.idle_ns
						cs.idle = true
						w.parked++
					}
				}
			}
			idx = 2
		}
		// Serve connections. close_conn_at swap-removes from w.conns, so walk
		// the SNAPSHOT in w.pfds and re-locate each fd (O(n) per event — the
		// floor trades this for zero bookkeeping; conns is dense and small).
		for pi in idx .. w.pfds.len {
			rev := w.pfds[pi].revents
			if rev == 0 {
				continue
			}
			// A handler may take long: shutdown() does not wait for all of them.
			if stdatomic.load_i64(&stop.n) < 0 {
				break
			}
			fd := w.pfds[pi].fd
			mut ci := -1
			for j, cs in w.conns {
				if cs.fd == fd {
					ci = j
					break
				}
			}
			if ci < 0 {
				continue // closed earlier in this batch
			}
			if rev & (poll.pollnval | poll.pollerr) != 0 {
				w.close_conn_at(ci, active_conns)
				continue
			}
			held := w.conns[ci].held
			// Held, a POLLHUP has its send tell that the peer is gone.
			if rev & poll.pollout != 0 || held {
				if !handle_writable(mut w, ci, limits, active_conns) {
					continue
				}
			}
			if held {
				mut cs := w.conns[ci]
				if cs.write_off < cs.write_buf.len {
					continue
				}
				// What held it is out: serve what waited behind it.
				cs.held = false
				serve_readable(handler, mut w, ci, limits, counter, active_conns, state,
					true)
				continue
			}
			// POLLHUP with readable data still pending must be drained (the
			// half-close path in serve_readable handles the EOF); a bare HUP
			// closes there via recv == 0.
			if rev & (poll.pollin | poll.pollhup) != 0 {
				serve_readable(handler, mut w, ci, limits, counter, active_conns, state,
					false)
			}
		}
		// Rate-limited: a busy worker scans its table at most once per
		// interval (a timeout wake always scans). The wait above never sleeps
		// past next_sweep, so consecutive scans are at most one interval
		// (+ the batch) apart and so is expiry lateness.
		if sweep_on && w.parked > 0 && (num == 0 || w.now >= w.next_sweep) {
			w.next_sweep = w.now + sweep_ns
			sweep_timeouts(mut w, active_conns)
		}
		if w.closing > 0 {
			w.end_staged_closes(false, active_conns)
		}
	}
	w.stop_accepting(mut listener)
	w.end_staged_closes(true, active_conns)
	for w.conns.len > 0 {
		w.close_conn_at(w.conns.len - 1, active_conns)
	}
	if on_worker_stop != unsafe { nil } {
		on_worker_stop(state)
	}
	unsafe {
		for cs in w.free_conns {
			cs.read_buf.free()
			cs.write_buf.free()
			free(cs)
		}
		w.free_conns.free()
		w.conns.free()
		w.pfds.free()
	}
}

// run_poll_backend spawns the workers (all sharing the one listener) and
// fires after_server_start, mirroring the other backends' facades. It returns
// once the workers have ended (stop_fd and stop: see poll_worker). The caller
// holds the listener (socket.Listeners.hold); they release it.
// listener_lost(server) ends the server if nobody else did.
@[manualfree]
pub fn run_poll_backend(socket_fd int, listeners &socket.Listeners, handler core.Handler, make_state fn () voidptr, on_worker_stop core.WorkerStopFn, after_server_start core.AfterStartFn, limits core.Limits, inflight []&core.Counter, active_conns &core.Counter, stop_fd int, stop &core.Counter, listener_lost fn (voidptr), server voidptr, mut threads []thread) {
	if socket_fd < 0 {
		eprintln('[poll] invalid listener fd')
		return
	}
	mut listener := &SharedListener{
		fd:        socket_fd
		owner:     unsafe { listeners }
		lost:      listener_lost
		server:    server
		accepting: core.Counter{
			n: threads.len
		}
	}
	mut workers := []thread{cap: threads.len}
	for i in 0 .. threads.len {
		t := spawn poll_worker(mut listener, handler, make_state, on_worker_stop, limits, inflight[i],
			active_conns, stop_fd, stop)
		threads[i] = t
		workers << t
	}
	println('listening (poll backend, portability floor — O(nfds), not a throughput default)')
	if after_server_start != unsafe { nil } {
		after_server_start()
	}
	for t in workers {
		t.wait()
	}
	unsafe {
		workers.free()
		free(listener)
	}
}
