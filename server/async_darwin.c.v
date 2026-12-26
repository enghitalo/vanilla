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
//   • a watched fd (event_loop.watch_fd) reports once too, but stays
//     registered, disabled (EV_DISPATCH: watch_queue_darwin.c.v says why). Its
//     events carry the watch's generation in udata. That tells them from a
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
// Park deadlines are in park_deadline_darwin.c.v, clientless watches in
// background_watch_darwin.c.v, and what happens when several requests park on
// one fd in watch_queue_darwin.c.v.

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
fn C.shutdown(sockfd int, how int) int

// Most events one kevent() call returns to a worker; the rest wait for the
// next call.
const kq_max_events = 1024
// First capacity of a connection's read and write buffers (the epoll and poll
// backends' sizes). A larger request or batch of responses grows them, and a
// closed connection's buffers go to the next one (KqWorker.free_conns).
const kq_read_buf_cap = 8 * 1024
const kq_write_buf_cap = 16 * 1024
// The largest buffers a closed connection leaves to the pool (close_conn); a
// larger one is freed, and the state gets one of the first capacity. Kept, the
// next connection on that state would carry it for its life, and the pool for the
// life of the process (vanilla#296). To make one again is what a short connection
// pays for, so most requests fit in what stays. A read buffer grows up to
// Limits.max_request_bytes. A write buffer has no ceiling of its own: it holds
// whatever a handler appended, and a file region of any size once a request is
// pipelined behind it, or 8 MiB of one at a takeover (kq_materialise_file).
const kq_read_buf_keep = 64 * 1024
const kq_write_buf_keep = 1024 * 1024
// A request whose Content-Length takes it above this is streamed: answered
// from its head while its body is read and dropped (start_body_drain).
const kq_stream_body_above = 1024 * 1024
// How much one event may drop of what a closing connection's client sends
// (kq_discard): one that never stops sending gets no more of the worker than
// another. EVFILT_READ reports the rest again.
const kq_discard_most = 64 * 1024
// The same right before the fd is closed: no event follows, and what is left unread
// makes a reset. A socket holds no more, unless kern.ipc.maxsockbuf was raised.
const kq_discard_last = 8 * 1024 * 1024
// First length of the fd-indexed tables (KqWorker.conns, KqWorker.watches);
// they double as needed.
const kq_table_min = 1024
// KqWatch.client_fd when nothing waits on the fd, when a tombstone does
// (drop_watch), and when a clientless watch does (run_background).
// kq_watch_orphaned is also the client_fd of a tombstone run's EventLoop,
// which tells its watches from a clientless one's (-1). kq_watch_wait and
// kq_watch_dead_wait: a wait of watch_fd_stream (stream_watch_darwin.c.v), open
// or not any more. None is a connection's number, so whoever looks up a parked
// request's place by its number never finds one of these.
const kq_watch_free = -1
const kq_watch_orphaned = -2
const kq_watch_background = -3
const kq_watch_wait = -4
const kq_watch_dead_wait = -5

// KqConn is one connection's state, from its first event to its close. The
// poll backend's PollConn is its twin; awaiting_fd and the three flags after
// eof are the kqueue runtime's own.
@[heap]
struct KqConn {
mut:
	read_buf          []u8
	read_at           int // on a taken-over connection that is parked: where the bytes its ConnHandler has not consumed yet start in read_buf (drain_takeover); 0 otherwise
	write_buf         []u8
	write_off         int
	http_end          int // where in write_buf what came before the current owner's bytes ends (kq_pending_own). On a taken-over connection: what HTTP/1.1 appended, the upgrade response's file region included (take_takeover, kq_takeover_file). With a parked request: the responses before its own (drain_requests). 0: neither, or the buffer drained since
	read_deadline     u64 // monotonic ns; >0 while waiting on a request: from accept for the first, from its first byte for a later one, or an idle deadline (see idle)
	write_deadline    u64 // monotonic ns; >0 while a batch is pending
	file_off          i64 // the file region still to send after write_buf (core.queue_file, sendfile_darwin.c.v): where it starts,
	file_remaining    i64 // how many bytes of it are left (0: none),
	file_fd           int = -1 // and the file, which is the handler's: never closed here
	body_drain        i64 // >0 while a streamed large body is being discarded
	drain_off         int // while body_drain > 0: where the streamed request's own held output (its reply, after its interim 100 if that is still unsent) starts in write_buf
	awaiting_fd       int = -1 // the fd this connection's request is parked on (-1: not parked)
	park_timer        int = -1 // while parked with a deadline, or fin_sent: its slot in KqWorker.timers (park_deadline_darwin.c.v)
	close_after_flush bool
	fin_sent          bool // everything is out and the write side is shut down: open until the client's end, or the timer (close_drained)
	sent_100          bool
	idle              bool // read_deadline is an idle deadline (nothing of a request has arrived yet): the first byte clears it, expiry closes silently
	eof               bool // the peer's EOF was read, and the connection stays open for what is still owed
	read_off          bool // EVFILT_READ is disabled: after the peer's EOF (it would report that EOF on every wait), or with a full buffer behind a parked request (on a taken-over connection it reports arrivals only, read_arrivals, until a FIN comes that must wait for its parts)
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
	// drain_waits: its wake fn answered .shutdown with .suspend, so it holds a
	// count of the worker's in-flight counter until its last bytes are out and it
	// closes (deliver_wake, close_drained).
	drain_waits bool
	// flush_asked: its wake fn is due .flushed once nothing waits to go out
	// (kq_wake_on_flush_conn). flush_queued: it has its note in flush_q, one at
	// most.
	flush_asked  bool
	flush_queued bool
	// Its open watch_fd_stream waits (stream_watch_darwin.c.v), in no order. The
	// buffer stays with the state for its next connection.
	streams []KqWait
	// One of them was on a fd the app closed: the connection closes at the end
	// of this loop iteration (strand_wait).
	stranded bool
	held     bool // what the client sent waits for what it is owed to be out (out_first)
	// TLS only (tls_darwin.c.v). tls: how the connection's bytes move
	// (kq_tls_plain for plain HTTP, and once the session has ended). tls_pend: the
	// length a write that stopped midway must be retried with (kq_tls_send). sess:
	// the Mbed TLS session.
	tls      u8
	tls_pend int
	sess     tls.Session
}

