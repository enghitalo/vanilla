// Request serving and the watch/park/resume runtime of the macOS (kqueue)
// backend: the counterpart of backend_epoll/async_linux.c.v, with the request
// semantics of every other backend. Each worker thread runs
// process_kqueue_worker over its own kqueue; the accept thread
// (server_darwin.c.v) registers every connection with one of them.
//
// A connection keeps its state for as long as it is open (KqConn: a read and
// a write buffer, its deadlines), in a table indexed by fd. So a request may
// arrive in pieces, several may arrive at once (pipelining), and a response
// the socket cannot take at once waits for EVFILT_WRITE. The limits are those
// of epoll and poll: 400/413/431, Expect: 100-continue, a large body streamed
// past the buffer, and the read, write and idle timeouts, kept as deadlines
// in memory and enforced by a sweep (no timer in the kernel). With no timeout
// set a worker reads no clock and waits without a timeout.
//
// How the kqueue is used:
//   • a connection's EVFILT_READ is level-triggered and stays registered: the
//     worker reads once per event (a short read means the socket is empty)
//     and never has to read until EAGAIN;
//   • EVFILT_WRITE is always one-shot: the accept-time birth event, a
//     response waiting for room, a handler waiting for its client to read;
//   • a watched fd (event_loop.watch_fd) is one-shot too, and its events
//     carry the watch's generation in udata. That tells them from a
//     connection's (udata nil), and a stale one from the watch that holds
//     the number now;
//   • server push (push_darwin.c.v) adds two kinds of event, told apart by
//     their filter: one EVFILT_USER, the wake of the worker's mailbox, and a
//     one-shot EVFILT_TIMER per subscribed connection that asked for one
//     (wake_after). A worker nobody subscribed on has neither.
// close() takes an fd's filters out of the kqueue, but not the events already
// copied out to the current batch: a connection closed during a batch leaves
// a mark in its table slot until the batch ends (KqWorker.dead).
//
// An HTTPS connection (ServerConfig.tls_config) runs on all of it: what TLS
// adds is in tls_darwin.c.v, behind conn_recv / conn_send.
//
// Not here (see server/README.md):
// park deadlines, clientless watches, and more than one request parked on one
// fd at a time.

module server

import kqueue
import socket
import core
import time
import sync.stdatomic
import tls
import http1_1.request_parser
import http1_1.response

#include <errno.h>
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_recv(__fd int, __buf voidptr, __n u64, __flags int) int
fn C.vanilla_send(__fd int, __buf voidptr, __n u64, __flags int) int
fn C.vanilla_memmove(__dest voidptr, __src voidptr, __n u64) voidptr

// Most events one kevent() call returns to a worker; the rest wait for the
// next call.
const kq_max_events = 1024
// First capacity of a connection's read and write buffers (the epoll and poll
// backends' sizes). A larger request or batch of responses grows them, and a
// closed connection's buffers go to the next one (KqWorker.free_conns).
const kq_read_buf_cap = 8 * 1024
const kq_write_buf_cap = 16 * 1024
// A request whose Content-Length takes it above this is streamed: answered
// from its head while its body is read and dropped (start_body_drain).
const kq_stream_body_above = 1024 * 1024
// First length of the fd-indexed tables (KqWorker.conns, KqWorker.watches);
// they double as needed.
const kq_table_min = 1024
// KqWatch.client_fd when nothing waits on the fd, and when a tombstone does
// (drop_watch).
const kq_watch_free = -1
const kq_watch_orphaned = -2

// KqConn is one connection's state, from its first event to its close. The
// poll backend's PollConn is its twin; awaiting_fd and the three flags after
// eof are the kqueue runtime's own.
@[heap]
struct KqConn {
mut:
	read_buf          []u8
	write_buf         []u8
	write_off         int
	read_deadline     u64 // monotonic ns; >0 while waiting on a request: from accept for the first, from its first byte for a later one, or an idle deadline (see idle)
	write_deadline    u64 // monotonic ns; >0 while a batch is pending
	file_off          i64 // the file region still to send after write_buf (core.queue_file, sendfile_darwin.c.v): where it starts,
	file_remaining    i64 // how many bytes of it are left (0: none),
	file_fd           int = -1 // and the file, which is the handler's: never closed here
	body_drain        i64 // >0 while a streamed large body is being discarded
	drain_off         int // while body_drain > 0: where the streamed request's own held output (its reply, after its interim 100 if that is still unsent) starts in write_buf
	awaiting_fd       int = -1 // the fd this connection's request is parked on (-1: not parked)
	close_after_flush bool
	sent_100          bool
	idle              bool // read_deadline is an idle deadline (nothing of a request has arrived yet): the first byte clears it, expiry closes silently
	eof               bool // the peer's EOF was read, and the connection stays open for what is still owed
	read_off          bool // EVFILT_READ is disabled: after the peer's EOF (it would report that EOF on every wait), or with a full buffer behind a parked request
	write_armed       bool // a one-shot EVFILT_WRITE is registered for this connection
	// The conn-mode seam (takeover_darwin.c.v): nil, HTTP/1.1 serves the
	// connection; set by a handler's core.queue_takeover, every burst goes to
	// this ConnHandler instead, with the caller's per-connection state.
	takeover       core.ConnHandler = unsafe { nil }
	takeover_state voidptr
	// conn_id is the connection's identity (core.EventLoop.conn_id), drawn
	// when this state is given to a connection (conn_for).
	conn_id u64
	// The subscription (push_darwin.c.v): its wake fn (nil: not subscribed)
	// and state, and its wake_after timer: armed or not, and the generation
	// of its last arming or cancel.
	wake_fn    core.WakeFn = unsafe { nil }
	sub_state  voidptr
	wake_gen   u32
	wake_armed bool
	held       bool // an interim 100 Continue waits for the file region to be out (file_first)
	// TLS only (tls_darwin.c.v). tls: how the connection's bytes move
	// (kq_tls_plain for plain HTTP). tls_pend: the length a write that stopped
	// midway must be retried with (kq_tls_send). sess: the Mbed TLS session.
	tls      u8
	tls_pend int
	sess     tls.Session
}

// KqWatch is the watch on one fd (KqWorker.watches[fd]): the request parked on
// it, and how to resume it.
struct KqWatch {
mut:
	client_fd  int = kq_watch_free // the parked connection, kq_watch_free or kq_watch_orphaned
	gen        u64 // the udata its kqueue registration carries
	cont       core.WakeFn = unsafe { nil }
	udata      voidptr     = unsafe { nil }
	writable   bool // waits for EVFILT_WRITE (else EVFILT_READ)
	persistent bool // caller-owned (watch_fd_persistent): never closed here
}

