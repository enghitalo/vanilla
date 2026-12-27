// Request serving and the watch/park/resume runtime of the Windows (IOCP)
// backend: the counterpart of async_darwin.c.v (kqueue), whose structure and
// names it follows, and of backend_epoll/async_linux.c.v, with the request
// semantics of every other backend. Each worker thread runs
// process_iocp_worker over its own completion port; the accept thread
// (server_windows.c.v) hands every connection to one of them.
//
// A completion port reports operations that finished, where epoll and kqueue
// report fds that are ready. How the worker uses it:
//   • reading: an open connection has one receive in the kernel (arm_recv).
//     While it waits for a request that is a real one, into the room left in
//     read_buf: the bytes come with the completion, no read call follows.
//     While its request is parked, while it closes, or when read_buf has no
//     room, it is a receive of zero bytes, a notice that there is something
//     to read, which the worker then reads with recv(). So read_buf grows and
//     moves only when the kernel does not hold it;
//   • writing: a response is sent at once with a non-blocking send(). Only
//     when the socket is full does the worker ask to be told of room
//     (wait_writable);
//   • readiness: that room, and every watched fd (event_loop.watch_fd), is a
//     poll of the AFD driver, which completes through the port
//     (iocp/afd_windows.c.v). It is one-shot, and only sockets can be polled:
//     a watch on a pipe, a file or a console handle is refused, as epoll
//     refuses a file;
//   • an operation is recognised by its address (WinOp), never by its fd,
//     which may be another socket's by the time it completes. Its memory
//     belongs to the kernel until then: a connection that closes with an
//     operation out goes back to the pool when that completes (release);
//   • everything else is a message posted to the port, told apart by its key
//     (win_key_exit): an accepted connection, the mailbox's wake
//     (push_windows.c.v), the end of the worker.
//
// An HTTPS connection (ServerConfig.tls_config) runs on all of it: what TLS
// adds is in tls_windows.c.v, behind conn_recv / conn_send.
//
// Park deadlines and wake_after timers are in park_deadline_windows.c.v,
// clientless watches in background_watch_windows.c.v, and what happens when
// several requests park on one fd in watch_queue_windows.c.v.

module server

import iocp
import socket
import core
import tls
import time
import sync.stdatomic
import http1_1.request_parser
import http1_1.response

#include <winsock2.h>
#include <windows.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_recv(__fd int, __buf voidptr, __n u64, __flags int) int
fn C.vanilla_send(__fd int, __buf voidptr, __n u64, __flags int) int
fn C.vanilla_memmove(__dest voidptr, __src voidptr, __n u64) voidptr

// C.WSAGetLastError comes from builtin's program-wide decls.

// Most completions one wait returns to a worker; the rest wait for the next.
// Not more: 16 already share the cost of a wait, and it costs a little more the
// more it asks for, whatever it then gets (asking for 1024 took about 0.4 us
// longer than asking for 16).
const win_max_completions = 16
// First capacity of a connection's read and write buffers (the other
// backends' sizes). A larger request or batch of responses grows them, and a
// closed connection's buffers go to the next one (WinWorker.free_conns).
const win_read_buf_cap = 8 * 1024
const win_write_buf_cap = 16 * 1024
// The most one send() is given. Windows takes a whole buffer, of any size,
// as long as the socket has any room left, and holds it in kernel memory: this
// bounds what a peer that does not read can make it hold (two such sends). A
// little over 1 MiB, so that a body of 1 MiB goes out with its headers in one
// call.
const win_send_chunk = 1088 * 1024
// The same for a connection that closes once its last bytes are out: closed (at
// core.staged_close_ms) with bytes of the client's to come, it is reset, and what
// the kernel still holds is lost. So the kernel is to hold little by then, as with
// the other backends.
const win_last_send_chunk = 64 * 1024
// The most one event reads of what a closing connection's client sends, to drop
// it: one that sends without a pause must not keep the worker from the others.
const win_discard_most = 64 * 1024
// The same right before the socket is closed, when what is left unread resets the
// connection: more than a socket holds by default (16 MiB). Only a client that
// sends without a pause has more. It is one budget for all the connections that end
// in one pass: with one for each, many such clients would hold the worker that many
// times as long.
const win_discard_last = 32 * 1024 * 1024
// A request whose Content-Length takes it above this is streamed: answered
// from its head while its body is read and dropped (start_body_drain).
const win_stream_body_above = 1024 * 1024
// First length of the tables indexed by socket (win_slot); they double as
// needed.
const win_table_min = 1024
// WinWatch.client_fd when nothing waits on the fd, when a tombstone does
// (drop_watch), and when a clientless watch does (run_background).
// win_watch_orphaned is also the client_fd of a tombstone run's EventLoop,
// which tells its watches from a clientless one's (-1).
const win_watch_free = -1
const win_watch_orphaned = -2
const win_watch_background = -3
// The keys of the messages posted to a worker's port. Any other key is the
// socket of an accepted connection, which is a multiple of 4 and never 0.
const win_key_exit = u64(0) // the server has stopped: end the worker
const win_key_mailbox = u64(1) // the wake of the worker's mailbox (mailbox_windows.c.v)
// WinOp.kind: what a completed operation was.
const win_op_recv = u8(0) // a connection's receive (WinConn.recv_op)
const win_op_room = u8(1) // the poll of a connection's own socket for room to write (WinConn.room_op)
const win_op_watch = u8(2) // the poll of a watched fd (WinWatch.poll)
// WinConn.receiving: the connection's receive that is in the kernel.
const win_recv_none = u8(0)
const win_recv_data = u8(1) // into read_buf
const win_recv_notice = u8(2) // zero bytes
// The states a watch waits for. Every one also ends when the fd is closed in
// this process (iocp.afd_local_close).
const win_poll_readable = iocp.afd_receive | iocp.afd_accept | iocp.afd_disconnect | iocp.afd_abort | iocp.afd_connect_fail | iocp.afd_local_close
const win_poll_writable = iocp.afd_send | iocp.afd_abort | iocp.afd_connect_fail | iocp.afd_local_close
// The ones a continuation is told of as ready_fd_error: the peer is gone, as
// with kqueue's EV_EOF and EV_ERROR. What it sent before may still be there
// to read.
const win_poll_failed = iocp.afd_disconnect | iocp.afd_abort | iocp.afd_connect_fail

const wsaewouldblock = 10035 // WSAEWOULDBLOCK: Winsock's EAGAIN
const status_pending = u64(0x103) // OVERLAPPED.Internal of an operation that is still in the kernel

// WinOp is one overlapped operation. The OVERLAPPED is the first field: the
// address a completion carries is the WinOp's. A connection has two of its
// own, so receiving and waiting for room allocate nothing; a watch takes one
// from the worker's pool (WinWorker.free_ops) for each poll.
@[heap]
struct WinOp {
mut:
	ov   C.OVERLAPPED
	kind u8
	conn &WinConn = unsafe { nil } // of a connection's own two: the connection, for the life of the state
	fd   int          // of a watch's: the watched fd
	poll iocp.AfdPoll // of a poll: the request, then its answer
}

// WinConn is one connection's state, from its first message to its close:
// the kqueue worker's KqConn (async_darwin.c.v), plus the two operations.
@[heap]
struct WinConn {
mut:
	fd                int = -1
	read_buf          []u8
	write_buf         []u8
	write_off         int
	http_end          int // on a taken-over connection: where in write_buf what HTTP/1.1 appended ends (take_takeover, win_takeover_file); 0: not taken over, or the buffer drained since
	read_deadline     u64 // monotonic ns; >0 while waiting on a request: from accept for the first, from its first byte for a later one, or an idle deadline (see idle)
	write_deadline    u64 // monotonic ns; >0 while a batch is pending
	file_off          i64 // the file region still to send after write_buf (core.queue_file, sendfile_windows.c.v): where it starts,
	file_remaining    i64 // how many bytes of it are left (0: none),
	file_fd           int = -1 // and the file, which is the handler's: never closed here
	body_drain        i64 // >0 while a streamed large body is being discarded
	drain_off         int // while body_drain > 0: where the streamed request's own held output starts in write_buf
	awaiting_fd       int = -1 // the fd this connection's request is parked on (-1: not parked)
	park_timer        int = -1 // while parked with a deadline: its slot in WinWorker.timers (park_deadline_windows.c.v)
	wake_timer        int = -1 // while its wake_after timer is armed: that one's slot there
	close_timer       int = -1 // once the server's side is shut down (staged_close): the slot there of the time the client has to close too
	recv_op           WinOp
	room_op           WinOp
	receiving         u8   // the receive in the kernel: win_recv_none, win_recv_data or win_recv_notice
	recv_at_once      bool // what that receive waits for was there when it was posted
	room_wanted       bool // room_op is in the kernel
	closing           bool // closed with an operation still in the kernel (release)
	close_after_flush bool
	sent_100          bool
	idle              bool // read_deadline is an idle deadline (nothing of a request has arrived yet): the first byte clears it, expiry closes silently
	eof               bool // the peer's EOF was read, and the connection stays open for what is still owed
	held              bool // what is buffered in read_buf waits for all that is unsent to be out (file_first): nothing is read or served meanwhile
	// The conn-mode seam (takeover_windows.c.v): nil, HTTP/1.1 serves the
	// connection; set by a handler's core.queue_takeover, every burst goes to
	// this ConnHandler instead, with the caller's per-connection state.
	takeover       core.ConnHandler = unsafe { nil }
	takeover_state voidptr
	// conn_id is the connection's identity (core.EventLoop.conn_id), drawn
	// when this state is given to a connection (conn_for).
	conn_id u64
	// On a taken-over connection that is parked: where the bytes its ConnHandler
	// has not consumed yet start in read_buf (drain_takeover). 0 otherwise.
	read_off int
	// The subscription (push_windows.c.v): its wake fn (nil: not subscribed)
	// and state.
	wake_fn   core.WakeFn = unsafe { nil }
	sub_state voidptr
	// flush_asked: its wake fn is due .flushed once nothing waits to go out
	// (win_wake_on_flush_conn). flush_queued: it has its note in flush_q, one at
	// most.
	flush_asked  bool
	flush_queued bool
	// TLS only (tls_windows.c.v). tls: how the connection's bytes move
	// (win_tls_plain for plain HTTP, and once the session has ended). tls_pend: the
	// length a write that stopped midway must be retried with (win_tls_send). sess:
	// the Mbed TLS session.
	tls      u8
	tls_pend int
	sess     tls.Session
}

