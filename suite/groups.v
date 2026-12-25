module main

import os
import sync
import time

// Groups are the process groups of the files running now. A Ctrl-C reaches
// only the runner's own group, so the runner passes it on.
@[heap]
struct Groups {
mut:
	mu   sync.Mutex
	pids []int
}

const groups = &Groups{}

// start runs `p` in a group of its own.
fn (g &Groups) start(mut p os.Process) ! {
	mut m := unsafe { g }
	p.use_pgroup = true
	m.mu.lock()
	p.run()
	if p.pid > 0 {
		m.pids << p.pid
	}
	m.mu.unlock()
	if p.pid <= 0 {
		return error('cannot start a process')
	}
}

fn (g &Groups) remove(pid int) {
	mut m := unsafe { g }
	m.mu.lock()
	m.pids = m.pids.filter(it != pid)
	m.mu.unlock()
}

// kill ends what is running. It is called by a signal too, which may have come
// to the thread that holds the lock: so it does not wait for it forever.
fn (g &Groups) kill() {
	mut m := unsafe { g }
	for _ in 0 .. 100 {
		if m.mu.try_lock() {
			break
		}
		time.sleep(time.millisecond)
	}
	for pid in m.pids {
		C.kill(-pid, C.SIGKILL)
	}
}

// interrupted ends the round, and what is running with it. A signal may come in
// the middle of anything, an allocation too: so nothing here takes memory.
fn interrupted(_ os.Signal) {
	groups.kill()
	C._exit(130)
}
