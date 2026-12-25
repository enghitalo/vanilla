module backend_epoll

// Waits that do not park their connection (core/stream_watch.v has the
// contract; vanilla#141).
//
// A wait is in two places while it is open: a slot in the queue of its fd's
// WatchEntry (ParkSlot.stream: always the queue, also when it is alone), and
// an entry in its connection's list (ConnState.streams). Whatever ends it
// takes the entry off the list; what becomes of the slot depends on the fd:
//   - its run takes the slot off before the continuation is called, and a
//     registration during the run puts it back at the head;
//   - cancelled, or its connection closed: the slot of a wait alone on a fd of
//     its own goes, with the fd, and .cancelled is queued. On a persistent fd,
//     or with others in the queue, it stays as a tombstone (dead), which keeps
//     the replies in step; its run is the last call.
// A live slot's connection is therefore open, and its number is its own. A
// dead one's may be anybody's by now, and is never looked up.
//
// Slots of parked requests, of this connection or another, may be in the same
// queue: a database pool serves both. The code that looks for a parked
// request's slot by its client skips the stream slots (reactor_watch,
// reactor_mark_dead, waits_on, heads, on_park_timeout).
import core
import epoll
import sync.stdatomic

// StreamWait is an open wait, in its connection's list.
struct StreamWait {
mut:
	fd    int     // the fd whose queue has its slot
	timer int     // its deadline's entry in PlainState.timers, -1 = none
	key   voidptr // the payload: what names it on the connection
}

// max_stream_waits is how many waits one connection may have open: what
// ParkTimer.wait can number.
const max_stream_waits = 1 << 16

// What a registration may do with the payload whose continuation runs now
// (Reactor.run).
const run_none = u8(0) // no wait's continuation runs
const run_ready = u8(1) // it has no slot: a new one, which on the same fd goes back to the head
const run_expired = u8(2) // .timeout, and its slot is a tombstone already, which on the same fd is live again
const run_orphan = u8(3) // a tombstone's: only the same wait can be registered, as a tombstone

