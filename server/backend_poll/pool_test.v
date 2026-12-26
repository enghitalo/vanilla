// vtest build: !windows
module backend_poll

import core

fn C.socket(domain int, typ int, protocol int) int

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
