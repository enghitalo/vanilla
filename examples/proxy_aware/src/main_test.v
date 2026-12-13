module main

import core
import http1_1.request_parser
import http1_1.response
import net

// SOLUTION: the trust rule is pure over an INJECTED peer — real_client_ip and
// real_scheme take the peer address explicitly, so every branch (trusted,
// untrusted, unknown) is unit-testable. The live path feeds them
// `socket.peer_ipv4(fd)`, the shipped core API; serve() below passes fd -1,
// which makes that real call return none — driving the untrusted/'unknown'
// branch end to end — and the loopback tests give it a real, trusted
// 127.0.0.1 peer.

fn mkreq(s string) request_parser.HttpRequest {
	return request_parser.decode_http_request(s.bytes()) or { panic(err) }
}

// serve adapts the raw-handler contract (writes into a caller-owned buffer) to
// the return-a-buffer shape the assertions expect (BEST_PRACTICES §9).
fn serve(req []u8) ![]u8 {
	return serve_fd(req, -1)
}

fn serve_fd(req []u8, fd int) ![]u8 {
	mut out := []u8{}
	mut event_loop := core.EventLoop{}
	if handle(req, mut out, fd, unsafe { nil }, mut event_loop) == .close {
		return error('handler closed the connection')
	}
	return out
}

fn must_parse(s string) u32 {
	return parse_ipv4(s) or { panic('parse_ipv4 rejected valid input ${s}') }
}

fn test_parse_ipv4() {
	assert must_parse('0.0.0.0') == 0
	assert must_parse('255.255.255.255') == u32(0xffffffff)
	assert must_parse('10.1.2.3') == u32(0x0a010203)
	assert must_parse('127.0.0.1') == u32(0x7f000001)
	for bad in ['', '1.2.3', '1.2.3.4.5', '256.0.0.1', '10.0.0.', '.1.2.3', 'a.b.c.d', '10..0.1',
		'1.2.3.4 ', '0010.0.0.1'] {
		if _ := parse_ipv4(bad) {
			assert false, 'parse_ipv4 must reject ${bad}'
		}
	}
}

fn test_cidr_membership() {
	assert ip_in_cidrs(must_parse('10.0.0.1'), trusted_cidrs)
	assert ip_in_cidrs(must_parse('127.0.0.1'), trusted_cidrs)
	assert !ip_in_cidrs(must_parse('1.2.3.4'), trusted_cidrs)
	// REAL masking, pinned: 10.1.2.3 is inside 10.0.0.0/8 (the old string-
	// prefix sketch got this wrong) and /12 spans 172.16.0.0–172.31.255.255.
	assert ip_in_cidrs(must_parse('10.1.2.3'), trusted_cidrs)
	assert ip_in_cidrs(must_parse('172.31.255.254'), trusted_cidrs)
	assert !ip_in_cidrs(must_parse('172.32.0.1'), trusted_cidrs)
	// /32 is exact-host (the old sketch also matched 127.0.0.2).
	assert !ip_in_cidrs(must_parse('127.0.0.2'), trusted_cidrs)
}

fn test_write_ipv4_and_its_length() {
	for addr in ['0.0.0.0', '255.255.255.255', '10.1.2.3', '127.0.0.1', '192.168.100.9', '1.22.133.4',
		'203.0.113.70'] {
		ip := must_parse(addr)
		mut out := []u8{}
		write_ipv4(mut out, ip)
		assert out.bytestr() == addr
		assert ipv4_len(ip) == addr.len, addr
	}
	// It appends: what is already in `out` stays.
	mut out := 'x='.bytes()
	write_ipv4(mut out, must_parse('8.8.4.4'))
	assert out.bytestr() == 'x=8.8.4.4'
}

fn test_trusted_peer_takes_rightmost_untrusted_hop() ! {
	// Trusted-LB peer => XFF is believed. Chain is client, internal-proxy;
	// the client is the right-most NON-trusted hop.
	req := mkreq('GET / HTTP/1.1\r\nX-Forwarded-For: 1.2.3.4, 10.0.0.1\r\n\r\n')
	assert real_client_ip(req, must_parse('10.0.0.5'))? == must_parse('1.2.3.4')
	// An attacker pre-seeding the left of the chain changes nothing.
	req2 := mkreq('GET / HTTP/1.1\r\nX-Forwarded-For: 6.6.6.6, 1.2.3.4, 10.0.0.1\r\n\r\n')
	assert real_client_ip(req2, must_parse('10.0.0.5'))? == must_parse('1.2.3.4')
}

