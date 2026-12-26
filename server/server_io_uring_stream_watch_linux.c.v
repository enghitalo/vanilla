module server

// Waits that do not park their connection, on the io_uring worker
// (core/stream_watch.v has the contract; vanilla#141): the twin of
// backend_epoll's stream_watch_linux.c.v.
//
// A wait is in two places while it is open: a slot in the queue of its fd's
// IouWatchEntry (IouParkSlot.stream: always the queue, also when it is alone),
// and an entry in its connection's list (Connection.streams). Whatever ends it
// takes the entry off the list; what becomes of the slot depends on the fd:
//   - its run takes the slot off before the continuation is called, and a
//     registration during the run puts it back at the head;
//   - cancelled, or its connection closed: the slot of a wait alone on a fd of
//     its own goes, with the poll and the fd, and .cancelled is queued. On a
//     persistent fd, or with others in the queue, it stays as a tombstone (dead),
//     which keeps the replies in step; its run is the last call.
// A live slot's connection is therefore open. A dead one's may serve another
// client by now, and is never looked at.
//
// The queue has one poll at a time, as for parked requests (iou_queue_poll). One
// that is armed while a continuation runs reports what is there already, so
// nothing is lost when the run stops at a fd that has just been watched anew.
//
// Slots of parked requests, of this connection or another, may be in the same
// queue: a database pool serves both. The code that looks for a parked
// request's slot by its connection skips the stream slots (iou_reactor_watch,
// iou_waits, iou_heads, iou_detach_rejected_watch, iou_on_park_timeout).
import core
import io_uring
import time

// iou_max_stream_waits is how many waits one connection may have open: the epoll
// worker's bound.
const iou_max_stream_waits = 1 << 16

// What a registration may do with the payload whose continuation runs now
// (IouEnv.run).
const iou_run_none = u8(0) // no wait's continuation runs
const iou_run_ready = u8(1) // it has no slot: a new one, which on the same fd goes back to the head
const iou_run_expired = u8(2) // .timeout, and its slot is a tombstone already, which on the same fd is live again
const iou_run_orphan = u8(3) // a tombstone's: only the same wait can be registered, as a tombstone

// iou_watch_stream is core.EventLoop.watch_fd_stream on this worker and, with a
// nil continuation, cancel_stream (core.ConnHooks).
@[direct_array_access]
fn iou_watch_stream(mut el core.EventLoop, ext_fd int, interest core.WatchInterest, cont core.WakeFn, key voidptr, opts core.StreamWatch) bool {
	mut env := unsafe { &IouEnv(el.reactor) }
	if cont == unsafe { nil } {
		if env.run == iou_run_orphan {
			return false
		}
		mut conn := iou_caller(mut el)
		if unsafe { conn != nil } {
			i := iou_wait_index(conn, key)
			if i >= 0 {
				env.iou_end_wait(mut *conn, i)
			}
		}
		return false
	}
	if ext_fd < 0 || ext_fd == el.client_fd {
		return false
	}
	own := env.run != iou_run_none && key == env.run_key
	if env.run == iou_run_orphan && (!own || ext_fd != env.run_fd) {
		return false
	}
	// Which file the number names tells a wait that goes on from one on a file
	// that the app closed since (#342): epoll_ctl says it on epoll.
	file := iou_file_id(ext_fd)
	if file.ino == 0 {
		return false // not open
	}
	mask := (if interest == .writable { io_uring.pollout } else { io_uring.pollin }) | io_uring.pollerr | io_uring.pollhup
	if env.run == iou_run_orphan {
		if env.run_again {
			env.watches[ext_fd].queue[0].cont = cont // twice in one run: still one wait
		} else {
			env.iou_queue_wait(ext_fd, IouParkSlot{
				client_fd: el.client_fd
				cont:      cont
				udata:     key
				stream:    true
				dead:      true
			}, file, true, true)
		}
		env.iou_queue_poll(ext_fd, mask)
		return true
	}
	mut conn := iou_caller(mut el)
	if unsafe { conn == nil } || conn.takeover == unsafe { nil } || conn.close_after_send
		|| (conn.stranded && env.iou_is_over(conn, key)) {
		return false
	}
	i := iou_wait_index(conn, key)
	if i >= 0 || (own && env.run == iou_run_expired) {
		// It has its slot, live or a tombstone: this updates it, in place. Not
		// on another fd: a tombstone's payload is owed the reply of this one. Nor
		// if the app closed the fd under it.
		at := if i >= 0 { conn.streams[i].fd } else { env.run_fd }
		j := env.iou_wait_slot(at, conn, key, i < 0)
		if at != ext_fd || j < 0 || env.watches[ext_fd].file != file {
			return false
		}
		env.watches[ext_fd].queue[j].cont = cont
		env.watches[ext_fd].queue[j].dead = false
		if opts.persistent {
			env.watches[ext_fd].persistent = true
		}
		if i >= 0 {
			iou_arm_wait_timer(mut env.worker, mut *conn, i, opts.timeout_ms)
		} else {
			env.iou_open_wait(mut *conn, ext_fd, key, opts.timeout_ms)
		}
		env.iou_queue_poll(ext_fd, mask)
		return true
	}
	if conn.streams.len >= iou_max_stream_waits {
		return false
	}
	again := own && ext_fd == env.run_fd
	if ext_fd < env.watches.len && env.watches[ext_fd].active {
		if env.iou_is_stale(ext_fd, file) {
			env.iou_retire(ext_fd)
			if conn.awaiting_fd == ext_fd {
				return false // this very connection was parked on the closed file
			}
		} else if !opts.persistent || !env.watches[ext_fd].persistent {
			return false // one wait's own fd, and another's: whose would it be to close?
		}
	}
	env.iou_queue_wait(ext_fd, IouParkSlot{
		conn:      conn
		client_fd: conn.fd
		conn_id:   conn.conn_id
		cont:      cont
		udata:     key
		stream:    true
	}, file, opts.persistent, again)
	env.iou_open_wait(mut *conn, ext_fd, key, opts.timeout_ms)
	env.iou_queue_poll(ext_fd, mask)
	return true
}

