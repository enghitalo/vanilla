// vtest build: !windows
module backend_poll

import core
import socket

fn C.socket(domain int, typ int, protocol int) int
fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int

// A closed connection leaves the pool buffers of their first size, whatever it
// needed (vanilla#296). Buffers free the block they outgrow: without a garbage
// collector, one that grows again for every connection would leak it each time.
fn test_a_closed_connection_leaves_small_buffers() {
	mut w := WorkerState{}
	active := &core.Counter{
		n: 2
	}
	for _ in 0 .. 2 {
		mut cs := w.conn_for(C.socket(C.AF_INET, C.SOCK_STREAM, 0))
		assert cs.read_buf.cap == pl_read_buf_cap && cs.write_buf.cap == pl_write_buf_cap
		$if !gcboehm ? {
			assert cs.read_buf.flags.has(.noslices) && cs.write_buf.flags.has(.noslices)
		}
		cs.read_buf << []u8{len: 2 * pl_read_buf_cap}
		cs.write_buf << []u8{len: 2 * pl_write_buf_cap}
		w.close_conn_at(0, active)
		assert w.conns.len == 0 && w.free_conns.len == 1
	}
	kept := w.free_conns[0].write_buf.data
	w.conn_for(C.socket(C.AF_INET, C.SOCK_STREAM, 0))
	w.close_conn_at(0, active)
	assert w.free_conns[0].write_buf.data == kept, 'a buffer that did not grow was replaced'
}

// A request is a window on the read buffer. An append to the handler's own copy
// of that array moves it to a new block, and leaves the read buffer alone.
fn test_a_copy_of_the_request_can_grow() {
	mut buf := conn_buf(64)
	buf << 'GET / HTTP/1.1'.bytes()
	mut req := buf_view(buf, 4, 1)
	req << `x`
	assert req.bytestr() == '/x' && buf.bytestr() == 'GET / HTTP/1.1'
}

// One event drops no more than pl_discard_most of what a closing connection's
// client sent (vanilla#272): the rest waits for the next poll, behind the other
// connections.
fn test_one_event_drops_so_much_and_no_more() {
	mut sv := [2]i32{}
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	fd, client := int(sv[0]), int(sv[1])
	socket.set_blocking(fd, false)
	socket.set_blocking(client, false)
	room := i32(4 * pl_discard_most)
	C.setsockopt(client, C.SOL_SOCKET, C.SO_SNDBUF, &room, u32(sizeof(i32)))
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_RCVBUF, &room, u32(sizeof(i32)))
	piece := []u8{len: 1024}
	mut sent := 0
	for sent < pl_discard_most + 10 * piece.len {
		assert C.vanilla_send(client, piece.data, u64(piece.len), 0) == piece.len
		sent += piece.len
	}
	mut w := WorkerState{}
	mut cs := w.conn_for(fd)
	assert discard_input(mut cs) == 1
	mut left := 0
	for {
		n := C.vanilla_recv(fd, cs.read_buf.data, u64(cs.read_buf.cap), 0)
		if n <= 0 {
			break
		}
		left += n
	}
	assert left == sent - pl_discard_most, '${left} of ${sent} bytes left'
	assert discard_input(mut cs) == 1 // nothing there: the connection goes on
	socket.close_socket(client)
	assert discard_input(mut cs) == 0 // the client's end
	w.close_conn_at(0, &core.Counter{ n: 1 })
}
