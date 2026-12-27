module backend_epoll

// Per-connection state for the epoll worker, plain HTTP and HTTPS alike: the
// persistent buffers, the batched flush/EPOLLOUT machinery, sendfile
// streaming and the timeout sweep. The request-serving loop that drives it
// lives in async_linux.c.v (handle_readable / drain_requests / serve_conn);
// what TLS adds (the handshake, record I/O through Mbed TLS or kTLS) lives in
// tls_conn_linux.c.v, behind conn_recv / conn_send.
//
// Shared-nothing hot path modeled on the fastest HTTP/1.1 servers
// (see docs/PERF_GAP_ANALYSIS.md):
//   • persistent per-connection buffers — every connection owns a reused read
//     buffer (8 KiB) and write buffer (16 KiB) for its whole lifetime; no
//     per-event allocation, no per-request free;
//   • flat fd-indexed state table — O(1) lookup, no hashing;
//   • HTTP/1.1 pipelining — one EPOLLIN burst may carry many requests; every
//     complete request is parsed and answered into the write buffer, leftover
//     partial bytes are compacted to the front, and the whole batch goes out
//     in ONE send;
//   • backpressure — a batch that can't be sent in one go is parked and
//     drained on EPOLLOUT (write_timeout guarded), never truncated; with more
//     than core.max_pending_write_bytes waiting, the peer's next request is
//     neither read nor served until all of it is out.
import core
import epoll
import http1_1.response
import sync.stdatomic
import time
import tls

#include <errno.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/epoll.h>
#include <sys/sendfile.h>
#include <unistd.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_write(fd int, buf voidptr, count u64) int

// recv/send were inherited from server.c.v while this lived in that module;
// now in backend_epoll they must be declared here.
fn C.vanilla_recv(__fd int, __buf voidptr, __n u64, __flags int) int
fn C.shutdown(sockfd int, how int) int
fn C.vanilla_send(__fd int, __buf voidptr, __n u64, __flags int) int
fn C.vanilla_memmove(__dest voidptr, __src voidptr, __n u64) voidptr

// sendfile(2): copy bytes from a file fd straight to the socket inside the
// kernel (no userspace bounce). With a non-NULL offset the kernel advances it
// and leaves the file's own position untouched, so ONE shared fd is safe to
// send from many connections/threads at once. core.append_file_region (pread)
// is the userspace fallback, used when the file body must go out as bytes
// because a pipelined response must follow it in order.
fn C.vanilla_sendfile(out_fd int, in_fd int, offset &i64, count u64) i64

// Bound a single sendfile(2) call so one connection can't monopolize the worker;
// the remainder streams on the next writable edge.
const sm_sendfile_chunk = 1024 * 1024
// The largest file region read into write_buf ahead of a pipelined request's
// answer (file_ahead), and the most that may wait in it then.
const small_file_max = 64 * 1024
const small_files_wait_max = core.max_pending_write_bytes / 8
const read_buf_cap = 8 * 1024
const write_buf_cap = 16 * 1024
const conn_table_min = 1024

// buf_view returns a non-owning []u8 window over `buf[start..start+length]` WITHOUT
// going through `array.slice()`. V's slice() does unconditional slice-aliasing
// bookkeeping per call — `mark_buffer_has_slices()` (computes the malloc header,
// sets a flag) plus the flag/`data_header` churn — which a profile shows is ~20% of
// the plaintext hot path's instructions, yet is pure waste here: read_buf is
// manually managed (grown via grow_cap, compacted via memmove, len reset — never
// `array.delete`d with a live slice), so nothing ever consults `has_slices`. The
// window shares read_buf's backing and is read-only and short-lived (the parser /
// the request handler consume it before the next recv can move read_buf). Clearing
// `.managed` makes it non-owning: it is never freed, and a sub-slice taken from it
// by a handler also skips the marking. Compiles to a struct-copy + 3 field stores
// (no allocation, no clone) — verified in the emitted C.
@[inline]
fn buf_view(buf []u8, start int, length int) []u8 {
	mut v := unsafe { buf }
	unsafe {
		v.data = &u8(buf.data) + start
		v.len = length
		v.cap = length
		v.flags.clear(.managed)
	}
	return v
}

// conn_recv reads from a client connection with recv(2)'s contract: the byte
// count, 0 at the end of the stream, or -1 with errno set (EAGAIN: nothing
// more for now). A TLS connection reads through tls_recv (Mbed TLS, or a kTLS
// socket); a plain one is the syscall, one predictable branch away.
@[inline]
fn conn_recv(mut cs ConnState, fd int, ptr &u8, len int) int {
	if cs.tls != tls_plain {
		return tls_recv(mut cs, fd, ptr, len)
	}
	return C.vanilla_recv(fd, ptr, u64(len), 0)
}

// conn_send writes to a client connection with the contract of send(2) with
// MSG_NOSIGNAL: the byte count, or -1 with errno set (EAGAIN: the socket is
// full). A TLS connection writes through tls_send.
@[inline]
fn conn_send(mut cs ConnState, fd int, ptr &u8, len int) int {
	if cs.tls != tls_plain {
		return tls_send(mut cs, fd, ptr, len)
	}
	return C.vanilla_send(fd, ptr, u64(len), C.MSG_NOSIGNAL)
}

// A request whose framed size exceeds this is STREAMED, not buffered: the head
// is answered and the body is drained (recv'd into the fixed buffer and
// discarded) instead of growing read_buf into a multi-MB scanned block — the
// difference between buffering a 20 MiB upload and handling it in O(buffer)
// memory. Realistic request bodies (JSON, form posts) stay well under this and
// take the normal buffered path; only large uploads drain, and their handlers
// answer by Content-Length (request_parser.HttpRequest.content_length).
const sm_stream_body_above = 1024 * 1024

// What one event of a closing connection reads and drops at most
// (discard_while_closing), so that a client which sends without a pause does not
// keep the worker from every other connection.
const discard_most = 64 * 1024
// What the last read before a close may drop beyond that (end_staged_close), for
// all the connections that the worker closes in one pass together: a single
// socket's receive buffer can hold as much, but hundreds of them may not hold the
// worker in turn.
const discard_last = 32 * 1024 * 1024

