// A client sends requests, begins an upload too large to be buffered, and ends
// its side in the middle of it. The upload cannot complete, and gets no answer.
// The requests before it did, and their answers are still going out: they all
// arrive, and then the connection closes (RFC 9112 section 9.6, vanilla#538).
import core
import os
import server
import testkit
import time
import transport
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include <sys/socket.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int
fn C.clock() i64
fn C.shutdown(fd int, how int) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int

const cu_len = 1024 * 1024
const cu_head = 'HTTP/1.1 200 OK\r\nContent-Length: ${cu_len}\r\n\r\n'

struct Cu {
mut:
	file int = -1 // the body of an upload's answer, if it is one
}

const cu = &Cu{}

fn cu_handler(req []u8, mut out []u8, _fd int, _state voidptr, mut _el core.EventLoop) core.Step {
	if req[5] == `n` { // GET /nap: the worker is busy
		time.sleep(300 * time.millisecond)
		core.append_str(mut out, 'HTTP/1.1 204 No Content\r\n\r\n')
		return .done
	}
	if req[0] == `G` {
		core.append_str(mut out, cu_head)
		start := out.len
		unsafe {
			out.grow_len(cu_len)
			vmemset(&u8(out.data) + start, `g`, cu_len)
		}
		return .done
	}
	core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n')
	if cu.file >= 0 && core.queue_file(cu.file, 0, 1000) {
		return .done
	}
	start := out.len
	unsafe {
		out.grow_len(1000)
		vmemset(&u8(out.data) + start, `u`, 1000)
	}
	return .done
}

// cu_read_to_end reads until the connection ends, or nothing came for 5 s.
fn cu_read_to_end(fd int) []u8 {
	mut got := []u8{cap: 7 * cu_len}
	mut buf := []u8{len: 256 * 1024}
	mut idle := 0
	for idle < 5000 {
		n := C.vanilla_recv(fd, buf.data, u64(buf.len), 0)
		if n < 0 && (C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK) {
			idle++
			time.sleep(time.millisecond)
			continue
		}
		if n <= 0 {
			return got
		}
		idle = 0
		got << buf[..n]
	}
	got << '... and no end'.bytes()
	return got
}

enum Arrives {
	apart    // once the sockets are full, and its end after it
	together // with the requests, and its end after it
	with_end // while the worker is busy, which then finds it and its end at once
}

// check_cut_upload: file has the upload's answer hand its body off.
fn check_cut_upload(backend server.IOBackend, file bool, arrives Arrives) ! {
	what := '${backend}, file ${file}, ${arrives}'
	path := os.join_path(os.vtmp_dir(), 'cut_upload_${os.getpid()}')
	os.write_file(path, 'u'.repeat(1000))!
	mut f := os.open(path)!
	mut c := unsafe { cu }
	c.file = if file { f.fd } else { -1 }
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		workers:         1
		handler:         cu_handler
	})!
	defer {
		h.stop()
		f.close()
		os.rm(path) or {}
	}
	fd := transport.dial_tcp('127.0.0.1', h.port())!
	defer {
		transport.close_fd(fd)
	}
	window := 128 * 1024 // and it does not grow
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVBUF, &window, sizeof(window))
	assert testkit.fd_wait_writable(fd, 5000)
	gets := 6 // more than the sockets take, and below core.max_pending_write_bytes
	mut first := 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.repeat(gets).bytes()
	mut upload := 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1500000\r\n\r\n'.bytes()
	upload << []u8{len: 100_000}
	if arrives == .together {
		first << upload
	}
	assert testkit.fd_write_all(fd, first, 5000)
	time.sleep(200 * time.millisecond)
	if arrives == .with_end {
		busy := transport.dial_tcp('127.0.0.1', h.port())!
		defer {
			transport.close_fd(busy)
		}
		assert testkit.fd_wait_writable(busy, 5000)
		assert testkit.fd_write_all(busy, 'GET /nap HTTP/1.1\r\nHost: x\r\n\r\n'.bytes(), 5000)
		time.sleep(100 * time.millisecond)
	}
	if arrives != .together {
		assert testkit.fd_write_all(fd, upload, 5000)
	}
	if arrives == .apart {
		time.sleep(100 * time.millisecond)
	}
	C.shutdown(fd, C.SHUT_WR)
	time.sleep(300 * time.millisecond)
	cpu0 := C.clock()
	time.sleep(200 * time.millisecond)
	cpu_us := C.clock() - cpu0
	assert cpu_us < 100_000, '${what}: the worker spun on the end of the stream: ${cpu_us} us of CPU in 200 ms'
	got := cu_read_to_end(fd)
	want := (cu_head + 'g'.repeat(cu_len)).repeat(gets)
	assert got.len == want.len, '${what}: ${got.len} bytes came, not the ${want.len} of the answers'
	same := got == want.bytes()
	assert same, '${what}: not the answers'
}

fn test_kqueue_answers_before_a_cut_upload() ! {
	$if macos {
		for file in [false, true] {
			for arrives in [Arrives.apart, .together, .with_end] {
				check_cut_upload(unsafe { server.IOBackend(0) }, file, arrives)!
			}
		}
	}
}

// Not with a file: the poll worker takes none (core.queue_file), and the handler
// appends the body.
fn test_poll_answers_before_a_cut_upload() ! {
	$if linux {
		$if vanilla_poll ? {
			for arrives in [Arrives.apart, .together, .with_end] {
				check_cut_upload(.poll, false, arrives)!
			}
		}
	}
}

fn test_iocp_answers_before_a_cut_upload() ! {
	$if windows {
		for file in [false, true] {
			for arrives in [Arrives.apart, .together, .with_end] {
				check_cut_upload(.iocp, file, arrives)!
			}
		}
	}
}

fn test_epoll_answers_before_a_cut_upload() ! {
	$if linux {
		for file in [false, true] {
			for arrives in [Arrives.apart, .together, .with_end] {
				check_cut_upload(.epoll, file, arrives)!
			}
		}
	}
}
