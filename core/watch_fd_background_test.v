module core

// EventLoop.watch_fd_background's answer. The caller closes the fd itself on
// false and leaves it to the runtime on true, so true must mean a watch was
// armed. The stub registers below leave last_watched the ways the backends
// do, so every OS checks the answer for all of them; the workers themselves
// are in tests/park_deadline_test.v.

fn bg_cont(mut _ []u8, _ int, _ bool, _ voidptr, _ voidptr, mut _ EventLoop) Step {
	return .done
}

// bg_arming_register is a worker that runs clientless watches. For a fd below
// 0 it leaves last_watched as the call had it, like the epoll and kqueue
// workers'; the io_uring one sets -1, as reject_register does for every fd.
fn bg_arming_register(mut event_loop EventLoop, ext_fd int, _ WatchInterest, _ WakeFn, _ voidptr) {
	if ext_fd >= 0 {
		event_loop.last_watched = ext_fd
	}
}

fn test_watch_fd_background_says_what_the_worker_armed() {
	mut arming := EventLoop{
		register: bg_arming_register
	}
	assert arming.watch_fd_background(7, .readable, bg_cont, unsafe { nil })
	// Not the caller's own watch: its request parks on nothing.
	assert arming.last_watched == -1
	mut refusing := EventLoop{
		register: reject_register
	}
	assert !refusing.watch_fd_background(7, .readable, bg_cont, unsafe { nil })
}

// A fd below 0 (a socket or a timer that failed to open) is no watch. No
// register arms it and each leaves last_watched at -1, which is also what a
// failed open returns: "armed" must not be read from that.
fn test_watch_fd_background_refuses_a_fd_below_zero() {
	mut arming := EventLoop{
		register: bg_arming_register
	}
	assert !arming.watch_fd_background(-1, .readable, bg_cont, unsafe { nil })
	assert !arming.watch_fd_background(-9, .readable, bg_cont, unsafe { nil })
	mut refusing := EventLoop{
		register: reject_register
	}
	assert !refusing.watch_fd_background(-1, .readable, bg_cont, unsafe { nil })
	// The watch a call made before it stays the call's.
	arming.last_watched = 5
	assert !arming.watch_fd_background(-1, .readable, bg_cont, unsafe { nil })
	assert arming.last_watched == 5
}