// ConnState is allocated once per connection (on its first event) and reused
// until the connection closes. The buffers keep their capacity across
// requests: read_buf accumulates request bytes across edges, write_buf
// accumulates response bytes until they are flushed in one send.
struct ConnState {
mut:
	read_buf       []u8 // persistent request buffer; len = bytes buffered
	write_buf      []u8 // persistent response buffer; [write_off..len) pending
	write_off      int
	read_deadline  u64 // monotonic ns; >0 while a request is mid-read (read_timeout) — from accept for the first one
	write_deadline u64 // monotonic ns; >0 while response bytes wait to go out (begin_write_wait): write_timeout, or no_write_deadline
	// Deferred file body to stream with sendfile(2) AFTER write_buf drains (a
	// handler appended its headers to write_buf and handed the body off via
	// core.queue_file). file_fd is BORROWED (the asset table owns it) and is
	// never closed here; file_off is advanced by the kernel as bytes go out.
	file_fd        int = -1
	file_off       i64
	file_remaining i64
	// >0 while a large request body is being streamed (drained + discarded): the
	// head was already answered, this many body bytes are still to be consumed
	// off the socket before the connection is ready for its next request.
	body_drain i64
	// The external fd this connection is parked on while awaiting a watch
	// (-1 = not parked). Lets the worker tear the watch down if the client
	// closes mid-await.
	awaiting_fd int = -1
	// The connection is closing (begin_close): a .close step, an error response,
	// or a reply owed to a client that half-closed (RFC 9112 §9.6, issue #103).
	// What is appended still goes out, then the connection closes — flush_batch
	// or handle_writable_plain, whichever sends the last byte — and nothing more
	// is served meanwhile (handle_readable discards what the client sends).
	close_after_flush bool
	// The last byte is out and the server's side has ended: the connection waits
	// for its client's end, or its time (close_drained). park_timer is then that
	// time's.
	fin_sent bool
	// Set once a 100 Continue interim response has been sent for the request
	// currently mid-read, so a peer that sends `Expect: 100-continue` and dribbles
	// its body across edges is prompted exactly once (RFC 9110 §10.1.1). It refers
	// to the request at the head of read_buf: cleared when that request completes
	// (drain_requests consumed it, or its streamed body finished), so the next
	// Expect request on a keep-alive connection gets its own 100.
	sent_100 bool
	// tls is how the connection's bytes move (tls_plain for plain HTTP; see
	// tls_conn_linux.c.v): beside the flags above, in what was their padding,
	// so the readable edge's check costs no extra cache line.
	tls u8
	// no_sendfile: sendfile(2) cannot reach this connection (a userspace-TLS
	// one, or a kTLS socket that refused it), so a queued file region goes out
	// as bytes (tls_file_chunk). Never set on a plain connection.
	no_sendfile bool
	// held: a connection whose file region did not fit the socket when something
	// was due behind it (its next request, a 100 Continue, a 413), or one with
	// more than core.max_pending_write_bytes waiting when its next request was
	// (send_file_first). It reads and answers nothing meanwhile (handle_readable):
	// the worker loop serves it again once all that is out.
	held bool
	// write_counted: a response waits to go out, and holds a count of the
	// worker's in-flight counter (count_response).
	write_counted bool
	// fin: an event said that the client's FIN is in (EPOLLRDHUP). No other
	// event will: a request that parks after it asks here (fin_while_parked).
	fin bool
	// drain_waits: its wake fn answered .shutdown with .suspend, so it holds a
	// count of the worker's in-flight counter until it closes (deliver_wake).
	drain_waits bool
	// flush_fd: its fd, when its wake fn is due .flushed once nothing waits to
	// go out (wake_on_flush_conn); else -1. flush_queued: it has its note in
	// PlainState.flush_q, one at most.
	flush_fd     int = -1
	flush_queued bool
	// eof: the client ended its side, and a taken-over connection stays open
	// for what it said it still has to send (takeover_eof).
	eof bool
	// stranded: one of its waits was on a fd the app closed, so it closes at
	// the end of this loop iteration (strand_wait, is_over).
	stranded bool
	// The conn-mode seam (issue #136): nil (the default) means the HTTP/1.1
	// state machine drives this connection — the hot path pays exactly one
	// predictable nil-check in handle_readable. Set (via core.queue_takeover
	// from an upgrade handler, e.g. RFC 6455 `Upgrade: websocket`) it is the
	// ConnHandler every subsequent readable burst is fed to instead; the read
	// buffer, batched flush, EPOLLOUT backpressure and timeout machinery are
	// all reused unchanged. takeover_state is the caller's per-connection
	// protocol state, handed back on every call, never inspected here.
	takeover       core.ConnHandler = unsafe { nil }
	takeover_state voidptr
	// conn_id is the connection's identity (core.EventLoop.conn_id), drawn
	// when its state is made (state_create): read once per burst, beside the
	// hot fields.
	conn_id u64
	// The reaping fields below sit after the hot ones and leave the per-burst
	// layout alone: with idle_timeout_ms off the request path never reads
	// them (the per-recv idle check is gated on the worker's idle budget).
	// monotonic ns; >0 while the connection waits for the first byte of a
	// request: a keep-alive connection at rest after a response, or a new one
	// when read_timeout_ms is 0. Expiry closes silently.
	idle_deadline u64
	// While body_drain > 0: where the output held for the streamed request
	// starts in write_buf (start_body_drain). Everything before it answers
	// earlier requests.
	drain_off int
	// On a connection that is parked or taken over: where the bytes that were in
	// write_buf by then end (drain_requests, install_takeover). 0 once write_buf
	// is emptied. For pending_own.
	http_end int
	// On a taken-over connection that is parked: where the bytes its ConnHandler
	// has not consumed yet start in read_buf (drain_takeover). 0 otherwise.
	read_off int
	// While bytes wait to go out: where the last response in write_buf ends,
	// and how much of write_buf had been told apart by then (count_response).
	// resp_seen goes back to 0 whenever write_buf is emptied.
	resp_end  int
	resp_seen int
	// While parked with a deadline (park_conn): this connection's entry in
	// PlainState.timers, -1 when none is armed. Kept in step by the heap.
	park_timer int = -1
	// Its subscription (vanilla#230, push_linux.c.v): the wake fn (nil = not
	// subscribed) and its state, and the entry of its wake_after timer in
	// PlainState.timers (-1 = none).
	wake_fn    core.WakeFn = unsafe { nil }
	sub_state  voidptr
	wake_timer int = -1
	// Its open watch_fd_stream waits (stream_watch_linux.c.v), in no order. The
	// buffer stays with the state for its next connection.
	streams []StreamWait
	// TLS only (tls_conn_linux.c.v): the length a userspace write that
	// returned WANT_WRITE must be retried with (0 = none pending), and the
	// session (zero for a plain connection, and until a TLS connection's
	// first event).
	tls_pend int
	// tls_ending: a closing TLS connection sent its last byte, and the end of its
	// session waits for room in the socket (tls_end).
	tls_ending bool
	sess       tls.Session
}

// PlainState is the per-worker connection table. `parked` counts armed
// deadlines (read, write and idle), so a worker with nothing armed never
// wakes for a sweep. With a read or idle timeout set, every open connection
// normally carries one (from accept on), except while it is parked on a watch
// or taken over; the sweep itself is rate-limited to sweep_interval_ms().
pub struct PlainState {
mut:
	conns []&ConnState
	// free_conns is a per-worker free-list of retired ConnStates, each keeping its
	// 8K read_buf + 16K write_buf. close_conn resets a connection and pushes it
	// here instead of freeing; state_for pops from here instead of allocating.
	// Under -gc none, freeing + re-allocating those buffers on every reconnect
	// (load generators churn tens of thousands of connections per run) leaves
	// retained allocator arena that grows RSS run-over-run — pooling bounds memory
	// to the worker's peak concurrent connection count. Per-worker: no locking.
	free_conns []&ConnState
	parked     int
	// Resolved once per worker from Limits (0 = off): the accept-time read
	// budget and the keep-alive idle budget (Limits.idle_ms()), in ns.
	read_ns u64
	idle_ns u64
	// The batch clock: read once per worker loop iteration, and only when a
	// timeout is configured. Every deadline armed or checked in that batch
	// uses it, so the request path never reads the clock itself.
	now        u64
	next_sweep u64 // monotonic ns; the sweep scans the table only once now >= this
	// turn_sent is what the connection being served sent ahead of its next requests
	// (file_ahead) since serve_conn began, over all the reads of its burst.
	turn_sent i64
	// The listener's local address, set once at startup: an untagged
	// leftover fd is detached only if it is not a socket accepted on it
	// (leftover_fd). listen_port is its TCP port; listen_uds is set for an
	// AF_UNIX listener instead.
	listen_port int
	listen_uds  bool
	// The worker's watch reactor, so close_conn can tear a parked connection's
	// watch down on every close path (see close_conn).
	reactor &Reactor = unsafe { nil }
	// This worker's in-flight counter (one of Server.inflight), set by
	// process_events_plain before it serves anything. A connection parked on
	// a watch holds one count until it resumes or closes (park_conn), so
	// Server.shutdown() waits for parked requests, not only running ones.
	inflight &core.Counter = unsafe { nil }
	// The server's count of open connections, set with inflight: a watch
	// registration that finds a request parked on a closed fd's slot closes
	// that connection (Reactor.retire_stale), with no other way to the count.
	active_conns &core.Counter = unsafe { nil }
	// close_seq counts this worker's closes (mark_stale: connections and the
	// watch fds it tears down); closed_at[fd] is its value at fd's last close
	// (grown on demand), and batch_seq its value when the current batch of
	// events began (closed_in_batch). The birth queue's entries carry it too
	// (drain_births).
	close_seq u64
	batch_seq u64
	closed_at []u64
	// With accept-time births on (a read or idle timeout is set), accepted
	// connections are handed over by the accept thread through births_q (see
	// BirthQueue).
	births_q &BirthQueue = unsafe { nil }
	// Park deadlines (park_deadline_linux.c.v): Limits.park_timeout_ms in ns
	// (0 = no default deadline), and the min-heap of the deadlines armed on
	// parked connections. The heap has its own clock and its own term in the
	// wait timeout, so it works with no other timeout set.
	park_ns u64
	timers  []ParkTimer
	// Subscriptions (push_linux.c.v): the worker's mailbox (mailbox_linux.c.v),
	// whether it has a ring (posts on) and whether it is armed (its eventfd is
	// in this epoll), the .closed notifications due at the end of this loop
	// iteration (reused, never shrunk), the pending-write bound of a pushed
	// connection, whether .shutdown was delivered, and the subscriptions made
	// since that are due one too.
	mbox           &Mailbox = unsafe { nil }
	posts          bool
	mbox_armed     bool
	closed_q       []ClosedNote
	flush_q        []FlushNote // connections to look at for .flushed (notify_flushed), reused as closed_q is
	has_notes      bool        // closed_q or flush_q has some: the one check an iteration without any pays
	push_watermark int
	shutdown_seen  bool
	late_shutdown  []LateShutdown
	// tls_cfg is the server's TLS config, nil for plain HTTP. An HTTPS
	// server's connections start with their handshake (state_create).
	tls_cfg &tls.Config = unsafe { nil }
	// The connection identities this worker hands out (take_conn_id):
	// next_conn_id up to end_conn_id, a block of conn_ids.
	next_conn_id u64
	end_conn_id  u64
}

