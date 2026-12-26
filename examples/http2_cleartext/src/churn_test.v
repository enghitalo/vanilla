// vtest build: linux
module main

// Connection churn costs no memory (#269): an h2 connection's state (the
// bridge's buffers, its http2.ServerConn with the HPACK table and the stream
// states) goes back to a per-worker pool when the connection closes, and the
// next connection takes it from there. Under -gc none nothing is ever freed,
// so state allocated per connection would grow the heap with every one. The
// client below allocates nothing per connection (raw sockets, one buffer), so
// the growth glibc's mallinfo2 reports is the server's. Linux, -gc none only:
// a collector would free what leaks, and ThreadSanitizer's allocator hides
// malloc from mallinfo2.
import http2
import server
import vtest

#include <sys/socket.h>
#include <malloc.h>
#include "@VMODROOT/core/libc_shim.h"

struct C.mallinfo2 {
	uordblks u64 // bytes in chunks in use, over every arena
	hblkhd   u64 // bytes in chunks mmapped on their own
}

fn C.mallinfo2() C.mallinfo2
fn C.socket(domain int, typ int, protocol int) int
fn C.connect(fd int, addr voidptr, len u32) int
fn C.vanilla_send(fd int, buf voidptr, n u64, flags int) int
fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int

const churn_body = 'hello over one handler\n'

fn churn_heap() i64 {
	mi := C.mallinfo2()
	return i64(mi.uordblks) + i64(mi.hblkhd)
}

// churn_request is one connection's whole opening: the preface, the SETTINGS
// a browser sends, and GET / with a literal it asks the HPACK table to index
// (as browsers do).
fn churn_request() []u8 {
	mut b := []u8{}
	b << http2.preface
	http2.write_settings(mut b, [http2.Setting{ id: 1, val: 65536 }, http2.Setting{ id: 2, val: 0 },
		http2.Setting{ id: 4, val: 131072 }, http2.Setting{ id: 6, val: 262144 }])
	mut block := []u8{}
	http2.encode_indexed(mut block, 2) // :method GET
	http2.encode_indexed(mut block, 6) // :scheme http
	http2.encode_indexed(mut block, 4) // :path /
	block << u8(0x41) // :authority, a literal with incremental indexing
	block << u8(6)
	block << 'x.test'.bytes()
	http2.write_frame_header(mut b, .headers, http2.flag_end_headers | http2.flag_end_stream, 1,
		block.len)
	b << block
	return b
}

// churn_has reports whether buf[..n] holds want, without allocating.
@[direct_array_access]
fn churn_has(buf []u8, n int, want string) bool {
	m := want.len
	for i := 0; i + m <= n; i++ {
		mut hit := true
		for j in 0 .. m {
			if buf[i + j] != want[j] {
				hit = false
				break
			}
		}
		if hit {
			return true
		}
	}
	return false
}

// churn_one connects to 127.0.0.1:port, sends req, reads until `want`
// arrived, and closes.
fn churn_one(port int, req []u8, want string, mut buf []u8) bool {
	fd := C.socket(C.AF_INET, C.SOCK_STREAM, 0)
	if fd < 0 {
		return false
	}
	defer {
		C.close(fd)
	}
	mut a := [16]u8{}
	unsafe {
		*(&u16(&a[0])) = u16(C.AF_INET)
	}
	a[2] = u8(port >> 8)
	a[3] = u8(port & 0xff)
	a[4] = 127
	a[7] = 1
	if C.connect(fd, voidptr(&a[0]), 16) != 0 {
		return false
	}
	if C.vanilla_send(fd, req.data, u64(req.len), C.MSG_NOSIGNAL) != req.len {
		return false
	}
	mut got := 0
	for got < buf.len {
		n := C.vanilla_recv(fd, unsafe { &u8(buf.data) + got }, u64(buf.len - got), 0)
		if n <= 0 {
			return false
		}
		got += n
		if churn_has(buf, got, want) {
			return true
		}
	}
	return false
}

// churn_grown is how much the heap grows over `conns` connections that each
// send req and wait for `want`, after a warm-up.
fn churn_grown(req []u8, want string, conns int) !i64 {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: .epoll
		handler:         handle
		make_state:      make_worker
		workers:         2
	})!
	defer {
		h.stop()
	}
	mut buf := []u8{len: 128 * 1024}
	for _ in 0 .. 200 {
		assert churn_one(h.port(), req, want, mut buf), 'warm-up connection failed'
	}
	before := churn_heap()
	for _ in 0 .. conns {
		assert churn_one(h.port(), req, want, mut buf), 'connection failed'
	}
	return churn_heap() - before
}

// churn_measures: takeover is inert under tcc, a collector frees what a
// connection leaks, and ThreadSanitizer's allocator hides from mallinfo2.
fn churn_measures() bool {
	$if tinyc {
		return false
	}
	$if gcboehm ? {
		return false
	}
	$if race ? {
		return false
	}
	return true
}

fn test_h2_connection_churn_allocates_nothing() ! {
	if !churn_measures() {
		return
	}
	grown := churn_grown(churn_request(), churn_body, 2000)!
	assert grown < 128 * 1024, '2000 h2 connections grew the heap by ${grown} bytes'
}

