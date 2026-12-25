// vtest build: windows
module server

import core
import os
import runtime
import sync.stdatomic
import time

// VANILLA_PIN_CPUS on Windows: worker i runs on CPU i and nowhere else, and
// without it every worker runs anywhere (maybe_pin_worker).

// PnSeen is the CPUs each worker may run on, one bit each, in the order the
// workers started.
struct PnSeen {
mut:
	masks [2]u64
	n     i64
}

const pn_seen = &PnSeen{}

// pn_state is make_state, which runs on the worker's thread: setting a thread's
// CPUs tells the ones it had.
fn pn_state() voidptr {
	mut s := unsafe { pn_seen }
	was := C.SetThreadAffinityMask(C.GetCurrentThread(), 1)
	C.SetThreadAffinityMask(C.GetCurrentThread(), was)
	n := stdatomic.add_i64(&s.n, 1)
	s.masks[n - 1] = was
	return unsafe { nil }
}

fn pn_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	return .close
}

// pn_masks runs a server of two workers and returns their CPUs, lowest first.
fn pn_masks() ![]u64 {
	mut s := unsafe { pn_seen }
	stdatomic.store_i64(&s.n, 0)
	mut srv := new_server(ServerConfig{
		port:       0
		handler:    pn_handler
		make_state: pn_state
		workers:    2
	})!
	t := spawn fn [mut srv] () {
		srv.run()
	}()
	for _ in 0 .. 500 {
		if stdatomic.load_i64(&s.n) == 2 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	srv.shutdown(1000)
	t.wait()
	assert stdatomic.load_i64(&s.n) == 2
	return if s.masks[0] < s.masks[1] {
		[s.masks[0], s.masks[1]]
	} else {
		[s.masks[1], s.masks[0]]
	}
}

fn test_vanilla_pin_cpus() ! {
	if runtime.nr_cpus() < 2 {
		eprintln('[test] one CPU: nothing to tell apart')
		return
	}
	os.unsetenv('VANILLA_PIN_CPUS')
	free := pn_masks()!
	assert free[0] == free[1] && free[0] & 3 == 3, 'not pinned: ${free}'
	os.setenv('VANILLA_PIN_CPUS', '1', true)
	defer {
		os.unsetenv('VANILLA_PIN_CPUS')
	}
	assert pn_masks()! == [u64(1), 2]
	// A CPU this machine does not have leaves the thread as it was.
	if free[0] >> 63 == 0 {
		t := spawn pn_mask_of(63)
		assert t.wait() == free[0]
	}
}

// pn_mask_of is what the thread of a worker numbered `cpu` may run on.
fn pn_mask_of(cpu int) u64 {
	maybe_pin_worker(cpu)
	return C.SetThreadAffinityMask(C.GetCurrentThread(), 1)
}
