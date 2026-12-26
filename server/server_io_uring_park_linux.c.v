module server

// What ends a park on the io_uring worker besides the watched fd: its deadline
// (watch_fd_deadline, Limits.park_timeout_ms, vanilla#200) and a client that
// leaves. The io_uring twin of backend_epoll's park_deadline_linux.c.v and
// client_left.
//
// Deadlines are a binary min-heap per worker (io_uring.Worker.timers), one
// entry per parked connection that has one, with its index in the connection
// (Connection.park_timer), and one per wake_after timer (Connection.wake_timer):
// arming and cancelling are O(log n), the earliest
// bounds the wait for completions, and a worker with none armed pays one
// length check per batch. They are not timers of the ring's: a timer per park
// would be two more requests to the kernel for each.
//
// A parked connection posts no recv (server_io_uring_async_linux.c.v), so no
// completion would say that its client left. A poll of its socket does, for the
// hangup alone (POLLRDHUP): one per connection, armed the first time it parks,
// which stays, past the client's FIN too, until the connection fails or is
// released (iou_arm_hangup; before Linux 5.19 it ends with its first report).
import io_uring
import core
import sync.stdatomic
import time

// iou_arm_park_timer is iou_park's slow path: arm conn's park deadline (or
// move it), timeout_ms from now (0 = Limits.park_timeout_ms; < 0 = none).
@[direct_array_access; noinline]
fn iou_arm_park_timer(mut w io_uring.Worker, mut conn io_uring.Connection, timeout_ms int) {
	ns := iou_park_ns(w, timeout_ms)
	if conn.park_timer >= 0 {
		iou_cancel_park_timer(mut w, mut conn)
	}
	if ns == 0 {
		return
	}
	t := io_uring.ParkTimer{
		at:   time.sys_mono_now() + ns
		conn: unsafe { &conn }
	}
	// Grows to the worker's high-water mark of parked requests, then reused
	// (len only shrinks): no allocation per park once warm.
	w.timers << t
	iou_timer_up(mut w, w.timers.len - 1, t)
}

// iou_park_ns is how long a wait may last that asked for timeout_ms, 0 = for good.
@[inline]
fn iou_park_ns(w &io_uring.Worker, timeout_ms int) u64 {
	return if timeout_ms > 0 {
		u64(timeout_ms) * 1_000_000
	} else if timeout_ms == 0 {
		w.park_ns
	} else {
		u64(0)
	}
}

// iou_cancel_park_timer drops conn's armed park deadline.
fn iou_cancel_park_timer(mut w io_uring.Worker, mut conn io_uring.Connection) {
	i := conn.park_timer
	conn.park_timer = -1
	iou_timer_remove(mut w, i)
}

// iou_timer_remove takes entry i out of the heap: the last entry fills the hole
// and moves up or down to its place.
@[direct_array_access]
fn iou_timer_remove(mut w io_uring.Worker, i int) {
	last := w.timers[w.timers.len - 1]
	unsafe {
		w.timers.len = w.timers.len - 1
	}
	if i >= w.timers.len {
		return // it was the last entry
	}
	if i > 0 && last.at < w.timers[(i - 1) / 2].at {
		iou_timer_up(mut w, i, last)
	} else {
		iou_timer_down(mut w, i, last)
	}
}

// iou_timer_up places t at slot start or above it (sift up).
@[direct_array_access]
fn iou_timer_up(mut w io_uring.Worker, start int, t io_uring.ParkTimer) {
	mut i := start
	for i > 0 {
		p := (i - 1) / 2
		if w.timers[p].at <= t.at {
			break
		}
		iou_timer_set(mut w, i, w.timers[p])
		i = p
	}
	iou_timer_set(mut w, i, t)
}

// iou_timer_down places t at slot start or below it (sift down).
@[direct_array_access]
fn iou_timer_down(mut w io_uring.Worker, start int, t io_uring.ParkTimer) {
	n := w.timers.len
	mut i := start
	for {
		mut c := 2 * i + 1
		if c >= n {
			break
		}
		if c + 1 < n && w.timers[c + 1].at < w.timers[c].at {
			c++
		}
		if w.timers[c].at >= t.at {
			break
		}
		iou_timer_set(mut w, i, w.timers[c])
		i = c
	}
	iou_timer_set(mut w, i, t)
}

// iou_timer_set stores t at slot i and tells its owner where it is: the one
// place that knows where an owner keeps its index. The connection of an armed park
// entry is parked, and that of a wake_after timer subscribed: iou_unpark and
// iou_queue_closed, which a release goes through too, take the entries out.
@[direct_array_access; inline]
fn iou_timer_set(mut w io_uring.Worker, i int, t io_uring.ParkTimer) {
	w.timers[i] = t
	mut conn := t.conn
	if t.wait >= 0 {
		conn.streams[t.wait].timer = i
	} else if t.wake {
		conn.wake_timer = i
	} else {
		conn.park_timer = i
	}
}