// conn_ids is where every epoll worker of every server in the process takes
// its connection identities (core.EventLoop.conn_id), conn_id_block at a
// time: they are unique in the process, and this shared counter costs one
// atomic add per conn_id_block connections a worker makes.
const conn_ids = &core.Counter{}

const conn_id_block = 1 << 16

// take_conn_id is the identity of a connection whose state is being made:
// the next of this worker's block, never 0. A worker whose block is used up
// takes the next one from conn_ids. Only state_create calls it, once per
// connection, never per request.
@[inline]
fn (mut st PlainState) take_conn_id() u64 {
	if st.next_conn_id == st.end_conn_id {
		mut ids := unsafe { conn_ids }
		// The new total: this block is the conn_id_block values up to it.
		end := u64(stdatomic.add_i64(&ids.n, conn_id_block)) + 1
		st.next_conn_id = end - u64(conn_id_block)
		st.end_conn_id = end
	}
	id := st.next_conn_id
	st.next_conn_id++
	return id
}

// birth_queue_cap is the capacity of a worker's BirthQueue (a power of two).
// When it is full the accept thread falls back to an EPOLLOUT registration.
const birth_queue_cap = 4096

// BirthQueue hands accepted connections from the accept thread to one plain
// worker when accept-time births are on (a read or idle timeout is set), so
// the worker learns about a connection that never sends a byte — and arms its
// accept-time deadline — without an epoll event of its own. (Registering the
// fd for EPOLLOUT does that too, but a new socket is writable at once, so the
// edge wakes a sleeping worker a second time for every connection.) Single
// producer (the accept thread), single consumer (the worker, at the start of
// each loop iteration, so a connection queued before that pass is born with
// its accept time before its first event is handled). A worker with nothing
// armed first waits one bounded sweep interval; only when that runs out with
// no event, no birth and no signal does it announce a sleep with no timeout,
// and only then does a push wake it through its eventfd — so connection churn
// does not pay that wake.
// Each entry also carries the worker's close_seq as the
// accept thread read it BEFORE registering the fd: a close of that connection
// can only come later and stamps a larger value, so the worker can tell an
// entry whose connection it has already closed — its number possibly reused
// by another connection or fd — from a live one.
@[heap]
struct BirthQueue {
mut:
	head      u64 // next entry the worker reads (written by the worker)
	pad0      [56]u8
	tail      u64 // next entry the accept thread writes (written by the accept thread)
	pad1      [56]u8
	close_seq u64 // the worker's close_seq, published for the accept thread
	pad2      [56]u8
	sleeping  u64 // 1 while the worker is about to block with no timeout (written by the worker)
	pad3      [56]u8
	wake_fd   int = -1 // an eventfd in the worker's epoll: the accept thread writes it to wake a sleeping worker
	fds       [birth_queue_cap]int
	seqs      [birth_queue_cap]u64
	accepted  [birth_queue_cap]u64 // monotonic ns of the accept: the connection's clock starts there
}

// has_room is called by the accept thread (the only producer, so the room can
// only grow until its push).
@[inline]
fn (q &BirthQueue) has_room() bool {
	return stdatomic.load_u64(&q.tail) - stdatomic.load_u64(&q.head) < birth_queue_cap
}

// push appends fd (accept thread; after has_room). seq is the worker's
// close_seq read before fd was registered in its epoll, accepted_ns the
// accept time. A worker that announced it is about to sleep with no timeout
// is woken through its eventfd: it stores `sleeping` and then re-checks the
// tail, while this stores the tail and then checks `sleeping` (both seq_cst),
// so at least one of them sees the other and the entry is never stranded.
@[direct_array_access; inline]
fn (mut q BirthQueue) push(fd int, seq u64, accepted_ns u64) {
	t := stdatomic.load_u64(&q.tail)
	i := int(t & (birth_queue_cap - 1))
	q.fds[i] = fd
	q.seqs[i] = seq
	q.accepted[i] = accepted_ns
	stdatomic.store_u64(&q.tail, t + 1) // publishes the entry
	if stdatomic.load_u64(&q.sleeping) != 0 {
		one := u64(1)
		C.vanilla_write(q.wake_fd, &one, 8)
	}
}

// drain_births gives a birth (state + accept-time deadline) to every queued
// connection that is still unborn: not closed since it was queued (its close
// would have stamped a larger close_seq) and without state yet (a connection
// that sent something first was already born by its first event). No syscall.
@[direct_array_access]
fn drain_births(mut st PlainState) int {
	mut q := st.births_q
	h := q.head // only this worker writes head
	t := stdatomic.load_u64(&q.tail)
	if h == t {
		return 0
	}
	mut born := 0
	for n := h; n < t; n++ {
		i := int(n & (birth_queue_cap - 1))
		fd := q.fds[i]
		if fd < st.closed_at.len && st.closed_at[fd] > q.seqs[i] {
			continue // closed since queued: stale
		}
		if fd < st.conns.len && unsafe { st.conns[fd] != nil } {
			continue // already born
		}
		conn_birth(fd, q.accepted[i], mut st) // the clock started at accept
		born++
	}
	stdatomic.store_u64(&q.head, t)
	return born
}

// birth_queue_pending is the worker's last look before an unbounded wait:
// it announces the sleep, then re-checks for entries (see push).
@[inline]
fn birth_queue_pending(mut q BirthQueue) bool {
	stdatomic.store_u64(&q.sleeping, 1)
	if stdatomic.load_u64(&q.tail) != q.head {
		stdatomic.store_u64(&q.sleeping, 0)
		return true
	}
	return false
}

// tick reads the batch clock (see PlainState.now).
@[inline]
fn (mut st PlainState) tick() {
	st.now = time.sys_mono_now()
}

