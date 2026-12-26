// vtest build: linux
module backend_epoll

import core
import epoll
import net
import os
import strconv

#include <sys/socket.h>

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int

// Unit tests for the cross-request pipelining reactor primitives (Option B):
// auto-promotion of a single watch into a per-fd FIFO when a SECOND client parks
// on the same multiplexed fd, FIFO append order, re-arm idempotency (the front
// continuation asking for more bytes must not duplicate its slot), and the dead
// tombstone (a client that disconnected mid-pipeline keeps its slot so the queue
// stays aligned with the connection's in-flight FIFO). These are the subtle
// data-structure invariants the drain loop relies on; the end-to-end drain itself
// is exercised by the async-db pipelining benchmark (real Postgres + concurrent
// load), since the test harness is single-connection and the epoll backend runs
// one worker per core (concurrent parks can't be co-located in a unit test).

fn noop_cont(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	return .done
}

fn other_cont(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	return .suspend
}

// A single watch stays on the fast path: the flat WatchEntry fields drive it and
// no queue is allocated.
fn test_single_watch_no_queue() {
	mut r := Reactor{}
	r.reactor_watch(10, 100, noop_cont, voidptr(u64(1)), u32(C.EPOLLIN))
	assert r.watches[10].active
	assert r.watches[10].client_fd == 100
	assert r.watches[10].queue.len == 0
}

// A second, distinct client on an active fd promotes it to a queue, moving the
// existing head into queue[0] and appending the newcomer in submission order.
fn test_second_client_promotes_to_queue() {
	mut r := Reactor{}
	r.reactor_watch(10, 100, noop_cont, voidptr(u64(1)), u32(C.EPOLLIN))
	r.reactor_watch(10, 200, noop_cont, voidptr(u64(2)), u32(C.EPOLLIN))
	assert r.watches[10].active
	assert r.watches[10].queue.len == 2
	assert r.watches[10].queue[0].client_fd == 100 // original head first (FIFO)
	assert r.watches[10].queue[1].client_fd == 200
	assert r.watches[10].queue[0].udata == voidptr(u64(1))
	assert r.watches[10].queue[1].udata == voidptr(u64(2))
}

// Further parks append at the tail, preserving submission order.
fn test_third_client_appends_fifo() {
	mut r := Reactor{}
	r.reactor_watch(10, 100, noop_cont, voidptr(u64(1)), u32(C.EPOLLIN))
	r.reactor_watch(10, 200, noop_cont, voidptr(u64(2)), u32(C.EPOLLIN))
	r.reactor_watch(10, 300, noop_cont, voidptr(u64(3)), u32(C.EPOLLIN))
	assert r.watches[10].queue.len == 3
	assert r.watches[10].queue[0].client_fd == 100
	assert r.watches[10].queue[1].client_fd == 200
	assert r.watches[10].queue[2].client_fd == 300
}

// Re-arming an ALREADY-queued client (the front continuation that needs more
// bytes) updates its slot in place — never a duplicate append.
fn test_rearm_is_idempotent() {
	mut r := Reactor{}
	r.reactor_watch(10, 100, noop_cont, voidptr(u64(1)), u32(C.EPOLLIN))
	r.reactor_watch(10, 200, noop_cont, voidptr(u64(2)), u32(C.EPOLLIN))
	// Front (100) re-arms with fresh udata.
	r.reactor_watch(10, 100, other_cont, voidptr(u64(9)), u32(C.EPOLLIN))
	assert r.watches[10].queue.len == 2 // no duplicate
	assert r.watches[10].queue[0].client_fd == 100
	assert r.watches[10].queue[0].udata == voidptr(u64(9)) // updated in place
	assert r.watches[10].queue[1].client_fd == 200
}

// Re-arming a single (un-promoted) watch by the same client updates in place and
// does NOT promote to a queue.
fn test_single_rearm_stays_single() {
	mut r := Reactor{}
	r.reactor_watch(10, 100, noop_cont, voidptr(u64(1)), u32(C.EPOLLIN))
	r.reactor_watch(10, 100, other_cont, voidptr(u64(7)), u32(C.EPOLLIN))
	assert r.watches[10].queue.len == 0
	assert r.watches[10].client_fd == 100
	assert r.watches[10].udata == voidptr(u64(7))
}

// A disconnected client is tombstoned in place: its slot survives (alignment with
// the connection's in-flight FIFO) but is marked dead; siblings are untouched.
fn test_mark_dead_tombstones_slot() {
	mut r := Reactor{}
	r.reactor_watch(10, 100, noop_cont, voidptr(u64(1)), u32(C.EPOLLIN))
	r.reactor_watch(10, 200, noop_cont, voidptr(u64(2)), u32(C.EPOLLIN))
	r.reactor_watch(10, 300, noop_cont, voidptr(u64(3)), u32(C.EPOLLIN))
	r.reactor_mark_dead(10, 200)
	assert r.watches[10].queue.len == 3 // slot kept, not removed
	assert !r.watches[10].queue[0].dead
	assert r.watches[10].queue[1].dead
	assert !r.watches[10].queue[2].dead
	// Marking an absent client is a no-op (no panic, nothing flipped).
	r.reactor_mark_dead(10, 999)
	assert !r.watches[10].queue[0].dead
	assert r.watches[10].queue[1].dead
	assert !r.watches[10].queue[2].dead
}

