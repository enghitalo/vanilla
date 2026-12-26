module core

// Waits that do not park their connection (vanilla#141).
//
// A request that waits parks its connection: watch_fd, then .suspend. Nothing
// more is read from the client until the fd is ready, which is right for
// HTTP/1.1, where the next answer waits for this one anyway. A protocol with
// several exchanges at once on one connection (HTTP/2 streams) cannot stop:
// while one of them waits, the others go on, and so do the client's window
// updates, pings and resets. watch_fd_stream is that wait: the ConnHandler
// calls it, returns .done, and the connection goes on reading. It may have as
// many of these waits as it likes, on different fds or on the same one.
//
//   - Who may call it: a taken-over connection (queue_takeover), from its
//     ConnHandler on: there, in its wake fn, or in a continuation of either.
//   - What names a wait: the connection and `watch_payload`. Each wait has a
//     payload of its own (a stream's state). Registering a payload that waits
//     already, on the same fd, updates that wait: its continuation, its
//     interest, its deadline.
//   - The continuation is a WakeFn. It appends to `response`, the connection's
//     write buffer, whatever is due on the connection by then. To wait on, it
//     calls watch_fd_stream again with its payload, on the same fd or on
//     another; if it does not, the wait is over. .done and .suspend say the
//     same here; .close closes the connection, once what was appended is out,
//     and ends its other waits. watch_fd arms nothing in it: the connection
//     cannot park from there.
//   - Several waits on one fd (a pooled database connection with several
//     queries in flight) run in the order they were made, one per reply, as
//     parked requests do. When one is done the next runs at once, since its
//     reply may be there too: read a fd that does not block, and register
//     again when there is nothing. One that waits on keeps its turn, and the
//     others wait behind it.
//   - Such a fd is watched for what its FIRST wait asked for, .readable or
//     .writable; parked requests there count as waits (watch_fd_persistent).
//     The interest of one that is behind changes nothing until its turn comes.
//     Then the fd is watched for that, and it runs when the fd is ready for it:
//     at once only if it waits for the same as the one before (vanilla#445). An
//     error or a hang-up runs them all, up to one that waits on. A wait that
//     is owed only its last call, or a request whose client left, keeps its
//     turn and its interest. (The kqueue and io_uring workers still watch the
//     fd for what the last one asked for.)
//
// Whose the fd is, is as for a parked request. By default it is the wait's:
// the continuation closes it when it is done with it, and the runtime closes
// it if the wait is cancelled or the connection closes first. With
// `persistent` it is the application's, and the runtime never closes it: only
// such a fd can have more than one wait, or a parked request besides. Never
// close a fd that waits are still on, but from the continuation of its only
// one: nothing comes for them any more. When this worker sees the fd's number
// again they get .cancelled, and their connections close. So before a pooled connection is made anew, every
// wait on the old one is to be answered and cancelled. On kqueue make the new
// one before the old is closed, so that its fd has another number: in a
// continuation that runs for the old fd the worker cannot tell the two apart,
// and a wait still owed a reply there would take the new one's.
//
// The payload belongs to the runtime from the moment watch_fd_stream returned
// true until the wait's LAST CALL. There is exactly one, whatever ends the wait:
//
//   what ended it                          its last call, event_loop.reason()
//   the fd was ready, not registered again that run, .ready
//   the deadline passed, the wait's fd     that run, .timeout: the fd is the
//                                          continuation's to close
//   the deadline passed, persistent fd     the .timeout run answers the stream;
//                                          the last call is the .orphaned one
//                                          that consumes the late reply
//   cancel_stream, or the connection       .cancelled: the fd is closed
//   closed; the wait's fd
//   the same, persistent fd                .orphaned, when its turn comes and
//                                          the fd is ready for it
//   Server.shutdown() ended the worker     .cancelled, for either fd
//
// Free the payload, or use it for another wait, there and not before: one that
// is cancelled or expired, and still owed a reply, is not registered again.
// Those are not among the connection's open streams any more, and a client
// that opens and resets streams adds one each time: bound them.
//
// .orphaned is as for a parked request (EventLoop.orphaned): consume the reply,
// in order, for nobody. If it came in part, register again, with the same fd
// and payload: nothing else can be registered from that run, and the last call
// is then the run that does not.
//
// .cancelled has no fd (ready_fd is -1), no connection (client_fd is -1), a
// `response` that is discarded, and can arm nothing. It runs at the end of the
// worker's loop iteration, never inside the call that closed the connection or
// cancelled the wait. A wait that is open when its connection closes gets it
// before the connection's .closed. The other last calls may come long after
// .closed (.orphaned does, and .cancelled when the worker ends before the reply
// came): what they use must not go with the connection's state.
//
// An open wait is in flight: Server.drain() and shutdown() wait for it, up to
// their grace. One that is only owed its last call is not.
//
// The end of a wait does not call the ConnHandler: bytes that it left
// unconsumed are given to it again when more come from the client.
//
// The epoll, io_uring and kqueue workers have it. Elsewhere watch_fd_stream returns false.

// StreamWatch is what watch_fd_stream may be told besides.
@[params]
pub struct StreamWatch {
pub:
	persistent bool // the fd is the application's, as with watch_fd_persistent
	timeout_ms int  // as with watch_fd_deadline: 0 = Limits.park_timeout_ms, < 0 = none
}

// StreamWatchFn is the backend's hook behind watch_fd_stream and, with a nil
// continuation, cancel_stream (a named type, as RegisterFn). nil: the backend
// has no such waits, or the call is one that cannot make any.
pub type StreamWatchFn = fn (mut event_loop EventLoop, fd int, interest WatchInterest, continuation WakeFn, watch_payload voidptr, opts StreamWatch) bool

// watch_fd_stream asks the worker to run `continuation` when `fd` is ready for
// `interest`, without parking the connection (see the top of this file).
// false: the call did nothing. A fd and a payload that were the caller's still
// are; a payload that waits already still does. That is the answer
//   - on a backend without such waits, and for a connection that is not taken
//     over or is closing;
//   - for a fd below 0, one that the event loop does not take (a regular
//     file, on epoll), the connection's own socket, and one that has a wait
//     already, unless both are `persistent` (a parked request whose
//     continuation runs may still count as one);
//   - for a payload whose wait is on another fd (cancel that one, or move it
//     from its own continuation); and, in the .timeout run of a persistent
//     fd, for its payload on another fd: the reply of this one is still due to
//     it, so go on with another payload.
pub fn (mut event_loop EventLoop) watch_fd_stream(fd int, interest WatchInterest, continuation WakeFn, watch_payload voidptr, opts StreamWatch) bool {
	if event_loop.conn_hooks == unsafe { nil } || event_loop.conn_hooks.watch == unsafe { nil }
		|| continuation == unsafe { nil } {
		return false
	}
	return event_loop.conn_hooks.watch(mut event_loop, fd, interest, continuation, watch_payload, opts)
}

// cancel_stream ends the wait of `watch_payload` on the current connection
// (the client reset the stream): its continuation answers nobody from here on.
// The payload is still the runtime's until the last call, which is yet to
// come: .cancelled, or .orphaned on a persistent fd. Nothing happens when the
// payload has no wait open.
pub fn (mut event_loop EventLoop) cancel_stream(watch_payload voidptr) {
	if event_loop.conn_hooks != unsafe { nil } && event_loop.conn_hooks.watch != unsafe { nil } {
		event_loop.conn_hooks.watch(mut event_loop, -1, .readable, unsafe { nil }, watch_payload,
			StreamWatch{})
	}
}
