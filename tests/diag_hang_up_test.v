// vtest build: !macos
// A caller-owned fd that several requests wait on, some to write and some to
// read (vanilla#445). It is watched for what the first of them waits for; the
// interest of one behind counts once its turn comes (core/stream_watch.v).
//
// The fd is one end of a socket pair, the check has the other: a pooled
// database connection. Every check runs twice: with requests that park, a
// connection each, and with the waits of one taken-over connection
// (watch_fd_stream), which share the engine's queue. The IOCP worker has no such
// waits: there only the first. The kqueue workers do not follow the rule yet.
//
//   GET /wN, or the line `wN` — waits for .writable, then writes one byte there
//   GET /rN, or the line `rN` — waits for .readable, then reads one byte there
// and answers `N`. A run that finds the fd not ready for it counts, and waits on.
//
// What is checked:
//   - one that waits to write runs when there is room, though one behind it
//     waits to read;
//   - one that waits to write does not run before its turn, nor wake the one
//     before it, which waits to read; it runs, on the same report or the next,
//     when its turn comes, and not before there is room;
//   - what the first one answered goes out though the next does not run yet;
//   - the same when the first one's client has left, and when it timed out;
//   - a head that asks for something else once it has run once keeps its turn;
//   - a hang-up runs them all;
//   - a refused watch_fd_stream leaves the fd as it was.
// Takeover is inert under tcc (#173): run with gcc or clang.
import core
import server
import sync.stdatomic
import testkit
import time
import transport
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <fcntl.h>
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.pipe(fds &i32) int
fn C.close(fd int) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.vanilla_send(fd int, buf voidptr, n u64, flags int) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int

const sf_max = 10
const sf_backend = unsafe { server.IOBackend(0) } // epoll, or iocp
const sf_parks = $if windows { [true] } $else { [true, false] }

// SfWait is what one wait is given (its payload).
struct SfWait {
mut:
	n int
	// What it waits for: `w` to write, `r` to read, `b` to write and then to
	// read; `o` and `x` are `w` and `r` on a fd that is not persistent.
	kind u8
	runs i64 // that did what it waited for
}

// SfState is what the worker thread and the check share: atomics.
struct SfState {
mut:
	waits   [10]SfWait
	fd      i64 = -1 // the shared fd
	made    i64
	refused i64
	unready i64 // runs that found the fd not ready for what they wait
	failed  i64 // runs that were told of an error
	orphans i64
	expired i64
}

const sf = &SfState{}

fn sf_answer(mut out []u8, n int, parked bool) {
	core.append_str(mut out, if parked {
		'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n'
	} else {
		''
	})
	out << u8(`0` + n)
	out << u8(`\n`)
}

fn sf_watch(mut el core.EventLoop, fd int, mut w SfWait, parked bool, timeout_ms int) bool {
	interest := if w.kind in [`r`, `x`] {
		core.WatchInterest.readable
	} else {
		core.WatchInterest.writable
	}
	if parked {
		if timeout_ms > 0 {
			el.watch_fd_persistent_deadline(fd, interest, sf_parked, voidptr(w), timeout_ms)
		} else {
			el.watch_fd_persistent(fd, interest, sf_parked, voidptr(w))
		}
		return true
	}
	return el.watch_fd_stream(fd, interest, sf_stream, voidptr(w),
		persistent: w.kind !in [`o`, `x`]
		timeout_ms: timeout_ms
	)
}

// sf_run does what the wait is for. False: the fd is not ready, it waits on.
fn sf_run(mut out []u8, fd int, failed bool, mut w SfWait, mut el core.EventLoop, parked bool) bool {
	mut s := unsafe { sf }
	if el.orphaned() {
		stdatomic.add_i64(&s.orphans, 1)
	}
	if failed {
		stdatomic.add_i64(&s.failed, 1)
		sf_answer(mut out, w.n, parked)
		return true
	}
	b := u8(`0` + w.n)
	mut c := u8(0)
	n := if w.kind == `r` {
		C.vanilla_recv(fd, &c, 1, C.MSG_DONTWAIT)
	} else {
		C.vanilla_send(fd, &b, 1, C.MSG_DONTWAIT | C.MSG_NOSIGNAL)
	}
	if n != 1 {
		stdatomic.add_i64(&s.unready, 1)
		sf_watch(mut el, fd, mut w, parked, 0)
		return false
	}
	stdatomic.add_i64(&w.runs, 1)
	if w.kind == `b` {
		w.kind = `r`
		sf_watch(mut el, fd, mut w, parked, 0)
		return false
	}
	sf_answer(mut out, w.n, parked)
	return true
}