// A client disconnecting while parked ALONE on a PERSISTENT (pool-owned) fd does
// NOT close the fd: the single watch is converted into a one-slot DEAD tombstone so
// the orphaned in-flight reply is drained in order and the connection is reused.
// (Before this fix the single-watch teardown closed the pooled connection, forcing
// a reconnect + a fresh auth handshake on the next borrow.)
fn test_orphan_single_persistent_tombstones_not_closes() {
	mut r := Reactor{}
	r.reactor_watch(10, 100, noop_cont, voidptr(u64(1)), u32(C.EPOLLIN))
	r.watches[10].persistent = true // armed via watch_persistent (a pool fd)
	tombstoned := r.reactor_orphan_single(10, 100)
	assert tombstoned // caller must leave the fd open
	assert r.watches[10].active // still armed in epoll for the orphaned reply
	assert r.watches[10].queue.len == 1
	assert r.watches[10].queue[0].dead
	assert r.watches[10].queue[0].client_fd == 100
	assert r.watches[10].queue[0].udata == voidptr(u64(1)) // carried from the single watch
}

// A request-owned (non-persistent) fd is NOT tombstoned: reactor_orphan_single
// returns false so the caller closes it as before (no leak of a per-request
// timerfd / pipe).
fn test_orphan_single_nonpersistent_closes() {
	mut r := Reactor{}
	r.reactor_watch(10, 100, noop_cont, voidptr(u64(1)), u32(C.EPOLLIN))
	// persistent defaults to false (a plain watch()).
	assert !r.reactor_orphan_single(10, 100)
	assert r.watches[10].queue.len == 0 // untouched; caller will clear + close
}

// reactor_orphan_single never tombstones a fd that already has a queue (that is the
// pipelined case, handled by reactor_mark_dead), an inactive slot, or an
// out-of-range fd — it returns false so the caller falls through to close.
fn test_orphan_single_declines_queue_inactive_and_oob() {
	mut r := Reactor{}
	// Already a queue (pipelined) — decline even if persistent.
	r.reactor_watch(10, 100, noop_cont, voidptr(u64(1)), u32(C.EPOLLIN))
	r.reactor_watch(10, 200, noop_cont, voidptr(u64(2)), u32(C.EPOLLIN))
	r.watches[10].persistent = true
	assert !r.reactor_orphan_single(10, 100)
	// Inactive persistent slot — decline.
	mut r2 := Reactor{}
	r2.reactor_watch(11, 100, noop_cont, voidptr(u64(1)), u32(C.EPOLLIN))
	r2.watches[11].persistent = true
	r2.reactor_clear(11) // active = false
	assert !r2.reactor_orphan_single(11, 100)
	assert r2.watches[11].queue.len == 0
	// Out-of-range fd — decline, no panic.
	assert !r2.reactor_orphan_single(99999, 100)
}

// The flat table grows by doubling for a high fd, like the connection table.
fn test_table_grows_for_high_fd() {
	mut r := Reactor{}
	r.reactor_watch(5000, 100, noop_cont, voidptr(u64(1)), u32(C.EPOLLIN))
	assert r.watches.len > 5000
	assert r.watches[5000].active
	assert r.watches[5000].client_fd == 100
}

// epoll_events_of is fd's event mask in the epoll set ep, as the kernel
// reports it (/proc/self/fdinfo); 0 when fd is not in the set.
fn epoll_events_of(ep int, fd int) u32 {
	info := os.read_file('/proc/self/fdinfo/${ep}') or { return 0 }
	for line in info.split_into_lines() {
		f := line.fields()
		if f.len >= 4 && f[0] == 'tfd:' && f[1] == fd.str() && f[2] == 'events:' {
			return u32(strconv.parse_uint(f[3], 16, 32) or { 0 })
		}
	}
	return 0
}

