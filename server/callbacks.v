module server

import core

// The io_uring, kqueue and IOCP workers call every handler and continuation that
// they read from a struct field or a local (IouEnv.h, a park slot, a watch)
// through these helpers, never directly. V since 2026-11 copies the
// `mut event_loop` local to the heap, a memdup per request or async resume,
// when it is passed to a callback read from a field or a local, and keeps it
// on the stack when the callback is a function parameter, as here
// (vlang/v#34103, vanilla#389). scripts/check_no_eventloop_heap_copy.sh fails
// the build on the copy. @[inline]: the call costs nothing.

@[inline]
fn call_handler(h core.Handler, req []u8, mut out []u8, client_fd int, state voidptr, mut event_loop core.EventLoop) core.Step {
	return h(req, mut out, client_fd, state, mut event_loop)
}

@[inline]
fn call_wake(cont core.WakeFn, mut out []u8, ready_fd int, ready_err bool, udata voidptr, state voidptr, mut event_loop core.EventLoop) core.Step {
	return cont(mut out, ready_fd, ready_err, udata, state, mut event_loop)
}