fn sf_parked(mut out []u8, fd int, failed bool, payload voidptr, _state voidptr, mut el core.EventLoop) core.Step {
	mut w := unsafe { &SfWait(payload) }
	if el.timed_out() {
		mut s := unsafe { sf }
		stdatomic.add_i64(&s.expired, 1)
		sf_answer(mut out, w.n, true)
		return .done
	}
	return if sf_run(mut out, fd, failed, mut w, mut el, true) {
		core.Step.done
	} else {
		core.Step.suspend
	}
}

fn sf_stream(mut out []u8, fd int, failed bool, payload voidptr, _state voidptr, mut el core.EventLoop) core.Step {
	mut w := unsafe { &SfWait(payload) }
	if el.reason() == .timeout {
		mut s := unsafe { sf }
		stdatomic.add_i64(&s.expired, 1)
	} else if el.reason() != .cancelled {
		sf_run(mut out, fd, failed, mut w, mut el, false)
	}
	return .done
}

// sf_make makes the wait `kind``digit`. `t` is a `w` with a deadline.
fn sf_make(kind u8, digit u8, mut el core.EventLoop, parked bool) {
	mut s := unsafe { sf }
	mut w := unsafe { &s.waits[int(digit - `0`)] }
	w.n = int(digit - `0`)
	w.kind = if kind == `t` { u8(`w`) } else { kind }
	ok := sf_watch(mut el, int(stdatomic.load_i64(&s.fd)), mut w, parked, if kind == `t` {
		30
	} else {
		0
	})
	stdatomic.add_i64(if ok { &s.made } else { &s.refused }, 1)
}

fn sf_lines(buf []u8, mut _out []u8, _fd int, _takeover voidptr, _state voidptr, mut el core.EventLoop) (int, core.Step) {
	mut pos := 0
	for pos + 3 <= buf.len {
		sf_make(buf[pos], buf[pos + 1], mut el, false)
		pos += 3
	}
	return pos, core.Step.done
}

fn sf_handler(req []u8, mut out []u8, _fd int, _state voidptr, mut el core.EventLoop) core.Step {
	if req[5] == `u` {
		if !core.queue_takeover(sf_lines, unsafe { nil }) {
			return .close
		}
		core.append_str(mut out, 'HTTP/1.1 101 Switching Protocols\r\n\r\n')
		return .done
	}
	sf_make(req[5], req[6], mut el, true)
	return .suspend
}

// SfRig is one check's server, shared fd and clients.
struct SfRig {
mut:
	h      &vtest.Harness = unsafe { nil }
	parked bool
	peer   int    // the other end of the shared fd
	fds    []int  // the clients: one per wait that parks, or the one of the streams
	got    string // what the streams' client has read
}

