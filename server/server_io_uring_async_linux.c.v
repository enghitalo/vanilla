module server

// Request drain + watch/park/resume runtime for the io_uring worker (issue
// #83) — the io_uring twin of backend_epoll/async_linux.c.v. Each ring worker
// owns an IouEnv (watch registry + handler + per-worker state) and routes
// client reads through iou_drain_requests and watched-fd readiness through
// handle_io_uring_poll.
//
// The model is the same single-threaded reactor as epoll's: a handler that needs
// to wait on something (a DB socket, an upstream, a timerfd) calls
// `worker.watch(ext_fd, interest, continuation, udata)` and returns `.suspend`. The
// worker PARKS the connection and goes on serving others; readiness on ext_fd is
// delivered as a ONESHOT IORING_OP_POLL_ADD completion (op_poll) that resumes the
// continuation — all on the ring's own thread, so SINGLE_ISSUER is preserved by
// construction (every poll SQE is queued from a continuation running inside the
// CQE dispatch).
//
// The key difference from the epoll runtime: a PARKED connection has no recv in
// flight, so that its pool slot cannot be freed under a stale CQE. It has two
// operations at most: the send of what was written before or at the park
// (server_io_uring_stream_linux.c.v), and a poll for its client's hangup, which
// touches no buffer (server_io_uring_park_linux.c.v, which also has the park
// deadlines: Limits.park_timeout_ms, watch_fd_deadline).
//
// Whatever ends a park early (the client left, its deadline passed, the handler
// rejected it) leaves the reply still due on a caller-owned fd to a tombstone,
// as on epoll: a `dead` slot in the fd's queue, whose run consumes that reply
// in order against a scratch buffer, with event_loop.orphaned() true.
//
// The read deadline is cleared at park (it does not apply, nor does the idle
// one: a parked request is never idle-reaped) and re-arms at resume (a read
// deadline for a buffered partial, else the idle deadline, via iou_arm_recv). The
// write deadline runs while a send does, parked or not.
import io_uring
import server.backend_epoll
import core
import poll
import http1_1.request_parser
import http1_1.response
import sync.stdatomic

#include <fcntl.h>
#include <sys/syscall.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_memmove(dest voidptr, src voidptr, n u64) voidptr

fn C.fcntl(fd int, cmd int, arg int) int
fn C.getpid() int

// iou_kcmp_file is KCMP_FILE (see backend_epoll's kcmp_file).
const iou_kcmp_file = 0

// Initial size of the fd-indexed watch table (grows by doubling; same layout as
// the epoll reactor and the pool's fd-indexed structures).
const iou_watch_table_min = 1024

// iou_park parks conn on the watched ext_fd (awaiting_fd), and iou_unpark
// takes it off: the io_uring twin of the epoll park_conn / unpark_conn. This
// worker's in-flight counter otherwise counts the sends that are posted, and a
// parked request need not have one, so the park itself holds one count
// until the connection resumes (or is released: iou_release). Then
// Server.shutdown() waits for parked requests too. Only the transition
// counts, so a continuation that re-parks is not counted twice. Out of line:
// inlined, it costs the requests that do not park.
@[noinline]
fn iou_park(worker &io_uring.Worker, mut conn io_uring.Connection, ext_fd int, timeout_ms int) {
	if conn.awaiting_fd < 0 && unsafe { worker.inflight != nil } {
		stdatomic.add_i64(&worker.inflight.n, 1)
	}
	conn.awaiting_fd = ext_fd
	if conn.takeover == unsafe { nil } && (!conn.hangup_armed || conn.fin) {
		iou_arm_hangup(worker, mut conn)
	}
	if timeout_ms != 0 || worker.park_ns != 0 {
		mut w := unsafe { &io_uring.Worker(worker) }
		iou_arm_park_timer(mut w, mut conn, timeout_ms)
	}
}

@[inline]
fn iou_unpark(worker &io_uring.Worker, mut conn io_uring.Connection) {
	if conn.awaiting_fd >= 0 {
		conn.awaiting_fd = -1
		if unsafe { worker.inflight != nil } {
			stdatomic.add_i64(&worker.inflight.n, -1)
		}
		if conn.park_timer >= 0 {
			mut w := unsafe { &io_uring.Worker(worker) }
			iou_cancel_park_timer(mut w, mut conn)
		}
	}
}

// IouParkSlot is one parked client on a pipelined (multi-client) watched fd: the
// same (conn, continuation, udata) triple a single IouWatchEntry holds, but queued
// so one readiness edge on a multiplexed pg connection can complete several
// requests in submission order. `conn_id` is the conn's identity CAPTURED at park
// time, never re-resolved: a conn whose id differs by now is a later client's
// (iou_serves). `client_fd` is its fd number then, -1 for a clientless watch.
// `dead` marks a slot whose conn was
// released/reused while parked: it stays in the queue (removing it would desync
// the queue from the DB connection's in-flight FIFO) and its result is consumed
// against a throwaway buffer in order, then discarded.
struct IouParkSlot {
mut:
	conn      &io_uring.Connection = unsafe { nil }
	client_fd int
	conn_id   u64
	cont      core.WakeFn = unsafe { nil }
	udata     voidptr
	dead      bool
	// stream: a wait of watch_fd_stream, which did not park its connection. The
	// connection may have several, here too (server_io_uring_stream_watch_linux.c.v).
	stream bool
}

// iou_serves reports whether conn still is the connection a watch was
// recorded for: the id goes at release, and the next client there has its own.
@[inline]
fn iou_serves(conn &io_uring.Connection, conn_id u64) bool {
	return unsafe { conn != nil } && conn.conn_id == conn_id
}

// IouWatchEntry records one parked request on an external fd: which client
// connection is waiting, the continuation to run on readiness, and the consumer's
// opaque udata. `queue` is EMPTY for the common single-watch case; it is populated
// only when a SECOND distinct client parks on an already-active fd (a pipelined
// pg connection) — then the queue is the FIFO of parked clients and the head
// fields are unused. Mirrors backend_epoll.WatchEntry.
struct IouWatchEntry {
mut:
	active    bool
	conn      &io_uring.Connection = unsafe { nil } // nil for a clientless watch
	client_fd int
	conn_id   u64
	cont      core.WakeFn = unsafe { nil }
	udata     voidptr
	queue     []IouParkSlot
	// persistent: the fd is a long-lived, caller-owned resource (a pooled DB
	// connection), armed via watch_persistent — never closed by the runtime.
	// Sticky once set (re-stamped on every park of a pool fd).
	persistent bool
	// armed: the slot's poll has not completed. There is one at most: a watch
	// on a fd that has one replaces it (iou_queue_poll).
	armed bool
	// tag: which poll of this number's it is. A completion with another tag, of
	// a poll that was replaced or removed too late, is dropped.
	tag u16
	// mask: the events the last watch here asked for.
	mask u32
	// file: the one that a stream's wait found under the number, zero without such
	// a wait (iou_is_stale).
	file IouFileId
}

// IouStranded is a connection whose watch went with the file it waited on
// (iou_retire): it is closed once the call that found out has returned.
struct IouStranded {
mut:
	conn    &io_uring.Connection = unsafe { nil }
	conn_id u64
	fd      int
}

