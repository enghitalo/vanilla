// vtest build: linux
// A request that goes on writing while it is parked, to a client that does not
// read (vanilla#471): the connection is closed once more than
// core.max_pending_write_bytes wait to be sent, wherever the request parks:
//   - on a fd that it has alone (/own);
//   - on one that another request waits on behind it (/head), which gets its
//     answer all the same;
//   - on another fd, stepping away from the one it shared (/step);
//   - in a connection that was taken over, whose ConnHandler parks (/up).
// So is one whose ConnHandler writes while it waits for the rest of a frame
// (/zero).
// A client that pipelines requests is not cut, whether it reads or not: with
// more than the cap waiting, its next request is neither read nor served
// (vanilla#512), and so is its next upload, which is answered before its body is
// read (vanilla#506). What it is owed for them does not count against a request
// that parks behind them.
// A client that reads is not cut, whatever the length of the response: a request
// that waits for room on its client's own socket is woken once all it wrote
// before is out (/room). And what such a client has read does not stay in the
// worker's memory while more is written (vanilla#479).
// Takeover is inert under tcc (#173): run with gcc or clang.
import core
import os
import server
import sync.stdatomic
import testkit
import time
import transport
import vtest

#include <time.h>
#include <unistd.h>
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.pipe(fds &i32) int
fn C.close(fd int) int
fn C.shutdown(fd int, how int) int
fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int
fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int

const pw_mib = 1024 * 1024
const pw_big = 16 * pw_mib // more than the cap and what the two sockets hold
const pw_piece = 4 * pw_mib // of /room
const pw_pieces = 40
const pw_upload = 1_200_000 // a body that is streamed, not buffered
const pw_nap = 128 * 1024 // of /nap and /nfile
const pw_answer_len = 'HTTP/1.1 200 OK\r\nContent-Length: ${pw_piece}\r\n\r\n'.len + pw_piece
const pw_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'

struct PwState {
mut:
	pool   i64 // read end of the pipe that the requests share, the application's
	other  i64 // of a second one
	parked i64
	steps  i64
	orphan i64
	most   i64 // bytes that pw_more found in the write buffer
	file   i64 // the fd of a file of pw_big bytes
}

const pw = &PwState{}

fn pw_append(mut out []u8, n int) {
	unsafe { out.grow_len(n) }
}

fn pw_byte(fd int) {
	mut b := u8(0)
	C.vanilla_read(fd, &b, 1)
}

// pw_more writes 1 MiB per byte it reads, and never ends.
fn pw_more(mut out []u8, fd int, _failed bool, _payload voidptr, _state voidptr, mut el core.EventLoop) core.Step {
	mut s := unsafe { pw }
	pw_byte(fd)
	if el.orphaned() {
		stdatomic.add_i64(&s.orphan, 1)
		return .done
	}
	if i64(out.len) > stdatomic.load_i64(&s.most) {
		stdatomic.store_i64(&s.most, i64(out.len))
	}
	pw_append(mut out, pw_mib)
	el.watch_fd_persistent(fd, .readable, pw_more, unsafe { nil })
	stdatomic.add_i64(&s.steps, 1)
	return .suspend
}

// pw_room writes a piece each time there is room on the client's own socket.
fn pw_room(mut out []u8, fd int, _failed bool, _payload voidptr, _state voidptr, mut el core.EventLoop) core.Step {
	mut s := unsafe { pw }
	pw_append(mut out, pw_piece)
	stdatomic.add_i64(&s.steps, 1)
	if stdatomic.load_i64(&s.steps) == pw_pieces {
		return .done
	}
	el.watch_fd(fd, .writable, pw_room, unsafe { nil })
	return .suspend
}

fn pw_late(mut out []u8, _fd int, _failed bool, _payload voidptr, _state voidptr, mut _el core.EventLoop) core.Step {
	core.append_str(mut out, pw_ok)
	return .done
}

fn pw_step(mut out []u8, fd int, _failed bool, _payload voidptr, _state voidptr, mut el core.EventLoop) core.Step {
	mut s := unsafe { pw }
	pw_byte(fd)
	pw_append(mut out, pw_big)
	el.watch_fd_persistent(int(stdatomic.load_i64(&s.other)), .readable, pw_more, unsafe { nil })
	return .suspend
}

