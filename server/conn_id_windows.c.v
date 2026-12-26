// Connection identity on the Windows (IOCP) worker (core.EventLoop.conn_id,
// vanilla#350): every connection gets a value no other connection of the
// process has had or will get, when its state is made (conn_for), and every
// handler, continuation, ConnHandler and wake fn that serves it sees that
// value. A tombstone's run (run_orphan) serves no connection and sees 0.

module server

import core
import sync.stdatomic

// win_conn_ids is where every worker of every server in the process takes its
// connection identities, win_conn_id_block at a time: they are unique in the
// process, and this shared counter costs one atomic add per win_conn_id_block
// connections a worker makes.
const win_conn_ids = &core.Counter{}

const win_conn_id_block = 1 << 16

// take_conn_id is the identity of a connection whose state is being made:
// the next of this worker's block, never 0. A worker whose block is used up
// takes the next one from win_conn_ids. Only conn_for calls it, once per
// connection, never per request.
@[inline]
fn (mut w WinWorker) take_conn_id() u64 {
	if w.next_conn_id == w.end_conn_id {
		mut ids := unsafe { win_conn_ids }
		// The new total: this block is the win_conn_id_block values up to it.
		end := u64(stdatomic.add_i64(&ids.n, win_conn_id_block)) + 1
		w.next_conn_id = end - u64(win_conn_id_block)
		w.end_conn_id = end
	}
	id := w.next_conn_id
	w.next_conn_id++
	return id
}

const win_conn_hooks = core.ConnHooks{
	subscribe:  win_subscribe_conn
	wake_after: win_wake_after_conn
	on_flush:   win_wake_on_flush_conn
}

// conn_loop is the EventLoop a handler, ConnHandler, continuation or wake fn
// of connection fd runs with. loop_fd is the worker's completion port.
@[inline]
fn (mut w WinWorker) conn_loop(fd int, cs &WinConn) core.EventLoop {
	return core.EventLoop{
		client_fd:  fd
		loop_fd:    int(u64(w.port))
		reactor:    unsafe { voidptr(w) }
		register:   iocp_async_register
		conn_hooks: unsafe { &win_conn_hooks }
		conn_id:    cs.conn_id
	}
}