// IouEnv is one worker's async runtime: the watch registry, the async
// handler, this worker's make_state value, and the ring (for arming polls from
// continuations). One per worker thread, no lock. `cur_conn` is the transient
// bridge from the fixed RegisterFn signature (which only receives Worker, and
// Worker carries no connection pointer) to the connection whose handler or
// continuation is CURRENTLY running — every call site sets it immediately before
// invoking h()/cont(), and iou_register_watch reads it. Single-threaded and
// synchronous within the call, so this is safe.
@[heap]
struct IouEnv {
mut:
	h        core.Handler = unsafe { nil }
	state    voidptr
	worker   &io_uring.Worker = unsafe { nil }
	life     &IouLife         = unsafe { nil } // shared with the server's other workers
	watches  []IouWatchEntry
	cur_conn &io_uring.Connection = unsafe { nil }
	// Polls that could not be queued because the SQ was momentarily full. The
	// watch entry stays active and the worker loop retries these right after its
	// submit (which frees SQ slots) — a park is never silently dropped (the
	// no-signal RegisterFn contract gives the handler no way to observe failure).
	// The requested mask is persisted so a writable watch is never degraded to a
	// readable retry (a healthy socket parked awaiting writability raises neither
	// POLLIN nor ERR/HUP — a readable re-arm would strand it).
	pending_polls []PendingIouPoll
	stranded      []IouStranded
	// deferred: pending_polls or stranded holds something (iou_run_deferred).
	deferred bool
	// Set around a tombstoned slot's continuation (iou_run_tombstone): a
	// re-arm of the tombstone's own fd re-queues the oneshot poll and
	// updates only the head slot's continuation and udata, never dedups or
	// appends (that would revive the tombstone or duplicate it). A watch on any
	// other fd is a step away: see dead_fd.
	rearming_dead bool
	// refused, dead_held and dead_step_fd: the epoll Reactor twins (#257),
	// in the padding before dead_fd likewise. Whether the continuation running
	// from a queue (a tombstone, or a live head: #414) asked for a watch that
	// was refused, whether iou_run_tombstone holds its client's number, and
	// the persistent fd it last stepped to (its dead slot is the tail there).
	refused      bool
	dead_held    bool
	dead_step_fd i32 = -1
	// dead_fd: the fd whose tombstone is running while rearming_dead is set; a
	// watch on any other fd is the continuation stepping away (#231, the epoll
	// Reactor.dead_fd twin).
	dead_fd int = -1
	// failed_fd: the fd of the poll completion being handled when it carries an
	// errno, not events, else -1. A continuation that is told so may watch it again, or
	// another that is not open either; each watch would fail at once, and run
	// the continuation again, for good (#153). See iou_names_no_file.
	failed_fd int = -1
	// accept_over: this worker takes no connection any more
	// (iou_stop_accepting).
	accept_over bool
	// Subscriptions (server_io_uring_push_linux.c.v): whether the loop looks after
	// them (posts are on, or something subscribed), whether posts are on, whether
	// .shutdown was delivered, the worker's mailbox and its eventfd in the ring,
	// how much a subscriber may have waiting, the connections that subscribed
	// after the .shutdown, and the waits so far.
	pushing        bool
	posts          bool
	shutdown_seen  bool
	mbox           &backend_epoll.Mailbox = unsafe { nil }
	mbox_fd        int                    = -1
	push_watermark int
	late_shutdown  []u64
	flush_q        []u64 // the connections to look at for .flushed (iou_notify_flushed)
	piled          []u64 // connections to settle again (iou_settle_pushed)
	in_batch       bool  // .shutdown is delivered: a completion is being handled (iou_send_pushed)
	// The wait of watch_fd_stream whose continuation runs now
	// (server_io_uring_stream_watch_linux.c.v): what a registration may do with its
	// payload (iou_run_*), whether it registered again on its fd, whether that
	// fd's slot was taken into use anew, the fd and the payload.
	run       u8
	run_again bool
	run_fresh bool
	run_fd    int = -1
	run_key   voidptr
	// The reused `response` of a tombstone's continuation, whose output is
	// discarded (the epoll Reactor.scratch twin: a fresh array per tombstone
	// grew per disconnect, a leak under -gc none).
	scratch []u8
}

struct PendingIouPoll {
	fd   int
	mask u32
	tag  u16
}

// iou_reactor_watch records (or re-arms) the watch for ext_fd, growing the flat
// fd-indexed table by doubling. Port of backend_epoll's reactor_watch with the
// client identity swapped from an fd (epoll re-resolves conns via st.conns[fd])
// to the stable &Connection slab pointer (the io_uring pool never reallocates
// w.conns, which is exactly what makes storing the pointer sound) plus the fd
// captured for dead/ABA identity. conn is nil for a clientless watch.
@[direct_array_access]
fn (mut env IouEnv) iou_reactor_watch(ext_fd int, conn &io_uring.Connection, cont core.WakeFn, udata voidptr) {
	if ext_fd >= env.watches.len {
		env.iou_grow_watches(ext_fd)
	}
	if !env.watches[ext_fd].active {
		// Fresh watch — the single-watch fast path. Reset fields in place and REUSE
		// the slot's (already-empty) queue rather than assigning an IouWatchEntry{}
		// literal, which would default-init a fresh empty queue array — one heap
		// allocation per park, a leak under -gc none.
		env.iou_activate(ext_fd)
		env.watches[ext_fd].conn = conn
		if unsafe { conn != nil } {
			env.watches[ext_fd].client_fd = conn.fd
			env.watches[ext_fd].conn_id = conn.conn_id
		} else {
			env.watches[ext_fd].client_fd = -1
			env.watches[ext_fd].conn_id = 0
		}
		env.watches[ext_fd].cont = cont
		env.watches[ext_fd].udata = udata
		env.watches[ext_fd].persistent = false
		unsafe {
			env.watches[ext_fd].queue.len = 0
		}
		return
	}
	// The fd already has a parked watch. A SECOND distinct client on the same fd
	// means it is multiplexing (a pipelined pg connection): promote to a queue and
	// fan readiness out in submission order. A re-arm by an ALREADY-parked client
	// (the front continuation asking for more bytes) updates in place — never a
	// duplicate append. Identity is the conn POINTER over LIVE slots only: a DEAD
	// slot is never matched, so a released-and-reacquired slot pointer parking
	// again can never be conflated with its predecessor's tombstone (the tombstone
	// still drains its own orphaned reply first; the new park queues behind it,
	// which is also FIFO-correct — its query was submitted later). Tombstone
	// re-arms never reach this function (see rearming_dead in iou_register_watch).
	if env.watches[ext_fd].queue.len == 0 {
		if env.watches[ext_fd].conn == conn {
			env.watches[ext_fd].cont = cont
			env.watches[ext_fd].udata = udata
			return
		}
		// Promote: move the existing head into the queue (len is 0 here). Push into
		// the slot's RETAINED buffer rather than assigning a literal — the buffer
		// grows once to the max pipeline depth and is reused thereafter.
		env.iou_promote(ext_fd, false)
	}
	for i in 0 .. env.watches[ext_fd].queue.len {
		if !env.watches[ext_fd].queue[i].dead && !env.watches[ext_fd].queue[i].stream
			&& env.watches[ext_fd].queue[i].conn == conn {
			env.watches[ext_fd].queue[i].cont = cont
			env.watches[ext_fd].queue[i].udata = udata
			return
		}
	}
	env.watches[ext_fd].queue << IouParkSlot{
		conn:      unsafe { conn }
		client_fd: if unsafe { conn != nil } { conn.fd } else { -1 }
		conn_id:   if unsafe { conn != nil } { conn.conn_id } else { u64(0) }
		cont:      cont
		udata:     udata
	}
}

// iou_activate takes ext_fd's slot, which is free, into use.
@[direct_array_access; inline]
fn (mut env IouEnv) iou_activate(ext_fd int) {
	env.watches[ext_fd].active = true
	env.watches[ext_fd].armed = false
	env.watches[ext_fd].file = IouFileId{}
}

// iou_promote moves ext_fd's single watch to the (empty) queue.
@[direct_array_access]
fn (mut env IouEnv) iou_promote(ext_fd int, dead bool) {
	env.watches[ext_fd].queue << IouParkSlot{
		conn:      env.watches[ext_fd].conn
		client_fd: env.watches[ext_fd].client_fd
		conn_id:   env.watches[ext_fd].conn_id
		cont:      env.watches[ext_fd].cont
		udata:     env.watches[ext_fd].udata
		dead:      dead
	}
}

// iou_waits reports whether conn has a live watch on ext_fd, whose slot is
// active: its next watch there is a re-arm. A clientless one (conn nil) has none
// while it runs, as its slot was cleared before, unless it runs from the queue:
// clientless watches are not told apart, and any other is not the caller's.
@[direct_array_access]
fn (env &IouEnv) iou_waits(ext_fd int, conn &io_uring.Connection) bool {
	if unsafe { conn == nil } {
		return env.rearming_dead && ext_fd == env.dead_fd && env.watches[ext_fd].queue.len > 0
			&& env.watches[ext_fd].queue[0].client_fd < 0
	}
	if env.watches[ext_fd].queue.len == 0 {
		return env.watches[ext_fd].conn == conn
	}
	for i in 0 .. env.watches[ext_fd].queue.len {
		if !env.watches[ext_fd].queue[i].dead && !env.watches[ext_fd].queue[i].stream
			&& env.watches[ext_fd].queue[i].conn == conn {
			return true
		}
	}
	return false
}

