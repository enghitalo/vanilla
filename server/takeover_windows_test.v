// vtest build: windows
module server

import core
import iocp
import net
import os

// Checks of the IOCP worker that no end-to-end test can see from outside: the
// takeover helpers (takeover_windows.c.v), and what a closed connection's
// state carries to the next connection that gets it from the pool
// (close_conn). The kqueue worker's twin is takeover_darwin_test.v.

fn C.Sleep(ms u32)

// TwShared is the file the handler below hands off.
struct TwShared {
mut:
	file_fd int = -1
}

const tw = &TwShared{}

// tw_file_len is the region GET /file and GET /take hand off: more than a
// pooled write buffer may keep (win_write_buf_cap), and than Windows takes for
// a client that reads nothing (two sends of win_send_chunk).
const tw_file_len = i64(4 * 1024 * 1024)

fn tw_lines(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	return buf.len, core.Step.done
}

// tw_handler: GET /file answers with a file region, GET /big with one of
// win_takeover_file_max + 1 bytes; GET /take upgrades, with a region the worker
// reads in; GET /up upgrades, with a region one byte too large for that;
// anything else is a plain answer.
fn tw_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	s := unsafe { tw }
	if req.len > 5 && req[5] == `f` {
		core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Length: 4194304\r\n\r\n')
		core.queue_file(s.file_fd, 0, tw_file_len)
	} else if req.len > 5 && req[5] == `b` {
		core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Length: 8388609\r\n\r\n')
		core.queue_file(s.file_fd, 0, win_takeover_file_max + 1)
	} else if req.len > 5 && (req[5] == `u` || req[5] == `t`) {
		core.append_str(mut out, 'HTTP/1.1 101 Switching Protocols\r\n\r\n')
		core.queue_takeover(tw_lines, unsafe { nil })
		core.queue_file(s.file_fd, 0, if req[5] == `u` {
			win_takeover_file_max + 1
		} else {
			tw_file_len
		})
	} else {
		core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n')
	}
	return .done
}

// tw_reap takes what the kernel gives back of the closed connections: only
// then do their states go to the pool (release).
fn tw_reap(mut w WinWorker) {
	mut got := [8]iocp.Completion{}
	for w.free_conns.len < w.all_conns.len {
		n := iocp.wait(w.port, &got[0], 8, 5000)
		assert n > 0, 'an operation of a closed connection never ended'
		for i in 0 .. n {
			mut op := unsafe { &WinOp(got[i].overlapped) }
			mut cs := op.conn
			assert cs.closing
			if op.kind == win_op_room {
				cs.room_wanted = false
			} else {
				cs.receiving = win_recv_none
			}
			w.release(mut cs)
		}
	}
}

// tw_closed_mid_response serves `reqs` on a connection of a worker built by
// hand, to a client that reads nothing, then closes the connection with its
// response still going out, as a write deadline, a reset or a send error
// does. Returns the state the worker's next connection gets from the pool.
fn tw_closed_mid_response(reqs string) !&WinConn {
	port := iocp.create_iocp(1)!
	mut w := &WinWorker{
		port:     port
		conns:    []&WinConn{len: win_table_min, init: unsafe { nil }}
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
	fd := accepted.sock.handle
	assert iocp.associate(port, fd, u64(fd))
	client.write_string(reqs)!
	mut cs := w.conn_for(fd)
	for _ in 0 .. 2000 {
		w.serve(fd, mut cs, -1)
		if cs.write_buf.len > 0 || cs.file_remaining > 0 {
			break
		}
		C.Sleep(1)
	}
	assert cs.write_buf.len > 0 || cs.file_remaining > 0, 'nothing was left unsent: nothing is checked'
	assert unsafe { voidptr(w.conns[win_slot(fd)]) == voidptr(cs) }
	assert cs.takeover != unsafe { nil } || cs.http_end == 0, 'http_end ${cs.http_end} on a connection that is not taken over'
	assert cs.held == reqs.starts_with('GET /big'), 'held: ${cs.held}'
	assert cs.room_wanted
	w.close_conn(fd, mut cs)
	assert w.free_conns.len == 0, 'the state is in the pool while the kernel still has its poll'
	tw_reap(mut w)
	next := w.conn_for(fd)
	assert voidptr(next) == voidptr(cs), 'the next connection did not get the pooled state'
	iocp.close_handle(w.afd)
	iocp.close_handle(port)
	return next
}

// A connection's state goes back to the pool as a fresh one would be, with a
// write buffer no larger than win_write_buf_cap, whatever the connection was
// doing when it closed:
//   - an upgrade whose file region was read in, still going out;
//   - an upgrade whose file region was too large to read in (the takeover is
//     undone, and the response is still going out);
//   - the same behind a response with a region of its own, 4 MiB;
//   - no takeover at all: a plain request pipelined behind that response;
//   - a plain request that waits for a region too large to be read in (held).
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
	os.truncate(path, u64(win_takeover_file_max + 1))!
	mut f := os.open(path)!
	defer {
		f.close()
		os.rm(path) or {}
	}
	mut s := unsafe { tw }
	s.file_fd = f.fd
	end := ' HTTP/1.1\r\nHost: x\r\n\r\n'
	for reqs in ['GET /take' + end, 'GET /up' + end, 'GET /file' + end + 'GET /up' + end,
		'GET /file' + end + 'GET /plain' + end, 'GET /big' + end + 'GET /plain' + end] {
		what := reqs.replace(end, ' ').trim_space()
		next := tw_closed_mid_response(reqs)!
		assert next.http_end == 0, '${what}: the next connection starts with http_end ${next.http_end}'
		assert next.takeover == unsafe { nil }, what
		assert next.write_buf.len == 0 && next.write_off == 0 && next.read_buf.len == 0, what
		assert next.write_buf.cap == win_write_buf_cap, '${what}: the pool kept a write buffer of ${next.write_buf.cap} bytes'
		assert next.file_fd == -1 && next.file_remaining == 0 && next.file_off == 0, what
		assert !next.held && !next.eof && !next.close_after_flush && !next.closing, what
		assert win_pending_own(next) == 0, what
	}
}