// new_plain_state returns an empty PlainState, its tables at conn_table_min
// fds (they grow by doubling as higher fds arrive): one per worker,
// built on that worker's thread.
pub fn new_plain_state() PlainState {
	return PlainState{
		conns:     []&ConnState{len: conn_table_min, init: unsafe { nil }}
		closed_at: []u64{len: conn_table_min}
	}
}

// closed_in_batch reports whether fd was closed (mark_stale) during the
// current batch of events: any later event for it in the same batch is stale
// — it describes the registration that close removed. One compare when the
// batch closed nothing (the common case). Births on or off alike.
@[direct_array_access; inline]
fn (st &PlainState) closed_in_batch(fd int) bool {
	return st.close_seq > st.batch_seq && fd < st.closed_at.len && st.closed_at[fd] > st.batch_seq
}

// mark_stale stamps fd, which the worker is about to close (a connection, or
// a watch fd it tears down): events for fd that the current batch already
// collected describe the registration the close removes (closed_in_batch
// drops them), and so do birth-queue entries queued before (drain_births).
// Published BEFORE the close frees the number: the accept thread reads it
// after accept() returns that number again. A plain store: an indexed
// assignment compiles to a generic element copy.
@[direct_array_access; inline]
fn (mut st PlainState) mark_stale(fd int) {
	if fd >= st.closed_at.len {
		st.grow_closed_at(fd)
	}
	st.close_seq++
	unsafe {
		*(&u64(st.closed_at.data) + fd) = st.close_seq
	}
	if st.births_q != unsafe { nil } {
		stdatomic.store_u64(&st.births_q.close_seq, st.close_seq)
	}
}

// grow_closed_at is mark_stale's slow path: doubles the stamp table past fd.
@[direct_array_access; noinline]
fn (mut st PlainState) grow_closed_at(fd int) {
	mut new_len := if st.closed_at.len > 0 { st.closed_at.len } else { conn_table_min }
	for new_len <= fd {
		new_len *= 2
	}
	mut stamps := []u64{len: new_len}
	for i in 0 .. st.closed_at.len {
		stamps[i] = st.closed_at[i]
	}
	st.closed_at = stamps
}

// state_for returns the connection state for fd, creating it (with its
// persistent buffers) on first use. The table grows by doubling, so fd
// indexing stays O(1) with no hashing.
// state_for returns the connection state for fd, creating it on first use.
// The lookup is the hot path (every event of an established connection) and
// stays small enough to inline at both callers; creating one is not
// (state_create).
@[direct_array_access; inline]
fn state_for(mut st PlainState, fd int) &ConnState {
	if fd < st.conns.len {
		cs := st.conns[fd]
		if unsafe { cs != nil } {
			return cs
		}
	}
	return state_create(mut st, fd)
}

// buf_caps is what a connection's read and write buffers start with.
@[inline]
fn (st &PlainState) buf_caps() (int, int) {
	if st.tls_cfg == unsafe { nil } {
		return read_buf_cap, write_buf_cap
	}
	return tls_read_buf_cap, tls_write_buf_cap
}

// new_state allocates a connection's state and its two buffers. Both stay in
// no-scan GC blocks across growth, with no flag to set: they are pointer-free
// `[]u8`, so under the default GC V allocates them with the no-scan constructor,
// which sets `.noscan_data`, and grow_cap keeps it. Thousands of big scanned
// per-conn buffers at high keep-alive conn counts would make GC scanning the
// bottleneck (the "static cliff"); see the same note in io_uring_linux.c.v.
fn new_state(st &PlainState) &ConnState {
	read_cap, write_cap := st.buf_caps()
	return &ConnState{
		read_buf:  []u8{len: 0, cap: read_cap}
		write_buf: []u8{len: 0, cap: write_cap}
	}
}

// state_create is state_for's slow path: it grows the table and takes a
// pooled ConnState or allocates one. Kept out of line so the event loop's hot
// code stays compact.
@[direct_array_access; noinline]
fn state_create(mut st PlainState, fd int) &ConnState {
	if fd >= st.conns.len {
		mut new_len := st.conns.len
		for new_len <= fd {
			new_len *= 2
		}
		mut grown := []&ConnState{len: new_len, init: unsafe { nil }}
		for i in 0 .. st.conns.len {
			grown[i] = st.conns[i]
		}
		st.conns = grown
	}
	if unsafe { st.conns[fd] == nil } {
		// Reuse a retired ConnState (buffers retained, fields reset by close_conn)
		// before allocating — see PlainState.free_conns.
		mut cs := unsafe { &ConnState(nil) }
		if st.free_conns.len > 0 {
			cs = st.free_conns.pop()
		} else {
			cs = new_state(st)
		}
		if st.tls_cfg != unsafe { nil } {
			cs.tls = tls_handshake // HTTPS: the handshake comes first
		}
		cs.conn_id = st.take_conn_id()
		st.conns[fd] = cs
	}
	return st.conns[fd]
}

// park_conn parks cs on the watched ext_fd (awaiting_fd), and unpark_conn
// takes it off. They are the only writers of awaiting_fd (close_conn
// unparks too), so this worker's
// in-flight counter holds exactly one count per parked connection: from
// the park until its continuation resumes it, or until it closes (client
// gone, error, timeout). Server.shutdown() then drains parked requests
// too. A continuation that re-parks the connection (a multi-step chain) is
// unparked and parked again inside on_watch_ready, whose own count covers
// the gap. One uncontended atomic per park and per resume (the counter is
// this worker's, on its own cache line); a request that never parks pays
// nothing.
//
// They also arm and cancel the park's deadline (vanilla#200): timeout_ms is
// the one the watch_fd* call that armed the watch asked for (EventLoop.
// timeout_ms; 0 = Limits.park_timeout_ms, < 0 = none). With neither set, as
// by default, that is one compare per park and per resume.
@[inline]
fn park_conn(mut st PlainState, mut cs ConnState, fd int, ext_fd int, timeout_ms int) {
	if cs.awaiting_fd < 0 {
		stdatomic.add_i64(&st.inflight.n, 1)
	}
	cs.awaiting_fd = ext_fd
	if timeout_ms != 0 || st.park_ns != 0 {
		st.arm_park_timer(mut cs, fd, timeout_ms)
	}
}

@[inline]
fn unpark_conn(mut st PlainState, mut cs ConnState) {
	if cs.awaiting_fd >= 0 {
		cs.awaiting_fd = -1
		stdatomic.add_i64(&st.inflight.n, -1)
		if cs.park_timer >= 0 {
			st.cancel_park_timer(mut cs)
		}
	}
}

// client_in is the epoll mask of a client connection. EPOLLRDHUP brings no
// event of its own: it makes the one that reports the client's FIN say so,
// which a userspace TLS session has to be told (tls_on_readable), and a parked
// request too (fin_while_parked).
@[inline]
fn client_in() u32 {
	return u32(C.EPOLLIN) | u32(C.EPOLLRDHUP) | u32(C.EPOLLET)
}

// no_write_deadline is ConnState.write_deadline of bytes that wait to go out
// with no time limit: a moment that never comes.
const no_write_deadline = max_u64

// begin_write_wait: the connection has bytes that cannot go out yet, because
// its socket is full (park_write), or because they are the reply to an upload
// whose body is still arriving (start_body_drain).
@[inline]
fn begin_write_wait(mut st PlainState, mut cs ConnState) {
	if cs.write_deadline == 0 {
		cs.write_deadline = no_write_deadline
	}
	count_response(mut st, mut cs)
}