// iou_retire frees the active slot of ext_fd, whose file the app closed under
// the watch, and whose number names another file by now (epoll's retire_stale,
// #342): the entries wait on the closed file, which reports nothing any more,
// so none of them runs. A tombstone goes without its draining run, and a
// request parked there is closed, as nothing can resume it. Out of line: only
// an app that closes a watched fd gets here.
@[direct_array_access; noinline]
fn (mut env IouEnv) iou_retire(ext_fd int) {
	if env.watches[ext_fd].queue.len == 0 {
		env.iou_strand(ext_fd, env.watches[ext_fd].conn, env.watches[ext_fd].conn_id)
	}
	for i in 0 .. env.watches[ext_fd].queue.len {
		if env.watches[ext_fd].queue[i].stream {
			env.iou_strand_wait(env.watches[ext_fd].queue[i])
		} else if !env.watches[ext_fd].queue[i].dead {
			env.iou_strand(ext_fd, env.watches[ext_fd].queue[i].conn, env.watches[ext_fd].queue[i].conn_id)
		}
	}
	env.iou_drop_watch(ext_fd)
	unsafe {
		env.watches[ext_fd].queue.len = 0
	}
}

// iou_strand notes conn for closing, if it waits on ext_fd. Not at once: a watch
// call, somewhere under a handler or a continuation, may have got here, and it
// may be conn's own, which parks once it returns.
fn (mut env IouEnv) iou_strand(ext_fd int, conn &io_uring.Connection, conn_id u64) {
	if !iou_serves(conn, conn_id) {
		return
	}
	env.stranded << IouStranded{
		conn:    unsafe { conn }
		conn_id: conn_id
		fd:      ext_fd
	}
	env.deferred = true
}

// iou_drop_watch frees ext_fd's slot together with its armed poll, for a
// watch that ends without being ready.
@[direct_array_access]
fn (mut env IouEnv) iou_drop_watch(ext_fd int) {
	if !env.watches[ext_fd].active {
		return
	}
	env.iou_cancel_poll(ext_fd)
	env.iou_reactor_clear(ext_fd)
}

// iou_cancel_poll removes the poll of ext_fd's slot, if it has not completed.
// Dropping its completion is not enough: an armed poll holds the file, so
// close(ext_fd) would not end a socket or a pipe until the poll fired
// (io_uring.prepare_poll_remove).
@[direct_array_access; noinline]
fn (mut env IouEnv) iou_cancel_poll(ext_fd int) {
	if !env.watches[ext_fd].armed {
		return
	}
	env.watches[ext_fd].armed = false
	tag := env.watches[ext_fd].tag
	for i in 0 .. env.pending_polls.len {
		if env.pending_polls[i].fd == ext_fd && env.pending_polls[i].tag == tag {
			env.pending_polls.delete(i) // it never reached the ring
			return
		}
	}
	if !io_uring.prepare_poll_remove(&env.worker.ring, ext_fd, tag) {
		io_uring.submit(&env.worker.ring) // the SQ is full: flush it, once
		io_uring.prepare_poll_remove(&env.worker.ring, ext_fd, tag)
	}
}

// iou_grow_watches doubles the table until ext_fd fits (out of line: it runs a
// handful of times per worker lifetime).
@[direct_array_access]
fn (mut env IouEnv) iou_grow_watches(ext_fd int) {
	mut new_len := if env.watches.len == 0 { iou_watch_table_min } else { env.watches.len }
	for new_len <= ext_fd {
		new_len *= 2
	}
	mut grown := []IouWatchEntry{len: new_len}
	for i in 0 .. env.watches.len {
		grown[i] = env.watches[i]
	}
	env.watches = grown
}

// iou_reactor_tombstone records a DEAD slot for client_fd at the tail of
// ext_fd's queue: the watch a tombstone's continuation armed on a persistent fd
// other than the one it is draining (#231; the epoll reactor_tombstone twin).
// Never a live watch and never a dedup: the client is gone. A live single
// watch already on ext_fd is promoted to the queue head first.
@[direct_array_access]
fn (mut env IouEnv) iou_reactor_tombstone(ext_fd int, client_fd int, cont core.WakeFn, udata voidptr) {
	if ext_fd >= env.watches.len {
		env.iou_grow_watches(ext_fd)
	}
	if !env.watches[ext_fd].active {
		env.iou_activate(ext_fd)
		env.watches[ext_fd].conn = unsafe { nil }
		env.watches[ext_fd].client_fd = client_fd
		env.watches[ext_fd].conn_id = 0
		env.watches[ext_fd].cont = cont
		env.watches[ext_fd].udata = udata
		unsafe {
			env.watches[ext_fd].queue.len = 0
		}
	} else if env.watches[ext_fd].queue.len == 0 {
		env.iou_promote(ext_fd, false)
	}
	env.watches[ext_fd].persistent = true
	env.watches[ext_fd].queue << IouParkSlot{
		client_fd: client_fd
		cont:      cont
		udata:     udata
		dead:      true
	}
}

// iou_detach_rejected_watch tears down a watch that a handler registered during a
// call whose OUTCOME rejected the park — a streamed-body head that suspended
// (unsupported: answered 400 and condemned), or .done/.close returned after
// w.watch. Without this, the entry stays active with an armed oneshot poll
// pointing at a connection that is about to be released: a reacquired slot with
// the same pointer AND same fd number would pass every resume guard and have a
// foreign continuation write into the new client's response stream.
//
// For a pool-owned fd the in-flight query's reply must still be consumed IN ORDER
// (protocol sync), so the park is TOMBSTONED — drain_pipelined_iou runs it against
// a scratch buffer and discards — never erased. A request-owned fd is cleared and
// closed (the app's continuation will never run to close it): epoll async_close
// parity. Its armed poll is removed first (iou_cancel_poll). Out of line: no
// request that waits on one fd gets here.
@[noinline]
fn (mut env IouEnv) iou_detach_rejected_watch(ext_fd int, conn &io_uring.Connection) {
	if ext_fd < 0 || ext_fd >= env.watches.len || !env.watches[ext_fd].active {
		return
	}
	if env.watches[ext_fd].queue.len > 0 {
		// Pipelined fd: tombstone THIS conn's slot (keeps the FIFO aligned).
		for i in 0 .. env.watches[ext_fd].queue.len {
			if !env.watches[ext_fd].queue[i].dead && !env.watches[ext_fd].queue[i].stream
				&& env.watches[ext_fd].queue[i].conn == conn {
				env.watches[ext_fd].queue[i].dead = true
				return
			}
		}
		return
	}
	if env.watches[ext_fd].conn != conn {
		return
	}
	if unsafe { conn != nil } && ext_fd == conn.fd {
		// A watch on the client's own socket: drop only the watch, as epoll
		// does. pool_release closes the socket, exactly once; closing it here
		// would let the response go to whatever reuses the number.
		env.iou_drop_watch(ext_fd)
		return
	}
	if env.watches[ext_fd].persistent {
		// Pool-owned single watch: convert to a one-slot dead tombstone (the epoll
		// reactor_orphan_single shape) so the orphaned reply is drained in order
		// and the pooled fd stays open for reuse.
		env.iou_promote(ext_fd, true)
		return
	}
	env.iou_drop_watch(ext_fd)
	C.close(ext_fd)
}

// iou_reactor_clear marks ext_fd's slot free. Only the parked-request record is
// dropped (a pool-owned fd is re-armed by the next watch); a stale poll CQE then
// finds `active == false` and is ignored.
@[direct_array_access; inline]
fn (mut env IouEnv) iou_reactor_clear(ext_fd int) {
	if ext_fd >= 0 && ext_fd < env.watches.len {
		env.watches[ext_fd].active = false
	}
}

