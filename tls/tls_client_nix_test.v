module tls

import os

// The TLS client (pg_async's, http1_1/upstream's) against vanilla's own server
// side, over a socketpair. POSIX-only (`_nix`): <sys/socket.h> and fcntl do not
// exist on Windows. Like tls_test.v, these only do anything under
// `-d vanilla_tls`.

#include <sys/socket.h>
#include <fcntl.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.close(fd int) int
fn C.fcntl(fd int, cmd int, arg int) int

// nonblocking_pair is a connected, non-blocking AF_UNIX socket pair: TLS does
// not care what carries it, and both ends live in this thread.
fn nonblocking_pair() [2]int {
	mut sv := [2]i32{} // C ints: V's int is 64-bit
	assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
	fds := [int(sv[0]), int(sv[1])]!
	for fd in fds {
		C.fcntl(fd, C.F_SETFL, C.fcntl(fd, C.F_GETFL, 0) | C.O_NONBLOCK)
	}
	return fds
}

// handshake_both steps a client and a server session in turn until both are
// done, or one fails: the client's result, then the server's.
fn handshake_both(cli Session, srv Session) (int, int) {
	mut cr, mut sr := want, want
	for _ in 0 .. 1000 {
		if cr != 0 && cr != closed {
			cli.mark_readable()
			cr = cli.handshake()
		}
		if sr != 0 && sr != closed {
			srv.mark_readable()
			sr = srv.handshake()
		}
		if (cr == 0 || cr == closed) && (sr == 0 || sr == closed || cr == closed) {
			break
		}
	}
	return cr, sr
}

// The client side (pg_async's TLS) against vanilla's own server side: each
// Verify mode against the self-signed localhost/loopback certificate, a host
// the certificate does not name, a session re-armed for a second connection,
// and data both ways.
fn test_client_sessions_against_the_server() {
	$if vanilla_tls ? {
		srv_cfg := new_self_signed() or { panic(err) }
		defer {
			srv_cfg.free()
		}
		ca := os.join_path(os.temp_dir(), 'vanilla_tls_client_ca_${os.getpid()}.pem')
		os.write_file(ca, srv_cfg.cert_pem()) or { panic(err) }
		defer {
			os.rm(ca) or {}
		}
		cases := [
			ClientCase{.full, 'localhost', ''},
			ClientCase{.full, '127.0.0.1', ''},
			ClientCase{.full, '::1', ''},
			ClientCase{.full, 'db.example.com', 'does not match the host name'},
			// An IP the certificate does not carry as an iPAddress SAN (#233).
			ClientCase{.full, '10.0.0.5', ip_mismatch},
			ClientCase{.full, '::2', ip_mismatch},
			// Any spelling getaddrinfo dials as an address is an IP host too:
			// 127.0.0.1, ::1 (the zone is not part of it), 127.0.0.2.
			ClientCase{.full, '127.1', ''},
			ClientCase{.full, '0x7f.0.0.1', ''},
			ClientCase{.full, '::1%1', ''},
			ClientCase{.full, '127.2', ip_mismatch},
			ClientCase{.full, 'fe80::1%lo', ip_mismatch},
			ClientCase{.chain, 'db.example.com', ''},
			ClientCase{.off, 'db.example.com', ''},
		]
		for case in cases {
			verify, host, want_err := case.verify, case.host, case.want_err
			cli_cfg := new_client(if verify == .off { '' } else { ca }, verify) or { panic(err) }
			mut cli := Session{}
			for round in 0 .. 2 {
				fds := nonblocking_pair()
				srv := srv_cfg.new_session(fds[0]) or { panic('server session') }
				if round == 0 {
					cli = cli_cfg.new_client_session(fds[1], host) or { panic('client session') }
				} else {
					// A re-dial: the same session, re-armed on a new socket.
					assert cli.reset(fds[1])
				}
				cr, _ := handshake_both(cli, srv)
				if want_err != '' {
					assert cr == closed, '${verify} ${host}: the handshake must fail'
					assert cli.handshake_error().contains(want_err), cli.handshake_error()
					assert cli.verify_failed()
				} else {
					assert cr == 0, '${verify} ${host}: ${cli.handshake_error()}'
					// Exact-size C buffers: under AddressSanitizer a read or
					// write past either end (Mbed TLS's memcpy included) aborts.
					msg := 'ping ${host} ${round}'
					out := unsafe { &u8(C.malloc(msg.len)) }
					unsafe { vmemcpy(out, msg.str, msg.len) }
					assert cli.write_from(out, msg.len) == msg.len
					inb := unsafe { &u8(C.malloc(msg.len)) }
					srv.mark_readable()
					assert srv.read_into(inb, msg.len) == msg.len
					assert unsafe { tos(inb, msg.len) } == msg
					assert srv.write_from(out, msg.len) == msg.len
					cli.mark_readable()
					assert cli.read_into(inb, msg.len) == msg.len
					assert !cli.peer_closed()
					unsafe {
						C.free(out)
						C.free(inb)
					}
				}
				// Round 0 ends with the server's close_notify (srv.free sends one);
				// round 1 with a bare EOF first, which is not a clean TLS close.
				if round == 1 {
					C.shutdown(fds[0], C.SHUT_WR)
				}
				srv.free()
				if want_err == '' {
					cli.mark_readable()
					assert cli.read_into(buf_scratch().data, 16) == closed
					assert cli.peer_closed()
					assert cli.close_notify() == (round == 0), '${verify} ${host} round ${round}'
				}
				assert cli.reset(-1) // detach before the fd is closed
				C.close(fds[0])
				C.close(fds[1])
			}
			cli.free()
			cli_cfg.free()
		}
	}
}