// iou_is_over reports whether the last call of conn's wait with this payload is
// queued: another wait with it would get a second one. The connection's other
// waits go on until it closes: one that has read a part of its reply on a shared
// fd must be able to wait for the rest, or the wait behind it gets that (#462).
@[direct_array_access; noinline]
fn (env &IouEnv) iou_is_over(conn &io_uring.Connection, key voidptr) bool {
	for i in 0 .. env.worker.closed_q.len {
		note := &env.worker.closed_q[i]
		if note.cancelled && note.sub_state == key && note.conn_id == conn.conn_id {
			return true
		}
	}
	return false
}

// iou_is_stale reports whether ext_fd's slot, which is active, is for a file that
// the app closed under the watch, and `file` is another that got the number. Told
// only once a stream's wait was there (IouWatchEntry.file), and not for an
// eventfd or timerfd that takes the number of another (IouFileId).
@[direct_array_access; inline]
fn (env &IouEnv) iou_is_stale(ext_fd int, file IouFileId) bool {
	return env.watches[ext_fd].file.ino != 0 && env.watches[ext_fd].file != file
}

// iou_queue_wait puts a wait's slot in ext_fd's queue: at its tail, or at its
// head when it had that place before its run.
@[direct_array_access]
fn (mut env IouEnv) iou_queue_wait(ext_fd int, slot IouParkSlot, file IouFileId, persistent bool, at_head bool) {
	if ext_fd >= env.watches.len {
		env.iou_grow_watches(ext_fd)
	}
	if !env.watches[ext_fd].active {
		env.iou_activate(ext_fd)
		env.watches[ext_fd].file = file
		env.watches[ext_fd].persistent = false
		unsafe {
			env.watches[ext_fd].queue.len = 0
		}
		env.run_fresh = env.run_fresh || ext_fd == env.run_fd
	} else {
		if env.watches[ext_fd].queue.len == 0 {
			env.iou_promote(ext_fd, false) // one parked request alone
		}
		env.watches[ext_fd].file = file // not known yet, if a parked request made the slot
	}
	if persistent {
		env.watches[ext_fd].persistent = true
	}
	env.watches[ext_fd].queue << slot
	n := env.watches[ext_fd].queue.len
	if at_head {
		env.run_again = true
		if n > 1 {
			// Not array.insert: V copies its argument to the heap, at every call.
			unsafe {
				q := &env.watches[ext_fd].queue[0]
				C.vanilla_memmove(&q[1], q, u64(n - 1) * u64(sizeof(IouParkSlot)))
				q[0] = slot
			}
		}
	}
}

