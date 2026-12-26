// vtest build: macos
module server

import core
import kqueue
import net
import os
import time

#include <sys/socket.h>

fn C.shutdown(fd int, how int) int

// Checks of the kqueue worker that no end-to-end test can see from outside:
// the takeover helpers (takeover_darwin.c.v), and what a closed connection's
// state carries to the next connection that gets it from the pool
// (close_conn). And one from outside, on a whole server: what a client that
// ends its side in the middle of a frame is still to get.

// TwShared is the file the handler below hands off, and the pieces that
// tw_parts has still to write.
struct TwShared {
mut:
	file_fd int = -1
	parts   int
}

const tw = &TwShared{}

// tw_file_len is the region GET /file hands off: more than a pooled write
// buffer may keep (kq_write_buf_keep).
const tw_file_len = i64(2 * 1024 * 1024)

fn tw_lines(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	return buf.len, core.Step.done
}

// tw_handler: GET /file answers with a file region; GET /take upgrades, with
// a region the worker reads in; GET /up upgrades, with a region one byte too
// large for that (kq_takeover_file_max); anything else is a plain answer.
fn tw_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	s := unsafe { tw }
	if req.len > 5 && req[5] == `f` {
		core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Length: 2097152\r\n\r\n')
		core.queue_file(s.file_fd, 0, tw_file_len)
	} else if req.len > 5 && (req[5] == `u` || req[5] == `t`) {
		core.append_str(mut out, 'HTTP/1.1 101 Switching Protocols\r\n\r\n')
		core.queue_takeover(tw_lines, unsafe { nil })
		core.queue_file(s.file_fd, 0, if req[5] == `u` {
			kq_takeover_file_max + 1
		} else {
			tw_file_len
		})
	} else {
		core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n')
	}
	return .done
}

// tw_closed_mid_response serves `reqs` on a connection of a worker built by
// hand, to a client that reads nothing, then closes the connection with its
// response still going out, as a write deadline, a reset or a send error
// does. Returns the state the worker's next connection gets from the pool.
fn tw_closed_mid_response(reqs string) !&KqConn {
	mut w := &KqWorker{
		kq:       kqueue.create_kqueue_fd()
		conns:    []&KqConn{len: kq_table_min, init: unsafe { nil }}
		dead:     &KqConn{}
		req_cap:  core.default_max_request_bytes
		handler:  tw_handler
		inflight: &core.Counter{}
		active:   &core.Counter{
			n: 1
		}
	}
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer {
		l.close() or {}
	}
	mut client := net.dial_tcp('127.0.0.1:${l.addr()!.port()!}')!
	defer {
		client.close() or {}
	}
	mut accepted := l.accept()!
	accepted.set_blocking(false)!
	// Fixed, and small: the sizes macOS picks by itself grow with the traffic,
	// and can take in a whole response whose client reads nothing.
	client.sock.set_option_int(.receive_buf_size, 65536)!
	accepted.sock.set_option_int(.send_buf_size, 65536)!
	fd := accepted.sock.handle
	client.write_string(reqs)!
	mut cs := w.conn_for(fd)
	for _ in 0 .. 2000 {
		w.serve(fd, mut cs, false)
		if cs.write_buf.len > 0 || cs.file_remaining > 0 {
			break
		}
		C.usleep(1000)
	}
	assert cs.write_buf.len > 0 || cs.file_remaining > 0, 'nothing was left unsent: nothing is checked'
	assert !w.is_dead(cs)
	assert cs.takeover != unsafe { nil } || cs.http_end == 0, 'http_end ${cs.http_end} on a connection that is not taken over'
	w.close_conn(fd, mut cs)
	next := w.conn_for(fd + 1)
	assert voidptr(next) == voidptr(cs), 'the next connection did not get the pooled state'
	return next
}