fn pw_answer(mut out []u8, fd int, _failed bool, _payload voidptr, _state voidptr, mut _el core.EventLoop) core.Step {
	pw_byte(fd)
	core.append_str(mut out, pw_ok)
	return .done
}

fn pw_lines(buf []u8, mut out []u8, _fd int, _takeover voidptr, _state voidptr, mut el core.EventLoop) (int, core.Step) {
	mut s := unsafe { pw }
	pw_append(mut out, pw_big)
	el.watch_fd_persistent(int(stdatomic.load_i64(&s.pool)), .readable, pw_more, unsafe { nil })
	stdatomic.add_i64(&s.parked, 1)
	return buf.len, core.Step.suspend
}

// pw_zero writes 1 MiB per call and never consumes anything.
fn pw_zero(_buf []u8, mut out []u8, _fd int, _takeover voidptr, _state voidptr, mut _el core.EventLoop) (int, core.Step) {
	pw_append(mut out, pw_mib)
	stdatomic.add_i64(&pw.steps, 1)
	return 0, core.Step.done
}

// pw_words takes words of four bytes, and answers each with pw_big, later.
fn pw_words(buf []u8, mut _out []u8, _fd int, _takeover voidptr, _state voidptr, mut el core.EventLoop) (int, core.Step) {
	if buf.len < 4 {
		return 0, core.Step.done
	}
	el.watch_fd_persistent(int(stdatomic.load_i64(&pw.pool)), .readable, pw_word_done, unsafe { nil })
	stdatomic.add_i64(&pw.parked, 1)
	return 4, core.Step.suspend
}

fn pw_word_done(mut out []u8, fd int, _failed bool, _payload voidptr, _state voidptr, mut _el core.EventLoop) core.Step {
	pw_byte(fd)
	pw_append(mut out, pw_big)
	return .done
}

fn pw_handler(req []u8, mut out []u8, fd int, _state voidptr, mut el core.EventLoop) core.Step {
	mut s := unsafe { pw }
	if req[0] == `P` && req[6] == `w` {
		// The body is in: the answer waits for room on the client's own socket.
		el.watch_fd(fd, .writable, pw_late, unsafe { nil })
		return .suspend
	}
	if req[0] == `P` {
		core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Length: ${pw_piece}\r\n\r\n')
		pw_append(mut out, pw_piece)
		stdatomic.add_i64(&s.steps, 1)
		return .done
	}
	mut cont := core.WakeFn(pw_more)
	match req[5] {
		`u` {
			if !core.queue_takeover(pw_lines, unsafe { nil }) {
				return .close
			}
			core.append_str(mut out, pw_ok)
			return .done
		}
		`z`, `w` {
			next := if req[5] == `z` { pw_zero } else { pw_words }
			if !core.queue_takeover(next, unsafe { nil }) {
				return .close
			}
			core.append_str(mut out, pw_ok)
			return .done
		}
		`f` {
			core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Length: ${pw_big}\r\n\r\n')
			if !core.queue_file(int(stdatomic.load_i64(&s.file)), 0, pw_big) {
				return .close
			}
			stdatomic.add_i64(&s.parked, 1)
			return .done
		}
		`j` {
			core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Length: 30\r\n\r\n')
			if !core.queue_file(int(stdatomic.load_i64(&s.file)), 0, 30) {
				return .close
			}
			return .done
		}
		`k` {
			mut n := 0
			for i := 6; req[i] != ` `; i++ {
				n = n * 10 + int(req[i] - `0`)
			}
			core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Length: ${n}\r\n\r\n')
			pw_append(mut out, n)
			stdatomic.add_i64(&s.steps, 1)
			return .done
		}
		`n` {
			time.sleep(time.millisecond)
			stdatomic.add_i64(&s.steps, 1)
			core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Length: ${pw_nap}\r\n\r\n')
			if req[6] != `f` {
				pw_append(mut out, pw_nap)
			} else if !core.queue_file(int(stdatomic.load_i64(&s.file)), 0, pw_nap) {
				return .close
			}
			return .done
		}
		`m` { pw_append(mut out, pw_big) }
		`4` { cont = pw_few }
		`s` { cont = pw_step }
		`b` { cont = pw_answer }
		`r` {
			el.watch_fd(fd, .writable, pw_room, unsafe { nil })
			stdatomic.add_i64(&s.parked, 1)
			return .suspend
		}
		else {}
	}
	el.watch_fd_persistent(int(stdatomic.load_i64(&s.pool)), .readable, cont, unsafe { nil })
	stdatomic.add_i64(&s.parked, 1)
	return .suspend
}