// iou_register_watch is installed into Worker.register; it is what worker.watch()
// ultimately calls. It records the watch and queues a oneshot POLL_ADD on the
// external fd — the SQE is flushed by the worker loop's next submit_and_wait.
// Runs on the ring's own worker thread (continuations execute inside the CQE
// dispatch), so SINGLE_ISSUER holds and no synchronization is needed.
fn iou_register_watch(mut w core.EventLoop, ext_fd int, interest core.WatchInterest, cont core.WakeFn, udata voidptr) {
	mut env := unsafe { &IouEnv(w.reactor) }
	// A clientless watch armed during a tombstone run (watch_fd_background, e.g.
	// a CancelRequest) is a watch of its own, never the tombstone's re-arm or
	// step: it takes the live path below.
	if env.rearming_dead && w.client_fd >= 0 {
		// A tombstone's continuation is running (iou_run_tombstone): its
		// watches follow the dead-mode rules, out of line.
		iou_register_dead_watch(mut w, mut env, ext_fd, interest, cont, udata)
		return
	}
	if ext_fd < 0 {
		// A consumer handed us a failed fd (e.g. timerfd_create returned -1); never
		// index the flat table at a negative slot. Arm nothing. It is no watch:
		// one the same call made before stays the call's (last_watched), to
		// park on or to be torn down with (#415).
		env.refused = true
		return
	}
	conn := if w.client_fd >= 0 { env.cur_conn } else { unsafe { nil } }
	if w.last_watched >= 0 && w.last_watched != ext_fd && unsafe { conn != nil } {
		// A second watch from one call: the request parks on one fd only, so
		// the earlier watch ends like any its request does not wait on (#415).
		// (A clientless call may arm many.)
		env.iou_detach_rejected_watch(w.last_watched, env.cur_conn)
	}
	if env.failed_fd >= 0 && iou_names_no_file(ext_fd) {
		// This continuation has just been told that its fd is gone
		// (ready_fd_error), and the one it watches now, that one or another,
		// is not open either: the watch would only fail again, at once, and
		// run the continuation for good (#153). Refused, as epoll_ctl refuses
		// it: the call has no watch.
		w.last_watched = -1
		env.refused = true
		return
	}
	mask := (if interest == .writable { io_uring.pollout } else { io_uring.pollin }) | io_uring.pollerr | io_uring.pollhup
	if ext_fd < env.watches.len && env.watches[ext_fd].active
		&& ((!(w.persistent && env.watches[ext_fd].persistent) && !env.iou_waits(ext_fd, conn))
			|| (env.watches[ext_fd].file.ino != 0 && env.iou_is_stale(ext_fd, iou_file_id(ext_fd)))) {
		// Only a caller-owned fd is shared, by watches that all say so. This
		// is a new file, under the number of one the app closed while it was
		// watched (#342). Recorded beside the old entries, the watch would wait
		// behind them, and their continuations would run on its readiness.
		env.iou_retire(ext_fd)
	}
	env.iou_reactor_watch(ext_fd, conn, cont, udata)
	if w.persistent {
		// Pool-owned fd (watch_persistent): never closed by the runtime. Sticky —
		// re-stamped every park (a fresh single watch resets the entry).
		env.watches[ext_fd].persistent = true
	}
	env.iou_queue_poll(ext_fd, mask)
	w.last_watched = ext_fd
}

// iou_names_no_file reports whether fd is not open. Asked for the watches that
// follow a failed poll only (failed_fd): it is a system call. The number that
// failed can name a file again by the time it is watched: a
// continuation told of the error opens another socket, which gets the lowest
// free number, that one. poll(2) looks the number up as IORING_OP_POLL_ADD
// does, and says so with POLLNVAL.
@[noinline]
fn iou_names_no_file(fd int) bool {
	mut p := C.vanilla_pollfd{
		fd: fd
	}
	return poll.wait(&p, 1, 0) == 1 && p.revents & poll.pollnval != 0
}

// iou_register_dead_watch is iou_register_watch while a tombstone's
// continuation runs (rearming_dead, set by iou_run_tombstone): epoll's
// register_dead_watch twin, out of line likewise.
@[noinline]
fn iou_register_dead_watch(mut w core.EventLoop, mut env IouEnv, ext_fd int, interest core.WatchInterest, cont core.WakeFn, udata voidptr) {
	if ext_fd < 0 {
		// A step away, refused (#257), unless the run has a watch from before,
		// which it keeps.
		env.refused = true
		return
	}
	if w.last_watched >= 0 && w.last_watched != ext_fd {
		env.iou_close_dead_step(w.last_watched, w.client_fd) // see iou_register_watch (#415)
	}
	if env.failed_fd >= 0 && iou_names_no_file(ext_fd) {
		// A fd that is not open (see iou_register_watch): refused likewise.
		w.last_watched = -1
		env.refused = true
		return
	}
	mask := (if interest == .writable { io_uring.pollout } else { io_uring.pollin }) | io_uring.pollerr | io_uring.pollhup
	if ext_fd == env.dead_fd {
		// Tombstone re-arm (iou_run_tombstone): the running tombstone, the
		// head of ext_fd's queue, takes the new continuation and payload (a
		// multi-step chain) and stays dead; the consumed oneshot poll is
		// re-queued. Nothing else in the table changes: a dedup/append here
		// would revive or duplicate the tombstone.
		if env.watches[ext_fd].queue.len > 0 {
			env.watches[ext_fd].queue[0].cont = cont
			env.watches[ext_fd].queue[0].udata = udata
		}
		env.iou_queue_poll(ext_fd, mask)
		w.last_watched = ext_fd
		return
	}
	if ext_fd == w.client_fd && (!w.persistent || env.dead_held
		|| env.iou_is_live_conn_fd(ext_fd)) {
		// A watch on the tombstone's client's own number (#257), refused as in
		// epoll's register_dead_watch: request-owned, it can only be the
		// client's socket; persistent, while iou_run_tombstone holds the
		// number or it is a connection of this worker. Otherwise a pooled fd
		// of this worker took the number before the run: a pooled step.
		w.last_watched = -1
		env.refused = true
		return
	}
	// The tombstone's continuation steps to ANOTHER fd (#231): a persistent
	// one gets a tombstone of its own (its continuation runs in dead mode
	// when it is ready); a request-owned one is left unrecorded and is
	// closed by iou_run_tombstone once the continuation returns.
	w.last_watched = ext_fd
	if w.persistent {
		if ext_fd == int(env.dead_step_fd) {
			// A repeat on the fd this run already stepped to (#257): its dead
			// slot, the tail there, takes the new continuation and payload; a
			// second slot would take the next reply on ext_fd. The poll is
			// queued again, for the interest now asked for.
			last := env.watches[ext_fd].queue.len - 1
			env.watches[ext_fd].queue[last].cont = cont
			env.watches[ext_fd].queue[last].udata = udata
		} else {
			if ext_fd < env.watches.len && env.watches[ext_fd].active
				&& !env.watches[ext_fd].persistent {
				env.iou_retire(ext_fd) // a closed fd's slot: see iou_register_watch (#342)
			}
			env.iou_reactor_tombstone(ext_fd, w.client_fd, cont, udata)
			env.dead_step_fd = i32(ext_fd)
		}
		env.iou_queue_poll(ext_fd, mask)
	}
}

// iou_queue_poll queues the oneshot poll SQE, falling back to the pending list on
// a momentarily-full SQ. The handler has ALREADY committed by the time this runs
// (query submitted) and cannot observe a failure, so the park must not be
// dropped: the worker loop re-queues pending polls right after its next submit
// frees SQ slots. POLL_ADD reports current readiness at submit, so a late arm
// cannot lose the wakeup. A poll armed here before is replaced: another client's
// on a shared fd, or this one's. Kept, each would run the head of the queue once
// more for nothing, and they would pile up for as long as the queue does not
// empty. (Not kept in place of the new one: the app may have closed the file
// since and opened another, which got the number and which the old poll knows
// nothing of.)
@[direct_array_access]
fn (mut env IouEnv) iou_queue_poll(ext_fd int, mask u32) {
	if env.watches[ext_fd].armed {
		env.iou_cancel_poll(ext_fd)
	}
	env.watches[ext_fd].tag++
	tag := env.watches[ext_fd].tag
	env.watches[ext_fd].mask = mask
	env.watches[ext_fd].armed = true
	if io_uring.prepare_tagged_poll(&env.worker.ring, ext_fd, mask, tag) {
		return
	}
	env.pending_polls << PendingIouPoll{
		fd:   ext_fd
		mask: mask
		tag:  tag
	}
	env.deferred = true
}

// iou_waits_past_fin handles a completion that says only that the peer closed
// its half, which the kernel reports to every poll: a watch for room to write
// is not ready by that, and a new oneshot poll would complete at once again. So
// the watch gets a poll that lasts, which completes once more when there is
// room. False where the kernel has none: the continuation runs then.
@[direct_array_access; noinline]
fn (mut env IouEnv) iou_waits_past_fin(ext_fd int, flags u32) bool {
	if flags & io_uring.ioring_cqe_f_more != 0 {
		return true // it is that poll's first completion
	}
	if !env.worker.use_multishot {
		return false
	}
	env.watches[ext_fd].tag++
	return io_uring.prepare_lasting_poll(&env.worker.ring, ext_fd, env.watches[ext_fd].mask,
		env.watches[ext_fd].tag)
}

