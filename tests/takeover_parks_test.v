// A taken-over connection whose ConnHandler parks on every small frame
// (vanilla#498): what its client has sent meanwhile stays where it is in the
// read buffer. Moved to the front at each park, a full buffer cost the square of
// its size. The ConnHandler sees each frame once and in order, and counts what
// was moved by the address it is given.
// Takeover is inert under tcc (#173): run with gcc or clang.
import core
import server
import sync.stdatomic
import testkit
import time
import transport
import vtest

#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.close(fd int) int
fn C.shutdown(fd int, how int) int
fn C.clock() i64 // CPU time of the process, in us
fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int

const pk_backend = unsafe { server.IOBackend(0) } // epoll, kqueue or IOCP
const pk_frame = 5 // a number, then a `;`
const pk_frames = 100_000

struct PkState {
mut:
	ready i64  // one end of a socket pair that holds a byte: a park there ends at once
	gate  i64  // of one that the test writes: the first frame parks there
	step  bool // every frame parks on the gate, and takes a byte of it
	at    i64  // the address of the next frame, if nothing moves
	from  i64  // where the last move put the bytes, and how far from there
	far   i64  // a frame was given
	moved i64  // bytes that were given at another address
	next  i64
	wrong i64
}

const pk = &PkState{}

fn pk_resume(mut _out []u8, fd int, _failed bool, _payload voidptr, _state voidptr, mut _el core.EventLoop) core.Step {
	if pk.step {
		mut b := u8(0)
		C.vanilla_read(fd, &b, 1)
	}
	return .done
}

fn pk_frames_in(buf []u8, mut out []u8, _fd int, _takeover voidptr, _state voidptr, mut el core.EventLoop) (int, core.Step) {
	if buf.len < pk_frame {
		return 0, core.Step.done
	}
	mut s := unsafe { pk }
	if i64(u64(buf.data)) != s.at {
		s.moved += buf.len
		s.from = i64(u64(buf.data))
	}
	if i64(u64(buf.data)) - s.from > s.far {
		s.far = i64(u64(buf.data)) - s.from
	}
	s.at = i64(u64(buf.data)) + pk_frame
	n := int(buf[0]) | int(buf[1]) << 8 | int(buf[2]) << 16 | int(buf[3]) << 24
	if n != s.next || buf[4] != `;` {
		s.wrong++
	}
	stdatomic.store_i64(&s.next, s.next + 1)
	if n == pk_frames - 1 {
		core.append_str(mut out, 'end\n')
		return pk_frame, core.Step.done
	}
	el.watch_fd_persistent(int(if n == 0 || s.step { s.gate } else { s.ready }), .readable, pk_resume,
		unsafe { nil })
	return pk_frame, core.Step.suspend
}

// pk_handler hands the connection over; for a POST, once the gate opens.
fn pk_handler(req []u8, mut out []u8, _fd int, _state voidptr, mut el core.EventLoop) core.Step {
	if req[0] == `P` {
		el.watch_fd_persistent(int(pk.gate), .readable, pk_hand_over, unsafe { nil })
		return .suspend
	}
	return pk_take(mut out)
}

fn pk_hand_over(mut out []u8, fd int, _failed bool, _payload voidptr, _state voidptr, mut _el core.EventLoop) core.Step {
	mut b := u8(0)
	C.vanilla_read(fd, &b, 1)
	return pk_take(mut out)
}

fn pk_take(mut out []u8) core.Step {
	if !core.queue_takeover(pk_frames_in, unsafe { nil }) {
		return .close
	}
	core.append_str(mut out, 'up\n')
	return .done
}

fn pk_send(fd int, bytes []u8) bool {
	return testkit.fd_write_all(fd, bytes, 30_000)
}