struct PwRig {
mut:
	h     &vtest.Harness = unsafe { nil }
	pool  int // the write ends
	other int
	slow  int // the client that does not read
	next  int = -1 // the one behind it
}

fn pw_few(mut out []u8, fd int, _failed bool, _payload voidptr, _state voidptr, mut el core.EventLoop) core.Step {
	mut s := unsafe { pw }
	pw_byte(fd)
	pw_append(mut out, pw_mib)
	stdatomic.add_i64(&s.steps, 1)
	if stdatomic.load_i64(&s.steps) == 6 {
		return .done
	}
	el.watch_fd_persistent(fd, .readable, pw_few, unsafe { nil })
	return .suspend
}

fn pw_dial(h &vtest.Harness, path string) !int {
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	bytes := i32(128 * 1024) // set, so it does not grow
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVBUF, &bytes, 4)
	assert testkit.fd_wait_writable(fd, 5000)
	if path == '' {
		return fd
	}
	assert testkit.fd_write_all(fd, 'GET ${path} HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
	return fd
}

fn pw_start(path string, behind bool) !PwRig {
	return pw_start_with(core.Limits{}, path, behind)!
}

fn pw_start_with(limits core.Limits, path string, behind bool) !PwRig {
	mut s := unsafe { pw }
	mut a := [2]i32{}
	mut b := [2]i32{}
	C.pipe(&a[0])
	C.pipe(&b[0])
	stdatomic.store_i64(&s.pool, i64(a[0]))
	stdatomic.store_i64(&s.other, i64(b[0]))
	for p in [&s.parked, &s.steps, &s.orphan, &s.most] {
		stdatomic.store_i64(p, 0)
	}
	mut rig := PwRig{
		pool:  int(a[1])
		other: int(b[1])
		h:     vtest.start(server.ServerConfig{
			io_multiplexing: .epoll
			workers:         1
			handler:         pw_handler
			limits:          limits
		})!
	}
	rig.slow = pw_dial(rig.h, path)!
	if path in ['/up', '/zero', '/words'] {
		assert testkit.fd_read_until(rig.slow, 'ok', 5000).ends_with('ok')
		first := if path == '/words' { 'one hal' } else { 'x' }
		assert testkit.fd_write_all(rig.slow, first.bytes(), 5000)
	}
	assert path in ['', '/zero'] || pw_until(&s.parked, 1)
	if behind {
		rig.next = pw_dial(rig.h, '/behind')!
		assert pw_until(&s.parked, 2)
	}
	return rig
}