// iou_retry_pending_polls re-queues polls that hit a full SQ (with their original
// interest mask), keeping the ones that still don't fit. Called by the worker
// loop right after its submit (which frees SQ slots). Out of line: inlined, it
// pushed the read path out of the loop (6% more instructions a request).
@[direct_array_access; noinline]
fn iou_retry_pending_polls(mut env IouEnv) {
	mut kept := 0
	for i in 0 .. env.pending_polls.len {
		p := env.pending_polls[i]
		if env.watches[p.fd].armed && env.watches[p.fd].tag == p.tag {
			if !io_uring.prepare_tagged_poll(&env.worker.ring, p.fd, p.mask, p.tag) {
				env.pending_polls[kept] = p
				kept++
			}
		}
	}
	unsafe {
		env.pending_polls.len = kept
	}
}

// iou_run_deferred does what a batch of completions left for after it: it
// re-queues the polls that met a full SQ, and closes the connections whose
// watch went with its file (iou_retire).
@[noinline]
fn iou_run_deferred(mut env IouEnv, limits Limits, active_conns &core.Counter) {
	iou_retry_pending_polls(mut env)
	for env.pending_polls.len > 0 && io_uring.submit(&env.worker.ring) > 0 {
		iou_retry_pending_polls(mut env) // more than the SQ takes at once
	}
	for env.stranded.len > 0 {
		s := env.stranded.pop()
		mut conn := s.conn
		if !env.iou_ends_stranded(s) {
			continue
		}
		iou_inflight_add(env.worker, 1) // until what it owes is counted by its send
		iou_unpark(env.worker, mut *conn)
		conn.close_after_send = true
		iou_finish_resume(mut env, mut *conn, limits, active_conns)
		iou_inflight_add(env.worker, -1)
	}
	env.deferred = env.pending_polls.len > 0
}

// iou_ends_stranded reports whether the connection that iou_strand noted is to
// be closed for it: not if it was released since, nor if it does not wait there
// (its continuation closed the file, and went on), nor if it waits anew.
@[direct_array_access]
fn (env &IouEnv) iou_ends_stranded(s IouStranded) bool {
	return iou_serves(s.conn, s.conn_id) && s.conn.awaiting_fd == s.fd
		&& !(env.watches[s.fd].active && env.iou_waits(s.fd, s.conn))
}

// iou_event_loop builds the per-invocation EventLoop handle for a handler /
// continuation call. loop_fd is -1 — io_uring has no event-loop fd; the ring
// is reached via env.worker inside register. conn_id is the connection's the
// call serves, 0 where it serves none.
@[inline]
fn iou_event_loop(mut env IouEnv, client_fd int, conn_id u64) core.EventLoop {
	return core.EventLoop{
		client_fd:  client_fd
		loop_fd:    -1
		reactor:    unsafe { voidptr(env) }
		register:   iou_register_watch
		conn_hooks: unsafe { &iou_conn_hooks }
		conn_id:    conn_id
	}
}

// iou_drain_requests answers every complete request currently buffered, appending
// each response to response_buffer, and STOPS at the first request that suspends
// (the connection parks; the rest stay buffered and are drained when the watch
// resumes) or that hands the connection over (core.queue_takeover). It reports
// whether one of the two did: iou_after_burst goes on from there. The async twin
// of drain_iou_requests with the epoll async_drain step contract. CALLER CONTRACT: env.cur_conn must be the connection being drained
// (register reads it to identify the parker).
//
// The caller flushes what was appended.
@[direct_array_access; manualfree]
fn iou_drain_requests(mut env IouEnv, mut conn io_uring.Connection, limits Limits) bool {
	mut left := false // it parked, or is taken over
	mut pos := 0
	// A borrowed static-asset buffer a handler queued via queue_buf, deferred so it
	// can either be sent DIRECTLY (sole response of an unparked burst) or copied
	// into response_buffer IN ORDER before whatever follows.
	mut pend := voidptr(unsafe { nil })
	mut pend_len := i64(0)
	// ONE Worker per burst, not per request: the loop-invariant fields are set once;
	// the per-request fields are reset before each handler call below.
	mut event_loop := iou_event_loop(mut env, conn.fd, conn.conn_id)
	for pos < conn.read_buf.len && conn.awaiting_fd < 0 && !conn.close_after_send {
		if pend != unsafe { nil } {
			unsafe { conn.response_buffer.push_many(pend, int(pend_len)) }
			pend = unsafe { nil }
		}
		total := request_parser.frame_request_length_lim_idx(buf_view(conn.read_buf, pos,
			conn.read_buf.len - pos), limits.max_header_bytes, limits.max_body_bytes)
		if total == -1 {
			break // incomplete — wait for more bytes
		}
		if total < -1 {
			match -total {
				413 { conn.response_buffer << response.status_413_response }
				431 { conn.response_buffer << response.status_431_response }
				else { conn.response_buffer << response.tiny_bad_request_response }
			}

			conn.close_after_send = true
			core.set_queue_buf_allowed(false)
			return false
		}
		req := buf_view(conn.read_buf, pos, total)
		// Borrowing is allowed only when the write buffer is empty, so a borrowed
		// send can be the WHOLE response (see post-loop; a park downgrades it to a
		// copy so ordering survives the deferred flush).
		core.set_queue_buf_allowed(conn.response_buffer.len == 0)
		// Only last_watched can be dirtied between iterations (iou_register_watch
		// is the sole runtime writer during an initial call).
		event_loop.last_watched = -1
		step := call_handler(env.h, req, mut conn.response_buffer, conn.fd, env.state, mut
			event_loop)
		if qb := core.take_queued_buf() {
			pend = qb.ptr
			pend_len = qb.len
		}
		pos += total
		match step {
			.done {}
			.suspend {
				if event_loop.last_watched < 0 {
					// Suspended without a live watch (watch_fd refused its fd, or was
					// never called): nothing would ever resume this request. Flush
					// what was appended, then close (the epoll rule), instead of
					// answering the next pipelined request in its place (the loop
					// condition stops the drain).
					conn.close_after_send = true
				} else {
					// Park: no recv will be armed until the watch resumes. Clear
					// the read deadline — nothing is mid-read, and the sweep must not
					// shut a parked connection down as a slow reader. `idle` is already
					// false: this request's first byte cleared it.
					iou_park(env.worker, mut conn, event_loop.last_watched, event_loop.timeout_ms)
					conn.read_deadline = 0
					left = true
				}
			}
			.close {
				conn.close_after_send = true
			}
		}

		if step != .suspend && event_loop.last_watched >= 0 {
			// The handler registered a watch but did NOT park (.done/.close after
			// w.watch — a contract violation): tear it down so no armed poll can
			// later resume against this (soon-recycled) connection.
			env.iou_detach_rejected_watch(event_loop.last_watched, env.cur_conn)
		}
		// On every step: the slot is the thread's, and what a call left there
		// would reach the next request this worker serves.
		if core.takeover_pending() {
			iou_take_takeover(mut conn, step)
			if conn.takeover != unsafe { nil } {
				left = true
				break // the rest is not HTTP
			}
		}
		// Peer pipelines requests but never reads responses: bail before the pending
		// batch grows without bound.
		if conn.response_buffer.len - conn.bytes_sent > core.max_pending_write_bytes {
			conn.close_after_send = true
		}
	}
	core.set_queue_buf_allowed(false)
	if pend != unsafe { nil } {
		// A sole borrowed response of an UNPARKED, still-open burst is sent DIRECTLY
		// from the borrowed buffer. If the burst parked (iou_send_parked sends from
		// response_buffer) or anything else is pending, copy it in order instead — the
		// write-completion path handles send_buf and response_buffer as alternatives,
		// never both.
		if conn.response_buffer.len == 0 && !left && !conn.close_after_send {
			conn.send_buf = pend
			conn.send_total = int(pend_len)
		} else {
			unsafe { conn.response_buffer.push_many(pend, int(pend_len)) }
		}
	}
	// Compact the consumed prefix, keeping any leftover (partial or parked-behind)
	// request at the buffer front for the resume to drain.
	if pos > 0 {
		leftover := conn.read_buf.len - pos
		if leftover > 0 {
			unsafe {
				C.vanilla_memmove(conn.read_buf.data, &u8(conn.read_buf.data) + pos, u64(leftover))
			}
		}
		unsafe {
			conn.read_buf.len = leftover
		}
	}
	return left
}

