// vtest build: !windows
module main

// HTTP/2 over TLS end to end (#142): a real server (epoll on Linux, kqueue on
// macOS) with a self-signed certificate whose ALPN list is https_config's (h2, then http/1.1), driven
// by vanilla's own TLS client (tls.new_client). A client that offers h2 gets
// it in the handshake, then sends the connection preface, which flips the
// connection through `handle` exactly as on the cleartext port; one that
// offers only http/1.1 is served HTTP/1.1 on the same listener. Runs only in
// a -d vanilla_tls build (the default build's TLS is a stub) compiled by gcc
// or clang (takeover is inert under tcc).
import http2
import net
import server
import time
import tls
import vtest

#include <fcntl.h>

fn C.fcntl(fd int, cmd int, arg int) int

const tls_e2e_home_body = 'hello over one handler\n'.bytes()
const tls_e2e_slow_body = 'slow done\n'.bytes()

// tls_e2e_tries bounds every wait of the client below, in 1 ms steps: a
// server that never answers fails the test instead of hanging it.
const tls_e2e_tries = 5000

fn tls_e2e_index(acc []u8, needle []u8) int {
	if needle.len == 0 || acc.len < needle.len {
		return -1
	}
	for i := 0; i <= acc.len - needle.len; i++ {
		if acc[i..i + needle.len] == needle {
			return i
		}
	}
	return -1
}

// TlsClient is one client connection: the socket (kept open by `conn`) and
// the client session over it, offering `alpn`.
struct TlsClient {
mut:
	conn &net.TcpConn
	cfg  &tls.Config
	sess tls.Session
}

fn tls_e2e_dial(port int, alpn string) !TlsClient {
	mut conn := net.dial_tcp('127.0.0.1:${port}')!
	fd := conn.sock.handle
	C.fcntl(fd, C.F_SETFL, C.fcntl(fd, C.F_GETFL, 0) | C.O_NONBLOCK)
	cfg := tls.new_client('', .off)!
	cfg.set_alpn(alpn)!
	sess := cfg.new_client_session(fd, 'localhost') or { return error('no client session') }
	mut r := tls.want
	for _ in 0 .. tls_e2e_tries {
		sess.mark_readable()
		r = sess.handshake()
		if r != tls.want && r != tls.want_write {
			break
		}
		time.sleep(time.millisecond)
	}
	if r != 0 {
		return error('handshake: ${r} ${sess.handshake_error()}')
	}
	return TlsClient{
		conn: conn
		cfg:  cfg
		sess: sess
	}
}

// write sends all of data. A record Mbed TLS could not send yet stays with it
// and must be retried with the same arguments, which the loop does.
fn (mut c TlsClient) write(data []u8) bool {
	mut off := 0
	for _ in 0 .. tls_e2e_tries {
		if off == data.len {
			return true
		}
		n := c.sess.write_from(&data[off], data.len - off)
		if n > 0 {
			off += n
			continue
		}
		if n != tls.want && n != tls.want_write {
			return false
		}
		time.sleep(time.millisecond)
	}
	return off == data.len
}

// read_until reads until every needle has arrived, the stream ends, or the
// tries run out; it returns all it read.
fn (mut c TlsClient) read_until(needles [][]u8) []u8 {
	mut acc := []u8{}
	mut buf := []u8{len: 16384}
	for _ in 0 .. tls_e2e_tries {
		mut all := true
		for needle in needles {
			if tls_e2e_index(acc, needle) < 0 {
				all = false
				break
			}
		}
		if all {
			return acc
		}
		c.sess.mark_readable()
		n := c.sess.read_into(unsafe { &buf[0] }, buf.len)
		if n > 0 {
			acc << buf[..n]
			continue
		}
		if n != tls.want && n != tls.want_write {
			break
		}
		time.sleep(time.millisecond)
	}
	return acc
}

fn (mut c TlsClient) close() {
	c.sess.reset(-1) // detach the session before its socket goes
	c.sess.free()
	c.cfg.free()
	c.conn.close() or {}
}

// tls_e2e_request appends a HEADERS frame for `method path` on `stream`,
// ending the stream (no body).
fn tls_e2e_request(mut b []u8, stream u32, method_idx int, path string) {
	mut block := []u8{}
	http2.encode_indexed(mut block, method_idx)
	http2.encode_indexed(mut block, 7) // :scheme https
	http2.encode_literal_name_idx(mut block, 4, path)
	http2.encode_literal_name_idx(mut block, 1, 'localhost')
	http2.write_frame_header(mut b, .headers, http2.flag_end_headers | http2.flag_end_stream,
		stream, block.len)
	b << block
}

fn test_http2_over_tls_negotiated_by_alpn() ! {
	$if tinyc {
		eprintln('[test] takeover is inert under tcc; skipping')
		return
	}
	$if !vanilla_tls ? {
		eprintln('[test] HTTP/2 over TLS needs -d vanilla_tls; skipping')
		return
	}
	$if linux || macos {
		mut h := vtest.start(server.ServerConfig{
			handler:    handle
			make_state: make_worker
			tls_config: https_config()!
		})!
		defer {
			h.stop()
		}
		// A client that offers h2 gets it, then speaks HTTP/2 over the
		// session: preface + SETTINGS + GET / + GET /slow (parks on a timer)
		// in one write, then a PING.
		mut c := tls_e2e_dial(h.port(), 'h2,http/1.1')!
		assert c.sess.alpn() == 'h2'
		mut opening := []u8{}
		opening << http2.preface
		http2.write_settings(mut opening, [])
		tls_e2e_request(mut opening, 1, 2, '/')
		tls_e2e_request(mut opening, 3, 2, '/slow')
		assert c.write(opening)
		got := c.read_until([tls_e2e_home_body, tls_e2e_slow_body])
		assert got.len >= 9 && got[3] == u8(0x04), 'the server preface (SETTINGS) comes first'
		assert tls_e2e_index(got, tls_e2e_home_body) >= 0, got.bytestr()
		assert tls_e2e_index(got, tls_e2e_slow_body) >= 0, got.bytestr()
		mut ping := []u8{}
		http2.write_frame_header(mut ping, .ping, 0, 0, 8)
		ping << [u8(1), 2, 3, 4, 5, 6, 7, 8]
		mut ack := []u8{}
		http2.write_frame_header(mut ack, .ping, http2.flag_ack, 0, 8)
		ack << [u8(1), 2, 3, 4, 5, 6, 7, 8]
		assert c.write(ping)
		assert tls_e2e_index(c.read_until([ack]), ack) >= 0, 'PING over TLS not acknowledged'
		c.close()

		// One that offers only http/1.1 is served HTTP/1.1 by the same
		// listener and handler.
		mut c1 := tls_e2e_dial(h.port(), 'http/1.1')!
		assert c1.sess.alpn() == 'http/1.1'
		assert c1.write('GET / HTTP/1.1\r\nHost: localhost\r\n\r\n'.bytes())
		got1 := c1.read_until([tls_e2e_home_body])
		assert tls_e2e_index(got1, 'HTTP/1.1 200 OK'.bytes()) == 0, got1.bytestr()
		assert tls_e2e_index(got1, tls_e2e_home_body) >= 0
		c1.close()
	}
}