// watch_stream is core.EventLoop.watch_fd_stream on this worker and, with a
// nil continuation, cancel_stream (core.ConnHooks).
@[direct_array_access]
fn watch_stream(mut el core.EventLoop, ext_fd int, interest core.WatchInterest, cont core.WakeFn, key voidptr, opts core.StreamWatch) bool {
	mut r := unsafe { &Reactor(el.reactor) }
	fd := el.client_fd
	if cont == unsafe { nil } {
		if r.run != run_orphan {
			mut st := r.st
			mut cs := st.conns[fd]
			if unsafe { cs != nil } {
				i := cs.wait_index(key)
				if i >= 0 {
					end_wait(mut r, el.loop_fd, fd, mut cs, i)
				}
			}
		}
		return false
	}
	if ext_fd < 0 || ext_fd >= epoll.accept_tag || ext_fd == fd {
		return false
	}
	events := if interest == .writable { u32(C.EPOLLOUT) } else { u32(C.EPOLLIN) }
	own := r.run != run_none && key == r.run_key
	if r.run == run_orphan {
		if !own || ext_fd != r.run_fd || !r.arm_wait_fd(el.loop_fd, ext_fd, events, events) {
			return false
		}
		if r.run_again {
			r.watches[ext_fd].queue[0].cont = cont // twice in one run: still one wait
			r.watches[ext_fd].queue[0].events = events
			r.watches[ext_fd].events = events
			return true
		}
		r.queue_wait(ext_fd, ParkSlot{
			client_fd: fd
			cont:      cont
			udata:     key
			stream:    true
			dead:      true
			events:    events
		}, true, true)
		r.run_again = true
		return true
	}
	mut st := r.st
	mut cs := st.conns[fd]
	if unsafe { cs == nil } || cs.takeover == unsafe { nil } || cs.close_after_flush
		|| (cs.stranded && st.is_over(cs, key)) {
		return false
	}
	i := cs.wait_index(key)
	expired := own && r.run == run_expired
	if i < 0 && cs.streams.len >= max_stream_waits {
		return false
	}
	if i >= 0 || expired {
		// It has its slot, live or a tombstone: this updates it, in place. Not
		// on another fd: a tombstone's payload is owed the reply of this one. Nor
		// if the app closed the fd under it (the MOD fails).
		at := if i >= 0 { cs.streams[i].fd } else { r.run_fd }
		j := r.wait_slot(at, fd, key, i < 0)
		if at != ext_fd || j < 0
			|| epoll.mod_fd_in_epoll(el.loop_fd, ext_fd, r.mask_for(ext_fd, j == 0, events)) != 0 {
			return false
		}
		if j == 0 {
			r.watches[ext_fd].events = events
		}
		r.watches[ext_fd].queue[j].events = events
		r.watches[ext_fd].queue[j].cont = cont
		r.watches[ext_fd].queue[j].dead = false
		if opts.persistent {
			r.watches[ext_fd].persistent = true
		}
		if i >= 0 {
			st.arm_wait_timer(mut cs, fd, i, opts.timeout_ms)
		} else {
			st.open_wait(mut cs, fd, ext_fd, key, opts.timeout_ms)
		}
		return true
	}
	again := own && ext_fd == r.run_fd
	mask := r.mask_for(ext_fd, again, events)
	if ext_fd < r.watches.len && r.watches[ext_fd].active
		&& (!opts.persistent || (!again && !r.watches[ext_fd].persistent))
		&& epoll.fd_in_epoll(el.loop_fd, ext_fd) {
		return false // one wait's own fd, and another's: whose would it be to close?
	}
	if !r.arm_wait_fd(el.loop_fd, ext_fd, mask, events) {
		return false
	}
	if unsafe { voidptr(st.conns[fd]) != voidptr(cs) } {
		// The number was a closed file's that this very connection was parked
		// on, and it is closed for that (retire_stale).
		epoll.detach_fd_from_epoll(el.loop_fd, ext_fd)
		return false
	}
	r.queue_wait(ext_fd, ParkSlot{
		client_fd: fd
		cont:      cont
		udata:     key
		stream:    true
		events:    events
	}, opts.persistent, again)
	if again {
		r.run_again = true
	}
	st.open_wait(mut cs, fd, ext_fd, key, opts.timeout_ms)
	return true
}

// arm_wait_fd puts ext_fd in the epoll set for `events`, or, when it is there
// already, registers it for `mask` (mask_for), as register_watch does. False
// when epoll does not take it. A slot that was active for a number that was not
// in the set is a closed file's (#342): it ends first (retire_stale).
@[direct_array_access]
fn (mut r Reactor) arm_wait_fd(epoll_fd int, ext_fd int, mask u32, events u32) bool {
	r.armed = true
	if epoll.mod_fd_in_epoll(epoll_fd, ext_fd, mask) == 0 {
		return true
	}
	if ext_fd < r.watches.len && r.watches[ext_fd].active {
		r.retire_stale(epoll_fd, ext_fd)
	}
	if epoll.add_fd_to_epoll(epoll_fd, ext_fd, events) < 0 {
		return false
	}
	if ext_fd >= r.watches.len {
		r.grow_watches(ext_fd)
	}
	r.watches[ext_fd].added = r.batch // see register_watch
	return true
}