// count_response holds one count of the worker's in-flight counter while bytes
// of a response wait to go out, so that Server.shutdown() waits for them
// (#422), and gives it back once the last of them is out. What waits behind it
// was written by a wake fn, and the drain does not wait for that. Call it
// wherever bytes are left waiting: what was appended since its last run is a
// response's, because deliver_wake moves resp_seen past what its wake fn wrote.
@[noinline]
fn count_response(mut st PlainState, mut cs ConnState) {
	if cs.write_buf.len > cs.resp_seen {
		cs.resp_seen = cs.write_buf.len
		cs.resp_end = cs.write_buf.len
	}
	waits := cs.write_off < cs.resp_end || cs.file_remaining > 0 || cs.tls_ending
	if waits != cs.write_counted {
		cs.write_counted = waits
		stdatomic.add_i64(&st.inflight.n, if waits { i64(1) } else { i64(-1) })
	}
}

// end_write_wait: nothing waits any more, because all of it is out or the
// connection closes. A connection whose bytes all went out at once pays the
// one compare.
@[inline]
fn end_write_wait(mut st PlainState, mut cs ConnState) {
	if cs.write_deadline == 0 {
		return
	}
	if cs.write_deadline != no_write_deadline {
		st.parked--
	}
	cs.write_deadline = 0
	cs.resp_seen = 0
	if cs.flush_fd >= 0 {
		st.queue_flushed(mut cs)
	}
	if cs.write_counted {
		cs.write_counted = false
		stdatomic.add_i64(&st.inflight.n, -1)
	}
}

// park_write arms the write deadline (once) and subscribes the fd to EPOLLOUT so
// a batch that couldn't fully drain is resumed on the next writable edge. The
// deadline is what the client has to read what waits for it, so it counts from
// here, on a clock read here: the batch clock was read before the handlers of the
// batch ran, and what they took is not the client's time (vanilla#540).
@[noinline]
fn park_write(epoll_fd int, fd int, limits core.Limits, mut st PlainState, mut cs ConnState) {
	begin_write_wait(mut st, mut cs)
	if limits.write_timeout_ms > 0 && cs.write_deadline == no_write_deadline {
		cs.write_deadline = time.sys_mono_now() + u64(limits.write_timeout_ms) * 1_000_000
		st.parked++
	}
	drop_sent(mut cs)
	epoll.mod_fd_in_epoll(epoll_fd, fd, client_in() | u32(C.EPOLLOUT))
}

// drop_sent moves the bytes that wait in write_buf to its front, over the sent
// ones. Only a flush that sends everything empties the buffer, and a client
// that reads slowly but all the time never lets it come to that: a response
// that goes on would keep all it ever wrote (#479). Run where a flush stops at
// a full socket, past core.max_pending_write_bytes and with at least as much
// sent as waits. So the buffer stops growing at that cap, and the moves copy no
// more bytes than were sent. With more than the cap waiting there is no move,
// which would hold the worker for long (72 ms for 261 MB): such a buffer grows
// little further, because whoever adds to it waits (drain_requests,
// start_body_drain) or is cut (pending_own, cut_slow_reader).
// A write that TLS has to retry may come from another address: Mbed TLS holds
// the record, and only the length counts (tls_send).
@[inline]
fn drop_sent(mut cs ConnState) {
	unsent := cs.write_buf.len - cs.write_off
	if cs.write_buf.len > core.max_pending_write_bytes && cs.write_off >= unsent
		&& unsent <= core.max_pending_write_bytes {
		move_unsent(mut cs)
	}
}

// move_unsent is drop_sent's move. Every place in write_buf that ConnState
// keeps moves too; one among the sent bytes becomes the start.
@[noinline]
fn move_unsent(mut cs ConnState) {
	sent := cs.write_off
	unsafe {
		vmemmove(cs.write_buf.data, &u8(cs.write_buf.data) + sent, cs.write_buf.len - sent)
		cs.write_buf.len -= sent
	}
	cs.write_off = 0
	cs.drain_off = int_max(cs.drain_off - sent, 0)
	cs.http_end = int_max(cs.http_end - sent, 0)
	cs.resp_end = int_max(cs.resp_end - sent, 0)
	cs.resp_seen = int_max(cs.resp_seen - sent, 0)
}

// drain_file streams the connection's deferred file body to the socket with
// sendfile(2), advancing file_off/file_remaining. Returns:
//   1  fully sent (file_remaining == 0)
//   0  partial — EAGAIN, more to send on the next writable edge
//   2  the next part of the file is in write_buf, as bytes: send it, then
//      drain again (no_sendfile, see tls_file_chunk)
//   3  the file came up short and what it had is in write_buf: send it,
//      then close
//  -1  hard error — caller must close the connection
// 2 and 3 only come on a TLS connection that sendfile(2) cannot reach.
@[inline]
fn drain_file(fd int, mut cs ConnState) int {
	if cs.no_sendfile {
		return tls_file_chunk(mut cs)
	}
	for cs.file_remaining > 0 {
		want := if cs.file_remaining > sm_sendfile_chunk {
			u64(sm_sendfile_chunk)
		} else {
			u64(cs.file_remaining)
		}
		sent := C.vanilla_sendfile(fd, cs.file_fd, &cs.file_off, want)
		if sent > 0 {
			cs.file_remaining -= i64(sent)
			continue
		}
		if sent < 0 && (C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK) {
			return 0
		}
		if cs.tls == tls_kernel {
			return tls_file_failed(mut cs, sent)
		}
		return -1 // sent == 0 (unexpected EOF) or a hard error
	}
	return 1
}

// materialise_file reads the connection's deferred file region into write_buf
// (core.append_file_region) and clears it, for when its bytes must go out
// ahead of a ConnHandler's (install_takeover), or a small one's ahead of the next
// response (file_ahead). Returns false on a short read (the
// file shrank after queue_file, or the read failed): the Content-Length
// already in write_buf then promises bytes that do not exist, and anything
// appended next would be read as the rest of that body, so the caller must
// flush what is there and close, as flush_batch does when sendfile(2) hits an
// early EOF (drain_file).
@[inline]
fn materialise_file(mut cs ConnState) bool {
	want := cs.file_remaining
	got := core.append_file_region(mut cs.write_buf, cs.file_fd, cs.file_off, want)
	cs.file_remaining = 0
	return got == want
}

// send_file_first sends what the connection owes ahead of a file region an
// earlier request queued, and the file, before anything else is appended: the
// next pipelined request's answer (file_ahead), an upload's (start_body_drain),
// a 100 Continue (serve_conn) or a 413 (refuse_large_request). The first two wait
// behind too many bytes as well, with or without a file. The region keeps
// sendfile(2), where materialise_file would read all of it into write_buf.
// Returns 1 when all of it went out, -1 when the connection was closed or is now
// closing (the file came up short: what it had goes out, then the close), and 0
// when the socket could not take it all: the connection is then held
// (ConnState.held) and the worker loop resumes it from the writable edge that
// finishes the file. The caller ends the read deadline of the request it holds
// back (the file runs on write_timeout_ms), so a slow download does not reap it.
@[noinline]
fn send_file_first(epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState) int {
	if !flush_batch(epoll_fd, fd, limits, active_conns, mut st, mut cs) || cs.close_after_flush {
		return -1
	}
	if cs.file_remaining > 0 || cs.write_off < cs.write_buf.len {
		cs.held = true
		return 0
	}
	return 1
}

// hold leaves all that the connection owes to its next writable event, which the
// worker's next wait reports at once if the socket has room. Returns 0, as
// send_file_first does.
@[noinline]
fn hold(epoll_fd int, fd int, limits core.Limits, mut st PlainState, mut cs ConnState) int {
	park_write(epoll_fd, fd, limits, mut st, mut cs)
	cs.held = true
	return 0
}