// An IP host matches only an iPAddress SAN (RFC 9525 §6.2). A certificate that
// spells the address as a dNSName, exact or wildcard, is refused under
// Verify.full and still accepted under Verify.chain, which checks no name
// (#233: Mbed TLS matched the IP as a DNS name). The same for a host that only
// getaddrinfo reads as an address (127.1 dials 127.0.0.1).
fn test_ip_host_matches_ip_sans_only() {
	$if vanilla_tls ? {
		for c in [['DNS:127.0.0.1', '127.0.0.1'], ['DNS:*.0.0.1', '127.0.0.1'], ['DNS:127.1', '127.1'],
			['DNS:*.1', '127.1']] {
			san, host := c[0], c[1]
			srv_cfg := new_self_signed(sans: [san]) or { panic(err) }
			ca := os.join_path(os.temp_dir(), 'vanilla_tls_ipsan_ca_${os.getpid()}.pem')
			os.write_file(ca, srv_cfg.cert_pem()) or { panic(err) }
			for verify in [Verify.full, .chain] {
				cli_cfg := new_client(ca, verify) or { panic(err) }
				fds := nonblocking_pair()
				srv := srv_cfg.new_session(fds[0]) or { panic('server session') }
				cli := cli_cfg.new_client_session(fds[1], host) or { panic('client session') }
				cr, _ := handshake_both(cli, srv)
				if verify == .full {
					assert cr == closed, '${san} ${host}: the handshake must fail'
					assert cli.handshake_error().contains(ip_mismatch), cli.handshake_error()
					assert cli.verify_failed()
				} else {
					assert cr == 0, '${san} ${host} ${verify}: ${cli.handshake_error()}'
				}
				assert cli.reset(-1)
				srv.free()
				C.close(fds[0])
				C.close(fds[1])
				cli.free()
				cli_cfg.free()
			}
			os.rm(ca) or {}
			srv_cfg.free()
		}
	}
}

// negotiated is the protocol a client that offers only `proto` agrees on with
// the server config, '' for none (Mbed TLS then fails the handshake).
fn negotiated(srv_cfg &Config, proto string) string {
	cli_cfg := new_client('', .off) or { panic(err) }
	cli_cfg.set_alpn(proto) or { panic(err) }
	fds := nonblocking_pair()
	srv := srv_cfg.new_session(fds[0]) or { panic('server session') }
	cli := cli_cfg.new_client_session(fds[1], 'localhost') or { panic('client session') }
	handshake_both(cli, srv)
	got := srv.alpn()
	srv.free()
	cli.free()
	C.close(fds[0])
	C.close(fds[1])
	cli_cfg.free()
	return got
}