// KqWorker is a worker thread's whole state: its connections, its watches and
// its deadlines. One per thread, so nothing is locked. inflight is this
// worker's in-flight counter (one of Server.inflight), which shutdown()
// drains: it is held while a request or a continuation runs, and by every
// parked connection (park), as on the epoll backend. active is the server's
// connection count (Limits.max_connections).
@[heap]
struct KqWorker {
mut:
	kq         int
	conns      []&KqConn // by fd: nil (none), a live connection, or dead
	free_conns []&KqConn // closed connections' states, buffers kept
	dead       &KqConn = unsafe { nil } // in conns: closed since the current batch was read, so its remaining events are stale
	closed     []int     // the slots holding dead
	watches    []KqWatch // by watched fd; empty until the first watch
	watch_gen  u64
	parked     int // armed deadlines, read + write (gates the sweep)
	idle_ns    u64 // Limits.idle_ms() in ns; 0 = no idle deadlines
	now        u64 // monotonic ns, read once per wake (only when a timeout is set) and reused by every arm and the sweep
	next_sweep u64 // monotonic ns; the sweep is rate-limited to one scan per sweep interval
	req_cap    int // Limits.max_request_bytes, or its default
	limits     Limits
	handler    core.Handler = unsafe { nil }
	state      voidptr // make_state's value for this worker
	inflight   &core.Counter = unsafe { nil }
	active     &core.Counter = unsafe { nil }
	tls_cfg    &tls.Config   = unsafe { nil } // the server's TLS config, nil for plain HTTP: an HTTPS connection starts with its handshake (conn_for)
	// A tombstone's continuation is running (run_orphan): its output goes to
	// scratch, and a request-owned fd it watches (orphan_fd) is closed after it.
	orphan    bool
	orphan_fd int = -1
	scratch   []u8
	// The connection identities this worker hands out (take_conn_id):
	// next_conn_id up to end_conn_id, a block of kq_conn_ids.
	next_conn_id u64
	end_conn_id  u64
	// Subscriptions (push_darwin.c.v): the worker's mailbox, whether its ring
	// is on (posts) and its wake event in the kqueue (mbox_armed), the
	// pending-write bound of a pushed connection, the .shutdown handshake's
	// outcome, and the .closed notifications due at the end of this iteration.
	mbox           &KqMailbox = unsafe { nil }
	posts          bool
	mbox_armed     bool
	push_watermark int
	shutdown_seen  bool
	late_shutdown  []KqLateShutdown
	closed_q       []KqClosedNote
}

// process_kqueue_worker is the worker loop (one per worker thread). Client
// fds (registered by the accept loop) and watched fds share this kqueue.
@[direct_array_access]
fn process_kqueue_worker(kq int, handler core.Handler, make_state fn () voidptr, limits Limits, inflight &core.Counter, active_conns &core.Counter, tls_cfg &tls.Config, mbox voidptr, push_watermark int) {
	mut state := voidptr(unsafe { nil })
	if make_state != unsafe { nil } {
		state = make_state()
	}
	// This worker can hand a connection over to another protocol's state
	// machine (takeover_darwin.c.v): handlers upgrade via core.queue_takeover.
	core.enable_takeover()
	mut w := &KqWorker{
		kq:       kq
		conns:    []&KqConn{len: kq_table_min, init: unsafe { nil }}
		dead:     &KqConn{}
		req_cap:  if limits.max_request_bytes > 0 {
			limits.max_request_bytes
		} else {
			core.default_max_request_bytes
		}
		limits:   limits
		handler:  handler
		state:    state
		inflight: inflight
		active:   active_conns
		tls_cfg:  tls_cfg
	}
	if !w.init_push(mbox, push_watermark) {
		C.perror(c'kevent mailbox')
		exit(1)
	}
	idle_ms := limits.idle_ms()
	if idle_ms > 0 {
		w.idle_ns = u64(idle_ms) * 1_000_000
	}
	// This worker sends file bodies with sendfile(2): handlers may hand one
	// off with core.queue_file (sendfile_darwin.c.v).
	core.enable_sendfile()
	// sweep_ms > 0 iff any timeout (read, write, idle) is on. With none set
	// there are no clock reads, no sweep, and kevent() blocks without a timeout.
	sweep_ms := limits.sweep_interval_ms()
	sweep_on := sweep_ms > 0
	sweep_ns := u64(sweep_ms) * 1_000_000
	mut events := [kq_max_events]C.kevent{}
	for {
		// With a deadline armed, block only until the next scan is due (at most
		// one interval): a traffic wake just before next_sweep skips the scan,
		// and waiting a full interval after it would make expiry up to two
		// intervals late. w.now is the clock read after the last kevent return,
		// an EINTR included (no extra read); rounding up lands the wake at or
		// after next_sweep.
		mut wait_ms := if !(sweep_on && w.parked > 0) {
			-1
		} else if w.now >= w.next_sweep {
			0
		} else {
			int((w.next_sweep - w.now + 999_999) / 1_000_000)
		}
		// Posts (mailbox_darwin.c.v): announce every wait that may block, then
		// look at the ring once more: a post published before the announcement
		// is seen here, one published after it triggers the mailbox's event.
		mut mbox_announced := false
		if w.posts && wait_ms != 0 {
			if w.mbox.announce() {
				wait_ms = 0
			} else {
				mbox_announced = true
			}
		}
		nev := kqueue.wait_kqueue(kq, &events[0], kq_max_events, wait_ms)
		if mbox_announced {
			stdatomic.store_u64(&w.mbox.sleeping, 0)
		}
		if nev < 0 {
			if C.errno == C.EINTR {
				// Refresh the clock before the retry, so the wait above shrinks
				// to what is left of the interval: with a stale w.now a steady
				// stream of signals (the GC's stop-the-world) would re-issue the
				// full wait every time and keep the scan from ever running.
				if sweep_on {
					w.now = time.sys_mono_now()
				}
				continue
			}
			C.perror(c'kevent worker')
			break
		}
		if sweep_on {
			w.now = time.sys_mono_now()
		}
		if w.posts {
			// Posts published so far, delivered between client bursts (one
			// atomic load when there are none).
			w.drain_mailbox()
		}
		for i in 0 .. nev {
			fd := int(events[i].ident)
			failed := events[i].flags & (kqueue.ev_eof | kqueue.ev_error) != 0
			if events[i].udata != unsafe { nil } {
				if events[i].filter <= kqueue.evfilt_timer {
					// A wake_after timer or the mailbox's wake: their idents
					// are not fds (push_darwin.c.v).
					w.on_push_event(events[i].filter, events[i].ident, u64(events[i].udata))
					continue
				}
				// A watched fd is ready: resume the request parked on it.
				w.on_watch_event(fd, u64(events[i].udata), failed)
				continue
			}
			// A connection's own event. No state yet: this is the first the
			// worker hears of it.
			mut cs := if fd < w.conns.len { w.conns[fd] } else { unsafe { &KqConn(nil) } }
			if unsafe { cs == nil } {
				cs = w.conn_for(fd)
			} else if w.is_dead(cs) {
				continue // closed earlier in this batch
			}
			// TLS (tls_darwin.c.v): the handshake comes first, and a session
			// learns of every readable event.
			if cs.tls != kq_tls_plain
				&& !w.tls_on_event(fd, mut cs, events[i].filter == kqueue.evfilt_write) {
				continue
			}
			if events[i].filter == kqueue.evfilt_write {
				w.on_writable(fd, mut cs, failed)
			} else if cs.awaiting_fd >= 0 {
				w.on_readable_parked(fd, mut cs, failed)
			} else if cs.close_after_flush {
				w.discard_while_closing(fd, mut cs)
			} else {
				w.serve(fd, mut cs, failed)
			}
		}
		// Rate-limited: a busy worker scans its table at most once per
		// interval (a timeout wake always scans). The wait above never sleeps
		// past next_sweep, so consecutive scans are at most one interval
		// (+ the batch) apart and so is expiry lateness.
		if sweep_on && w.parked > 0 && (nev == 0 || w.now >= w.next_sweep) {
			w.next_sweep = w.now + sweep_ns
			w.sweep_timeouts()
		}
		// The batch is over: the slots of the connections it closed are free.
		if w.closed.len > 0 {
			for fd in w.closed {
				w.conns[fd] = unsafe { nil }
			}
			w.closed.clear()
		}
		// Subscriptions that ended this iteration, whatever closed them, get
		// their .closed now, before the next wait.
		if w.closed_q.len > 0 {
			w.notify_closed()
		}
	}
}

