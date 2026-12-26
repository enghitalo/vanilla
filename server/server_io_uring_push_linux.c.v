module server

// Subscriptions on the io_uring worker (core.EventLoop.subscribe, vanilla#230):
// the twin of backend_epoll's push_linux.c.v. A taken-over connection registers
// a wake fn, which this worker calls between client bursts for a post from any
// thread, its wake_after timer, the server's shutdown, and, last, its close.
//
// Posts come through the epoll worker's Mailbox: its eventfd is polled in the
// ring (op_mailbox), and the worker looks at its ring of messages before every
// wait (iou_push_turn). Timers share the heap of the park deadlines
// (server_io_uring_park_linux.c.v).
//
// A ConnHandle carries the connection's id and where it is in the pool, both in
// `epoch` (iou_handle_epoch), so a post for a connection that is gone is dropped
// here and counted, never delivered to the one that has its place.
import core
import io_uring
import poll
import server.backend_epoll
import sync.stdatomic
import time

// iou_push_default_watermark bounds what a pushed connection may have pending
// (ServerConfig.push_watermark_bytes, 0 = this), as on epoll.
const iou_push_default_watermark = 1024 * 1024

// The place of a connection in the pool takes the low bits of a handle's epoch
// (io_uring.max_conn_per_worker is 2^15), its id the rest.
const iou_epoch_shift = 15

const iou_conn_hooks = core.ConnHooks{
	subscribe:  iou_subscribe
	wake_after: iou_wake_after
	on_flush:   iou_wake_on_flush
	watch:      iou_watch_stream
}

@[inline]
fn iou_handle_epoch(w &io_uring.Worker, conn &io_uring.Connection) u64 {
	place := int(u64(conn) - u64(w.conns.data)) / int(sizeof(io_uring.Connection))
	return (conn.conn_id - iou_conn_id_space) << iou_epoch_shift | u64(place)
}

// iou_handle_conn is the connection a handle was taken for, nil once it is gone.
@[direct_array_access]
fn iou_handle_conn(w &io_uring.Worker, epoch u64) &io_uring.Connection {
	conn := unsafe { &w.conns[int(epoch & (u64(1) << iou_epoch_shift - 1))] }
	if unsafe { conn.owner == nil }
		|| conn.conn_id != iou_conn_id_space + epoch >> iou_epoch_shift {
		return unsafe { nil }
	}
	return conn
}

// iou_init_push sets up the worker's side of subscriptions. With posts on, its
// mailbox is opened now; with posts off its first subscription does it, so that
// Server.shutdown() can reach it.
fn (mut env IouEnv) iou_init_push(worker_id int) {
	if worker_id < env.life.server.mailboxes.len {
		env.mbox = unsafe { &backend_epoll.Mailbox(env.life.server.mailboxes[worker_id]) }
	}
	asked := env.life.server.push_watermark
	env.push_watermark = if asked <= 0 {
		iou_push_default_watermark
	} else if asked < core.max_pending_write_bytes {
		asked
	} else {
		core.max_pending_write_bytes
	}
	if unsafe { env.mbox != nil } && env.mbox.has_ring() {
		env.posts = true
		env.iou_open_mailbox()
	}
}

// iou_open_mailbox polls the mailbox from now on, and has the loop look at it.
@[noinline]
fn (mut env IouEnv) iou_open_mailbox() {
	env.pushing = true
	if unsafe { env.mbox == nil } {
		return
	}
	env.mbox_fd = env.mbox.open()
	if env.mbox_fd < 0 {
		return // no .shutdown here; the next subscription tries again
	}
	if env.mbox_fd < env.watches.len && env.watches[env.mbox_fd].active {
		env.iou_retire(env.mbox_fd) // the app closed the file it watched there (#342)
	}
	env.iou_poll_mailbox()
}

fn (mut env IouEnv) iou_poll_mailbox() {
	ring := &env.worker.ring
	if !io_uring.prepare_mailbox_poll(ring, env.mbox_fd) {
		io_uring.submit(ring)
		io_uring.prepare_mailbox_poll(ring, env.mbox_fd)
	}
}

// iou_caller is the connection that a call to the EventLoop of its handler,
// ConnHandler, continuation or wake fn is for, nil without one.
fn iou_caller(mut el core.EventLoop) &io_uring.Connection {
	mut env := unsafe { &IouEnv(el.reactor) }
	conn := env.cur_conn
	if el.client_fd < 0 || unsafe { conn == nil } || unsafe { conn.owner == nil }
		|| conn.conn_id != el.conn_id {
		return unsafe { nil }
	}
	return conn
}