// iou_park_wait_ns is how long the worker may block before the earliest park
// deadline is due.
@[direct_array_access; inline]
fn iou_park_wait_ns(w &io_uring.Worker) u64 {
	now := time.sys_mono_now()
	at := w.timers[0].at
	return if at > now { at - now } else { u64(0) }
}

// iou_fire_timers acts on every deadline that had passed at `now`, earliest
// first: a park's, a stream's wait's, or a wake_after timer's. What they re-arm is due later, so
// the loop ends.
@[direct_array_access; noinline]
fn iou_fire_timers(mut env IouEnv, now u64, limits Limits, active_conns &core.Counter) {
	for env.worker.timers.len > 0 && env.worker.timers[0].at <= now
		&& stdatomic.load_i64(&env.life.stop.n) >= 0 {
		mut conn := env.worker.timers[0].conn
		wait := env.worker.timers[0].wait
		if wait >= 0 {
			iou_on_wait_timeout(mut env, mut *conn, wait, limits, active_conns)
			continue
		}
		if env.worker.timers[0].wake {
			iou_cancel_wake_timer(mut env.worker, mut *conn)
			iou_deliver_wake(mut env, mut *conn, .timeout, unsafe { nil }, limits, active_conns)
			continue
		}
		iou_on_park_timeout(mut env, mut *conn, limits, active_conns)
	}
}

// iou_on_park_timeout runs the continuation of conn's park, whose deadline
// passed, with the timeout reason (event_loop.timed_out()): the watched fd is
// not ready. epoll's on_park_timeout twin.
@[direct_array_access; noinline]
fn iou_on_park_timeout(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) {
	// Held across the continuation, as by handle_io_uring_poll.
	iou_inflight_add(env.worker, 1)
	defer {
		iou_inflight_add(env.worker, -1)
	}
	ext_fd := conn.awaiting_fd
	// The parked request: the fd's single watch, or this client's live slot in
	// its pipelined queue (not necessarily the head: each has its own deadline).
	mut cont := core.WakeFn(unsafe { nil })
	mut udata := voidptr(unsafe { nil })
	mut owned := false // a request-owned single watch on another fd than the client's
	if ext_fd >= 0 && ext_fd < env.watches.len && env.watches[ext_fd].active {
		if env.watches[ext_fd].queue.len == 0 {
			if env.watches[ext_fd].conn == &conn {
				cont = env.watches[ext_fd].cont
				udata = env.watches[ext_fd].udata
				owned = ext_fd != conn.fd && !env.watches[ext_fd].persistent
			}
		} else {
			for i in 0 .. env.watches[ext_fd].queue.len {
				if !env.watches[ext_fd].queue[i].dead && !env.watches[ext_fd].queue[i].stream
					&& env.watches[ext_fd].queue[i].conn == &conn {
					cont = env.watches[ext_fd].queue[i].cont
					udata = env.watches[ext_fd].queue[i].udata
					break
				}
			}
		}
	}
	iou_unpark(env.worker, mut conn)
	if cont == unsafe { nil } {
		// A park always has its watch, so this does not happen; if it did,
		// nothing could ever resume the request: close it.
		iou_cut(mut env, mut conn, limits, active_conns)
		return
	}
	if owned {
		// A request-owned watch goes, with its poll, BEFORE the continuation
		// runs (#337): the fd is the continuation's, which may close it, keep
		// it, or watch it again (a new watch, as for any fd).
		env.iou_drop_watch(ext_fd)
	}
	pooled := !owned && ext_fd != conn.fd
	file := if pooled { iou_file_id(ext_fd) } else { IouFileId{} }
	if pooled && conn.takeover != unsafe { nil } && env.watches[ext_fd].active
		&& env.watches[ext_fd].file.ino == 0 {
		// The continuation may close it and make a wait on the file that takes its
		// number: that one is told apart (iou_is_stale). If the app closed it
		// before, every file is another.
		env.watches[ext_fd].file = if file.ino == 0 { IouFileId{ ino: max_u64 } } else { file }
	}
	env.cur_conn = unsafe { &conn }
	mut event_loop := iou_event_loop(mut env, conn.fd, conn.conn_id)
	event_loop.reason = .timeout
	step := call_wake(cont, mut conn.response_buffer, ext_fd, false, udata, env.state, mut
		event_loop)
	if core.takeover_pending() {
		iou_take_takeover(mut conn, step)
	}
	// Any other watch stays in place while the continuation runs, so a re-arm
	// of the same fd updates it there. One it stops waiting on ends as any
	// that its request leaves: a tombstone consumes the reply still due on a
	// caller-owned fd, and the client's own socket is only not watched any more.
	if pooled && (step != .suspend || event_loop.last_watched != ext_fd)
		&& env.watches[ext_fd].active && env.iou_waits(ext_fd, env.cur_conn)
		&& iou_file_id(ext_fd) != file {
		// The continuation closed it, maybe for a new connection that got the
		// number: no reply is due there (#342).
		env.iou_retire(ext_fd)
	} else if !owned && (step != .suspend || event_loop.last_watched != ext_fd) {
		env.iou_detach_rejected_watch(ext_fd, env.cur_conn)
	}
	if step != .suspend && event_loop.last_watched >= 0
		&& (owned || event_loop.last_watched != ext_fd) {
		env.iou_detach_rejected_watch(event_loop.last_watched, env.cur_conn)
	}
	iou_resume_step(mut env, mut conn, step, event_loop.last_watched, event_loop.timeout_ms,
		limits, active_conns)
}