// conn_for creates the state of a connection the worker sees for the first
// time (its birth), growing the table to hold fd and taking a pooled state
// before allocating one. The connection waits for its first request from now
// on: read_timeout_ms bounds that whole request (its first bytes do not
// refresh it), and with no read timeout a connection that has sent nothing is
// idle. Out of line: only a connection's first event comes here.
@[direct_array_access; noinline]
fn (mut w KqWorker) conn_for(fd int) &KqConn {
	if fd >= w.conns.len {
		mut new_len := w.conns.len
		for new_len <= fd {
			new_len *= 2
		}
		mut grown := []&KqConn{len: new_len, init: unsafe { nil }}
		for i in 0 .. w.conns.len {
			grown[i] = w.conns[i]
		}
		w.conns = grown
	}
	mut cs := if w.free_conns.len > 0 {
		w.free_conns.pop()
	} else {
		&KqConn{
			read_buf:  []u8{len: 0, cap: if w.tls_cfg == unsafe { nil } {
				kq_read_buf_cap
			} else {
				kq_tls_read_buf_cap
			}}
			write_buf: []u8{len: 0, cap: if w.tls_cfg == unsafe { nil } {
				kq_write_buf_cap
			} else {
				kq_tls_write_buf_cap
			}}
		}
	}
	if w.tls_cfg != unsafe { nil } {
		cs.tls = kq_tls_handshake // HTTPS: the handshake comes first
	}
	w.conns[fd] = cs
	cs.conn_id = w.take_conn_id()
	if fd < w.watches.len {
		// The number is a new socket's, so whatever a watch on it was for is
		// closed: a tombstone whose fd the app closed would refuse a watch on
		// this connection's own socket.
		w.watches[fd].client_fd = kq_watch_free
	}
	if w.limits.read_timeout_ms > 0 {
		cs.read_deadline = w.now + u64(w.limits.read_timeout_ms) * 1_000_000
		w.parked++
	} else if w.idle_ns != 0 {
		cs.read_deadline = w.now + w.idle_ns
		cs.idle = true
		w.parked++
	}
	return cs
}

// close_conn closes a connection and recycles its state; every path that
// drops one ends here. In order: the watch it is parked on goes (and its
// in-flight count), its deadlines stop counting, its max_connections slot is
// released, then the fd is closed. The slot is released BEFORE the close:
// once the peer can observe the close its slot is already free, so a client
// that reconnects on EOF is never refused by a count that has not caught up.
// The table slot is marked dead until the batch ends, because the events
// already read for this fd are still to come.
@[direct_array_access]
fn (mut w KqWorker) close_conn(fd int, mut cs KqConn) {
	if cs.awaiting_fd >= 0 {
		w.drop_watch(cs.awaiting_fd, fd)
		w.park(mut cs, -1)
	}
	if cs.read_deadline != 0 {
		w.parked--
	}
	if cs.write_deadline != 0 {
		w.parked--
	}
	if cs.wake_fn != unsafe { nil } {
		// A subscription ends with the connection: its wake fn gets .closed
		// once, at the end of this loop iteration (notify_closed), never
		// inside a close path.
		w.queue_closed(mut cs)
	}
	stdatomic.add_i64(&w.active.n, -1)
	if cs.tls != kq_tls_plain {
		kq_tls_close(mut cs) // before the fd is closed: its close_notify
	}
	socket.close_socket(fd) // takes its filters out of the kqueue
	// Reuse instead of free: every field a fresh KqConn would have is reset
	// here, and the buffers keep their capacity for the next connection.
	unsafe {
		cs.read_buf.len = 0
		cs.write_buf.len = 0
	}
	cs.write_off = 0
	cs.read_deadline = 0
	cs.write_deadline = 0
	cs.file_fd = -1
	cs.file_off = 0
	cs.file_remaining = 0
	cs.held = false
	cs.body_drain = 0
	cs.drain_off = 0
	cs.close_after_flush = false
	cs.sent_100 = false
	cs.idle = false
	cs.eof = false
	cs.read_off = false
	cs.write_armed = false
	cs.takeover = unsafe { nil }
	cs.takeover_state = unsafe { nil }
	w.conns[fd] = w.dead
	w.closed << fd
	w.free_conns << cs
}

// is_dead reports whether a table slot holds the mark of a connection closed
// during the current batch. The addresses are compared: `==` on two
// references compares the structs they point to, and an idle connection's
// state equals the mark's.
@[inline]
fn (w &KqWorker) is_dead(cs &KqConn) bool {
	return unsafe { voidptr(cs) == voidptr(w.dead) }
}

// close_drained closes a closing connection once its last response has been
// handed to the kernel. It first reads and drops what the client sent that
// nothing will serve: closing with unread input makes the kernel answer with a
// reset, which can discard the response's untransmitted tail (RFC 9112 §9.6).
// After the peer's EOF there is nothing left to read.
fn (mut w KqWorker) close_drained(fd int, mut cs KqConn) {
	if !cs.eof {
		for C.vanilla_recv(fd, cs.read_buf.data, u64(cs.read_buf.cap), 0) > 0 {
		}
	}
	w.close_conn(fd, mut cs)
}

// kq_buf_view is a non-owning window on buf: the request a handler is given,
// without the bookkeeping of a V slice (buf[a..b] marks the source buffer on
// every call). The epoll backend's buf_view has the rationale
// (server/backend_epoll/conn_state_linux.c.v).
@[inline]
fn kq_buf_view(buf []u8, start int, length int) []u8 {
	mut v := unsafe { buf }
	unsafe {
		v.data = &u8(buf.data) + start
		v.len = length
		v.cap = length
		v.flags.clear(.managed)
	}
	return v
}