// queue_wait puts a wait's slot in ext_fd's queue: at its tail, or at its head
// when it had that place before its run.
@[direct_array_access]
fn (mut r Reactor) queue_wait(ext_fd int, slot ParkSlot, persistent bool, at_head bool) {
	if ext_fd >= r.watches.len {
		r.grow_watches(ext_fd)
	}
	if !r.watches[ext_fd].active {
		r.watches[ext_fd].active = true
		r.watches[ext_fd].client_fd = slot.client_fd
		r.watches[ext_fd].persistent = false
		r.watches[ext_fd].events = slot.events
		unsafe {
			r.watches[ext_fd].queue.len = 0
		}
	} else if r.watches[ext_fd].queue.len == 0 {
		// One parked request alone: to the queue first (reactor_watch).
		r.watches[ext_fd].queue << ParkSlot{
			client_fd: r.watches[ext_fd].client_fd
			cont:      r.watches[ext_fd].cont
			udata:     r.watches[ext_fd].udata
			events:    r.watches[ext_fd].events
		}
	}
	if persistent {
		r.watches[ext_fd].persistent = true
	}
	r.watches[ext_fd].queue << slot
	n := r.watches[ext_fd].queue.len
	if at_head && n > 1 {
		r.watches[ext_fd].events = slot.events
		// Not array.insert: V copies its argument to the heap, at every call.
		unsafe {
			q := &r.watches[ext_fd].queue[0]
			vmemmove(&q[1], q, (n - 1) * int(sizeof(ParkSlot)))
			q[0] = slot
		}
	}
}

// wait_slot finds a wait's slot in ext_fd's queue, live or dead. -1: it has
// none. From the tail: a stream that is reset is mostly a new one, and its
// slot is then behind all the replies still due to nobody.
@[direct_array_access]
fn (r &Reactor) wait_slot(ext_fd int, client_fd int, key voidptr, dead bool) int {
	if ext_fd < r.watches.len && r.watches[ext_fd].active {
		for i := r.watches[ext_fd].queue.len - 1; i >= 0; i-- {
			s := &r.watches[ext_fd].queue[i]
			if s.stream && s.dead == dead && s.client_fd == client_fd && s.udata == key {
				return i
			}
		}
	}
	return -1
}

// wait_index finds a wait in its connection's list by its payload. -1: none is
// open.
@[direct_array_access]
fn (cs &ConnState) wait_index(key voidptr) int {
	for i in 0 .. cs.streams.len {
		if cs.streams[i].key == key {
			return i
		}
	}
	return -1
}

// open_wait lists a new wait on its connection. It is in flight from here on
// (Server.drain).
fn (mut st PlainState) open_wait(mut cs ConnState, fd int, ext_fd int, key voidptr, timeout_ms int) {
	if cs.streams.cap == 0 {
		cs.streams = []StreamWait{cap: 8}
		// Nothing slices it: it frees what it outgrows, also under -gc none.
		unsafe { cs.streams.flags.set(.noslices) }
	}
	if st.closed_q.cap == 0 {
		st.closed_q = []ClosedNote{cap: 64} // as subscribe_conn
	}
	cs.streams << StreamWait{
		fd:    ext_fd
		timer: -1
		key:   key
	}
	stdatomic.add_i64(&st.inflight.n, 1)
	st.arm_wait_timer(mut cs, fd, cs.streams.len - 1, timeout_ms)
}

// close_wait takes wait i off its connection's list, with its deadline. The
// last one takes its place.
@[direct_array_access]
fn (mut st PlainState) close_wait(mut cs ConnState, i int) {
	if cs.streams[i].timer >= 0 {
		st.cancel_wait_timer(mut cs, i)
	}
	last := cs.streams.len - 1
	if i != last {
		cs.streams[i] = cs.streams[last]
		if cs.streams[i].timer >= 0 {
			st.timers[cs.streams[i].timer].wait = u16(i)
		}
	}
	unsafe {
		cs.streams.len = last
	}
	stdatomic.add_i64(&st.inflight.n, -1)
}

// arm_wait_timer arms, moves or drops the deadline of wait i, as
// arm_park_timer does a park's.
@[direct_array_access]
fn (mut st PlainState) arm_wait_timer(mut cs ConnState, fd int, i int, timeout_ms int) {
	if cs.streams[i].timer >= 0 {
		st.cancel_wait_timer(mut cs, i)
	}
	if timeout_ms < 0 || (timeout_ms == 0 && st.park_ns == 0) {
		return
	}
	st.push_timer(ParkTimer{
		at:   st.park_deadline(timeout_ms)
		fd:   fd
		kind: timer_wait
		wait: u16(i)
	})
}