// A connection's state goes back to the pool as a fresh one would be, with
// buffers no larger than kq_read_buf_keep and kq_write_buf_keep, whatever the
// connection was doing when it closed:
//   - an upgrade whose file region was read in, still going out;
//   - an upgrade whose file region was too large to read in (the takeover is
//     undone, and the response is still going out);
//   - the same behind a response whose own region was read in, 2 MiB;
//   - no takeover at all: a plain request pipelined behind that response;
//   - an upload of 100,000 bytes, which its read buffer held whole.
// A mark left in http_end would make the next connection's pending-write
// count too small, until its buffer first drains.
fn test_a_pooled_state_starts_afresh() ! {
	$if tinyc {
		eprintln('[test] the hand-offs are inert under tcc; skipping')
		return
	}
	core.enable_takeover()
	core.enable_sendfile()
	path := os.join_path(os.temp_dir(), 'vanilla_tw_file_${os.getpid()}.bin')
	os.write_file(path, '')!
	os.truncate(path, u64(kq_takeover_file_max + 1))!
	mut f := os.open(path)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut s := unsafe { tw }
	s.file_fd = f.fd
	end := ' HTTP/1.1\r\nHost: x\r\n\r\n'
	for reqs in ['GET /take' + end, 'GET /up' + end, 'GET /file' + end + 'GET /up' + end,
		'GET /file' + end + 'GET /plain' + end, 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 100000\r\n\r\n' + 'b'.repeat(100_000) +
			'GET /up' + end] {
		what := reqs.replace(end, ' ').trim_space().limit(40)
		next := tw_closed_mid_response(reqs)!
		assert next.http_end == 0, '${what}: the next connection starts with http_end ${next.http_end}'
		assert next.takeover == unsafe { nil }, what
		assert next.write_buf.len == 0 && next.write_off == 0, what
		assert next.read_buf.len == 0, what
		assert next.read_buf.cap <= kq_read_buf_keep, '${what}: the pool kept a read buffer of ${next.read_buf.cap} bytes'
		assert next.write_buf.cap <= kq_write_buf_keep, '${what}: the pool kept a write buffer of ${next.write_buf.cap} bytes'
		assert kq_pending_own(next) == 0, what
	}
}

// A buffer within the bound is kept as it is; one that grew past it is
// replaced by a fresh, empty one.
fn test_kq_trim_buf() {
	mut small := []u8{len: 10, cap: 4096}
	kept := small.data
	kq_trim_buf(mut small, 8192, 1024)
	assert small.data == kept && small.len == 10 && small.cap == 4096
	mut big := []u8{len: 3, cap: 16384}
	kq_trim_buf(mut big, 8192, 1024)
	assert big.len == 0 && big.cap == 1024
}

// Without a garbage collector, a connection's buffer frees the block that it
// outgrows; a view of one, which a handler may append to, frees nothing.
fn test_a_buffer_frees_what_it_outgrows_and_a_view_does_not() {
	buf := kq_conn_buf(16)
	$if gcboehm ? {
		assert !buf.flags.has(.noslices)
	} $else {
		assert buf.flags.has(.noslices)
	}
	mut request := kq_conn_buf(16)
	request << 'GET / HTTP/1.1'.bytes()
	mut view := kq_buf_view(request, 4, 1)
	assert !view.flags.has(.noslices)
	view << `x`
	assert view.bytestr() == '/x' && request.bytestr() == 'GET / HTTP/1.1'
}

// What counts against the limits on a peer that does not read: everything
// unsent on an HTTP connection; on a taken-over one, what follows http_end.
fn test_kq_pending_own() {
	mut cs := KqConn{
		write_buf: []u8{len: 1000, cap: 1000}
	}
	assert kq_pending_own(cs) == 1000
	cs.write_off = 300
	assert kq_pending_own(cs) == 700
	cs.http_end = 900 // 900 bytes of responses, 300 of them sent, 100 of the protocol's
	assert kq_pending_own(cs) == 100
	cs.write_off = 950 // the responses are out, and half of the rest
	assert kq_pending_own(cs) == 50
}

const tw_part = []u8{len: 256 * 1024, init: `x`}
const tw_parts_n = 64 // 16 MiB: more than the sockets take