fn test_non_ipv4_client_hop_reports_the_proxy() ! {
	// The right-most untrusted hop is the client, but it has no IPv4 address
	// to report. Everything left of it is client-written, so the answer must
	// NOT come from there (6.6.6.6 is a forgery): it is the proxy.
	for hop in ['2001:db8::7', 'unknown', '10.0.0.999', 'not-an-ip'] {
		req := mkreq('GET / HTTP/1.1\r\nX-Forwarded-For: 6.6.6.6, ${hop}, 10.0.0.1\r\n\r\n')
		assert real_client_ip(req, must_parse('10.0.0.5'))? == must_parse('10.0.0.5'), hop
	}
}

fn test_all_hops_trusted_returns_leftmost() ! {
	req := mkreq('GET / HTTP/1.1\r\nX-Forwarded-For: 10.0.0.9, 172.16.3.4\r\n\r\n')
	assert real_client_ip(req, must_parse('10.0.0.5'))? == must_parse('10.0.0.9')
}

fn test_empty_hops_are_skipped() ! {
	req := mkreq('GET / HTTP/1.1\r\nX-Forwarded-For: 1.2.3.4,, 10.0.0.1,\r\n\r\n')
	assert real_client_ip(req, must_parse('10.0.0.5'))? == must_parse('1.2.3.4')
}

fn test_whitespace_only_xff_falls_back_to_peer() ! {
	req := mkreq('GET / HTTP/1.1\r\nX-Forwarded-For:    \r\n\r\n')
	assert real_client_ip(req, must_parse('10.0.0.5'))? == must_parse('10.0.0.5')
}

fn test_trusted_peer_without_xff_is_the_client() ! {
	req := mkreq('GET / HTTP/1.1\r\nHost: x\r\n\r\n')
	assert real_client_ip(req, must_parse('10.0.0.5'))? == must_parse('10.0.0.5')
}

// SECURITY invariant: when the peer is NOT trusted, forwarding headers are
// ignored entirely — a direct attacker's forged XFF must never stick.
fn test_untrusted_peer_ignores_xff() ! {
	req := mkreq('GET / HTTP/1.1\r\nX-Forwarded-For: 1.2.3.4\r\n\r\n')
	assert real_client_ip(req, must_parse('203.0.113.7'))? == must_parse('203.0.113.7')
}

fn test_unknown_peer_is_untrusted() {
	// peer_ipv4 returns none on getpeername failure and on a non-IPv4 peer;
	// none must resolve to the untrusted 'unknown' identity, never be trusted.
	req := mkreq('GET / HTTP/1.1\r\nX-Forwarded-For: 1.2.3.4\r\n\r\n')
	assert real_client_ip(req, none) == none
}

// ---- X-Forwarded-Proto: the same trust rule, and only two answers ---------

fn test_scheme_from_trusted_peer() {
	// Any case is accepted, and the answer is the lowercase literal: never
	// the header bytes.
	for value, want in {
		'https': 'https'
		'http':  'http'
		'HTTPS': 'https'
		'Https': 'https'
		'hTtP':  'http'
	} {
		req := mkreq('GET / HTTP/1.1\r\nX-Forwarded-Proto: ${value}\r\n\r\n')
		assert real_scheme(req, must_parse('10.0.0.5')) == want, value
	}
	// No header: the listener's own scheme.
	req := mkreq('GET / HTTP/1.1\r\nHost: x\r\n\r\n')
	assert real_scheme(req, must_parse('10.0.0.5')) == default_proto
}

// Anything but http/https, even from a trusted proxy, is the listener's own
// scheme: a JSON-breaking value never reaches the response (#293).
fn test_scheme_junk_from_trusted_peer_falls_back() {
	for value in ['http","admin":true,"x":"y', 'ftp', 'https, http', 'httpss', 'htt', '', '<b>hi</b>',
		'"https"'] {
		req := mkreq('GET / HTTP/1.1\r\nX-Forwarded-Proto: ${value}\r\n\r\n')
		assert real_scheme(req, must_parse('10.0.0.5')) == default_proto, value
	}
}