// iou_subscribe is core.EventLoop.subscribe on this worker (core.ConnHooks).
fn iou_subscribe(mut el core.EventLoop, wake_fn core.WakeFn, sub_state voidptr) core.ConnHandle {
	mut env := unsafe { &IouEnv(el.reactor) }
	mut conn := iou_caller(mut el)
	// Only a taken-over connection, or one whose handler has just queued its
	// takeover: an HTTP/1.1 connection's byte stream belongs to its responses.
	if unsafe { conn == nil } || (conn.takeover == unsafe { nil } && !core.takeover_pending()) {
		return core.ConnHandle{}
	}
	if !env.pushing || (env.mbox_fd < 0 && unsafe { env.mbox != nil }) {
		env.iou_open_mailbox()
	}
	epoch := iou_handle_epoch(env.worker, conn)
	if env.shutdown_seen && conn.wake_fn == unsafe { nil } {
		// This worker has delivered .shutdown already (a keep-alive connection
		// upgrading during the drain): the new subscription gets it too, once
		// its takeover is in, at the mailbox's next wake.
		env.late_shutdown << epoch
		env.mbox.wake()
	}
	conn.wake_fn = wake_fn
	conn.sub_state = sub_state
	return core.ConnHandle{
		post:  if env.posts { backend_epoll.mailbox_post } else { unsafe { nil } }
		mbox:  voidptr(env.mbox)
		fd:    conn.fd
		epoch: epoch
	}
}

// iou_wake_after is core.EventLoop.wake_after on this worker.
fn iou_wake_after(mut el core.EventLoop, ms int) bool {
	mut env := unsafe { &IouEnv(el.reactor) }
	mut conn := iou_caller(mut el)
	if unsafe { conn == nil } || conn.wake_fn == unsafe { nil } {
		return false
	}
	if conn.wake_timer >= 0 {
		iou_cancel_wake_timer(mut env.worker, mut *conn)
	}
	if ms > 0 {
		t := io_uring.ParkTimer{
			at:   time.sys_mono_now() + u64(ms) * 1_000_000
			conn: conn
			wake: true
		}
		env.worker.timers << t
		iou_timer_up(mut env.worker, env.worker.timers.len - 1, t)
	}
	return true
}

fn iou_cancel_wake_timer(mut w io_uring.Worker, mut conn io_uring.Connection) {
	i := conn.wake_timer
	conn.wake_timer = -1
	iou_timer_remove(mut w, i)
}

// iou_wake_on_flush is core.EventLoop.wake_on_flush on this worker.
fn iou_wake_on_flush(mut el core.EventLoop) bool {
	mut env := unsafe { &IouEnv(el.reactor) }
	mut conn := iou_caller(mut el)
	if unsafe { conn == nil } || conn.wake_fn == unsafe { nil } {
		return false
	}
	if !conn.flush_asked {
		conn.flush_asked = true
		env.iou_queue_flushed(mut *conn)
	}
	return true
}

fn (mut env IouEnv) iou_queue_flushed(mut conn io_uring.Connection) {
	if !conn.flush_queued {
		conn.flush_queued = true
		env.flush_q << iou_handle_epoch(env.worker, conn)
	}
}

// iou_notify_flushed delivers .flushed to the connections queued so far that
// asked for it and have nothing left to send. One that has leaves the queue, and
// is back in it when its last send completes (handle_io_uring_parked_write). One
// that asks again in its wake is looked at after a wait that does not block: a
// connection with much to send takes turns with the others.
// Once the server is ending the rest is told nothing: their connections close
// with the worker.
@[direct_array_access; noinline]
fn iou_notify_flushed(mut env IouEnv, limits Limits, active_conns &core.Counter) {
	n := env.flush_q.len
	for i in 0 .. n {
		if stdatomic.load_i64(&env.life.stop.n) < 0 {
			break
		}
		mut conn := iou_handle_conn(env.worker, env.flush_q[i])
		if unsafe { conn == nil } {
			continue
		}
		conn.flush_queued = false
		if !conn.flush_asked || iou_unsent(conn) > 0 {
			continue
		}
		conn.flush_asked = false
		conn_id := conn.conn_id
		iou_deliver_wake(mut env, mut *conn, .flushed, unsafe { nil }, limits, active_conns)
		if conn.eof && iou_serves(conn, conn_id) && !conn.close_after_send {
			iou_takeover_eof(mut env, mut *conn, limits, active_conns)
		}
	}
	// The ones queued meanwhile move up.
	rest := env.flush_q.len - n
	for i in 0 .. rest {
		env.flush_q[i] = env.flush_q[n + i]
	}
	unsafe {
		env.flush_q.len = rest
	}
}