// iou_wait_slot finds a wait's slot in ext_fd's queue, live or dead. -1: it has
// none. From the tail: a stream that is reset is mostly a new one, and its
// slot is then behind all the replies still due to nobody.
@[direct_array_access]
fn (env &IouEnv) iou_wait_slot(ext_fd int, conn &io_uring.Connection, key voidptr, dead bool) int {
	if ext_fd < env.watches.len && env.watches[ext_fd].active {
		for i := env.watches[ext_fd].queue.len - 1; i >= 0; i-- {
			s := &env.watches[ext_fd].queue[i]
			if s.stream && s.dead == dead && s.conn == conn && s.udata == key {
				return i
			}
		}
	}
	return -1
}

// iou_wait_index finds a wait in its connection's list by its payload. -1: none
// is open.
@[direct_array_access]
fn iou_wait_index(conn &io_uring.Connection, key voidptr) int {
	for i in 0 .. conn.streams.len {
		if conn.streams[i].key == key {
			return i
		}
	}
	return -1
}

// iou_open_wait lists a new wait on its connection. It is in flight from here on
// (Server.shutdown).
fn (mut env IouEnv) iou_open_wait(mut conn io_uring.Connection, ext_fd int, key voidptr, timeout_ms int) {
	if conn.streams.cap == 0 {
		conn.streams = []io_uring.StreamWait{cap: 8}
		// Nothing slices it: it frees what it outgrows, also under -gc none.
		unsafe { conn.streams.flags.set(.noslices) }
	}
	env.pushing = true // for the last calls (iou_push_turn)
	conn.streams << io_uring.StreamWait{
		fd:  ext_fd
		key: key
	}
	iou_inflight_add(env.worker, 1)
	iou_arm_wait_timer(mut env.worker, mut conn, conn.streams.len - 1, timeout_ms)
}

// iou_close_wait takes wait i off its connection's list, with its deadline. The
// last one takes its place.
@[direct_array_access]
fn iou_close_wait(mut w io_uring.Worker, mut conn io_uring.Connection, i int) {
	if conn.streams[i].timer >= 0 {
		iou_cancel_wait_timer(mut w, mut conn, i)
	}
	last := conn.streams.len - 1
	if i != last {
		conn.streams[i] = conn.streams[last]
		if conn.streams[i].timer >= 0 {
			w.timers[conn.streams[i].timer].wait = i32(i)
		}
	}
	unsafe {
		conn.streams.len = last
	}
	iou_inflight_add(w, -1)
}

// iou_arm_wait_timer arms, moves or drops the deadline of wait i, as
// iou_arm_park_timer does a park's.
@[direct_array_access]
fn iou_arm_wait_timer(mut w io_uring.Worker, mut conn io_uring.Connection, i int, timeout_ms int) {
	if conn.streams[i].timer >= 0 {
		iou_cancel_wait_timer(mut w, mut conn, i)
	}
	ns := iou_park_ns(w, timeout_ms)
	if ns == 0 {
		return
	}
	t := io_uring.ParkTimer{
		at:   time.sys_mono_now() + ns
		conn: unsafe { &conn }
		wait: i32(i)
	}
	w.timers << t
	iou_timer_up(mut w, w.timers.len - 1, t)
}

@[direct_array_access]
fn iou_cancel_wait_timer(mut w io_uring.Worker, mut conn io_uring.Connection, i int) {
	t := conn.streams[i].timer
	conn.streams[i].timer = -1
	iou_timer_remove(mut w, t)
}

// iou_end_wait ends wait i of conn before its fd was ready: cancelled, or the
// connection closes. No app code runs here.
@[direct_array_access; noinline]
fn (mut env IouEnv) iou_end_wait(mut conn io_uring.Connection, i int) {
	ext_fd := conn.streams[i].fd
	j := env.iou_wait_slot(ext_fd, unsafe { &conn }, conn.streams[i].key, false)
	iou_close_wait(mut env.worker, mut conn, i)
	if j < 0 {
		return // an open wait always has its slot
	}
	if env.watches[ext_fd].persistent || env.watches[ext_fd].queue.len > 1 {
		env.watches[ext_fd].queue[j].dead = true
		return
	}
	env.iou_note_cancelled(env.watches[ext_fd].queue[j], conn.conn_id, false)
	unsafe {
		env.watches[ext_fd].queue.len = 0
	}
	env.iou_drop_watch(ext_fd)
	C.close(ext_fd)
}

// iou_end_waits ends every open wait of a connection that closes, or that is to
// close once its last bytes are out.
@[noinline]
fn (mut env IouEnv) iou_end_waits(mut conn io_uring.Connection) {
	for conn.streams.len > 0 {
		env.iou_end_wait(mut conn, conn.streams.len - 1)
	}
}