// iou_after_burst goes on with a connection whose burst parked, or that was
// taken over in it.
@[noinline]
fn iou_after_burst(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) {
	if conn.takeover != unsafe { nil } && conn.awaiting_fd < 0 {
		if conn.close_after_send {
			iou_mark_response(mut conn)
			iou_end_takeover(mut env, mut conn, limits, active_conns)
		} else {
			iou_serve_takeover(mut env, mut conn, limits, active_conns)
		}
	} else if conn.response_buffer.len > 0 {
		iou_send_parked(mut env, mut conn, limits, active_conns)
	}
}

// iou_start_body_drain is the async twin of start_iou_body_drain: a
// large-body request is answered from its HEAD alone (the handler must complete
// synchronously — a head handler that suspends mid-large-body is unsupported, as
// on epoll, and drops the connection with a 400), then the body is drained and
// discarded by the body_drain machinery. Returns the same tri-state contract as
// the sync twin via `true` = handled / `false` = head incomplete.
@[direct_array_access]
fn iou_start_body_drain(mut env IouEnv, mut conn io_uring.Connection, total int, limits Limits) bool {
	head_len := request_parser.frame_head_len(conn.read_buf)
	if head_len <= 0 || head_len > conn.read_buf.len {
		return false // head not complete in the buffer yet — keep buffering
	}
	// max_body_bytes must hold on the STREAMED path too (mirrors the epoll
	// backend's start_body_drain): the framed path 413s an oversized declared
	// body, and a body large enough to stream must not bypass that limit just
	// because it skips buffering. Close: the unread body makes the stream
	// unrecoverable.
	if limits.max_body_bytes > 0 && total - head_len > limits.max_body_bytes {
		conn.response_buffer << response.status_413_response
		conn.close_after_send = true
		unsafe {
			conn.read_buf.len = 0
		}
		return true
	}
	head := buf_view(conn.read_buf, 0, head_len)
	core.set_queue_buf_allowed(false)
	mut event_loop := iou_event_loop(mut env, conn.fd, conn.conn_id)
	step := call_handler(env.h, head, mut conn.response_buffer, conn.fd, env.state, mut event_loop)
	handed_over := core.takeover_pending()
	iou_drop_takeover()
	if step != .done || handed_over {
		// suspend/close/takeover on a streamed-body head is unsupported (as on epoll):
		// answer 400 and condemn. The handler may ALREADY have registered a watch
		// (armed poll + submitted query) before suspending — tear it down, or the
		// armed poll would later resume against this recycled connection (and a
		// pooled fd's orphaned reply must still be drained in order: tombstoned).
		if event_loop.last_watched >= 0 {
			env.iou_detach_rejected_watch(event_loop.last_watched, env.cur_conn)
		}
		conn.response_buffer << response.tiny_bad_request_response
		conn.close_after_send = true
		unsafe {
			conn.read_buf.len = 0
		}
		return true
	}
	body_in_buf := conn.read_buf.len - head_len
	conn.body_drain = i64(total - head_len) - i64(body_in_buf)
	if conn.body_drain < 0 {
		conn.body_drain = 0
	}
	if conn.body_drain > 0 {
		// The reply waits in response_buffer for the rest of the body: from here
		// on `body_drain > 0` holds one in-flight count, as a parked request
		// does, so that Server.shutdown() waits for it (#422). The end of the
		// body (handle_io_uring_read) or the release (iou_release) returns it.
		iou_inflight_add(env.worker, 1)
	}
	unsafe {
		conn.read_buf.len = 0 // head + buffered body consumed; reuse buffer to drain
	}
	return true
}

// iou_finish_resume completes a connection's `.done` resume: drain any requests
// that were pipelined behind the parked one (they may re-park), then flush the
// held batch — or release / re-arm recv as the state demands. The io_uring
// analogue of epoll's `.done → async_serve` re-drain, split from the poll handler
// so the single-watch and pipelined paths share it. With close_after_send set
// (a .close resume, or one that suspended without a live watch) it only
// flushes, then releases.
fn iou_finish_resume(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) {
	worker := env.worker
	if conn.takeover != unsafe { nil } {
		iou_after_burst(mut env, mut conn, limits, active_conns)
		return
	}
	if conn.read_buf.len > 0 && !conn.close_after_send {
		env.cur_conn = unsafe { &conn }
		if iou_drain_requests(mut env, mut conn, limits) {
			iou_after_burst(mut env, mut conn, limits, active_conns)
			return
		}
	}
	if conn.out_buf.len > 0 {
		return // the send of what it wrote while parked goes first, and comes back here
	}
	if conn.out_counted || conn.resp_len > 0 {
		iou_uncount_output(worker, mut conn) // its send was never posted: the one below counts itself
	}
	if conn.send_buf != unsafe { nil } || conn.response_buffer.len > conn.bytes_sent {
		if !iou_flush_response(worker, mut conn, limits) {
			// SQ full: no op is in flight, so nothing would ever release it.
			iou_release(worker, mut conn, active_conns, limits.max_connections > 0)
		}
		return
	}
	if conn.close_after_send {
		// .close resume (or an error) with nothing pending to send — drop directly;
		// it has no transfer in flight, so releasing here is safe.
		iou_release_closing(worker, mut conn, active_conns, limits.max_connections > 0)
		return
	}
	// Back to reading: a read deadline for a buffered partial, else the idle
	// deadline. A recv that cannot be queued leaves no op in flight — drop the
	// connection (safe: nothing is in flight) instead of stranding it.
	if !iou_arm_recv(worker, mut conn, limits) {
		iou_release(worker, mut conn, active_conns, limits.max_connections > 0)
	}
}

// handle_io_uring_poll runs a parked request's continuation when its watched fd
// fires (the op_poll CQE). The io_uring twin of epoll's async_on_ready. For
// POLL_ADD the CQE res carries the returned event mask (or a negative errno);
// POLLERR/POLLHUP (or an errno) surface as the portable Worker.ready_err.
@[direct_array_access; manualfree]
fn handle_io_uring_poll(cqe &io_uring.Cqe, mut env IouEnv, limits Limits, active_conns &core.Counter) {
	ext_fd := io_uring.decode_ext_fd(cqe.user_data)
	if ext_fd < 0 || ext_fd >= env.watches.len || !env.watches[ext_fd].active
		|| !env.watches[ext_fd].armed
		|| env.watches[ext_fd].tag != io_uring.decode_poll_tag(cqe.user_data) {
		return // no watch, or a later poll than this one (IouWatchEntry.tag)
	}
	if cqe.res >= 0 && u32(cqe.res) & env.watches[ext_fd].mask == 0 {
		if env.iou_waits_past_fin(ext_fd, cqe.flags) {
			return
		}
	} else if cqe.flags & io_uring.ioring_cqe_f_more != 0 {
		env.iou_cancel_poll(ext_fd) // iou_waits_past_fin's, still armed
	}
	env.watches[ext_fd].armed = false
	// Hold an in-flight count across the resume, as the epoll on_watch_ready
	// does: the resumed connection's park count is dropped before its
	// continuation runs, and a .done response is counted only once its send
	// is posted, so without this a shutdown() could see zero in between.
	inflight := env.worker.inflight
	if unsafe { inflight != nil } {
		stdatomic.add_i64(&inflight.n, 1)
	}
	defer {
		env.failed_fd = -1
		if unsafe { inflight != nil } {
			stdatomic.add_i64(&inflight.n, -1)
		}
	}
	res := cqe.res
	if res < 0 {
		env.failed_fd = ext_fd
	}
	ready_err := res < 0 || (u32(res) & (io_uring.pollerr | io_uring.pollhup)) != 0
	// A pipelined fd (multiple parked clients on one multiplexed pg connection):
	// fan this readiness edge out to the queued continuations in submission order.
	if env.watches[ext_fd].queue.len > 0 {
		drain_pipelined_iou(mut env, ext_fd, ready_err, limits, active_conns)
		return
	}
	cont := env.watches[ext_fd].cont
	udata := env.watches[ext_fd].udata
	mut conn := env.watches[ext_fd].conn
	conn_id := env.watches[ext_fd].conn_id
	env.iou_reactor_clear(ext_fd) // consumed; the continuation re-arms if it needs more
	if unsafe { conn == nil } {
		iou_run_background(mut env, ext_fd, cont, udata, ready_err)
		return
	}
	if conn.conn_id != conn_id {
		return
	}
	iou_unpark(env.worker, mut *conn)
	env.cur_conn = conn
	mut event_loop := iou_event_loop(mut env, conn.fd, conn.conn_id)
	step := call_wake(cont, mut conn.response_buffer, ext_fd, ready_err, udata, env.state, mut
		event_loop)
	if core.takeover_pending() {
		iou_take_takeover(mut *conn, step)
	}
	if step != .suspend && event_loop.last_watched >= 0 {
		// Continuation re-watched but did not park (.done/.close after w.watch):
		// tear the stray watch down before the connection moves on / is released.
		env.iou_detach_rejected_watch(event_loop.last_watched, conn)
	}
	iou_resume_step(mut env, mut *conn, step, event_loop.last_watched, event_loop.timeout_ms,
		limits, active_conns)
}

