module backend_epoll

import core

// Every continuation, wake fn and ConnHandler that the worker reads from a
// struct field or a local (a park slot, a ConnState, a closed-queue note) is
// called through these helpers, never directly. V since 2026-11 copies the
// `mut event_loop` local to the heap, a memdup per async resume, when it is
// passed to a callback read from a field or a local, and keeps it on the stack
// when the callback is a function parameter, as here (vlang/v#34103,
// vanilla#389). scripts/check_no_eventloop_heap_copy.sh fails the build on the
// copy. @[inline]: the call costs nothing.

@[inline]
fn call_wake(cont core.WakeFn, mut out []u8, ready_fd int, ready_err bool, udata voidptr, state voidptr, mut event_loop core.EventLoop) core.Step {
	return cont(mut out, ready_fd, ready_err, udata, state, mut event_loop)
}

@[inline]
fn call_conn_handler(h core.ConnHandler, buf []u8, mut out []u8, fd int, takeover_state voidptr, state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	return h(buf, mut out, fd, takeover_state, state, mut event_loop)
}