// WinWatch is the watch on one fd (WinWorker.watches, by win_slot): the
// request parked on it, and how to resume it. With several parked on the fd
// these fields are the first one's, the head of the line, and queue holds the
// others in order (watch_queue_windows.c.v); poll, persistent and gone are the
// fd's.
struct WinWatch {
mut:
	client_fd  int         = win_watch_free // the parked connection, win_watch_free, win_watch_orphaned or win_watch_background
	poll       &WinOp      = unsafe { nil }   // the fd's poll: armed, and its completion not served yet (nil: not armed)
	cont       core.WakeFn = unsafe { nil }
	udata      voidptr     = unsafe { nil }
	writable   bool      // what the head waits for: room to write (else something to read)
	persistent bool      // caller-owned (watch_fd_persistent): never closed here
	gone       bool      // the app closed the fd under its waiters: nothing will report any more
	queue      []WinSlot // who waits behind the head; empty for the usual one waiter per fd
}

// WinWorker is a worker thread's whole state: its connections, its watches
// and its deadlines. One per thread, so nothing is locked. inflight is this
// worker's in-flight counter (one of Server.inflight), which shutdown()
// drains: it is held while a request or a continuation runs, and by every
// parked connection (park), as on the epoll backend. active is the server's
// connection count (Limits.max_connections).
@[heap]
struct WinWorker {
mut:
	port       voidptr
	afd        voidptr    // the AFD handle its polls go through, opened by the first one (poll)
	conns      []&WinConn // by win_slot: nil, or the live connection on that socket
	free_conns []&WinConn // closed connections' states, with buffers of their first size
	free_ops   []&WinOp   // watches' operations that are not in the kernel
	// Every state and operation this worker has made. The kernel's pointers
	// into them are not references the GC sees: these are.
	all_conns  []&WinConn
	all_ops    []&WinOp
	batch      []iocp.Completion // the completions being served
	early      []iocp.Completion // the ones join_watch took off the port meanwhile: the next batch
	watches    []WinWatch        // by win_slot of the watched fd; empty until the first watch
	parked     int               // armed deadlines, read + write (gates the sweep)
	idle_ns    u64               // Limits.idle_ms() in ns; 0 = no idle deadlines
	now        u64               // monotonic ns, read once per wake (only when a timeout is set) and reused by the sweep and by the read and idle deadlines
	next_sweep u64               // monotonic ns; the sweep is rate-limited to one scan per sweep interval
	req_cap    int               // Limits.max_request_bytes, or its default
	limits     Limits
	handler    core.Handler = unsafe { nil }
	state      voidptr // make_state's value for this worker
	tls_cfg    &tls.Config   = unsafe { nil } // the server's TLS config, nil for plain HTTP: an HTTPS connection starts with its handshake (conn_for)
	inflight   &core.Counter = unsafe { nil }
	active     &core.Counter = unsafe { nil }
	life       &core.Counter = unsafe { nil } // Server.life: life_ending once shutdown() stopped the workers
	// A continuation that answers no one (a tombstone's, run_orphan; a
	// clientless watch's, run_background) appends to scratch. A request-owned
	// fd that a tombstone's watches (orphan_fd) is closed after its run.
	orphan_fd int = -1
	scratch   []u8
	// The connection identities this worker hands out (take_conn_id):
	// next_conn_id up to end_conn_id, a block of win_conn_ids.
	next_conn_id u64
	end_conn_id  u64
	// Subscriptions (push_windows.c.v): the worker's mailbox, whether its ring
	// is on (posts) and it may be woken (mbox_armed), the pending-write bound
	// of a pushed connection, the .shutdown handshake's outcome, and the
	// .closed notifications due at the end of this iteration.
	mbox           &WinMailbox = unsafe { nil }
	posts          bool
	mbox_armed     bool
	push_watermark int
	shutdown_seen  bool
	late_shutdown  []WinLateShutdown
	closed_q       []WinClosedNote
	flush_q        []WinFlushNote // connections to look at for .flushed (notify_flushed), reused as closed_q is
	// Several waiters on one fd (watch_queue_windows.c.v). run_src is the fd
	// whose head's continuation is running (resume, run_orphan,
	// run_background), -1 once that head gave the fd up (gave_up): a watch on
	// it from a run with no client is the head's own, and one from another
	// caller may be on a new socket under the number. orphan_step is the other
	// caller-owned fd a tombstone's run last stepped to. drain_fd is the fd
	// whose waiters on_watch_event is running.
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
	// Park deadlines (park_deadline_windows.c.v). timers is the heap of the
	// armed ones; park_ns is Limits.park_timeout_ms in ns (0 = none). park_fd
	// and park_ms are the connection and the deadline (EventLoop.timeout_ms) of
	// the watch last armed for a request, which park reads when that request
	// parks. timing_out tells resume that the park's deadline passed
	// (on_park_timeout), not that its fd is ready.
	timers     []WinTimer
	park_ns    u64
	park_fd    int = -1
	park_ms    int
	timing_out bool
}

// win_slot is a socket's index in a worker's tables: a SOCKET is a handle, and
// Windows numbers handles in steps of 4.
@[inline]
fn win_slot(fd int) int {
	return fd >> 2
}

// win_would_block reports whether the recv() or send() that just failed did
// because the socket had nothing to read, or no room.
@[inline]
fn win_would_block() bool {
	return C.WSAGetLastError() == wsaewouldblock
}

