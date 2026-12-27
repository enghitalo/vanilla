module backend_epoll

// The epoll worker's request-serving path: client reads, per-request handler
// dispatch (pipelining, large-body streaming-drain, sendfile hand-off,
// batched flushes) and the watch/park/resume runtime, all driven by the ONE
// worker loop in worker_linux.c.v (process_events_plain).
//
// There is ONE handler contract (core.Handler). A handler that never waits
// just appends its response and returns `.done` — that is the whole hot path.
// A handler that needs to wait on something (a DB socket, an upstream
// connection, a timerfd, the client becoming writable, ...) calls
// `event_loop.watch_fd(fd, interest, continuation, payload)` and returns `.suspend`.
// The worker registers the external fd in its OWN epoll, PARKS the connection
// (its response is not produced yet), and goes on serving other connections.
// When `ext_fd` is ready the worker runs the continuation, which appends the
// response and returns `.done` (send + unpark) or re-arms a watch and returns
// `.suspend` (multi-step chains: connect → send → recv).
//
// The DB driver, reverse-proxy/upstream calls, timers, and SSE/WebSocket
// backpressure are all CONSUMERS of that one `watch` primitive — see the
// async-runtime umbrella issue. Cross-request pipelining (a per-fd FIFO) and
// pool-owned, non-closing watched fds (watch_persistent — a client disconnect
// tombstones the parked request and leaves the fd open for reuse) have
// landed, and so have park deadlines (Limits.park_timeout_ms,
// watch_fd_deadline: park_deadline_linux.c.v), which resume a park whose fd
// never became ready with the timeout reason.
import core
import epoll
import http1_1.request_parser
import http1_1.response
import sync.stdatomic

#include <errno.h>
#include <fcntl.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_memmove(dest voidptr, src voidptr, n u64) voidptr
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int

fn C.fcntl(fd int, cmd int, arg int) int
fn C.getpid() int

// kcmp_file is KCMP_FILE, the first of the kernel's enum kcmp_type: defined
// here rather than taken from <linux/kcmp.h>, which needs the kernel headers
// installed (a minimal musl image has none).
const kcmp_file = 0

// WatchEntry records one parked request: which client connection is waiting, the
// continuation to run when the watched fd is ready, and the consumer's opaque
// context handed back via Worker.udata. `active` is the slot's occupancy flag:
// the table is indexed by fd (a flat array, not a hashmap), so a cleared slot is
// just `active = false` rather than an erased key.
//
// `queue` is EMPTY for the overwhelming common case of one watch per fd (a
// timerfd, an SSE stream, a single in-flight query): the active/client_fd/cont/
// udata fields drive everything and there is no extra allocation. It is populated
// only when a SECOND distinct client parks on an already-active fd — i.e. a
// pg_async connection carrying pipelined queries (see async_db cross-request
// pipelining). Then `queue` is the FIFO of parked clients, `client_fd/cont/udata`
// are unused, and on_watch_ready drains it in submission order.
struct WatchEntry {
mut:
	active bool
	// events is what the watch waits for, EPOLLIN or EPOLLOUT: an event without
	// it (and without an error) is not the watch's (on_watch_ready). With a
	// queue it is what the fd is registered for: what the head waits for, until
	// another takes its place (drain_pipelined).
	events    u32
	client_fd int
	// added: the batch (Reactor.batch) in which register_watch last ADDed this
	// fd to the epoll set, or last watched the client's own socket. An event the
	// same batch collected for the number is older than that registration: stale
	// (see the worker loop). Beside `active`, on the line the dispatch loads
	// anyway.
	added u64
	cont  core.WakeFn = unsafe { nil }
	udata voidptr
	queue []ParkSlot // empty = single watch; non-empty = pipelined (multi-client) fd
	// persistent: the fd is a long-lived, caller-owned resource (a pooled DB
	// connection), armed via watch_persistent. When the client parked on it
	// disconnects mid-query the runtime must NOT close it — it tombstones the parked
	// request (drains + discards the orphaned reply in order) and leaves the fd open
	// for reuse, instead of forcing a reconnect + re-handshake. Sticky once set, so a
	// re-arm cycle that momentarily reverts the slot to single-watch keeps it.
	persistent bool
}

// ParkSlot is one parked client on a pipelined fd: the same (client, continuation,
// udata) triple a single WatchEntry holds, but queued so that one readable edge on
// a multiplexed pg connection can complete several requests in submission order.
// `dead` marks a client that disconnected while still parked: its slot STAYS in the
// queue (removing it would desync the queue from the connection's in-flight FIFO,
// and the freed client_fd could be reused by a new connection — ABA), but its
// continuation is run against a throwaway buffer so its query result is still
// consumed in order and the response discarded.
// `events` is what this one waits for. The fd has one registration, and it is the
// head's: a slot behind it only says here what it will wait for (#445).
struct ParkSlot {
mut:
	client_fd int
	cont      core.WakeFn = unsafe { nil }
	udata     voidptr
	dead      bool
	// stream: a wait of watch_fd_stream, which did not park its connection. The
	// connection may have several, here too (stream_watch_linux.c.v).
	stream bool
	events u32
}

// Reactor is the per-worker watch registry: a flat array indexed by the
// external fd (NOT a hashmap) — the same fd-indexed, doubling-grown layout the
// synchronous path already uses for `PlainState.conns`. Watch/resume/clear are
// then plain array writes with no hashing or per-request allocation (the event
// loop's hot lookup is `watches[fd].active`). One per worker thread, no lock.
struct Reactor {
mut:
	watches []WatchEntry
	// Sticky "any watch was ever armed on this worker" flag. The event loop
	// checks it before probing the watch table, so a server whose handlers never
	// suspend (and with no on_worker_start watch) pays ONE predictable bool test
	// per event instead of an fd-indexed table load — the pure-sync fast path.
	armed bool
	// Set around a tombstoned slot's continuation (run_tombstone):
	// a re-arm of the tombstone's own fd re-arms it in epoll and updates only the
	// head slot's continuation and udata (a multi-step chain), never dedups or
	// appends (a dedup match could hand a live slot the dead continuation; a
	// dedup that skips dead slots would append a duplicate). A watch on any other
	// fd is a step away: see dead_fd.
	rearming_dead bool
	// refused: the continuation running from a queue (a tombstone, or a live
	// head) asked for a watch that was refused (a failed fd, or one epoll does
	// not take). Reset before each such run; read only when the run's last
	// watch armed nothing: it then tried to step away from the queue's fd,
	// which "watched nothing" does not mean (#257, #414).
	refused bool
	// dead_held: run_tombstone holds the running tombstone's client's number
	// (hold_free_number), so a watch on that number names the hold (#257).
	dead_held bool
	// dead_step_fd: the persistent fd the running tombstone's continuation
	// last stepped to, which got a dead slot at the tail of its queue; -1 when
	// none. A repeat watch on it in the same run updates that slot (#257). Only
	// the last one: a run that steps X, then Y, then X again queues a second
	// slot on X (one watch per step, as on the live path). These three sit in
	// the padding before dead_fd, an i32 so that they fit: the Reactor, a local
	// of the worker loop, keeps its size and every field its offset.
	dead_step_fd i32 = -1
	// dead_fd: the fd whose tombstone is running while rearming_dead is set. A
	// watch on any OTHER fd is the continuation stepping away (a retry on a
	// fresh connection, a second upstream, a backoff timer), not a re-arm: see
	// register_watch (#231).
	dead_fd int = -1
	// The wait of watch_fd_stream whose continuation runs now
	// (stream_watch_linux.c.v): what a registration may do with its payload
	// (run_none: none runs), whether it registered again on its fd, that fd,
	// and the payload.
	run       u8
	run_again bool
	run_fd    int = -1
	run_key   voidptr
	// The worker's batch counter: one per epoll_wait (see WatchEntry.added).
	batch u64
	// The worker's connection table, for its stale stamps
	// (PlainState.mark_stale): a watch fd the runtime closes invalidates the
	// events for its number that the batch already collected. nil for a bare
	// Reactor (unit tests).
	st &PlainState = unsafe { nil }
	// The `response` handed to a continuation that has no client to answer
	// (a clientless background watch, or a tombstone draining a disconnected
	// client's reply), whose output is discarded. Reused (len reset, capacity
	// kept) rather than a fresh array per call: a tombstone's continuation
	// renders its whole response before the runtime drops it, and a fresh
	// array grew per disconnect, a leak under -gc none.
	scratch []u8
}

// hold_free_number holds fd number n, a dead client's, while that client's
// tombstone runs its continuation (#257). The kernel hands the first fd the
// run creates (a backoff timer, a fresh connection) the lowest free number,
// on an idle server often n, and the runtime never closes n for the run: a
// watch on n can also be the continuation reaching for its client's socket,
// and by then n may be another worker's connection. So that fd leaked. Held,
// n goes to no one, neither the run nor another thread: an fd the run
// creates gets another number, which run_tombstone closes, and a watch on n
// names the hold, which register_dead_watch refuses. F_DUPFD_CLOEXEC takes
// the lowest free number from n and never replaces an open fd. Returns n,
// held, or -1 when n is taken: an fd the run creates then gets n only if its
// holder closes it meanwhile, a leak, never a wrong close. Cold: one fcntl
// per tombstone run; release_hold undoes it.
fn hold_free_number(epoll_fd int, n int) int {
	held := C.fcntl(epoll_fd, C.F_DUPFD_CLOEXEC, n)
	if held == n {
		return held
	}
	if held >= 0 {
		C.close(held)
	}
	return -1
}

// release_hold closes the hold that hold_free_number put at number held, a
// duplicate of src, unless that number no longer refers to it: a
// continuation that closed its client's number itself (misuse: the runtime
// owns that socket) closed the hold, and the number may be another worker's
// by now. kcmp(KCMP_FILE) tells whether two fds share one open file, as a
// duplicate and its source do. An fstat inode cannot: every epoll fd, timerfd
// and eventfd shares one. EBADF: the number is free, nothing to close. Where
// kcmp is unavailable (ENOSYS, or a seccomp filter's EPERM), the hold is
// closed unchecked.
fn release_hold(src int, held int) {
	pid := C.getpid()
	same := unsafe { C.syscall(C.SYS_kcmp, pid, pid, kcmp_file, src, held) }
	if same == 0 || (same < 0 && C.errno != C.EBADF) {
		C.close(held)
	}
}

// close_watch_fd DELs and closes a request-owned watch fd, stamping its
// number first: the stamp must precede the close that frees it (mark_stale).
@[inline]
fn (mut r Reactor) close_watch_fd(epoll_fd int, fd int) {
	if r.st != unsafe { nil } {
		r.st.mark_stale(fd)
	}
	epoll.remove_fd_from_epoll(epoll_fd, fd)
}

// detach_watch_fd takes fd, a watch fd the app keeps, out of the epoll set
// without closing it, once a continuation stopped waiting on it (it stepped
// to another fd, or to none). That continuation has run by then, and it owns
// fd: it may have closed it. The close dropped the registration, and the
// number may name another file now, maybe a connection the accept thread
// just registered here, which a DEL by number would take out of the set: its
// request would never be read (#337). So, as the worker loop does for a
// leftover's event, only an open fd that is not a socket accepted on the
// listener is detached (leftover_fd), and never the mailbox's eventfd, which
// a subscription during the continuation may have made with the freed
// number. A number the continuation watched again never gets here (callers
// check last_watched and the table). What is left is a check-then-act gap:
// another thread would have to take the number, close it, and have it
// accepted again, between the getsockname and the DEL. One getsockname per
// step away, never on a re-arm of the same fd.
@[noinline]
fn (mut r Reactor) detach_watch_fd(epoll_fd int, fd int) {
	if r.app_fd(fd) {
		epoll.detach_fd_from_epoll(epoll_fd, fd)
	}
}

// app_fd reports whether the number fd, which a watch has or had, is still a
// file of the app's (see detach_watch_fd).
fn (r &Reactor) app_fd(fd int) bool {
	return r.st == unsafe { nil }
		|| (r.st.leftover_fd(fd) && !(r.st.mbox_armed && fd == r.st.mbox.wake_fd))
}

// reactor_clear_if_drained deactivates ext_fd's watch when its pipelined queue
// has just been fully consumed. MUST run at the pop that drains the queue,
// BEFORE any continuation/serve that could re-park on ext_fd: a trailing
// "queue empty ⇒ active=false" epilogue would run AFTER such a re-park updated
// the (stale) head fields in place, deactivating the re-park's live watch and
// stranding its request forever (vanilla#100 hazard 1).
@[direct_array_access; inline]
fn (mut r Reactor) reactor_clear_if_drained(ext_fd int) {
	if ext_fd >= 0 && ext_fd < r.watches.len && r.watches[ext_fd].queue.len == 0 {
		r.watches[ext_fd].active = false
	}
}

// heads reports whether `slot`, as it was before its continuation ran from the
// head of ext_fd's queue, still has that place. It has not when the run
//   • closed ext_fd and gave the number, a new file's by then, to a clientless
//     watch (waits_on): the slot went with the old file;
//   • watched ext_fd again, then another fd (register_watch): the reply it
//     asked for there is still due, and its slot stays as the tombstone that
//     consumes it.
@[direct_array_access; inline]
fn (r &Reactor) heads(ext_fd int, slot &ParkSlot) bool {
	return r.watches[ext_fd].queue.len > 0
		&& r.watches[ext_fd].queue[0].client_fd == slot.client_fd
		&& r.watches[ext_fd].queue[0].dead == slot.dead && !r.watches[ext_fd].queue[0].stream
}

// pop_head takes the slot that just ran off ext_fd's queue, and deactivates the
// watch if it was the last one. Nothing to do when the slot has not its place
// any more (heads).
@[direct_array_access; inline]
fn (mut r Reactor) pop_head(ext_fd int, slot &ParkSlot) {
	if r.heads(ext_fd, slot) {
		r.watches[ext_fd].queue.delete(0)
		r.reactor_clear_if_drained(ext_fd)
	}
}