// iou_note_cancelled queues a wait's last call, .cancelled (iou_notify_closed).
// stranded: its connection is closed after it.
fn (mut env IouEnv) iou_note_cancelled(slot IouParkSlot, conn_id u64, stranded bool) {
	env.worker.closed_q << io_uring.ClosedNote{
		wake_fn:   slot.cont
		sub_state: slot.udata
		conn_id:   conn_id
		cancelled: true
		stranded:  if stranded { slot.conn } else { unsafe { nil } }
	}
}

// iou_strand_wait ends the wait of a slot whose file the app closed
// (iou_retire): nothing will come for it, dead or alive. Its connection is
// closed too, as a parked request's is, since the stream would never be
// answered; but not here: that connection's own code may be what runs.
fn (mut env IouEnv) iou_strand_wait(slot IouParkSlot) {
	if slot.dead {
		env.iou_note_cancelled(slot, 0, false)
		return
	}
	mut conn := slot.conn
	iou_close_wait(mut env.worker, mut *conn, iou_wait_index(conn, slot.udata))
	conn.stranded = true // see iou_is_over
	env.iou_note_cancelled(slot, slot.conn_id, true)
}

// iou_cancel_all_waits gives every wait of a worker that ends its last call, for
// persistent fds too: no reply will be read any more. The fds that were the
// waits' own are closed. The ring is empty by now.
@[direct_array_access]
fn (mut env IouEnv) iou_cancel_all_waits() {
	for ext_fd in 0 .. env.watches.len {
		if !env.watches[ext_fd].active {
			continue
		}
		mut kept := 0
		n := env.watches[ext_fd].queue.len
		for i in 0 .. n {
			slot := env.watches[ext_fd].queue[i]
			if !slot.stream {
				env.watches[ext_fd].queue[kept] = slot
				kept++
				continue
			}
			mut conn_id := u64(0)
			if !slot.dead {
				mut conn := slot.conn
				conn_id = slot.conn_id
				iou_close_wait(mut env.worker, mut *conn, iou_wait_index(conn, slot.udata))
			}
			env.iou_note_cancelled(slot, conn_id, false)
		}
		if kept == n {
			continue
		}
		unsafe {
			env.watches[ext_fd].queue.len = kept
		}
		if kept == 0 {
			env.watches[ext_fd].active = false
			if !env.watches[ext_fd].persistent && iou_file_id(ext_fd) == env.watches[ext_fd].file {
				C.close(ext_fd)
			}
		}
	}
}

// iou_register_beside is EventLoop.register in a wait's continuation. A plain
// watch parks its connection, which no wait can do: it arms nothing. The
// clientless ones (watch_fd_background) are not the connection's.
fn iou_register_beside(mut w core.EventLoop, ext_fd int, interest core.WatchInterest, cont core.WakeFn, udata voidptr) {
	if w.client_fd >= 0 {
		w.last_watched = -1
		return
	}
	mut env := unsafe { &IouEnv(w.reactor) }
	env.run_fresh = env.run_fresh || ext_fd == env.run_fd
	iou_register_watch(mut w, ext_fd, interest, cont, udata)
}

// iou_run_wait runs the wait at the head of ext_fd's queue, whose fd is ready (or
// failed: ready_err). False: nothing behind it can go on now, because it waits on
// for the rest of its reply, or because the fd was watched anew, maybe under
// another file's number.
@[direct_array_access; noinline]
fn iou_run_wait(mut env IouEnv, ext_fd int, ready_err bool, limits Limits, active_conns &core.Counter) bool {
	slot := env.watches[ext_fd].queue[0]
	env.watches[ext_fd].queue.delete(0)
	env.iou_reactor_clear_if_drained(ext_fd)
	// In flight until what it owes is counted by its send, or by its next wait.
	iou_inflight_add(env.worker, 1)
	defer {
		iou_inflight_add(env.worker, -1)
	}
	if slot.dead {
		iou_run_dead_wait(mut env, ext_fd, slot, ready_err)
	} else {
		mut conn := slot.conn
		iou_close_wait(mut env.worker, mut *conn, iou_wait_index(conn, slot.udata))
		iou_call_wait(mut env, ext_fd, slot, ready_err, iou_run_ready, .ready, limits, active_conns)
	}
	return !env.run_again && !env.run_fresh
}

// iou_orphan_hooks: a dead wait has no connection to subscribe, or to wake.
const iou_orphan_hooks = core.ConnHooks{
	watch: iou_watch_stream
}