// file_ahead puts what waits ahead of the next pipelined request's answer: a file
// region, or more than core.max_pending_write_bytes. A small file is read into
// write_buf, while little waits there, so that a burst of small files goes out in
// one send: 16 files of 1 KiB cost 2 to 3 us of CPU each, and 17 to 20 when each is
// sent on its own. Between 64 and 256 KiB sendfile(2) becomes the cheaper one.
// Once a burst has sent that cap here (PlainState.turn_sent), the connection is held
// before it is known whether the socket takes the rest: a client that reads as fast
// as it is answered always makes room, and its burst would keep the worker from
// every other connection until its end. Returns what send_file_first does.
@[noinline]
fn file_ahead(epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState) int {
	waits := i64(cs.write_buf.len - cs.write_off)
	if cs.file_remaining > small_file_max
		|| waits + cs.file_remaining > small_files_wait_max {
		st.turn_sent += waits + cs.file_remaining
		if st.turn_sent > core.max_pending_write_bytes {
			return hold(epoll_fd, fd, limits, mut st, mut cs)
		}
		return send_file_first(epoll_fd, fd, limits, active_conns, mut st, mut cs)
	}
	if materialise_file(mut cs) {
		return 1
	}
	flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
	return -1
}

// flush_batch writes all pending response bytes then streams any deferred file
// body with sendfile(2), or parks the remainder for EPOLLOUT. The write buffer
// is reset once everything is sent (capacity kept, unless a handler sliced it:
// see the clear() below); a closing connection
// (close_after_flush) is then closed. Returns false if the connection was
// closed (callers must not touch it).
@[manualfree]
fn flush_batch(epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState) bool {
	for {
		// Phase 1: the buffered response bytes (status line, headers, small bodies).
		for cs.write_off < cs.write_buf.len {
			n := conn_send(mut cs, fd, unsafe { &u8(cs.write_buf.data) + cs.write_off },
				cs.write_buf.len - cs.write_off)
			if n > 0 {
				cs.write_off += n
				continue
			}
			if n < 0 && (C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK) {
				park_write(epoll_fd, fd, limits, mut st, mut cs)
				return true // parked, still alive
			}
			close_conn(epoll_fd, fd, active_conns, mut st)
			return false
		}
		// Phase 2: stream the deferred file body straight from the page cache.
		if cs.file_remaining > 0 {
			match drain_file(fd, mut cs) {
				0 {
					park_write(epoll_fd, fd, limits, mut st, mut cs)
					return true // parked mid-file, still alive
				}
				-1 {
					close_conn(epoll_fd, fd, active_conns, mut st)
					return false
				}
				2 {
					continue // the next part of the file, as bytes in write_buf (TLS)
				}
				3 {
					begin_close(mut st, mut cs) // send what the short file had, then close
					continue
				}
				else {}
			}
		}
		break
	}
	// len = 0, capacity kept for the next batch. Not if a handler ever sliced
	// `out` (`out[a..]`): that marks the buffer for good, and V's clear() then
	// drops it (data = nil, cap = 0) to keep the slice valid, so the next
	// request regrows it (#279). Handlers take vbytes views of `out` instead.
	cs.write_buf.clear()
	cs.write_off = 0
	cs.http_end = 0
	end_write_wait(mut st, mut cs)
	if cs.close_after_flush {
		if cs.tls != tls_plain && !tls_end(mut cs) {
			park_write(epoll_fd, fd, limits, mut st, mut cs)
			return true // parked, still alive
		}
		close_drained(epoll_fd, fd, active_conns, mut st, mut cs)
		return false
	}
	return true
}

// begin_close puts the connection in the closing state (close_after_flush):
// what is already appended still goes out, then the connection closes. No
// further request is served, so the buffered leftover goes, and so does a read
// deadline, which would cut the flush short (the write deadline bounds it).
@[inline]
fn begin_close(mut st PlainState, mut cs ConnState) {
	unsafe {
		cs.read_buf.len = 0
	}
	end_read_deadline(mut st, mut cs)
	cs.close_after_flush = true
}

// flush_then_close finishes a connection the way core.Step.close asks:
// everything appended goes out, the queued file region included, then the
// connection closes. What the socket cannot take now parks on EPOLLOUT, and
// handle_writable_plain closes once it is sent. The connection is closed or
// closing on return: callers must not touch it.
@[noinline]
fn flush_then_close(epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState) {
	if cs.streams.len > 0 {
		end_waits(mut st.reactor, epoll_fd, fd, mut cs) // nothing may follow what is appended
	}
	begin_close(mut st, mut cs)
	flush_batch(epoll_fd, fd, limits, active_conns, mut st, mut cs)
}

// close_drained ends a closing connection once its last response has been handed
// to the kernel. A close() with unread input, or input that comes after it, makes
// the kernel answer with a reset, which takes the part of the response that the
// client has not read. So the close is staged (RFC 9112 §9.6, vanilla#272): only
// the write side ends here, and what still comes is read and dropped until the
// client's end (discard_while_closing), for core.staged_close_ms at most
// (end_staged_close), whatever comes. Nothing is in progress any more. After the
// client's end nothing can follow: closed at once.
// Over TLS the close_notify is out (tls_end), and the session's memory goes back
// here (tls_close).
@[noinline]
fn close_drained(epoll_fd int, fd int, active_conns &core.Counter, mut st PlainState, mut cs ConnState) {
	if cs.tls != tls_plain {
		tls_close(mut cs)
	}
	cs.fin_sent = true
	got := discard(fd, mut cs, discard_most)
	if got <= 0 || C.shutdown(fd, C.SHUT_WR) != 0 {
		close_conn(epoll_fd, fd, active_conns, mut st)
		return
	}
	if cs.awaiting_fd >= 0 {
		// A wake fn or a wait closed it while it was parked. What it waited for is
		// not needed any more, and this gives the socket its registration back if
		// it was that.
		detach_rejected_watch(mut st.reactor, epoll_fd, cs.awaiting_fd, fd)
		unpark_conn(mut st, mut cs)
	}
	if cs.idle_deadline != 0 {
		cs.idle_deadline = 0
		st.parked--
	}
	end_drain_wait(mut st, mut cs)
	st.push_timer(ParkTimer{
		at:   time.sys_mono_now() + u64(core.staged_close_ms) * 1_000_000
		fd:   fd
		kind: timer_close
	})
	hand_buffers_on(mut st, mut cs)
	if got == 2 {
		epoll.mod_fd_in_epoll(epoll_fd, fd, client_in()) // no edge reports the rest
	}
}

// end_staged_close closes a connection whose client did not end its side: its time
// is up, or the worker ends. What has arrived is read first: unread, it would
// reset the connection. That is as much as one event reads, and more while there is
// something left of `budget` (discard_last), which it returns for the next one.
@[noinline]
fn end_staged_close(epoll_fd int, fd int, active_conns &core.Counter, mut st PlainState, mut cs ConnState, budget int) int {
	mut left := budget
	for discard(fd, mut cs, discard_most) == 2 && left > 0 {
		left -= discard_most
	}
	close_conn(epoll_fd, fd, active_conns, mut st)
	return left
}

// discard reads and drops what a closing connection has received, up to `most`
// bytes. Returns 2 when it read that much, 1 when nothing is there now, 0 at the
// client's end, -1 on an error.
fn discard(fd int, mut cs ConnState, most int) int {
	mut left := most
	for left > 0 {
		n := conn_recv(mut cs, fd, &u8(cs.read_buf.data), int_min(cs.read_buf.cap, left))
		if n <= 0 {
			return if n == 0 {
				0
			} else if C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK {
				1
			} else {
				-1
			}
		}
		left -= n
	}
	return 2
}