// KqWatch is the watch on one fd (KqWorker.watches[fd]): the request parked on
// it, and how to resume it. With several parked on the fd these fields are
// the first one's, the head of the line, and queue holds the others in order
// (watch_queue_darwin.c.v); gen, filter, persistent and armed are the fd's.
struct KqWatch {
	KqSlot
mut:
	gen        u64      // the udata its kqueue registration carries
	filter     i16      // the filter that registration is for: once armed, what the head waits for
	persistent bool     // caller-owned (watch_fd_persistent): never closed here
	armed      bool     // registration `gen` is enabled in the kqueue, or its event not served yet
	queue      []KqSlot // who waits behind the head; empty for the usual one waiter per fd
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
	kq          int
	conns       []&KqConn // by fd: nil (none), a live connection, or dead
	free_conns  []&KqConn // closed connections' states, buffers kept
	dead        &KqConn = unsafe { nil } // in conns: closed since the current batch was read, so its remaining events are stale
	closed      []int     // the slots holding dead
	watches     []KqWatch // by watched fd; empty until the first watch
	watch_gen   u64
	parked      int // armed deadlines, read + write (gates the sweep)
	idle_ns     u64 // Limits.idle_ms() in ns; 0 = no idle deadlines
	now         u64 // monotonic ns, read once per wake (only when a timeout is set) and reused by every arm and the sweep
	next_sweep  u64 // monotonic ns; the sweep is rate-limited to one scan per sweep interval
	req_cap     int // Limits.max_request_bytes, or its default
	limits      Limits
	handler     core.Handler = unsafe { nil }
	state       voidptr // make_state's value for this worker
	inflight    &core.Counter = unsafe { nil }
	active      &core.Counter = unsafe { nil }
	life        &core.Counter = unsafe { nil } // Server.life: life_ending once shutdown() stopped the workers
	listen_port int    // where the server listens (is_unseen)
	listen_path string // or its unix socket
	tls_cfg     &tls.Config = unsafe { nil } // the server's TLS config, nil for plain HTTP: an HTTPS connection starts with its handshake (conn_for)
	// A continuation that answers no one (a tombstone's, run_orphan; a
	// clientless watch's, run_background) appends to scratch. A request-owned
	// fd that a tombstone's watches (orphan_fd) is closed after its run.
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
	flush_q        []KqFlushNote // connections to look at for .flushed (notify_flushed), reused as closed_q is
	// Several waiters on one fd (watch_queue_darwin.c.v). run_src is the fd
	// whose head's continuation is running (resume, run_orphan,
	// run_background), -1 once that head gave the fd up (gave_up): a watch on
	// it from a run with no client is the head's own, and one from another
	// caller may be on a new file under the number. orphan_step is the other
	// caller-owned fd a tombstone's run last stepped to. drain_fd is the fd whose
	// waiters on_watch_event is running.
	run_src     int = -1
	orphan_step int = -1
	// The running tombstone's last watch was refused and no watch of the run
	// stands: it tried to step away, which is not "it waits on" (run_orphan).
	orphan_refused bool
	// The request whose continuation is running made a watch, armed or
	// refused: one that suspends with none armed tried to step away, which
	// is not "it watched nothing" (resume, stays_head).
	watch_tried bool
	drain_fd    int = -1
	// Park deadlines (park_deadline_darwin.c.v). timers is the heap of the
	// armed ones; park_ns is Limits.park_timeout_ms in ns (0 = none). park_fd
	// and park_ms are the connection and the deadline (EventLoop.timeout_ms) of
	// the watch last armed for a request, which park reads when that request
	// parks. timing_out tells resume that the park's deadline passed
	// (on_park_timeout), not that its fd is ready.
	timers     []KqTimer
	park_ns    u64
	park_fd    int = -1
	park_ms    int
	timing_out bool
	// The wait of watch_fd_stream whose continuation runs now
	// (stream_watch_darwin.c.v): what a registration may do with its payload
	// (kq_run_none: none runs), whether a tombstone's registered again, its fd,
	// and its payload.
	wait_run   u8
	wait_again bool
	wait_fd    int = -1
	wait_key   voidptr
}

// process_kqueue_worker is the worker loop (one per worker thread). Client
// fds (registered by the accept loop) and watched fds share this kqueue. Returns
// once the server has stopped (stop_darwin.c.v).
@[direct_array_access]
fn process_kqueue_worker(kq int, handler core.Handler, make_state fn () voidptr, on_worker_start core.WorkerStartFn, limits Limits, inflight &core.Counter, active_conns &core.Counter, tls_cfg &tls.Config, mbox voidptr, push_watermark int, on_worker_stop core.WorkerStopFn, listen_port int, listen_path string, life &core.Counter) {
	mut state := voidptr(unsafe { nil })
	if make_state != unsafe { nil } {
		state = make_state()
	}
	// This worker can hand a connection over to another protocol's state
	// machine (takeover_darwin.c.v): handlers upgrade via core.queue_takeover.
	core.enable_takeover()
	mut w := &KqWorker{
		kq:          kq
		conns:       []&KqConn{len: kq_table_min, init: unsafe { nil }}
		dead:        &KqConn{}
		req_cap:     if limits.max_request_bytes > 0 {
			limits.max_request_bytes
		} else {
			core.default_max_request_bytes
		}
		limits:      limits
		handler:     handler
		state:       state
		inflight:    inflight
		active:      active_conns
		tls_cfg:     tls_cfg
		life:        life
		listen_port: listen_port
		listen_path: listen_path
	}
	if !w.init_push(mbox, push_watermark) {
		C.perror(c'kevent mailbox')
		exit(1)
	}
	idle_ms := limits.idle_ms()
	if idle_ms > 0 {
		w.idle_ns = u64(idle_ms) * 1_000_000
	}
	if limits.park_timeout_ms > 0 {
		w.park_ns = u64(limits.park_timeout_ms) * 1_000_000
	}
	// Clientless background watches (ServerConfig.on_worker_start), armed on
	// this worker's kqueue once, before it serves: background_watch_darwin.c.v.
	if on_worker_start != unsafe { nil } {
		w.start_background(on_worker_start)
	}
	// This worker sends file bodies with sendfile(2): handlers may hand one
	// off with core.queue_file (sendfile_darwin.c.v). Enabled after
	// on_worker_start, which is no handler call: queue_file answers false there.
	core.enable_sendfile()
	// sweep_ms > 0 iff any timeout (read, write, idle) is on. With none set
	// there are no clock reads, no sweep, and kevent() blocks without a timeout.
	sweep_ms := limits.sweep_interval_ms()
	sweep_on := sweep_ms > 0
	sweep_ns := u64(sweep_ms) * 1_000_000
	mut events := [kq_max_events]C.kevent{}
	for stdatomic.load_i64(&life.n) != life_ending {
		// With a deadline armed, block only until the next scan is due (at most
		// one interval): a traffic wake just before next_sweep skips the scan,
		// and waiting a full interval after it would make expiry up to two
		// intervals late. w.now is the clock read after the last kevent return,
		// an EINTR included (no extra read); rounding up lands the wake at or
		// after next_sweep.
		mut wait_ms := if w.flush_q.len > 0 {
			0 // a connection asked again to be told when all it wrote is out (notify_flushed)
		} else if !(sweep_on && w.parked > 0) {
			-1
		} else if w.now >= w.next_sweep {
			0
		} else {
			int((w.next_sweep - w.now + 999_999) / 1_000_000)
		}
		if w.timers.len > 0 && wait_ms != 0 {
			// A park deadline is armed: block no longer than until the earliest
			// is due (park_deadline_darwin.c.v).
			park_ms := w.park_wait_ms()
			if wait_ms < 0 || park_ms < wait_ms {
				wait_ms = park_ms
			}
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
		// The batch clock: one read per wake, while a Limits timeout or a park
		// deadline is armed. A deadline armed in this batch reads the clock
		// itself (arm_park_timer), so with none armed here none can be due
		// after it.
		parks_due := w.timers.len > 0
		if sweep_on || parks_due {
			w.now = time.sys_mono_now()
		}
		if w.posts {
			// Posts published so far, delivered between client bursts (one
			// atomic load when there are none).
			w.drain_mailbox()
		}
		for i in 0 .. nev {
			// A handler may take long: shutdown() does not wait for a whole batch.
			if stdatomic.load_i64(&life.n) == life_ending {
				break
			}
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
			} else if !cs.held { // held earlier in this batch: what came waits in the socket
				w.serve(fd, mut cs, failed)
			}
		}
		// Parks whose deadline passed (as of the batch clock) get their
		// continuation, with the timeout reason.
		if parks_due && w.timers.len > 0 && w.timers[0].at <= w.now {
			w.fire_timers()
		}
		// Rate-limited: a busy worker scans its table at most once per
		// interval (a timeout wake always scans). The wait above never sleeps
		// past next_sweep, so consecutive scans are at most one interval
		// (+ the batch) apart and so is expiry lateness.
		if sweep_on && w.parked > 0 && ((nev == 0 && w.flush_q.len == 0) || w.now >= w.next_sweep) {
			w.next_sweep = w.now + sweep_ns
			w.sweep_timeouts()
		}
		// Connections that asked to be told when all they wrote is out.
		if w.flush_q.len > 0 {
			w.notify_flushed()
		}
		// The batch is over: the slots of the connections it closed are free.
		if w.closed.len > 0 {
			w.free_closed()
		}
		// Subscriptions that ended this iteration, whatever closed them, get
		// their .closed now, before the next wait.
		if w.closed_q.len > 0 {
			w.notify_closed()
			if w.closed.len > 0 {
				w.free_closed() // it closes a connection whose wait can never end
			}
		}
	}
	w.stop()
	if on_worker_stop != unsafe { nil } {
		on_worker_stop(state)
	}
}