@[direct_array_access]
fn (mut st PlainState) cancel_wait_timer(mut cs ConnState, i int) {
	t := cs.streams[i].timer
	cs.streams[i].timer = -1
	st.timer_remove(t)
}

// end_wait ends wait i of connection fd before its fd was ready: cancelled, or
// the connection closes. No app code runs here.
@[direct_array_access; noinline]
fn end_wait(mut r Reactor, epoll_fd int, fd int, mut cs ConnState, i int) {
	mut st := r.st
	ext_fd := cs.streams[i].fd
	j := r.wait_slot(ext_fd, fd, cs.streams[i].key, false)
	st.close_wait(mut cs, i)
	if j < 0 {
		return // an open wait always has its slot
	}
	if r.watches[ext_fd].persistent || r.watches[ext_fd].queue.len > 1 {
		r.watches[ext_fd].queue[j].dead = true
		return
	}
	st.note_cancelled(r.watches[ext_fd].queue[j], cs.conn_id, -1)
	unsafe {
		r.watches[ext_fd].queue.len = 0
	}
	r.reactor_clear(ext_fd)
	r.close_watch_fd(epoll_fd, ext_fd)
}

// end_waits ends every open wait of a connection that closes, or that is to
// close once its last bytes are out.
fn end_waits(mut r Reactor, epoll_fd int, fd int, mut cs ConnState) {
	for cs.streams.len > 0 {
		end_wait(mut r, epoll_fd, fd, mut cs, cs.streams.len - 1)
	}
}

// note_cancelled queues a wait's last call, .cancelled (notify_closed).
// stranded is a connection to close after it, -1 = none.
fn (mut st PlainState) note_cancelled(slot ParkSlot, conn_id u64, stranded int) {
	st.has_notes = true
	st.closed_q << ClosedNote{
		wake_fn:   slot.cont
		sub_state: slot.udata
		conn_id:   conn_id
		stranded:  stranded
		cancelled: true
	}
}

// strand_wait ends the wait of a slot whose file the app closed (retire_stale):
// nothing will come for it, dead or alive. Its connection is closed too, as
// a parked request's is, since the stream would never be answered; but not
// here: that connection's own code may be what runs.
@[direct_array_access]
fn (mut r Reactor) strand_wait(slot ParkSlot) {
	mut st := r.st
	if slot.dead {
		st.note_cancelled(slot, 0, -1)
		return
	}
	mut cs := st.conns[slot.client_fd]
	st.close_wait(mut cs, cs.wait_index(slot.udata))
	cs.stranded = true
	st.note_cancelled(slot, cs.conn_id, slot.client_fd)
}

// is_over reports whether the last call of connection cs's wait with this
// payload is queued: another wait with it would get a second one (#462). The
// connection's other waits go on until it closes: one that has read a part of
// its reply on a shared fd must be able to wait for the rest, or the wait
// behind it, maybe another connection's, gets that.
@[direct_array_access; noinline]
fn (st &PlainState) is_over(cs &ConnState, key voidptr) bool {
	for i in 0 .. st.closed_q.len {
		if st.closed_q[i].cancelled && st.closed_q[i].sub_state == key
			&& st.closed_q[i].conn_id == cs.conn_id {
			return true
		}
	}
	return false
}