// read_filter enables or disables a connection's EVFILT_READ. It stays
// registered either way: disabled, it reports nothing, and what arrives
// meanwhile is reported once it is enabled again.
fn (mut w KqWorker) read_filter(fd int, mut cs KqConn, on bool) {
	kqueue.change_fd_in_kqueue(w.kq, fd, kqueue.evfilt_read, if on {
		kqueue.ev_enable
	} else {
		kqueue.ev_disable
	}, unsafe { nil })
	cs.read_off = !on
}

// park sets the fd cs waits on (-1: none) and keeps the in-flight count in
// step: one count per parked connection, from the park until it resumes or
// closes, so shutdown() waits for parked requests too. Every write of
// awaiting_fd goes through here; only the transition counts, so a
// continuation that re-parks is not counted twice.
@[inline]
fn (mut w KqWorker) park(mut cs KqConn, ext_fd int) {
	if (cs.awaiting_fd >= 0) != (ext_fd >= 0) {
		stdatomic.add_i64(&w.inflight.n, if ext_fd >= 0 { i64(1) } else { i64(-1) })
	}
	cs.awaiting_fd = ext_fd
}

// update_read_deadline arms the read deadline once while a request is
// mid-read (partial bytes buffered or a body mid-drain). Never refreshed by
// progress: an accept-time or mid-request deadline keeps its total-time
// budget, the same semantics as every other backend. Only a completed request
// ends it (dispatch clears it then), so a pipelined partial behind that
// request is re-armed here with a fresh budget. A parked request has none:
// its wait is its watch's, and what is buffered behind it is not being served.
// A taken-over connection has one only while part of a frame is buffered: it
// goes whenever its buffer is empty (between messages).
@[inline]
fn (mut w KqWorker) update_read_deadline(mut cs KqConn) {
	if cs.awaiting_fd < 0 && (cs.read_buf.len > 0 || cs.body_drain > 0) {
		if w.limits.read_timeout_ms > 0 && cs.read_deadline == 0 {
			cs.read_deadline = w.now + u64(w.limits.read_timeout_ms) * 1_000_000
			w.parked++
		}
	} else if cs.read_deadline != 0 && (cs.awaiting_fd >= 0 || cs.takeover != unsafe { nil }) {
		cs.read_deadline = 0
		w.parked--
	}
}