// reactor_watch records (or rearms) the watch for ext_fd, growing the flat table
// by doubling if the fd is past the current bound — mirroring state_for's growth
// so high fd numbers stay O(1)-indexed with no hashing. WatchEntry.events takes
// `events` only from a watch that is alone or the head.
@[direct_array_access]
fn (mut r Reactor) reactor_watch(ext_fd int, client_fd int, cont core.WakeFn, udata voidptr, events u32) {
	if ext_fd >= r.watches.len {
		r.grow_watches(ext_fd)
	}
	if !r.watches[ext_fd].active {
		// Fresh watch — the single-watch fast path (timerfd / SSE / one query).
		// Reset the fields in place and REUSE the slot's (already-empty) queue
		// rather than assigning a `WatchEntry{}` literal: the literal default-inits
		// the omitted `queue []ParkSlot` to a fresh empty array — one heap
		// allocation per park, which leaks under `-gc none`. Semantics are
		// identical to the literal (persistent reset to false; register_watch
		// re-stamps it right after when the fd is pool-owned).
		r.watches[ext_fd].active = true
		r.watches[ext_fd].client_fd = client_fd
		r.watches[ext_fd].cont = cont
		r.watches[ext_fd].udata = udata
		r.watches[ext_fd].persistent = false
		r.watches[ext_fd].events = events
		unsafe {
			r.watches[ext_fd].queue.len = 0
		}
		return
	}
	// The fd already has a parked watch. A SECOND distinct client on the same fd
	// means it is multiplexing (a pipelined pg connection): promote to a queue and
	// fan the readiness out in submission order. A re-arm by an ALREADY-parked
	// client (the front continuation asking for more bytes) updates in place — never
	// a duplicate append.
	if r.watches[ext_fd].queue.len == 0 {
		if r.watches[ext_fd].client_fd == client_fd {
			r.watches[ext_fd].cont = cont
			r.watches[ext_fd].udata = udata
			r.watches[ext_fd].events = events
			return
		}
		// Promote: move the existing head into the queue (len is 0 here), then the
		// dedup loop below appends the newcomer. Push into the slot's RETAINED
		// buffer rather than assigning a `[ParkSlot{...}]` literal: the literal
		// reallocates the queue every promote cycle, which leaks under -gc none.
		// The buffer grows once to the max pipeline depth and is reused thereafter
		// (drain resets len to 0 without freeing).
		r.watches[ext_fd].queue << ParkSlot{
			client_fd: r.watches[ext_fd].client_fd
			cont:      r.watches[ext_fd].cont
			udata:     r.watches[ext_fd].udata
			events:    r.watches[ext_fd].events
		}
	}
	for i in 0 .. r.watches[ext_fd].queue.len {
		// Match the LIVE slots of parked requests only: a tombstone must never
		// be revived by a new park whose client_fd happens to match (a reused
		// fd), nor a stream's wait be taken for the park. The tombstone still
		// drains its own orphaned reply first; the new park queues behind it,
		// which is also FIFO-correct (its query was submitted later). Tombstone
		// re-arms never reach this function (see rearming_dead in register_watch).
		if !r.watches[ext_fd].queue[i].dead && !r.watches[ext_fd].queue[i].stream
			&& r.watches[ext_fd].queue[i].client_fd == client_fd {
			r.watches[ext_fd].queue[i].cont = cont
			r.watches[ext_fd].queue[i].udata = udata
			r.watches[ext_fd].queue[i].events = events
			if i == 0 {
				r.watches[ext_fd].events = events
			}
			return
		}
	}
	r.watches[ext_fd].queue << ParkSlot{
		client_fd: client_fd
		cont:      cont
		udata:     udata
		events:    events
	}
}

// mask_for is what ext_fd is to be registered for when a watch that waits for
// `events` is made on it, or made again: the watch's own interest if it is alone
// there or the head of the queue, and otherwise the one the fd has. Only the
// head decides (#445): with one interest for all, the last one registered, a head
// that waits to write its query was not run once another waited to read, and the
// reply they both waited for never came.
@[direct_array_access; inline]
fn (r &Reactor) mask_for(ext_fd int, at_head bool, events u32) u32 {
	if at_head || ext_fd >= r.watches.len || !r.watches[ext_fd].active {
		return events
	}
	return r.watches[ext_fd].events
}

// leads reports whether client_fd's own request is the one that ext_fd's active
// slot runs next: alone there, or the live head of the queue.
@[direct_array_access; inline]
fn (r &Reactor) leads(ext_fd int, client_fd int) bool {
	if ext_fd >= r.watches.len {
		return true
	}
	if r.watches[ext_fd].queue.len == 0 {
		return r.watches[ext_fd].client_fd == client_fd
	}
	head := &r.watches[ext_fd].queue[0]
	return head.client_fd == client_fd && !head.dead && !head.stream
}

// grow_watches doubles the table until ext_fd fits. Out of line: the table
// starts at conn_table_min and grows a handful of times per worker lifetime.
@[direct_array_access]
fn (mut r Reactor) grow_watches(ext_fd int) {
	mut new_len := if r.watches.len == 0 { conn_table_min } else { r.watches.len }
	for new_len <= ext_fd {
		new_len *= 2
	}
	mut grown := []WatchEntry{len: new_len}
	for i in 0 .. r.watches.len {
		grown[i] = r.watches[i]
	}
	r.watches = grown
}

// reactor_tombstone records a DEAD slot for client_fd at the tail of ext_fd's
// queue: the watch a tombstone's continuation armed on a persistent fd other
// than the one it is draining (#231). Never a live watch, and never a dedup on
// client_fd: the client is gone, and a new connection may already hold its
// number, maybe parked on ext_fd itself (a dedup would hand that live slot the
// dead continuation). A live single watch already on ext_fd is promoted to the
// queue head first, as reactor_watch does. The slot then drains like any
// tombstone: its continuation runs, against the scratch buffer, when ext_fd
// is ready.
@[direct_array_access]
fn (mut r Reactor) reactor_tombstone(ext_fd int, client_fd int, cont core.WakeFn, udata voidptr, events u32) {
	if ext_fd >= r.watches.len {
		r.grow_watches(ext_fd)
	}
	if !r.watches[ext_fd].active {
		r.watches[ext_fd].active = true
		r.watches[ext_fd].client_fd = client_fd
		r.watches[ext_fd].cont = cont
		r.watches[ext_fd].udata = udata
		r.watches[ext_fd].events = events
		unsafe {
			r.watches[ext_fd].queue.len = 0
		}
	} else if r.watches[ext_fd].queue.len == 0 {
		r.watches[ext_fd].queue << ParkSlot{
			client_fd: r.watches[ext_fd].client_fd
			cont:      r.watches[ext_fd].cont
			udata:     r.watches[ext_fd].udata
			events:    r.watches[ext_fd].events
		}
	}
	r.watches[ext_fd].persistent = true
	r.watches[ext_fd].queue << ParkSlot{
		client_fd: client_fd
		cont:      cont
		udata:     udata
		dead:      true
		events:    events
	}
}

// reactor_clear marks ext_fd's slot free. The fd itself stays in epoll (a
// pool-owned connection is re-armed by the next watch); only the parked-request
// record is dropped, so a stale readiness edge finds `active == false` and is
// ignored.
@[direct_array_access; inline]
fn (mut r Reactor) reactor_clear(ext_fd int) {
	if ext_fd >= 0 && ext_fd < r.watches.len {
		r.watches[ext_fd].active = false
	}
}

// retire_stale frees the active slot of fd, whose file the app closed under
// the watch (#342): a timed-out caller-owned watch's tombstone, the requests
// queued behind a head that closed their pipelined fd. The kernel removed
// the closed file from the epoll set, and fd now names another file, which
// the caller has just met: a connection the accept thread registered, or an
// fd a watch registers. The slot's entries wait on the closed file, which
// reports nothing any more, so none of them runs: a tombstone goes without
// its draining run (no reply can come), and a request parked there is
// closed, as nothing can resume it (on_park_timeout closes a park that lost
// its watch the same way). Out of line: only an app that closes a watched fd
// gets here. The waits first: a connection may be parked there too, and closes
// after its waits' last calls (#462).
@[direct_array_access; noinline]
fn (mut r Reactor) retire_stale(epoll_fd int, fd int) {
	if r.st != unsafe { nil } {
		if r.watches[fd].queue.len == 0 {
			r.close_stranded(epoll_fd, fd, r.watches[fd].client_fd)
		}
		for i in 0 .. r.watches[fd].queue.len {
			if r.watches[fd].queue[i].stream {
				r.strand_wait(r.watches[fd].queue[i])
			}
		}
		for i in 0 .. r.watches[fd].queue.len {
			if !r.watches[fd].queue[i].stream && !r.watches[fd].queue[i].dead {
				r.close_stranded(epoll_fd, fd, r.watches[fd].queue[i].client_fd)
			}
		}
	}
	r.watches[fd].active = false
	r.watches[fd].persistent = false
	unsafe {
		r.watches[fd].queue.len = 0
	}
}

// close_stranded closes connection c if it is parked on fd, a watch fd that
// was closed under it (retire_stale). The unpark comes first, so the close
// leaves fd, another file's number now, alone. Never c == fd: only the
// runtime closes a connection's own socket, and that close ends its watch.
@[direct_array_access]
fn (mut r Reactor) close_stranded(epoll_fd int, fd int, c int) {
	mut st := r.st
	if c < 0 || c == fd || c >= st.conns.len {
		return
	}
	mut cs := st.conns[c]
	if unsafe { cs == nil } || cs.awaiting_fd != fd {
		return
	}
	unpark_conn(mut st, mut cs)
	close_conn(epoll_fd, c, st.active_conns, mut st)
}

// waits_on reports whether fd's active slot belongs to a continuation that
// runs now, for client_fd (the caller): a pipelined head, a timed-out park, a
// clientless slot in a queue (on_park_timeout, drain_pipelined and
// run_tombstone keep the slot in place while they run it). Its watch is the
// run's re-arm, which updates the slot in place, and its caller reads the slot
// again once it returns: never retired there (retire_stale). A dead client's
// tombstone re-arms through register_dead_watch, which does not ask. A
// clientless watch from its run, or from a live head's (watch_fd_background),
// is not the run's own: once fd names a new file, the slot it runs from is
// retired with the others that waited on the old one, or the new watch would
// queue behind it and run on the old file's event (#413).
@[direct_array_access]
fn (r &Reactor) waits_on(fd int, client_fd int) bool {
	if client_fd < 0 {
		return r.rearming_dead && fd == r.dead_fd && r.watches[fd].queue.len > 0
			&& r.watches[fd].queue[0].client_fd < 0
	}
	if r.watches[fd].queue.len == 0 {
		return r.watches[fd].client_fd == client_fd
	}
	for i in 0 .. r.watches[fd].queue.len {
		if !r.watches[fd].queue[i].dead && !r.watches[fd].queue[i].stream
			&& r.watches[fd].queue[i].client_fd == client_fd {
			return true
		}
	}
	return false
}

// reactor_mark_dead tombstones the queued slot for client_fd on a pipelined ext_fd
// (the client disconnected mid-pipeline). The slot is kept so the queue stays
// aligned with the connection's in-flight FIFO; drain_pipelined consumes its
// result in order and discards it. Identified by client_fd, never re-looked-up
// against st.conns, so a reused fd cannot be mistaken for the dead client.
@[direct_array_access]
fn (mut r Reactor) reactor_mark_dead(ext_fd int, client_fd int) {
	if ext_fd < 0 || ext_fd >= r.watches.len {
		return
	}
	for i in 0 .. r.watches[ext_fd].queue.len {
		// Skip already-dead slots: with fd reuse a dead slot can share client_fd
		// with a LIVE later park — the live one is the tombstoning target.
		if !r.watches[ext_fd].queue[i].dead && !r.watches[ext_fd].queue[i].stream
			&& r.watches[ext_fd].queue[i].client_fd == client_fd {
			r.watches[ext_fd].queue[i].dead = true
			return
		}
	}
}

// detach_rejected_watch tears down a watch that a handler/continuation registered
// during a call whose OUTCOME rejected the park — a streamed large-body head that
// suspended (unsupported: answered 400 and dropped), or .done/.close returned
// after watch_fd. Without this the entry stays active, keyed by a client_fd that
// is about to be closed and REUSED: a later readiness edge would run the stale
// continuation against whatever connection now owns that fd (vanilla#100 hazard
// 2). Same teardown close_client applies on a mid-park disconnect: tombstone a
// pipelined slot / a persistent single watch (the in-flight reply must still be
// consumed IN ORDER, then discarded), and clear+close a request-owned fd.
fn detach_rejected_watch(mut reactor Reactor, epoll_fd int, ext_fd int, client_fd int) {
	if ext_fd < 0 || ext_fd >= reactor.watches.len || !reactor.watches[ext_fd].active {
		return
	}
	if ext_fd == client_fd {
		// A watch on the client's own socket: drop the watch and give the socket
		// back its connection registration, with room asked for if a flush
		// waits for it (#467). Only close_conn closes the socket.
		reactor.reactor_clear(ext_fd)
		st := reactor.st
		mut events := client_in()
		if unsafe { st != nil } && ext_fd < st.conns.len && unsafe { st.conns[ext_fd] != nil }
			&& st.conns[ext_fd].write_deadline != 0 {
			events |= u32(C.EPOLLOUT)
		}
		epoll.mod_fd_in_epoll(epoll_fd, ext_fd, events)
		return
	}
	if reactor.watches[ext_fd].queue.len > 0 {
		reactor.reactor_mark_dead(ext_fd, client_fd)
	} else if !reactor.reactor_orphan_single(ext_fd, client_fd) {
		reactor.reactor_clear(ext_fd)
		reactor.close_watch_fd(epoll_fd, ext_fd) // DEL + close the request-owned fd
	}
}