// tw_parts_handler hands the connection over to tw_parts, subscribed.
fn tw_parts_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	core.append_str(mut out, 'HTTP/1.1 101 Switching Protocols\r\n\r\n')
	core.queue_takeover(tw_parts, unsafe { nil })
	event_loop.subscribe(tw_parts_wake, unsafe { nil })
	return .done
}

// tw_parts takes a line at a time, and answers each with tw_parts_n pieces, one
// per .flushed.
fn tw_parts(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	end := buf.index(`\n`)
	if end < 0 {
		return 0, core.Step.done
	}
	mut s := unsafe { tw }
	s.parts = tw_parts_n
	tw_next_part(mut out, mut event_loop)
	return end + 1, core.Step.done
}

fn tw_next_part(mut out []u8, mut event_loop core.EventLoop) {
	mut s := unsafe { tw }
	if s.parts > 0 {
		s.parts--
		out << tw_part
		if s.parts > 0 {
			event_loop.wake_on_flush()
		}
	}
}

fn tw_parts_wake(mut out []u8, fd int, failed bool, payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if event_loop.reason() == .flushed {
		tw_next_part(mut out, mut event_loop)
	}
	return .done
}

// The client leaves half a frame behind the one that is answered in parts,
// ends its side, and begins to read long after read_timeout_ms: the rest of that
// frame cannot come, so its deadline must not cut the parts (#500).
fn test_half_a_frame_before_the_fin_does_not_cut_the_parts() ! {
	$if tinyc {
		eprintln('[test] the hand-offs are inert under tcc; skipping')
		return
	}
	ready := chan bool{cap: 1}
	mut srv := new_server(ServerConfig{
		port:               0
		workers:            1
		handler:            tw_parts_handler
		push_mailbox_slots: 8
		limits:             Limits{
			read_timeout_ms: 1000 // the client has this long to connect, and to send its FIN
		}
		after_server_start: fn [ready] () {
			ready <- true
		}
	})!
	spawn fn [mut srv] () {
		srv.run()
	}()
	_ := <-ready
	head := 'HTTP/1.1 101 Switching Protocols\r\n\r\n'
	// The FIN behind the half frame: read after it, or with it.
	for pause in [100, 0] {
		mut client := net.dial_tcp('127.0.0.1:${srv.port}')!
		client.set_read_timeout(5 * time.second)
		client.write_string('GET / HTTP/1.1\r\nHost: x\r\n\r\n')!
		mut buf := []u8{len: 65536}
		assert client.read(mut buf)! == head.len
		client.write_string('parts\nhal')!
		time.sleep(pause * time.millisecond)
		C.shutdown(client.sock.handle, C.SHUT_WR)
		time.sleep(2000 * time.millisecond)
		mut got := 0
		for {
			n := client.read(mut buf) or { 0 }
			if n <= 0 {
				break
			}
			got += n
		}
		assert got == tw_parts_n * tw_part.len, 'the FIN ${pause} ms after half a frame: ${got} bytes came'
		client.close()!
	}
	assert srv.shutdown(1000)
}

// What a flush at a full socket leaves in the buffer (drop_sent): every place in
// it moves with the bytes that wait, and none before its start.
fn test_drop_sent_takes_every_place_with_it() {
	sent := core.max_pending_write_bytes
	mut cs := KqConn{
		write_buf: []u8{len: sent + 1000, init: u8(index % 251)}
		write_off: sent
		drain_off: sent - 1
		http_end:  sent + 200
	}
	drop_sent(mut cs)
	assert [cs.write_off, cs.drain_off, cs.http_end] == [0, 0, 200]
	same := cs.write_buf == []u8{len: 1000, init: u8((sent + index) % 251)}
	assert same
	// Not while more waits than was sent, nor while more than the cap does, nor in
	// a buffer that is not past the cap.
	for at in [[sent / 2, sent + 2], [sent + 1, 2 * sent + 2], [sent - 1, sent]] {
		cs.write_buf = []u8{len: at[1]}
		cs.write_off = at[0]
		drop_sent(mut cs)
		assert cs.write_off == at[0] && cs.write_buf.len == at[1]
	}
}