// cancel_all_waits gives every wait of a worker that ends its last call, for
// persistent fds too: no reply will be read any more. The fds that were the
// waits' own are closed.
@[direct_array_access]
fn cancel_all_waits(mut r Reactor, epoll_fd int, mut st PlainState) {
	for ext_fd in 0 .. r.watches.len {
		if !r.watches[ext_fd].active {
			continue
		}
		mut kept := 0
		n := r.watches[ext_fd].queue.len
		for i in 0 .. n {
			slot := r.watches[ext_fd].queue[i]
			if !slot.stream {
				r.watches[ext_fd].queue[kept] = slot
				kept++
				continue
			}
			mut conn_id := u64(0)
			if !slot.dead {
				mut cs := st.conns[slot.client_fd]
				conn_id = cs.conn_id
				st.close_wait(mut cs, cs.wait_index(slot.udata))
			}
			st.note_cancelled(slot, conn_id, -1)
		}
		if kept == n {
			continue
		}
		unsafe {
			r.watches[ext_fd].queue.len = kept
		}
		if kept == 0 {
			r.reactor_clear(ext_fd)
			if !r.watches[ext_fd].persistent && n == 1 {
				r.close_watch_fd(epoll_fd, ext_fd)
			}
		}
	}
}

// register_beside is EventLoop.register in a wait's continuation. A plain
// watch parks its connection, which no wait can do: it arms nothing. The
// clientless ones (watch_fd_background) are not the connection's.
fn register_beside(mut w core.EventLoop, ext_fd int, interest core.WatchInterest, cont core.WakeFn, udata voidptr) {
	if w.client_fd >= 0 {
		w.last_watched = -1
		return
	}
	register_watch(mut w, ext_fd, interest, cont, udata)
}

// run_wait runs the wait at the head of ext_fd's queue, whose fd is ready (or
// failed: ready_err). False: nothing behind it can go on now, because it waits
// on for the rest of its reply, or because the number is another file's.
@[direct_array_access; noinline]
fn run_wait(mut r Reactor, epoll_fd int, ext_fd int, ready_err bool, limits core.Limits, active_conns &core.Counter, mut st PlainState, state voidptr) bool {
	slot := r.watches[ext_fd].queue[0]
	r.watches[ext_fd].queue.delete(0)
	r.reactor_clear_if_drained(ext_fd)
	if slot.dead {
		run_dead_wait(mut r, epoll_fd, ext_fd, slot, ready_err, state)
	} else {
		fd := slot.client_fd
		mut cs := st.conns[fd]
		st.close_wait(mut cs, cs.wait_index(slot.udata))
		call_wait(mut r, epoll_fd, ext_fd, slot, ready_err, run_ready, .ready, limits, active_conns, mut
			st, mut cs, state)
	}
	return !r.run_again && r.watches[ext_fd].added != r.batch
}

// orphan_hooks: a dead wait has no connection to subscribe, or to wake. The one
// on its client_fd by now is somebody else's.
const orphan_hooks = core.ConnHooks{
	watch: watch_stream
}

// run_dead_wait consumes the reply of a wait that nobody waits for any more,
// into the scratch buffer: its last call, unless it registers again for the
// rest of that reply.
fn run_dead_wait(mut r Reactor, epoll_fd int, ext_fd int, slot ParkSlot, ready_err bool, state voidptr) {
	unsafe {
		r.scratch.len = 0
	}
	mut el := core.EventLoop{
		client_fd:  slot.client_fd
		loop_fd:    epoll_fd
		reactor:    unsafe { voidptr(&r) }
		register:   register_beside
		conn_hooks: unsafe { &orphan_hooks }
		reason:     .orphaned
	}
	r.begin_run(run_orphan, ext_fd, slot.udata)
	core.set_queue_file_allowed(false) // no file from a continuation (on_watch_ready)
	call_wake(slot.cont, mut r.scratch, ext_fd, ready_err, slot.udata, state, mut el)
	core.set_queue_file_allowed(true)
	r.run = run_none
	if _ := core.take_queued_takeover() {
	}
}

@[inline]
fn (mut r Reactor) begin_run(run u8, ext_fd int, key voidptr) {
	r.run = run
	r.run_fd = ext_fd
	r.run_key = key
	r.run_again = false
}