// SECURITY invariant, as for XFF: from an untrusted or unknown peer the
// header is ignored, a well-formed `https` included.
fn test_scheme_from_untrusted_or_unknown_peer_is_ignored() {
	for value in ['https', 'HTTPS', 'http","admin":true,"x":"y'] {
		req := mkreq('GET / HTTP/1.1\r\nX-Forwarded-Proto: ${value}\r\n\r\n')
		assert real_scheme(req, must_parse('203.0.113.7')) == default_proto, value
		assert real_scheme(req, none) == default_proto, value
	}
}

// ---- raw-request E2E through the real handler (fd -1 => no peer) -----------

fn test_e2e_untrusted_peer_full_framing() ! {
	// fd -1 drives the REAL socket.peer_ipv4 call: getpeername(-1) fails, so
	// the peer is none -> untrusted 'unknown' -> the forged XFF and XFP are
	// ignored. Exact-byte compare guards the computed Content-Length framing.
	req := 'GET / HTTP/1.1\r\nX-Forwarded-For: 1.2.3.4\r\nX-Forwarded-Proto: https\r\n\r\n'.bytes()
	out := serve(req)!.bytestr()
	body := '{"client_ip":"unknown","scheme":"http"}'
	assert out == 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.len}\r\n\r\n${body}'
}

// The issue's injection (#293) from an untrusted peer: no key is added.
fn test_e2e_untrusted_peer_scheme_injection() ! {
	req := 'GET / HTTP/1.1\r\nX-Forwarded-Proto: http","admin":true,"x":"y\r\n\r\n'.bytes()
	out := serve(req)!.bytestr()
	body := '{"client_ip":"unknown","scheme":"http"}'
	assert out == 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.len}\r\n\r\n${body}'
}

fn test_e2e_default_proto() ! {
	req := 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
	out := serve(req)!.bytestr()
	body := '{"client_ip":"unknown","scheme":"http"}'
	assert out == 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.len}\r\n\r\n${body}'
}

// ---- E2E over a real loopback connection: a trusted 127.0.0.1 peer --------

fn test_e2e_trusted_loopback_peer() ! {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { l.close() or {} }
	mut c := net.dial_tcp(l.addr()!.str())!
	defer { c.close() or {} }
	mut s := l.accept()!
	defer { s.close() or {} }
	fd := s.sock.handle
	// 127.0.0.1/32 is a trusted proxy: its XFF is believed (right-most
	// untrusted hop), and without one the peer itself is the client. Its XFP
	// is believed as http/https only; the issue's two injections (#293) add
	// no key: a junk scheme is the listener's own, a non-IPv4 hop the proxy.
	for req, body in {
		'GET / HTTP/1.1\r\nX-Forwarded-For: 6.6.6.6, 203.0.113.70\r\n\r\n':       '{"client_ip":"203.0.113.70","scheme":"http"}'
		'GET / HTTP/1.1\r\nHost: x\r\n\r\n':                                      '{"client_ip":"127.0.0.1","scheme":"http"}'
		'GET / HTTP/1.1\r\nX-Forwarded-Proto: HTTPS\r\n\r\n':                     '{"client_ip":"127.0.0.1","scheme":"https"}'
		'GET / HTTP/1.1\r\nX-Forwarded-Proto: http","admin":true,"x":"y\r\n\r\n': '{"client_ip":"127.0.0.1","scheme":"http"}'
		'GET / HTTP/1.1\r\nX-Forwarded-For: <b>hi</b>\r\n\r\n':                   '{"client_ip":"127.0.0.1","scheme":"http"}'
	} {
		assert serve_fd(req.bytes(), fd)!.bytestr() == 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.len}\r\n\r\n${body}', req
	}
}