// Large messages: their buffers are not pooled, and growing them again on the
// next connection must not leak the blocks they outgrow: 15 to 29 MB here. The
// bound leaves room for a state or two more in the pool, when a connection
// arrives before the last one's close was seen.
fn test_large_messages_leak_nothing() ! {
	if !churn_measures() {
		return
	}
	// 600 small fields: over 16 KiB of header list.
	mut fields := churn_request()
	first := http2.preface.len + http2.frame_header_len + 4 * 6 // its own preface and SETTINGS
	mut block := fields[first + http2.frame_header_len..].clone()
	for _ in 0 .. 600 {
		http2.encode_literal(mut block, 'x-a', 'b')
	}
	fields = fields[..first].clone()
	http2.write_frame_header(mut fields, .headers, http2.flag_end_headers | http2.flag_end_stream,
		1, block.len)
	fields << block
	by_fields := churn_grown(fields, churn_body, 300)!
	assert by_fields < 2 * 1024 * 1024, '300 connections with 600 fields grew the heap by ${by_fields} bytes'

	// A 60,000-byte POST /echo.
	mut post := fields[..first].clone()
	mut head := []u8{}
	http2.encode_literal(mut head, ':method', 'POST')
	http2.encode_literal(mut head, ':scheme', 'http')
	http2.encode_literal(mut head, ':path', '/echo')
	http2.write_frame_header(mut post, .headers, http2.flag_end_headers, 1, head.len)
	post << head
	for i in 0 .. 4 {
		end := if i == 3 { http2.flag_end_stream } else { u8(0) }
		http2.write_frame_header(mut post, .data, end, 1, 15_000)
		post << []u8{len: 15_000, init: if index == 14_999 && i == 3 { `!` } else { `x` }}
	}
	by_body := churn_grown(post, 'xxx!', 300)!
	assert by_body < 2 * 1024 * 1024, '300 connections with a 60 KB echo grew the heap by ${by_body} bytes'
}

// SETTINGS frames full of entries, as many as a client cares to send.
fn test_settings_allocate_nothing() ! {
	if !churn_measures() {
		return
	}
	mut entries := []http2.Setting{}
	for _ in 0 .. 1000 {
		entries << http2.Setting{
			id:  6
			val: 1
		}
	}
	mut req := []u8{}
	req << http2.preface
	for _ in 0 .. 5 {
		http2.write_settings(mut req, entries)
	}
	req << churn_request()[http2.preface.len..]
	grown := churn_grown(req, churn_body, 300)!
	assert grown < 128 * 1024, '300 connections with 5,000 settings grew the heap by ${grown} bytes'
}

// Twenty /slow streams on each connection: its client leaves while they wait,
// or once the first is answered.
fn test_streams_that_wait_allocate_nothing() ! {
	if !churn_measures() {
		return
	}
	mut req := churn_request()
	mut block := []u8{}
	http2.encode_literal(mut block, ':method', 'GET')
	http2.encode_literal(mut block, ':scheme', 'http')
	http2.encode_literal(mut block, ':path', '/slow')
	for i in 1 .. 21 {
		http2.write_frame_header(mut req, .headers, http2.flag_end_headers | http2.flag_end_stream,
			u32(2 * i + 1), block.len)
		req << block
	}
	left := churn_grown(req, churn_body, 300)!
	assert left < 128 * 1024, '300 connections that left grew the heap by ${left} bytes'
	answered := churn_grown(req, 'slow done', 20)!
	assert answered < 128 * 1024, '20 connections grew the heap by ${answered} bytes'
	// The same with streams of events, which do not end.
	mut events := churn_request()
	block.clear()
	http2.encode_literal(mut block, ':method', 'GET')
	http2.encode_literal(mut block, ':scheme', 'http')
	http2.encode_literal(mut block, ':path', '/events')
	for i in 1 .. 21 {
		http2.write_frame_header(mut events, .headers,
			http2.flag_end_headers | http2.flag_end_stream, u32(2 * i + 1), block.len)
		events << block
	}
	streamed := churn_grown(events, 'data: tick', 300)!
	assert streamed < 128 * 1024, '300 connections with events grew the heap by ${streamed} bytes'
}

// The preface as an HTTP/2 request, 20 streams of it on each connection: each
// is refused without a state of its own.
fn test_prefaces_over_http2_allocate_nothing() ! {
	if !churn_measures() {
		return
	}
	mut req := []u8{}
	req << http2.preface
	http2.write_settings(mut req, [])
	mut block := []u8{}
	http2.encode_literal(mut block, ':method', 'PRI')
	http2.encode_literal(mut block, ':scheme', 'http')
	http2.encode_literal(mut block, ':path', '*')
	for i in 0 .. 20 {
		http2.write_frame_header(mut req, .headers, http2.flag_end_headers | http2.flag_end_stream,
			u32(2 * i + 1), block.len)
		req << block
	}
	opening := churn_request()
	first := http2.preface.len + http2.frame_header_len + 4 * 6 // its own preface and SETTINGS
	mut get := opening[first..].clone()
	get[8] = 41 // on stream 41, after the refused ones
	req << get
	grown := churn_grown(req, churn_body, 500)!
	assert grown < 128 * 1024, '500 connections grew the heap by ${grown} bytes'
}

// A preface that announces a body too large to buffer: the worker streams the
// body and takes no connection over, so the state goes straight back.
fn test_prefaces_with_a_streamed_body_allocate_nothing() ! {
	if !churn_measures() {
		return
	}
	mut req := 'PRI * HTTP/2.0\r\nContent-Length: 2000000\r\n\r\n'.bytes()
	req << []u8{len: 9000, init: `x`}
	grown := churn_grown(req, '501 Not Implemented', 500)!
	assert grown < 128 * 1024, '500 connections grew the heap by ${grown} bytes'
}
