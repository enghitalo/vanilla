module main

// How a stream waits (vanilla#143). An application's handler that must wait
// watches a fd and returns .suspend, over HTTP/1.1 and HTTP/2 alike. Over
// HTTP/2 the bridge gives it an event loop that only notes the watch
// (WatchCapture), and makes the wait itself, with core's watch_fd_stream: the
// stream waits, and the connection goes on with the others.
//
// The epoll, io_uring and kqueue workers have such waits. On another a stream that parks
// is reset (INTERNAL_ERROR), and what it watched is left as it is: do not serve
// an application that parks behind the bridge there.
//
// What an application sees is what it sees over HTTP/1.1, but for:
//   - several requests of one connection run at once: what belongs to a request
//     goes in its watch_payload, not in a table under client_fd or conn_id();
//   - client_fd is every stream's: a stream that watches it, and suspends, is
//     reset;
//   - a response goes out when it is complete, not as its parts are written: a
//     stream of events that never ends is reset once max_waiting_response_bytes
//     wait on its connection;
//   - an orphaned() run may only watch the fd it was called for again;
//   - replies due to streams that are over count against the connection. With
//     max_concurrent_streams of them due (a database that hangs), its new
//     requests are refused, those that need no database too.
import core
import http2
import transport

// max_waiting_response_bytes is how much the streams of one connection that
// wait may have written so far: what an HTTP/1.1 connection may have unsent.
const max_waiting_response_bytes = core.max_pending_write_bytes

// StreamWait is one wait: what core's watch_fd_stream is given as the payload,
// so the runtime's until the wait's last call (bridge_wake), which gives it
// back to its worker's pool. It may outlive its stream, and its connection's
// state too: a reply due on a fd the application owns is consumed even when
// nobody is there to be answered.
@[heap]
struct StreamWait {
mut:
	bridge     &BridgeState = unsafe { nil } // nil: the connection is gone
	stream_id  u32 // the stream to answer; 0: none, it was reset or answered, or went on in another wait
	fd         int = -1
	persistent bool // fd is the application's (watch_fd_persistent)
	interest   core.WatchInterest
	// the application's continuation and its payload
	cont  core.WakeFn = unsafe { nil }
	udata voidptr
	// the HTTP/1.1 response so far: BridgeState.h1_res serves other streams
	res []u8
}

// take_wait returns a wait for a stream of bridge, from its worker's pool.
fn take_wait(worker_state voidptr, mut bridge BridgeState, stream_id u32) &StreamWait {
	mut w := &StreamWait(unsafe { nil })
	if worker_state != unsafe { nil } {
		mut worker := unsafe { &Worker(worker_state) }
		if worker.free_waits.len > 0 {
			w = worker.free_waits.pop()
		}
	}
	if w == unsafe { nil } {
		w = &StreamWait{}
	}
	w.bridge = unsafe { &bridge }
	w.stream_id = stream_id
	bridge.waits << w
	return w
}

// give_back_wait returns a wait to the pool, after its last call or when the
// worker did not take it.
fn give_back_wait(worker_state voidptr, mut w StreamWait) {
	w.leave_bridge()
	w.stream_id = 0
	w.fd = -1
	w.persistent = false
	w.cont = unsafe { nil }
	w.udata = unsafe { nil }
	http2.clear_buffer(mut w.res)
	if worker_state != unsafe { nil } {
		mut worker := unsafe { &Worker(worker_state) }
		worker.free_waits << unsafe { &w }
	}
}

// leave_bridge takes the wait out of its connection's list.
fn (mut w StreamWait) leave_bridge() {
	if w.bridge == unsafe { nil } {
		return
	}
	mut bridge := w.bridge
	for i in 0 .. bridge.waits.len {
		if voidptr(bridge.waits[i]) == voidptr(w) {
			bridge.waits[i] = bridge.waits[bridge.waits.len - 1]
			bridge.waits.pop()
			break
		}
	}
	w.bridge = unsafe { nil }
}

// cancel_ended_waits ends the waits whose streams ended in the burst just read:
// the client reset them. One on a fd the application owns keeps its place in
// bridge.waits until its reply came (http2_takeover_conn counts them).
fn (mut b BridgeState) cancel_ended_waits(mut event_loop core.EventLoop) {
	for i := b.waits.len - 1; i >= 0; i-- {
		mut w := b.waits[i]
		if w.stream_id != 0 && !b.conn.is_open(w.stream_id) {
			w.stream_id = 0
			event_loop.cancel_stream(voidptr(w))
			if !w.persistent {
				w.leave_bridge() // no reply is due: only .cancelled is to come
			}
		}
	}
}