// hand_buffers_on gives buffers that grew back to the pool (PlainState.free_conns)
// and takes small ones for them: a connection that only waits for its client's end
// (close_drained) needs no more, and the next one that grows its own has these.
@[direct_array_access; noinline]
fn hand_buffers_on(mut st PlainState, mut cs ConnState) {
	read_cap, write_cap := st.buf_caps()
	if cs.read_buf.cap <= read_cap && cs.write_buf.cap <= write_cap {
		return
	}
	last := st.free_conns.len - 1
	if last < 0 || st.free_conns[last].read_buf.cap > read_cap
		|| st.free_conns[last].write_buf.cap > write_cap {
		st.free_conns << new_state(st)
	}
	mut o := st.free_conns[st.free_conns.len - 1]
	unsafe {
		r, w := cs.read_buf, cs.write_buf
		cs.read_buf = o.read_buf
		cs.write_buf = o.write_buf
		o.read_buf = r
		o.write_buf = w
		o.read_buf.len = 0
		o.write_buf.len = 0
	}
}

// end_drain_wait gives back the in-flight count of a connection whose wake fn has
// Server.drain() wait for it (ConnState.drain_waits).
@[inline]
fn end_drain_wait(mut st PlainState, mut cs ConnState) {
	if cs.drain_waits {
		cs.drain_waits = false
		stdatomic.add_i64(&st.inflight.n, -1)
	}
}

// conn_birth creates the state of a connection that has none yet and arms
// its accept-time deadline from `start`: READ when read_timeout_ms is set (it
// bounds the silence and the whole first request), otherwise IDLE (a
// connection that has sent nothing is idle). Two callers: drain_births, with
// the accept time the accept thread recorded, and the worker loop, with the
// batch clock, for a tagged first event of a connection the drain has not
// born: queued after this pass's drain, or not queued at all (the EPOLLOUT
// registration a full queue falls back to). Neither can fail or
// needs a syscall; a fallback registration's EPOLLOUT is dropped later, by
// the spurious-wake path of the connection's next event. Returns the state.
@[inline]
fn conn_birth(fd int, start u64, mut st PlainState) &ConnState {
	mut cs := state_for(mut st, fd)
	if st.read_ns > 0 {
		cs.read_deadline = start + st.read_ns
	} else {
		cs.idle_deadline = start + st.idle_ns
	}
	st.parked++
	return cs
}

// leftover_fd reports whether fd, which has an event but no state and no
// accept tag, is an app's fd left registered in this epoll (a finished watch's
// pooled connection, timerfd, pipe or dialed socket) that the worker should
// detach. Not when the fd is closed (EBADF: the kernel already dropped its
// registration, and a DEL could only hit a number accept reused meanwhile),
// and not for a socket accepted on this server's listener (its local address
// is the listener's: accept reused the number, and its tagged birth event
// follows). One getsockname, only on this rare path, and two getsockopt when
// the address is the listener's.
@[direct_array_access; inline]
fn (st &PlainState) leftover_fd(fd int) bool {
	family, port, named := sock_local(fd)
	if family == -1 {
		return C.errno != C.EBADF // not a socket (a timerfd, pipe…) but open
	}
	on_listener := if st.listen_uds {
		family == C.AF_UNIX && named
	} else {
		(family == C.AF_INET || family == C.AF_INET6) && port == st.listen_port
	}
	// The address alone also matches an app's socket of another kind (a UDP
	// socket on the listener's port, a bound datagram socket, a listener).
	return !on_listener || !accepted_stream(fd)
}

// accepted_stream reports whether fd is a stream socket that is not
// listening, as one accept returns is. A failed getsockopt (the number was
// closed meanwhile) counts as accepted: the caller then leaves it alone.
@[noinline]
fn accepted_stream(fd int) bool {
	mut v := i32(0)
	mut l := u32(4)
	if C.getsockopt(fd, C.SOL_SOCKET, C.SO_TYPE, &v, &l) != 0 {
		return true
	}
	if v != C.SOCK_STREAM {
		return false
	}
	l = 4
	return C.getsockopt(fd, C.SOL_SOCKET, C.SO_ACCEPTCONN, &v, &l) != 0 || v == 0
}

// sock_local reads fd's local address (getsockname): its family (-1 when fd
// is not an open socket), its port for AF_INET/AF_INET6, and for AF_UNIX
// whether it is bound to a path. The port sits at the same offset in
// sockaddr_in and sockaddr_in6, and sun_path right after the family.
@[direct_array_access]
fn sock_local(fd int) (int, int, bool) {
	mut a := [128]u8{} // sizeof(struct sockaddr_storage)
	mut l := u32(128)
	if C.getsockname(fd, voidptr(&a[0]), &l) != 0 || l < 2 {
		return -1, 0, false
	}
	family := int(unsafe { *(&u16(&a[0])) }) // sa_family_t, host order
	return family, int((u32(a[2]) << 8) | u32(a[3])), l > 2 && a[2] != 0 // port: network order
}

// arm_idle_deadline starts the keep-alive idle clock at a request boundary:
// the response is fully handed to the kernel and the connection is back to
// waiting for a new request. Anything else keeps its own clock or none —
// bytes of the next request buffered or a read deadline still armed (the read
// deadline governs: the accept-time one of a connection that has sent nothing
// yet, woken by an event that read nothing), a streamed body still draining,
// parked on a watch, taken over, closing, or a write still pending (the write
// deadline governs). Arms only when unarmed, never refreshes: a burst that
// read nothing cannot extend the idle wait, and a served request always
// re-arms fresh because its first byte cleared it.
//
// Called from the serve_conn tail and the handle_writable_plain drain, never
// from flush_batch: the SSE flush in on_watch_ready runs flush_batch BEFORE it
// re-parks the connection (awaiting_fd is still -1 there).
@[inline]
fn arm_idle_deadline(mut st PlainState, mut cs ConnState) {
	if st.idle_ns == 0 || cs.idle_deadline != 0 || cs.read_buf.len != 0 || cs.body_drain != 0
		|| cs.read_deadline != 0 || cs.awaiting_fd >= 0 || cs.takeover != unsafe { nil }
		|| cs.close_after_flush || cs.write_off < cs.write_buf.len || cs.file_remaining > 0 {
		return
	}
	cs.idle_deadline = st.now + st.idle_ns
	st.parked++
}

// handle_writable_plain drains a parked batch when the socket is writable.
// `known` is fd's state as the worker loop looked it up (nil: none). Returns
// false if the connection was closed (the worker must then skip any further
// events for this fd in the current batch).
@[direct_array_access; manualfree]
fn handle_writable_plain(epoll_fd int, fd int, known &ConnState, active_conns &core.Counter, mut st PlainState) bool {
	mut cs := unsafe { known }
	if unsafe { cs == nil } {
		// EPOLLOUT is only armed after state exists (an accept-time birth is
		// handled by the worker loop); nil means a close raced this event in
		// the same batch.
		return false
	}
	if cs.tls >= tls_handshake {
		// A TLS connection still in its handshake (tls_conn_linux.c.v).
		return tls_on_writable(epoll_fd, fd, mut cs, active_conns, mut st)
	}
	if cs.body_drain > 0 {
		// A streamed upload's response is buffered in write_buf but MUST stay held
		// until the body is fully drained (drain-then-respond). If an earlier batch
		// parked on EPOLLOUT and then this connection began draining a large upload,
		// flushing here would send the upload's held head-response mid-body and desync
		// the client — exactly what the drain gate prevents. Stay parked; the body is
		// still arriving on EPOLLIN edges and the body_drain==0 end-of-burst flush in
		// handle_readable_plain sends everything once the body completes.
		return true
	}
	if cs.write_off >= cs.write_buf.len && cs.file_remaining <= 0 && !cs.tls_ending {
		// Spurious wake — nothing parked; stop watching writability.
		epoll.mod_fd_in_epoll(epoll_fd, fd, client_in())
		return true
	}
	for {
		// Phase 1: finish the buffered bytes.
		for cs.write_off < cs.write_buf.len {
			n := conn_send(mut cs, fd, unsafe { &u8(cs.write_buf.data) + cs.write_off },
				cs.write_buf.len - cs.write_off)
			if n > 0 {
				cs.write_off += n
				continue
			}
			if n < 0 && (C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK) {
				count_response(mut st, mut cs)
				drop_sent(mut cs)
				return true // still parked
			}
			close_conn(epoll_fd, fd, active_conns, mut st)
			return false
		}
		// Phase 2: finish the deferred file body.
		if cs.file_remaining > 0 {
			match drain_file(fd, mut cs) {
				0 {
					return true
				} // still parked mid-file
				-1 {
					close_conn(epoll_fd, fd, active_conns, mut st)
					return false
				}
				2 {
					continue // the next part of the file, as bytes in write_buf (TLS)
				}
				3 {
					begin_close(mut st, mut cs) // send what the short file had, then close
					continue
				}
				else {}
			}
		}
		break
	}
	if cs.close_after_flush && cs.tls != tls_plain && !tls_end(mut cs) {
		count_response(mut st, mut cs)
		return true // still parked: the end of its session waits
	}
	cs.write_buf.clear()
	cs.write_off = 0
	cs.http_end = 0
	end_write_wait(mut st, mut cs)
	// A closing connection (begin_close) and this was the last, backpressured
	// chunk of its reply: the response is fully out, so close.
	if cs.close_after_flush {
		close_drained(epoll_fd, fd, active_conns, mut st, mut cs)
		return false
	}
	epoll.mod_fd_in_epoll(epoll_fd, fd, client_in()) // stop watching writability
	// The parked reply is fully out: back at a request boundary.
	arm_idle_deadline(mut st, mut cs)
	return true
}

