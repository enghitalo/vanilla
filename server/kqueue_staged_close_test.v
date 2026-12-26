// vtest build: macos
module server

// The staged close of a connection (close_drained, vanilla#272), one worker step at a
// time: what the end-to-end checks cannot order.
import core
import kqueue
import time

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.dup(fd int) int
fn C.vanilla_send(fd int, buf voidptr, len u64, flags int) int
fn C.vanilla_recv(fd int, buf voidptr, len u64, flags int) int

fn sc_worker() KqWorker {
	mut dead := &KqConn{}
	return KqWorker{
		kq:       kqueue.create_kqueue_fd()
		dead:     dead
		conns:    []&KqConn{len: 256, init: unsafe { nil }}
		watches:  []KqWatch{len: 256}
		active:   &core.Counter{}
		inflight: &core.Counter{}
		life:     &core.Counter{}
	}
}

// sc_pair is a connection of w's that answered and is to close, and its client.
fn sc_pair(mut w KqWorker) (int, int, &KqConn) {
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	for fd in sv {
		C.fcntl(fd, C.F_SETFL, C.O_NONBLOCK)
		size := 512 * 1024
		C.setsockopt(fd, C.SOL_SOCKET, C.SO_SNDBUF, &size, 4)
		C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVBUF, &size, 4)
	}
	fd := int(sv[0])
	mut cs := w.conn_for(fd)
	w.active.n++
	return fd, int(sv[1]), cs
}

// A late EVFILT_WRITE neither closes a connection that waits for its client's end
// nor gives it more time, and its timer goes with it.
fn test_a_late_write_event_changes_nothing() {
	mut w := sc_worker()
	fd, peer, mut cs := sc_pair(mut w)
	w.begin_close(fd, mut cs)
	assert !w.end_burst(fd, mut cs)
	assert cs.fin_sent && w.active.n == 1
	assert w.timers.len == 1 && cs.park_timer == 0
	at := w.timers[0].at
	w.on_writable(fd, mut cs, false)
	assert w.active.n == 1 && w.timers.len == 1 && w.timers[0].at == at
	mut b := [8]u8{}
	assert C.vanilla_recv(peer, &b[0], 8, 0) == 0, 'the client was not told'
	C.close(peer)
	w.discard_while_closing(fd, mut cs)
	assert w.active.n == 0 && w.timers.len == 0 && !cs.fin_sent && cs.park_timer < 0
	C.close(w.kq)
}

// What a response made the buffers grow to goes back when the staged close begins,
// not at its end.
fn test_grown_buffers_go_back_at_the_shutdown() {
	mut w := sc_worker()
	fd, peer, mut cs := sc_pair(mut w)
	unsafe {
		cs.read_buf.grow_len(40 * 1024)
		cs.write_buf.grow_len(400 * 1024)
	}
	w.begin_close(fd, mut cs)
	w.end_burst(fd, mut cs)
	assert cs.fin_sent, 'the response did not fit in the socket'
	assert cs.read_buf.cap == kq_read_buf_cap && cs.write_buf.cap == kq_write_buf_cap, 'kept ${cs.read_buf.cap} and ${cs.write_buf.cap} bytes'
	C.close(peer)
	w.discard_while_closing(fd, mut cs)
	assert w.active.n == 0
	C.close(w.kq)
}

fn sc_too_much(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	unsafe { out.grow_len(core.max_pending_write_bytes + 1) }
	return 1, core.Step.done
}

// A taken-over connection whose client reads nothing gets one flush. The write
// deadline of what is dropped then goes too, and does not cut the staged close.
fn test_no_write_deadline_is_left_on_a_staged_close() {
	mut w := sc_worker()
	w.limits = Limits{
		write_timeout_ms: 300
	}
	w.now = time.sys_mono_now()
	fd, peer, mut cs := sc_pair(mut w)
	cs.takeover = sc_too_much
	cs.read_buf << [u8(1), 2]
	w.dispatch(fd, mut cs)
	w.end_burst(fd, mut cs)
	assert cs.fin_sent && w.active.n == 1
	assert cs.write_deadline == 0 && w.parked == 0, 'deadline ${cs.write_deadline}, parked ${w.parked}'
	w.now = time.sys_mono_now() + 400 * 1_000_000
	w.sweep_timeouts()
	assert w.active.n == 1, 'cut at the write timeout'
	C.close(peer)
	w.discard_while_closing(fd, mut cs)
	assert w.active.n == 0 && w.parked == 0
	C.close(w.kq)
}

// One event drops a bounded part of what a client that never stops sending sent,
// also with a buffer that a large request grew.
fn test_one_event_drops_a_bounded_part() {
	mut w := sc_worker()
	fd, peer, mut cs := sc_pair(mut w)
	w.begin_close(fd, mut cs)
	w.end_burst(fd, mut cs)
	block := []u8{len: 4096}
	mut sent := 0
	for {
		n := C.vanilla_send(peer, block.data, 4096, 0)
		if n <= 0 {
			break
		}
		sent += n
	}
	most := kq_discard_most
	assert sent > most, 'the sockets hold too little for this check: ${sent}'
	cs.read_buf = []u8{cap: 4 * most}
	w.discard_while_closing(fd, mut cs)
	assert w.active.n == 1
	mut left := 0
	mut b := []u8{len: 65536}
	for {
		n := C.vanilla_recv(fd, b.data, 65536, 0)
		if n <= 0 {
			break
		}
		left += n
	}
	assert left == sent - most, '${left} left of ${sent}'
	C.close(peer)
	w.discard_while_closing(fd, mut cs)
	assert w.active.n == 0
	C.close(w.kq)
}

// At the limit all that has arrived is read before the close, which would reset the
// connection otherwise. A reset throws away what the client has not read.
fn test_the_limit_reads_all_there_is() {
	mut w := sc_worker()
	fd, peer, mut cs := sc_pair(mut w)
	w.begin_close(fd, mut cs)
	w.end_burst(fd, mut cs)
	copy := C.dup(fd) // to look at what is left
	block := []u8{len: 4096}
	for C.vanilla_send(peer, block.data, 4096, 0) > 0 {
	}
	w.now = w.timers[0].at - 1
	w.fire_timers()
	assert w.active.n == 1, 'cut before its time'
	w.now++
	w.fire_timers()
	assert w.active.n == 0 && w.timers.len == 0
	assert C.vanilla_recv(copy, block.data, 4096, 0) < 0, 'closed with bytes unread'
	C.close(copy)
	C.close(peer)
	C.close(w.kq)
}