fn sf_start(parked bool) !SfRig {
	mut s := unsafe { sf }
	for p in [&s.made, &s.refused, &s.unready, &s.failed, &s.orphans, &s.expired] {
		stdatomic.store_i64(p, 0)
	}
	for i in 0 .. sf_max {
		stdatomic.store_i64(&s.waits[i].runs, 0)
	}
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	C.fcntl(int(sv[0]), C.F_SETFL, C.O_NONBLOCK)
	stdatomic.store_i64(&s.fd, i64(sv[0]))
	mut rig := SfRig{
		parked: parked
		peer:   int(sv[1])
		h:      vtest.start(server.ServerConfig{
			io_multiplexing: sf_backend
			workers:         1
			handler:         sf_handler
		})!
	}
	if !parked {
		rig.fds << sf_dial(rig.h)!
		assert testkit.fd_write_all(rig.fds[0], 'GET /up HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
		assert testkit.fd_read_until(rig.fds[0], '\r\n\r\n', 5000).contains('101')
	}
	return rig
}

fn sf_dial(h &vtest.Harness) !int {
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	if !testkit.fd_wait_writable(fd, 5000) {
		return error('no connection')
	}
	return fd
}

// wait makes the waits of `list` ('w0 r1'), in this order.
fn (mut rig SfRig) wait(list string) ! {
	mut s := unsafe { sf }
	for what in list.split(' ') {
		made := stdatomic.load_i64(&s.made)
		mut fd := 0
		if rig.parked {
			fd = sf_dial(rig.h)!
			rig.fds << fd
			assert testkit.fd_write_all(fd, 'GET /${what} HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
		} else {
			assert testkit.fd_write_all(rig.fds[0], '${what}\n'.bytes(), 5000)
		}
		assert sf_until(&s.made, made + 1), 'the wait ${what} was not made'
	}
}

fn (mut rig SfRig) stop() {
	mut s := unsafe { sf }
	for fd in rig.fds {
		if fd >= 0 {
			C.close(fd)
		}
	}
	rig.h.stop()
	C.close(rig.peer)
	C.close(int(stdatomic.load_i64(&s.fd)))
}

// answered reports whether the wait n's client got its answer.
fn (mut rig SfRig) answered(n int) bool {
	if rig.parked {
		return testkit.fd_read_until(rig.fds[n], '${n}\n', 3000).ends_with('${n}\n')
	}
	if !rig.got.contains('${n}\n') {
		rig.got += testkit.fd_read_until(rig.fds[0], '${n}\n', 3000)
	}
	return rig.got.contains('${n}\n')
}

fn sf_until(counter &i64, want i64) bool {
	for _ in 0 .. 3000 {
		if stdatomic.load_i64(counter) == want {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

fn sf_runs(n int) i64 {
	return stdatomic.load_i64(&sf.waits[n].runs)
}

// fill leaves no room in the shared fd; the peer's drain gives it back. On
// Windows the pair is a TCP connection: what goes over to the peer's end
// meanwhile makes room again, until that is full too.
fn (rig &SfRig) fill() {
	chunk := []u8{len: 65536, init: `f`}
	mut full := 0
	for full < 5 {
		full++
		for C.vanilla_send(int(stdatomic.load_i64(&sf.fd)), chunk.data, u64(chunk.len), C.MSG_DONTWAIT) > 0 {
			full = 0
		}
		$if windows {
			time.sleep(10 * time.millisecond)
		}
	}
}

fn (rig &SfRig) drain() {
	mut buf := []u8{len: 65536}
	for C.vanilla_recv(rig.peer, buf.data, u64(buf.len), C.MSG_DONTWAIT) > 0 {
	}
}

fn (rig &SfRig) reply() {
	b := u8(`a`)
	assert C.vanilla_send(rig.peer, &b, 1, 0) == 1
}

fn sf_pause() {
	time.sleep(40 * time.millisecond)
}

fn test_a_writer_before_a_reader() ! {
	for parked in sf_parks {
		mut rig := sf_start(parked)!
		rig.fill()
		rig.wait('w0 r1')!
		sf_pause()
		assert sf_runs(0) == 0
		rig.drain()
		assert rig.answered(0), 'parked=${parked}: the first one never wrote'
		sf_pause()
		assert sf_runs(1) == 0
		rig.reply()
		assert rig.answered(1), 'parked=${parked}: the one behind never read'
		assert stdatomic.load_i64(&sf.unready) == 0
		rig.stop()
	}
}

fn test_a_reader_before_writers() ! {
	for parked in sf_parks {
		mut rig := sf_start(parked)!
		rig.wait('r0 w1 w2 r3')!
		sf_pause()
		assert stdatomic.load_i64(&sf.unready) == 0, 'parked=${parked}: the first one ran with nothing to read'
		assert sf_runs(1) == 0, 'parked=${parked}: the second one ran before its turn'
		rig.reply()
		assert rig.answered(0) && rig.answered(1) && rig.answered(2), 'parked=${parked}'
		sf_pause()
		assert sf_runs(3) == 0
		rig.reply()
		assert rig.answered(3), 'parked=${parked}'
		assert stdatomic.load_i64(&sf.unready) == 0
		rig.stop()
	}
}

// The second one's turn comes with the fd full. The first one's answer does not
// wait for it.
fn test_the_next_one_waits_for_its_own_interest() ! {
	for parked in sf_parks {
		mut rig := sf_start(parked)!
		rig.fill()
		rig.wait('r0 w1')!
		rig.reply()
		assert rig.answered(0), 'parked=${parked}: the first answer did not come'
		sf_pause()
		assert stdatomic.load_i64(&sf.unready) == 0, 'parked=${parked}: the second one ran with the fd full'
		rig.drain()
		assert rig.answered(1), 'parked=${parked}: the second one never ran'
		rig.stop()
	}
}

// The first one's client leaves: its place is a tombstone's, which waits for
// the same as before.
fn test_a_writer_whose_client_left() ! {
	mut rig := sf_start(true)!
	mut srv := rig.h.server_ref()
	rig.fill()
	rig.wait('w0 r1')!
	C.close(rig.fds[0])
	assert sf_until(&srv.active_conns.n, 1)
	rig.fds[0] = -1
	rig.reply()
	sf_pause()
	assert sf_runs(1) == 0
	rig.drain()
	assert sf_until(&sf.orphans, 1), 'the tombstone never ran'
	assert rig.answered(1)
	assert stdatomic.load_i64(&sf.unready) == 0
	rig.stop()
}

fn test_a_writer_that_timed_out() ! {
	for parked in sf_parks {
		mut rig := sf_start(parked)!
		rig.fill()
		rig.wait('t0 r1')!
		assert sf_until(&sf.expired, 1)
		rig.reply()
		sf_pause()
		assert sf_runs(1) == 0, 'parked=${parked}'
		rig.drain()
		assert sf_until(&sf.orphans, 1), 'parked=${parked}: the tombstone never ran'
		assert rig.answered(1), 'parked=${parked}'
		assert stdatomic.load_i64(&sf.unready) == 0
		rig.stop()
	}
}

// `b` writes its query, then waits for the reply, with the next one's query
// behind it: the usual exchange.
fn test_a_head_that_writes_then_reads() ! {
	for parked in sf_parks {
		mut rig := sf_start(parked)!
		rig.fill()
		rig.wait('b0 b1')!
		rig.drain()
		assert sf_until(&sf.waits[0].runs, 1), 'parked=${parked}: the first query did not go out'
		sf_pause()
		assert sf_runs(1) == 0
		rig.reply()
		assert rig.answered(0), 'parked=${parked}'
		assert sf_until(&sf.waits[1].runs, 1), 'parked=${parked}: the second query did not go out'
		rig.reply()
		assert rig.answered(1), 'parked=${parked}'
		assert stdatomic.load_i64(&sf.unready) == 0
		rig.stop()
	}
}

fn test_a_hang_up_runs_them_all() ! {
	for parked in sf_parks {
		mut rig := sf_start(parked)!
		rig.fill()
		rig.wait('w0 r1 w2')!
		C.close(rig.peer)
		assert sf_until(&sf.failed, 3), 'parked=${parked}: ${stdatomic.load_i64(&sf.failed)} of 3 were told'
		assert rig.answered(2)
		mut other := [2]i32{}
		C.pipe(&other[0]) // for rig.stop() to close
		C.close(int(other[1]))
		rig.peer = int(other[0])
		rig.stop()
	}
}

// The fd is the first one's own: a second wait there is refused, and the first
// goes on waiting for what it did.
fn test_a_refused_wait_changes_nothing() ! {
	if false !in sf_parks {
		return
	}
	mut rig := sf_start(false)!
	rig.fill()
	rig.wait('o0')!
	assert testkit.fd_write_all(rig.fds[0], 'x1\n'.bytes(), 5000)
	assert sf_until(&sf.refused, 1)
	rig.drain()
	assert rig.answered(0), 'the refused wait changed what the fd is watched for'
	rig.stop()
}

// A wait behind the first is made again, for something else: that is what the fd
// is watched for once its turn comes.
fn test_a_wait_behind_that_changes_its_mind() ! {
	if false !in sf_parks {
		return
	}
	mut rig := sf_start(false)!
	rig.wait('r0 r1 w1')!
	sf_pause()
	assert stdatomic.load_i64(&sf.unready) == 0 && sf_runs(1) == 0
	rig.reply()
	assert rig.answered(0)
	assert rig.answered(1), 'it still waits for what it asked first'
	assert stdatomic.load_i64(&sf.unready) == 0
	rig.stop()
}

// A wait behind the first is made again, with the same payload.
fn test_a_wait_behind_made_again() ! {
	if false !in sf_parks {
		return
	}
	mut rig := sf_start(false)!
	rig.fill()
	rig.wait('w0 r1 r1')!
	rig.drain()
	assert rig.answered(0), 'the one behind changed what the fd is watched for'
	rig.reply()
	assert rig.answered(1)
	assert stdatomic.load_i64(&sf.unready) == 0
	rig.stop()
}

fn dg_line(what string) {
	eprintln('DIAG ${what}: made=${stdatomic.load_i64(&sf.made)} failed=${stdatomic.load_i64(&sf.failed)} unready=${stdatomic.load_i64(&sf.unready)} runs=${sf_runs(0)},${sf_runs(1)},${sf_runs(2)}')
}

fn test_diag_hang_up() ! {
	for list in ['w0 r1 w2', 'r0 w1 r2'] {
		for round in 0 .. 12 {
			mut rig := sf_start(true)!
			rig.fill()
			rig.wait(list)!
			dg_line('${list} ${round} waiting')
			C.close(rig.peer)
			for _ in 0 .. 60 {
				if stdatomic.load_i64(&sf.failed) == 3 {
					break
				}
				time.sleep(10 * time.millisecond)
			}
			dg_line('${list} ${round} closed ')
			mut other := [2]i32{}
			C.pipe(&other[0])
			C.close(int(other[1]))
			rig.peer = int(other[0])
			rig.stop()
		}
	}
}

// How much room comes back after fill(), with the peer reading nothing.
fn test_diag_room_after_fill() ! {
	for round in 0 .. 6 {
		mut rig := sf_start(true)!
		rig.fill()
		chunk := []u8{len: 65536}
		mut line := ''
		sw := time.new_stopwatch()
		for sw.elapsed() < 1500 * time.millisecond {
			n := C.vanilla_send(int(stdatomic.load_i64(&sf.fd)), chunk.data, u64(chunk.len), C.MSG_DONTWAIT)
			if n > 0 {
				line += ' ${sw.elapsed().milliseconds()}ms:${n}'
			}
			time.sleep(5 * time.millisecond)
		}
		eprintln('DIAG room ${round}:${line}')
		rig.stop()
	}
}