// A tombstone's continuation that watches its client's own number is
// refused (#257) where that number can only be the client's socket or
// another connection: a request-owned watch always, a persistent one while it
// is a connection of this worker (here one, edge-triggered in its epoll) or
// while the run holds the number. Nothing is recorded on it, and the
// connection's registration is left as it was. Before, a persistent watch
// tombstoned the number and re-armed that registration for the dead
// continuation.
fn test_dead_run_refuses_its_client_number() {
	ep := epoll.create_epoll_fd()
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	n := int(sv[0])
	defer {
		C.close(n)
		C.close(int(sv[1]))
		C.close(ep)
	}
	assert epoll.add_fd_to_epoll_tagged(ep, n, u32(C.EPOLLIN) | u32(C.EPOLLET)) == 0
	registered := epoll_events_of(ep, n)
	assert registered != 0
	mut st := new_plain_state()
	state_create(mut st, n) // n is a connection of this worker
	mut r := Reactor{
		rearming_dead: true
		dead_fd:       n + 1 // the pooled fd the tombstone drains
		st:            unsafe { &st }
	}
	mut w := core.EventLoop{
		client_fd: n
		loop_fd:   ep
		reactor:   unsafe { voidptr(&r) }
		register:  register_watch
	}
	w.watch_fd(n, .writable, noop_cont, unsafe { nil })
	assert w.last_watched == -1 && r.refused
	r.refused = false
	w.watch_fd_persistent(n, .writable, noop_cont, unsafe { nil })
	assert w.last_watched == -1 && r.refused
	// Held by the run, no longer a connection: refused as well.
	unsafe {
		st.conns[n] = nil
	}
	r.dead_held = true
	r.refused = false
	w.watch_fd_persistent(n, .writable, noop_cont, unsafe { nil })
	assert w.last_watched == -1 && r.refused
	assert n >= r.watches.len || !r.watches[n].active
	assert epoll_events_of(ep, n) == registered
}

// A persistent watch on the dead client's number, where a pooled fd of this
// worker took that number before the run (a re-dial, a lazy dial: the run
// then cannot hold it), is a pooled step like any other (#257): the fd gets
// a dead slot with the step's continuation and payload, and is armed.
// Refusing it popped the tombstone with that fd's reply still in flight.
fn test_dead_run_steps_to_a_pooled_fd_on_its_client_number() {
	ep := epoll.create_epoll_fd()
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	m := int(sv[0]) // the pooled fd, on the dead client's number
	defer {
		C.close(m)
		C.close(int(sv[1]))
		C.close(ep)
	}
	mut st := new_plain_state()
	mut r := Reactor{
		rearming_dead: true
		dead_fd:       m + 1
		st:            unsafe { &st }
	}
	mut w := core.EventLoop{
		client_fd: m
		loop_fd:   ep
		reactor:   unsafe { voidptr(&r) }
		register:  register_watch
	}
	w.watch_fd_persistent(m, .readable, noop_cont, voidptr(u64(5)))
	assert w.last_watched == m && !r.refused
	assert r.watches[m].active && r.watches[m].queue.len == 1
	assert r.watches[m].queue[0].dead && r.watches[m].queue[0].udata == voidptr(u64(5))
	assert epoll_events_of(ep, m) != 0
}

// RnRun has rn_cont do what may happen to its client's number during the run.
struct RnRun {
	number int
	file   int  // what the number names from then on
	swap   bool // another thread closed it, and `file` got it
}

fn rn_cont(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	run := unsafe { &RnRun(watch_payload) }
	if run.swap {
		C.close(run.number)
		assert C.fcntl(run.file, C.F_DUPFD_CLOEXEC, run.number) == run.number
	}
	event_loop.watch_fd(run.number, .readable, noop_cont, unsafe { nil })
	return .suspend
}

// rn_leaves_open runs a tombstone whose client's number, taken before the run,
// names `file` once the continuation watches it, and reports whether it is open
// after the run.
fn rn_leaves_open(file int, swap bool, listen_port int) bool {
	ep := epoll.create_epoll_fd()
	mut taken := [2]i32{} // another thread's
	mut pooled := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &taken[0]) == 0
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &pooled[0]) == 0
	run := RnRun{
		number: int(taken[0])
		file:   file
		swap:   swap
	}
	mut st := new_plain_state()
	st.listen_port = listen_port
	mut r := Reactor{
		st: unsafe { &st }
	}
	st.reactor = unsafe { &r }
	ext_fd := int(pooled[0])
	r.reactor_tombstone(ext_fd, run.number, rn_cont, voidptr(&run), u32(C.EPOLLIN))
	assert run_tombstone(mut r, ep, ext_fd, r.watches[ext_fd].queue[0], false, mut st, unsafe { nil })
	open := C.fcntl(run.number, C.F_GETFD, 0) >= 0
	if open {
		C.close(run.number)
	}
	for fd in [int(taken[1]), int(pooled[0]), int(pooled[1]), ep] {
		C.close(fd)
	}
	return open
}

// A dead client's number that is taken before its tombstone runs can change
// hands during the run (#499). A fd that the continuation opened then is closed
// with the run, as on any other number. A client of another worker that got the
// number stays open, and so does what had it all along.
fn test_dead_run_closes_what_it_opened_on_its_client_number() ! {
	mut own := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &own[0]) == 0
	assert !rn_leaves_open(int(own[0]), true, 1), 'the fd of the run leaked'
	assert rn_leaves_open(int(own[0]), false, 1), 'another thread lost its fd'
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := int(l.addr()!.port()!)
	mut c := net.dial_tcp('127.0.0.1:${port}')!
	mut accepted := l.accept()!
	assert rn_leaves_open(accepted.sock.handle, true, port), 'a client of another worker was closed'
	accepted.close()!
	c.close()!
	l.close()!
	C.close(int(own[0]))
	C.close(int(own[1]))
}