// iou_run_dead_wait consumes the reply of a wait that nobody waits for any more,
// into the scratch buffer: its last call, unless it registers again for the rest
// of that reply.
fn iou_run_dead_wait(mut env IouEnv, ext_fd int, slot IouParkSlot, ready_err bool) {
	unsafe {
		env.scratch.len = 0
	}
	mut el := core.EventLoop{
		client_fd:  slot.client_fd
		loop_fd:    -1
		reactor:    unsafe { voidptr(&env) }
		register:   iou_register_beside
		conn_hooks: unsafe { &iou_orphan_hooks }
		reason:     .orphaned
	}
	env.iou_begin_run(iou_run_orphan, ext_fd, slot.udata)
	core.set_queue_buf_allowed(false)
	call_wake(slot.cont, mut env.scratch, ext_fd, ready_err, slot.udata, env.state, mut el)
	iou_drop_takeover()
	env.run = iou_run_none
}

@[inline]
fn (mut env IouEnv) iou_begin_run(run u8, ext_fd int, key voidptr) {
	env.run = run
	env.run_fd = ext_fd
	env.run_key = key
	env.run_again = false
	env.run_fresh = false
}

// iou_call_wait calls a live wait's continuation, for .ready or .timeout, and
// carries out what it returned. The wait is off its connection's list; what the
// continuation registers is on it again. The caller holds an in-flight count.
// The connection may be closed on return.
@[direct_array_access]
fn iou_call_wait(mut env IouEnv, ext_fd int, slot IouParkSlot, ready_err bool, run u8, reason core.WakeReason, limits Limits, active_conns &core.Counter) {
	mut conn := slot.conn
	env.cur_conn = conn
	mut el := iou_event_loop(mut env, conn.fd, conn.conn_id)
	el.register = iou_register_beside
	el.reason = reason
	before := conn.response_buffer.len
	env.iou_begin_run(run, ext_fd, slot.udata)
	core.set_queue_buf_allowed(false)
	step := call_wake(slot.cont, mut conn.response_buffer, ext_fd, ready_err, slot.udata, env.state, mut
		el)
	iou_drop_takeover()
	env.run = iou_run_none
	if conn.response_buffer.len > before {
		conn.resp_len = conn.response_buffer.len
	}
	if step == .close {
		iou_close_taken(mut env, mut *conn, limits, active_conns)
		return
	}
	if conn.response_buffer.len == 0 {
		return
	}
	if reason == .ready && env.watches[ext_fd].active && env.watches[ext_fd].queue.len > 0
		&& !env.run_again && !env.run_fresh {
		next := &env.watches[ext_fd].queue[0]
		if next.stream && !next.dead && next.conn == conn {
			return // its run comes now, and one send takes both
		}
	}
	iou_send_parked(mut env, mut *conn, limits, active_conns)
}

// iou_on_wait_timeout runs the continuation of wait i of conn, whose deadline
// passed, with .timeout. A fd of its own loses its poll first, and is the
// continuation's (as iou_on_park_timeout); on a persistent one its slot is a
// tombstone from here on, which the continuation may undo by waiting on.
@[direct_array_access; noinline]
fn iou_on_wait_timeout(mut env IouEnv, mut conn io_uring.Connection, i int, limits Limits, active_conns &core.Counter) {
	iou_inflight_add(env.worker, 1)
	defer {
		iou_inflight_add(env.worker, -1)
	}
	ext_fd := conn.streams[i].fd
	j := env.iou_wait_slot(ext_fd, unsafe { &conn }, conn.streams[i].key, false)
	iou_close_wait(mut env.worker, mut conn, i)
	if j < 0 {
		return // an open wait always has its slot
	}
	slot := env.watches[ext_fd].queue[j]
	mut run := iou_run_ready
	if env.watches[ext_fd].persistent || env.watches[ext_fd].queue.len > 1 {
		env.watches[ext_fd].queue[j].dead = true
		run = iou_run_expired
	} else {
		unsafe {
			env.watches[ext_fd].queue.len = 0
		}
		env.iou_drop_watch(ext_fd)
	}
	iou_call_wait(mut env, ext_fd, slot, false, run, .timeout, limits, active_conns)
	if run == iou_run_expired && env.watches[ext_fd].active
		&& env.iou_is_stale(ext_fd, iou_file_id(ext_fd)) {
		// The continuation closed the fd, and gave the reply up with it. The poll
		// would keep the file open, and run the tombstone for the number's next one.
		env.iou_retire(ext_fd)
	}
}