// iou_push_turn is the worker's part before it waits: the posts published so far
// are delivered, then the .flushed due, and the subscriptions whose connections
// closed are told. It reports whether the worker must not block: a message is
// there already. (One that comes later writes the eventfd: Mailbox.announce.)
@[noinline]
fn iou_push_turn(mut env IouEnv, limits Limits, active_conns &core.Counter) bool {
	if env.piled.len > 0 {
		iou_settle_piled(mut env, limits, active_conns)
	}
	if env.posts && unsafe { env.mbox.front() != nil } {
		iou_drain_mailbox(mut env, limits, active_conns)
	}
	if env.flush_q.len > 0 {
		iou_notify_flushed(mut env, limits, active_conns)
	}
	if env.worker.closed_q.len > 0 {
		iou_notify_closed(mut env, limits, active_conns)
	}
	return env.piled.len > 0 || env.flush_q.len > 0 || (env.posts && env.mbox.announce())
}

// iou_push_woken ends the wait that iou_push_turn came before.
@[inline]
fn (mut env IouEnv) iou_push_woken() {
	if env.posts {
		env.mbox.awake()
	}
}

// iou_drain_mailbox delivers up to mailbox_drain_max posts, in order, each to its
// connection if it is still there, subscribed and not closing. The look at
// `stop` is at each: a wake fn may be slow, and what is left when the server ends
// is not delivered (#460). So it is once the kernel takes no more sends: the next
// wait makes room (iou_settle_pushed).
@[noinline]
fn iou_drain_mailbox(mut env IouEnv, limits Limits, active_conns &core.Counter) {
	for _ in 0 .. backend_epoll.mailbox_drain_max {
		slot := env.mbox.front()
		if unsafe { slot == nil } || stdatomic.load_i64(&env.life.stop.n) < 0 {
			return
		}
		mut conn := iou_handle_conn(env.worker, slot.epoch)
		delivered := unsafe { conn != nil }
			&& iou_deliver_wake(mut env, mut *conn, .posted, slot, limits, active_conns)
		env.mbox.pop(delivered) // only now: post_data() is a view into it
		if env.piled.len > 0 {
			return
		}
	}
}

// iou_deliver_wake runs conn's wake fn for `reason` and carries out its step:
//   .close  — what it appended goes out, then the connection closes. A park ends
//             here: nothing would resume a closing connection;
//   .suspend, to .shutdown — the connection counts as in flight until it closes
//             (Connection.drain_waits), and the rest as for .done;
//   else    — what was appended is sent (iou_send_pushed).
// It reports false, without a call, for a connection that is closing or not
// taken over (a subscription whose takeover never happened).
//
// A wake fn is the only application code that runs while its own connection is
// parked, so its watches are the only ones that can end that park under it, by
// taking the place of the one that it waits on: nothing would resume the
// connection then, and it ends as for .close.
@[manualfree]
fn iou_deliver_wake(mut env IouEnv, mut conn io_uring.Connection, reason core.WakeReason, post &backend_epoll.MailSlot, limits Limits, active_conns &core.Counter) bool {
	if conn.wake_fn == unsafe { nil } || conn.takeover == unsafe { nil } || conn.close_after_send {
		return false
	}
	iou_inflight_add(env.worker, 1) // running application code counts as in flight
	defer {
		iou_inflight_add(env.worker, -1)
	}
	env.cur_conn = unsafe { &conn }
	mut el := iou_event_loop(mut env, conn.fd, conn.conn_id)
	el.reason = reason
	if unsafe { post != nil } {
		el.post_tag = post.tag
		el.post_ptr = unsafe { voidptr(&post.data[0]) }
		el.post_len = post.len
	}
	core.set_queue_buf_allowed(false)
	step := call_wake(core.WakeFn(conn.wake_fn), mut conn.response_buffer, conn.fd, false,
		conn.sub_state, env.state, mut el)
	iou_drop_takeover()
	conn.resp_seen = conn.response_buffer.len // no response: iou_count_output
	if el.last_watched >= 0 && el.last_watched != conn.awaiting_fd {
		// A wake fn does not park: tear down a watch it armed.
		env.iou_detach_rejected_watch(el.last_watched, unsafe { &conn })
	}
	if step == .suspend && reason == .shutdown && !conn.drain_waits {
		conn.drain_waits = true
		iou_inflight_add(env.worker, 1)
	}
	mut ending := step == .close
	if conn.awaiting_fd >= 0 {
		ext_fd := conn.awaiting_fd
		held := env.watches[ext_fd].active && env.iou_waits(ext_fd, unsafe { &conn })
		if !held && env.watches[ext_fd].active {
			// The wake fn gave the fd to another watch: its connection is over.
			iou_unpark(env.worker, mut conn)
			iou_cut(mut env, mut conn, limits, active_conns)
			return true
		}
		if ending || !held {
			ending = true
			iou_unpark(env.worker, mut conn)
			if held {
				env.iou_detach_rejected_watch(ext_fd, unsafe { &conn })
			}
		}
	}
	if ending {
		iou_close_taken(mut env, mut conn, limits, active_conns)
	} else if conn.response_buffer.len > 0 {
		iou_send_pushed(mut env, mut conn, limits, active_conns)
	}
	return true
}