// iou_resume_step does what the continuation of conn's park returned, for one
// that has its fd to itself or that timed out: last_watched and timeout_ms are
// what its event loop was left with.
@[inline]
fn iou_resume_step(mut env IouEnv, mut conn io_uring.Connection, step core.Step, last_watched int, timeout_ms int, limits Limits, active_conns &core.Counter) {
	match step {
		.done {
			iou_finish_resume(mut env, mut conn, limits, active_conns)
		}
		.suspend {
			if last_watched < 0 {
				// Suspended without re-arming a watch (watch_fd got a failed fd, or
				// was never called): nothing would ever resume this connection. Flush what was appended, then release (the epoll rule).
				conn.close_after_send = true
				iou_finish_resume(mut env, mut conn, limits, active_conns)
			} else {
				// Multi-step chain: register already queued a fresh oneshot poll.
				// Stay parked, and send what it appended.
				iou_park(env.worker, mut conn, last_watched, timeout_ms)
				if conn.response_buffer.len > 0 {
					iou_send_parked(mut env, mut conn, limits, active_conns)
				}
				if conn.takeover != unsafe { nil } && !conn.close_after_send {
					iou_takeover_recv(mut env, mut conn, limits, active_conns)
				}
			}
		}
		.close {
			// Flush what the continuation appended, then release (core.Step.close),
			// as the .suspend arm above does for a resume that cannot go on.
			conn.close_after_send = true
			iou_finish_resume(mut env, mut conn, limits, active_conns)
		}
	}
}

// iou_start_background runs ServerConfig.on_worker_start on this worker, once,
// before its loop: the watches it arms have no client. No request is being
// answered, so a buffer queued here would go out with the first response.
@[noinline]
fn iou_start_background(on_worker_start core.WorkerStartFn, mut env IouEnv) {
	core.set_queue_buf_allowed(false)
	mut startup_loop := iou_event_loop(mut env, -1, 0)
	on_worker_start(env.state, mut startup_loop)
	iou_drop_takeover()
}

// iou_run_background runs the continuation of a clientless watch
// (on_worker_start, watch_fd_background) whose fd is ready: there is no
// connection, and its output is discarded. Its slot was cleared before, so the
// watch lives on only if it watches ext_fd again and suspends. On .done or
// .close the runtime closes ext_fd; a run that suspends without it, on another
// fd or on none, keeps it, open and unwatched (core.WorkerStartFn).
@[noinline]
fn iou_run_background(mut env IouEnv, ext_fd int, cont core.WakeFn, udata voidptr, ready_err bool) {
	unsafe {
		env.scratch.len = 0
	}
	mut bg_loop := iou_event_loop(mut env, -1, 0)
	step := call_wake(cont, mut env.scratch, ext_fd, ready_err, udata, env.state, mut bg_loop)
	iou_drop_takeover()
	if step == .suspend && bg_loop.last_watched == ext_fd {
		return
	}
	env.iou_drop_watch(ext_fd) // watched again, and then not kept
	if step != .suspend && env.failed_fd != ext_fd {
		// (The number of a poll that failed names no file of ours: it was
		// closed already, and may be another's by now.)
		C.close(ext_fd)
	}
}

// iou_hold_free_number is backend_epoll's hold_free_number (#257): it holds fd
// number n, a dead client's, for its tombstone's run, so that no fd the run
// creates (nor another thread) gets it. The duplicate is of the server's
// stop eventfd, open for as long as a worker runs, which the run never sees: a
// watch on n is refused before any poll. Returns n, held, or -1 when n is taken. iou_release_hold undoes it.
fn iou_hold_free_number(src int, n int) int {
	held := C.fcntl(src, C.F_DUPFD_CLOEXEC, n)
	if held == n {
		return held
	}
	if held >= 0 {
		C.close(held)
	}
	return -1
}

// iou_release_hold is backend_epoll's release_hold: it closes the hold unless
// the continuation closed it itself and the number may be another's by now.
fn iou_release_hold(src int, held int) {
	pid := C.getpid()
	same := unsafe { C.syscall(C.SYS_kcmp, pid, pid, iou_kcmp_file, src, held) }
	if same == 0 || (same < 0 && C.errno != C.EBADF) {
		C.close(held)
	}
}

// iou_is_live_conn_fd reports whether `fd` is one of this worker's live
// connections (epoll's st.conns[fd] != nil). A scan of the pool: only the cold
// path of a tombstone stepping to a request-owned fd asks.
@[direct_array_access]
fn (env &IouEnv) iou_is_live_conn_fd(fd int) bool {
	w := env.worker
	for i in w.used_lo .. w.conns.len {
		if unsafe { w.conns[i].owner != nil } && w.conns[i].fd == fd {
			return true
		}
	}
	return false
}

// iou_run_tombstone runs the continuation of the tombstone (or released or
// reused slot) at the head of ext_fd's queue, against a throwaway buffer,
// purely to CONSUME its in-flight query result in order (keeping the queue
// aligned with the DB connection's FIFO), then discards it. The run is told
// so: event_loop.orphaned() (#349), as on epoll. Returns false when the
// tombstone stays at the head (its result is not ready yet), true when it was
// popped. Out of line, like epoll's run_tombstone: the worker loop, into
// which drain_pipelined_iou is inlined, carries none of this cold code
// (#257).
@[direct_array_access; noinline]
fn iou_run_tombstone(mut env IouEnv, ext_fd int, slot IouParkSlot, ready_err bool) bool {
	unsafe {
		env.scratch.len = 0
	}
	mut dead_loop := iou_event_loop(mut env, slot.client_fd, 0)
	// A request's tombstone runs orphaned. A clientless slot (a background
	// watch queued on the fd) is no request's: it keeps .ready.
	if slot.client_fd >= 0 {
		dead_loop.reason = .orphaned
	}
	// rearming_dead: a re-arm from this tombstone's continuation updates
	// only this head slot (continuation, udata) and re-queues the oneshot
	// poll; a watch on another fd is a step away (dead_fd). See
	// iou_register_watch.
	env.rearming_dead = true
	env.dead_fd = ext_fd
	env.dead_step_fd = -1
	env.refused = false
	// The dead client's number, unless its connection still holds it, is
	// held for the run (#257): see iou_hold_free_number.
	hold := if slot.client_fd >= 0 && !iou_serves(slot.conn, slot.conn_id) {
		iou_hold_free_number(env.life.stop_fd, slot.client_fd)
	} else {
		-1
	}
	env.dead_held = hold >= 0
	dead_step := call_wake(slot.cont, mut env.scratch, ext_fd, ready_err, slot.udata, env.state, mut
		dead_loop)
	iou_drop_takeover()
	if hold >= 0 {
		iou_release_hold(env.life.stop_fd, hold)
	}
	env.rearming_dead = false
	env.dead_held = false
	env.dead_fd = -1
	stepped := dead_loop.last_watched
	if stepped >= 0 && stepped != ext_fd {
		env.iou_close_dead_step(stepped, slot.client_fd)
	}
	// A step that was refused (its last watch armed nothing) moved away
	// from ext_fd too: it read its reply there (#257). And no reply comes on an
	// fd whose poll failed (failed_fd): there only a new file under the number
	// keeps the tombstone.
	if !env.iou_heads(ext_fd, &slot) {
		// The run handed ext_fd's number, a new file's by then, to a clientless
		// watch, which retired the slot (#413).
		return true
	}
	if dead_step == .suspend && (stepped == ext_fd
		|| (stepped < 0 && !env.refused && ext_fd != env.failed_fd)) {
		if stepped < 0 {
			env.iou_queue_poll(ext_fd, env.watches[ext_fd].mask) // it watched nothing: see drain_pipelined_iou
		}
		return false // result not ready yet — the tombstone stays at the head
	}
	// Done with ext_fd, or stepped to another fd (or tried to): pop the
	// tombstone, which would otherwise run against the next client's
	// reply (#231).
	env.iou_pop_head(ext_fd, &slot)
	return true
}