// sweep_timeouts closes connections whose read/write/idle deadline has passed
// (as of the batch clock st.now). The worker calls it only when a deadline is
// armed, and at most once per sweep_interval_ms() — never after every batch.
@[direct_array_access; manualfree]
fn sweep_timeouts(epoll_fd int, active_conns &core.Counter, mut st PlainState) {
	now := st.now
	for fd in 0 .. st.conns.len {
		cs := st.conns[fd]
		if unsafe { cs == nil } {
			continue
		}
		if cs.read_deadline > 0 && now > cs.read_deadline {
			// 408 only when part of a request arrived — a peer that never spoke
			// (the accept-time deadline) gets a silent close. A taken-over
			// connection no longer speaks HTTP — the 408 bytes would be protocol
			// garbage to its peer; just close. And only at a response boundary:
			// the 408 goes straight to the socket, so it must not land inside a
			// response still pending (parked mid-send), nor ahead of one owed to
			// an earlier request. That is nothing left to write or, for a
			// streamed body, every earlier response out and the upload's own
			// output (its held reply, after a 100 Continue not sent yet) not
			// started: that request was never answered, and the 408 replaces
			// its reply. A file region pending while a body streams is that held
			// reply's own body (start_body_drain wrote out any earlier one), so
			// the 408 replaces it too; otherwise it is a response mid-send.
			at_boundary := if cs.body_drain > 0 {
				cs.write_off == cs.drain_off
			} else {
				cs.write_off >= cs.write_buf.len && cs.file_remaining <= 0
			}
			// Over TLS the close is silent too: the 408 would go out as
			// plaintext, outside the session.
			if cs.takeover == unsafe { nil } && (cs.read_buf.len > 0 || cs.body_drain > 0)
				&& at_boundary && cs.tls == tls_plain {
				response.send_status_408_response(fd) // couldn't finish the request in time
			}
			close_conn(epoll_fd, fd, active_conns, mut st)
		} else if cs.write_deadline > 0 && now > cs.write_deadline {
			close_conn(epoll_fd, fd, active_conns, mut st)
		} else if cs.idle_deadline > 0 && now > cs.idle_deadline {
			close_conn(epoll_fd, fd, active_conns, mut st) // idle keep-alive: silent
		}
	}
}

// close_conn resets the connection's state, returns it to the per-worker pool
// (buffers kept, see PlainState.free_conns), clears its table slot and
// releases the fd. NOT idempotent (release_conn always runs): every close
// site must make sure it is the only one closing — the bool returns of
// flush_batch / drain_requests / handle_writable_plain exist exactly for that.
@[direct_array_access; manualfree]
fn close_conn(epoll_fd int, fd int, active_conns &core.Counter, mut st PlainState) {
	if fd < st.conns.len {
		mut cs := st.conns[fd]
		if unsafe { cs != nil } {
			// A connection closed while parked on a watch by a write-side path
			// (write timeout, pending-write cap, a failed flush) must not leave
			// that watch behind: it would fire against whatever connection reuses
			// this fd (vanilla#100 hazard 2), and its request-owned fd would leak.
			// Same teardown as close_client (which clears awaiting_fd first). Never
			// the connection's own socket: release_conn below closes that.
			if cs.awaiting_fd == fd {
				// Parked on its own socket's writability: only the watch goes (an
				// active entry would swallow the birth event of the next
				// connection on this number); release_conn closes the socket.
				st.reactor.reactor_clear(fd)
			} else if cs.awaiting_fd >= 0 {
				detach_rejected_watch(mut st.reactor, epoll_fd, cs.awaiting_fd, fd)
			}
			unpark_conn(mut st, mut cs) // releases a parked request's in-flight count
			if cs.park_timer >= 0 {
				st.cancel_park_timer(mut cs) // of its staged close (close_drained)
			}
			if cs.streams.len > 0 {
				end_waits(mut st.reactor, epoll_fd, fd, mut cs) // their last calls come before .closed
			}
			end_drain_wait(mut st, mut cs)
			if cs.wake_fn != unsafe { nil } {
				// A subscription ends with the connection: its wake fn gets
				// .closed once, at the end of this loop iteration
				// (notify_closed), never inside a close path.
				st.queue_closed(mut cs)
			}
			if cs.read_deadline != 0 {
				st.parked--
			}
			end_write_wait(mut st, mut cs)
			if cs.idle_deadline != 0 {
				st.parked--
			}
			if cs.sess.active() {
				tls_close(mut cs) // before release_conn closes the fd: its close_notify
			}
			// Reuse instead of free: reset to a pristine state and return to the
			// per-worker pool, KEEPING the read/write buffers (just length-zeroed,
			// capacity retained). Freeing + re-allocating them per reconnect leaks
			// allocator arena under -gc none — see PlainState.free_conns. Every
			// field a fresh ConnState would have must be reset here so no stale
			// state (deadlines, sendfile offsets, body_drain, awaiting_fd) bleeds
			// into the next connection that reuses this slot.
			unsafe {
				cs.read_buf.len = 0
				cs.write_buf.len = 0
			}
			cs.write_off = 0
			cs.read_deadline = 0
			cs.idle_deadline = 0
			cs.file_fd = -1
			cs.file_off = 0
			cs.file_remaining = 0
			cs.body_drain = 0
			cs.drain_off = 0
			cs.http_end = 0
			cs.read_off = 0
			// awaiting_fd and park_timer are already -1 (above),
			// wake_fn, sub_state and wake_timer reset (queue_closed); the next
			// connection gets a conn_id of its own (state_create)
			cs.close_after_flush = false
			cs.fin_sent = false
			cs.sent_100 = false
			cs.takeover = unsafe { nil }
			cs.takeover_state = unsafe { nil }
			// sess was reset by tls_close; state_create sets tls for an HTTPS
			// server's next connection.
			cs.tls = tls_plain
			cs.no_sendfile = false
			cs.held = false
			cs.fin = false
			cs.eof = false
			cs.stranded = false
			cs.tls_pend = 0
			cs.tls_ending = false
			st.conns[fd] = unsafe { nil }
			st.free_conns << cs
		}
	}
	// Later events for fd in this batch, and birth-queue entries queued before
	// this close, are stale (closed_in_batch, drain_births).
	st.mark_stale(fd)
	release_conn(epoll_fd, fd, active_conns)
}