// process_iocp_worker is the worker loop (one per worker thread), over the
// completion port the accept loop hands this worker's connections to. Returns
// once the server has stopped (win_key_exit).
@[direct_array_access]
fn process_iocp_worker(worker_id int, port voidptr, handler core.Handler, make_state fn () voidptr, on_worker_start core.WorkerStartFn, limits Limits, inflight &core.Counter, active_conns &core.Counter, tls_cfg &tls.Config, mbox voidptr, push_watermark int, on_worker_stop core.WorkerStopFn, life &core.Counter) {
	iocp.init_thread()
	maybe_pin_worker(worker_id)
	mut state := voidptr(unsafe { nil })
	if make_state != unsafe { nil } {
		state = make_state()
	}
	// This worker can hand a connection over to another protocol's state
	// machine (takeover_windows.c.v): handlers upgrade via core.queue_takeover.
	core.enable_takeover()
	mut w := &WinWorker{
		port:     port
		conns:    []&WinConn{len: win_table_min, init: unsafe { nil }}
		batch:    []iocp.Completion{len: win_max_completions}
		req_cap:  if limits.max_request_bytes > 0 {
			limits.max_request_bytes
		} else {
			core.default_max_request_bytes
		}
		limits:   limits
		handler:  handler
		state:    state
		tls_cfg:  tls_cfg
		inflight: inflight
		active:   active_conns
		life:     life
	}
	w.init_push(mbox, push_watermark)
	idle_ms := limits.idle_ms()
	if idle_ms > 0 {
		w.idle_ns = u64(idle_ms) * 1_000_000
	}
	if limits.park_timeout_ms > 0 {
		w.park_ns = u64(limits.park_timeout_ms) * 1_000_000
	}
	// Clientless background watches (ServerConfig.on_worker_start), armed
	// once, before the worker serves: background_watch_windows.c.v.
	if on_worker_start != unsafe { nil } {
		w.start_background(on_worker_start)
	}
	// This worker sends file bodies: handlers may hand one off with
	// core.queue_file (sendfile_windows.c.v). Enabled after on_worker_start,
	// which is no handler call: queue_file answers false there.
	core.enable_sendfile()
	// sweep_ms > 0 iff any timeout (read, write, idle) is on. With none set
	// there are no clock reads, no sweep, and the wait has no timeout.
	sweep_ms := limits.sweep_interval_ms()
	sweep_on := sweep_ms > 0
	sweep_ns := u64(sweep_ms) * 1_000_000
	mut running := true
	mut unserved := []iocp.Completion{}
	for running {
		mut taken := w.early.len
		if taken > 0 {
			// Taken off the port during the last batch (join_watch).
			unsafe {
				served := w.batch
				w.batch = w.early
				w.early = served
				w.early.len = 0
			}
		} else {
			// With a deadline armed, block only until the next scan is due (at
			// most one interval), as the kqueue worker does; rounding up lands
			// the wake at or after it. Windows ends a wait on a tick of its own
			// clock, up to about 16 ms after the time asked for.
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
				// No longer than until the earliest timer is due.
				timer_ms := w.timer_wait_ms()
				if wait_ms < 0 || timer_ms < wait_ms {
					wait_ms = timer_ms
				}
			}
			// Posts (mailbox_windows.c.v): announce every wait that may block,
			// then look at the ring once more: a post published before the
			// announcement is seen here, one published after it wakes the port.
			mut mbox_announced := false
			if w.posts && wait_ms != 0 {
				if w.mbox.announce() {
					wait_ms = 0
				} else {
					mbox_announced = true
				}
			}
			// Not batch.cap: a batch that was early may have room for more.
			taken = iocp.wait(port, unsafe { &iocp.Completion(w.batch.data) }, win_max_completions,
				wait_ms)
			if mbox_announced {
				stdatomic.store_u64(&w.mbox.sleeping, 0)
			}
			if taken < 0 {
				eprintln('[iocp] worker: waiting on the port failed: error ${C.WSAGetLastError()}')
				break
			}
			unsafe {
				w.batch.len = taken
			}
		}
		// The batch clock: one read per wake, while a Limits timeout or a timer
		// is armed. A timer armed in this batch reads the clock itself, so with
		// none armed here none can be due after it.
		timers_on := w.timers.len > 0
		if sweep_on || timers_on {
			w.now = time.sys_mono_now()
		}
		if w.posts {
			// Posts published so far, delivered between client bursts (one
			// atomic load when there are none).
			w.drain_mailbox()
		}
		mut served := 0
		for i in 0 .. taken {
			// A handler may take long: shutdown() does not wait for a whole batch.
			if stdatomic.load_i64(&life.n) == life_ending {
				break
			}
			served++
			ov := w.batch[i].overlapped
			if unsafe { ov == nil } {
				key := w.batch[i].key
				if key == win_key_exit {
					running = false // once this batch is served
				} else if key == win_key_mailbox {
					w.on_mailbox_wake()
				} else {
					// An accepted connection: from here on it is this worker's.
					mut born := w.conn_for(int(key))
					w.arm_recv(int(key), mut born)
				}
				continue
			}
			mut op := unsafe { &WinOp(ov) }
			if op.kind == win_op_watch {
				// A watched fd is ready: resume the request parked on it.
				w.on_watch_event(mut op)
				continue
			}
			mut cs := op.conn
			if op.kind == win_op_room {
				cs.room_wanted = false
				if cs.closing {
					w.release(mut cs)
				} else if cs.tls >= win_tls_handshake {
					if w.tls_handshake(cs.fd, mut cs) {
						w.serve(cs.fd, mut cs, -1)
					}
				} else {
					w.on_writable(cs.fd, mut cs, op.poll.events & win_poll_failed != 0)
				}
				continue
			}
			data := cs.receiving == win_recv_data
			cs.receiving = win_recv_none
			if cs.closing {
				w.release(mut cs)
			} else if op.ov.Internal != 0 {
				w.close_conn(cs.fd, mut cs) // reset by the peer
			} else if cs.tls != win_tls_plain && !w.tls_on_notice(cs.fd, mut cs) {
				// Its handshake goes on, or failed (tls_windows.c.v).
			} else if cs.awaiting_fd >= 0 {
				w.on_readable_parked(cs.fd, mut cs)
			} else if cs.close_after_flush {
				w.discard_while_closing(cs.fd, mut cs)
			} else if !cs.held { // held: what came waits in the socket (file_first)
				w.serve(cs.fd, mut cs, if data { int(w.batch[i].bytes) } else { -1 })
			}
		}
		if stdatomic.load_i64(&life.n) == life_ending {
			unserved = w.batch[served..taken].clone()
			break
		}
		// Timers that are due (as of the batch clock): a park whose deadline
		// passed gets its continuation, a wake_after its wake fn.
		if timers_on && w.timers.len > 0 && w.timers[0].at <= w.now {
			w.fire_timers()
		}
		// Rate-limited: a busy worker scans its table at most once per
		// interval (a timeout wake always scans).
		if sweep_on && w.parked > 0 && ((taken == 0 && w.flush_q.len == 0) || w.now >= w.next_sweep) {
			w.next_sweep = w.now + sweep_ns
			w.sweep_timeouts()
		}
		// Connections that asked to be told when all they wrote is out.
		if w.flush_q.len > 0 {
			w.notify_flushed()
		}
		// Subscriptions that ended this iteration, whatever closed them, get
		// their .closed now, before the next wait.
		if w.closed_q.len > 0 {
			w.notify_closed()
		}
	}
	w.stop(mut unserved, !running)
	if on_worker_stop != unsafe { nil } {
		on_worker_stop(state)
	}
}

// stop ends the worker: the server has stopped (Server.shutdown has drained
// what was in flight), and its thread is about to be joined. A connection that
// subscribed since .shutdown was delivered gets it now, the connections that
// are left are closed, subscriptions get their .closed, clientless watches end,
// and the worker waits for the kernel to give back every operation, whose
// memory it would otherwise write to after the worker is gone. unserved is what
// it took off the port and did not serve; exited says it served win_key_exit.
fn (mut w WinWorker) stop(mut unserved []iocp.Completion, exited bool) {
	// The connections nobody took are this worker's to close with the others.
	// win_key_exit comes behind the last one.
	unserved << w.early
	w.early.clear()
	mut last := exited
	mut seen := 0
	mut idle_waits := 0
	for {
		for ; seen < unserved.len; seen++ {
			c := unserved[seen]
			if unsafe { c.overlapped != nil } || c.key == win_key_mailbox {
				continue
			}
			if c.key == win_key_exit {
				last = true
			} else {
				w.conn_for(int(c.key))
			}
		}
		if last || idle_waits == 50 {
			break
		}
		taken := iocp.wait(w.port, unsafe { &iocp.Completion(w.batch.data) }, win_max_completions,
			100)
		if taken <= 0 {
			idle_waits++
			continue
		}
		unsafe {
			w.batch.len = taken
		}
		unserved << w.batch
	}
	if w.mbox != unsafe { nil } {
		w.on_mailbox_wake() // the wake it was sent may be behind win_key_exit
	}
	mut budget := win_discard_last
	for i in 0 .. w.conns.len {
		mut cs := w.conns[i]
		if unsafe { cs != nil } {
			if cs.close_timer >= 0 {
				budget = w.end_staged_close(cs.fd, mut cs, budget)
			} else {
				w.close_conn(cs.fd, mut cs)
			}
		}
	}
	if w.closed_q.len > 0 {
		w.notify_closed()
	}
	// A clientless watch's fd is the runtime's to close; a caller-owned one
	// (watch_fd_persistent) is on_worker_stop's.
	for i in 0 .. w.watches.len {
		if w.watches[i].client_fd == win_watch_background && !w.watches[i].persistent
			&& w.watches[i].queue.len == 0 {
			w.close_watched(i << 2) // the socket at slot i (win_slot)
		}
	}
	if w.afd != unsafe { nil } {
		iocp.cancel(w.afd, unsafe { nil })
	}
	// Off the port already, so no wait below would return them.
	w.give_back(unserved)
	w.give_back(w.early)
	// Cancelled, they complete at once: the bound is for a driver that does not.
	idle_waits = 0
	for (w.free_conns.len < w.all_conns.len || w.free_ops.len < w.all_ops.len) && idle_waits < 50 {
		taken := iocp.wait(w.port, unsafe { &iocp.Completion(w.batch.data) }, win_max_completions,
			100)
		if taken <= 0 {
			idle_waits++
			continue
		}
		unsafe {
			w.batch.len = taken
		}
		w.give_back(w.batch)
	}
	if idle_waits == 50 {
		eprintln('[iocp] worker: ${w.all_conns.len - w.free_conns.len} connections and ${w.all_ops.len - w.free_ops.len} watches still had an operation in the kernel at the end')
	}
	if w.afd != unsafe { nil } {
		iocp.close_handle(w.afd)
	}
}

// give_back takes back the operations of completions that are not served any
// more (stop).
@[direct_array_access]
fn (mut w WinWorker) give_back(completions []iocp.Completion) {
	for c in completions {
		if unsafe { c.overlapped == nil } {
			continue
		}
		mut op := unsafe { &WinOp(c.overlapped) }
		if op.kind == win_op_watch {
			w.free_ops << op
			continue
		}
		mut cs := op.conn
		if op.kind == win_op_room {
			cs.room_wanted = false
		} else {
			cs.receiving = win_recv_none
		}
		w.release(mut cs)
	}
}