// free_closed frees the slots of the connections closed since the batch was
// read: none of its events is still to come.
@[direct_array_access]
fn (mut w KqWorker) free_closed() {
	for fd in w.closed {
		w.conns[fd] = unsafe { nil }
	}
	w.closed.clear()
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
			read_buf:  kq_conn_buf(w.read_buf_cap())
			write_buf: kq_conn_buf(w.write_buf_cap())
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
		// this connection's own socket, and a request parked there would wait
		// for ever.
		if w.watches[fd].client_fd != kq_watch_free {
			w.retire_stale(fd)
		}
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
	if cs.streams.len > 0 {
		w.end_waits(fd, mut cs) // their last calls come before .closed
	}
	if cs.park_timer >= 0 {
		w.cancel_park_timer(mut cs) // of its staged close
	}
	cs.stranded = false
	w.end_drain_wait(mut cs)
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
	// here, and the buffers keep their capacity for the next connection, up to
	// kq_read_buf_keep and kq_write_buf_keep.
	unsafe {
		cs.read_buf.len = 0
		cs.write_buf.len = 0
	}
	cs.read_at = 0
	kq_trim_buf(mut cs.read_buf, kq_read_buf_keep, w.read_buf_cap())
	kq_trim_buf(mut cs.write_buf, kq_write_buf_keep, w.write_buf_cap())
	cs.write_off = 0
	cs.http_end = 0
	cs.read_deadline = 0
	cs.write_deadline = 0
	cs.file_fd = -1
	cs.file_off = 0
	cs.file_remaining = 0
	cs.held = false
	cs.body_drain = 0
	cs.drain_off = 0
	cs.close_after_flush = false
	cs.fin_sent = false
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

// read_buf_cap and write_buf_cap are the first capacity of a connection's
// buffers.
@[inline]
fn (w &KqWorker) read_buf_cap() int {
	return if w.tls_cfg == unsafe { nil } { kq_read_buf_cap } else { kq_tls_read_buf_cap }
}

@[inline]
fn (w &KqWorker) write_buf_cap() int {
	return if w.tls_cfg == unsafe { nil } { kq_write_buf_cap } else { kq_tls_write_buf_cap }
}

// kq_trim_buf replaces a buffer whose capacity grew past `keep` with an
// empty one of capacity `fresh`, and frees the old one.
@[inline]
fn kq_trim_buf(mut buf []u8, keep int, fresh int) {
	if buf.cap > keep {
		unsafe { buf.free() }
		buf = kq_conn_buf(fresh)
	}
}

// kq_conn_buf is an empty buffer of a connection. As it grows it frees the block
// it had (.noslices), which V otherwise leaves to the garbage collector: without
// one, each connection that outgrows a trimmed buffer would leak that block.
@[inline]
fn kq_conn_buf(size int) []u8 {
	mut buf := []u8{len: 0, cap: size}
	$if !gcboehm ? {
		unsafe { buf.flags.set(.noslices) }
	}
	return buf
}

// is_dead reports whether a table slot holds the mark of a connection closed
// during the current batch. The addresses are compared: `==` on two
// references compares the structs they point to, and an idle connection's
// state equals the mark's.
@[inline]
fn (w &KqWorker) is_dead(cs &KqConn) bool {
	return unsafe { voidptr(cs) == voidptr(w.dead) }
}

// close_drained ends a closing connection once its last response has been handed
// to the kernel. A close() with unread input, or input that comes after it, makes
// the kernel answer with a reset, which takes the part of the response that the
// client has not read. So the close is staged (RFC 9112 section 9.6, vanilla#272):
// only the write side ends here, and what still comes is read and dropped until
// the client's end (discard_while_closing), for core.staged_close_ms at most
// (fire_timers). Nothing is in progress any more, and nothing extends that time.
// After the client's end nothing can follow: closed at once.
// Over TLS the session ends here: its close_notify goes out before the FIN, unless
// the socket has no room left for it (kq_tls_close), and what comes after is
// ciphertext that nobody reads. So the connection waits as a plain one, without the
// session's memory.
@[noinline]
fn (mut w KqWorker) close_drained(fd int, mut cs KqConn) {
	if cs.fin_sent {
		return // a late EVFILT_WRITE
	}
	if cs.eof || kq_discard(fd, mut cs, kq_discard_most) <= 0 {
		w.close_conn(fd, mut cs)
		return
	}
	if cs.tls != kq_tls_plain {
		kq_tls_close(mut cs)
	}
	if C.shutdown(fd, C.SHUT_WR) != 0 {
		w.close_conn(fd, mut cs)
		return
	}
	cs.fin_sent = true
	w.push_timer(KqTimer{
		at: time.sys_mono_now() + u64(core.staged_close_ms) * 1_000_000
		fd: fd
	})
	w.end_drain_wait(mut cs)
	if cs.read_off {
		w.read_filter(fd, mut cs, true) // a full buffer behind a park had it off
	}
	// The response is out: what it made the buffers grow to is not kept meanwhile,
	// not even what the pool may keep (close_conn).
	kq_trim_buf(mut cs.read_buf, w.read_buf_cap(), w.read_buf_cap())
	kq_trim_buf(mut cs.write_buf, w.write_buf_cap(), w.write_buf_cap())
}

// end_drain_wait gives back the in-flight count of a connection whose wake fn has
// Server.drain() wait for it (KqConn.drain_waits).
@[inline]
fn (mut w KqWorker) end_drain_wait(mut cs KqConn) {
	if cs.drain_waits {
		cs.drain_waits = false
		stdatomic.add_i64(&w.inflight.n, -1)
	}
}

// kq_discard reads and drops what a closing connection has received, up to `most`
// bytes. Returns 1 while more may come, 0 at the client's end, -1 on an error.
fn kq_discard(fd int, mut cs KqConn, most int) int {
	mut dropped := 0
	for dropped < most {
		n := C.vanilla_recv(fd, cs.read_buf.data, u64(int_min(cs.read_buf.cap, most - dropped)),
			0)
		if n <= 0 {
			return if n == 0 {
				0
			} else if C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK {
				1
			} else {
				-1
			}
		}
		dropped += n
	}
	return 1
}

// kq_buf_view is a non-owning window on buf: the request a handler is given,
// without the bookkeeping of a V slice (buf[a..b] marks the source buffer on
// every call). The epoll backend's buf_view has the rationale
// (server/backend_epoll/conn_state_linux.c.v). It does not own the block, so an
// append to a copy of it must not free that (.noslices).
@[inline]
fn kq_buf_view(buf []u8, start int, length int) []u8 {
	mut v := unsafe { buf }
	unsafe {
		v.data = &u8(buf.data) + start
		v.len = length
		v.cap = length
		v.flags.clear(.managed | .noslices)
	}
	return v
}

// read_filter enables or disables a connection's EVFILT_READ. It stays
// registered either way: disabled, it reports nothing, and what arrives
// meanwhile is reported once it is enabled again. On a taken-over connection it
// may be read_arrivals' registration, which is replaced.
fn (mut w KqWorker) read_filter(fd int, mut cs KqConn, on bool) {
	if on && cs.takeover != unsafe { nil } {
		kqueue.change_fd_in_kqueue(w.kq, fd, kqueue.evfilt_read, kqueue.ev_delete, unsafe { nil })
		kqueue.change_fd_in_kqueue(w.kq, fd, kqueue.evfilt_read, kqueue.ev_add, unsafe { nil })
		cs.read_off = false
		return
	}
	kqueue.change_fd_in_kqueue(w.kq, fd, kqueue.evfilt_read, if on {
		kqueue.ev_enable
	} else {
		kqueue.ev_disable
	}, unsafe { nil })
	cs.read_off = !on
}

// read_arrivals has EVFILT_READ report each arrival once (EV_CLEAR), not what is
// unread on every wait: for a taken-over connection that is parked with a full
// buffer. There is no room for more, but the end of the stream must still be seen.
// A new registration: EV_ADD does not make the one that is there an EV_CLEAR one.
fn (mut w KqWorker) read_arrivals(fd int, mut cs KqConn) {
	if cs.read_off {
		return // it does
	}
	kqueue.change_fd_in_kqueue(w.kq, fd, kqueue.evfilt_read, kqueue.ev_delete, unsafe { nil })
	kqueue.change_fd_in_kqueue(w.kq, fd, kqueue.evfilt_read, kqueue.ev_add | kqueue.ev_clear,
		unsafe { nil })
	cs.read_off = true
}

// park sets the fd cs waits on (-1: none) and keeps the in-flight count in
// step: one count per parked connection, from the park until it resumes or
// closes, so shutdown() waits for parked requests too. Every write of
// awaiting_fd goes through here; only the transition counts, so a
// continuation that re-parks is not counted twice. A park takes the deadline
// its watch asked for (watch_fd_deadline, or Limits.park_timeout_ms), and
// the end of a park cancels it: with neither set, two tests of fields that
// never change.
@[inline]
fn (mut w KqWorker) park(mut cs KqConn, ext_fd int) {
	if (cs.awaiting_fd >= 0) != (ext_fd >= 0) {
		stdatomic.add_i64(&w.inflight.n, if ext_fd >= 0 { i64(1) } else { i64(-1) })
	}
	cs.awaiting_fd = ext_fd
	if ext_fd < 0 {
		if cs.park_timer >= 0 {
			w.cancel_park_timer(mut cs)
		}
	} else if w.park_ms != 0 || w.park_ns != 0 {
		w.arm_park_timer(mut cs)
	}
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
// deadline bounds it). Its watch_fd_stream waits end: nothing may follow what
// is appended.
@[inline]
fn (mut w KqWorker) begin_close(fd int, mut cs KqConn) {
	if cs.streams.len > 0 {
		w.end_waits(fd, mut cs)
	}
	unsafe {
		cs.read_buf.len = 0
	}
	cs.read_at = 0
	if cs.read_deadline != 0 {
		cs.read_deadline = 0
		cs.idle = false
		w.parked--
	}
	cs.close_after_flush = true
}

// cut_upload ends a connection whose client ended its side in the middle of a
// streamed body. That request cannot complete: its held answer is dropped, with
// the file region it may have handed off (an earlier one was out before the upload
// was answered, start_body_drain). The answers before it are still owed (RFC 9112
// section 9.6). Returns false when they are out: nothing is left to wait for.
@[noinline]
fn (mut w KqWorker) cut_upload(fd int, mut cs KqConn) bool {
	if cs.write_off >= cs.drain_off {
		return false
	}
	unsafe {
		cs.write_buf.len = cs.drain_off
	}
	cs.file_fd = -1
	cs.file_remaining = 0
	cs.body_drain = 0
	w.begin_close(fd, mut cs)
	cs.eof = true
	return true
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
			if dn == 0 && w.cut_upload(fd, mut cs) {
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
			if dn < want && plain && !fin {
				break // the socket is empty
			}
			continue // or the FIN is next, and is read as 0 above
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
					2 { w.begin_close(fd, mut cs) }
					3 { return } // held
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
				if cs.held {
					// on_writable serves the rest. A FIN that came with it must not
					// close the connection if that parks (end_burst).
					cs.eof = n < spare && fin
					return
				}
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
				w.begin_close(fd, mut cs)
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
				if cs.file_remaining > 0 {
					out := w.out_first(fd, mut cs)
					if out < 0 {
						w.close_conn(fd, mut cs)
					}
					if out <= 0 {
						return
					}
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
// when nothing more is served now: the connection is closing (begin_close), for a
// framing error, a .close, or a request past Limits.max_request_bytes;
// or it is held (out_first).
@[direct_array_access]
fn (mut w KqWorker) dispatch(fd int, mut cs KqConn) bool {
	if cs.takeover != unsafe { nil } {
		return w.drain_takeover(fd, mut cs)
	}
	buffered := cs.read_buf.len
	if !w.drain_requests(fd, mut cs) {
		if !cs.held {
			w.begin_close(fd, mut cs)
		}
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
		// The 413 follows a file region still owed to an earlier response.
		out := if cs.file_remaining > 0 { w.file_ahead(fd, mut cs) } else { 1 }
		if out == 0 {
			return false // held
		}
		if out > 0 {
			cs.write_buf << response.status_413_response
		}
		w.begin_close(fd, mut cs)
		return false
	}
	return true
}

// drain_requests answers every complete buffered request into write_buf, in
// order, until one parks: the requests behind a parked one wait for its
// continuation. Returns false if the connection must close once what was
// appended is out (a framing error, .close, or a .suspend that armed no watch,
// which nothing would ever resume), or if the next request waits for what the
// client is owed (KqConn.held).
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
		// A file region an earlier request queued goes ahead of anything appended
		// from here on: this request's response, or the error that ends the batch.
		// A large one goes out first, and the batch waits for it (#410).
		if cs.file_remaining > 0 && w.file_ahead(fd, mut cs) <= 0 {
			alive = false // held, or closing
			break
		}
		// A client that sends more requests than it reads answers would grow
		// write_buf without bound. It may well be reading, so it is not cut: the
		// batch waits until all of that is out (#512).
		if cs.write_buf.len - cs.write_off > core.max_pending_write_bytes
			&& w.out_first(fd, mut cs) <= 0 {
			alive = false // held, or closing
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
		own := cs.write_buf.len
		event_loop.last_watched = -1
		step := call_handler(w.handler, req, mut cs.write_buf, fd, w.state, mut event_loop)
		pos += total
		armed := event_loop.last_watched
		// A region handed off with core.queue_file follows what the handler
		// appended; a request that suspends has not answered yet.
		kq_take_file(mut cs, step != .suspend)
		w.take_takeover(mut cs, step)
		if step == .suspend {
			if armed >= 0 {
				cs.http_end = own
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
			// (dispatch). A file region its response handed off goes into
			// the write buffer first; one that came short, or is too large
			// for that, ends the connection once what is there is out.
			alive = kq_takeover_file(mut cs)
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
// 2 must-close, 0 head incomplete (grow + recv more), 3 not now: it waits for
// what the client is owed (KqConn.held). A streamed head cannot
// park or hand its connection over: a handler that does not answer .done, or
// that queued a takeover, gets a 400, and its watch goes.
fn (mut w KqWorker) start_body_drain(fd int, mut cs KqConn, total int) int {
	head_len := request_parser.frame_head_len(cs.read_buf)
	if head_len <= 0 || head_len > cs.read_buf.len {
		return 0
	}
	content_length := total - head_len
	// A client that uploads and does not read would pile up an answer per upload
	// (#506). With a file region, or more than the pending-write cap, still to go
	// out, the upload waits for all of it, unread and unanswered, as any request
	// does (drain_requests).
	if cs.file_remaining > 0 || cs.write_buf.len - cs.write_off > core.max_pending_write_bytes {
		out := w.out_first(fd, mut cs)
		if out <= 0 {
			return if out < 0 { 2 } else { 3 }
		}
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
			w.arm_write_deadline(mut cs)
			drop_sent(mut cs)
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
	cs.http_end = 0
	if cs.write_deadline != 0 {
		cs.write_deadline = 0
		w.parked--
	}
	return 1
}

// arm_write_deadline gives a client Limits.write_timeout_ms to take what waits,
// once: it runs until all of it is out. From now, not from w.now, which is older by
// what the handlers of this batch took: the client had nothing to read yet.
@[inline]
fn (mut w KqWorker) arm_write_deadline(mut cs KqConn) {
	if w.limits.write_timeout_ms > 0 && cs.write_deadline == 0 {
		cs.write_deadline = time.sys_mono_now() + u64(w.limits.write_timeout_ms) * 1_000_000
		w.parked++
	}
}

// drop_sent moves the bytes that wait in write_buf to its front, over the sent
// ones (flush, at a full socket): the epoll worker's drop_sent, which has the
// reasons (#479). Only past core.max_pending_write_bytes, with at least as much
// sent as waits, and no more than that cap waiting. A larger rest stays where it
// is: no next request is answered behind it (out_first), and what a parked one
// may still add is bounded (resume).
@[inline]
fn drop_sent(mut cs KqConn) {
	waits := cs.write_buf.len - cs.write_off
	if cs.write_buf.len > core.max_pending_write_bytes && cs.write_off >= waits
		&& waits <= core.max_pending_write_bytes {
		move_unsent(mut cs)
	}
}

// move_unsent is drop_sent's move. Every place in write_buf that KqConn keeps
// moves too; one among the sent bytes becomes the start. A write that TLS has to
// retry may come from another address (kq_tls_send: only the length counts).
@[noinline]
fn move_unsent(mut cs KqConn) {
	sent := cs.write_off
	unsafe {
		C.vanilla_memmove(cs.write_buf.data, &u8(cs.write_buf.data) + sent, u64(cs.write_buf.len - sent))
		cs.write_buf.len -= sent
	}
	cs.write_off = 0
	cs.http_end = int_max(cs.http_end - sent, 0)
	cs.drain_off = int_max(cs.drain_off - sent, 0)
}

// end_burst ends a pass over a connection: it sends what the pass appended,
// then closes a closing connection whose last bytes are out (close_drained), or
// leaves the connection waiting for its next request (arm_idle). A parked
// connection only has what its request appended so far sent. Returns false if the
// connection is over: closed, or open for its client's end only.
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
		// There is room, so what is still to go out waits for the body, not for
		// the client: no write deadline until the flush behind the body. macOS
		// often makes room for a client that reads nothing too. One that then
		// stops its upload is Limits.read_timeout_ms's to close.
		if cs.write_deadline != 0 {
			cs.write_deadline = 0
			w.parked--
		}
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
	if cs.flush_asked {
		w.queue_flushed(fd, mut cs)
	}
	if cs.held {
		// What held the connection is out (out_first): serve what waited behind
		// it, buffered or not (requests, an upload, the 100 Continue it owes), as
		// if the client had spoken. No event reports bytes already read.
		cs.held = false
		w.read_filter(fd, mut cs, true)
		stdatomic.add_i64(&w.inflight.n, 1) // for the drain, as in serve
		if w.dispatch(fd, mut cs) && cs.awaiting_fd < 0 {
			w.serve(fd, mut cs, failed)
		} else if !cs.held {
			w.end_burst(fd, mut cs)
		}
		stdatomic.add_i64(&w.inflight.n, -1)
		return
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
//     once the park ends, then the connection closes. The first close is
//     close_conn, at once: output the connection still owed (a response not yet
//     sent, the rest of a file region) is cut, not flushed first. The same on
//     the epoll worker;
//   • the end of the stream on a taken-over connection: the frames before it
//     are dropped unprocessed, since a bare FIN is a peer that is gone, whose
//     last frames nobody could answer. What it still owes goes out, then it
//     closes. One with more to send in parts (wake_on_flush) stays for that,
//     with its park and those frames (takeover_eof, vanilla#536);
//   • a buffer as large as a request may be: the rest waits in the socket
//     until the park ends (resume). Not on a taken-over connection that the end
//     of the stream closes: what came before it is read and dropped. With parts
//     to send that is so once the last one is out (notify_flushed).
// The bytes that a ConnHandler consumed before the park (KqConn.read_at) give
// their room back once they are half of a full buffer: what moves then is no
// more than was consumed (#498).
@[direct_array_access]
fn (mut w KqWorker) on_readable_parked(fd int, mut cs KqConn, peer_eof bool) {
	if cs.awaiting_fd == fd && !w.watches[fd].writable {
		w.resume(fd, mut cs, fd, peer_eof)
		return
	}
	if peer_eof && cs.tls != kq_tls_plain {
		// The session answers "drained" after a short read, whatever is behind
		// it, and an event of read_arrivals does not come again.
		cs.sess.mark_fin()
	}
	for {
		if cs.read_buf.len == cs.read_buf.cap && cs.read_at >= cs.read_buf.len - cs.read_at {
			kq_drop_consumed(mut cs, cs.read_at)
			cs.read_at = 0
		}
		if cs.read_buf.len == cs.read_buf.cap {
			if cs.read_buf.len >= w.req_cap {
				if cs.takeover == unsafe { nil } || (peer_eof && cs.flush_asked) {
					w.read_filter(fd, mut cs, false)
					return
				}
				if !peer_eof {
					w.read_arrivals(fd, mut cs)
					return
				}
				unsafe {
					cs.read_buf.len = 0
				}
				cs.read_at = 0
				continue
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
		if cs.takeover != unsafe { nil } {
			if w.takeover_eof(fd, mut cs) {
				w.end_burst(fd, mut cs)
			}
			return
		}
		if cs.read_buf.len == 0 {
			w.close_conn(fd, mut cs)
			return
		}
		cs.eof = true
		w.read_filter(fd, mut cs, false)
		return
	}
}

// discard_while_closing reads and drops what a closing connection receives
// (close_after_flush: its last bytes still going out, or fin_sent): nothing more
// is served, and unread bytes would turn the close into a reset that can cut
// those last bytes off. Closes on error, and on EOF once nothing is left to
// send. With bytes owed, a peer that half-closed still reads (RFC 9112 §9.6):
// on_writable sends them, then closes, and meanwhile EVFILT_READ is off.
fn (mut w KqWorker) discard_while_closing(fd int, mut cs KqConn) {
	n := kq_discard(fd, mut cs, kq_discard_most)
	if n > 0 {
		return
	}
	if n == 0 && (cs.write_off < cs.write_buf.len || cs.file_remaining > 0) {
		cs.eof = true
		w.read_filter(fd, mut cs, false)
		return
	}
	w.close_conn(fd, mut cs)
}

// kqueue_async_register is installed into EventLoop.register on macOS; it is
// what `event_loop.watch_fd(...)` ultimately calls, on the worker thread. It
// records the watch and registers ext_fd with this worker's kqueue. The
// registration is off once it has reported, so a fd the app keeps (a
// pooled connection) reports nothing between two watches. A fd another
// request is parked on gets no second registration: the request queues behind
// it (watch_queue_darwin.c.v). last_watched stays -1 when nothing was armed:
//   • a fd kqueue refuses (a fd below 0 is no watch at all: last_watched
//     keeps the call's earlier watch, which stays as it was);
//   • a watch on a connection's socket that is not its own request's: another
//     connection's, a clientless one, a tombstone's run (vanilla#510);
//   • the caller's own number once its connection is closed (a wake fn whose
//     earlier watch closed it, deliver_wake).
// A watch on the client's own socket uses the connection's own filters. A
// watch with no client (ev.client_fd -1: on_worker_start,
// watch_fd_background, a clientless continuation) is a background watch,
// which run_background runs; a tombstone's (kq_watch_orphaned) is a tombstone.
@[direct_array_access]
fn kqueue_async_register(mut ev core.EventLoop, ext_fd int, interest core.WatchInterest, cont core.WakeFn, udata voidptr) {
	mut w := unsafe { &KqWorker(ev.reactor) }
	client_fd := ev.client_fd
	earlier := ev.last_watched
	ev.last_watched = -1
	orphan := client_fd == kq_watch_orphaned // run_orphan's EventLoop
	if client_fd >= 0 {
		w.watch_tried = true
	}
	if ext_fd < 0 {
		// No fd is no watch (a timer or a pipe that failed to open): nothing
		// is armed and nothing ends. The call keeps the watch it made before,
		// if any; with none, this is a step that was refused.
		ev.last_watched = earlier
		if orphan && earlier < 0 {
			w.orphan_refused = true
		}
		return
	}
	if earlier >= 0 && earlier != ext_fd && client_fd >= 0 {
		// A second watch from one call: the request can park on one fd only,
		// so the earlier watch ends like any watch its request does not wait
		// on. (A clientless call may arm as many as it likes.)
		w.drop_watch(earlier, client_fd)
	}
	if ext_fd >= w.watches.len {
		w.grow_watches(ext_fd)
	}
	writable := interest == .writable
	if ext_fd == client_fd {
		mut cs := w.conns[client_fd]
		if w.is_dead(cs) {
			// A wake fn whose earlier watch closed its own connection
			// (retire_stale): the number is no socket of this call any more,
			// and may be another connection's already. Nothing is armed.
			return
		}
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
			KqSlot: KqSlot{
				client_fd: client_fd
				writable:  writable
				cont:      cont
				udata:     udata
			}
		}
		ev.last_watched = ext_fd
		w.park_fd = client_fd
		w.park_ms = ev.timeout_ms
		return
	}
	if orphan {
		// A tombstone's continuation is running: its watches are no request's.
		w.register_orphan_watch(mut ev, ext_fd, writable, cont, udata)
		w.orphan_refused = ev.last_watched < 0
		return
	}
	if w.is_conn(ext_fd) {
		return // a client's socket, and not of this call's request (above)
	}
	// The slot's value for this caller: its connection, or a clientless watch.
	slot_client := if client_fd < 0 { kq_watch_background } else { client_fd }
	mut holder := w.watches[ext_fd].client_fd
	if holder != slot_client && ext_fd == w.run_src && w.gave_up(ext_fd) {
		// A watch for another caller, from the continuation of ext_fd's head,
		// which is done with that fd: a fresh watch, not one behind it.
		holder = kq_watch_free
	}
	if holder != kq_watch_free && (holder != slot_client || (client_fd < 0 && ext_fd != w.run_src)) {
		// Someone else waits on ext_fd: this watch queues behind it, on the
		// registration the fd has (join_watch).
		match w.join_watch(ext_fd, slot_client, writable, cont, udata) {
			.queued {
				if ev.persistent {
					w.watches[ext_fd].persistent = true
				}
				ev.last_watched = ext_fd
				if client_fd >= 0 {
					w.park_fd = client_fd
					w.park_ms = ev.timeout_ms
				}
				return
			}
			.refused {
				return
			}
			.fresh {
				holder = kq_watch_free // a closed file's waiters, retired
				if ext_fd == w.run_src {
					w.run_src = -1 // and the head whose run closed it with them (gave_up)
				}
			}
		}
	}
	// A fresh watch, or the head watching its fd again: its registration is off
	// (it reported), or still armed after a park deadline, and then this
	// replaces it. A request's watch on the fd it is the head of is its own,
	// also when its run closed that and the number is a new file's: those behind
	// it go on waiting, there. A clientless one's is not (as on epoll, #413).
	if !w.arm_again(ext_fd, writable, holder == kq_watch_background
		&& w.watches[ext_fd].queue.len > 0) {
		// It could not be armed (a bad fd): the watch is absent, not silently
		// dead. A clientless head's place is run_background's to give.
		if holder != kq_watch_free && client_fd >= 0 {
			w.next_head(ext_fd)
		}
		return
	}
	// Field by field: the slot keeps its queue's buffer.
	w.watches[ext_fd].client_fd = slot_client
	w.watches[ext_fd].cont = cont
	w.watches[ext_fd].udata = udata
	w.watches[ext_fd].writable = writable
	if holder == kq_watch_free || w.watches[ext_fd].queue.len == 0 {
		// Nobody else waits on it: the fd is what this watch says it is, also
		// for a head that watches its number again (a fd of its own may have
		// got a pooled one's number).
		w.watches[ext_fd].persistent = ev.persistent
	} else if ev.persistent {
		w.watches[ext_fd].persistent = true // sticky while others wait on the fd
	}
	ev.last_watched = ext_fd
	if client_fd >= 0 {
		// The deadline this watch asked for, for the park that follows (park).
		// A clientless watch has none: it waits as long as its fd does.
		w.park_fd = client_fd
		w.park_ms = ev.timeout_ms
	}
}

// grow_watches makes the watch table hold ext_fd. Out of line: a worker that
// has served its peak never comes here again.
@[direct_array_access; noinline]
fn (mut w KqWorker) grow_watches(ext_fd int) {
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

// drop_watch ends the watch `client_fd` holds on ext_fd without resuming its
// request: the connection is closing, or the call that armed the watch did
// not park on it (.done/.close after watch_fd, a second watch).
//   • the client's own socket: only the watch goes; close_conn closes it;
//   • a request-owned fd (watch_fd) nobody else waits on: closed, which takes
//     it out of the kqueue, so a per-request pipe or timer does not leak;
//   • a caller-owned fd (watch_fd_persistent: a pooled connection), or one
//     others wait on too: left open and registered, and the watch stays in
//     its place as a tombstone. The reply still due on it is the
//     continuation's to consume, in order, when it arrives (run_orphan).
@[direct_array_access]
fn (mut w KqWorker) drop_watch(ext_fd int, client_fd int) {
	if ext_fd >= w.watches.len {
		return
	}
	if w.watches[ext_fd].client_fd != client_fd {
		if w.watches[ext_fd].queue.len > 0 {
			w.orphan_queued(ext_fd, client_fd) // behind the head
		}
		return
	}
	if ext_fd != client_fd && (w.watches[ext_fd].persistent || w.watches[ext_fd].queue.len > 0) {
		w.watches[ext_fd].client_fd = kq_watch_orphaned
		return
	}
	w.watches[ext_fd].client_fd = kq_watch_free
	w.watches[ext_fd].armed = false
	if ext_fd != client_fd {
		C.close(ext_fd)
	}
}

// on_watch_event is a watched fd's event (udata is its watch's generation):
// resume the request parked on it. With several parked there, the event may
// carry the replies of more than the first: each one that finishes gives its
// place to the next, which runs too, until one finds its reply not there yet
// and watches the fd again, or nobody is left (by the order of the queue, if
// the first reply is not there no later one is). A next one that waits for
// something else does not run on this event (vanilla#445): the fd is armed for
// that. If kqueue refuses it runs, told that the fd failed. A stale event changes
// nothing: its watch is over (the connection closed, or the watch was
// dropped), and the number may already be another watch's.
@[direct_array_access]
fn (mut w KqWorker) on_watch_event(ext_fd int, gen u64, ready_err bool) {
	if ext_fd >= w.watches.len || w.watches[ext_fd].gen != gen {
		return
	}
	w.watches[ext_fd].armed = false
	w.drain_fd = ext_fd
	mut failed := ready_err
	for {
		client_fd := w.watches[ext_fd].client_fd
		if client_fd >= 0 {
			mut cs := w.conns[client_fd]
			if unsafe { cs == nil } || w.is_dead(cs) || cs.awaiting_fd != ext_fd {
				// Armed, but its request parked elsewhere, or not at all.
				w.next_head(ext_fd)
			} else {
				w.resume(client_fd, mut cs, ext_fd, failed)
			}
		} else if client_fd == kq_watch_orphaned {
			w.run_orphan(ext_fd, failed)
		} else if client_fd == kq_watch_background {
			w.run_background(ext_fd, failed)
		} else if client_fd == kq_watch_wait || client_fd == kq_watch_dead_wait {
			w.run_wait(ext_fd, failed)
		}
		// Whoever ran either watches the fd again (armed) or gave its place
		// to the next waiter, which has not run yet.
		if w.watches[ext_fd].armed || w.watches[ext_fd].client_fd == kq_watch_free {
			break
		}
		failed = ready_err
		if w.head_differs(ext_fd) {
			// The one before it may have closed the fd, and a client may have the
			// number already: its registration is not theirs.
			armed := if w.is_unseen(ext_fd) {
				KqJoin.fresh
			} else {
				w.arm_kept(ext_fd, w.watches[ext_fd].writable)
			}
			if armed == .fresh {
				w.retire_stale(ext_fd)
			}
			if armed != .refused {
				break
			}
			failed = true
		}
	}
	w.drain_fd = -1
}

// leave_watch ends the watch of connection fd's park on ext_fd once its
// continuation ran and stopped waiting there (it watched another fd, or
// none). After a readiness the watch is simply over, and the next waiter on
// ext_fd, if any, takes its place. After a timeout (timed_out) the reply is
// still due on a caller-owned fd (watch_fd_persistent*) or on one others
// wait on, and must not reach the next request there: the watch stays in its
// place as a tombstone, whose run consumes that reply in order when it
// arrives (run_orphan), as after a client disconnect. A request-owned fd
// left the kqueue before the continuation ran (on_park_timeout) and is the
// continuation's to close; the client's own socket only loses the watch.
@[direct_array_access; inline]
fn (mut w KqWorker) leave_watch(ext_fd int, fd int, timed_out bool) {
	if w.watches[ext_fd].client_fd != fd {
		if timed_out {
			w.orphan_queued(ext_fd, fd) // it timed out behind the head
		}
		return // otherwise not this park's any more
	}
	if timed_out && ext_fd != fd && (w.watches[ext_fd].persistent || w.watches[ext_fd].queue.len > 0) {
		w.watches[ext_fd].client_fd = kq_watch_orphaned
	} else if w.watches[ext_fd].queue.len == 0 {
		w.watches[ext_fd].client_fd = kq_watch_free
	} else {
		w.next_head(ext_fd)
	}
}

// resume runs the continuation of the request parked on ext_fd, now that it
// is ready (or failed: ready_err) or that the park's deadline passed
// (on_park_timeout), and settles its step as epoll does:
//   .done    — the response is complete: the requests buffered behind the
//              park are served, then the batch goes out. On a taken-over
//              connection the socket goes back to its ConnHandler, which
//              gets what was buffered meanwhile;
//   .suspend — it watched again (a multi-step chain, or the next piece of a
//              streamed response): what it appended goes out now, and the
//              request stays parked. With no watch armed nothing would
//              resume it: what was appended goes out, then the close
//              (unless others wait behind it on that fd: stays_head);
//   .close   — what was appended goes out, then the close.
@[direct_array_access]
fn (mut w KqWorker) resume(fd int, mut cs KqConn, ext_fd int, ready_err bool) {
	// The watch stays in its slot while the continuation runs, so a watch on
	// ext_fd from it is that slot's re-arm (its registration is off, or still
	// armed after a timeout: the re-arm replaces it).
	mut cont := w.watches[ext_fd].cont
	mut udata := w.watches[ext_fd].udata
	// Resumes count toward the in-flight window too: this hold covers the
	// continuation between the unpark below and its response being sent.
	stdatomic.add_i64(&w.inflight.n, 1)
	defer {
		stdatomic.add_i64(&w.inflight.n, -1)
	}
	w.park(mut cs, -1)
	mut event_loop := w.conn_loop(fd, cs)
	timed_out := w.timing_out
	if timed_out {
		// on_park_timeout: the park's deadline passed, ext_fd is not ready.
		w.timing_out = false
		event_loop.reason = .timeout
		if w.watches[ext_fd].client_fd != fd {
			// Parked behind the head of ext_fd's queue: every waiter has its
			// own deadline.
			slot := w.queued_slot(ext_fd, fd)
			cont = w.watches[ext_fd].queue[slot].cont
			udata = w.watches[ext_fd].queue[slot].udata
		}
	}
	// No file from a continuation: nothing takes the core.queue_file slot
	// after one, so a region it queued would follow the next handler's
	// response, another client's. The gate is closed around the call:
	// queue_file refuses, and the continuation writes its body itself.
	core.set_queue_file_allowed(false)
	if w.watches[ext_fd].client_fd == fd {
		// The head's run. Not a waiter's behind it, whose park timed out: a
		// watch it makes on ext_fd for another caller queues.
		w.run_src = ext_fd
	}
	w.watch_tried = false
	step := call_wake(cont, mut cs.write_buf, ext_fd, ready_err, udata, w.state, mut event_loop)
	w.run_src = -1
	core.set_queue_file_allowed(true)
	mut armed := event_loop.last_watched
	http := cs.takeover == unsafe { nil }
	w.take_takeover(mut cs, step) // an upgrade whose handler parked first
	if armed < 0 && step == .suspend && !w.watch_tried
		&& w.stays_head(ext_fd, fd, timed_out, ready_err) {
		// It watched nothing, with others waiting behind it: it keeps its
		// place, and its fd is armed again for it. Not after a watch that
		// was refused: it read its reply and tried to step away.
		armed = ext_fd
	} else if armed != ext_fd {
		// It stopped waiting on ext_fd. Before anything else is served: a
		// request behind this one may park there.
		w.leave_watch(ext_fd, fd, timed_out)
	} else if step != .suspend && !timed_out && w.watches[ext_fd].queue.len > 0
		&& w.watches[ext_fd].client_fd == fd {
		// It watched ext_fd again, yet is done: with others waiting behind it,
		// it read its own reply and the next one is theirs, so it gives its
		// place up (as the epoll worker's drain does) instead of leaving a
		// tombstone that would take that reply.
		w.next_head(ext_fd)
		armed = -1
	}
	if step == .suspend && armed >= 0 {
		w.park(mut cs, armed)
		// A parked request that has itself appended more than its client takes
		// is cut off: nothing holds it, as a next request is held. With the
		// responses before it, up to twice the cap may be unsent.
		if w.end_burst(fd, mut cs) && kq_pending_own(cs) > core.max_pending_write_bytes {
			w.close_conn(fd, mut cs)
		}
		return
	}
	if armed >= 0 {
		w.drop_watch(armed, fd)
	}
	if step != .done {
		w.begin_close(fd, mut cs)
	} else if !w.dispatch(fd, mut cs) {
		if cs.held {
			return
		}
	} else if cs.awaiting_fd < 0 {
		if cs.eof && cs.flush_asked {
			w.takeover_eof(fd, mut cs) // it stays for the parts it has to send
		} else if cs.eof {
			// The peer half-closed while this request was parked: everything
			// it sent is answered now, and nothing more can come.
			w.begin_close(fd, mut cs)
		} else if cs.read_off {
			// A full buffer had EVFILT_READ switched off (on_readable_parked).
			w.read_filter(fd, mut cs, true)
		}
	} else if http && cs.takeover != unsafe { nil } && cs.read_off && !cs.eof {
		// Switched off for HTTP, and its first frame parked: it is read on, as
		// a taken-over connection is.
		w.read_filter(fd, mut cs, true)
	}
	if cs.tls != kq_tls_plain && cs.awaiting_fd < 0 && !cs.close_after_flush {
		// Reading resumes: what the session took in before the park raises no
		// event (tls_darwin.c.v), so ask it now.
		w.serve(fd, mut cs, false)
		return
	}
	w.end_burst(fd, mut cs)
}

// run_orphan runs the continuation of the tombstone at the head of ext_fd's
// queue: its request parked there and is over (its client left, or its park
// timed out), but the reply still due on that fd has arrived (or the fd
// failed) and must be consumed, so the connection stays in step for the next
// request. The run answers no one: it is told so (event_loop.orphaned()),
// what it appends is discarded, and event_loop.client_fd names no connection
// (kq_watch_orphaned, which marks the run's own watches:
// register_orphan_watch). The tombstone keeps its place while it runs. If it
// suspends having watched the fd again (the reply came in part), or having
// watched nothing at all (the fd is then armed again for it, as epoll's
// registration stays), it stays; otherwise it is done with the fd (finished,
// stepped to another fd or tried to, or the fd failed), and the next waiter
// takes its place.
// Out of line: tombstones are rare.
@[direct_array_access; noinline]
fn (mut w KqWorker) run_orphan(ext_fd int, ready_err bool) {
	cont := w.watches[ext_fd].cont
	udata := w.watches[ext_fd].udata
	unsafe {
		w.scratch.len = 0
	}
	mut event_loop := core.EventLoop{
		client_fd: kq_watch_orphaned
		loop_fd:   w.kq
		reactor:   unsafe { voidptr(w) }
		register:  kqueue_async_register
		reason:    .orphaned
	}
	w.run_src = ext_fd
	w.orphan_step = -1
	w.orphan_refused = false
	core.set_queue_file_allowed(false) // no file from a continuation (resume)
	step := call_wake(cont, mut w.scratch, ext_fd, ready_err, udata, w.state, mut event_loop)
	core.set_queue_file_allowed(true)
	w.run_src = -1
	w.drop_queued_takeover() // no connection to hand over
	w.close_orphan_fd()
	if step == .suspend {
		if event_loop.last_watched == ext_fd {
			return
		}
		if event_loop.last_watched < 0 && !w.orphan_refused && !ready_err
			&& w.watches[ext_fd].client_fd == kq_watch_orphaned && w.rearm_head(ext_fd) {
			return
		}
	}
	if w.watches[ext_fd].client_fd == kq_watch_orphaned {
		w.next_head(ext_fd)
	}
}

// sweep_timeouts reaps every connection whose deadline passed (w.now). A read
// deadline sends 408 only when part of a request is buffered and the 408 is
// the next response on the wire; an idle wait, a peer that never spoke, or a
// request stuck behind a response still being sent closes silently, and so
// does a taken-over connection stalled mid-frame (it no longer speaks HTTP). A parked
// request has no read deadline (update_read_deadline) and its park deadline
// is not swept (park_deadline_darwin.c.v); the write deadline of what it
// already appended still applies, and closing ends its watch.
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