// cut reports whether the slow client's connection is closed: it is the first.
fn (mut rig PwRig) cut(wait_ms int) bool {
	left := if rig.next < 0 { i64(0) } else { i64(1) }
	mut srv := rig.h.server_ref()
	for _ in 0 .. wait_ms {
		if stdatomic.load_i64(&srv.active_conns.n) == left {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

fn (mut rig PwRig) stop() ! {
	// The server goes on, and nothing stays in flight.
	mut srv := rig.h.server_ref()
	if rig.next >= 0 {
		assert testkit.fd_read_until(rig.next, 'ok', 5000).ends_with('ok'), 'the one behind got no answer'
		C.close(rig.next)
	}
	assert srv.shutdown(2000)
	rig.h.stop()
	C.close(rig.slow)
	for fd in [rig.pool, rig.other, int(stdatomic.load_i64(&pw.pool)),
		int(stdatomic.load_i64(&pw.other))] {
		C.close(fd)
	}
}

fn pw_feed(fd int) {
	b := u8(`x`)
	C.vanilla_write(fd, &b, 1)
}

fn pw_until(n &i64, want i64) bool {
	for _ in 0 .. 5000 {
		if stdatomic.load_i64(n) >= want {
			return true
		}
		time.sleep(time.millisecond)
	}
	return false
}

// pw_feed_until_cut has the request write until its connection is closed, and
// returns how many MiB that took.
fn pw_feed_until_cut(mut rig PwRig) int {
	for i in 1 .. 40 {
		pw_feed(rig.pool)
		for _ in 0 .. 5000 {
			if rig.cut(1) || stdatomic.load_i64(&pw.steps) >= i {
				break
			}
		}
		if rig.cut(5) {
			return i
		}
	}
	return 40
}

fn test_on_its_own_fd() ! {
	mut rig := pw_start('/own', false)!
	n := pw_feed_until_cut(mut rig)
	assert n > 8 && n < 40, '${n} MiB'
	rig.stop()!
}

fn test_ahead_of_another_request() ! {
	mut rig := pw_start('/head', true)!
	n := pw_feed_until_cut(mut rig)
	assert n > 8 && n < 40, '${n} MiB'
	if stdatomic.load_i64(&pw.orphan) == 0 {
		pw_feed(rig.pool) // for the one that is gone
	}
	assert pw_until(&pw.orphan, 1)
	pw_feed(rig.pool)
	rig.stop()!
}

fn test_stepping_to_another_fd() ! {
	mut rig := pw_start('/step', true)!
	pw_feed(rig.pool)
	assert rig.cut(3000)
	pw_feed(rig.pool)
	rig.stop()!
}

fn test_a_client_that_reads_is_not_cut() ! {
	mut rig := pw_start('/room', false)!
	mut buf := []u8{len: 256 * 1024}
	mut got := 0
	mut idle := 0
	for got < pw_pieces * pw_piece {
		n := C.vanilla_read(rig.slow, buf.data, u64(buf.len))
		if n < 0 && C.errno == C.EAGAIN && idle < 5000 {
			idle++
			time.sleep(time.millisecond)
			continue
		}
		idle = 0
		assert n > 0, 'cut after ${got} of ${pw_pieces * pw_piece} bytes'
		got += n
	}
	rig.stop()!
}

// The client reads all the time, always 7 MiB behind, so the write buffer is
// never empty: it may hold what waits twice, not all that was ever sent.
fn test_a_slow_reader_does_not_fill_the_memory() ! {
	mut rig := pw_start('/own', false)!
	mut buf := []u8{len: 256 * 1024}
	mut want := 0
	mut got := 0
	for step in 1 .. 65 {
		pw_feed(rig.pool)
		assert pw_until(&pw.steps, step), 'cut after ${got} bytes'
		if step > 7 {
			want += pw_mib
		}
		mut idle := 0
		for got < want {
			n := C.vanilla_read(rig.slow, buf.data, u64(buf.len))
			if n < 0 && C.errno == C.EAGAIN && idle < 5000 {
				idle++
				time.sleep(time.millisecond)
				continue
			}
			assert n > 0, 'cut after ${got} bytes'
			got += n
		}
	}
	most := stdatomic.load_i64(&pw.most)
	assert most < 2 * core.max_pending_write_bytes + pw_mib, 'the write buffer held ${most} bytes, for at most 8 MiB that wait'
	rig.stop()!
}

fn test_in_a_taken_over_connection() ! {
	$if tinyc {
		return
	}
	mut rig := pw_start('/up', false)!
	assert rig.cut(3000)
	rig.stop()!
}

// pw_file is what /file answers with.
fn pw_file() !os.File {
	path := os.join_path(os.temp_dir(), 'vanilla_pw_${os.getpid()}')
	os.write_file_array(path, []u8{len: pw_big})!
	file := os.open(path)!
	os.rm(path)!
	stdatomic.store_i64(&pw.file, i64(file.fd))
	return file
}

// pw_uploads sends n uploads, one behind the other, until it cannot.
fn pw_uploads(fd int, n int) int {
	mut req := 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: ${pw_upload}\r\n\r\n'.bytes()
	unsafe { req.grow_len(pw_upload) }
	for i in 0 .. n {
		if !testkit.fd_write_all(fd, req, 10_000) {
			return i
		}
	}
	return n
}

// pw_read reads n bytes, and returns how many came before the end.
fn pw_read(fd int, n int) int {
	mut buf := []u8{len: 256 * 1024}
	mut got := 0
	mut idle := 0
	for got < n && idle < 5000 {
		r := C.vanilla_read(fd, buf.data, u64(buf.len))
		if r < 0 && C.errno == C.EAGAIN {
			idle++
			time.sleep(time.millisecond)
			continue
		}
		if r <= 0 {
			break
		}
		idle = 0
		got += r
	}
	return got
}

// Nothing is read at first: the uploads stop, and go on once it is.
fn test_uploads_wait_for_a_client_that_does_not_read() ! {
	mut rig := pw_start('', false)!
	sender := spawn pw_uploads(rig.slow, 12)
	assert pw_until(&pw.steps, 2)
	time.sleep(200 * time.millisecond)
	cpu := C.clock()
	time.sleep(500 * time.millisecond)
	busy := (C.clock() - cpu) * 1000 / C.CLOCKS_PER_SEC
	n := stdatomic.load_i64(&pw.steps)
	got := pw_read(rig.slow, 12 * pw_answer_len)
	sent := sender.wait()
	assert n < 7, '${n} answers of 4 MiB wait'
	assert busy < 250, 'the worker ran for ${busy} ms of 500 while it waited'
	assert got == 12 * pw_answer_len, 'cut after ${got} bytes'
	assert sent == 12
	rig.stop()!
}

// The client reads as fast as it can while it sends.
fn test_uploads_of_a_client_that_reads() ! {
	mut rig := pw_start('', false)!
	sender := spawn pw_uploads(rig.slow, 30)
	got := pw_read(rig.slow, 30 * pw_answer_len)
	sent := sender.wait()
	assert got == 30 * pw_answer_len, 'cut after ${got} bytes'
	assert sent == 30
	rig.stop()!
}

// A burst of small files, which go out from the buffer, to a client that reads
// only once it has sent all its requests: they hold it before they fill it up to
// the cap, where it would be cut.
fn test_a_burst_of_small_files_is_not_cut() ! {
	$if tinyc {
		return
	}
	mut file := pw_file()!
	mut rig := pw_start('', false)!
	count := 200_000 // 14 MB of answers, most of it their heads
	reqs := 'GET /j HTTP/1.1\r\nHost: x\r\n\r\n'.repeat(count).bytes()
	want := count * ('HTTP/1.1 200 OK\r\nContent-Length: 30\r\n\r\n'.len + 30)
	for round in 0 .. 5 {
		sender := spawn testkit.fd_write_all(rig.slow, reqs, 10_000)
		time.sleep(1000 * time.millisecond) // the worker gets as far as it goes
		got := pw_read(rig.slow, want)
		assert got == want, 'round ${round}: cut after ${got} of ${want} bytes'
		assert sender.wait()
	}
	rig.stop()!
	file.close()
}

// pw_gets sends count requests for size bytes each, pipelined.
fn pw_gets(fd int, size int, count int) bool {
	return testkit.fd_write_all(fd, 'GET /k${size} HTTP/1.1\r\nHost: x\r\n\r\n'.repeat(count).bytes(),
		10_000)
}

fn pw_gets_len(size int, count int) int {
	return count * ('HTTP/1.1 200 OK\r\nContent-Length: ${size}\r\n\r\n'.len + size)
}

// 2,000 answers of 64 KiB, 125 MiB, to a client that ends its side and reads
// nothing at first: the worker stops at the cap and waits. Then the client reads,
// and all of it comes.
fn test_pipelined_requests_wait_for_the_client() ! {
	mut rig := pw_start('', false)!
	size := 64 * 1024
	sender := spawn pw_gets(rig.slow, size, 2000)
	most := (core.max_pending_write_bytes + 6 * pw_mib) / size // 6 MiB in the two sockets
	mut n := i64(-1)
	for n != stdatomic.load_i64(&pw.steps) {
		n = stdatomic.load_i64(&pw.steps)
		time.sleep(200 * time.millisecond)
	}
	assert n * size >= core.max_pending_write_bytes && n < most, '${n} answers wait'
	cpu := C.clock()
	time.sleep(300 * time.millisecond)
	busy := (C.clock() - cpu) * 1000 / C.CLOCKS_PER_SEC
	assert busy < 150, 'the worker ran for ${busy} ms of 300 while it waited'
	assert sender.wait()
	C.shutdown(rig.slow, C.SHUT_WR)
	want := pw_gets_len(size, 2000)
	got := pw_read(rig.slow, want)
	assert got == want, 'cut after ${got} of ${want} bytes'
	assert rig.cut(5000), 'still open'
	rig.stop()!
}

// Bursts of more than the cap, to a client that reads all the time.
fn test_pipelined_requests_of_a_client_that_reads() ! {
	mut rig := pw_start('', false)!
	for size, count in {
		4096:        4000
		64 * 1024:   512
		pw_mib:      40
		4 * pw_mib:  10
		10 * pw_mib: 4 // each more than the cap
	} {
		sender := spawn pw_gets(rig.slow, size, count)
		want := pw_gets_len(size, count)
		got := pw_read(rig.slow, want)
		assert got == want, '${count} answers of ${size}: cut after ${got} of ${want} bytes'
		assert sender.wait()
	}
	rig.stop()!
}

// pw_served_meanwhile dials 100 ms from now, and returns how many answers the
// others had when its own came, or -1.
fn pw_served_meanwhile(h &vtest.Harness) i64 {
	time.sleep(100 * time.millisecond)
	fd := pw_dial(h, '/k2') or { return -1 }
	got := testkit.fd_read_until(fd, '\r\n\r\n', 20_000)
	n := stdatomic.load_i64(&pw.steps)
	C.close(fd)
	return if got.starts_with('HTTP/1.1 200') { n } else { i64(-1) }
}

// The handler takes 1 ms, and the client reads faster than that: there is always
// room in the socket. The worker's other clients get their turn all the same.
fn test_a_burst_of_a_client_that_reads_takes_turns() ! {
	mut file := pw_file()!
	for path in ['/nap', '/nfile'] {
		mut rig := pw_start('', false)!
		count := 1000
		// The burst is many times what the worker reads at once.
		reqs := 'GET ${path} HTTP/1.1\r\nHost: x\r\nX-Pad: ${'p'.repeat(1000)}\r\n\r\n'.repeat(count).bytes()
		other := spawn pw_served_meanwhile(rig.h)
		sender := spawn testkit.fd_write_all(rig.slow, reqs, 10_000)
		want := pw_gets_len(pw_nap, count)
		got := pw_read(rig.slow, want)
		served := other.wait()
		assert got == want, '${path}: cut after ${got} of ${want} bytes'
		assert sender.wait()
		assert served > 0 && served < 400, '${path}: the other client was answered after ${served}'
		rig.stop()!
	}
	file.close()
}

// 5 MiB or more of an answer wait when the request behind it parks, and that one
// writes 6 MiB. Neither is more than the cap: the client is not closed, and gets
// all of it.
fn test_a_request_that_parks_behind_what_waits() ! {
	mut rig := pw_start('', false)!
	assert pw_gets(rig.slow, 9 * pw_mib, 1)
	time.sleep(200 * time.millisecond) // the socket is full
	stdatomic.store_i64(&pw.steps, 0)
	assert testkit.fd_write_all(rig.slow, 'GET /4 HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
	assert pw_until(&pw.parked, 1)
	for step in 1 .. 7 {
		pw_feed(rig.pool)
		assert pw_until(&pw.steps, step), 'cut after ${step - 1} MiB'
	}
	assert !rig.cut(100), 'cut'
	want := pw_gets_len(9 * pw_mib, 1) + 6 * pw_mib
	got := pw_read(rig.slow, want)
	assert got == want, 'cut after ${got} of ${want} bytes'
	rig.stop()!
}

// Nor does what a request wrote before it parked count, more than the cap here: its
// client may be reading it.
fn test_what_it_wrote_before_it_parked_does_not_count() ! {
	mut rig := pw_start('/much', false)!
	pw_feed(rig.pool)
	assert pw_until(&pw.steps, 1)
	assert !rig.cut(200), 'cut'
	want := pw_big + pw_mib
	got := pw_read(rig.slow, want)
	assert got == want, 'cut after ${got} of ${want} bytes'
	rig.stop()!
}

// A client that never reads is closed at write_timeout_ms, and the next one gets
// its place.
fn test_a_client_that_never_reads_is_closed_in_time() ! {
	mut rig := pw_start_with(core.Limits{
		write_timeout_ms: 700
		max_connections:  1
	}, '', false)!
	assert pw_gets(rig.slow, 64 * 1024, 1000)
	assert pw_until(&pw.steps, 1)
	assert !rig.cut(400), 'closed before its time'
	assert rig.cut(2000), 'still open'
	assert stdatomic.load_i64(&pw.steps) < 1000
	fd := pw_dial(rig.h, '/k2')!
	assert testkit.fd_read_until(fd, '\r\n\r\n', 5000).starts_with('HTTP/1.1 200')
	C.close(fd)
	rig.stop()!
}

// They wait for the file, however little else waits: it is not read into the
// buffer (#338).
fn test_uploads_behind_a_file() ! {
	mut file := pw_file()!
	mut rig := pw_start('/file', false)!
	sender := spawn pw_uploads(rig.slow, 3)
	time.sleep(200 * time.millisecond)
	assert stdatomic.load_i64(&pw.steps) == 0, 'an upload was answered ahead of the file'
	want := 'HTTP/1.1 200 OK\r\nContent-Length: ${pw_big}\r\n\r\n'.len + pw_big + 3 * pw_answer_len
	got := pw_read(rig.slow, want)
	sent := sender.wait()
	assert got == want, 'cut after ${got} of ${want} bytes'
	assert sent == 3
	rig.stop()!
	file.close()
}

// A 100 Continue holds the connection behind a file, and the client sends the
// body all the same. Its request parks on the client's own socket. The uploads
// behind it are served: nothing of the hold is left by then.
fn test_uploads_after_a_held_100_continue() ! {
	mut file := pw_file()!
	mut rig := pw_start('/file', false)!
	time.sleep(100 * time.millisecond) // the socket is full
	expect := 'POST /w HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\nExpect: 100-continue\r\n\r\n'
	assert testkit.fd_write_all(rig.slow, expect.bytes(), 5000)
	time.sleep(100 * time.millisecond)
	assert testkit.fd_write_all(rig.slow, 'hi'.bytes(), 5000)
	time.sleep(100 * time.millisecond)
	sender := spawn pw_uploads(rig.slow, 2)
	// No 100: the body is in by the time the hold ends.
	want := 'HTTP/1.1 200 OK\r\nContent-Length: ${pw_big}\r\n\r\n'.len + pw_big +
		pw_ok.len + 2 * pw_answer_len
	got := pw_read(rig.slow, want)
	sent := sender.wait()
	assert got == want, 'stopped after ${got} of ${want} bytes'
	assert sent == 2
	rig.stop()!
	file.close()
}

fn test_a_conn_handler_that_writes_and_consumes_nothing() ! {
	$if tinyc {
		return
	}
	mut rig := pw_start('/zero', false)!
	for _ in 0 .. 60 {
		if rig.cut(2) || !testkit.fd_write_all(rig.slow, 'x'.bytes(), 5000) {
			break
		}
	}
	assert rig.cut(3000), 'still open'
	n := stdatomic.load_i64(&pw.steps) // of 1 MiB each
	assert n > 8 && n < 40, '${n} MiB'
	rig.stop()!
}

// Half a frame behind one whose answer is large: the ConnHandler adds nothing.
fn test_half_a_frame_does_not_cut_a_client_that_reads() ! {
	$if tinyc {
		return
	}
	mut rig := pw_start('/words', false)!
	pw_feed(rig.pool)
	time.sleep(100 * time.millisecond)
	got := pw_read(rig.slow, pw_big)
	assert got == pw_big, 'cut after ${got} bytes'
	rig.stop()!
}