// iou_send_pushed sends what a wake fn appended, or leaves it for the completion
// of the send in flight. A connection with more than the push watermark waiting
// is cut: a subscriber that does not read.
fn iou_send_pushed(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) {
	if conn.out_buf.len == 0 {
		iou_post_output(mut env, mut conn, limits)
	}
	if iou_unsent(conn) > env.push_watermark
		&& (env.in_batch || !iou_settle_pushed(mut env, mut conn, limits, active_conns)) {
		env.piled << iou_handle_epoch(env.worker, conn)
	}
}

// iou_unsent is how much of what conn wrote the socket is not known to have taken.
@[inline]
fn iou_unsent(conn &io_uring.Connection) int {
	return conn.out_buf.len - conn.out_sent + conn.response_buffer.len
}

// iou_settle_pushed finds out how much of its output the socket takes now, for a
// connection with more than the watermark waiting: the kernel is given the send
// at once, and completes it at once for as much as there is room for. One that
// goes below the watermark goes on, and the other is cut, once the socket itself
// says that it has no room: the completion may be behind those of many other
// connections (submit_and_look). As on epoll, where a
// push is written when it is made, this is done before the next push is, and
// before anything else is read: an answer that the client asked for after its
// pushes is behind them. False: there is no telling yet, and the worker looks
// again before it waits (iou_settle_piled).
@[noinline]
fn iou_settle_pushed(mut env IouEnv, mut conn io_uring.Connection, limits Limits, active_conns &core.Counter) bool {
	id := conn.conn_id
	mut cqe := io_uring.Cqe{}
	mut looks := 0
	for iou_unsent(conn) > env.push_watermark {
		if conn.out_buf.len == 0 {
			iou_post_output(mut env, mut conn, limits)
			if conn.out_buf.len == 0 {
				return false // there is no SQE for it
			}
		}
		all := io_uring.submit_and_look(&env.worker.ring)
		if io_uring.take_parked_write(&env.worker.ring, conn, mut cqe) {
			handle_io_uring_parked_write(&cqe, mut env, limits, active_conns)
			if !iou_serves(conn, id) || conn.close_after_send {
				return true
			}
			continue // the rest, or what was behind it, is posted
		}
		looks++
		if !all || looks > iou_settle_looks {
			return false
		}
		if iou_has_room(conn.fd) {
			continue
		}
		iou_cut(mut env, mut conn, limits, active_conns)
		return true
	}
	return true
}

// iou_settle_looks bounds how often iou_settle_pushed looks for one completion.
const iou_settle_looks = 1024

// iou_has_room reports whether the socket takes more, or failed: a send on it
// that is posted completes.
fn iou_has_room(fd int) bool {
	mut p := C.vanilla_pollfd{
		fd:     fd
		events: poll.pollout
	}
	return poll.wait(&p, 1, 0) == 1
}