// call_wait calls a live wait's continuation, for .ready or .timeout, and
// carries out what it returned. The wait is off its connection's list; what the
// continuation registers is on it again. The caller holds an in-flight count.
// The connection may be closed on return.
@[direct_array_access]
fn call_wait(mut r Reactor, epoll_fd int, ext_fd int, slot ParkSlot, ready_err bool, run u8, reason core.WakeReason, limits core.Limits, active_conns &core.Counter, mut st PlainState, mut cs ConnState, state voidptr) {
	fd := slot.client_fd
	mut el := conn_loop(mut r, epoll_fd, fd, cs.conn_id)
	el.register = register_beside
	el.reason = reason
	flush_waits := cs.write_deadline != 0 // for the socket to have room (park_write)
	r.begin_run(run, ext_fd, slot.udata)
	core.set_queue_file_allowed(false) // no file from a continuation (on_watch_ready)
	step := call_wake(slot.cont, mut cs.write_buf, ext_fd, ready_err, slot.udata, state, mut el)
	core.set_queue_file_allowed(true)
	r.run = run_none
	if _ := core.take_queued_takeover() {
		// taken over already, once
	}
	if unsafe { voidptr(st.conns[fd]) != voidptr(cs) } {
		// A clientless watch it made closed the connection, which was parked
		// too, on a closed file (see deliver_wake). What was appended must not
		// go out on the state's next connection.
		unsafe {
			cs.write_buf.len = 0
		}
		return
	}
	if step == .close {
		flush_then_close(epoll_fd, fd, limits, active_conns, mut st, mut cs)
		return
	}
	if cs.write_off >= cs.write_buf.len {
		return
	}
	if flush_waits {
		count_response(mut st, mut cs) // the parked flush sends it
	} else {
		if r.watches[ext_fd].active && r.watches[ext_fd].queue.len > 0 && !r.run_again {
			next := &r.watches[ext_fd].queue[0]
			if next.stream && !next.dead && next.client_fd == fd && reason == .ready
				&& next.events == slot.events
				&& r.watches[ext_fd].added != r.batch {
				// The next reply on this fd is for this connection too, and its
				// run comes now: one send for both.
				return
			}
		}
		if !flush_batch(epoll_fd, fd, limits, active_conns, mut st, mut cs) {
			return
		}
	}
	if pending_own(cs) > core.max_pending_write_bytes {
		close_conn(epoll_fd, fd, active_conns, mut st) // as drain_takeover
	}
}

// on_wait_timeout runs the continuation of a wait whose deadline passed, with
// .timeout. The fd of its own leaves the epoll set first, and is the
// continuation's (as on_park_timeout); on a persistent one its slot is a
// tombstone from here on, which the continuation may undo by waiting on.
@[direct_array_access; noinline]
fn on_wait_timeout(mut r Reactor, epoll_fd int, fd int, i int, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, state voidptr) {
	stdatomic.add_i64(&counter.n, 1)
	defer {
		stdatomic.add_i64(&counter.n, -1)
	}
	mut cs := st.conns[fd]
	ext_fd := cs.streams[i].fd
	j := r.wait_slot(ext_fd, fd, cs.streams[i].key, false)
	st.close_wait(mut cs, i)
	if j < 0 {
		return // an open wait always has its slot
	}
	slot := r.watches[ext_fd].queue[j]
	mut run := run_ready
	if r.watches[ext_fd].persistent || r.watches[ext_fd].queue.len > 1 {
		r.watches[ext_fd].queue[j].dead = true
		run = run_expired
	} else {
		unsafe {
			r.watches[ext_fd].queue.len = 0
		}
		r.reactor_clear(ext_fd)
		epoll.detach_fd_from_epoll(epoll_fd, ext_fd)
	}
	call_wait(mut r, epoll_fd, ext_fd, slot, false, run, .timeout, limits, active_conns, mut st, mut cs,
		state)
}
