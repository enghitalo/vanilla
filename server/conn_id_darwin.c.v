// Connection identity on the kqueue worker (core.EventLoop.conn_id,
// vanilla#350): every connection gets a value no other connection of the
// process has had or will get, when its state is made (conn_for), and every
// handler, continuation, ConnHandler and wake fn that serves it sees that
// value. A tombstone's run (run_orphan) serves no connection and sees 0.

module server

import core
import sync.stdatomic

// kq_conn_ids is where every kqueue worker of every server in the process
// takes its connection identities, kq_conn_id_block at a time: they are
// unique in the process, and this shared counter costs one atomic add per
// kq_conn_id_block connections a worker makes.
const kq_conn_ids = &core.Counter{}

const kq_conn_id_block = 1 << 16

// take_conn_id is the identity of a connection whose state is being made:
// the next of this worker's block, never 0. A worker whose block is used up
// takes the next one from kq_conn_ids. Only conn_for calls it, once per
// connection, never per request.
@[inline]
fn (mut w KqWorker) take_conn_id() u64 {
	if w.next_conn_id == w.end_conn_id {
		mut ids := unsafe { kq_conn_ids }
		// The new total: this block is the kq_conn_id_block values up to it.
		end := u64(stdatomic.add_i64(&ids.n, kq_conn_id_block)) + 1
		w.next_conn_id = end - u64(kq_conn_id_block)
		w.end_conn_id = end
	}
	id := w.next_conn_id
	w.next_conn_id++
	return id
}

const kq_conn_hooks = core.ConnHooks{
	subscribe:  kq_subscribe_conn
	wake_after: kq_wake_after_conn
	on_flush:   kq_wake_on_flush_conn
	watch:      kq_watch_stream
}

// conn_loop is the EventLoop a handler, ConnHandler, continuation or wake fn
// of connection fd runs with.
@[inline]
fn (mut w KqWorker) conn_loop(fd int, cs &KqConn) core.EventLoop {
	return core.EventLoop{
		client_fd:  fd
		loop_fd:    w.kq
		reactor:    unsafe { voidptr(w) }
		register:   kqueue_async_register
		conn_hooks: unsafe { &kq_conn_hooks }
		conn_id:    cs.conn_id
	}
}