// iou_settle_piled looks again at the connections that iou_settle_pushed could not
// tell about, and at those that were told .shutdown (IouEnv.in_batch).
@[direct_array_access; noinline]
fn iou_settle_piled(mut env IouEnv, limits Limits, active_conns &core.Counter) {
	n := env.piled.len
	mut kept := 0
	for i in 0 .. n {
		mut conn := iou_handle_conn(env.worker, env.piled[i])
		if unsafe { conn == nil } || conn.close_after_send
			|| iou_settle_pushed(mut env, mut *conn, limits, active_conns) {
			continue
		}
		env.piled[kept] = env.piled[i]
		kept++
	}
	unsafe {
		env.piled.len = kept
	}
}

// iou_on_mailbox_wake handles the mailbox's eventfd (its posts are taken before
// the next wait): .shutdown is due once Server.shutdown() was called, and
// afterwards to the connections that subscribed since.
@[noinline]
fn iou_on_mailbox_wake(mut env IouEnv, limits Limits, active_conns &core.Counter) {
	env.mbox.woken()
	env.in_batch = true
	iou_deliver_shutdown(mut env, limits, active_conns)
	env.in_batch = false
	env.iou_poll_mailbox()
}

// iou_deliver_shutdown wakes with .shutdown the connections it is due to.
@[direct_array_access]
fn iou_deliver_shutdown(mut env IouEnv, limits Limits, active_conns &core.Counter) {
	mut w := env.worker
	if env.shutdown_seen {
		// No in-flight count for these: shutdown() may have returned already.
		for i := 0; i < env.late_shutdown.len; i++ {
			mut conn := iou_handle_conn(w, env.late_shutdown[i])
			if unsafe { conn != nil } {
				iou_deliver_wake(mut env, mut *conn, .shutdown, unsafe { nil }, limits,
					active_conns)
			}
		}
		env.late_shutdown.clear()
		return
	}
	due, counted := env.mbox.shutdown_due()
	if !due {
		return
	}
	env.shutdown_seen = true
	// All of them, also when the server is ending already (iou_end_worker).
	for i in w.used_lo .. w.conns.len {
		if unsafe { w.conns[i].owner != nil } && w.conns[i].wake_fn != unsafe { nil } {
			iou_deliver_wake(mut env, mut w.conns[i], .shutdown, unsafe { nil }, limits,
				active_conns)
		}
	}
	if counted {
		iou_inflight_add(w, -1) // mailbox_signal_shutdown's
	}
}

// iou_queue_closed ends the subscription of a connection that closes: its wake
// fn gets .closed before the worker's next wait (iou_notify_closed), and its
// timer goes.
@[noinline]
fn iou_queue_closed(worker &io_uring.Worker, mut conn io_uring.Connection) {
	mut w := unsafe { &io_uring.Worker(worker) }
	if conn.wake_timer >= 0 {
		iou_cancel_wake_timer(mut w, mut conn)
	}
	if conn.drain_waits {
		conn.drain_waits = false
		iou_inflight_add(w, -1)
	}
	// Reused: no allocation once it has held the most closes between two waits.
	w.closed_q << io_uring.ClosedNote{
		wake_fn:   conn.wake_fn
		sub_state: conn.sub_state
		conn_id:   conn.conn_id
	}
	conn.wake_fn = unsafe { nil }
	conn.sub_state = unsafe { nil }
	conn.flush_asked = false
	conn.flush_queued = false
	conn.eof = false
}

// iou_notify_closed runs the .closed notifications, each wake fn once, and the
// .cancelled ones of waits (server_io_uring_stream_watch_linux.c.v), in the order
// they came to be due, with a scratch response, no connection and no watches.
@[direct_array_access; manualfree]
fn iou_notify_closed(mut env IouEnv, limits Limits, active_conns &core.Counter) {
	for i := 0; i < env.worker.closed_q.len; i++ {
		note := env.worker.closed_q[i]
		unsafe {
			env.scratch.len = 0
		}
		mut el := core.EventLoop{
			loop_fd:  -1
			reactor:  unsafe { voidptr(env) }
			register: core.reject_register
			reason:   if note.cancelled {
				core.WakeReason.cancelled
			} else {
				core.WakeReason.closed
			}
			conn_id:  note.conn_id
		}
		core.set_queue_buf_allowed(false)
		call_wake(core.WakeFn(note.wake_fn), mut env.scratch, -1, false, note.sub_state,
			env.state, mut el)
		iou_drop_takeover()
		if iou_serves(note.stranded, note.conn_id) {
			mut conn := note.stranded
			iou_cut(mut env, mut *conn, limits, active_conns)
		}
	}
	env.worker.closed_q.clear()
}