// set_alpn holds 4 protocols, and each one can be agreed on. A 5th is an error
// that leaves the list as it was: it used to be merged into the 4th (#297). So
// is an empty name, which used to replace the list before it was refused.
fn test_alpn_takes_four_protocols_and_refuses_a_fifth() {
	$if vanilla_tls ? {
		cfg := new_self_signed() or { panic(err) }
		defer {
			cfg.free()
		}
		cfg.set_alpn('p1,p2,p3,p4') or { panic(err) }
		for proto in ['p1', 'p2', 'p3', 'p4'] {
			assert negotiated(cfg, proto) == proto
		}
		for refused in ['q1,q2,q3,q4,q5', 'q1,', ',q1', 'q1,,q2'] {
			if _ := cfg.set_alpn(refused) {
				assert false, '"${refused}" was accepted'
			}
			assert negotiated(cfg, 'p4') == 'p4', refused
			assert negotiated(cfg, 'q1') == '', refused
		}
	}
}

fn C.shutdown(fd int, how int) int

// ip_mismatch is handshake_error() for an IP host whose address the
// certificate does not carry: not Mbed TLS's text, which speaks of the CN.
const ip_mismatch = 'does not match the host name: the address is in none of its iPAddress SANs (IP:)'

struct ClientCase {
	verify   Verify
	host     string
	want_err string // '' = the handshake succeeds
}

fn buf_scratch() []u8 {
	return []u8{len: 16}
}

// A root certificate file that is missing, or holds no certificate, is an
// error at config time; with Verify.off no file is read at all.
fn test_client_config_errors() {
	$if vanilla_tls ? {
		if _ := new_client('/nonexistent/ca.pem', .full) {
			assert false, 'a missing CA file must be an error'
		} else {
			assert err.msg().contains('/nonexistent/ca.pem'), err.msg()
		}
		junk := os.join_path(os.temp_dir(), 'vanilla_tls_junk_${os.getpid()}.pem')
		os.write_file(junk, 'not a certificate\n') or { panic(err) }
		defer {
			os.rm(junk) or {}
		}
		if _ := new_client(junk, .chain) {
			assert false, 'a file without a certificate must be an error'
		}
		c := new_client('/nonexistent/ca.pem', .off) or { panic(err) }
		c.free()
	}
}

// set_session_tickets (#236): a server config that sends TLS 1.3
// NewSessionTickets sends them at the end of the handshake, so records wait
// on the client's socket before any data; the client reads past them to the
// data, and the session falls back from kTLS. Without it nothing follows the
// handshake.
fn test_server_session_tickets() {
	$if vanilla_tls ? {
		for n in [0, 2] {
			srv_cfg := new_self_signed() or { panic(err) }
			srv_cfg.set_session_tickets(n) or { panic(err) }
			cli_cfg := new_client('', .off) or { panic(err) }
			fds := nonblocking_pair()
			srv := srv_cfg.new_session(fds[0]) or { panic('server session') }
			cli := cli_cfg.new_client_session(fds[1], 'localhost') or { panic('client session') }
			cr, sr := handshake_both(cli, srv)
			assert cr == 0 && sr == 0, cli.handshake_error()
			mut peek := [4096]u8{}
			waiting := C.vanilla_recv(fds[1], &peek[0], u64(peek.len), C.MSG_PEEK | C.MSG_DONTWAIT)
			if n == 0 {
				assert waiting < 0, 'nothing should follow the handshake, got ${waiting} bytes'
			} else {
				assert waiting > 0, 'the tickets should follow the handshake'
			}
			// The ticket check comes first: the session stays on userspace TLS
			// whatever the socket (here AF_UNIX, where kTLS cannot attach).
			assert !srv.enable_ktls(fds[0])
			assert !srv.ktls_failed()
			msg := 'after the tickets'
			assert srv.write_from(msg.str, msg.len) == msg.len
			mut got := [64]u8{}
			cli.mark_readable()
			r := cli.read_into(&got[0], got.len)
			assert r == msg.len, 'the client read ${r}'
			assert unsafe { tos(&got[0], r) } == msg
			srv.free()
			cli.free()
			C.close(fds[0])
			C.close(fds[1])
			cli_cfg.free()
			srv_cfg.free()
		}
		cfg := new_self_signed() or { panic(err) }
		if _ := cfg.set_session_tickets(70000) {
			assert false, 'more than 65535 tickets must be an error'
		}
		cfg.free()
	}
}

fn C.vanilla_recv(fd int, buf voidptr, n u64, flags int) int