// A buffer of its first size is kept as it is; one that grew is replaced by a
// fresh, empty one.
fn test_win_trim_buf() {
	mut small := []u8{len: 10, cap: win_write_buf_cap}
	kept := small.data
	win_trim_buf(mut small, win_write_buf_cap)
	assert small.data == kept && small.len == 10 && small.cap == win_write_buf_cap
	mut big := []u8{len: 3, cap: win_write_buf_cap + 1}
	win_trim_buf(mut big, win_write_buf_cap)
	assert big.len == 0 && big.cap == win_write_buf_cap
	$if !gcboehm ? {
		assert big.flags.has(.noslices)
	}
}

// A request is a window on the read buffer. An append to the handler's own copy
// of that array moves it to a new block, and leaves the read buffer alone.
fn test_a_copy_of_the_request_can_grow() {
	mut buf := win_conn_buf(64)
	buf << 'GET / HTTP/1.1'.bytes()
	mut req := win_buf_view(buf, 4, 1)
	req << `x`
	assert req.bytestr() == '/x' && buf.bytestr() == 'GET / HTTP/1.1'
}

// A closed connection leaves the pool buffers of their first size, whatever it
// needed. Its read buffer stays as it is while the kernel has a receive into it
// (vanilla#296).
fn test_a_closed_connection_leaves_small_buffers() ! {
	port := iocp.create_iocp(1)!
	mut w := &WinWorker{
		port:   port
		conns:  []&WinConn{len: win_table_min, init: unsafe { nil }}
		active: &core.Counter{
			n: 1
		}
	}
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')! // for a socket that close_conn may close
	fd := l.sock.handle
	mut cs := w.conn_for(fd)
	cs.read_buf << []u8{len: 2 * win_read_buf_cap}
	cs.write_buf << []u8{len: 2 * win_write_buf_cap}
	cs.receiving = win_recv_data
	into := cs.read_buf.data
	w.close_conn(fd, mut cs)
	assert w.free_conns.len == 0
	assert cs.read_buf.data == into && cs.read_buf.cap > win_read_buf_cap
	cs.receiving = win_recv_none
	w.release(mut cs)
	assert w.free_conns.len == 1
	assert cs.read_buf.cap == win_read_buf_cap && cs.write_buf.cap == win_write_buf_cap
	iocp.close_handle(port)
}

// What counts against the limits on a peer that does not read: everything
// unsent on an HTTP connection; on a taken-over one, what follows http_end.
fn test_win_pending_own() {
	mut cs := WinConn{
		write_buf: []u8{len: 1000, cap: 1000}
	}
	assert win_pending_own(cs) == 1000
	cs.write_off = 300
	assert win_pending_own(cs) == 700
	cs.http_end = 900 // 900 bytes of responses, 300 of them sent, 100 of the protocol's
	assert win_pending_own(cs) == 100
	cs.write_off = 950 // the responses are out, and half of the rest
	assert win_pending_own(cs) == 50
}

// What a flush at a full socket leaves in the buffer (win_drop_sent): every
// place in it moves with the bytes that wait, and none before its start.
fn test_win_drop_sent_takes_every_place_with_it() {
	sent := core.max_pending_write_bytes
	mut cs := WinConn{
		write_buf: []u8{len: sent + 1000, init: u8(index % 251)}
		write_off: sent
		drain_off: sent - 1
		http_end:  sent + 200
	}
	win_drop_sent(mut cs)
	assert [cs.write_off, cs.drain_off, cs.http_end] == [0, 0, 200]
	assert cs.write_buf == []u8{len: 1000, init: u8((sent + index) % 251)}
	// Not while more waits than was sent, nor while more than the cap does.
	for at in [[sent / 2, sent + 2], [sent + 1, 2 * sent + 2]] {
		cs.write_buf = []u8{len: at[1]}
		cs.write_off = at[0]
		win_drop_sent(mut cs)
		assert cs.write_off == at[0] && cs.write_buf.len == at[1]
	}
}