// IouFileId tells whether a number still names the same file: a socket's inode
// is its own. (Every eventfd or timerfd has the same one.)
struct IouFileId {
	dev u64
	ino u64
}

// iou_file_id is the zero IouFileId for a number that is not open.
fn iou_file_id(fd int) IouFileId {
	mut st := C.stat{}
	if unsafe { C.fstat(fd, &st) } != 0 {
		return IouFileId{}
	}
	return IouFileId{
		dev: u64(st.st_dev)
		ino: u64(st.st_ino)
	}
}

// iou_arm_hangup arms the poll that tells when the client of a parked
// connection leaves. Out of line: once per connection that parks, and again for
// each park after the client's FIN, which a new poll reports at once. If the SQ
// stays full there is none, and the next park tries again.
//
// The new one has the user_data of the one it replaces, which may still be on
// its way out when both are cancelled: the kernel finds the newer first.
@[noinline]
fn iou_arm_hangup(worker &io_uring.Worker, mut conn io_uring.Connection) {
	if conn.hangup_armed {
		iou_disarm_hangup(worker, mut conn)
	}
	conn.hangup_armed = io_uring.prepare_hangup_poll(worker, &conn, worker.use_multishot)
}

// iou_disarm_hangup removes that poll from a connection about to be released:
// an armed poll holds the socket, so the close would send no FIN
// (io_uring.prepare_poll_remove).
@[noinline]
fn iou_disarm_hangup(worker &io_uring.Worker, mut conn io_uring.Connection) {
	conn.hangup_armed = false
	io_uring.prepare_hangup_remove(worker, &conn)
}

// handle_io_uring_hangup runs when the poll of iou_arm_hangup completes: the
// client closed its connection or its half, or the connection failed. The rule
// is epoll's (fin_while_parked, #429), about the client's bytes alone:
//   • nothing came behind the parked request: the client left, or will send
//     nothing more, and the two look the same from here. The request is dropped;
//   • something did, in read_buf or still in the socket: the client pipelined,
//     then closed its half. The park goes on, what it sent is answered in
//     order, and the recv behind it meets the FIN. The request that parks last
//     then has nothing behind it: the next park arms the poll again, which
//     completes at once. The poll lasts meanwhile, for a connection that fails
//     after all (on a kernel before 5.19 that goes unnoticed until the resume).
//
// A request parked on the client's own socket is not dropped: it waits for room
// to go on answering, and the client may still be reading. If it is not, the
// socket fails, and that watch reports it.
//
// A taken-over connection is closed whatever came before the FIN
// (core.ConnHandler): its protocol has a goodbye of its own.
//
// A connection that is not parked needs none of this: its recv or its send
// reports the same.
@[noinline]
fn handle_io_uring_hangup(cqe &io_uring.Cqe, mut env IouEnv, limits Limits, active_conns &core.Counter) {
	mut conn := io_uring.hangup_connection(env.worker, cqe.user_data)
	if unsafe { conn == nil } {
		return // released since
	}
	if cqe.res == -C.ECANCELED {
		return // iou_arm_hangup replaced it
	}
	conn.hangup_armed = cqe.flags & io_uring.ioring_cqe_f_more != 0
	conn.fin = true
	if conn.awaiting_fd < 0 || cqe.res < 0 || conn.awaiting_fd == conn.fd {
		return
	}
	failed := u32(cqe.res) & (io_uring.pollerr | io_uring.pollhup) != 0
	if !failed && conn.takeover == unsafe { nil } {
		if conn.read_buf.len > 0 {
			return
		}
		mut probe := [1]u8{}
		if C.vanilla_recv(conn.fd, &probe[0], 1, C.MSG_PEEK | C.MSG_DONTWAIT) != 0 {
			return
		}
	}
	iou_client_left(mut env, mut *conn, failed, limits, active_conns)
}

// iou_client_left ends the connection of a client that left while it was
// parked: its watch is torn down (a request-owned fd closed, a caller-owned
// one's reply drained by a tombstone) and the continuation does not run. What
// the connection already owes goes out first, unless it failed: the client may
// have closed only its half, and still read (RFC 9112 §9.6).
fn iou_client_left(mut env IouEnv, mut conn io_uring.Connection, failed bool, limits Limits, active_conns &core.Counter) {
	if failed {
		iou_cut(mut env, mut conn, limits, active_conns)
		return
	}
	iou_inflight_add(env.worker, 1) // until what it owes is counted by its send
	ext_fd := conn.awaiting_fd
	iou_unpark(env.worker, mut conn)
	env.iou_detach_rejected_watch(ext_fd, unsafe { &conn })
	conn.close_after_send = true
	iou_finish_resume(mut env, mut conn, limits, active_conns)
	iou_inflight_add(env.worker, -1)
}
