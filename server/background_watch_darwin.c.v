// Clientless (background) watches on the kqueue worker: the counterpart of
// the clientless path in backend_epoll's on_watch_ready. A watch armed with
// no client behind it (ServerConfig.on_worker_start, or
// event_loop.watch_fd_background from a handler or a continuation) parks no
// request: its continuation runs on this worker when the fd is ready, with a
// scratch `response` that is discarded, under the contract of
// core.WorkerStartFn. A refresh timer, a pipe from another thread, pg_async's
// CancelRequest.
//
// Such a watch is a KqWatch whose client_fd is kq_watch_background, armed by
// kqueue_async_register like any other (one report, generation-tagged). It has
// no deadline and no connection: nothing sweeps it, and it does not count as
// in flight.

module server

import core

// start_background runs ServerConfig.on_worker_start on this worker, once,
// before its loop: the watches it arms have no client (client_fd -1).
fn (mut w KqWorker) start_background(on_worker_start core.WorkerStartFn) {
	mut startup_loop := core.EventLoop{
		loop_fd:  w.kq
		reactor:  unsafe { voidptr(w) }
		register: kqueue_async_register
	}
	on_worker_start(w.state, mut startup_loop)
	// No request is being answered: a takeover queued here would be installed
	// on this worker's first connection (core.queue_takeover).
	w.drop_queued_takeover()
}

// run_background runs a clientless watch's continuation: ext_fd is ready (or
// failed: ready_err). Its registration has reported and is off, so the only way the
// watch stays is the continuation watching THIS fd again and returning
// .suspend (a periodic refresh). Otherwise it stopped watching ext_fd:
//   • .done / .close: the runtime closes ext_fd, which also takes a
//     registration the continuation made and then gave up out of the kqueue;
//   • .suspend on another fd, or on none: ext_fd stays the app's, open, and
//     reports nothing until it is watched again.
// A fd that others wait on too (watch_queue_darwin.c.v) is never closed
// here: the next waiter takes this watch's place.
// Out of line: background watches are rare next to requests.
@[direct_array_access; noinline]
fn (mut w KqWorker) run_background(ext_fd int, ready_err bool) {
	cont := w.watches[ext_fd].cont
	udata := w.watches[ext_fd].udata
	unsafe {
		w.scratch.len = 0
	}
	mut bg_loop := core.EventLoop{
		loop_fd:  w.kq
		reactor:  unsafe { voidptr(w) }
		register: kqueue_async_register
	}
	// The watch keeps its place while it runs: a watch on ext_fd from this
	// run is its own (run_src).
	w.run_src = ext_fd
	core.set_queue_file_allowed(false) // no file from a continuation (resume)
	step := call_wake(cont, mut w.scratch, ext_fd, ready_err, udata, w.state, mut bg_loop)
	core.set_queue_file_allowed(true)
	w.drop_queued_takeover() // no connection to hand over
	w.run_src = -1
	if step == .suspend && bg_loop.last_watched == ext_fd {
		return
	}
	if w.watches[ext_fd].client_fd != kq_watch_background {
		return // its fd was closed under it, and the number is another watch's
	}
	if w.watches[ext_fd].queue.len > 0 {
		w.next_head(ext_fd)
		return
	}
	w.watches[ext_fd].client_fd = kq_watch_free
	if step != .suspend {
		w.watches[ext_fd].armed = false
		C.close(ext_fd)
	}
}