// begin_close puts the connection in the closing state (close_after_flush):
// what is already appended still goes out, then the connection closes. No
// further request is served, so the buffered leftover goes, and so does a
// read deadline (an idle one too), which would cut the flush short (the write
// deadline bounds it).
@[inline]
fn (mut w KqWorker) begin_close(mut cs KqConn) {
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

// arm_idle starts the keep-alive idle clock at a request boundary: the
// response is fully handed to the kernel (callers only reach it after a full
// flush, or when nothing was owed) and nothing of the next request is
// buffered or mid-drain, so no read deadline governs. An armed deadline is
// never extended (read_deadline != 0). Parked and closing connections never
// get here, and a taken-over one is never idle: its protocol decides how long
// it may stay quiet.
@[inline]
fn (mut w KqWorker) arm_idle(mut cs KqConn) {
	if w.idle_ns != 0 && cs.read_deadline == 0 && cs.read_buf.len == 0 && cs.body_drain == 0
		&& cs.takeover == unsafe { nil } {
		cs.read_deadline = w.now + w.idle_ns
		cs.idle = true
		w.parked++
	}
}

// serve reads what a connection's EVFILT_READ reported, answers every
// complete request (pipelining) and sends the batch (end_burst). `peer_eof`
// is the event's EV_EOF: the peer's FIN follows the bytes in the socket.
//
// One recv() per event in the common case: the filter is level-triggered, so
// a read that does not fill the buffer has emptied the socket, and bytes that
// arrive later raise another event. Reading stops when a request parks: what
// is behind it is served once its continuation is done.
@[direct_array_access]
fn (mut w KqWorker) serve(fd int, mut cs KqConn, peer_eof bool) {
	// In-flight window for the graceful-shutdown drain (per-worker counter, own
	// cache line: uncontended), as on epoll.
	stdatomic.add_i64(&w.inflight.n, 1)
	defer {
		stdatomic.add_i64(&w.inflight.n, -1)
	}
	// A TLS session buffers (tls_darwin.c.v): a short read is not an empty
	// socket, and the socket's EOF is not yet the stream's. Read until the
	// session answers EAGAIN, and take the end of the stream from it.
	plain := cs.tls == kq_tls_plain
	fin := peer_eof && plain
	for {
		// Streamed large body: consume + discard (head already answered).
		if cs.body_drain > 0 {
			want := if cs.body_drain < i64(cs.read_buf.cap) {
				int(cs.body_drain)
			} else {
				cs.read_buf.cap
			}
			dn := conn_recv(mut cs, fd, cs.read_buf.data, want)
			if dn < 0 && (C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK) {
				break
			}
			if dn <= 0 {
				w.close_conn(fd, mut cs)
				return
			}
			cs.body_drain -= dn
			if cs.body_drain == 0 {
				// The streamed request is complete: its 100 was its own, and
				// bytes that follow start the next request's own clock (as after
				// dispatch below).
				cs.sent_100 = false
				if cs.read_deadline != 0 {
					cs.read_deadline = 0
					w.parked--
				}
				continue
			}
			if dn < want && plain {
				if fin {
					// The FIN is next: the body can never complete.
					w.close_conn(fd, mut cs)
					return
				}
				break
			}
			continue
		}
		if cs.takeover != unsafe { nil } && cs.read_buf.len == cs.read_buf.cap
			&& !w.grow_takeover_buf(fd, mut cs) {
			return // a frame larger than a request may be: closed
		}
		if cs.read_buf.len == cs.read_buf.cap {
			target := request_parser.frame_expected_total(cs.read_buf)
			if target > kq_stream_body_above && target <= w.req_cap {
				match w.start_body_drain(fd, mut cs, target) {
					1 { continue } // draining started; keep consuming the body
					2 { w.begin_close(mut cs) }
					else {}
				}

				// head incomplete — fall through to grow

				if cs.close_after_flush {
					break
				}
			}
			if target > cs.read_buf.cap && target <= w.req_cap {
				unsafe { cs.read_buf.grow_cap(target - cs.read_buf.cap) }
			} else {
				unsafe { cs.read_buf.grow_cap(cs.read_buf.cap) }
			}
		}
		spare := cs.read_buf.cap - cs.read_buf.len
		n := conn_recv(mut cs, fd, unsafe { &u8(cs.read_buf.data) + cs.read_buf.len }, spare)
		if n < 0 {
			if C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK {
				break
			}
			w.close_conn(fd, mut cs)
			return
		}
		if n > 0 {
			unsafe {
				cs.read_buf.len += n
			}
			if cs.idle {
				// First byte of the next request: drop the idle deadline;
				// update_read_deadline arms a fresh read deadline if the
				// request is still incomplete.
				cs.idle = false
				cs.read_deadline = 0
				w.parked--
			}
			if !w.dispatch(fd, mut cs) {
				break // closing: nothing behind it is answered
			}
		}
		if n == 0 || (n < spare && fin) {
			// Half-close (EOF). A request that just parked still gets its
			// continuation's response, and a pending response is still owed, on
			// the open write half (RFC 9112 §9.6): they go out, then the close,
			// and a partial request behind them can never complete. With
			// nothing pending, close now. A taken-over connection closes
			// whatever its buffer holds (takeover_eof), once what is already
			// appended is out.
			if cs.takeover != unsafe { nil } {
				if !w.takeover_eof(fd, mut cs) {
					return
				}
				break
			}
			if cs.awaiting_fd >= 0 {
				cs.eof = true
				break
			}
			if cs.body_drain == 0 && (cs.write_buf.len > cs.write_off || cs.file_remaining > 0) {
				w.begin_close(mut cs)
				cs.eof = true
				break
			}
			w.close_conn(fd, mut cs)
			return
		}
		if (n < spare && plain) || cs.awaiting_fd >= 0 {
			break
		}
	}
	// Expect: 100-continue — prompt exactly once per mid-read request.
	if cs.awaiting_fd < 0 && !cs.close_after_flush && cs.body_drain == 0
		&& cs.takeover == unsafe { nil } {
		if cs.read_buf.len == 0 {
			cs.sent_100 = false
		} else if !cs.sent_100 {
			head_len := request_parser.frame_head_len(cs.read_buf)
			if head_len > 0 && request_parser.head_expects_100_continue(cs.read_buf, head_len) {
				// A file region still owed to an earlier response goes out
				// first: the 100 must not land inside its body. Held, the 100
				// comes once the file is out (on_writable).
				if cs.file_remaining > 0 && !w.file_first(fd, mut cs) {
					return
				}
				cs.write_buf << response.status_100_continue_response
				cs.sent_100 = true
			}
		}
	}
	w.end_burst(fd, mut cs)
}

// dispatch answers the complete requests buffered in read_buf
// (drain_requests) and keeps the per-request state in step; a taken-over
// connection's bytes go to its ConnHandler instead (drain_takeover). Returns false
// when the connection is now closing (begin_close): a framing error, a
// .close, a flood, or a request past Limits.max_request_bytes.
@[direct_array_access]
fn (mut w KqWorker) dispatch(fd int, mut cs KqConn) bool {
	if cs.takeover != unsafe { nil } {
		return w.drain_takeover(fd, mut cs)
	}
	buffered := cs.read_buf.len
	if !w.drain_requests(fd, mut cs) {
		w.begin_close(mut cs)
		return false
	}
	if cs.read_buf.len < buffered {
		// A request completed (drain_requests consumed it): what is still
		// buffered is the NEXT request, whose clock starts at its first byte
		// (now; update_read_deadline re-arms it), not at accept or at the
		// completed request's first byte. It gets its own 100 too.
		if cs.read_deadline != 0 {
			cs.read_deadline = 0
			w.parked--
		}
		cs.sent_100 = false
	}
	if cs.takeover != unsafe { nil } {
		// The request just answered handed the connection over: what is
		// buffered behind it is the new protocol's, and its answers follow the
		// switching response in the same batch.
		return w.drain_takeover(fd, mut cs)
	}
	if cs.read_buf.len > w.req_cap {
		// The 413 follows a file region still owed to an earlier response;
		// after a short read of it, only what is there goes out.
		if cs.file_remaining <= 0 || kq_materialise_file(mut cs) {
			cs.write_buf << response.status_413_response
		}
		w.begin_close(mut cs)
		return false
	}
	return true
}

// drain_requests answers every complete buffered request into write_buf, in
// order, until one parks: the requests behind a parked one wait for its
// continuation. Returns false if the connection must close once what was
// appended is out (a framing error, .close, a flood, or a .suspend that armed
// no watch, which nothing would ever resume).
@[direct_array_access]
fn (mut w KqWorker) drain_requests(fd int, mut cs KqConn) bool {
	mut pos := 0
	// ONE EventLoop handle per burst, not per request: only last_watched is
	// reset before each handler call.
	mut event_loop := w.conn_loop(fd, cs)
	mut alive := true
	file_gate(cs)
	for pos < cs.read_buf.len {
		total := request_parser.frame_request_length_lim_idx(kq_buf_view(cs.read_buf,
			pos, cs.read_buf.len - pos), w.limits.max_header_bytes, w.limits.max_body_bytes)
		if total == -1 {
			break // incomplete — wait for more bytes
		}
		// A file region an earlier request queued goes out, as bytes, ahead of
		// anything appended from here on: this request's response, or the
		// error that ends the batch. After a short read, what is there goes
		// out, then the close.
		if cs.file_remaining > 0 && !kq_materialise_file(mut cs) {
			alive = false
			pos = cs.read_buf.len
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
		req := kq_buf_view(cs.read_buf, pos, total)
		event_loop.last_watched = -1
		step := call_handler(w.handler, req, mut cs.write_buf, fd, w.state, mut event_loop)
		pos += total
		armed := event_loop.last_watched
		// A region handed off with core.queue_file follows what the handler
		// appended; a request that suspends has not answered yet.
		kq_take_file(mut cs, step != .suspend)
		w.take_takeover(mut cs, step)
		if !kq_takeover_file(mut cs) {
			alive = false // the upgrade's file came short: send what is there, close
			break
		}
		if step == .suspend {
			if armed >= 0 {
				w.park(mut cs, armed) // the leftover stays buffered for the resume
			} else {
				alive = false
			}
			break
		}
		if armed >= 0 {
			// A watch, but no park (.done/.close after watch_fd): it must not
			// fire later against this request, which is over.
			w.drop_watch(armed, fd)
		}
		if step == .close {
			alive = false
			break
		}
		if cs.takeover != unsafe { nil } {
			// The handler handed the connection over: from here on the bytes
			// are not HTTP. The leftover stays buffered for the takeover drain
			// (dispatch).
			break
		}
		if cs.write_buf.len - cs.write_off > core.max_pending_write_bytes {
			alive = false // peer pipelines without reading responses
			break
		}
	}
	file_gate_end(cs)
	if pos > 0 {
		leftover := cs.read_buf.len - pos
		if leftover > 0 {
			unsafe { C.vanilla_memmove(cs.read_buf.data, &u8(cs.read_buf.data) + pos, u64(leftover)) }
		}
		unsafe {
			cs.read_buf.len = leftover
		}
	}
	return alive
}

// start_body_drain is the streamed large-body path (drain-then-respond),
// mirroring the epoll and poll backends: answer from the complete HEAD, hold
// the response, discard the body as it arrives. Returns 1 drained/started,
// 2 must-close, 0 head incomplete (grow + recv more). A streamed head cannot
// park or hand its connection over: a handler that does not answer .done, or
// that queued a takeover, gets a 400, and its watch goes.
fn (mut w KqWorker) start_body_drain(fd int, mut cs KqConn, total int) int {
	head_len := request_parser.frame_head_len(cs.read_buf)
	if head_len <= 0 || head_len > cs.read_buf.len {
		return 0
	}
	content_length := total - head_len
	// A file region an earlier response still owes goes out, as bytes, ahead
	// of anything appended below (as in drain_requests), which also keeps
	// drain_off the start of this request's own output.
	if cs.file_remaining > 0 && !kq_materialise_file(mut cs) {
		return 2
	}
	if w.limits.max_body_bytes > 0 && content_length > w.limits.max_body_bytes {
		cs.write_buf << response.status_413_response
		return 2
	}
	head := kq_buf_view(cs.read_buf, 0, head_len)
	mut event_loop := core.EventLoop{
		client_fd: fd
		loop_fd:   w.kq
		reactor:   unsafe { voidptr(w) }
		register:  kqueue_async_register
		conn_id:   cs.conn_id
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
	file_gate(cs)
	step := call_handler(w.handler, head, mut cs.write_buf, fd, w.state, mut event_loop)
	file_gate_end(cs)
	// The held reply's body, handed off with core.queue_file: it goes out
	// after the reply, once the body has drained. A rejected head's is dropped.
	kq_take_file(mut cs, step == .done)
	if event_loop.last_watched >= 0 {
		w.drop_watch(event_loop.last_watched, fd)
	}
	// A takeover queued from a streamed head is refused like any step but
	// .done: its body is still to be drained off the socket as HTTP.
	if w.drop_queued_takeover() || step != .done {
		cs.write_buf << response.tiny_bad_request_response
		return 2
	}
	body_in_buf := cs.read_buf.len - head_len
	cs.body_drain = i64(content_length) - i64(body_in_buf)
	if cs.body_drain <= 0 {
		cs.body_drain = 0
		cs.sent_100 = false // the whole body was buffered: complete
	}
	unsafe {
		cs.read_buf.len = 0
	}
	return 1
}

// flush sends buffered response bytes. Returns:
//   1  fully drained
//   0  partial: a one-shot EVFILT_WRITE resumes it (on_writable), and the
//      write deadline is armed once
//  -1  hard error: the caller must close
@[direct_array_access]
fn (mut w KqWorker) flush(fd int, mut cs KqConn) int {
	for cs.write_off < cs.write_buf.len {
		n := conn_send(mut cs, fd, unsafe { &u8(cs.write_buf.data) + cs.write_off }, cs.write_buf.len - cs.write_off)
		if n > 0 {
			cs.write_off += n
			continue
		}
		if n < 0 && (C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK) {
			if !cs.write_armed {
				// One-shot: level-triggered, it would report the socket
				// writable on every wait once the batch is out.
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
		return -1
	}
	if cs.file_remaining > 0 {
		// What the handler appended is out: the file it queued follows.
		sent := w.send_file(fd, mut cs)
		if sent <= 0 {
			return sent
		}
	}
	cs.write_buf.clear()
	cs.write_off = 0
	if cs.write_deadline != 0 {
		cs.write_deadline = 0
		w.parked--
	}
	return 1
}

// end_burst ends a pass over a connection: it sends what the pass appended,
// then closes a closing connection whose last bytes are out, or leaves the
// connection waiting for its next request (arm_idle). A parked connection
// only has what its request appended so far sent. Returns false if the
// connection was closed.
@[direct_array_access]
fn (mut w KqWorker) end_burst(fd int, mut cs KqConn) bool {
	w.update_read_deadline(mut cs)
	mut drained := true
	// Held while a streamed body is still draining.
	if cs.body_drain == 0 && (cs.write_buf.len > cs.write_off || cs.file_remaining > 0) {
		sent := w.flush(fd, mut cs)
		if sent < 0 {
			w.close_conn(fd, mut cs)
			return false
		}
		drained = sent > 0
	}
	if drained && cs.awaiting_fd < 0 {
		if cs.close_after_flush {
			w.close_drained(fd, mut cs)
			return false
		}
		// Keep-alive: everything answered is flushed, including an
		// empty-response cycle. Wait for the next request.
		w.arm_idle(mut cs)
		return true
	}
	// Still open with bytes owed or a request parked. After the peer's EOF
	// EVFILT_READ would report that EOF on every wait: switch it off.
	if cs.eof && !cs.read_off {
		w.read_filter(fd, mut cs, false)
	}
	return true
}

// on_writable is a connection's EVFILT_WRITE event: the accept-time birth
// event (nothing to do once conn_for has made the state), room for a pending
// batch, or the readiness a request parked on its own socket waits for.
@[direct_array_access]
fn (mut w KqWorker) on_writable(fd int, mut cs KqConn, failed bool) {
	cs.write_armed = false // one-shot: it is gone
	if cs.body_drain > 0 {
		// Drain-then-respond gate: never emit a held head-response mid-body.
		return
	}
	if cs.write_off < cs.write_buf.len || cs.file_remaining > 0 {
		sent := w.flush(fd, mut cs)
		if sent < 0 {
			w.close_conn(fd, mut cs)
			return
		}
		if sent == 0 {
			return // still waiting for room
		}
	}
	if cs.held {
		// The file that held the connection is out (file_first): serve what
		// waited behind it, the 100 Continue it owes, as if the client had
		// spoken. No event reports bytes already read.
		cs.held = false
		if !cs.close_after_flush {
			w.serve(fd, mut cs, failed)
			return
		}
	}
	if cs.awaiting_fd >= 0 {
		if cs.awaiting_fd == fd && w.watches[fd].writable {
			w.resume(fd, mut cs, fd, failed)
		}
		return
	}
	if cs.close_after_flush {
		w.close_drained(fd, mut cs)
		return
	}
	// The pending batch drained: back to waiting for the next request.
	w.arm_idle(mut cs)
}

// on_readable_parked is EVFILT_READ on a connection whose request is parked.
// Parked on its own socket's readability, that is what it waits for.
// Otherwise the client sent more, or left: the bytes are kept for when the
// park ends (level-triggered, they would be reported on every wait if they
// stayed in the socket), and nothing is served meanwhile.
//   • the end of the stream with nothing buffered: the client is gone. Close,
//     which ends the watch (a request-owned fd is closed, see drop_watch);
//   • the end of the stream behind buffered bytes: keep them, they are served
//     once the park ends, then the connection closes. A taken-over connection
//     closes at once instead, and the frames before the FIN are dropped
//     unprocessed: a bare FIN is a peer that is gone, whose last frames nobody
//     could answer (the epoll worker's rule, read_while_parked);
//   • a buffer as large as a request may be: the rest waits in the socket
//     until the park ends (resume).
@[direct_array_access]
fn (mut w KqWorker) on_readable_parked(fd int, mut cs KqConn, peer_eof bool) {
	if cs.awaiting_fd == fd && !w.watches[fd].writable {
		w.resume(fd, mut cs, fd, peer_eof)
		return
	}
	for {
		if cs.read_buf.len == cs.read_buf.cap {
			if cs.read_buf.len >= w.req_cap {
				w.read_filter(fd, mut cs, false)
				return
			}
			unsafe { cs.read_buf.grow_cap(cs.read_buf.cap) }
		}
		spare := cs.read_buf.cap - cs.read_buf.len
		n := conn_recv(mut cs, fd, unsafe { &u8(cs.read_buf.data) + cs.read_buf.len }, spare)
		if n < 0 {
			if C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK {
				return
			}
			w.close_conn(fd, mut cs)
			return
		}
		unsafe {
			cs.read_buf.len += n
		}
		if n == spare || (n > 0 && cs.tls != kq_tls_plain) {
			continue // a TLS session is read until it answers EAGAIN or 0
		}
		if n > 0 && !peer_eof {
			return // the socket is empty
		}
		if cs.read_buf.len == 0 || cs.takeover != unsafe { nil } {
			w.close_conn(fd, mut cs)
			return
		}
		cs.eof = true
		w.read_filter(fd, mut cs, false)
		return
	}
}

// discard_while_closing reads and drops what a closing connection receives
// (close_after_flush: its last bytes still going out): nothing more is
// served, and unread bytes would turn the close into a reset that can cut
// those last bytes off. Closes on error, and on EOF once nothing is left to
// send. With bytes owed, a peer that half-closed still reads (RFC 9112 §9.6):
// on_writable sends them, then closes, and meanwhile EVFILT_READ is off.
fn (mut w KqWorker) discard_while_closing(fd int, mut cs KqConn) {
	for {
		n := C.vanilla_recv(fd, cs.read_buf.data, u64(cs.read_buf.cap), 0)
		if n > 0 {
			continue
		}
		if n < 0 && (C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK) {
			return
		}
		if n == 0 && (cs.write_off < cs.write_buf.len || cs.file_remaining > 0) {
			cs.eof = true
			w.read_filter(fd, mut cs, false)
			return
		}
		w.close_conn(fd, mut cs)
		return
	}
}

// kqueue_async_register is installed into EventLoop.register on macOS; it is
// what `event_loop.watch_fd(...)` ultimately calls, on the worker thread. It
// records the watch and registers ext_fd with this worker's kqueue, one-shot:
// the registration is gone once it has reported, so a fd the app keeps (a
// pooled connection) reports nothing between two watches. last_watched stays
// -1 when nothing was armed:
//   • a clientless watch (watch_fd_background): this runtime resumes
//     connections only;
//   • a fd another request is parked on: one request per fd at a time here;
//   • a fd kqueue refuses.
// A watch on the client's own socket uses the connection's own filters.
@[direct_array_access]
fn kqueue_async_register(mut ev core.EventLoop, ext_fd int, interest core.WatchInterest, cont core.WakeFn, udata voidptr) {
	mut w := unsafe { &KqWorker(ev.reactor) }
	client_fd := ev.client_fd
	earlier := ev.last_watched
	ev.last_watched = -1
	if ext_fd < 0 || (client_fd < 0 && !w.orphan) {
		return
	}
	if earlier >= 0 && earlier != ext_fd && !w.orphan {
		// A second watch from one call: the request can park on one fd only,
		// so the earlier watch ends like any watch its request does not wait on.
		w.drop_watch(earlier, client_fd)
	}
	if ext_fd >= w.watches.len {
		mut new_len := if w.watches.len == 0 { kq_table_min } else { w.watches.len }
		for new_len <= ext_fd {
			new_len *= 2
		}
		mut grown := []KqWatch{len: new_len}
		for i in 0 .. w.watches.len {
			grown[i] = w.watches[i]
		}
		w.watches = grown
	}
	writable := interest == .writable
	if ext_fd == client_fd {
		mut cs := w.conns[client_fd]
		if writable {
			if !cs.write_armed {
				if kqueue.change_fd_in_kqueue(w.kq, ext_fd, kqueue.evfilt_write, kqueue.ev_add | kqueue.ev_oneshot,
					unsafe { nil }) < 0 {
					return
				}
				cs.write_armed = true
			}
		} else if cs.eof {
			return // the peer's EOF was read: nothing more will ever arrive
		} else if cs.read_off {
			w.read_filter(ext_fd, mut cs, true)
		}
		w.watches[ext_fd] = KqWatch{
			client_fd: client_fd
			cont:      cont
			udata:     udata
			writable:  writable
		}
		ev.last_watched = ext_fd
		return
	}
	holder := w.watches[ext_fd].client_fd
	if holder != kq_watch_free && holder != client_fd && !(w.orphan && earlier == ext_fd) {
		// The number has a watch whose request has not resumed. If its
		// registration is still in the kqueue the watch is real: refuse this
		// one. If not, the app closed that fd under its watch and ext_fd is a
		// new file under the number: the old watch can never fire. A
		// tombstone's run that watches one fd twice holds the earlier watch
		// itself (`earlier`): the repeat replaces it, as a live request's does.
		held := if w.watches[ext_fd].writable { kqueue.evfilt_write } else { kqueue.evfilt_read }
		if kqueue.change_fd_in_kqueue(w.kq, ext_fd, held, kqueue.ev_enable, unsafe { nil }) == 0 {
			return
		}
	}
	if w.orphan && !ev.persistent {
		// A tombstone's continuation watching a request-owned fd (a backoff
		// timer): its request is gone, so it is never resumed. The fd is
		// closed once the continuation returns (run_orphan).
		if w.orphan_fd >= 0 && w.orphan_fd != ext_fd {
			C.close(w.orphan_fd)
		}
		w.orphan_fd = ext_fd
		w.watches[ext_fd].client_fd = kq_watch_free
		ev.last_watched = ext_fd
		return
	}
	w.watch_gen++
	if kqueue.change_fd_in_kqueue(w.kq, ext_fd, if writable {
		kqueue.evfilt_write
	} else {
		kqueue.evfilt_read
	}, kqueue.ev_add | kqueue.ev_oneshot, unsafe { voidptr(w.watch_gen) }) < 0 {
		// It could not be armed (a bad fd): the watch is absent, not silently
		// dead.
		w.watches[ext_fd].client_fd = kq_watch_free
		return
	}
	w.watches[ext_fd] = KqWatch{
		client_fd:  if w.orphan { kq_watch_orphaned } else { client_fd }
		gen:        w.watch_gen
		cont:       cont
		udata:      udata
		writable:   writable
		persistent: ev.persistent
	}
	ev.last_watched = ext_fd
}

// drop_watch ends the watch `client_fd` holds on ext_fd without resuming its
// request: the connection is closing, or the call that armed the watch did
// not park on it (.done/.close after watch_fd, a second watch).
//   • the client's own socket: only the watch goes; close_conn closes it;
//   • a request-owned fd (watch_fd): closed, which takes it out of the
//     kqueue, so a per-request pipe or timer does not leak;
//   • a caller-owned fd (watch_fd_persistent: a pooled connection): left open
//     and registered, as a tombstone. The reply still due on it is the
//     continuation's to consume, in order, when it arrives (run_orphan).
@[direct_array_access]
fn (mut w KqWorker) drop_watch(ext_fd int, client_fd int) {
	if ext_fd >= w.watches.len || w.watches[ext_fd].client_fd != client_fd {
		return
	}
	if ext_fd != client_fd && w.watches[ext_fd].persistent {
		w.watches[ext_fd].client_fd = kq_watch_orphaned
		return
	}
	w.watches[ext_fd].client_fd = kq_watch_free
	if ext_fd != client_fd {
		C.close(ext_fd)
	}
}

// on_watch_event is a watched fd's event (udata is its watch's generation):
// resume the request parked on it. A stale event changes nothing: its watch
// is over (the connection closed, or the watch was dropped), and the number
// may already be another watch's.
@[direct_array_access]
fn (mut w KqWorker) on_watch_event(ext_fd int, gen u64, ready_err bool) {
	if ext_fd >= w.watches.len || w.watches[ext_fd].gen != gen {
		return
	}
	client_fd := w.watches[ext_fd].client_fd
	if client_fd == kq_watch_orphaned {
		w.run_orphan(ext_fd, ready_err)
		return
	}
	if client_fd < 0 {
		return
	}
	mut cs := w.conns[client_fd]
	if unsafe { cs == nil } || w.is_dead(cs) || cs.awaiting_fd != ext_fd {
		// Armed, but its request parked elsewhere, or not at all.
		w.watches[ext_fd].client_fd = kq_watch_free
		return
	}
	w.resume(client_fd, mut cs, ext_fd, ready_err)
}

// resume runs the continuation of the request parked on ext_fd, now that it
// is ready (or failed: ready_err), and settles its step as epoll does:
//   .done    — the response is complete: the requests buffered behind the
//              park are served, then the batch goes out. On a taken-over
//              connection the socket goes back to its ConnHandler, which
//              gets what was buffered meanwhile;
//   .suspend — it watched again (a multi-step chain, or the next piece of a
//              streamed response): what it appended goes out now, and the
//              request stays parked. With no watch armed nothing would
//              resume it: what was appended goes out, then the close;
//   .close   — what was appended goes out, then the close.
@[direct_array_access]
fn (mut w KqWorker) resume(fd int, mut cs KqConn, ext_fd int, ready_err bool) {
	watch := w.watches[ext_fd]
	w.watches[ext_fd].client_fd = kq_watch_free // one-shot: its registration is gone
	// Resumes count toward the in-flight window too: this hold covers the
	// continuation between the unpark below and its response being sent.
	stdatomic.add_i64(&w.inflight.n, 1)
	defer {
		stdatomic.add_i64(&w.inflight.n, -1)
	}
	w.park(mut cs, -1)
	mut event_loop := w.conn_loop(fd, cs)
	// No file from a continuation: nothing takes the core.queue_file slot
	// after one, so a region it queued would follow the next handler's
	// response, another client's. The gate is closed around the call:
	// queue_file refuses, and the continuation writes its body itself.
	core.set_queue_file_allowed(false)
	step := call_wake(watch.cont, mut cs.write_buf, ext_fd, ready_err, watch.udata, w.state, mut
		event_loop)
	core.set_queue_file_allowed(true)
	armed := event_loop.last_watched
	w.take_takeover(mut cs, step) // an upgrade whose handler parked first
	if step == .suspend && armed >= 0 {
		w.park(mut cs, armed)
		// A parked request that keeps appending to a client that does not
		// read is cut off like a pipelining flood.
		if w.end_burst(fd, mut cs)
			&& cs.write_buf.len - cs.write_off > core.max_pending_write_bytes {
			w.close_conn(fd, mut cs)
		}
		return
	}
	if armed >= 0 {
		w.drop_watch(armed, fd)
	}
	if step != .done {
		w.begin_close(mut cs)
	} else if !w.dispatch(fd, mut cs) {
		// closing
	} else if cs.awaiting_fd < 0 {
		if cs.eof {
			// The peer half-closed while this request was parked: everything
			// it sent is answered now, and nothing more can come.
			w.begin_close(mut cs)
		} else if cs.read_off {
			// A full buffer had EVFILT_READ switched off (on_readable_parked).
			w.read_filter(fd, mut cs, true)
		}
	}
	if cs.tls != kq_tls_plain && cs.awaiting_fd < 0 && !cs.close_after_flush {
		// Reading resumes: what the session took in before the park raises no
		// event (tls_darwin.c.v), so ask it now.
		w.serve(fd, mut cs, false)
		return
	}
	w.end_burst(fd, mut cs)
}

// run_orphan runs a tombstone's continuation: its request parked on a
// caller-owned fd (watch_fd_persistent) and is over, but the reply still due
// on that fd has arrived (or the fd failed) and must be consumed, so the
// connection stays in step for its next request. The run answers no one: it
// is told so (event_loop.orphaned()), what it appends is discarded, and
// event_loop.client_fd is -1. It may watch the fd again (the reply came in
// part), or step to another caller-owned fd, and stays a tombstone there.
// Out of line: tombstones are rare.
@[direct_array_access; noinline]
fn (mut w KqWorker) run_orphan(ext_fd int, ready_err bool) {
	watch := w.watches[ext_fd]
	w.watches[ext_fd].client_fd = kq_watch_free
	unsafe {
		w.scratch.len = 0
	}
	mut event_loop := core.EventLoop{
		loop_fd:  w.kq
		reactor:  unsafe { voidptr(w) }
		register: kqueue_async_register
		reason:   .orphaned
	}
	w.orphan = true
	core.set_queue_file_allowed(false) // no file from a continuation (resume)
	call_wake(watch.cont, mut w.scratch, ext_fd, ready_err, watch.udata, w.state, mut event_loop)
	core.set_queue_file_allowed(true)
	w.orphan = false
	w.drop_queued_takeover() // no connection to hand over
	if w.orphan_fd >= 0 {
		C.close(w.orphan_fd)
		w.orphan_fd = -1
	}
}

// sweep_timeouts reaps every connection whose deadline passed (w.now). A read
// deadline sends 408 only when part of a request is buffered and the 408 is
// the next response on the wire; an idle wait, a peer that never spoke, or a
// request stuck behind a response still being sent closes silently, and so
// does a taken-over connection stalled mid-frame (it no longer speaks HTTP). A parked
// request has no read deadline (update_read_deadline); the write deadline of
// what it already appended still applies, and closing ends its watch.
@[direct_array_access]
fn (mut w KqWorker) sweep_timeouts() {
	now := w.now
	for fd in 0 .. w.conns.len {
		mut cs := w.conns[fd]
		if unsafe { cs == nil } || w.is_dead(cs) {
			continue
		}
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
				cs.write_off == cs.write_buf.len && cs.file_remaining == 0
			}
			// Over TLS the close is silent too: the 408 would go out as
			// plaintext, outside the session.
			if cs.takeover == unsafe { nil } && (cs.read_buf.len > 0 || cs.body_drain > 0)
				&& at_boundary && cs.tls == kq_tls_plain {
				response.send_status_408_response(fd)
			}
			w.close_conn(fd, mut cs)
		} else if cs.write_deadline > 0 && now > cs.write_deadline {
			w.close_conn(fd, mut cs)
		}
	}
}