// reactor_orphan_single handles a client disconnecting while parked ALONE (single
// watch, no queue) on a fd. For a PERSISTENT, pool-owned connection (a DB conn
// armed via watch_persistent) the fd must NOT be closed — closing it would force a
// reconnect and a fresh auth handshake on the next borrow. Instead the single watch
// is converted into a one-slot DEAD tombstone, reusing the pipelined drain: the
// orphaned in-flight reply is consumed (and discarded) in order when it arrives,
// keeping the connection in sync, and the fd is left armed + open for reuse. Returns
// true when it tombstoned (the caller leaves the fd alone). Returns false for a
// request-owned fd (not persistent), an inactive watch, an out-of-range fd, or one
// that already has a queue — the caller then clears the watch and closes the fd.
fn (mut r Reactor) reactor_orphan_single(ext_fd int, client_fd int) bool {
	if ext_fd < 0 || ext_fd >= r.watches.len {
		return false
	}
	e := r.watches[ext_fd]
	if e.queue.len != 0 || !e.persistent || !e.active {
		return false
	}
	// Tombstone the orphaned single watch as a one-slot queue. Push into the
	// slot's retained buffer (len is 0 here) rather than assigning a literal, so
	// the pool-owned fd's queue is never reallocated — a per-disconnect leak under
	// -gc none.
	r.watches[ext_fd].queue << ParkSlot{
		client_fd: client_fd
		cont:      e.cont
		udata:     e.udata
		dead:      true
		events:    e.events
	}
	return true
}

// register_watch is installed into EventLoop.register; it is what `event_loop.watch_fd(...)`
// ultimately calls. It records the watch and arms the external fd in this
// worker's epoll (level-triggered: simplest correct default for arbitrary
// consumer fds). Runs on the worker thread, so no synchronization is needed.
fn register_watch(mut w core.EventLoop, ext_fd int, interest core.WatchInterest, cont core.WakeFn, udata voidptr) {
	mut r := unsafe { &Reactor(w.reactor) }
	// A clientless watch armed DURING a tombstone run (watch_fd_background,
	// e.g. a CancelRequest) is a watch of its own, never the tombstone's re-arm
	// or step: it takes the live path below.
	if r.rearming_dead && w.client_fd >= 0 {
		// A tombstone's continuation is running (run_tombstone): its watches
		// follow the dead-mode rules, out of line.
		register_dead_watch(mut w, mut r, ext_fd, interest, cont, udata)
		return
	}
	if ext_fd < 0 || ext_fd >= epoll.accept_tag {
		// A consumer handed us a failed fd (e.g. timerfd_create returned -1); never
		// index the flat table at a negative slot. Arm nothing. (An fd at or above
		// epoll.accept_tag could not be told apart from a tagged one in events.)
		// It is no watch: one the same call made before stays the call's
		// (last_watched), to park on or to be torn down with (#415).
		if w.client_fd >= 0 {
			r.refused = true
		}
		return
	}
	if w.last_watched >= 0 && w.last_watched != ext_fd && w.client_fd >= 0 {
		// A second watch from one call: the request parks on one fd only, so
		// the earlier watch ends like any its request does not wait on. Left
		// armed, it would fire later against whichever connection has the
		// client's number by then (#415). (A clientless call may arm many.)
		detach_rejected_watch(mut r, w.loop_fd, w.last_watched, w.client_fd)
	}
	r.armed = true // sticky: the event loop starts probing the watch table
	events := if interest == .writable { u32(C.EPOLLOUT) } else { u32(C.EPOLLIN) }
	// Re-arm if the fd is already in this worker's epoll (a pool-owned connection
	// re-watched across queries), otherwise add it (a fresh request-owned fd).
	// Trying MOD first avoids an EEXIST perror on every pool-fd reuse and needs no
	// extra bookkeeping: a fresh fd's MOD fails with ENOENT and falls through to ADD.
	// Behind other requests it leaves the interest as it is (mask_for).
	mut mask := events
	if ext_fd < r.watches.len && r.watches[ext_fd].active && r.watches[ext_fd].events != events
		&& !r.leads(ext_fd, w.client_fd) {
		mask = r.watches[ext_fd].events
	}
	fresh := epoll.mod_fd_in_epoll(w.loop_fd, ext_fd, mask) != 0
	if fresh && ext_fd < r.watches.len && r.watches[ext_fd].active
		&& !r.waits_on(ext_fd, w.client_fd) {
		// An active slot's fd is in this epoll until the app closes it under
		// the watch: ext_fd is a new file under that number (#342). Recorded
		// beside the old entries, it would wait behind them, and their
		// continuations would run on its readiness first.
		r.retire_stale(w.loop_fd, ext_fd)
	}
	r.reactor_watch(ext_fd, w.client_fd, cont, udata, events)
	if w.persistent {
		// Pool-owned fd (watch_persistent): mark the slot so a client disconnect won't
		// close it. Sticky — reactor_watch zeroes the entry on a fresh single watch, so
		// this re-stamps it every park; promotion to a queue preserves it.
		r.watches[ext_fd].persistent = true
	}
	if fresh {
		if epoll.add_fd_to_epoll(w.loop_fd, ext_fd, r.watches[ext_fd].events) < 0 {
			// The fd could not be armed (bad fd, epoll limits): don't leave a slot
			// marked active that the loop would never actually fire — clear it so the
			// watch is genuinely absent rather than silently dead.
			r.reactor_clear(ext_fd)
			w.last_watched = -1
			if w.client_fd >= 0 {
				r.refused = true
			}
			return
		}
		// A fresh registration: the number was not in this epoll, so any event
		// for it that the batch already collected belongs to a file that is gone
		// (closed, maybe by the app, and its number reused by this fd). Record
		// the batch, or that stale event would run THIS watch's continuation. A
		// re-arm (the MOD above, a pooled fd's per-query path) never gets here.
		r.watches[ext_fd].added = r.batch
	} else if ext_fd == w.client_fd {
		// The client's own socket, which has events besides the watch's: one that
		// this batch collected before now is not the watch's either (#449).
		r.watches[ext_fd].added = r.batch
	}
	w.last_watched = ext_fd
}

// register_dead_watch is register_watch while a tombstone's continuation
// runs (rearming_dead, set by run_tombstone). Out of line, like run_tombstone:
// tombstones are rare, and the live register_watch carries none of this.
@[noinline]
fn register_dead_watch(mut w core.EventLoop, mut r Reactor, ext_fd int, interest core.WatchInterest, cont core.WakeFn, udata voidptr) {
	if ext_fd < 0 || ext_fd >= epoll.accept_tag {
		// A failed fd (see register_watch): a step away, refused (#257), unless
		// the run has a watch from before, which it keeps.
		r.refused = true
		return
	}
	if w.last_watched >= 0 && w.last_watched != ext_fd {
		r.close_dead_step(w.loop_fd, w.last_watched, w.client_fd) // see register_watch (#415)
	}
	events := if interest == .writable { u32(C.EPOLLOUT) } else { u32(C.EPOLLIN) }
	if ext_fd == r.dead_fd {
		// Tombstone re-arm: the running tombstone is the head of ext_fd's
		// queue. It takes the new continuation and payload, as a live slot
		// would (a multi-step chain: the next step's continuation, its state),
		// and stays dead; the fd is re-armed for the interest asked for (an
		// exchange that must finish sending waits on writability). Nothing
		// else in the table changes: reactor_watch's
		// dedup would match a live slot, maybe a new connection's on the dead
		// client's reused number, and skipping dead slots would append a
		// duplicate live entry for the dead client.
		if r.watches[ext_fd].queue.len > 0 {
			r.watches[ext_fd].queue[0].cont = cont
			r.watches[ext_fd].queue[0].udata = udata
			r.watches[ext_fd].queue[0].events = events
		}
		r.watches[ext_fd].events = events // it is the head
		if epoll.mod_fd_in_epoll(w.loop_fd, ext_fd, events) != 0 {
			epoll.add_fd_to_epoll(w.loop_fd, ext_fd, events)
			r.watches[ext_fd].added = r.batch // a fresh registration: see register_watch
		}
		w.last_watched = ext_fd
		return
	}
	if ext_fd == w.client_fd && (!w.persistent || r.dead_held || (r.st != unsafe { nil }
		&& ext_fd < r.st.conns.len && unsafe { r.st.conns[ext_fd] != nil })) {
		// A watch on the tombstone's client's own number (#257), refused:
		// nothing is armed, recorded or closed. Request-owned, it can only be
		// the client's socket, which this run must not touch: the run answers
		// no one, and the number may be another worker's connection by now.
		// Persistent, it is refused while run_tombstone holds the number (it
		// then names the hold) and while it is a connection of this worker
		// (arming it would hand that connection's readiness to this run).
		// Otherwise a pooled fd of this worker took the number before the run
		// (a re-dial, a lazy dial), and this is a pooled step like any other.
		w.last_watched = -1
		r.refused = true
		return
	}
	// The tombstone's continuation steps to ANOTHER fd (#231). Its client is
	// gone, so no live watch may record the step. A persistent fd gets a
	// tombstone of its own: the continuation still runs, in dead mode, when
	// it is ready. A request-owned fd is neither armed nor recorded:
	// run_tombstone DELs and closes it once the continuation returns, as
	// close_client does for any request-owned fd of a client that is gone.
	w.last_watched = ext_fd
	if !w.persistent {
		return
	}
	repeat := ext_fd == int(r.dead_step_fd)
	fresh := epoll.mod_fd_in_epoll(w.loop_fd, ext_fd, r.mask_for(ext_fd, repeat
		&& r.watches[ext_fd].queue.len == 1, events)) != 0
	if repeat {
		// A repeat on the fd this run already stepped to (#257): its dead slot
		// is the tail of that queue. It takes the new continuation and
		// payload, as a live re-arm does; a second slot would take the next
		// reply on ext_fd, another request's.
		last := r.watches[ext_fd].queue.len - 1
		r.watches[ext_fd].queue[last].cont = cont
		r.watches[ext_fd].queue[last].udata = udata
		r.watches[ext_fd].queue[last].events = events
		if last == 0 {
			r.watches[ext_fd].events = events
		}
	} else {
		if fresh && ext_fd < r.watches.len && r.watches[ext_fd].active
			&& !r.waits_on(ext_fd, w.client_fd) {
			r.retire_stale(w.loop_fd, ext_fd) // a closed fd's slot: see register_watch (#342)
		}
		r.reactor_tombstone(ext_fd, w.client_fd, cont, udata, events)
	}
	if fresh {
		if epoll.add_fd_to_epoll(w.loop_fd, ext_fd, r.watches[ext_fd].events) < 0 {
			// Not armable: drop the run's dead slot (the tail), and let
			// run_tombstone know the step was refused (#257).
			unsafe {
				r.watches[ext_fd].queue.len--
			}
			r.reactor_clear_if_drained(ext_fd)
			if ext_fd == int(r.dead_step_fd) {
				r.dead_step_fd = -1
			}
			r.refused = true
			w.last_watched = -1
			return
		}
		r.watches[ext_fd].added = r.batch // a fresh registration: see register_watch
	}
	r.dead_step_fd = i32(ext_fd)
}

// handle_readable is the EPOLLIN entry point for a client connection: it
// drains the socket, answers every complete request, and parks only when a
// handler actually suspends. The worker loop in worker_linux.c.v routes
// watched-fd readiness to on_watch_ready and client reads here; the event
// loop, accept, the busy-poll hybrid and the timeout sweep live there. `known`
// is fd's state as the worker loop already looked it up — nil on the first
// event of a connection with births off, whose state is created here. inline:
// it belongs in the worker loop, and on_writable calls it too.
@[direct_array_access; inline; manualfree]
fn handle_readable(h core.Handler, mut reactor Reactor, epoll_fd int, fd int, ev u32, known &ConnState, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, state voidptr) {
	// In-flight window for the graceful-shutdown drain (per-worker counter, own
	// cache line — uncontended, measured free on the hot path).
	stdatomic.add_i64(&counter.n, 1)
	defer {
		stdatomic.add_i64(&counter.n, -1)
	}

	mut cs := unsafe { known }
	if unsafe { cs == nil } {
		cs = state_create(mut st, fd)
	}
	if ev & u32(C.EPOLLRDHUP) != 0 {
		cs.fin = true
	}
	// TLS (tls_conn_linux.c.v): the handshake comes first, a userspace session
	// learns of every edge, and a held connection waits (ConnState.held).
	if cs.tls != tls_plain && !tls_on_readable(epoll_fd, fd, ev, mut cs, active_conns, mut st) {
		return
	}
	// Already parked on a watch: the client hangs up or pipelines ahead.
	if cs.awaiting_fd >= 0 {
		if cs.takeover != unsafe { nil } {
			read_while_parked(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs)
		} else if cs.tls != tls_plain {
			// A TLS client's bytes are records: a peek cannot tell its
			// close_notify from a request (tls_while_parked).
			tls_while_parked(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs)
		} else if cs.fin {
			fin_while_parked(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs)
		}
		// Plain bytes stay in the socket, and are read once the watch resumes.
		return
	}
	// Closing, its last bytes still going out (a .close step, or a reply owed
	// to a peer that half-closed): nothing more is served.
	if cs.close_after_flush {
		discard_while_closing(epoll_fd, fd, active_conns, mut st, mut cs)
		return
	}
	// Held behind what waits to go out (send_file_first): what the client sends
	// stays in the socket, and is read once that is out (on_writable). Nothing is
	// served meanwhile, so nothing else empties the buffer and leaves the mark.
	if cs.held {
		return
	}
	// The conn-mode seam (issue #136): a taken-over connection's bytes belong to
	// its ConnHandler, not the HTTP/1.1 state machine. nil for every connection
	// that never upgraded — one predictable branch on the hot path.
	if cs.takeover != unsafe { nil } {
		serve_takeover_conn(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs, state)
		return
	}
	serve_conn(h, mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs, state)
}