fn check_parks(max_request_bytes int, step bool) ! {
	mut s := unsafe { pk }
	mut a := [2]i32{}
	mut b := [2]i32{}
	C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &a[0])
	C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &b[0])
	unsafe {
		*s = PkState{
			ready: i64(a[0])
			gate:  i64(b[0])
			step:  step
		}
	}
	one := u8(1)
	hundred := []u8{len: 100}
	C.vanilla_write(int(a[1]), &one, 1)
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: pk_backend
		workers:         1
		handler:         pk_handler
		limits:          server.Limits{
			max_request_bytes: max_request_bytes
		}
	})!
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	assert testkit.fd_write_all(fd, 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
	assert testkit.fd_read_until(fd, 'up\n', 5000) == 'up\n'
	mut frames := []u8{cap: pk_frames * pk_frame}
	for n in 0 .. pk_frames {
		frames << [u8(n), u8(n >> 8), u8(n >> 16), u8(n >> 24), `;`]
	}
	mut ahead := 0
	if step {
		// The client stays 400 frames ahead, so the buffer is never empty.
		ahead = 400 * pk_frame
		assert testkit.fd_write_all(fd, frames[..ahead], 5000)
		for n := 100; n <= pk_frames - 400; n += 100 {
			assert testkit.fd_write_all(fd, frames[ahead..ahead + 100 * pk_frame], 5000)
			ahead += 100 * pk_frame
			C.vanilla_write(int(b[1]), hundred.data, 100)
			sw := time.new_stopwatch()
			for stdatomic.load_i64(&s.next) <= n {
				assert sw.elapsed() < 5 * time.second, 'stopped at frame ${s.next}'
				time.sleep(20 * time.microsecond)
			}
		}
		for _ in 0 .. 4 {
			C.vanilla_write(int(b[1]), hundred.data, 100)
		}
	}
	sender := spawn pk_send(fd, frames[ahead..])
	if !step {
		time.sleep(300 * time.millisecond) // the buffer is as full as it gets
		C.vanilla_write(int(b[1]), &one, 1)
	}
	got := testkit.fd_read_until(fd, 'end\n', 30_000)
	sent := sender.wait()
	h.stop()
	C.close(fd)
	for f in [a[0], a[1], b[0], b[1]] {
		C.close(int(f))
	}
	assert got == 'end\n', 'stopped at frame ${s.next}'
	assert sent && s.wrong == 0 && s.next == pk_frames
	// It moves when it grows, and when half of a full buffer is consumed.
	assert !step || s.far < 64 * 1024, 'the consumed bytes kept ${s.far} bytes of the buffer'
	assert s.moved < 3 * frames.len, '${s.moved} bytes moved, for ${frames.len} received'
}

fn test_frames_that_park_stay_in_place() ! {
	$if tinyc {
		return
	}
	check_parks(0, false)!
}

// The buffer is full, with more in the socket, for most of the test.
fn test_frames_behind_a_full_buffer() ! {
	$if tinyc {
		return
	}
	check_parks(64 * 1024, false)!
}

fn test_a_client_that_stays_ahead_does_not_grow_the_buffer() ! {
	$if tinyc {
		return
	}
	check_parks(0, true)!
}

// The client leaves while the first frame is parked, with the buffer full and
// more in the socket: the connection ends then, not with the park, and no frame
// behind it is served.
fn test_a_client_that_leaves_behind_a_full_buffer() ! {
	$if windows {
		return // no receive waits there for the FIN (arm_recv): it is seen when the park ends
	}
	$if tinyc {
		return
	}
	check_leaves_behind_a_full_buffer(false)!
}

// The same, and the buffer was full before the connection was handed over.
fn test_kqueue_a_client_that_leaves_behind_a_buffer_full_since_http() ! {
	$if macos && !tinyc {
		check_leaves_behind_a_full_buffer(true)!
	}
}

fn check_leaves_behind_a_full_buffer(late bool) ! {
	mut s := unsafe { pk }
	mut b := [2]i32{}
	C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &b[0])
	unsafe {
		*s = PkState{
			gate: i64(b[0])
			step: true
		}
	}
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: pk_backend
		workers:         1
		handler:         pk_handler
		limits:          server.Limits{
			max_request_bytes: 8192
		}
	})!
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	if late {
		assert testkit.fd_write_all(fd, 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n'.bytes(), 5000)
	} else {
		assert testkit.fd_write_all(fd, 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
		assert testkit.fd_read_until(fd, 'up\n', 5000) == 'up\n'
	}
	mut frames := []u8{cap: 4000 * pk_frame}
	for n in 0 .. 4000 {
		frames << [u8(n), u8(n >> 8), u8(n >> 16), u8(n >> 24), `;`]
	}
	assert testkit.fd_write_all(fd, frames, 5000)
	time.sleep(100 * time.millisecond)
	if late {
		one := u8(1)
		C.vanilla_write(int(b[1]), &one, 1)
		assert testkit.fd_read_until(fd, 'up\n', 5000) == 'up\n'
	}
	$if macos {
		cpu0 := C.clock()
		time.sleep(300 * time.millisecond)
		cpu_us := C.clock() - cpu0
		assert cpu_us < 20_000, 'the worker spun on what it has no room for: ${cpu_us} us of CPU in 300 ms'
	}
	C.shutdown(fd, C.SHUT_WR)
	srv := h.server_ref()
	mut left := i64(1)
	for _ in 0 .. 500 {
		left = stdatomic.load_i64(&srv.active_conns.n)
		if left == 0 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	served := stdatomic.load_i64(&s.next)
	h.stop()
	C.close(fd)
	C.close(int(b[0]))
	C.close(int(b[1]))
	assert left == 0, 'the connection stays for as long as the park does'
	assert served == 1
}