// Every outcome — a forwarded client over https, the trusted peer itself, a
// junk X-Forwarded-Proto, an unknown peer — runs 20k times through one reused
// buffer, as a worker serves them: the collector's allocation counter must not
// move.
fn test_proxy_aware_allocates_nothing() ! {
	$if gcboehm ? {
		mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
		defer { l.close() or {} }
		mut c := net.dial_tcp(l.addr()!.str())!
		defer { c.close() or {} }
		mut s := l.accept()!
		defer { s.close() or {} }
		fd := s.sock.handle
		forwarded := 'GET / HTTP/1.1\r\nX-Forwarded-For: 6.6.6.6, 203.0.113.70, 10.0.0.1\r\nX-Forwarded-Proto: https\r\n\r\n'.bytes()
		direct := 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
		injected := 'GET / HTTP/1.1\r\nX-Forwarded-Proto: http","admin":true,"x":"y\r\n\r\n'.bytes()
		mut out := []u8{cap: 4096}
		mut event_loop := core.EventLoop{}
		handle(forwarded, mut out, fd, unsafe { nil }, mut event_loop) // warm-up
		rounds := 20_000
		before := gc_heap_usage().total_bytes
		for _ in 0 .. rounds {
			unsafe {
				out.len = 0
			}
			handle(forwarded, mut out, fd, unsafe { nil }, mut event_loop)
			unsafe {
				out.len = 0
			}
			handle(direct, mut out, fd, unsafe { nil }, mut event_loop)
			unsafe {
				out.len = 0
			}
			handle(injected, mut out, fd, unsafe { nil }, mut event_loop)
			unsafe {
				out.len = 0
			}
			handle(direct, mut out, -1, unsafe { nil }, mut event_loop)
		}
		grown := gc_heap_usage().total_bytes - before
		assert out.bytestr().ends_with('{"client_ip":"unknown","scheme":"http"}')
		assert grown < 4096, 'allocated ${grown} bytes over ${rounds * 4} requests'
	}
}

fn test_malformed_request_gets_400_and_close() {
	// Malformed input gets the canned 400 and `.close` (serve() would report
	// the close as an error, so drive handle directly to see the bytes).
	for bad in ['garbage', 'GET / HT'] {
		mut out := []u8{}
		mut event_loop := core.EventLoop{}
		step := handle(bad.bytes(), mut out, -1, unsafe { nil }, mut event_loop)
		assert step == .close, bad
		assert out == response.tiny_bad_request_response, bad
	}
}

// ---- trust list parsing: a typo must stop start-up, never widen trust ------

fn must_cidr(s string) Cidr {
	return parse_cidr(s) or { panic('parse_cidr rejected valid input ${s}: ${err}') }
}

fn test_parse_cidr_accepts_well_formed_entries() {
	c8 := must_cidr('10.0.0.0/8')
	assert c8.net == u32(0x0a000000) && c8.mask == u32(0xff000000)
	host := must_cidr('192.168.1.7/32')
	assert host.net == u32(0xc0a80107) && host.mask == u32(0xffffffff)
	// /0 is allowed when written out on purpose: it trusts every peer.
	all := must_cidr('0.0.0.0/0')
	assert all.net == 0 && all.mask == 0
	c12 := must_cidr('172.16.0.0/12')
	assert c12.net == u32(0xac100000) && c12.mask == u32(0xfff00000)
}

fn test_parse_cidr_rejects_malformed_entries() {
	// #393: '10.0.0.0/' used to parse as 0.0.0.0/0, trusting every peer;
	// '/8x' as /8 and '/32/7' as /32. Address bits below the prefix are an
	// error, not masked away: '127.0.0.1/3' (a dropped digit) would trust
	// 96.0.0.0-127.255.255.255 and '10.0.0.0/0' every peer. A leading zero in
	// the prefix is rejected too.
	for bad in ['10.0.0.0/', '127.0.0.1/3', '10.0.0.0/0', '10.0.0.0/00', '10.1.2.3/8', '10.0.0.0/08',
		'192.168.1.7/31', '10.0.0.0/8x', '10.0.0.0/32/7', '10.0.0.0', '10.0.0.0/33', '10.0.0.0/99',
		'10.0.0.0/-1', '10.0.0.0/+8', '10.0.0.0/ 8', '10.0.0.0/8 ', '10.0.0.0/008', '10.0.0.0//8',
		'10.0.0/8', '10.0.0.0.0/8', '256.0.0.0/8', ' 10.0.0.0/8', '/8', '/', ''] {
		if c := parse_cidr(bad) {
			assert false, 'parse_cidr must reject `${bad}`, got net=${c.net} mask=${c.mask}'
		}
	}
}