// fin_while_parked decides about a request that is parked (h1) with its
// client's FIN in. The rule is about the client's bytes alone, whichever event
// brought the FIN (its own, or the one that brought the request, or one while
// an earlier request was parked), and whether or not a response before the
// request is still going out (#429):
//   • nothing came behind the request: the client left, or will send nothing
//     more, and the two look the same from here. The request is dropped
//     (client_left);
//   • something did, in read_buf or still in the socket: the client pipelined,
//     then closed its half. The park goes on, what it sent is answered in
//     order, and serve_conn meets the FIN behind it. The request that parks
//     last then has nothing behind it, and comes back here.
//
// A request parked on the client's own socket is not dropped: it waits for
// room to go on answering, and the client may still be reading. If it is not,
// the socket fails, and the watch reports it. Without that watch (vanilla#440)
// nothing else would end the connection: the FIN does.
@[noinline]
fn fin_while_parked(mut reactor Reactor, epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState) {
	if cs.awaiting_fd == fd && reactor.watches[fd].active {
		return
	}
	if cs.tls != tls_plain {
		tls_while_parked(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs)
		return
	}
	if cs.read_buf.len > 0 {
		return
	}
	mut probe := [1]u8{}
	if C.vanilla_recv(fd, &probe[0], 1, C.MSG_PEEK) == 0 {
		client_left(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs)
	}
}

// client_left ends the connection of a client whose FIN came while it was
// parked. Its watch is torn down as on any close (a request-owned fd closed, a
// persistent one's reply drained by a tombstone) and the continuation does not
// run. What the connection already owes goes out first: responses to earlier
// requests, or what a stream appended before it parked. The client may have
// closed only its half, and still read (RFC 9112 §9.6).
@[noinline]
fn client_left(mut reactor Reactor, epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState) {
	if cs.write_off >= cs.write_buf.len && cs.file_remaining <= 0 && cs.tls == tls_plain {
		close_client(mut reactor, epoll_fd, fd, active_conns, mut st)
		return
	}
	detach_rejected_watch(mut reactor, epoll_fd, cs.awaiting_fd, fd)
	unpark_conn(mut st, mut cs)
	flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
}

// read_while_parked takes what the client of a PARKED taken-over connection
// sends (a WebSocket or h2 connection waiting on a database or an upstream
// mid-frame, vanilla#230). The bytes go into its read buffer, where its
// ConnHandler finds them, in order, once the park ends (the takeover drain
// consumes the buffer before it reads again); nothing reaches the handler
// meanwhile. Reading them is what notices a peer that sends frames and then
// its FIN: a 1-byte peek (the HTTP/1.1 gate below) sees the frames, never the
// FIN behind them, so such a connection stayed until its watch fired.
//
// Frame-before-FIN policy: the FIN closes the connection at once, and the
// frames before it are dropped unprocessed (client_left: what was already
// appended goes out first). A subscription gets .closed.
// The peer is gone: a WebSocket peer that closes cleanly sends a close frame
// first, and a bare FIN is an abnormal closure (1006) whose last frames nobody
// could answer. Not while the connection sends in parts (wake_on_flush): then the
// FIN changes nothing for the wait, whose continuation runs, and the frames are
// answered (vanilla#536). It closes after the wake that asks for no other part
// (notify_flushed), also if that comes before the end of the wait.
// Buffering stops at the request-size ceiling: the rest waits in the socket until
// the park ends, or until the FIN that EPOLLRDHUP announces (ConnState.fin), which
// has it all read and dropped (once no part is due). The bytes consumed before
// the park (ConnState.read_off) give their room back once they are half of a
// full buffer: what moves then is no more than was consumed.
fn read_while_parked(mut reactor Reactor, epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState) {
	req_cap := if limits.max_request_bytes > 0 {
		limits.max_request_bytes
	} else {
		core.default_max_request_bytes
	}
	for {
		if cs.read_buf.len == cs.read_buf.cap && cs.read_off >= cs.read_buf.len - cs.read_off {
			compact_read_buf(mut cs, cs.read_off)
			cs.read_off = 0
		}
		if cs.read_buf.len == cs.read_buf.cap {
			if cs.read_buf.cap >= req_cap {
				if !cs.fin || cs.flush_fd >= 0 {
					return
				}
				// What is here will not be served: make room to read up to the FIN.
				unsafe {
					cs.read_buf.len = 0
				}
				cs.read_off = 0
				continue
			}
			growth := if cs.read_buf.cap > req_cap - cs.read_buf.cap {
				req_cap - cs.read_buf.cap
			} else {
				cs.read_buf.cap
			}
			unsafe { cs.read_buf.grow_cap(growth) }
		}
		spare := cs.read_buf.cap - cs.read_buf.len
		n := conn_recv(mut cs, fd, unsafe { &u8(cs.read_buf.data) + cs.read_buf.len }, spare)
		if n == 0 {
			if cs.flush_fd >= 0 {
				takeover_eof(epoll_fd, fd, limits, active_conns, mut st, mut cs)
			} else {
				client_left(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs)
			}
			return
		}
		if n > 0 {
			unsafe {
				cs.read_buf.len += n
			}
			continue
		}
		if n < 0 && (C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK) {
			return
		}
		close_client(mut reactor, epoll_fd, fd, active_conns, mut st) // error
		return
	}
}

// serve_conn drains the socket into the read buffer (edge-triggered), answers
// every complete request as it arrives (pipelining), and flushes the batch at
// the end. It carries the same large-body handling as the synchronous path: a
// body past sm_stream_body_above is STREAMED (head answered, body drained +
// discarded) instead of buffered, and a handler that hands a file off for
// sendfile(2) has it streamed by flush_batch. Stops reading when a request parks.
@[direct_array_access; manualfree]
fn serve_conn(h core.Handler, mut reactor Reactor, epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState, state voidptr) {
	req_cap := if limits.max_request_bytes > 0 {
		limits.max_request_bytes
	} else {
		core.default_max_request_bytes
	}
	// The connection's I/O mode (conn_recv), read once: serving never changes
	// it, so the read loop below tests a local instead of loading the field
	// before every recv.
	plain := cs.tls == tls_plain
	st.turn_sent = 0
	// Drain requests ALREADY buffered before reading more. A `.done` resume hands
	// this function a read_buf holding the requests that were pipelined BEHIND the
	// parked one — they arrived long ago, so no further readable edge is coming on
	// the (edge-triggered) client fd, and the recv-first loop below would EAGAIN
	// out and strand them forever (vanilla#100: the pipelined-behind-a-park drain).
	// On the plain readable-edge path this is a no-op: a leftover partial frames
	// to -1 and nothing is consumed.
	if cs.body_drain == 0 && cs.read_buf.len > 0 {
		if !drain_requests(h, mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs,
			state) {
			return
		}
		if cs.awaiting_fd >= 0 {
			end_parked_burst(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut
				cs)
			return
		}
		if cs.takeover != unsafe { nil } {
			// A buffered request upgraded the connection (issue #136): flush the
			// switching response, then the takeover drain owns the leftover bytes
			// and the socket.
			if cs.write_buf.len > cs.write_off || cs.file_remaining > 0 {
				if !flush_batch(epoll_fd, fd, limits, active_conns, mut st, mut cs) {
					return
				}
			}
			serve_takeover_conn(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs,
				state)
			return
		}
		if cs.read_buf.len > req_cap {
			// Its 413 waited for a file (refuse_large_request).
			refuse_large_request(epoll_fd, fd, limits, active_conns, mut st, mut cs)
			return
		}
	}
	for {
		// Streaming-drain: a large body detected below is consumed off the socket
		// and DISCARDED (the head was already answered) — keeps a big upload at
		// O(buffer) memory instead of growing read_buf into a scanned GC block.
		if cs.body_drain > 0 {
			want := if cs.body_drain < i64(cs.read_buf.cap) {
				int(cs.body_drain)
			} else {
				cs.read_buf.cap
			}
			dn := conn_recv(mut cs, fd, &u8(cs.read_buf.data), want)
			if dn < 0 {
				if C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK {
					break
				}
				close_conn(epoll_fd, fd, active_conns, mut st)
				return
			}
			if dn == 0 {
				cut_upload(epoll_fd, fd, limits, active_conns, mut st, mut cs)
				return
			}
			cs.body_drain -= dn
			if cs.body_drain == 0 {
				end_read_deadline(mut st, mut cs) // the streamed request is complete
				cs.sent_100 = false // its 100 was its own; the next request gets one
			}
			continue
		}
		if cs.read_buf.len == cs.read_buf.cap {
			target := request_parser.frame_expected_total(cs.read_buf)
			// A body too large to buffer is STREAMED: answer from the head, then drain.
			if target > sm_stream_body_above && target <= req_cap {
				match start_body_drain(h, mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut
					cs, state, target) {
					1 { continue } // draining started; keep reading the body
					2, 3 { return } // connection closed, or held
					else {}
				}
				// head not complete yet → fall through to grow
			}
			if target > cs.read_buf.cap && target <= req_cap {
				unsafe { cs.read_buf.grow_cap(target - cs.read_buf.cap) }
			} else {
				unsafe { cs.read_buf.grow_cap(cs.read_buf.cap) }
			}
		}
		spare := cs.read_buf.cap - cs.read_buf.len
		n := if plain {
			C.vanilla_recv(fd, unsafe { &u8(cs.read_buf.data) + cs.read_buf.len }, u64(spare), 0)
		} else {
			tls_recv(mut cs, fd, unsafe { &u8(cs.read_buf.data) + cs.read_buf.len }, spare)
		}
		if n < 0 {
			if C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK {
				break
			}
			close_conn(epoll_fd, fd, active_conns, mut st)
			return
		}
		if n == 0 {
			// Client half-closed its write side (EOF). A response already pending
			// is still owed on the open write half (RFC 9112 §9.6, issue #103):
			// send it, then close. With nothing pending there is nothing to send —
			// close now.
			// Over TLS there is the end of the session (tls_end).
			if cs.body_drain == 0
				&& (cs.write_buf.len > cs.write_off || cs.file_remaining > 0 || !plain) {
				flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
				return
			}
			close_conn(epoll_fd, fd, active_conns, mut st)
			return
		}
		unsafe {
			cs.read_buf.len += n
		}
		// First byte of a request: the idle wait is over. If the request stays
		// incomplete, update_read_deadline arms its read deadline below.
		if st.idle_ns != 0 && cs.idle_deadline != 0 {
			cs.idle_deadline = 0
			st.parked--
		}
		if !drain_requests(h, mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs,
			state) {
			return
		}
		if cs.awaiting_fd >= 0 {
			end_parked_burst(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut
				cs)
			return
		}
		if cs.takeover != unsafe { nil } {
			break // upgraded mid-burst — flush the 101 below, then hand the socket off
		}
		if cs.read_buf.len > req_cap {
			refuse_large_request(epoll_fd, fd, limits, active_conns, mut st, mut cs)
			return
		}
	}
	// Expect: 100-continue (RFC 9110 §10.1.1). drain_requests left a partial
	// request in read_buf (its body has not fully arrived); if its head is
	// complete and asks for 100-continue, prompt the client ONCE by queueing an
	// interim 100 for the end-of-burst flush. Checked once the burst is drained
	// with every request before it answered (none parked, no takeover), so a
	// head already buffered when this call began (behind a park or a held
	// file, or read while parked) gets its 100 too, not only one a read just
	// brought. Gated so the hot path pays nothing: only reached when bytes
	// remain buffered (drain consumed a complete request otherwise) and never
	// re-scanned once sent_100 is set.
	if cs.read_buf.len == 0 {
		if cs.sent_100 {
			cs.sent_100 = false // request fully consumed — re-arm for the next one
		}
	} else if !cs.sent_100 && cs.body_drain == 0 && cs.awaiting_fd < 0
		&& cs.takeover == unsafe { nil } {
		head_len := request_parser.frame_head_len(cs.read_buf)
		if head_len > 0 && request_parser.head_expects_100_continue(cs.read_buf, head_len) {
			// A file still pending goes out first: the 100 must not land
			// inside its body (vanilla#275), and it keeps sendfile(2)
			// (send_file_first). Held, the 100 comes once the file is out, and
			// the request's read deadline does not run meanwhile (its client
			// waits for the 100).
			if cs.file_remaining > 0 {
				sent := send_file_first(epoll_fd, fd, limits, active_conns, mut st, mut cs)
				if sent < 0 {
					return
				}
				if sent == 0 {
					end_read_deadline(mut st, mut cs)
					return
				}
			}
			cs.write_buf << response.status_100_continue_response
			cs.sent_100 = true
		}
	}
	// Read-timeout bookkeeping — BEFORE the flush below, which may close the
	// connection (close_conn resets the state; arming after it would leak a
	// st.parked count into the pooled ConnState).
	update_read_deadline(limits, mut st, mut cs)
	// Hold a streamed upload's response until its body is fully drained (body_drain
	// == 0), so the client never sees the response mid-body (see start_body_drain).
	if cs.body_drain == 0 && (cs.write_buf.len > cs.write_off || cs.file_remaining > 0) {
		if !flush_batch(epoll_fd, fd, limits, active_conns, mut st, mut cs) {
			return
		}
	}
	// Upgraded mid-burst (the takeover break above): the switching response just
	// flushed; the takeover drain now consumes any bytes pipelined behind the
	// upgrade request and reads the socket to EAGAIN (edge-triggered contract).
	if cs.takeover != unsafe { nil } {
		serve_takeover_conn(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs, state)
		return
	}
	// Every response of this burst is out: a request boundary (arm_idle_deadline
	// declines if anything is still pending, buffered or parked).
	arm_idle_deadline(mut st, mut cs)
}

// refuse_large_request answers a request past max_request_bytes with a 413 and
// closes. A file region still owed to an earlier response goes out first: the
// connection is held if the socket cannot take it all, and serve_conn comes back
// here once it is out.
@[noinline]
fn refuse_large_request(epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState) {
	if cs.file_remaining > 0 {
		sent := send_file_first(epoll_fd, fd, limits, active_conns, mut st, mut cs)
		if sent < 0 {
			return
		}
		if sent == 0 {
			end_read_deadline(mut st, mut cs)
			return
		}
	}
	cs.write_buf << response.status_413_response
	flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
}