// conn_for creates the state of an accepted connection, growing the table to
// hold it and taking a pooled state before allocating one. The connection
// waits for its first request from now on: read_timeout_ms bounds that whole
// request (its first bytes do not refresh it), and with no read timeout a
// connection that has sent nothing is idle.
@[direct_array_access; noinline]
fn (mut w WinWorker) conn_for(fd int) &WinConn {
	i := win_slot(fd)
	if i >= w.conns.len {
		mut new_len := w.conns.len
		for new_len <= i {
			new_len *= 2
		}
		mut grown := []&WinConn{len: new_len, init: unsafe { nil }}
		for j in 0 .. w.conns.len {
			grown[j] = w.conns[j]
		}
		w.conns = grown
	}
	mut cs := if w.free_conns.len > 0 { w.free_conns.pop() } else { w.new_conn() }
	cs.fd = fd
	cs.conn_id = w.take_conn_id()
	if w.tls_cfg != unsafe { nil } {
		cs.tls = win_tls_handshake // HTTPS: the handshake comes first
	}
	w.conns[i] = cs
	if i < w.watches.len && w.watches[i].client_fd != win_watch_free {
		// The number is a new socket's, so whatever a watch on it was for is
		// closed (vanilla#342).
		w.retire_stale(fd)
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

// new_conn allocates a connection's state, which the worker keeps for good:
// closed, it goes to the next connection.
fn (mut w WinWorker) new_conn() &WinConn {
	mut cs := &WinConn{
		read_buf:  win_conn_buf(w.read_buf_cap())
		write_buf: win_conn_buf(w.write_buf_cap())
	}
	cs.recv_op.kind = win_op_recv
	cs.recv_op.conn = cs
	cs.room_op.kind = win_op_room
	cs.room_op.conn = cs
	w.all_conns << cs
	return cs
}

// close_conn closes a connection and recycles its state; every path that
// drops one ends here. In order: the watch it is parked on goes (and its
// in-flight count), its deadlines stop counting, its max_connections slot is
// released, then the socket is closed. The slot is released BEFORE the close:
// once the peer can observe the close its slot is already free, so a client
// that reconnects on EOF is never refused by a count that has not caught up.
// The state is pooled now, or once the kernel is done with it (release).
@[direct_array_access]
fn (mut w WinWorker) close_conn(fd int, mut cs WinConn) {
	if cs.awaiting_fd >= 0 {
		w.drop_watch(cs.awaiting_fd, fd)
		w.park(mut cs, -1)
	}
	if cs.close_timer >= 0 {
		w.cancel_close_timer(mut cs)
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
	w.conns[win_slot(fd)] = unsafe { nil }
	if cs.tls != win_tls_plain {
		win_tls_close(mut cs) // before the socket is closed: its close_notify
	}
	if cs.receiving != win_recv_none {
		// A socket closed with a receive in the kernel resets the connection,
		// and the peer loses whatever it has not read of the last response.
		iocp.cancel(voidptr(u64(fd)), &cs.recv_op.ov)
	}
	socket.close_socket(fd) // completes room_op
	// Reuse instead of free: every field a fresh WinConn would have is reset
	// here, and the buffers go back to their first size (win_trim_buf). The read
	// buffer does in release: a receive in the kernel may still write to it.
	unsafe {
		cs.read_buf.len = 0
		cs.write_buf.len = 0
	}
	win_trim_buf(mut cs.write_buf, w.write_buf_cap())
	cs.fd = -1
	cs.write_off = 0
	cs.http_end = 0
	cs.read_off = 0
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
	cs.takeover = unsafe { nil }
	cs.takeover_state = unsafe { nil }
	cs.closing = true
	w.release(mut cs)
}

// release gives a closed connection's state back to the pool, once neither of
// its operations is in the kernel.
@[inline]
fn (mut w WinWorker) release(mut cs WinConn) {
	if cs.receiving == win_recv_none && !cs.room_wanted {
		cs.closing = false
		win_trim_buf(mut cs.read_buf, w.read_buf_cap())
		w.free_conns << cs
	}
}

// read_buf_cap and write_buf_cap are the first capacity of a connection's
// buffers.
@[inline]
fn (w &WinWorker) read_buf_cap() int {
	return if w.tls_cfg != unsafe { nil } { win_tls_read_buf_cap } else { win_read_buf_cap }
}

@[inline]
fn (w &WinWorker) write_buf_cap() int {
	return if w.tls_cfg != unsafe { nil } { win_tls_write_buf_cap } else { win_write_buf_cap }
}

// win_trim_buf replaces a buffer that grew past `size`, its first capacity, with
// an empty one, and frees the old one: a pooled state would keep it for the life
// of the process (vanilla#296).
@[inline]
fn win_trim_buf(mut buf []u8, size int) {
	if buf.cap > size {
		unsafe { buf.free() }
		buf = win_conn_buf(size)
	}
}

// win_conn_buf is an empty buffer of a connection. As it grows it frees the
// block it had (.noslices), which V otherwise leaves to the garbage collector:
// without one, every connection that needs a larger buffer would leak a block.
@[inline]
fn win_conn_buf(size int) []u8 {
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
// grew go back now; not a read buffer that a receive in the kernel writes to.
// Over TLS the session ends first (win_tls_close), for its close_notify to go out
// before the FIN: from then on the connection waits as a plain one.
fn (mut w WinWorker) staged_close(fd int, mut cs WinConn) {
	if cs.close_timer >= 0 {
		return // already: room_op was still in the kernel
	}
	// What has arrived is read now; behind a real receive, once that is served
	// (discard_while_closing).
	if cs.eof || (cs.receiving != win_recv_data
		&& win_discard_input(fd, mut cs, win_discard_most) <= 0) {
		w.close_conn(fd, mut cs)
		return
	}
	if cs.tls != win_tls_plain {
		win_tls_close(mut cs)
	}
	socket.shutdown_write(fd)
	if cs.receiving != win_recv_data {
		win_trim_buf(mut cs.read_buf, w.read_buf_cap())
	}
	win_trim_buf(mut cs.write_buf, w.write_buf_cap())
	w.timer_add(u64(core.staged_close_ms) * 1_000_000, fd, win_timer_close)
	w.arm_recv(fd, mut cs)
}

// end_staged_close closes a connection whose client did not end its side: its time
// is up, or the worker ends. What has arrived is read first: unread, it would
// reset the connection. That is as much as one event reads, and more while there is
// something left of `budget` (win_discard_last), which it returns for the next one.
// Behind a real receive too: done, but not served yet, it has taken only what its
// buffer holds. Both write to read_buf, whose bytes are dropped.
fn (mut w WinWorker) end_staged_close(fd int, mut cs WinConn, budget int) int {
	mut left := budget
	for win_discard_input(fd, mut cs, win_discard_most) == 2 && left > 0 {
		left -= win_discard_most
	}
	w.close_conn(fd, mut cs)
	return left
}

// win_discard_input reads and drops what a closing connection's client sent, up
// to `most` bytes. Returns 2 when it has read that much, 1 when nothing is there now
// (either way the connection goes on, and the next notice comes at once if something
// is left), 0 at the client's EOF, -1 on an error.
fn win_discard_input(fd int, mut cs WinConn, most int) int {
	mut left := most
	for left > 0 {
		n := C.vanilla_recv(fd, cs.read_buf.data, u64(int_min(cs.read_buf.cap, left)), 0)
		if n == 0 {
			return 0
		}
		if n < 0 {
			return if win_would_block() { 1 } else { -1 }
		}
		left -= n
	}
	return 2
}

// win_buf_view is a non-owning window on buf: the request a handler is given,
// without the bookkeeping of a V slice (buf[a..b] marks the source buffer on
// every call). The epoll backend's buf_view has the rationale
// (server/backend_epoll/conn_state_linux.c.v). It does not own the block, so an
// append to a copy of it must not free that (.noslices).
@[inline]
fn win_buf_view(buf []u8, start int, length int) []u8 {
	mut v := unsafe { buf }
	unsafe {
		v.data = &u8(buf.data) + start
		v.len = length
		v.cap = length
		v.flags.clear(.managed | .noslices)
	}
	return v
}

// poll asks the kernel to report, through the port, once fd is in one of the
// states in `events`. False when it cannot: fd is not an open socket.
fn (mut w WinWorker) poll(fd int, events u32, mut op WinOp) bool {
	if w.afd == unsafe { nil } {
		w.afd = iocp.open_afd(w.port) or {
			eprintln('[iocp] ${err}')
			return false
		}
	}
	op.poll = iocp.AfdPoll{
		socket: u64(fd)
		events: events
	}
	unsafe { vmemset(&op.ov, 0, int(sizeof(C.OVERLAPPED))) }
	return iocp.poll_socket(w.afd, mut op.poll, &op.ov)
}

// wait_writable has the worker told, once, when the connection's socket has
// room (on_writable), unless it already is to be. False when the kernel
// refuses.
@[inline]
fn (mut w WinWorker) wait_writable(fd int, mut cs WinConn) bool {
	if !cs.room_wanted {
		cs.room_wanted = w.poll(fd, win_poll_writable, mut cs.room_op)
	}
	return cs.room_wanted
}

// arm_recv leaves a receive in the kernel for a connection that is still
// open, at the end of every pass over it: what the client sends next, or its
// close, is how the worker comes back to it. A real one when the connection
// waits for a request and read_buf has room, else, and always with TLS, a
// notice (see the top of this file). None after the peer's EOF, nor behind a
// parked request once read_buf holds as much as a request may be: the rest
// waits in the socket until the park ends, or until half of the buffer is
// consumed (WinConn.read_off). Returns false if the connection was
// closed: it is gone already.
fn (mut w WinWorker) arm_recv(fd int, mut cs WinConn) bool {
	if cs.receiving != win_recv_none || cs.eof {
		return true
	}
	mut into := unsafe { &u8(cs.read_buf.data) }
	mut room := 0
	if cs.awaiting_fd >= 0 {
		if cs.read_buf.len >= w.req_cap && cs.awaiting_fd != fd
			&& cs.read_off < cs.read_buf.len - cs.read_off {
			return true
		}
	} else if !cs.close_after_flush && cs.tls == win_tls_plain {
		if cs.body_drain == 0 {
			into = unsafe { into + cs.read_buf.len }
			room = cs.read_buf.cap - cs.read_buf.len
		} else if cs.body_drain < i64(cs.read_buf.cap) {
			room = int(cs.body_drain) // never past the body
		} else {
			room = cs.read_buf.cap
		}
	}
	unsafe { vmemset(&cs.recv_op.ov, 0, int(sizeof(C.OVERLAPPED))) }
	posted := iocp.post_recv(fd, into, room, &cs.recv_op.ov)
	if posted < 0 {
		w.close_conn(fd, mut cs)
		return false
	}
	cs.receiving = if room > 0 { win_recv_data } else { win_recv_notice }
	cs.recv_at_once = posted > 0
	return true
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
fn (mut w WinWorker) park(mut cs WinConn, ext_fd int) {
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
// goes whenever its buffer is empty (between messages), and once its peer has
// ended its side: the rest of the frame cannot come, and what the connection
// still sends (takeover_eof) would be cut in the middle (#500).
@[inline]
fn (mut w WinWorker) update_read_deadline(mut cs WinConn) {
	if cs.awaiting_fd < 0 && !cs.eof && (cs.read_buf.len > 0 || cs.body_drain > 0) {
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
fn (mut w WinWorker) begin_close(mut cs WinConn) {
	unsafe {
		cs.read_buf.len = 0
	}
	cs.read_off = 0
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
fn (mut w WinWorker) arm_idle(mut cs WinConn) {
	if w.idle_ns != 0 && cs.read_deadline == 0 && cs.read_buf.len == 0 && cs.body_drain == 0
		&& cs.takeover == unsafe { nil } {
		cs.read_deadline = w.now + w.idle_ns
		cs.idle = true
		w.parked++
	}
}

// serve takes in what a connection received, answers every complete request
// (pipelining) and sends the batch (end_pass). `got` is what its receive
// brought into the window arm_recv gave it (0: the peer's EOF), or -1 after a
// notice: the socket is then read here.
//
// Bytes that fill the window may have more behind them, and are read on with
// recv(); fewer have emptied the socket, and the next receive takes what
// comes later. Reading stops when a request parks: what is behind it is
// served once its continuation is done.
@[direct_array_access]
fn (mut w WinWorker) serve(fd int, mut cs WinConn, got int) {
	// In-flight window for the graceful-shutdown drain (per-worker counter, own
	// cache line: uncontended), as on epoll.
	stdatomic.add_i64(&w.inflight.n, 1)
	defer {
		stdatomic.add_i64(&w.inflight.n, -1)
	}
	// A TLS session buffers (tls_windows.c.v): a short read is not an empty
	// socket. It is read until it has nothing more.
	plain := cs.tls == win_tls_plain
	mut n := got
	mut first := got >= 0 // the first read is done
	for {
		// Streamed large body: consume + discard (head already answered).
		if cs.body_drain > 0 {
			want := if cs.body_drain < i64(cs.read_buf.cap) {
				int(cs.body_drain)
			} else {
				cs.read_buf.cap
			}
			if !first {
				n = conn_recv(mut cs, fd, cs.read_buf.data, want)
			}
			first = false
			if n < 0 && win_would_block() {
				break
			}
			if n == 0 && w.cut_upload(mut cs) {
				break
			}
			if n <= 0 {
				w.close_conn(fd, mut cs)
				return
			}
			cs.body_drain -= n
			if cs.body_drain == 0 {
				// The streamed request is complete: its 100 was its own, and
				// bytes that follow start the next request's own clock (as after
				// dispatch below). They come with the next receive.
				cs.sent_100 = false
				if cs.read_deadline != 0 {
					cs.read_deadline = 0
					w.parked--
				}
				if plain {
					break
				}
				continue
			}
			if n < want && plain {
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
			if target > win_stream_body_above && target <= w.req_cap {
				match w.start_body_drain(fd, mut cs, target) {
					1 {
						if cs.body_drain == 0 && plain {
							break // the whole body was buffered already
						}
						continue // draining started; keep consuming the body
					}
					2 {
						w.begin_close(mut cs)
					}
					else {}
				}

				// head incomplete — fall through to grow

				if cs.close_after_flush || cs.held {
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
		if !first {
			n = conn_recv(mut cs, fd, unsafe { &u8(cs.read_buf.data) + cs.read_buf.len }, spare)
		}
		first = false
		if n < 0 {
			if win_would_block() {
				break
			}
			w.close_conn(fd, mut cs)
			return
		}
		if n == 0 {
			// Half-close (EOF). A pending response is still owed, on the open
			// write half (RFC 9112 §9.6): it goes out, then the close, and a
			// partial request behind it can never complete. With nothing
			// pending, close now. A taken-over connection closes whatever its
			// buffer holds (takeover_eof), once what is already appended is
			// out. (A parked one does not get here: on_readable_parked.)
			if cs.takeover != unsafe { nil } {
				if !w.takeover_eof(fd, mut cs) {
					return
				}
				break
			}
			if cs.write_buf.len > cs.write_off || cs.file_remaining > 0 {
				w.begin_close(mut cs)
				cs.eof = true
				break
			}
			w.close_conn(fd, mut cs)
			return
		}
		unsafe {
			cs.read_buf.len += n
		}
		if cs.idle {
			// First byte of the next request: drop the idle deadline;
			// update_read_deadline arms a fresh read deadline if the request
			// is still incomplete.
			cs.idle = false
			cs.read_deadline = 0
			w.parked--
		}
		if !w.dispatch(fd, mut cs) {
			break // closing: nothing behind it is answered
		}
		if (n < spare && plain) || cs.awaiting_fd >= 0 || cs.held {
			break
		}
	}
	w.end_pass(fd, mut cs)
}

// dispatch answers the complete requests buffered in read_buf
// (drain_requests) and keeps the per-request state in step; a taken-over
// connection's bytes go to its ConnHandler instead (drain_takeover). Returns false
// when the connection is now closing (begin_close): a framing error, a
// .close, or a request past Limits.max_request_bytes.
@[direct_array_access]
fn (mut w WinWorker) dispatch(fd int, mut cs WinConn) bool {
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
	if cs.read_buf.len > w.req_cap && !cs.held {
		// The 413 follows a file region still owed to an earlier response;
		// after a short read of it, only what is there goes out.
		sent := if cs.file_remaining > 0 {
			w.file_first(fd, mut cs, core.max_pending_write_bytes)
		} else {
			1
		}
		if sent == 0 {
			return true // held: the 413 comes once the file is out
		}
		if sent > 0 {
			cs.write_buf << response.status_413_response
		}
		w.begin_close(mut cs)
		return false
	}
	return true
}

// drain_requests answers every complete buffered request into write_buf, in
// order, until one parks: the requests behind a parked one wait for its
// continuation, and those behind a large file region, or more than
// core.max_pending_write_bytes unsent, may have to wait for that (file_first).
// Returns false if the connection must close once what was appended is out (a
// framing error, .close, or a .suspend that armed no watch, which nothing would
// ever resume).
@[direct_array_access]
fn (mut w WinWorker) drain_requests(fd int, mut cs WinConn) bool {
	mut pos := 0
	// ONE EventLoop handle per burst, not per request: only last_watched is
	// reset before each handler call.
	mut event_loop := w.conn_loop(fd, cs)
	mut alive := true
	for pos < cs.read_buf.len {
		total := request_parser.frame_request_length_lim_idx(win_buf_view(cs.read_buf,
			pos, cs.read_buf.len - pos), w.limits.max_header_bytes, w.limits.max_body_bytes)
		if total == -1 {
			break // incomplete — wait for more bytes
		}
		// A file region an earlier request queued goes ahead of anything
		// appended from here on: this request's response, or the error that
		// ends the batch. After a short read, what is there goes out, then the
		// close. And with more than the cap unsent, all of that goes out first:
		// the client may be reading, so it is not cut (#512).
		if cs.file_remaining > 0 || cs.write_buf.len - cs.write_off > core.max_pending_write_bytes {
			sent := w.file_first(fd, mut cs, core.max_pending_write_bytes)
			if sent == 0 {
				break // held: this request waits for what is unsent
			}
			if sent < 0 {
				alive = false
				pos = cs.read_buf.len
				break
			}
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
		req := win_buf_view(cs.read_buf, pos, total)
		event_loop.last_watched = -1
		step := call_handler(w.handler, req, mut cs.write_buf, fd, w.state, mut event_loop)
		pos += total
		armed := event_loop.last_watched
		// A region handed off with core.queue_file follows what the handler
		// appended; a request that suspends has not answered yet.
		win_take_file(mut cs, step != .suspend)
		w.take_takeover(mut cs, step)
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
			// (dispatch). A file region its response handed off goes into
			// the write buffer first; one that came short, or is too large
			// for that, ends the connection once what is there is out.
			alive = win_takeover_file(mut cs)
			break
		}
	}
	if pos > 0 {
		win_consume(mut cs, pos)
	}
	return alive
}

// win_consume drops the first `pos` bytes of read_buf: they were served, and
// what is behind them moves to the front.
@[direct_array_access; inline]
fn win_consume(mut cs WinConn, pos int) {
	leftover := cs.read_buf.len - pos
	if leftover > 0 {
		unsafe { C.vanilla_memmove(cs.read_buf.data, &u8(cs.read_buf.data) + pos, u64(leftover)) }
	}
	unsafe {
		cs.read_buf.len = leftover
	}
}

// start_body_drain is the streamed large-body path (drain-then-respond),
// mirroring the other backends: answer from the complete HEAD, hold the
// response, discard the body as it arrives. Returns 1 drained/started,
// 2 must-close, 0 head incomplete (grow + recv more), or held behind what waits
// for the client (WinConn.held): it is called again. A streamed head cannot
// park or hand its connection over: a handler that does not answer .done, or
// that queued a takeover, gets a 400, and its watch goes.
fn (mut w WinWorker) start_body_drain(fd int, mut cs WinConn, total int) int {
	head_len := request_parser.frame_head_len(cs.read_buf)
	if head_len <= 0 || head_len > cs.read_buf.len {
		return 0
	}
	content_length := total - head_len
	// A file region an earlier response still owes goes ahead of anything
	// appended below (as in drain_requests), which also keeps drain_off the
	// start of this request's own output. And answered before its body is read,
	// an upload would add its answer to all that a client which sends more of
	// them than it reads has waiting (#506): past the cap it is held until that
	// is out. The client may well be reading, so it is not cut.
	if cs.file_remaining > 0 || cs.write_buf.len - cs.write_off > core.max_pending_write_bytes {
		sent := w.file_first(fd, mut cs, core.max_pending_write_bytes)
		if sent <= 0 {
			return if sent < 0 { 2 } else { 0 }
		}
	}
	if w.limits.max_body_bytes > 0 && content_length > w.limits.max_body_bytes {
		cs.write_buf << response.status_413_response
		return 2
	}
	head := win_buf_view(cs.read_buf, 0, head_len)
	mut event_loop := core.EventLoop{
		client_fd: fd
		loop_fd:   int(u64(w.port))
		reactor:   unsafe { voidptr(w) }
		register:  iocp_async_register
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
	step := call_handler(w.handler, head, mut cs.write_buf, fd, w.state, mut event_loop)
	// The held reply's body, handed off with core.queue_file: it goes out
	// after the reply, once the body has drained. A rejected head's is dropped.
	win_take_file(mut cs, step == .done)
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

// flush sends buffered response bytes and the file region that follows them,
// the region's first piece in one send with what is ahead of it. Returns:
//   1  fully drained
//   0  partial: on_writable resumes it once the socket has room, and the
//      write deadline is armed once
//  -1  hard error, or a file that ends before the region does (the
//      Content-Length sent can no longer be met): the caller must close
@[direct_array_access]
fn (mut w WinWorker) flush(fd int, mut cs WinConn) int {
	most := if cs.close_after_flush { win_last_send_chunk } else { win_send_chunk }
	for {
		if cs.file_remaining > 0 && cs.write_off == 0 && cs.write_buf.len < win_file_chunk
			&& !win_read_file(mut cs) && cs.write_buf.len == 0 {
			return -1
		}
		for cs.write_off < cs.write_buf.len {
			mut want := cs.write_buf.len - cs.write_off
			if want > most {
				want = most
			}
			n := conn_send(mut cs, fd, unsafe { &u8(cs.write_buf.data) + cs.write_off }, want)
			if n > 0 {
				cs.write_off += n
				continue
			}
			if n < 0 && win_would_block() && w.wait_writable(fd, mut cs) {
				if w.limits.write_timeout_ms > 0 && cs.write_deadline == 0 {
					// From now, not from w.now, which is older by what the handlers
					// of this batch took: the client had nothing to read yet.
					cs.write_deadline = time.sys_mono_now() +
						u64(w.limits.write_timeout_ms) * 1_000_000
					w.parked++
				}
				win_drop_sent(mut cs)
				return 0
			}
			return -1
		}
		cs.write_buf.clear()
		cs.write_off = 0
		cs.http_end = 0
		if cs.file_remaining <= 0 {
			break
		}
	}
	if cs.write_deadline != 0 {
		cs.write_deadline = 0
		w.parked--
	}
	if cs.flush_asked {
		// Whichever pass sent it: with the deadline gone, no other sign may come.
		w.queue_flushed(fd, mut cs)
	}
	return 1
}

// win_drop_sent moves the bytes that wait in write_buf to its front, over the
// sent ones (flush, at a full socket): the epoll worker's drop_sent, which has
// the reasons (#479). Only past core.max_pending_write_bytes, with at least as
// much sent as waits, and no more than that cap waiting: a larger rest has the
// next request wait for it, and an application that adds to it cut. No send is
// in the kernel meanwhile (they are not overlapped), and one that TLS has to
// retry may come from another address (tls.Session.write_from).
@[inline]
fn win_drop_sent(mut cs WinConn) {
	waits := cs.write_buf.len - cs.write_off
	if cs.write_buf.len > core.max_pending_write_bytes && cs.write_off >= waits
		&& waits <= core.max_pending_write_bytes {
		win_move_unsent(mut cs)
	}
}

// win_move_unsent is win_drop_sent's move. Every place in write_buf that WinConn
// keeps moves too; one among the sent bytes becomes the start.
@[noinline]
fn win_move_unsent(mut cs WinConn) {
	sent := cs.write_off
	unsafe {
		C.vanilla_memmove(cs.write_buf.data, &u8(cs.write_buf.data) + sent, u64(cs.write_buf.len - sent))
		cs.write_buf.len -= sent
	}
	cs.write_off = 0
	cs.drain_off = int_max(cs.drain_off - sent, 0)
	cs.http_end = int_max(cs.http_end - sent, 0)
}

// end_pass ends a pass that may have left part of a request buffered: that
// request gets the interim 100 Continue its client waits for (exactly once),
// then the burst ends (end_burst). Returns false if the connection was closed.
@[direct_array_access]
fn (mut w WinWorker) end_pass(fd int, mut cs WinConn) bool {
	if cs.held {
		return true // on_writable goes on once what it waits for is out
	}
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
				sent := if cs.file_remaining > 0 { w.file_first(fd, mut cs, 0) } else { 1 }
				if sent == 0 {
					return true
				}
				if sent > 0 {
					cs.write_buf << response.status_100_continue_response
					cs.sent_100 = true
				} else {
					w.begin_close(mut cs)
				}
			}
		}
	}
	return w.end_burst(fd, mut cs)
}

// end_burst ends a burst over a connection: it sends what the burst appended,
// then closes a closing connection whose last bytes are out, or leaves the
// connection waiting for its next request (arm_idle, arm_recv). A parked
// connection only has what its request appended so far sent. Returns false if
// the connection was closed.
@[direct_array_access]
fn (mut w WinWorker) end_burst(fd int, mut cs WinConn) bool {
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
			w.staged_close(fd, mut cs)
			return false
		}
		// Keep-alive: everything answered is flushed, including an
		// empty-response cycle. Wait for the next request.
		w.arm_idle(mut cs)
	}
	return w.arm_recv(fd, mut cs)
}

// on_writable is what wait_writable asked for: the connection's socket has
// room, for a pending batch, or for the request parked on its own socket's
// writability.
@[direct_array_access]
fn (mut w WinWorker) on_writable(fd int, mut cs WinConn, failed bool) {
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
		// What held the connection is out (file_first): serve what
		// waited behind it.
		cs.held = false
		stdatomic.add_i64(&w.inflight.n, 1) // as in serve
		w.go_on(fd, mut cs)
		stdatomic.add_i64(&w.inflight.n, -1)
		return
	}
	if cs.awaiting_fd >= 0 {
		if cs.awaiting_fd == fd && w.watches[win_slot(fd)].writable {
			w.resume(fd, mut cs, fd, failed)
		}
		return
	}
	if cs.close_after_flush {
		w.staged_close(fd, mut cs)
		return
	}
	// The pending batch drained: back to waiting for the next request.
	w.arm_idle(mut cs)
}

// on_readable_parked is the notice of a connection whose request is parked.
// Parked on its own socket's readability, that is what it waits for.
// Otherwise the client sent more, or left: the bytes are kept for when the
// park ends, and nothing is served meanwhile.
//   • the end of the stream with nothing buffered: the client is gone. Close,
//     which ends the watch (a request-owned fd is closed, see drop_watch).
//     Not when that end was there as the request parked (recv_at_once): sent
//     with the request, it is a client that has asked all it wants, and still
//     reads its answer;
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
//     until the park ends, and no receive tells of the client meanwhile
//     (arm_recv). One that sends in parts is asked about after the last of
//     them (notify_flushed).
@[direct_array_access]
fn (mut w WinWorker) on_readable_parked(fd int, mut cs WinConn) {
	if cs.awaiting_fd == fd && !w.watches[win_slot(fd)].writable {
		// A notice does not say whether bytes or the end of the stream came.
		mut b := u8(0)
		w.resume(fd, mut cs, fd, C.vanilla_recv(fd, &b, 1, C.MSG_PEEK) <= 0)
		return
	}
	for {
		if cs.read_buf.len == cs.read_buf.cap && cs.read_off >= cs.read_buf.len - cs.read_off {
			// What was consumed before the park is half of a full buffer: what
			// moves is no more than that.
			win_consume(mut cs, cs.read_off)
			cs.read_off = 0
		}
		if cs.read_buf.len == cs.read_buf.cap {
			if cs.read_buf.len >= w.req_cap {
				return // the rest waits in the socket: no receive (arm_recv)
			}
			unsafe { cs.read_buf.grow_cap(cs.read_buf.cap) }
		}
		spare := cs.read_buf.cap - cs.read_buf.len
		n := conn_recv(mut cs, fd, unsafe { &u8(cs.read_buf.data) + cs.read_buf.len }, spare)
		if n < 0 {
			if win_would_block() {
				break
			}
			w.close_conn(fd, mut cs)
			return
		}
		unsafe {
			cs.read_buf.len += n
		}
		if n == spare || (n > 0 && cs.tls != win_tls_plain) {
			continue // a TLS session is read until it has nothing more
		}
		if n > 0 {
			break // the socket is empty
		}
		if cs.takeover != unsafe { nil } {
			if w.takeover_eof(fd, mut cs) {
				w.end_burst(fd, mut cs)
			}
			return
		}
		if cs.read_buf.len == 0 && !cs.recv_at_once {
			w.close_conn(fd, mut cs)
			return
		}
		cs.eof = true
		return
	}
	w.arm_recv(fd, mut cs)
}

// cut_upload ends a connection whose client ended its side in the middle of a
// streamed body. That request cannot complete: its held answer is dropped, with
// the file region it may have handed off (an earlier one was out, or in write_buf,
// before the upload was answered: start_body_drain). The answers before it are
// still owed (RFC 9112 §9.6, vanilla#538). Returns false when they are out: nothing
// is left to wait for.
@[noinline]
fn (mut w WinWorker) cut_upload(mut cs WinConn) bool {
	if cs.write_off >= cs.drain_off {
		return false
	}
	unsafe {
		cs.write_buf.len = cs.drain_off
	}
	cs.file_fd = -1
	cs.file_remaining = 0
	cs.body_drain = 0
	w.begin_close(mut cs)
	cs.eof = true
	return true
}

// discard_while_closing reads and drops what a closing connection receives,
// while its last bytes go out (close_after_flush), and then until the client ends
// its side (staged_close): nothing more is served, and unread bytes would turn
// the close into a reset that can cut those last bytes off. Closes on error, and
// on EOF once nothing is left to send. With bytes owed, a peer that half-closed
// still reads (RFC 9112 §9.6): on_writable sends them, then closes, and meanwhile
// nothing is received.
fn (mut w WinWorker) discard_while_closing(fd int, mut cs WinConn) {
	got := win_discard_input(fd, mut cs, win_discard_most)
	if got > 0 {
		w.arm_recv(fd, mut cs)
	} else if got == 0 && (cs.write_off < cs.write_buf.len || cs.file_remaining > 0) {
		cs.eof = true
	} else {
		w.close_conn(fd, mut cs)
	}
}

// iocp_async_register is installed into EventLoop.register on Windows; it is
// what `event_loop.watch_fd(...)` ultimately calls, on the worker thread. It
// records the watch and has the kernel report ext_fd, once (arm_watch): the
// registration is gone once it has reported, so a fd the app keeps (a pooled
// connection) reports nothing between two watches. A fd another request is
// parked on gets no second registration: the request queues behind it
// (watch_queue_windows.c.v). last_watched stays -1 when nothing was armed:
//   • a fd the kernel refuses, which is anything but an open socket (a fd
//     below 0 is no watch at all: last_watched keeps the call's earlier
//     watch, which stays as it was);
//   • a number that is a connection's, watched by anyone but its own request;
//   • the caller's own number once its connection is closed (a wake fn whose
//     earlier watch closed it, deliver_wake).
// A watch on the client's own socket uses the connection's own operations. A
// watch with no client (ev.client_fd -1: on_worker_start,
// watch_fd_background, a clientless continuation) is a background watch,
// which run_background runs; a tombstone's (win_watch_orphaned) is a tombstone.
@[direct_array_access]
fn iocp_async_register(mut ev core.EventLoop, ext_fd int, interest core.WatchInterest, cont core.WakeFn, udata voidptr) {
	mut w := unsafe { &WinWorker(ev.reactor) }
	client_fd := ev.client_fd
	earlier := ev.last_watched
	ev.last_watched = -1
	orphan := client_fd == win_watch_orphaned // run_orphan's EventLoop
	if client_fd >= 0 {
		w.watch_tried = true
	}
	if ext_fd < 0 {
		// No fd is no watch (a timer or a socket that failed to open): nothing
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
	if ext_fd & 3 != 0 {
		// Not a socket (win_slot): a C runtime descriptor, which the kernel
		// would take for the handle below it.
		if orphan {
			w.orphan_refused = true
		}
		return
	}
	i := win_slot(ext_fd)
	if i >= w.watches.len {
		mut new_len := if w.watches.len == 0 { win_table_min } else { w.watches.len }
		for new_len <= i {
			new_len *= 2
		}
		mut grown := []WinWatch{len: new_len}
		for j in 0 .. w.watches.len {
			grown[j] = w.watches[j]
		}
		w.watches = grown
	}
	writable := interest == .writable
	if ext_fd == client_fd {
		mut cs := w.conns[i]
		if unsafe { cs == nil } {
			// A wake fn whose earlier watch closed its own connection
			// (retire_stale): the number is no socket of this call any more,
			// and may be another connection's already. Nothing is armed.
			return
		}
		if writable {
			if !w.wait_writable(ext_fd, mut cs) {
				return
			}
		} else if cs.eof {
			return // the peer's EOF was read: nothing more will ever arrive
		}
		// Readable needs nothing more: the notice of a parked connection
		// (arm_recv) is what resumes it.
		w.watches[i] = WinWatch{
			client_fd: client_fd
			cont:      cont
			udata:     udata
			writable:  writable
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
		return // another client's socket: only its own request may watch it (#510)
	}
	// The slot's value for this caller: its connection, or a clientless watch.
	slot_client := if client_fd < 0 { win_watch_background } else { client_fd }
	mut holder := w.watches[i].client_fd
	if holder != slot_client && ext_fd == w.run_src && w.gave_up(ext_fd) {
		// A watch for another caller, from the continuation of ext_fd's head,
		// which is done with that fd: a fresh watch, not one behind it.
		holder = win_watch_free
	}
	if holder != win_watch_free && (holder != slot_client || (client_fd < 0 && ext_fd != w.run_src)) {
		// Someone else waits on ext_fd: this watch queues behind it, on the
		// registration the fd has (join_watch).
		match w.join_watch(ext_fd, slot_client, writable, cont, udata) {
			.queued {
				if ev.persistent {
					w.watches[i].persistent = true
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
				holder = win_watch_free // a closed socket's waiters, retired
			}
		}
	}
	// A fresh watch, or the head watching its fd again: its one-shot
	// registration is gone (it reported), or still there after a park
	// deadline, and then this replaces it.
	if !w.arm_watch(ext_fd, writable) {
		// It could not be armed (a bad fd): the watch is absent, not silently
		// dead. A clientless head's place is run_background's to give.
		if holder != win_watch_free && client_fd >= 0 {
			w.next_head(ext_fd)
		}
		return
	}
	// Field by field: the slot keeps its queue's buffer.
	w.watches[i].client_fd = slot_client
	w.watches[i].cont = cont
	w.watches[i].udata = udata
	if holder == win_watch_free || w.watches[i].queue.len == 0 {
		// Nobody else waits on it: the fd is what this watch says it is, also
		// for a head that watches its number again (a fd of its own may have
		// got a pooled one's number).
		w.watches[i].persistent = ev.persistent
	} else if ev.persistent {
		w.watches[i].persistent = true // sticky while others wait on the fd
	}
	ev.last_watched = ext_fd
	if client_fd >= 0 {
		// The deadline this watch asked for, for the park that follows (park).
		// A clientless watch has none: it waits as long as its fd does.
		w.park_fd = client_fd
		w.park_ms = ev.timeout_ms
	}
}

// arm_watch has the kernel report ext_fd once it is readable (or writable),
// in the place of the report it may still be due: that one is cancelled, and
// recognised as stale when it completes. Cancelled before the new poll starts:
// of two polls one thread has on one socket, Windows completes the first only.
// False when the kernel refuses the fd, which is closed then: the slot keeps
// the earlier poll, whose completion says so.
@[direct_array_access]
fn (mut w WinWorker) arm_watch(ext_fd int, writable bool) bool {
	mut op := if w.free_ops.len > 0 {
		w.free_ops.pop()
	} else {
		fresh := &WinOp{
			kind: win_op_watch
		}
		w.all_ops << fresh
		fresh
	}
	op.fd = ext_fd
	i := win_slot(ext_fd)
	if unsafe { w.watches[i].poll != nil } {
		iocp.cancel(w.afd, &w.watches[i].poll.ov)
	}
	if !w.poll(ext_fd, if writable { win_poll_writable } else { win_poll_readable }, mut op) {
		w.free_ops << op
		return false
	}
	w.watches[i].poll = op
	w.watches[i].writable = writable
	w.watches[i].gone = false
	return true
}

// disarm cancels the report ext_fd is due, if any (on_park_timeout).
@[direct_array_access; inline]
fn (mut w WinWorker) disarm(ext_fd int) {
	i := win_slot(ext_fd)
	if unsafe { w.watches[i].poll != nil } {
		iocp.cancel(w.afd, &w.watches[i].poll.ov)
		w.watches[i].poll = unsafe { nil }
	}
}

// close_watched closes a watched fd that is the runtime's to close, unless
// the app closed it already: its number may be another socket's by now. A
// report the fd was due completes with the close, stale.
@[direct_array_access; inline]
fn (mut w WinWorker) close_watched(ext_fd int) {
	i := win_slot(ext_fd)
	w.watches[i].poll = unsafe { nil }
	if !w.watches[i].gone {
		socket.close_socket(ext_fd)
	}
	w.watches[i].gone = false
}

// drop_watch ends the watch `client_fd` holds on ext_fd without resuming its
// request: the connection is closing, or the call that armed the watch did
// not park on it (.done/.close after watch_fd, a second watch).
//   • the client's own socket: only the watch goes; close_conn closes it;
//   • a request-owned fd (watch_fd) nobody else waits on: closed, so a
//     per-request socket does not leak;
//   • a caller-owned fd (watch_fd_persistent: a pooled connection), or one
//     others wait on too: left open and armed, and the watch stays in its
//     place as a tombstone. The reply still due on it is the continuation's
//     to consume, in order, when it arrives (run_orphan).
@[direct_array_access]
fn (mut w WinWorker) drop_watch(ext_fd int, client_fd int) {
	i := win_slot(ext_fd)
	if i >= w.watches.len {
		return
	}
	if w.watches[i].client_fd != client_fd {
		if w.watches[i].queue.len > 0 {
			w.orphan_queued(ext_fd, client_fd) // behind the head
		}
		return
	}
	if ext_fd != client_fd && (w.watches[i].persistent || w.watches[i].queue.len > 0) {
		w.watches[i].client_fd = win_watch_orphaned
		return
	}
	w.watches[i].client_fd = win_watch_free
	if ext_fd != client_fd {
		w.close_watched(ext_fd)
	}
}

// on_watch_event is a watched fd's report: resume the request parked on it.
// With several parked there, it may carry the replies of more than the first:
// each one that finishes gives its place to the next, which runs too, until
// one finds its reply not there yet and watches the fd again, or nobody is
// left (by the order of the queue, if the first reply is not there no later
// one is). One that waits for something else than what is reported does not run
// yet: the fd is armed for that (vanilla#445). A fd that failed is ready for
// all. A stale report changes nothing: its watch is over, or was armed again.
// One that says the app closed the fd resumes nobody either: like the other
// backends, which hear nothing of it, the worker leaves the waiters to their
// deadline, or to their clients.
@[direct_array_access]
fn (mut w WinWorker) on_watch_event(mut op WinOp) {
	ext_fd := op.fd
	events := op.poll.events
	i := win_slot(ext_fd)
	current := unsafe { voidptr(w.watches[i].poll) == voidptr(op) }
	w.free_ops << op
	if !current {
		return
	}
	w.watches[i].poll = unsafe { nil }
	if events & iocp.afd_local_close != 0 {
		w.watches[i].gone = true
		return
	}
	ready_err := events & win_poll_failed != 0
	w.drain_fd = ext_fd
	for {
		// Refused: the app closed the fd, nothing will come for this one. It
		// runs now, and finds out.
		if !ready_err && (events & iocp.afd_send != 0) != w.watches[i].writable
			&& w.arm_watch(ext_fd, w.watches[i].writable) {
			break
		}
		client_fd := w.watches[i].client_fd
		if client_fd >= 0 {
			mut cs := w.conns[win_slot(client_fd)]
			if unsafe { cs == nil } || cs.awaiting_fd != ext_fd {
				// Armed, but its request parked elsewhere, or not at all.
				w.next_head(ext_fd)
			} else {
				w.resume(client_fd, mut cs, ext_fd, ready_err)
			}
		} else if client_fd == win_watch_orphaned {
			w.run_orphan(ext_fd, ready_err)
		} else if client_fd == win_watch_background {
			w.run_background(ext_fd, ready_err)
		}
		// Whoever ran either watches the fd again (armed) or gave its place
		// to the next waiter, which has not run yet.
		if unsafe { w.watches[i].poll != nil } || w.watches[i].client_fd == win_watch_free {
			break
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
// was disarmed before the continuation ran (on_park_timeout) and is the
// continuation's to close; the client's own socket only loses the watch.
@[direct_array_access; inline]
fn (mut w WinWorker) leave_watch(ext_fd int, fd int, timed_out bool) {
	i := win_slot(ext_fd)
	if w.watches[i].client_fd != fd {
		if timed_out {
			w.orphan_queued(ext_fd, fd) // it timed out behind the head
		}
		return // otherwise not this park's any more
	}
	if timed_out && ext_fd != fd && (w.watches[i].persistent || w.watches[i].queue.len > 0) {
		w.watches[i].client_fd = win_watch_orphaned
	} else {
		w.next_head(ext_fd)
	}
}

// resume runs the continuation of the request parked on ext_fd, now that it
// is ready (or failed: ready_err) or that the park's deadline passed
// (on_park_timeout), and settles its step as the other backends do:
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
fn (mut w WinWorker) resume(fd int, mut cs WinConn, ext_fd int, ready_err bool) {
	// The watch stays in its slot while the continuation runs, so a watch on
	// ext_fd from it is that slot's re-arm.
	i := win_slot(ext_fd)
	mut cont := w.watches[i].cont
	mut udata := w.watches[i].udata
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
		if w.watches[i].client_fd != fd {
			// Parked behind the head of ext_fd's queue: every waiter has its
			// own deadline.
			slot := w.queued_slot(ext_fd, fd)
			cont = w.watches[i].queue[slot].cont
			udata = w.watches[i].queue[slot].udata
		}
	}
	// No file from a continuation: nothing takes the core.queue_file slot
	// after one, so a region it queued would follow the next handler's
	// response, another client's. The gate is closed around the call:
	// queue_file refuses, and the continuation writes its body itself.
	core.set_queue_file_allowed(false)
	if w.watches[i].client_fd == fd {
		// The head's run. Not a waiter's behind it, whose park timed out: a
		// watch it makes on ext_fd for another caller queues.
		w.run_src = ext_fd
	}
	w.watch_tried = false
	step := call_wake(cont, mut cs.write_buf, ext_fd, ready_err, udata, w.state, mut event_loop)
	w.run_src = -1
	core.set_queue_file_allowed(true)
	mut armed := event_loop.last_watched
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
	} else if step != .suspend && !timed_out && w.watches[i].queue.len > 0
		&& w.watches[i].client_fd == fd {
		// It watched ext_fd again, yet is done: with others waiting behind it,
		// it read its own reply and the next one is theirs, so it gives its
		// place up instead of leaving a tombstone that would take that reply.
		w.next_head(ext_fd)
		armed = -1
	}
	if step == .suspend && armed >= 0 {
		w.park(mut cs, armed)
		// A parked request that keeps appending to a client that does not
		// read is cut off: no next request is there to hold back.
		if w.end_burst(fd, mut cs) && win_pending_own(cs) > core.max_pending_write_bytes {
			w.close_conn(fd, mut cs)
		}
		return
	}
	if armed >= 0 {
		w.drop_watch(armed, fd)
	}
	if step != .done {
		w.begin_close(mut cs)
		w.end_pass(fd, mut cs)
		return
	}
	w.go_on(fd, mut cs)
}

// go_on serves what was buffered behind a park, or behind a file region
// (file_first), now that it is over, and has the connection read on.
fn (mut w WinWorker) go_on(fd int, mut cs WinConn) {
	if w.dispatch(fd, mut cs) && cs.awaiting_fd < 0 && !cs.held && !cs.close_after_flush {
		if cs.eof && !cs.flush_asked {
			// The peer half-closed during the park: everything it sent is
			// answered now, and nothing more can come. With parts to send
			// (takeover_eof) the connection stays for them.
			w.begin_close(mut cs)
		} else if !cs.eof && cs.tls != win_tls_plain {
			// No notice comes for what the session took in before the wait
			// (tls_windows.c.v), so ask it now.
			w.serve(fd, mut cs, -1)
			return
		}
	}
	w.end_pass(fd, mut cs)
}

// run_orphan runs the continuation of the tombstone at the head of ext_fd's
// queue: its request parked there and is over (its client left, or its park
// timed out), but the reply still due on that fd has arrived (or the fd
// failed) and must be consumed, so the connection stays in step for the next
// request. The run answers no one: it is told so (event_loop.orphaned()),
// what it appends is discarded, and event_loop.client_fd names no connection
// (win_watch_orphaned, which marks the run's own watches:
// register_orphan_watch). The tombstone keeps its place while it runs. If it
// suspends having watched the fd again (the reply came in part), or having
// watched nothing at all (the fd is then armed again for it, as epoll's
// registration stays), it stays; otherwise it is done with the fd (finished,
// stepped to another fd or tried to, or the fd failed), and the next waiter
// takes its place.
// Out of line: tombstones are rare.
@[direct_array_access; noinline]
fn (mut w WinWorker) run_orphan(ext_fd int, ready_err bool) {
	i := win_slot(ext_fd)
	cont := w.watches[i].cont
	udata := w.watches[i].udata
	unsafe {
		w.scratch.len = 0
	}
	mut event_loop := core.EventLoop{
		client_fd: win_watch_orphaned
		loop_fd:   int(u64(w.port))
		reactor:   unsafe { voidptr(w) }
		register:  iocp_async_register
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
			&& w.watches[i].client_fd == win_watch_orphaned
			&& w.arm_watch(ext_fd, w.watches[i].writable) {
			return
		}
	}
	if w.watches[i].client_fd == win_watch_orphaned {
		w.next_head(ext_fd)
	}
}

// sweep_timeouts reaps every connection whose deadline passed (w.now). A read
// deadline sends 408 only when part of a request is buffered and the 408 is
// the next response on the wire; an idle wait, a peer that never spoke, or a
// request stuck behind a response still being sent closes silently, and so
// does a taken-over connection stalled mid-frame (it no longer speaks HTTP). A
// parked request has no read deadline (update_read_deadline) and its park
// deadline is not swept (park_deadline_windows.c.v); the write deadline of what
// it already appended still applies, and closing ends its watch.
@[direct_array_access]
fn (mut w WinWorker) sweep_timeouts() {
	now := w.now
	for i in 0 .. w.conns.len {
		mut cs := w.conns[i]
		if unsafe { cs == nil } {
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
				&& at_boundary && cs.tls == win_tls_plain {
				response.send_status_408_response(cs.fd)
			}
			w.close_conn(cs.fd, mut cs)
		} else if cs.write_deadline > 0 && now > cs.write_deadline {
			w.close_conn(cs.fd, mut cs)
		}
	}
}