// WatchCapture is the watch an application made in the call being served: the
// capture loop's register writes it here, and nothing is armed until the call
// returns.
struct WatchCapture {
mut:
	fd         int = -1
	interest   core.WatchInterest
	cont       core.WakeFn = unsafe { nil }
	udata      voidptr
	persistent bool
	timeout_ms int
	refused    bool // it left its fd for one that cannot be watched: it waits on nothing
	// what it needs besides: the worker's loop, and whose call this is
	worker_loop  &core.EventLoop = unsafe { nil }
	client_fd    int             = -1
	worker_state voidptr
	bridge       &BridgeState = unsafe { nil }
	wait         &StreamWait  = unsafe { nil } // the wait whose continuation runs; nil in a handler's call
	wait_owed    bool // a reply is due to `wait`, on a fd it no longer watches: it cannot serve its stream any more
}

// capture_register is the capture loop's core.RegisterFn: el.reactor holds the
// WatchCapture. A second watch, on another fd, ends the first (core's
// watch_fd). One with no client (watch_fd_background) is no stream's: the
// worker's.
fn capture_register(mut el core.EventLoop, ext_fd int, interest core.WatchInterest, cont core.WakeFn, udata voidptr) {
	mut capture := unsafe { &WatchCapture(el.reactor) }
	if el.client_fd == -1 { // a run for a client that left may have another below 0
		mut worker_loop := capture.worker_loop
		if worker_loop.watch_fd_background(ext_fd, interest, cont, udata) {
			el.last_watched = ext_fd
		}
		return
	}
	// The client's socket is every stream's. The call left the fd it waited on,
	// as for any other: a reply there is the next one's.
	if ext_fd == capture.client_fd {
		capture.end_watch()
		capture.refused = true
		return
	}
	if ext_fd < 0 {
		// A fd that failed to open: the call keeps the watch it made before.
		// With none, it still left the fd it waited on.
		if capture.fd < 0 {
			capture.refused = true
		}
		return
	}
	if capture.fd != ext_fd {
		capture.end_watch()
	}
	capture.refused = false
	capture.fd = ext_fd
	capture.interest = interest
	capture.cont = cont
	capture.udata = udata
	capture.persistent = el.persistent
	capture.timeout_ms = el.timeout_ms
	el.last_watched = ext_fd
}

// end_watch ends the watch the call made, if any, without its stream having
// waited on it: the call then watched another fd, or did not suspend. A fd of
// the request's own is closed. On one that is the application's a reply is due,
// which must not reach whoever waits on it next: it gets a wait that answers
// nobody.
fn (mut c WatchCapture) end_watch() {
	fd := c.fd
	if fd < 0 {
		return
	}
	c.fd = -1
	if !c.persistent {
		transport.close_fd(fd)
		return
	}
	if c.bridge == unsafe { nil } {
		return // an orphaned run: it cannot make waits
	}
	// The wait that is running keeps its turn on its fd: the rest of the
	// reply is due before any other's.
	mut w := c.wait
	if w == unsafe { nil } || w.fd != fd || c.wait_owed {
		mut bridge := c.bridge
		w = take_wait(c.worker_state, mut bridge, 0)
	} else {
		c.wait_owed = true
	}
	w.fd = fd
	w.interest = c.interest
	w.persistent = true
	w.cont = c.cont
	w.udata = c.udata
	mut worker_loop := c.worker_loop
	if worker_loop.watch_fd_stream(fd, c.interest, bridge_wake, voidptr(w), persistent: true) {
		worker_loop.cancel_stream(voidptr(w))
	} else if voidptr(w) != voidptr(c.wait) {
		give_back_wait(c.worker_state, mut w)
	}
}

// wait_again makes the call wait on its fd again when it suspended without
// watching any: a request that shares a fd keeps its turn there (core's
// watch_fd_persistent).
fn (mut c WatchCapture) wait_again() {
	if c.fd < 0 && !c.refused {
		c.fd = c.wait.fd
		c.interest = c.wait.interest
		c.cont = c.wait.cont
		c.udata = c.wait.udata
		c.persistent = true
	}
}

// watch arms the captured watch for w. False when the worker did not take it: the
// fd is then left as it is, as over HTTP/1.1. It may be one that others wait on.
fn (c &WatchCapture) watch(mut w StreamWait, mut event_loop core.EventLoop) bool {
	w.fd = c.fd
	w.interest = c.interest
	w.persistent = c.persistent
	w.cont = c.cont
	w.udata = c.udata
	return event_loop.watch_fd_stream(c.fd, c.interest, bridge_wake, voidptr(&w),
		persistent: c.persistent
		timeout_ms: c.timeout_ms
	)
}

// keeps_response reports whether w's stream may wait on, with what it has
// written so far kept for it (max_waiting_response_bytes).
fn (b &BridgeState) keeps_response(w &StreamWait) bool {
	if w.res.len == 0 {
		return true
	}
	mut total := 0
	for other in b.waits {
		total += other.res.len
	}
	return total <= max_waiting_response_bytes
}