// end_parked_burst ends a burst whose last served request parked: reading stops
// until it resumes, what was answered before it goes out, and a FIN that is
// already in is acted on now, since no event will report it again.
@[inline]
fn end_parked_burst(mut reactor Reactor, epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState) {
	update_read_deadline(limits, mut st, mut cs) // parked ⇒ clears any armed deadline
	if cs.write_buf.len > cs.write_off || cs.file_remaining > 0 {
		if !flush_batch(epoll_fd, fd, limits, active_conns, mut st, mut cs) {
			return
		}
	}
	if cs.fin {
		fin_while_parked(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs)
	}
}

// update_read_deadline arms the read deadline ONCE while a request is mid-read
// (partial bytes buffered, or a large body mid-drain — a peer that stalls
// mid-upload is still reaped) and clears it when the connection just parked on
// a watch — a parked request waits on its watched fd, not on the client, and
// leftover bytes in read_buf are pipelined-behind requests, not a stalled read.
// Like every other read path (TLS, io_uring), the deadline is armed once and
// not refreshed on progress, so read_timeout_ms — when set (default 0 = off) —
// bounds the TOTAL time to receive a request, including a streamed body. Size
// it for the largest upload you accept. A connection's first request keeps the
// deadline conn_birth armed at accept; completing a request ends its deadline
// where it completes (end_read_deadline), so a pipelined partial behind it is
// armed afresh here. An empty read side therefore clears nothing on the HTTP
// path: a wake that read nothing (a stale event adopted as a birth) keeps the
// accept-time deadline. A taken-over connection ends it with each frame it
// consumes (drain_takeover) and clears it whenever its buffer is empty
// (between messages).
@[inline]
fn update_read_deadline(limits core.Limits, mut st PlainState, mut cs ConnState) {
	if cs.awaiting_fd < 0 && (cs.read_buf.len > 0 || cs.body_drain > 0) {
		if limits.read_timeout_ms > 0 && cs.read_deadline == 0 {
			cs.read_deadline = st.now + u64(limits.read_timeout_ms) * 1_000_000
			st.parked++
		}
	} else if cs.read_deadline != 0 && (cs.awaiting_fd >= 0 || cs.takeover != unsafe { nil }) {
		cs.read_deadline = 0
		st.parked--
	}
}

// takeover_eof ends a taken-over connection whose peer sent its EOF. The
// protocol has its own close choreography (the ConnHandler answers close frames
// with .close); a bare EOF means the peer is gone. What the ConnHandler already
// appended for the frames that came ahead of the FIN goes out first, on the open
// write half, and so does the upgrade response's file region, in the buffer too
// (install_takeover). With more of it to come (wake_on_flush), the connection
// stays for that: notify_flushed calls this again after each part, until none
// asks for another. The rest of a frame that was cut short is not waited for:
// its read deadline would close the connection in the middle (#500).
@[noinline]
fn takeover_eof(epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState) {
	waiting := cs.write_buf.len > cs.write_off
	if cs.flush_fd >= 0 {
		cs.eof = true
		end_read_deadline(mut st, mut cs)
		// Not once it waits for the socket to have room: park_write's
		// EPOLL_CTL_MOD would report the FIN again at once, for as long as the
		// client reads nothing.
		if waiting && cs.write_deadline == 0 {
			flush_batch(epoll_fd, fd, limits, active_conns, mut st, mut cs)
		}
	} else if waiting || cs.tls != tls_plain {
		flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
	} else {
		close_conn(epoll_fd, fd, active_conns, mut st)
	}
}

// serve_takeover_conn drives a taken-over connection (issue #136): drain any
// buffered bytes through the ConnHandler, then recv to EAGAIN (edge-triggered
// contract), draining as bytes arrive, and flush the batch at the end. The
// same persistent buffers, EPOLLOUT backpressure parking and timeout sweep as
// the HTTP path — only the framing authority changed.
@[direct_array_access; manualfree]
fn serve_takeover_conn(mut reactor Reactor, epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState, state voidptr) {
	if cs.close_after_flush {
		// Closing, its last bytes still going out: nothing more reaches the
		// ConnHandler. handle_readable gates its own entry; this one covers a
		// resume (resume_step, drain_pipelined) of a connection that a wake fn's
		// .close put in that state while it was parked.
		discard_while_closing(epoll_fd, fd, active_conns, mut st, mut cs)
		return
	}
	req_cap := if limits.max_request_bytes > 0 {
		limits.max_request_bytes
	} else {
		core.default_max_request_bytes
	}
	// Bytes pipelined behind the upgrade request (or left from the previous
	// burst) first — no readable edge is coming for them (vanilla#100 lesson).
	if cs.read_buf.len > 0 {
		if !drain_takeover(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs, state) {
			return
		}
	}
	for {
		if cs.read_buf.len == cs.read_buf.cap {
			// A single frame larger than the request-buffer ceiling can never
			// complete — the engine's own bound, mirroring the HTTP 413 path.
			if cs.read_buf.cap >= req_cap {
				close_conn(epoll_fd, fd, active_conns, mut st)
				return
			}
			growth := if cs.read_buf.cap > req_cap - cs.read_buf.cap {
				req_cap - cs.read_buf.cap
			} else {
				cs.read_buf.cap
			}
			unsafe { cs.read_buf.grow_cap(growth) }
		}
		spare := cs.read_buf.cap - cs.read_buf.len
		n := conn_recv(mut cs, fd, unsafe { &u8(cs.read_buf.data) + cs.read_buf.len }, spare)
		if n < 0 {
			if C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK {
				break
			}
			close_conn(epoll_fd, fd, active_conns, mut st)
			return
		}
		if n == 0 {
			takeover_eof(epoll_fd, fd, limits, active_conns, mut st, mut cs)
			return
		}
		unsafe {
			cs.read_buf.len += n
		}
		if !drain_takeover(mut reactor, epoll_fd, fd, limits, active_conns, mut st, mut cs, state) {
			return
		}
	}
	// A partial frame arms the read deadline; an idle (empty-buffer) connection
	// clears it — so read_timeout_ms reaps a peer stalled MID-FRAME but never a
	// quiet long-lived connection between messages.
	update_read_deadline(limits, mut st, mut cs)
	if cs.write_buf.len > cs.write_off {
		flush_batch(epoll_fd, fd, limits, active_conns, mut st, mut cs)
	}
}

// takeover_file_max is the largest file region read into the write buffer of a
// connection being taken over (install_takeover): the pending-write cap, which
// is what one connection may hold unsent for its peer.
const takeover_file_max = i64(core.max_pending_write_bytes)

// install_takeover hands the connection to the ConnHandler that its request
// queued (issue #136). A file region still owed is read into the write buffer
// first (materialise_file): the upgrade response's own (core.queue_file). From
// here on a ConnHandler and wake fns append to that buffer, and flush_batch
// sends all of it before a pending region: their bytes went out in the middle
// of the HTTP body (#412). They cannot queue a region themselves (the gate is
// closed around their calls), so a taken-over connection never has one
// pending. http_end marks where HTTP's bytes end in the buffer (pending_own).
//
// Returns false when the connection must close once what it owes is out:
//   • a short read (the file shrank after queue_file): what is there goes;
//   • a region of more than takeover_file_max bytes, which is not read into
//     memory: it stays pending, so the response goes out whole, with
//     sendfile(2), and the connection is not taken over (the ConnHandler never
//     runs; a subscription the handler made gets its .closed).
@[noinline]
fn install_takeover(mut cs ConnState, qt core.QueuedTakeover) bool {
	if cs.file_remaining > 0
		&& (cs.file_remaining > takeover_file_max || !materialise_file(mut cs)) {
		return false
	}
	cs.takeover = qt.cont
	cs.takeover_state = qt.state
	cs.http_end = cs.write_buf.len
	return true
}

// pending_own is how many unsent bytes count against the limits on a peer that
// does not read (core.max_pending_write_bytes, the push watermark): what a
// parked request or a taken-over connection wrote that no request asks for one
// by one. Not what was in the buffer when it parked, or was taken over (up to
// http_end): the responses to the requests before it, a file region among them,
// which only make the next request wait (drain_requests), and what it wrote before
// it parked, which its client may be reading while it writes nothing more.
@[inline]
fn pending_own(cs &ConnState) int {
	return cs.write_buf.len - int_max(cs.http_end, cs.write_off)
}

// cut_slow_reader closes a parked connection whose peer does not read what the
// request goes on writing, once a flush has sent what it could (vanilla#471).
// Nothing can make the request wait, as drain_requests does the next one: it is
// woken by a fd of the app's.
// True: the connection is closed, its watch with it.
@[inline]
fn cut_slow_reader(epoll_fd int, fd int, active_conns &core.Counter, mut st PlainState, cs &ConnState) bool {
	if cs.write_buf.len <= core.max_pending_write_bytes
		|| pending_own(cs) <= core.max_pending_write_bytes {
		return false
	}
	close_conn(epoll_fd, fd, active_conns, mut st)
	return true
}

// drain_takeover feeds the buffered bytes to the connection's ConnHandler until
// it stops consuming (partial frame), parks on a watch (.suspend), or the
// buffer empties. Mirrors drain_requests' shape: consumed bytes are compacted
// away, responses batch in write_buf, and the pending-write cap bounds a peer
// that floods frames without reading. Returns false when the caller must stop
// touching the connection — closed, OR parked on a watch (resumed later by
// on_watch_ready, exactly like a parked h1 request).
@[direct_array_access; manualfree]
fn drain_takeover(mut reactor Reactor, epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState, state voidptr) bool {
	mut event_loop := conn_loop(mut reactor, epoll_fd, fd, cs.conn_id)
	// Where the unconsumed bytes start. They move to the front once, on the way
	// out: after each frame, a burst of small ones would cost its square (#485).
	// And not on the way into a park, which keeps the place: with a burst of
	// frames that each park, that would be once per frame again (#498).
	mut pos := cs.read_off
	cs.read_off = 0
	for pos < cs.read_buf.len {
		rest := cs.read_buf.len - pos
		had := cs.write_buf.len
		event_loop.last_watched = -1
		// A ConnHandler runs with the sendfile gate closed, as a continuation
		// does (on_watch_ready): nothing takes the slot after it, so a region
		// it queued would go out after the next response on this worker,
		// another client's (#271). queue_file refuses instead and the
		// ConnHandler writes its bytes itself.
		core.set_queue_file_allowed(false)
		mut consumed, step := call_conn_handler(cs.takeover, buf_view(cs.read_buf, pos, rest), mut
			cs.write_buf, fd, cs.takeover_state, state, mut event_loop)
		core.set_queue_file_allowed(true)
		// Nor hand a connection over: the takeover slot is the thread's too,
		// and one left queued here would be installed on the connection of
		// the next request this worker answers, another client's.
		if _ := core.take_queued_takeover() {
		}
		if step != .suspend && event_loop.last_watched >= 0 {
			// Watched but did not park (.done/.close after watch_fd — a contract
			// violation): tear the stray watch down before it can fire against a
			// reused client_fd.
			detach_rejected_watch(mut reactor, epoll_fd, event_loop.last_watched, fd)
		}
		if consumed > rest {
			consumed = rest // defensive: never past the buffer
		}
		if consumed > 0 {
			pos += consumed
			// A frame is done: its read deadline ends with it, and a partial
			// one behind it gets its own (update_read_deadline), as the request
			// behind a completed one does. Kept until the buffer emptied, it
			// would reap a client whose frames all complete but whose reads
			// always end inside the next one.
			end_read_deadline(mut st, mut cs)
		}
		match step {
			.done {
				// What it wrote with nothing consumed counts against the cap too.
				if consumed <= 0 && (cs.write_buf.len == had
					|| pending_own(cs) <= core.max_pending_write_bytes) {
					compact_read_buf(mut cs, pos)
					return true // partial frame — wait for more bytes
				}
				// consumed > 0: more complete frames may still be buffered — loop.
			}
			.suspend {
				// The ConnHandler parked on a watch (the issue #136 follow-up):
				// the registered continuation resumes the connection when the fd
				// fires — the same park/resume machinery h1 requests use. Until
				// then nothing reaches the ConnHandler: what the client sends is
				// buffered behind the unprocessed bytes in read_buf, and a FIN
				// closes the connection, unless it sends in parts
				// (read_while_parked). The
				// contract allows at most ONE armed watch per parked connection —
				// the close-path teardown (close_client) tracks exactly one fd.
				if event_loop.last_watched < 0 {
					// Suspended without arming a watch: nothing would ever resume
					// this connection — send what was appended, then close.
					flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
					return false
				}
				if pos < cs.read_buf.len {
					cs.read_off = pos
				} else {
					unsafe {
						cs.read_buf.len = 0
					}
				}
				park_conn(mut st, mut cs, fd, event_loop.last_watched, event_loop.timeout_ms)
				update_read_deadline(limits, mut st, mut cs) // parked ⇒ clears any armed deadline
				if cs.write_buf.len > cs.write_off
					&& !flush_batch(epoll_fd, fd, limits, active_conns, mut st, mut cs) {
					return false
				}
				if cut_slow_reader(epoll_fd, fd, active_conns, mut st, cs) {
					return false
				}
				if (cs.fin || cs.eof) && cs.awaiting_fd != fd {
					// The FIN came on this very event, or on one before: the same
					// end as one that comes during the park. The frames ahead of
					// it are read first: closed with bytes unread, the socket
					// would send a reset, which drops what the client has not
					// taken yet of the answers.
					read_while_parked(mut reactor, epoll_fd, fd, limits, active_conns, mut
						st, mut cs)
				}
				return false // parked — not closed; on_watch_ready resumes it
			}
			.close {
				compact_read_buf(mut cs, pos)
				// Send what the handler appended (e.g. its close frame), then close.
				flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
				return false
			}
		}

		// Peer floods without reading: bail before the batch is unbounded. One
		// flush, then the close — not flush_then_close: a peer that reads
		// nothing would hold the connection open.
		if pending_own(cs) > core.max_pending_write_bytes {
			if flush_batch(epoll_fd, fd, limits, active_conns, mut st, mut cs) {
				close_conn(epoll_fd, fd, active_conns, mut st)
			}
			return false
		}
	}
	compact_read_buf(mut cs, pos)
	return true
}

