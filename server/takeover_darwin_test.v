module server

// Unit checks of the takeover helpers of the kqueue worker that no end-to-end
// test can see from outside (takeover_darwin.c.v).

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