// bridge_park makes a stream wait on what its request's handler watched before
// it suspended, or resets the stream when it watched nothing.
fn bridge_park(mut bridge BridgeState, stream_id u32, mut capture WatchCapture, mut out []u8, mut event_loop core.EventLoop) {
	if capture.fd < 0 {
		bridge.conn.abort_stream(mut out, stream_id, .internal_error)
		return
	}
	mut w := take_wait(capture.worker_state, mut bridge, stream_id)
	// Copied: h1_res serves the next request of the burst.
	if bridge.h1_res.len > 0 {
		unsafe { w.res.push_many(bridge.h1_res.data, bridge.h1_res.len) }
	}
	if !bridge.keeps_response(w) {
		capture.end_watch()
	} else if capture.watch(mut w, mut event_loop) {
		return
	}
	give_back_wait(capture.worker_state, mut w)
	bridge.conn.abort_stream(mut out, stream_id, .internal_error)
}

// bridge_wake is every stream's continuation (its payload is the StreamWait):
// it runs the application's, which writes to the stream's own response under a
// capture loop, as its handler did, and answers the stream when that is done.
fn bridge_wake(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut w := unsafe { &StreamWait(watch_payload) }
	reason := event_loop.reason()
	if reason == .cancelled {
		// Its fd is closed, or the worker ends: nothing for the application.
		give_back_wait(worker_state, mut w)
		return .done
	}
	mut capture := WatchCapture{
		worker_loop:  unsafe { &event_loop }
		client_fd:    event_loop.client_fd
		worker_state: worker_state
		wait:         w
	}
	mut app_loop := core.EventLoop{
		client_fd: event_loop.client_fd
		reactor:   unsafe { voidptr(&capture) }
		register:  capture_register
		reason:    reason
		conn_id:   event_loop.conn_id()
	}
	if reason == .orphaned {
		http2.clear_buffer(mut w.res)
		step := call_wake(w.cont, mut w.res, ready_fd, ready_fd_error, w.udata, worker_state, mut
			app_loop)
		if step == .suspend && (capture.fd == ready_fd || (capture.fd < 0 && !capture.refused)) {
			capture.wait_again()
			capture.persistent = true // the application's still: its reply came in part
			if capture.watch(mut w, mut event_loop) {
				return .done
			}
		} else {
			capture.end_watch()
		}
		give_back_wait(worker_state, mut w)
		return .done
	}
	mut bridge := w.bridge
	stream_id := w.stream_id
	capture.bridge = bridge
	step := call_wake(w.cont, mut w.res, ready_fd, ready_fd_error, w.udata, worker_state, mut app_loop)
	// Past its deadline, the reply is still due on a fd that is the application's.
	expired := reason == .timeout && w.persistent
	if step == .suspend && w.persistent && reason == .ready && !capture.wait_owed {
		capture.wait_again()
	}
	if step != .suspend {
		capture.end_watch()
		frame_h1_response(mut bridge, stream_id, w.res, mut out)
	} else {
		if !bridge.keeps_response(w) {
			capture.end_watch()
		}
		if capture.fd >= 0 {
			mut next := w
			if capture.wait_owed || (expired && capture.fd != w.fd) {
				// w stays behind for its reply: the stream goes on in another.
				next = take_wait(worker_state, mut bridge, stream_id)
				unsafe {
					res := w.res
					w.res = next.res
					next.res = res
				}
				w.stream_id = 0
			}
			if capture.watch(mut next, mut event_loop) {
				return .done
			}
			if voidptr(next) != voidptr(w) {
				give_back_wait(worker_state, mut next)
			}
		}
		// Nothing would resume the stream.
		bridge.conn.abort_stream(mut out, stream_id, .internal_error)
	}
	if expired || capture.wait_owed {
		w.stream_id = 0
		http2.clear_buffer(mut w.res)
	} else {
		give_back_wait(worker_state, mut w)
	}
	if step == .close {
		bridge.leave(mut out)
	}
	bridge.go_on_when_sent(mut event_loop)
	return if bridge.finished() { core.Step.close } else { core.Step.done }
}

// call_wake calls the app's parked continuation. Through a function whose
// parameter is the callback, not straight from StreamWait.cont: V since
// 2026-11 copies the capture (app_loop points at it) to the heap on every
// resume when the callback comes from a struct field (vlang/v#34103).
@[inline]
fn call_wake(cont core.WakeFn, mut out []u8, ready_fd int, ready_err bool, udata voidptr, state voidptr, mut event_loop core.EventLoop) core.Step {
	return cont(mut out, ready_fd, ready_err, udata, state, mut event_loop)
}