// start_body_drain answers a large-body request from its HEAD alone, then
// puts the connection into streaming-drain mode for the body (the cs.body_drain
// branch above). The async counterpart of start_body_drain — such handlers must
// answer by Content-Length and complete synchronously (.done); a head handler
// that suspends mid-large-body is not supported in v1 and drops the connection.
// Returns 1 = draining started, 2 = connection closed, 3 = held until what waits
// for the client is out (ConnState.held), 0 = head not complete yet.
@[direct_array_access]
fn start_body_drain(h core.Handler, mut reactor Reactor, epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState, state voidptr, total int) int {
	head_len := request_parser.frame_head_len(cs.read_buf)
	if head_len <= 0 || head_len > cs.read_buf.len {
		return 0 // head not complete in the buffer yet — grow/recv more
	}
	content_length := total - head_len
	// A file region deferred by an earlier response of this burst goes out ahead
	// of anything appended below, as in drain_requests. That also keeps drain_off
	// honest, since everything before it answers earlier requests.
	//
	// So do more unsent bytes than the cap, as there: answered before its body is
	// read, an upload would add its answer to all that a client which sends more of
	// them than it reads has waiting (vanilla#506).
	if cs.file_remaining > 0 || cs.write_buf.len - cs.write_off > core.max_pending_write_bytes {
		sent := send_file_first(epoll_fd, fd, limits, active_conns, mut st, mut cs)
		if sent < 0 {
			return 2
		}
		if sent == 0 {
			end_read_deadline(mut st, mut cs)
			return 3
		}
	}
	// max_body_bytes must hold on the STREAMED path too: the framed path rejects
	// an oversized declared body with 413 (frame_request_length_lim_idx), and a
	// body large enough to stream must not BYPASS that limit just because it
	// skips buffering. The length is declared in the head, so reject before the
	// handler ever runs; close, since the unread body makes the request stream
	// unrecoverable (same reason the framed 413 closes).
	if limits.max_body_bytes > 0 && content_length > limits.max_body_bytes {
		cs.write_buf << response.status_413_response
		flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
		return 2
	}
	head := buf_view(cs.read_buf, 0, head_len)
	mut event_loop := core.EventLoop{
		client_fd: fd
		loop_fd:   epoll_fd
		reactor:   unsafe { voidptr(&reactor) }
		register:  register_watch
		conn_id:   cs.conn_id
	}
	// The reply appended here is held until the body drains; while it is, the
	// sweep may answer a stalled body with a 408 in its place (sweep_timeouts).
	// So drain_off marks where this request's own output starts. That includes
	// an interim 100 Continue that is still wholly unsent: serve_conn queues it
	// last, right before the body fills read_buf, so it is the tail here. Once
	// any of it is out, a 408 would land inside it.
	cs.drain_off = cs.write_buf.len
	cont := response.status_100_continue_response
	if cs.sent_100 && cs.write_buf.len - cs.write_off == cont.len
		&& unsafe { vmemcmp(&u8(cs.write_buf.data) + cs.write_off, cont.data, cont.len) } == 0 {
		// The only unsent bytes ahead are this request's own interim 100 — not
		// an earlier response still owed (sent_100 alone could be stale) — so
		// the 408 may replace it too.
		cs.drain_off = cs.write_off
	}
	head_step := h(head, mut cs.write_buf, fd, state, mut event_loop)
	// A takeover queued on the streamed large-body path is unsupported (the body
	// is still in flight — there is no clean byte at which the protocol could
	// change): drain the thread-local slot and treat it like the suspend case
	// below — 400 and drop, never a half-upgraded connection.
	mut streamed_takeover := false
	if _ := core.take_queued_takeover() {
		streamed_takeover = true
	}
	// The sendfile slot is thread-local too, and taken whatever the step (as
	// in drain_requests): a region left queued would be taken by the next
	// .done on this worker, for any connection, and streamed after that
	// response. On the rejected path below the region is dropped; whatever
	// the handler appended stays, and the 400 follows it.
	qf := core.take_queued_file() or { core.QueuedFile{} }
	if head_step != .done || streamed_takeover {
		// suspend/close on a streamed-body request is unsupported in v1 — answer
		// 400 and drop, rather than leave a half-drained connection parked. The
		// handler may ALREADY have registered a watch (and submitted a query)
		// before suspending: tear it down, or the entry would stay active keyed by
		// this soon-reused client_fd, and a pooled fd's orphaned reply would be
		// consumed against the wrong request (vanilla#100 hazard 2).
		if event_loop.last_watched >= 0 {
			detach_rejected_watch(mut reactor, epoll_fd, event_loop.last_watched, fd)
		}
		cs.write_buf << response.tiny_bad_request_response
		flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
		return 2
	}
	if qf.len > 0 {
		// The held reply's body, handed off with core.queue_file: flush_batch
		// streams it after write_buf, from the same end-of-burst flush (gated on
		// body_drain == 0) that sends the reply.
		cs.file_fd = qf.file_fd
		cs.file_off = qf.off
		cs.file_remaining = qf.len
	}
	// DRAIN-THEN-RESPOND: the head response is buffered in write_buf but is NOT
	// flushed here. The body is drained first (the cs.body_drain branch in
	// serve_conn) and only once it is fully consumed does serve_conn's end-of-burst
	// flush (gated on body_drain == 0) send it — so a client that writes the whole
	// request before reading is never desynced by an early response. (This path was
	// previously dead: an inverted `flush_batch` check closed the connection right
	// after the head response, so the body was never drained.)
	body_in_buf := cs.read_buf.len - head_len
	cs.body_drain = i64(content_length) - i64(body_in_buf)
	if cs.body_drain <= 0 {
		cs.body_drain = 0
		end_read_deadline(mut st, mut cs) // the whole body was buffered: complete
		cs.sent_100 = false
	} else if cs.write_off < cs.write_buf.len || cs.file_remaining > 0 {
		if cs.write_deadline != 0 && cs.write_deadline != no_write_deadline {
			// An earlier answer was going out. It waits for the body too, and the
			// time that takes is not the client's to read (vanilla#530): the flush
			// after the body starts a new deadline (park_write).
			cs.write_deadline = no_write_deadline
			st.parked--
		}
		begin_write_wait(mut st, mut cs) // the reply waits for the rest of the body
	}
	unsafe {
		cs.read_buf.len = 0 // head (and any buffered body bytes) consumed
	}
	return 1
}

// cut_upload ends a connection whose client ended its side in the middle of a
// streamed body. That request cannot complete: its held answer is dropped, with
// the file region it may have handed off (an earlier one was out before the upload
// was answered: start_body_drain). The answers before it are still owed (RFC 9112
// §9.6, vanilla#538): they go out, and over TLS the end of the session (tls_end),
// then the connection closes.
@[noinline]
fn cut_upload(epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState) {
	if cs.write_off >= cs.drain_off && cs.tls == tls_plain {
		close_conn(epoll_fd, fd, active_conns, mut st)
		return
	}
	unsafe {
		cs.write_buf.len = cs.drain_off
	}
	cs.file_fd = -1 // borrowed: never closed here
	cs.file_remaining = 0
	cs.body_drain = 0
	flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
}

// drain_requests answers every complete request currently buffered, appending each
// response to write_buf, and STOPS at the first request that suspends (it parks;
// the rest stay buffered and are drained when the watch resumes). Mirrors the
// synchronous drain_requests but with the async step contract. Returns false if
// the connection was closed (the caller must not touch it), or held: its file,
// or too many unsent bytes, go out ahead of the next request (send_file_first,
// hold), and the caller leaves it as it is.
@[direct_array_access; manualfree]
fn drain_requests(h core.Handler, mut reactor Reactor, epoll_fd int, fd int, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState, state voidptr) bool {
	mut pos := 0
	// ONE EventLoop handle per burst, not per request: every field is
	// loop-invariant; only last_watched is reset before each handler call below.
	mut event_loop := conn_loop(mut reactor, epoll_fd, fd, cs.conn_id)
	for pos < cs.read_buf.len && cs.awaiting_fd < 0 {
		// _idx twin: plain int, no per-request !int boxing. The error sentinel is
		// the negated HTTP status, so `-total` recovers the old err.code() value.
		total := request_parser.frame_request_length_lim_idx(buf_view(cs.read_buf, pos,
			cs.read_buf.len - pos), limits.max_header_bytes, limits.max_body_bytes)
		if total == -1 {
			break // incomplete — wait for more bytes
		}
		// A file deferred by an earlier request in this batch goes out BEFORE
		// anything is appended: this next response, or the error that ends the
		// batch. If the socket cannot take all of it, the connection is held
		// (send_file_first), and this request, complete, waits with no read
		// deadline. Read into the buffer, a large file would take its size in
		// memory (#338). A small one is read into it, and goes out with the batch
		// (file_ahead). More than core.max_pending_write_bytes of responses goes
		// out first too: they pile up when the client pipelines and does not read,
		// or not as fast (#512).
		if cs.file_remaining > 0
			|| cs.write_buf.len - cs.write_off > core.max_pending_write_bytes {
			sent := file_ahead(epoll_fd, fd, limits, active_conns, mut st, mut cs)
			if sent < 0 {
				return false
			}
			if sent == 0 {
				compact_read_buf(mut cs, pos)
				end_read_deadline(mut st, mut cs)
				if pos > 0 {
					cs.sent_100 = false
				}
				return false
			}
		}
		if total < -1 {
			match -total {
				413 { cs.write_buf << response.status_413_response }
				431 { cs.write_buf << response.status_431_response }
				else { cs.write_buf << response.tiny_bad_request_response }
			}

			flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
			return false
		}
		req := buf_view(cs.read_buf, pos, total)
		// Only last_watched can be dirtied between iterations (register_watch is
		// the sole runtime writer during an initial call).
		event_loop.last_watched = -1
		step := h(req, mut cs.write_buf, fd, state, mut event_loop)
		pos += total
		if step != .suspend && event_loop.last_watched >= 0 {
			// The handler registered a watch but did NOT park (.done/.close after
			// watch_fd — a contract violation): tear it down so no stale entry can
			// later fire against this (soon-reused) client_fd.
			detach_rejected_watch(mut reactor, epoll_fd, event_loop.last_watched, fd)
		}
		// Drain the takeover slot on EVERY step, not just .done: it is
		// thread-local, so a handler that queued and then suspended/closed
		// (a contract violation) must not leak its takeover into the next
		// request this worker serves. nil cont = nothing was queued.
		qt := core.take_queued_takeover() or { core.QueuedTakeover{} }
		// The sendfile slot is thread-local too, and drained on every step for
		// the same reason. A handler may have appended headers and handed its
		// body off with core.queue_file: on .done and .close the region streams
		// after write_buf drains (flush_batch); a .close closes only once all of
		// it is out (flush_then_close). On .suspend it is dropped: a parked
		// request has not answered yet, its continuation writes the response.
		if qf := core.take_queued_file() {
			if step != .suspend {
				cs.file_fd = qf.file_fd
				cs.file_off = qf.off
				cs.file_remaining = qf.len
				// sendfile(2) cannot reach the connection: the file's first chunk
				// goes behind the headers now (tls_file_lead).
				// Not when the connection is handed over: install_takeover then
				// reads all of the region.
				if cs.no_sendfile && qt.cont == unsafe { nil } && !tls_file_lead(mut cs) {
					flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
					return false
				}
			}
		}
		match step {
			.done {
				// The handler may have handed the CONNECTION off (issue #136):
				// from here on the bytes are no longer HTTP — stop parsing this
				// burst as requests. The leftover stays buffered (compacted
				// below) for the takeover drain, which runs after the switching
				// response flushes.
				if qt.cont != unsafe { nil } {
					if !install_takeover(mut cs, qt) {
						flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
						return false
					}
					break
				}
			}
			.suspend {
				if event_loop.last_watched < 0 {
					// Suspended without a live watch (watch_fd refused its fd, or was
					// never called): nothing would ever resume this request. Send
					// what was appended and close, as drain_takeover does, instead
					// of answering the next pipelined request in its place.
					flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
					return false
				}
				park_conn(mut st, mut cs, fd, event_loop.last_watched, event_loop.timeout_ms) // leftover stays buffered for resume
				cs.http_end = cs.write_buf.len // what it writes from here on counts (pending_own)
			}
			.close {
				flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
				return false
			}
		}
	}
	compact_read_buf(mut cs, pos)
	if pos > 0 {
		end_read_deadline(mut st, mut cs)
		// A 100 Continue was for the request at the head, which completed: the
		// next one (pipelined, Expect: 100-continue) gets its own.
		cs.sent_100 = false
	}
	return true
}

// end_read_deadline clears the read deadline of a request that just
// completed (consumed by drain_requests, or a streamed body fully drained).
// It is the only place the HTTP path ends a read deadline outside a park
// (update_read_deadline). Anything still buffered is the NEXT request:
// update_read_deadline then arms it a fresh deadline from this batch, so a
// pipelined request never inherits the clock armed at accept or for the
// request before it.
@[inline]
fn end_read_deadline(mut st PlainState, mut cs ConnState) {
	if cs.read_deadline != 0 {
		cs.read_deadline = 0
		st.parked--
	}
}