// iou_close_dead_step closes stepped, a fd that the running tombstone's
// continuation watched and will not wait on, when it is a request-owned one,
// which iou_register_dead_watch left unrecorded (#231): its client is gone, so
// close it (iou_detach_rejected_watch's rule). A persistent step stays (a
// tombstone now, so active), and so does the dead client's own number, or a
// connection's (a watch on the former is refused, and the run held it, so no fd
// the run created has it: #257).
fn (env &IouEnv) iou_close_dead_step(stepped int, client_fd int) {
	if stepped == env.dead_fd || stepped == client_fd
		|| (stepped < env.watches.len && env.watches[stepped].active)
		|| env.iou_is_live_conn_fd(stepped) {
		return
	}
	C.close(stepped)
}

// drain_pipelined_iou fans one readiness edge on a multiplexed pg connection out
// to the clients queued on it, in submission order — the io_uring twin of epoll's
// drain_pipelined. The queue head aligns with the connection's front in-flight
// query, so heads are run until one cannot complete yet (.suspend): by FIFO, if
// the front query is not ready no later one is either. Each .done is finished
// (leftover drained + batch flushed) before the next head runs.
@[direct_array_access; manualfree]
fn drain_pipelined_iou(mut env IouEnv, ext_fd int, ready_err bool, limits Limits, active_conns &core.Counter) {
	for env.watches[ext_fd].queue.len > 0 {
		slot := env.watches[ext_fd].queue[0]
		if slot.stream {
			if !iou_run_wait(mut env, ext_fd, ready_err, limits, active_conns) {
				break
			}
			continue
		}
		mut conn := slot.conn
		// A tombstoned or released/reused slot: its continuation runs to consume
		// its in-flight result, which is discarded (iou_run_tombstone). So does
		// a clientless watch that waits among them. Never touch conn state for
		// a dead slot beyond its identity.
		if slot.dead || !iou_serves(conn, slot.conn_id) {
			if !iou_run_tombstone(mut env, ext_fd, slot, ready_err) {
				break // its result is not ready yet, so no later one is either
			}
			continue
		}
		iou_unpark(env.worker, mut *conn)
		env.cur_conn = conn
		mut event_loop := iou_event_loop(mut env, conn.fd, conn.conn_id)
		env.refused = false
		step := call_wake(slot.cont, mut conn.response_buffer, ext_fd, ready_err, slot.udata,
			env.state, mut event_loop)
		if core.takeover_pending() {
			iou_take_takeover(mut *conn, step)
		}
		if step != .suspend && event_loop.last_watched >= 0
			&& (event_loop.last_watched != ext_fd || !env.iou_heads(ext_fd, &slot)) {
			// Continuation watched a DIFFERENT fd but did not park: stray watch —
			// tear it down. (A non-suspend re-watch of ext_fd itself just updated
			// this same queue slot, which the .done/.close arms below then pop.
			// Unless that slot had ended (iou_heads): the re-watch is another
			// one.)
			env.iou_detach_rejected_watch(event_loop.last_watched, conn)
		}
		match step {
			.done {
				// Pop BEFORE finishing: the finish re-drain may read a request
				// pipelined behind this one and re-park the client on ext_fd
				// (appended at the tail). And if this pop DRAINED the queue, clear
				// the slot BEFORE finishing: a re-park inside iou_finish_resume must
				// become a FRESH, live single watch — a trailing "queue empty ⇒
				// active=false" epilogue would deactivate that re-park's watch and
				// strand its request forever (its poll CQE would find active=false
				// and be dropped as stale).
				env.iou_pop_head(ext_fd, &slot)
				iou_finish_resume(mut env, mut *conn, limits, active_conns)
			}
			.suspend {
				stepped := event_loop.last_watched
				if stepped != ext_fd && (stepped >= 0 || env.refused
					|| ext_fd == env.failed_fd || !env.iou_heads(ext_fd, &slot)) {
					// The head stepped to another fd (a backoff timer, a second
					// upstream), or tried to and was refused: it no longer waits
					// on ext_fd. Pop it, or its old continuation would run against
					// the next client's reply here (#231, #414), park the
					// connection on the fd it now waits on, and go on with the new
					// head: the edge may carry its reply too. Or ext_fd itself is
					// gone (failed_fd): no reply will come, and the clients behind
					// must hear of it too.
					env.iou_pop_head(ext_fd, &slot)
					if stepped < 0 {
						// Nothing would resume it: send what it appended and
						// close, as for any request that suspends without a watch.
						conn.close_after_send = true
						iou_finish_resume(mut env, mut *conn, limits, active_conns)
						continue
					}
					iou_park(env.worker, mut *conn, stepped, event_loop.timeout_ms)
					if conn.response_buffer.len > 0 {
						iou_send_parked(mut env, mut *conn, limits, active_conns)
					}
					continue
				}
				// Front query not ready yet. The continuation re-armed ext_fd in place
				// (iou_reactor_watch found it already queued — no duplicate) and
				// register queued a fresh oneshot poll, or it watched nothing at
				// all, which keeps its place too. Keep it at the head and stop:
				// nothing behind it is ready.
				if stepped < 0 {
					env.iou_queue_poll(ext_fd, env.watches[ext_fd].mask)
				}
				iou_park(env.worker, mut *conn, ext_fd, event_loop.timeout_ms)
				if conn.response_buffer.len > 0 {
					iou_send_parked(mut env, mut *conn, limits, active_conns)
				}
				break
			}
			.close {
				env.iou_pop_head(ext_fd, &slot)
				conn.close_after_send = true
				iou_finish_resume(mut env, mut *conn, limits, active_conns)
			}
		}
	}
	// No trailing epilogue on purpose: deactivation happens INLINE at each pop that
	// drains the queue (iou_reactor_clear_if_drained above), always BEFORE a
	// continuation/finish that could re-park on this same fd. The drained queue's
	// buffer is retained either way (len 0 from the delete(0)s; the next pipeline
	// cycle on this pool-owned fd refills it without reallocating).
}

// iou_heads reports whether `slot`, as it was before its continuation ran from
// the head of ext_fd's queue, still has that place (epoll's Reactor.heads). It
// has not when the run
//   • closed ext_fd and gave the number, a new file's by then, to a clientless
//     watch (iou_retire): the slot went with the old file;
//   • watched ext_fd again, then another fd (iou_register_watch): the reply it
//     asked for there is still due, and its slot stays as the tombstone that
//     consumes it.
@[direct_array_access; inline]
fn (env &IouEnv) iou_heads(ext_fd int, slot &IouParkSlot) bool {
	return env.watches[ext_fd].queue.len > 0
		&& env.watches[ext_fd].queue[0].conn == slot.conn
		&& env.watches[ext_fd].queue[0].conn_id == slot.conn_id
		&& env.watches[ext_fd].queue[0].client_fd == slot.client_fd
		&& env.watches[ext_fd].queue[0].dead == slot.dead
		&& !env.watches[ext_fd].queue[0].stream
}

// iou_pop_head takes the slot that just ran off ext_fd's queue, unless it has
// not its place any more (iou_heads).
@[direct_array_access; inline]
fn (mut env IouEnv) iou_pop_head(ext_fd int, slot &IouParkSlot) {
	if env.iou_heads(ext_fd, slot) {
		env.watches[ext_fd].queue.delete(0)
		env.iou_reactor_clear_if_drained(ext_fd)
	}
}

// iou_reactor_clear_if_drained deactivates ext_fd's watch when its pipelined
// queue has just been fully consumed. MUST run before any continuation or finish
// that could re-park on ext_fd (see the .done arm of drain_pipelined_iou).
@[direct_array_access; inline]
fn (mut env IouEnv) iou_reactor_clear_if_drained(ext_fd int) {
	if env.watches[ext_fd].queue.len == 0 {
		if env.watches[ext_fd].armed {
			env.iou_cancel_poll(ext_fd) // it watched ext_fd again, and then answered
		}
		env.watches[ext_fd].active = false
	}
}