// compact_read_buf drops the first `pos` consumed bytes, keeping the leftover
// (partial / not-yet-answered) request at the buffer front.
@[direct_array_access; inline]
fn compact_read_buf(mut cs ConnState, pos int) {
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

// on_watch_ready runs a parked request's continuation when its watched fd fires.
// `ev` is the raw epoll event mask for this edge; an error/hangup (EPOLLERR|
// EPOLLHUP) is surfaced to the continuation as the portable Worker.ready_err so
// it can release a dead fd instead of re-arming it into a busy-spin.
@[direct_array_access; manualfree]
fn on_watch_ready(h core.Handler, mut reactor Reactor, epoll_fd int, ext_fd int, ev u32, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, state voidptr) {
	// Resumes count toward the in-flight window too, so a graceful shutdown
	// drain also covers continuations running right now.
	stdatomic.add_i64(&counter.n, 1)
	defer {
		stdatomic.add_i64(&counter.n, -1)
	}
	// A pipelined fd (multiple parked clients on one multiplexed pg connection):
	// fan this readiness edge out to the queued continuations in submission order.
	// The single-watch path below is left byte-identical for every other consumer.
	if reactor.watches[ext_fd].queue.len > 0 {
		drain_pipelined(h, mut reactor, epoll_fd, ext_fd, ev, limits, active_conns, mut st, state)
		return
	}
	if ev & (reactor.watches[ext_fd].events | u32(C.EPOLLERR) | u32(C.EPOLLHUP)) == 0 {
		on_unmet_event(epoll_fd, ext_fd, ev, active_conns, mut st)
		return
	}
	// Copy the three live fields into locals (NOT the whole entry — that copies
	// the queue array header per resume for nothing), then clear the slot; the
	// continuation re-arms if it needs more.
	parked_client := reactor.watches[ext_fd].client_fd
	if ext_fd == parked_client && !room_for_watch(mut reactor, epoll_fd, ext_fd, ev, active_conns, mut
		st) {
		return
	}
	cont := reactor.watches[ext_fd].cont
	entry_udata := reactor.watches[ext_fd].udata
	reactor.reactor_clear(ext_fd)
	ready_err := ev & (u32(C.EPOLLHUP) | u32(C.EPOLLERR)) != 0
	// Clientless background watch (armed by on_worker_start, e.g. a per-worker
	// refresh timerfd): there is no parked connection. Run the continuation with a
	// throwaway buffer; worker_state is passed through and it re-arms via
	// event_loop.watch_fd. The slot was already cleared above, so the ONLY way the
	// watch stays alive is the continuation re-arming THIS SAME fd and suspending
	// (the periodic-refresh case). Any other outcome means the continuation stopped
	// watching ext_fd; we must then ensure ext_fd is neither active nor left in
	// this worker's epoll, otherwise a later readiness edge on it falls through to
	// the client read path and is mistaken for a connection (fabricating a phantom
	// conn and skewing active_conns). The fd OBJECT is the app's: it created it and
	// closes it — except on a clean .done/.close, where the runtime owns teardown.
	if parked_client < 0 {
		unsafe {
			reactor.scratch.len = 0
		}
		mut bg_loop := core.EventLoop{
			client_fd: -1
			loop_fd:   epoll_fd
			reactor:   unsafe { voidptr(&reactor) }
			register:  register_watch
		}
		// Every continuation runs with the sendfile gate closed: nothing takes
		// the slot after one, so a region it queued would be taken by the next
		// .done on this worker and streamed after that response, another
		// client's. queue_file refuses instead and the continuation writes its
		// body itself. The worker never narrows the gate otherwise, so it
		// reopens right after the call.
		core.set_queue_file_allowed(false)
		step := call_wake(cont, mut reactor.scratch, ext_fd, ready_err, entry_udata, state, mut bg_loop)
		core.set_queue_file_allowed(true)
		// A clientless watch has no connection to take over — drain the
		// thread-local slot so a misbehaving continuation can't leak one.
		if _ := core.take_queued_takeover() {
		}
		if step == .suspend && bg_loop.last_watched == ext_fd {
			return
		}
		reactor.reactor_clear(ext_fd) // re-arm-then-.done could have re-set active
		if step == .suspend {
			// Stepped to a DIFFERENT fd (now armed): detach ext_fd from epoll but do
			// NOT close it — the app still owns it, may reuse it later, or has
			// closed it already (detach_watch_fd).
			reactor.detach_watch_fd(epoll_fd, ext_fd)
		} else {
			reactor.close_watch_fd(epoll_fd, ext_fd) // done (.done/.close): DEL + close
		}
		return
	}
	client_fd := parked_client
	if client_fd >= st.conns.len {
		return
	}
	mut cs := st.conns[client_fd]
	if unsafe { cs == nil } {
		return
	}
	unpark_conn(mut st, mut cs) // this call's own count (above) covers the continuation
	mut event_loop := conn_loop(mut reactor, epoll_fd, client_fd, cs.conn_id)
	core.set_queue_file_allowed(false) // no file from a continuation (see above)
	cont_step := call_wake(cont, mut cs.write_buf, ext_fd, ready_err, entry_udata, state, mut
		event_loop)
	core.set_queue_file_allowed(true)
	resume_step(h, mut reactor, epoll_fd, ext_fd, client_fd, cont_step, mut event_loop, limits,
		active_conns, mut st, mut cs, state)
}

// room_for_watch gives the room an event of the client's own socket tells of to
// the flush that waits for it, before the watch a request parked there. True:
// that request runs now. A .writable one waits until all it wrote before is out:
// woken by the first room, it would write its next piece on top, faster than the
// client reads, up to the cap (cut_slow_reader).
@[direct_array_access; noinline]
fn room_for_watch(mut reactor Reactor, epoll_fd int, fd int, ev u32, active_conns &core.Counter, mut st PlainState) bool {
	if ev & u32(C.EPOLLOUT) == 0 || ev & (u32(C.EPOLLERR) | u32(C.EPOLLHUP)) != 0
		|| fd >= st.conns.len {
		return true
	}
	mut cs := st.conns[fd]
	if unsafe { cs == nil } || cs.write_deadline == 0 {
		return true
	}
	if !handle_writable_plain(epoll_fd, fd, cs, active_conns, mut st) {
		return false // closed, its watch with it
	}
	if reactor.watches[fd].events != u32(C.EPOLLOUT) {
		return true
	}
	if cs.write_deadline == 0 {
		// All out, but its last bytes may have filled the socket: the watch gets
		// its registration back, and runs when there is room for it.
		epoll.mod_fd_in_epoll(epoll_fd, fd, u32(C.EPOLLOUT))
	}
	return false
}

// on_unmet_event is an event that does not bring what the fd's watch waits for:
// the watch stays armed, or its continuation would take the wake for "there is
// room" on a full socket (#449). It is mostly one of the client's own socket,
// while a flush waits there for room: its registration asks for both
// (park_write). What the client sent is not what a .writable watch waits for, and
// is read once the watch ends (restore_client), a FIN too. Room, for a .readable
// watch, is the flush's.
@[direct_array_access; noinline]
fn on_unmet_event(epoll_fd int, fd int, ev u32, active_conns &core.Counter, mut st PlainState) {
	if ev & u32(C.EPOLLOUT) == 0 || fd >= st.conns.len {
		return
	}
	mut cs := st.conns[fd]
	if unsafe { cs != nil } && cs.awaiting_fd == fd && cs.write_deadline != 0 {
		handle_writable_plain(epoll_fd, fd, cs, active_conns, mut st)
	}
}

// resume_step carries out what a resumed parked request's continuation
// returned: on_watch_ready's, after its watched fd fired, and on_park_timeout's,
// after its deadline passed. The connection is already unparked; `event_loop`
// is the one the continuation ran with. ext_fd is the fd it woke on, -1 when
// the caller took that fd out of the epoll set before the continuation ran
// (on_park_timeout): nothing then touches its number again.
@[direct_array_access; manualfree]
fn resume_step(h core.Handler, mut reactor Reactor, epoll_fd int, ext_fd int, client_fd int, cont_step core.Step, mut event_loop core.EventLoop, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState, state voidptr) {
	if cont_step != .suspend && event_loop.last_watched >= 0 {
		// Continuation re-watched but did not park (.done/.close after watch_fd):
		// tear the stray watch down before the connection moves on / is closed.
		detach_rejected_watch(mut reactor, epoll_fd, event_loop.last_watched, client_fd)
	}
	// Drain the takeover slot on every step (thread-local — a queued takeover
	// must never leak into another request). On .done this is the ASYNC upgrade
	// path: a handler that parked (e.g. an auth check against an upstream) and
	// whose continuation appended the 101 + queued the takeover. A connection
	// is taken over once: what the continuation of a ConnHandler's park
	// queued is dropped, and the connection keeps its ConnHandler.
	qt := core.take_queued_takeover() or { core.QueuedTakeover{} }
	match cont_step {
		.done {
			if ext_fd == client_fd {
				// It waited on the client's own socket, still registered for that
				// one event, level-triggered. Give the connection its registration
				// back first: with a body yet to come (start_body_drain) the worker
				// would never read it, and spin on a socket that stays writable.
				restore_client(epoll_fd, client_fd)
			}
			if qt.cont != unsafe { nil } && cs.takeover == unsafe { nil } {
				if !install_takeover(mut cs, qt) {
					flush_then_close(epoll_fd, client_fd, limits, active_conns, mut st, mut cs)
					return
				}
				// Flush the switching response, then the takeover drain owns the
				// leftover buffered bytes and the socket.
				if cs.write_buf.len > cs.write_off {
					if !flush_batch(epoll_fd, client_fd, limits, active_conns, mut st, mut cs) {
						return
					}
				}
				serve_takeover_conn(mut reactor, epoll_fd, client_fd, limits, active_conns, mut st, mut
					cs, state)
				return
			}
			if cs.takeover != unsafe { nil } {
				// A resumed TAKEN-OVER connection (a ConnHandler parked via
				// watch_fd — the issue #136 follow-up): the continuation just
				// appended protocol bytes; flush them, then hand the socket back
				// to the takeover drain, which also consumes anything that
				// arrived while parked.
				if cs.write_buf.len > cs.write_off {
					if !flush_batch(epoll_fd, client_fd, limits, active_conns, mut st, mut cs) {
						return
					}
				}
				serve_takeover_conn(mut reactor, epoll_fd, client_fd, limits, active_conns, mut st, mut
					cs, state)
				return
			}
			// Send this response and drain any requests that were pipelined behind it
			// (and read anything that arrived while parked) — one batched flush.
			serve_conn(h, mut reactor, epoll_fd, client_fd, limits, active_conns, mut st, mut cs,
				state)
		}
		.suspend {
			// Stream-as-you-go: a continuation that appended bytes before re-arming
			// (e.g. one SSE event) has them sent NOW, not buffered until .done — that
			// is what makes incremental streaming work. We only flush when something
			// is pending (the DB-style "park, write later" case appends nothing here).
			// flush_batch returns false only if it already closed the conn (peer gone /
			// write error) — then we must NOT re-park it.
			if ext_fd >= 0 && event_loop.last_watched != ext_fd && !reactor.watches[ext_fd].active {
				// Stepped away from ext_fd (to another fd, or to none). Kept open,
				// it is still registered, level-triggered, with nothing behind
				// it: left there it reports on every wait (a spin while it is
				// writable). Detach it — never close it, the app owns it; its
				// next watch_fd adds it back — as the clientless path does,
				// unless the continuation closed it and the number names another
				// file now (detach_watch_fd). The client's own socket keeps its
				// registration: restore it at once.
				if ext_fd == client_fd {
					restore_client(epoll_fd, client_fd)
				} else {
					reactor.detach_watch_fd(epoll_fd, ext_fd)
				}
			}
			if event_loop.last_watched < 0 {
				// Suspended without re-arming a watch (watch_fd failed, or was never
				// called): nothing would ever resume this connection, and a parked
				// connection holds no deadline — send what was appended, then
				// close (the same rule as drain_takeover).
				flush_then_close(epoll_fd, client_fd, limits, active_conns, mut st, mut cs)
				return
			}
			if cs.write_buf.len > cs.write_off {
				if !flush_batch(epoll_fd, client_fd, limits, active_conns, mut st, mut cs) {
					// The peer is gone and flush_batch closed the connection, but the
					// watch the continuation just re-armed is not recorded on it yet
					// (it parks after the flush): tear it down here, or it outlives the
					// client — its request-owned fd (an SSE tick timer) leaks, and with
					// accept-time births on its level-triggered edge would be dropped
					// as stale forever. A self-watch (the client's own socket, which
					// flush_batch already closed) only loses its watch entry.
					if event_loop.last_watched == client_fd {
						reactor.reactor_clear(client_fd)
					} else {
						detach_rejected_watch(mut reactor, epoll_fd, event_loop.last_watched,
							client_fd)
					}
					return
				}
			}
			park_conn(mut st, mut cs, client_fd, event_loop.last_watched, event_loop.timeout_ms) // re-armed (multi-step); stay parked
			cut_slow_reader(epoll_fd, client_fd, active_conns, mut st, cs)
		}
		.close {
			flush_then_close(epoll_fd, client_fd, limits, active_conns, mut st, mut cs)
		}
	}
}

// restore_client gives the client's own socket the registration of a
// connection back, after a watch on it.
@[noinline]
fn restore_client(epoll_fd int, fd int) {
	epoll.mod_fd_in_epoll(epoll_fd, fd, client_in())
}

// run_tombstone runs the continuation of the tombstone at the head of
// ext_fd's queue (a client that disconnected mid-pipeline), against a
// throwaway buffer, purely to CONSUME its in-flight result in order (keeping
// the queue aligned with the connection's FIFO), then discards it. The run
// is told so: event_loop.orphaned() (#349). Returns false when the tombstone
// stays at the head (its result is not ready yet), true when it was popped.
// Out of line, like grow_watches: tombstones are rare, and the worker loop,
// into which drain_pipelined is inlined, then carries none of this cold code
// (#257).
@[direct_array_access; noinline]
fn run_tombstone(mut reactor Reactor, epoll_fd int, ext_fd int, slot ParkSlot, ready_err bool, mut st PlainState, state voidptr) bool {
	client_fd := slot.client_fd
	unsafe {
		reactor.scratch.len = 0
	}
	mut dead_loop := core.EventLoop{
		client_fd: client_fd
		loop_fd:   epoll_fd
		reactor:   unsafe { voidptr(&reactor) }
		register:  register_watch
	}
	// A request's tombstone runs orphaned. A clientless slot (a background
	// watch queued on the fd) is no request's: it keeps .ready.
	if client_fd >= 0 {
		dead_loop.reason = .orphaned
	}
	// rearming_dead: a re-arm from this tombstone's continuation updates
	// only this head slot (continuation, udata) and re-arms ext_fd; a
	// watch on another fd is a step away (dead_fd). See register_watch: a
	// plain dedup could match a live slot on the dead client's reused
	// number, and a dedup that SKIPS dead slots would append a duplicate.
	reactor.rearming_dead = true
	reactor.dead_fd = ext_fd
	reactor.dead_step_fd = -1
	reactor.refused = false
	// The dead client's number, when it is free, is held for the run
	// (#257): see hold_free_number.
	hold := if client_fd >= 0 && !(client_fd < st.conns.len
		&& unsafe { st.conns[client_fd] != nil }) {
		hold_free_number(epoll_fd, client_fd)
	} else {
		-1
	}
	reactor.dead_held = hold >= 0
	// No file from a continuation (on_watch_ready).
	core.set_queue_file_allowed(false)
	dead_step := call_wake(slot.cont, mut reactor.scratch, ext_fd, ready_err, slot.udata,
		state, mut dead_loop)
	core.set_queue_file_allowed(true)
	if hold >= 0 {
		release_hold(epoll_fd, hold)
	}
	reactor.rearming_dead = false
	reactor.dead_held = false
	// A dead client cannot be taken over — drain the thread-local slot.
	if _ := core.take_queued_takeover() {
	}
	stepped := dead_loop.last_watched
	if stepped >= 0 {
		reactor.close_dead_step(epoll_fd, stepped, client_fd)
	}
	reactor.dead_fd = -1
	// A step that was refused (its last watch armed nothing) moved away
	// from ext_fd too: it read its reply there (#257).
	stepped_away := dead_step == .suspend && ((stepped >= 0 && stepped != ext_fd)
		|| (stepped < 0 && reactor.refused))
	if dead_step == .suspend && !stepped_away {
		return false // result not ready yet — the tombstone stays at the head
	}
	// Done with ext_fd: finished, or stepped to another fd (or tried to).
	// Pop it: left at the head with its old continuation, it would run
	// against the next client's reply on ext_fd (#231).
	reactor.pop_head(ext_fd, slot)
	if stepped_away && !reactor.watches[ext_fd].active {
		// Nothing else waits on ext_fd: detach it, never close it (the
		// app owns it, and may have closed it: a re-dial closes a lost
		// connection's socket), as on_watch_ready does.
		reactor.detach_watch_fd(epoll_fd, ext_fd)
	}
	return true
}

// close_dead_step closes stepped, a fd that the running tombstone's
// continuation watched and will not wait on, when it is a request-owned one,
// which register_dead_watch left unarmed and unrecorded (#231): its client is
// gone, so it is torn down, as close_client would have. Anything else stays:
// the tombstone's own fd (dead_fd), a persistent step (a tombstone now, so
// active), and the dead client's own number, or a connection's (a watch on
// the former is refused, and the run held it, so no fd the run created has
// it: #257).
@[direct_array_access; noinline]
fn (mut r Reactor) close_dead_step(epoll_fd int, stepped int, client_fd int) {
	if stepped == r.dead_fd || stepped == client_fd
		|| (stepped < r.watches.len && r.watches[stepped].active)
		|| (r.st != unsafe { nil } && stepped < r.st.conns.len
			&& unsafe { r.st.conns[stepped] != nil }) {
		return
	}
	r.close_watch_fd(epoll_fd, stepped)
}

// drain_pipelined fans one readiness edge on a multiplexed pg connection out to
// the clients queued on it, in submission order. The queue head aligns with the
// connection's front in-flight query (each request did async_submit then watch as
// one step), so the head's continuation calls async_on_readable() and gets ITS
// query's result. We run heads until one cannot complete yet (.suspend): by FIFO,
// if the front query is not ready no later one is either, so we stop. Each .done
// is sent (and HTTP pipelined behind it on that client drained) before the next.
//
// A head runs when the fd is ready for what IT waits for (#445). The next one
// mostly waits for the same, and runs at once: its reply may have come with this
// one. If it waits for something else, the fd is registered for that, and it runs
// when the fd reports it.
@[direct_array_access; manualfree]
fn drain_pipelined(h core.Handler, mut reactor Reactor, epoll_fd int, ext_fd int, ev u32, limits core.Limits, active_conns &core.Counter, mut st PlainState, state voidptr) {
	ready_err := ev & (u32(C.EPOLLHUP) | u32(C.EPOLLERR)) != 0
	mut ready := ev | if ready_err { u32(C.EPOLLIN) | u32(C.EPOLLOUT) } else { 0 }
	for reactor.watches[ext_fd].queue.len > 0 {
		slot := reactor.watches[ext_fd].queue[0]
		if slot.events != reactor.watches[ext_fd].events
			&& !reactor.register_head(epoll_fd, ext_fd, slot.events) {
			ready |= slot.events
		}
		if ready & slot.events == 0 {
			break
		}
		if slot.stream {
			if !run_wait(mut reactor, epoll_fd, ext_fd, ready_err, limits, active_conns, mut st, state) {
				break
			}
			continue
		}
		client_fd := slot.client_fd
		// A tombstoned client (disconnected mid-pipeline): its continuation runs
		// to consume its in-flight result, which is discarded (run_tombstone).
		// Never re-look-up st.conns for a dead slot — the fd may have been reused.
		if slot.dead || client_fd < 0 || client_fd >= st.conns.len
			|| unsafe { st.conns[client_fd] == nil } {
			if !run_tombstone(mut reactor, epoll_fd, ext_fd, slot, ready_err, mut st, state) {
				break // its result is not ready yet, so no later one is either
			}
			continue
		}
		mut cs := st.conns[client_fd]
		unpark_conn(mut st, mut cs)
		mut event_loop := conn_loop(mut reactor, epoll_fd, client_fd, cs.conn_id)
		reactor.refused = false
		core.set_queue_file_allowed(false) // no file from a continuation (on_watch_ready)
		pipelined_step := call_wake(slot.cont, mut cs.write_buf, ext_fd, ready_err, slot.udata,
			state, mut event_loop)
		core.set_queue_file_allowed(true)
		if pipelined_step != .suspend && event_loop.last_watched >= 0
			&& (event_loop.last_watched != ext_fd || !reactor.heads(ext_fd, slot)) {
			// Continuation watched a DIFFERENT fd but did not park: stray watch —
			// tear it down. (A non-suspend re-watch of ext_fd itself just updated
			// this same queue slot, which the .done/.close arms below then pop.
			// Unless that slot had ended (heads): the re-watch is another one.)
			detach_rejected_watch(mut reactor, epoll_fd, event_loop.last_watched, client_fd)
		}
		// Same slot discipline as on_watch_ready: drain per step, install on .done.
		qt := core.take_queued_takeover() or { core.QueuedTakeover{} }
		match pipelined_step {
			.done {
				// Pop BEFORE serving: serve_conn may read a request pipelined behind
				// this one and re-park the client on ext_fd (appended at the tail).
				// And if this pop DRAINED the queue, clear the slot BEFORE serving: a
				// re-park inside serve_conn must become a FRESH, live single watch —
				// the former trailing "queue empty ⇒ active=false" epilogue ran AFTER
				// that re-park had updated the stale head fields in place, deactivating
				// its watch and stranding the request forever (vanilla#100 hazard 1).
				reactor.pop_head(ext_fd, slot)
				if qt.cont != unsafe { nil } && cs.takeover == unsafe { nil } {
					if !install_takeover(mut cs, qt) {
						flush_then_close(epoll_fd, client_fd, limits, active_conns, mut
							st, mut cs)
						continue
					}
					if cs.write_buf.len > cs.write_off {
						if !flush_batch(epoll_fd, client_fd, limits, active_conns, mut st, mut cs) {
							continue
						}
					}
					serve_takeover_conn(mut reactor, epoll_fd, client_fd, limits, active_conns, mut
						st, mut cs, state)
					continue
				}
				if cs.takeover != unsafe { nil } {
					// Resumed takeover connection parked on this shared fd: flush
					// the continuation's output and return the socket to the
					// takeover drain (same routing as on_watch_ready).
					if cs.write_buf.len > cs.write_off {
						if !flush_batch(epoll_fd, client_fd, limits, active_conns, mut st, mut cs) {
							continue
						}
					}
					serve_takeover_conn(mut reactor, epoll_fd, client_fd, limits, active_conns, mut
						st, mut cs, state)
					continue
				}
				serve_conn(h, mut reactor, epoll_fd, client_fd, limits, active_conns, mut st, mut
					cs, state)
			}
			.suspend {
				stepped := event_loop.last_watched
				if stepped != ext_fd && (stepped >= 0 || reactor.refused
					|| !reactor.heads(ext_fd, slot)) {
					// The head stepped to another fd (a backoff timer after a
					// serialization failure, a second upstream), or tried to and
					// was refused: it no longer waits on ext_fd. Pop it, or its old
					// continuation would run against the next client's reply here
					// (#231, #414), and park the client on the fd it now waits on.
					// The edge may carry the next replies too: go on with the new
					// head.
					reactor.pop_head(ext_fd, slot)
					if !reactor.watches[ext_fd].active {
						reactor.detach_watch_fd(epoll_fd, ext_fd) // as on_watch_ready
					}
					if stepped < 0 {
						// Nothing would resume it: send what it appended and close,
						// as for any request that suspends without a watch.
						flush_then_close(epoll_fd, client_fd, limits, active_conns, mut st, mut
							cs)
						continue
					}
					if cs.write_buf.len > cs.write_off {
						if !flush_batch(epoll_fd, client_fd, limits, active_conns, mut st, mut cs) {
							// The client is gone (flush_batch closed it) and its new
							// watch is not recorded on the connection: tear it down,
							// as on_watch_ready does.
							if stepped == client_fd {
								reactor.reactor_clear(client_fd)
							} else {
								detach_rejected_watch(mut reactor, epoll_fd, stepped, client_fd)
							}
							continue
						}
					}
					park_conn(mut st, mut cs, client_fd, stepped, event_loop.timeout_ms)
					cut_slow_reader(epoll_fd, client_fd, active_conns, mut st, cs)
					continue
				}
				// Front query not ready yet. The continuation re-armed ext_fd in place
				// (reactor_watch found it already queued — no duplicate), or watched
				// nothing at all, which keeps its place too. Send anything it
				// streamed, keep it at the head, and stop: nothing behind it is ready.
				if cs.write_buf.len > cs.write_off {
					if !flush_batch(epoll_fd, client_fd, limits, active_conns, mut st, mut cs) {
						// The client is gone (flush_batch closed it), but its query is
						// still in flight: tombstone the head, which the re-arm kept
						// with its latest continuation. The dead branch above then
						// consumes that result when it arrives and discards it.
						// Dropping the slot instead handed the result to the next
						// client in the queue. Nothing behind the head is ready.
						reactor.reactor_mark_dead(ext_fd, client_fd)
						break
					}
				}
				park_conn(mut st, mut cs, client_fd, ext_fd, event_loop.timeout_ms)
				cut_slow_reader(epoll_fd, client_fd, active_conns, mut st, cs) // the head, then, is a tombstone
				break
			}
			.close {
				reactor.pop_head(ext_fd, slot)
				flush_then_close(epoll_fd, client_fd, limits, active_conns, mut st, mut cs)
			}
		}
	}
	// No trailing "queue empty ⇒ active=false" epilogue on purpose: deactivation
	// happens INLINE at each pop that drains the queue (reactor_clear_if_drained
	// above), always BEFORE a continuation/serve that could re-park on this same
	// fd. The fd itself stays in this worker's epoll (pool-owned); the next park
	// re-activates the slot. The drained queue's buffer is retained either way
	// (len 0 from the delete(0)s) — never reassigned, so the next pipeline cycle
	// refills it without reallocating (a fresh array per drain leaks under -gc none).
}

// register_head registers ext_fd for what the new head of its queue waits for.
// False: it cannot be, because the app closed the fd under its waits (the number
// may be a connection's by now, or the mailbox's: detach_watch_fd). Nothing will
// come for them then, so the caller runs them now, and they find out.
@[direct_array_access; noinline]
fn (mut r Reactor) register_head(epoll_fd int, ext_fd int, events u32) bool {
	r.watches[ext_fd].events = events
	return r.app_fd(ext_fd) && epoll.mod_fd_in_epoll(epoll_fd, ext_fd, events) == 0
}

// close_client tears down a connection, first removing any watch it is parked on
// (which closes that request-owned fd, e.g. a timerfd) so nothing leaks.
@[direct_array_access; manualfree]
fn close_client(mut reactor Reactor, epoll_fd int, fd int, active_conns &core.Counter, mut st PlainState) {
	if fd < st.conns.len {
		mut cs := st.conns[fd]
		if unsafe { cs != nil } && cs.awaiting_fd >= 0 {
			ext_fd := cs.awaiting_fd
			unpark_conn(mut st, mut cs) // torn down here; close_conn must not detach it again
			if ext_fd == fd {
				// Parked on its own socket's writability: only the watch goes —
				// close_conn's release_conn closes the socket, exactly once.
				reactor.reactor_clear(ext_fd)
			} else if ext_fd < reactor.watches.len && reactor.watches[ext_fd].queue.len > 0 {
				// The fd is a SHARED, pipelined pg connection: detaching this one client
				// must not clear the slot (siblings are still parked) nor close the pooled
				// connection. Tombstone this client's slot — it stays in the queue so the
				// connection's in-flight FIFO stays aligned and its result is consumed
				// (and discarded) in order by drain_pipelined.
				reactor.reactor_mark_dead(ext_fd, fd)
			} else if !reactor.reactor_orphan_single(ext_fd, fd) {
				// Request-owned fd (or an inactive watch): DEL + close it. A persistent,
				// pool-owned fd was tombstoned in place by reactor_orphan_single and is left
				// armed + open for reuse (closing it would force a reconnect + re-handshake).
				reactor.reactor_clear(ext_fd)
				reactor.close_watch_fd(epoll_fd, ext_fd) // DEL + close the ext fd
			}
		}
	}
	close_conn(epoll_fd, fd, active_conns, mut st)
}
