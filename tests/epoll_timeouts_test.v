// Connection-reaping edge cases on the plain epoll worker that
// backend_behaviors_test.v does not cover: what the read/idle deadlines must
// NOT reap (a taken-over connection, also once a frame split across bursts
// completes; a parked request; a request streaming from a watch), a suspended
// request that can never resume (closed, not leaked), and the flows that keep
// a request open across edges (Expect: 100-continue, a streamed > 1 MiB
// upload) while those deadlines are armed. Plus a connect storm whose
// requests arrive with the connection — the accept-time EPOLLOUT birth edge
// must still serve the EPOLLIN half. Also: a pipelined request's own read
// deadline; no 408 inside a pending response, yet a stalled streamed upload
// still gets its 408, also after Expect: 100-continue; streams whose clients
// all vanish at once are released exactly once; an app's fd that a finished
// watch left registered is never adopted as a connection, nor spun on once
// it reads EOF (a pooled fd whose upstream went away), births on or off; and a
// request that parks on its own client's writability leaves the connection
// serving. And the #155 checks, each built as an exact order of events in one
// epoll_wait batch (see "choreographed checks" below): the sweep's 408 to a
// peer that is already gone must not raise SIGPIPE; a pipelined head whose
// client vanished mid-stream keeps its result from the next client; a
// continuation that steps away from an fd leaves no spin and no zombie
// behind; and a stale event for an fd closed earlier in the batch neither
// releases a connection twice nor wakes the new watch on a reused number. And
// (#231) a disconnected client's tombstone whose continuation steps to a fresh
// fd: no panic past the watch table, the step's continuation runs, and the
// next client's reply on the pooled fd stays its own. And (#257) such a step
// leaks no fd when it lands on the dead client's number, queues one dead slot
// when it watches the same fd twice, and pops the tombstone when it is
// refused.
// The checks that need no watch reactor or takeover also run on the poll
// backend (`-d vanilla_poll`), which shares the 408 / fresh-deadline rules.
// The kqueue worker (macOS) runs all of them but the ones that take a
// connection over, park several requests on one fd, or look at a Linux-only
// detail (see "kqueue (macOS)" at the end): its timers are testkit.timer_fd,
// and the choreographed checks order their events in one kevent batch the way
// they do in one epoll_wait batch.
//
// vtest contract (docs/VTEST.md): the only clocks are the server's Limits. A
// "pause longer than idle" is produced by a WITNESS connection the server
// itself reaps by a deadline at least as long as the idle budget: when
// fire(witness) returns, that much server time has passed while the
// connection under test sat still — no client sleeps, no stopwatch deadlines.
import os
import server
import core
import socket
import sync.stdatomic
import testkit
import time
import transport
import vtest

#flag windows -I @VMODROOT/testkit/windows
#include "@VMODROOT/core/libc_shim.h"

#include <sys/socket.h>
#include <sys/resource.h>
#include <fcntl.h>

$if linux {
	#include <sys/syscall.h>
}

struct C.rlimit {
mut:
	rlim_cur u64
	rlim_max u64
}

fn C.getrlimit(resource int, rlim &C.rlimit) int
fn C.setrlimit(resource int, rlim &C.rlimit) int

fn C.vanilla_read(fd int, buf voidptr, count u64) int
fn C.vanilla_write(fd int, buf voidptr, count u64) int
fn C.close(fd int) int
fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.getpid() int
fn C.clock() i64 // this process's CPU time, in CLOCKS_PER_SEC (1e6 on POSIX) units
fn C.vanilla_send(__fd int, __buf voidptr, __n u64, __flags int) int
fn C.vanilla_recv(__fd int, __buf voidptr, __n u64, __flags int) int
fn C.vt_socket_id(fd int) u64 // testkit/windows/sys/socket.h
fn C.vt_open_sockets() int

// et_fd_room makes fd number `n` usable: it raises the RLIMIT_NOFILE soft
// limit past `n`, up to the hard limit. false when the hard limit is too low
// (a check pinned to `n` is then skipped, not failed).
fn et_fd_room(n int) bool {
	mut rl := C.rlimit{}
	if C.getrlimit(C.RLIMIT_NOFILE, &rl) != 0 {
		return false
	}
	if rl.rlim_cur > u64(n) {
		return true
	}
	if rl.rlim_max <= u64(n) {
		return false
	}
	rl.rlim_cur = u64(n) + 1
	return C.setrlimit(C.RLIMIT_NOFILE, &rl) == 0
}

// et_many_fds makes room for a check that opens some hundreds of connections
// with both ends in this process: a macOS shell allows 256 fds by default
// (and a timer is two fds there), Linux 1024, which those checks fit in.
fn et_many_fds() bool {
	$if macos {
		return et_fd_room(2048)
	} $else {
		return true
	}
}

// et_pinned_tombstone_step runs check_tombstone_steps_to_new_fd pinned to fd
// 4000 (past the watch table) when the fd limit allows it.
fn et_pinned_tombstone_step(backend server.IOBackend, limits server.Limits) ! {
	if !et_fd_room(4000) {
		eprintln('[test] RLIMIT_NOFILE hard limit <= 4000: skipping the fd-4000 variant')
		return
	}
	check_tombstone_steps_to_new_fd(backend, limits, 4000)!
}

const et_req = 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok'.bytes()

const et_delay_req = 'GET /delay HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_delayed = 'HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: keep-alive\r\n\r\ndelayed'.bytes()

// /stream answers a Content-Length body in et_ticks pieces, one per timer tick:
// the connection streams from a watch (flush, re-park) for et_ticks *
// et_tick_ms — several idle budgets — before the response completes.
const et_ticks = 6
const et_tick_ms = 150

// How long et_await_parks waits for a request to park: far more than a loaded
// runner needs to schedule the accept thread, and only a failing run pays it.
const et_park_wait = 10 * time.second
const et_stream_req = 'GET /stream HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_stream_head = 'HTTP/1.1 200 OK\r\nContent-Length: 30\r\nConnection: keep-alive\r\n\r\n'.bytes() // 30 = et_ticks * et_tick.len
const et_tick = 'tick\n'.bytes()

const et_upgrade_req = 'GET /up HTTP/1.1\r\nHost: x\r\nUpgrade: echo\r\nConnection: Upgrade\r\n\r\n'.bytes()
const et_switching = 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: echo\r\nConnection: Upgrade\r\n\r\n'.bytes()

// /lines upgrades to a line protocol (et_line_conn): a frame is one line.
const et_lines_req = 'GET /lines HTTP/1.1\r\nHost: x\r\nUpgrade: lines\r\nConnection: Upgrade\r\n\r\n'.bytes()

const et_expect_head = 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n'.bytes()
const et_expect_body = 'hello'.bytes()

const et_upload_body_len = 2 * 1024 * 1024 // > the 1 MiB streaming threshold ⇒ drain path
const et_upload_chunk_len = 64 * 1024
const et_upload_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: keep-alive\r\n\r\nuploaded'.bytes()

// /big answers 7 MiB (under the 8 MiB pending-write cap): more than a peer
// that is not reading can take, so the rest stays parked in write_buf.
const et_big_len = 7 * 1024 * 1024
const et_big_req = 'GET /big HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_big_head = 'HTTP/1.1 200 OK\r\nContent-Length: ${et_big_len}\r\nConnection: keep-alive\r\n\r\n'.bytes()
const et_big_fill = u8(`a`)

// /sock parks on a socketpair end (.writable), then steps to a timer while
// keeping that end open (and registered: its watch is level-triggered).
const et_sock_req = 'GET /sock HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()

// /pool parks on a pooled "upstream" (a socketpair end) for its reply, then
// answers and keeps that end open for the next request (a plain watch_fd: the
// examples/mesh and DB-pool pattern). The upstream then goes away.
const et_pool_req = 'GET /pool HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()

// EtPool is where /pool leaves its pooled end, for the check to inspect: its
// number and its socket's inode (a closed fd's number is soon reused).
struct EtPool {
mut:
	fd    i64 = -1
	inode i64
}

const et_pool = &EtPool{}

// --- choreographed checks (#155) ---------------------------------------------
// Each needs a given order of events inside ONE epoll_wait batch. An
// orchestrator handler produces it: with workers: 1 it runs on the only
// worker, which is busy inside it, so the events it makes ready (closing a
// hand-rolled client, writing a socketpair peer or a request into a client)
// queue in the kernel's FIFO ready list and come back in that order in the
// next batch. The server listens on a unix socket: a send to a closed AF_UNIX
// peer fails at once (EPIPE), where a TCP peer that sent FIN takes one more.
// No connection is opened while that batch runs: accept (another thread)
// could hand it a number the batch frees. A check's helper connections are
// opened, and served once, before its orchestrator.

// EtChoreo is where those checks keep the fds their handlers act on: the
// handlers run on the worker thread, the check on the test thread. -1 = unset.
struct EtChoreo {
mut:
	a        i64 = -1 // hand-rolled client A's own end (an orchestrator closes it)
	b        i64 = -1 // hand-rolled client B's own end (an orchestrator writes a request into it)
	x        i64 = -1 // a watched socketpair end, server side
	peer     i64 = -1 // x's peer: writing it makes x readable
	up0      i64 = -1 // the mock pipelined upstream: the end every /pq parks on
	up1      i64 = -1 // ...and the end its "DB" writes the results into, in order
	pinned   i64 // 1 once /h6new's timer holds x's (freed) number
	spurious i64 // continuations that ran with nothing ready
	// #231: /tpark's continuation steps to a fresh fd (x, peer) while `step`
	// is 1, pinned to number `pin` when > 0; `tparked` counts the parks of
	// /tpark, /tstep, /pq and /txpark, and `retried` the runs of the fresh fd's
	// continuation.
	step    i64
	pin     i64
	tparked i64
	retried i64
	step2   i64 // runs of /tstep's second step, with its own payload
	// #257: the other `step` modes of /tpark's continuation (see et_tup_done).
	// `bad` is an fd epoll refuses (/dev/null), `refused` counts the replies
	// read by a continuation whose next step is then refused.
	bad     i64 = -1
	refused i64
	num     i64 = -1 // A's number on the server, as its park saw it (event_loop.client_fd)
	xino    i64 // the inode of the fd at x, when a check records it
}

const et_ch = &EtChoreo{}

fn et_ch_reset() {
	mut c := unsafe { et_ch }
	for p in [&c.a, &c.b, &c.x, &c.peer, &c.up0, &c.up1, &c.bad, &c.num] {
		stdatomic.store_i64(p, -1)
	}
	for p in [&c.pinned, &c.spurious, &c.step, &c.pin, &c.tparked, &c.retried, &c.step2, &c.refused,
		&c.xino] {
		stdatomic.store_i64(p, 0)
	}
}

// et_ch_close closes and clears the fd kept in *p, if any. Each fd has one
// closer at a time (its handler on the worker, or the check once the harness
// stopped), so a load then a store is enough.
fn et_ch_close(p &i64) {
	fd := stdatomic.load_i64(p)
	if fd >= 0 {
		stdatomic.store_i64(p, -1)
		C.close(int(fd))
	}
}

// et_stop ends a check that goes on to close fds of the choreography from its
// own thread: two round trips on a fresh connection, then Harness.stop.
// Server.shutdown does not stop the workers, and a watch that finished leaves
// its fd registered: if the fd is still ready (a .writable watch always is),
// the epoll worker detaches it (epoll_ctl) in the batch after the one that ran
// the continuation. A check that has just seen the continuation's effect and
// closes that fd at once closes it under that epoll_ctl: harmless to the
// kernel, but two threads on one fd with no order between them, which the
// race detector reports. The first round trip is served in that batch at the
// earliest and the second in a later one, so the worker is done with the fd;
// its reply is also the order the race detector sees.
fn et_stop(mut h vtest.Harness) {
	h.fire([
		vtest.Script{
			rounds: [vtest.Round{
				send: et_req
			}, vtest.Round{
				send: et_req
			}]
		},
	]) or {}
	h.stop()
}

// et_ch_write writes b into the fd kept in *p (a peer or a client end).
fn et_ch_write(p &i64, b []u8) {
	fd := stdatomic.load_i64(p)
	if fd >= 0 {
		et_write_all(int(fd), b)
	}
}

fn et_uds(tag string) string {
	return os.join_path(os.temp_dir(), 'vanilla_et_${tag}_${os.getpid()}.sock')
}

// et_dial connects a hand-rolled client to the unix socket at path and writes
// req on it. Blocking: vtest does not own this fd, the check reads it itself.
fn et_dial(path string, req []u8) !int {
	fd := transport.dial_unix(path)!
	socket.set_blocking(fd, true)
	socket.set_nosigpipe(fd)
	et_write_all(fd, req)
	return fd
}

// MSG_NOSIGNAL is Linux's: macOS has SO_NOSIGPIPE, set on each fd instead
// (socket.set_nosigpipe, a no-op on Linux).
const et_msg_nosignal = $if linux { C.MSG_NOSIGNAL } $else { 0 }

// et_pair opens a socketpair with both ends non-blocking and, on macOS,
// SO_NOSIGPIPE (SOCK_NONBLOCK and MSG_NOSIGNAL are Linux's). Returns 0, or -1.
fn et_pair(mut sv [2]i32) int {
	if C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) != 0 {
		return -1
	}
	for fd in sv {
		socket.set_blocking(int(fd), false)
		socket.set_nosigpipe(int(fd))
	}
	return 0
}

// et_reactor is the readiness worker of this OS, which the choreographed
// checks are written against: epoll on Linux, kqueue on macOS (where
// `IOBackend` has that single member, = 0).
fn et_reactor() server.IOBackend {
	$if linux {
		return .epoll
	} $else {
		return unsafe { server.IOBackend(0) }
	}
}

// et_is_reactor reports whether `backend` is a readiness worker (epoll,
// kqueue): one that sees a parked client hang up at once, and counts every
// connection in active_conns.
fn et_is_reactor(backend server.IOBackend) bool {
	$if linux {
		return backend == .epoll
	} $else {
		return true
	}
}

// Where the open fds of this process are listed, one entry per number.
const et_fd_dir = $if linux { '/proc/self/fd' } $else { '/dev/fd' }

fn et_write_all(fd int, b []u8) {
	mut off := 0
	for off < b.len {
		n := C.vanilla_send(fd, unsafe { &b[off] }, u64(b.len - off), et_msg_nosignal)
		if n <= 0 {
			return
		}
		off += n
	}
}

// et_read_response reads one Content-Length framed response from a blocking
// hand-rolled client. No timeout (the vtest liveness contract): a server that
// never answers hangs the check, which the CI step timeout bounds.
fn et_read_response(fd int) []u8 {
	mut acc := []u8{}
	mut buf := [4096]u8{}
	for {
		s := acc.bytestr()
		head := s.index('\r\n\r\n') or { -1 }
		if head >= 0 {
			cl := s.all_after('Content-Length: ').all_before('\r\n').int()
			if acc.len >= head + 4 + cl {
				return acc[..head + 4 + cl]
			}
		}
		n := C.vanilla_recv(fd, &buf[0], u64(buf.len), 0)
		if n <= 0 {
			return acc
		}
		acc << buf[..n]
	}
	return acc
}

const et_zombie = 'HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: keep-alive\r\n\r\nzombie'.bytes()
const et_spurious = 'HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: keep-alive\r\n\r\nspurious'.bytes()

// /block408 holds the worker for longer than a 500 ms read budget plus a
// sweep interval, then parks on a socketpair end that is already readable,
// whose continuation closes client A.
const et_block408_req = 'GET /block408 HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_block408_prefix = 'GET /block408'.bytes()

// /park parks on a request-owned socketpair end (et_ch.x / et_ch.peer). Two
// orchestrators then order a hangup of client A (parked there) and x's
// readiness: /hupfirst closes A first, /readyfirst makes x readable first.
const et_park_req = 'GET /park HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_park_prefix = 'GET /park'.bytes()
const et_hupfirst_req = 'GET /hupfirst HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_hupfirst_prefix = 'GET /hupfirst'.bytes()
const et_readyfirst_req = 'GET /readyfirst HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_readyfirst_prefix = 'GET /readyfirst'.bytes()

// /h6orch closes client A (parked on x), writes /h6new into client B, then
// makes x readable. /h6new parks on a fresh 300 ms timer that takes x's
// number.
const et_h6orch_req = 'GET /h6orch HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_h6orch_prefix = 'GET /h6orch'.bytes()
const et_h6new_req = 'GET /h6new HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_h6new_prefix = 'GET /h6new'.bytes()

// /pq pipelines on one mock upstream (et_ch.up0, persistent): every request
// parks on it, and the results come back in order, one byte each. A `.`
// streams the head of the parked request's response first. /qorch streams a
// `.` to the head and closes client A (the head) behind it; /qfeed writes
// the results `1` then `2`.
const et_pq_req = 'GET /pq HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_pq_prefix = 'GET /pq'.bytes()
const et_pq_head = 'HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: keep-alive\r\n\r\n'.bytes()
const et_qorch_req = 'GET /qorch HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_qorch_prefix = 'GET /qorch'.bytes()
const et_qfeed_req = 'GET /qfeed HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_qfeed_prefix = 'GET /qfeed'.bytes()

// /tpark parks on the mock upstream (et_ch.up0, persistent) like /pq; its
// continuation reads one reply byte, then "retries on a fresh connection" (a
// new socketpair end, persistent) while et_ch.step is set, or answers. /torch
// closes client A (parked there) and then makes the upstream readable, so the
// retry runs from A's tombstone; /tfire makes the upstream readable; /tretry
// makes the fresh end readable.
const et_tpark_req = 'GET /tpark HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_tpark_prefix = 'GET /tpark'.bytes()
const et_torch_req = 'GET /torch HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_torch_prefix = 'GET /torch'.bytes()
const et_tfire_req = 'GET /tfire HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_tfire_prefix = 'GET /tfire'.bytes()
const et_tretry_req = 'GET /tretry HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_tretry_prefix = 'GET /tretry'.bytes()

// /tstep parks on the mock upstream like /tpark, for a two-step chain on that
// one fd: the first step reads the reply byte, then waits for the upstream to
// be writable with another continuation and payload (an exchange that must
// send next).
const et_tstep_req = 'GET /tstep HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_tstep_prefix = 'GET /tstep'.bytes()

// /trej parks on the mock upstream like /tpark, then rejects its own park
// (.close after the watch): the runtime tombstones it and closes the
// connection. On io_uring, where a hangup tombstones nothing, that is how a
// check gets a tombstone (#257).
const et_trej_req = 'GET /trej HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_trej_prefix = 'GET /trej'.bytes()

// /tclose closes client A, and nothing else: its hangup is reported by the
// next batch. /tdial opens a "pooled connection" (a socketpair end, x, peer)
// on the lowest free number from A's, which is A's own when it is free: the
// pool re-dialing, or dialing lazily, after A's socket closed (#257).
const et_tclose_req = 'GET /tclose HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_tclose_prefix = 'GET /tclose'.bytes()
const et_tdial_req = 'GET /tdial HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_tdial_prefix = 'GET /tdial'.bytes()

// /txpark parks a live client on the fresh end x (persistent) and answers
// with the byte /tretry writes into it (#257).
const et_txpark_req = 'GET /txpark HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_txpark_prefix = 'GET /txpark'.bytes()

// /stepw parks on a socketpair end (.writable), then steps to a 500 ms timer
// keeping that end open. /stepr does the same on an end that is readable (a
// complete request waits in it), then checks that nothing read it meanwhile.
const et_stepw_req = 'GET /stepw HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_stepw_prefix = 'GET /stepw'.bytes()
const et_stepr_req = 'GET /stepr HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_stepr_prefix = 'GET /stepr'.bytes()

// /self parks on its own client socket becoming writable (the backpressure
// pattern), then answers.
const et_self_req = 'GET /self HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()

// /forever streams one byte per 1 ms timer tick and never ends (an SSE-style
// stream whose client simply goes away).
const et_forever_req = 'GET /forever HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_forever_head = 'HTTP/1.1 200 OK\r\nContent-Length: 1000000000\r\nConnection: keep-alive\r\n\r\n'.bytes()

// A connection that never sends: completes only when the server closes it.
const et_silent = vtest.Script{
	rounds:   [
		vtest.Round{
			send: []u8{}
			want: 0
		},
	]
	then_eof: true
}

// A connection that is served once, then goes idle: completes only when the
// server's idle deadline closes it, at least idle_ms after its response.
const et_idle_witness = vtest.Script{
	rounds:   [
		vtest.Round{
			send: et_req
			want: 1
		},
	]
	then_eof: true
}

@[direct_array_access]
fn et_has_prefix(req []u8, prefix []u8) bool {
	if req.len < prefix.len {
		return false
	}
	for i in 0 .. prefix.len {
		if req[i] != prefix[i] {
			return false
		}
	}
	return true
}

const et_delay_prefix = 'GET /delay'.bytes()
const et_stream_prefix = 'GET /stream'.bytes()
const et_up_prefix = 'GET /up'.bytes()
const et_lines_prefix = 'GET /lines'.bytes()
const et_upload_prefix = 'POST /upload'.bytes()
const et_lost_prefix = 'GET /lost'.bytes()
const et_lost_req = 'GET /lost HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_nowatch_prefix = 'GET /nowatch'.bytes()
const et_ok_nowatch_ok = 'GET / HTTP/1.1\r\nHost: x\r\n\r\nGET /nowatch HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const et_big_prefix = 'GET /big'.bytes()
const et_sock_prefix = 'GET /sock'.bytes()
const et_forever_prefix = 'GET /forever'.bytes()
const et_self_prefix = 'GET /self'.bytes()
const et_pool_prefix = 'GET /pool'.bytes()

// et_timerfd arms a timer fd that first fires after `ms`, then every
// `interval_ms` (0 = one-shot): a CLOCK_MONOTONIC timerfd on Linux, testkit's
// stand-in elsewhere.
fn et_timerfd(ms int, interval_ms int) int {
	return testkit.timer_fd(ms, interval_ms, false)
}

fn et_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if et_has_prefix(req, et_delay_prefix) {
		// Parked for 3x the 300 ms budgets used below.
		event_loop.watch_fd(et_timerfd(900, 0), .readable, et_delay_done, unsafe { nil })
		return .suspend
	}
	if et_has_prefix(req, et_stream_prefix) {
		out << et_stream_head
		event_loop.watch_fd(et_timerfd(et_tick_ms, et_tick_ms), .readable, et_stream_tick,
			voidptr(u64(0)))
		return .suspend
	}
	if et_has_prefix(req, et_lines_prefix) {
		if !core.queue_takeover(et_line_conn, unsafe { nil }) {
			out << et_ok // not takeover-capable: the test then fails on the missing 101
			return .done
		}
		out << et_switching
		return .done
	}
	if et_has_prefix(req, et_up_prefix) {
		if !core.queue_takeover(et_echo_conn, unsafe { nil }) {
			out << et_ok // not takeover-capable: the test then fails on the missing 101
			return .done
		}
		out << et_switching
		return .done
	}
	if et_has_prefix(req, et_lost_prefix) {
		event_loop.watch_fd(et_timerfd(50, 0), .readable, et_lost_rearm, unsafe { nil })
		return .suspend
	}
	if et_has_prefix(req, et_nowatch_prefix) {
		return .suspend // no watch_fd: nothing can ever resume it
	}
	if et_has_prefix(req, et_upload_prefix) {
		out << et_upload_ok // answered from the head; the body is drained unseen
		return .done
	}
	if et_has_prefix(req, et_forever_prefix) {
		out << et_forever_head
		event_loop.watch_fd(et_timerfd(1, 1), .readable, et_forever_tick, unsafe { nil })
		return .suspend
	}
	if et_has_prefix(req, et_big_prefix) {
		out << et_big_head
		start := out.len
		unsafe {
			out.grow_len(et_big_len)
			vmemset(&out[start], et_big_fill, et_big_len)
		}
		return .done
	}
	if et_has_prefix(req, et_self_prefix) {
		event_loop.watch_fd(client_fd, .writable, et_self_done, unsafe { nil })
		return .suspend
	}
	if et_has_prefix(req, et_pool_prefix) {
		mut sv := [2]i32{} // C ints: V int is 64-bit
		if C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) != 0 {
			return .close // no response: the test fails on the missing frame
		}
		reply := [u8(`x`)]!
		C.vanilla_write(int(sv[1]), &reply[0], 1) // the upstream's reply, ready at once
		pair := voidptr(u64(u32(sv[0])) | (u64(u32(sv[1])) << 32))
		event_loop.watch_fd(int(sv[0]), .readable, et_pool_done, pair)
		return .suspend
	}
	if et_has_prefix(req, et_sock_prefix) {
		mut sv := [2]i32{} // C ints: V int is 64-bit
		if C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) != 0 {
			return .close // no response: the test fails on the missing frame
		}
		// Both ends ride in the payload: low 32 bits, high 32 bits.
		pair := voidptr(u64(u32(sv[0])) | (u64(u32(sv[1])) << 32))
		event_loop.watch_fd(int(sv[0]), .writable, et_sock_step, pair)
		return .suspend
	}
	return et_choreo_handler(req, mut out, mut event_loop)
}

// et_choreo_handler serves the routes of the choreographed checks (#155).
fn et_choreo_handler(req []u8, mut out []u8, mut event_loop core.EventLoop) core.Step {
	mut c := unsafe { et_ch }
	if et_has_prefix(req, et_block408_prefix) {
		// A blocking read on a timerfd holds the worker (lower bound only).
		tfd := et_timerfd(1000, 0)
		mut tmp := [8]u8{}
		C.vanilla_read(tfd, &tmp[0], 8)
		C.close(tfd)
		mut sv := [2]i32{}
		if C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) != 0 {
			return .close
		}
		one := [u8(`x`)]!
		C.vanilla_write(int(sv[1]), &one[0], 1)
		pair := voidptr(u64(u32(sv[0])) | (u64(u32(sv[1])) << 32))
		event_loop.watch_fd(int(sv[0]), .readable, et_block408_done, pair)
		return .suspend
	}
	if et_has_prefix(req, et_park_prefix) {
		mut sv := [2]i32{}
		if C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) != 0 {
			return .close
		}
		stdatomic.store_i64(&c.x, i64(sv[0]))
		stdatomic.store_i64(&c.peer, i64(sv[1]))
		event_loop.watch_fd(int(sv[0]), .readable, et_park_done, unsafe { nil })
		return .suspend
	}
	if et_has_prefix(req, et_hupfirst_prefix) {
		et_ch_close(&c.a)
		et_ch_write(&c.peer, 'x'.bytes())
		out << et_ok
		return .done
	}
	if et_has_prefix(req, et_readyfirst_prefix) {
		et_ch_write(&c.peer, 'x'.bytes())
		et_ch_close(&c.a)
		out << et_ok
		return .done
	}
	if et_has_prefix(req, et_h6orch_prefix) {
		et_ch_close(&c.a)
		et_ch_write(&c.b, et_h6new_req)
		et_ch_write(&c.peer, 'x'.bytes())
		out << et_ok
		return .done
	}
	if et_has_prefix(req, et_h6new_prefix) {
		mut tfd := et_timerfd_nonblock(300)
		// The kernel hands out the lowest free number, which is x's here unless
		// a lower one is free too: fd numbers are process-wide, shared with the
		// check's own clients and earlier checks. Pin it, as long as x is free.
		x := int(stdatomic.load_i64(&c.x))
		if tfd >= 0 && x >= 0 && tfd != x && et_fd_inode(x) == 0 {
			C.dup2(i32(tfd), i32(x))
			C.close(tfd)
			tfd = x
		}
		if tfd == x {
			stdatomic.store_i64(&c.pinned, 1)
		}
		event_loop.watch_fd(tfd, .readable, et_h6_done, unsafe { nil })
		return .suspend
	}
	if et_has_prefix(req, et_pq_prefix) {
		if stdatomic.load_i64(&c.up0) < 0 {
			mut sv := [2]i32{}
			if et_pair(mut sv) != 0 {
				return .close
			}
			stdatomic.store_i64(&c.up1, i64(sv[1]))
			stdatomic.store_i64(&c.up0, i64(sv[0]))
		}
		stdatomic.add_i64(&c.tparked, 1)
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&c.up0)), .readable, et_pq_done,
			unsafe { nil })
		return .suspend
	}
	if et_has_prefix(req, et_qorch_prefix) {
		et_ch_write(&c.up1, '.'.bytes())
		et_ch_close(&c.a)
		out << et_ok
		return .done
	}
	if et_has_prefix(req, et_qfeed_prefix) {
		et_ch_write(&c.up1, '12'.bytes())
		out << et_ok
		return .done
	}
	if et_has_prefix(req, et_tpark_prefix) || et_has_prefix(req, et_trej_prefix) {
		if stdatomic.load_i64(&c.up0) < 0 {
			mut sv := [2]i32{}
			if et_pair(mut sv) != 0 {
				return .close
			}
			stdatomic.store_i64(&c.up1, i64(sv[1]))
			stdatomic.store_i64(&c.up0, i64(sv[0]))
		}
		stdatomic.add_i64(&c.tparked, 1)
		stdatomic.store_i64(&c.num, i64(event_loop.client_fd))
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&c.up0)), .readable, et_tup_done,
			unsafe { nil })
		if et_has_prefix(req, et_trej_prefix) {
			return .close // rejects the park it armed
		}
		return .suspend
	}
	if et_has_prefix(req, et_tstep_prefix) {
		if stdatomic.load_i64(&c.up0) < 0 {
			mut sv := [2]i32{}
			if et_pair(mut sv) != 0 {
				return .close
			}
			stdatomic.store_i64(&c.up1, i64(sv[1]))
			stdatomic.store_i64(&c.up0, i64(sv[0]))
		}
		stdatomic.add_i64(&c.tparked, 1)
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&c.up0)), .readable, et_tstep_read,
			unsafe { nil })
		return .suspend
	}
	if et_has_prefix(req, et_txpark_prefix) {
		stdatomic.add_i64(&c.tparked, 1)
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&c.x)), .readable, et_txpark_done,
			unsafe { nil })
		return .suspend
	}
	if et_has_prefix(req, et_tclose_prefix) {
		et_ch_close(&c.a)
		out << et_ok
		return .done
	}
	if et_has_prefix(req, et_tdial_prefix) {
		fd := et_pair_at(int(stdatomic.load_i64(&c.num)))
		if fd < 0 {
			return .close
		}
		out << et_ok
		return .done
	}
	if et_has_prefix(req, et_torch_prefix) {
		et_ch_close(&c.a)
		et_ch_write(&c.up1, 'x'.bytes())
		out << et_ok
		return .done
	}
	if et_has_prefix(req, et_tfire_prefix) {
		et_ch_write(&c.up1, 'y'.bytes())
		out << et_ok
		return .done
	}
	if et_has_prefix(req, et_tretry_prefix) {
		et_ch_write(&c.peer, 'r'.bytes())
		out << et_ok
		return .done
	}
	if et_has_prefix(req, et_stepw_prefix) {
		mut sv := [2]i32{}
		if C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) != 0 {
			return .close
		}
		pair := voidptr(u64(u32(sv[0])) | (u64(u32(sv[1])) << 32))
		event_loop.watch_fd(int(sv[0]), .writable, et_stepw_step, pair)
		return .suspend
	}
	if et_has_prefix(req, et_stepr_prefix) {
		mut sv := [2]i32{}
		if et_pair(mut sv) != 0 {
			return .close
		}
		et_write_all(int(sv[1]), et_req) // a whole request waits in sv[0]
		pair := voidptr(u64(u32(sv[0])) | (u64(u32(sv[1])) << 32))
		event_loop.watch_fd(int(sv[0]), .readable, et_stepr_step, pair)
		return .suspend
	}
	out << et_ok
	return .done
}

// et_block408_done closes client A behind the batch that runs it (A's hangup
// is only reported by the next epoll_wait), then answers.
fn et_block408_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	et_ch_close(unsafe { &et_ch.a })
	pair := u64(u64(watch_payload))
	C.close(int(u32(pair & 0xffff_ffff)))
	C.close(int(u32(pair >> 32)))
	out << et_ok
	return .done
}

// et_park_done consumes x's byte, closes both ends and the connection.
fn et_park_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut tmp := [8]u8{}
	C.vanilla_read(ready_fd, &tmp[0], 8)
	mut c := unsafe { et_ch }
	stdatomic.store_i64(&c.x, -1)
	C.close(ready_fd)
	et_ch_close(&c.peer)
	return .close
}

// et_h6_done answers `ok` once its timer really expired, `spurious` if it
// ran with nothing to read.
fn et_h6_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut v := u64(0)
	mut c := unsafe { et_ch }
	if C.vanilla_read(ready_fd, &v, 8) == 8 {
		out << et_ok
	} else {
		stdatomic.add_i64(&c.spurious, 1)
		out << et_spurious
	}
	C.close(ready_fd)
	return .done
}

// et_timerfd_nonblock is a one-shot, non-blocking et_timerfd: a read before
// it expires fails (EAGAIN) instead of blocking the worker.
fn et_timerfd_nonblock(ms int) int {
	return testkit.timer_fd(ms, 0, true)
}

// et_pq_done takes the next result off the mock upstream, in order: `.`
// streams the response head (payload 1 = head sent), a digit completes it.
fn et_pq_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut b := [1]u8{}
	if C.vanilla_read(ready_fd, &b[0], 1) != 1 {
		event_loop.watch_fd_persistent(ready_fd, .readable, et_pq_done, watch_payload)
		return .suspend
	}
	if b[0] == `.` {
		out << et_pq_head
		event_loop.watch_fd_persistent(ready_fd, .readable, et_pq_done, voidptr(u64(1)))
		return .suspend
	}
	if watch_payload == unsafe { nil } {
		out << et_pq_head
	}
	out << b[0]
	return .done
}

// et_tup_done takes the upstream's reply byte. While et_ch.step is set it then
// retries on a fresh connection: a new socketpair end (pinned to et_ch.pin
// when set), watched persistently. Otherwise it answers.
fn et_tup_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut c := unsafe { et_ch }
	mut b := [1]u8{}
	if C.vanilla_read(ready_fd, &b[0], 1) != 1 {
		event_loop.watch_fd_persistent(ready_fd, .readable, et_tup_done, watch_payload)
		return .suspend
	}
	step := stdatomic.load_i64(&c.step)
	if step == 1 {
		mut sv := [2]i32{}
		if et_pair(mut sv) != 0 {
			return .close
		}
		mut fd := int(sv[0])
		pin := i32(stdatomic.load_i64(&c.pin))
		if pin > 0 && C.dup2(sv[0], pin) == pin {
			C.close(fd)
			fd = int(pin)
		}
		stdatomic.store_i64(&c.peer, i64(sv[1]))
		stdatomic.store_i64(&c.x, i64(fd))
		event_loop.watch_fd_persistent(fd, .readable, et_tretry_done, unsafe { nil })
		return .suspend
	}
	if step == 2 {
		return et_step_timer(mut event_loop)
	}
	if step == 3 {
		return et_step_twice(mut event_loop)
	}
	if step == 6 {
		// #257: the request goes on on a pooled connection that took the dead
		// client's number before this run (/tdial), and parks on it.
		event_loop.watch_fd_persistent(int(stdatomic.load_i64(&c.x)), .readable, et_tretry_done,
			unsafe { nil })
		return .suspend
	}
	if step == 7 {
		// #257, misuse: the continuation closes its client's number itself,
		// and a new fd (another worker's connection, here a socketpair end)
		// takes the number. The runtime must not close that fd. The number
		// is the runtime's hold here: it was free when the run started (A's
		// socket had just closed, and the check opens no fd meanwhile). On
		// main, which has no hold, it is still free and this close fails
		// with EBADF.
		n := event_loop.client_fd
		C.close(n)
		fd := et_pair_at(n)
		if fd >= 0 {
			stdatomic.store_i64(&c.xino, i64(et_fd_inode(fd)))
		}
		out << et_ok
		return .done
	}
	if step == 4 || step == 5 {
		// #257: a step that cannot be watched, after this reply was read: an
		// fd epoll refuses (step 4), or a failed fd (step 5).
		stdatomic.add_i64(&c.refused, 1)
		fd := if step == 4 { int(stdatomic.load_i64(&c.bad)) } else { -1 }
		event_loop.watch_fd_persistent(fd, .readable, et_tup_done, unsafe { nil })
		return .suspend
	}
	out << et_ok
	return .done
}

// et_step_timer is step 2 (#257): a backoff timer, request-owned (watch_fd).
// The kernel hands out the lowest free number, so on an idle server the timer
// takes the number its dead client just freed. Here the check's own fds are
// lower: the timer is moved to the lowest free number from the dead client's
// (event_loop.client_fd in a tombstone's run), which is that number itself
// when it is free. `pinned` records that it was. Never armed: it never fires.
fn et_step_timer(mut event_loop core.EventLoop) core.Step {
	mut c := unsafe { et_ch }
	mut fd := testkit.timer_fd(0, 0, true) // never armed
	dead := event_loop.client_fd
	if fd >= 0 && dead >= 0 && fd != dead {
		moved := C.fcntl(fd, C.F_DUPFD_CLOEXEC, dead)
		if moved >= 0 {
			C.close(fd)
			fd = moved
		}
	}
	if fd >= 0 && fd == dead {
		stdatomic.store_i64(&c.pinned, 1)
	}
	stdatomic.store_i64(&c.x, i64(fd))
	event_loop.watch_fd(fd, .readable, et_never_done, unsafe { nil })
	return .suspend
}

// et_pair_at opens a socketpair and puts its first end, kept in et_ch.x (its
// peer in et_ch.peer), on the lowest free number from n: n itself when it is
// free, which `pinned` records. Returns the end, or -1.
fn et_pair_at(n int) int {
	mut c := unsafe { et_ch }
	mut sv := [2]i32{}
	if et_pair(mut sv) != 0 {
		return -1
	}
	mut fd := int(sv[0])
	mut peer := int(sv[1])
	if peer == n {
		fd, peer = peer, fd
	}
	if n >= 0 && fd != n {
		moved := C.fcntl(fd, C.F_DUPFD_CLOEXEC, n)
		if moved >= 0 {
			C.close(fd)
			fd = moved
		}
	}
	if fd == n {
		stdatomic.store_i64(&c.pinned, 1)
	}
	stdatomic.store_i64(&c.peer, i64(peer))
	stdatomic.store_i64(&c.x, i64(fd))
	return fd
}

// et_never_done is the continuation of a watch that must never run.
fn et_never_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	stdatomic.add_i64(unsafe { &et_ch.spurious }, 1)
	out << et_spurious
	return .done
}

// et_step_twice is step 3 (#257): a retry on a fresh connection (x, peer)
// that watches the new end twice in the one run: for writing, then for
// reading with a payload of its own (2). The second watch replaces the first.
fn et_step_twice(mut event_loop core.EventLoop) core.Step {
	mut c := unsafe { et_ch }
	mut sv := [2]i32{}
	if et_pair(mut sv) != 0 {
		return .close
	}
	stdatomic.store_i64(&c.peer, i64(sv[1]))
	stdatomic.store_i64(&c.x, i64(sv[0]))
	event_loop.watch_fd_persistent(int(sv[0]), .writable, et_twice_done, voidptr(u64(1)))
	event_loop.watch_fd_persistent(int(sv[0]), .readable, et_twice_done, voidptr(u64(2)))
	return .suspend
}

// et_twice_done takes the fresh end's byte for step 3: a run with the second
// watch's payload counts in `retried`, any other in `spurious`.
fn et_twice_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut b := [1]u8{}
	if C.vanilla_read(ready_fd, &b[0], 1) != 1 {
		event_loop.watch_fd_persistent(ready_fd, .readable, et_twice_done, watch_payload)
		return .suspend
	}
	if u64(watch_payload) == 2 {
		stdatomic.add_i64(unsafe { &et_ch.retried }, 1)
	} else {
		stdatomic.add_i64(unsafe { &et_ch.spurious }, 1)
	}
	out << et_ok
	return .done
}

// et_txpark_done answers /txpark once the fresh end x carries a byte.
fn et_txpark_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut b := [1]u8{}
	if C.vanilla_read(ready_fd, &b[0], 1) != 1 {
		event_loop.watch_fd_persistent(ready_fd, .readable, et_txpark_done, watch_payload)
		return .suspend
	}
	out << et_ok
	return .done
}

// et_tstep_read is /tstep's first step: the reply byte, then a wait for the
// upstream to be writable, with the second step and a payload of its own.
fn et_tstep_read(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut b := [1]u8{}
	if C.vanilla_read(ready_fd, &b[0], 1) != 1 {
		event_loop.watch_fd_persistent(ready_fd, .readable, et_tstep_read, watch_payload)
		return .suspend
	}
	event_loop.watch_fd_persistent(ready_fd, .writable, et_tstep_write, voidptr(u64(7)))
	return .suspend
}

// et_tstep_write is /tstep's second step: it counts a run that got its own
// payload, and answers.
fn et_tstep_write(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if u64(watch_payload) == 7 {
		stdatomic.add_i64(unsafe { &et_ch.step2 }, 1)
	}
	out << et_ok
	return .done
}

// et_tretry_done takes the fresh connection's reply byte and answers.
fn et_tretry_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut b := [1]u8{}
	C.vanilla_read(ready_fd, &b[0], 1)
	stdatomic.add_i64(unsafe { &et_ch.retried }, 1)
	out << et_ok
	return .done
}

// et_stepw_step steps from the (writable) socketpair end to a 500 ms timer,
// keeping the end open: from then on nothing watches it.
fn et_stepw_step(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	event_loop.watch_fd(et_timerfd(500, 0), .readable, et_sock_done, watch_payload)
	return .suspend
}

// et_stepr_step steps from the readable end to a 200 ms timer without reading.
fn et_stepr_step(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	event_loop.watch_fd(et_timerfd(200, 0), .readable, et_stepr_done, watch_payload)
	return .suspend
}

// et_stepr_done answers `ok` if the request is still unread in the end it
// stepped away from and nothing was written back into it; `zombie` if the
// worker served that end as if it were a client connection.
fn et_stepr_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut tmp := [8]u8{}
	C.vanilla_read(ready_fd, &tmp[0], 8)
	C.close(ready_fd)
	pair := u64(u64(watch_payload))
	s := int(u32(pair & 0xffff_ffff))
	peer := int(u32(pair >> 32))
	unread := C.vanilla_recv(s, &tmp[0], 1, C.MSG_PEEK | C.MSG_DONTWAIT) == 1
	answered := C.vanilla_recv(peer, &tmp[0], 1, C.MSG_DONTWAIT) > 0
	C.close(s)
	C.close(peer)
	if unread && !answered {
		out << et_ok
	} else {
		out << et_zombie
	}
	return .done
}

// et_forever_tick appends one byte per tick and re-parks, forever. The timer
// is request-owned: the runtime closes it when the client goes away.
fn et_forever_tick(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut tmp := [8]u8{}
	C.vanilla_read(ready_fd, &tmp[0], 8)
	out << u8(`x`)
	event_loop.watch_fd(ready_fd, .readable, et_forever_tick, unsafe { nil })
	return .suspend
}

// et_sock_step runs once the socketpair end is writable (at once). It steps
// the request to a timer and keeps that end OPEN (the app may use it again).
// The end stays registered for EPOLLOUT with no watch behind it until
// et_sock_done closes it: it is not a new connection.
fn et_sock_step(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	event_loop.watch_fd(et_timerfd(100, 0), .readable, et_sock_done, watch_payload)
	return .suspend
}

// et_sock_done answers once the timer fires, then closes the timer and both
// socketpair ends (the request owns them).
fn et_sock_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut tmp := [8]u8{}
	C.vanilla_read(ready_fd, &tmp[0], 8)
	C.close(ready_fd)
	pair := u64(u64(watch_payload))
	C.close(int(u32(pair & 0xffff_ffff)))
	C.close(int(u32(pair >> 32)))
	out << et_ok
	return .done
}

// et_pool_done reads the upstream's reply and answers, keeping the pooled end
// open (and registered: the watch is level-triggered) for reuse. Then the
// upstream closes its end, as one that reaps idle connections would: from
// now on the pooled end reads EOF, with no watch behind it.
fn et_pool_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut tmp := [8]u8{}
	C.vanilla_read(ready_fd, &tmp[0], 8)
	pair := u64(u64(watch_payload))
	C.close(int(u32(pair >> 32)))
	mut pool := unsafe { et_pool }
	stdatomic.store_i64(&pool.inode, i64(et_fd_inode(ready_fd)))
	stdatomic.store_i64(&pool.fd, i64(ready_fd))
	out << et_ok
	return .done
}

// et_fd_inode is the inode of what fd refers to now (0 if it is closed).
fn et_fd_inode(fd int) u64 {
	$if windows {
		return C.vt_socket_id(fd)
	}
	st := os.stat('${et_fd_dir}/${fd}') or { return 0 }
	return st.inode
}

// et_self_done answers once the client socket is writable (at once).
fn et_self_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	out << et_ok
	return .done
}

fn et_delay_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut tmp := [8]u8{}
	C.vanilla_read(ready_fd, &tmp[0], 8)
	C.close(ready_fd)
	out << et_delayed
	return .done
}

// et_lost_rearm "re-parks" on an fd it just closed: the watch cannot be armed
// (epoll ADD fails), yet it returns .suspend. Nothing would ever resume the
// request, and it holds no deadline while suspended.
fn et_lost_rearm(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut tmp := [8]u8{}
	C.vanilla_read(ready_fd, &tmp[0], 8)
	C.close(ready_fd)
	event_loop.watch_fd(ready_fd, .readable, et_lost_rearm, unsafe { nil })
	return .suspend
}

// et_stream_tick appends one body piece per tick and re-parks (the SSE shape:
// append, .suspend ⇒ the runtime flushes, then re-parks) until the last piece.
// The tick count rides in watch_payload, so the stream allocates nothing.
fn et_stream_tick(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut tmp := [8]u8{}
	C.vanilla_read(ready_fd, &tmp[0], 8) // level-triggered: consume the expiration
	out << et_tick
	n := int(u64(watch_payload)) + 1
	if n >= et_ticks {
		C.close(ready_fd)
		return .done
	}
	event_loop.watch_fd(ready_fd, .readable, et_stream_tick, voidptr(u64(n)))
	return .suspend
}

// et_echo_conn is the taken-over protocol: echo every byte back.
fn et_echo_conn(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	out << buf
	return buf.len, core.Step.done
}

// et_line_conn echoes every complete line and leaves a partial one buffered,
// so a frame can span bursts.
fn et_line_conn(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	for i := buf.len - 1; i >= 0; i-- {
		if buf[i] == `\n` {
			out << buf[..i + 1]
			return i + 1, core.Step.done
		}
	}
	return 0, core.Step.done
}

fn et_concat(a []u8, b []u8) []u8 {
	mut out := []u8{cap: a.len + b.len}
	out << a
	out << b
	return out
}

fn et_never(acc []u8) bool {
	return false
}

// GcStorm forces a garbage collection every 20 ms until stopped. Each Boehm
// collection stops every thread with a signal, so each worker's blocking wait
// returns EINTR far more often than its sweep interval — the condition that
// once kept a quiet worker from ever sweeping (it retried a wait computed
// from a stale clock), so its silent connections were never reaped. (A no-op
// under -gc none.)
struct GcStorm {
mut:
	stop i64
}

fn gc_storm(mut s GcStorm) {
	for stdatomic.load_i64(&s.stop) == 0 {
		gc_collect()
		time.sleep(20 * time.millisecond)
	}
}

// check_reaped_under_gc_signals: a silent connection is still reaped when the
// worker's wait is interrupted (EINTR) every 20 ms — shorter than its 100 ms
// sweep interval (read_timeout_ms 400). then_eof: only the server can end it.
fn check_reaped_under_gc_signals(backend server.IOBackend) ! {
	mut storm := &GcStorm{}
	t := spawn gc_storm(mut storm)
	defer {
		stdatomic.store_i64(&storm.stop, 1)
		t.wait()
	}
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		workers:         1
		handler:         et_handler
		limits:          server.Limits{
			read_timeout_ms: 400
		}
	}, [et_silent])!
	assert out.conns[0].connect_err == '', out.conns[0].connect_err
	assert out.conns[0].eof, '${backend}: a silent connection must be reaped under EINTR storms'
}

// check_pipelined_expect_gets_its_100: A asks for 100-continue and gets it;
// A's body and the head of B (also Expect: 100-continue) then arrive in ONE
// write. A is answered, and B must be prompted with its own 100 — the 100
// already sent was A's, not B's.
fn check_pipelined_expect_gets_its_100(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		workers:         1
		handler:         et_handler
		limits:          server.Limits{
			read_timeout_ms: 5000
		}
	}, [
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  et_expect_head
					until: vtest.count('100 Continue', 1)
				},
				vtest.Round{
					send:  et_concat(et_expect_body, et_expect_head)
					until: vtest.count('100 Continue', 2)
				},
				vtest.Round{
					send: et_expect_body
					want: 2
				},
			]
		},
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert !c.unmet, '${backend}: the pipelined Expect request was not prompted with its own 100: ${c.raw.bytestr()}'
	assert c.frames.len >= 2
}

// check_streamed_expect_uploads_get_their_100: two streamed (> 1 MiB)
// Expect: 100-continue uploads on one keep-alive connection. Each must be
// prompted with its own 100 — the first upload's 100 must not suppress the
// second's (it never passes the pipelined-request path that resets it).
fn check_streamed_expect_uploads_get_their_100(backend server.IOBackend) ! {
	head := 'POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: ${et_upload_body_len}\r\nExpect: 100-continue\r\n\r\n'.bytes()
	body := []u8{len: et_upload_body_len, init: u8(0x61)}
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		workers:         1
		handler:         et_handler
	}, [
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  head
					until: vtest.count('100 Continue', 1)
				},
				vtest.Round{
					send:  body
					until: vtest.count('uploaded', 1)
				},
				vtest.Round{
					send:  head
					until: vtest.count('100 Continue', 2)
				},
				vtest.Round{
					send:  body
					until: vtest.count('uploaded', 2)
				},
			]
		},
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert !c.unmet, '${backend}: the second streamed Expect upload was not prompted with its own 100: ${c.raw#[..300].bytestr()}'
}

// check_takeover_not_idle_reaped: a taken-over connection keeps only its
// mid-frame read deadline — sitting quiet between messages for longer than
// the idle budget must not close it. The silent witness is reaped by its
// accept-time deadline, which is at least as long as the idle budget.
fn check_takeover_not_idle_reaped(backend server.IOBackend, limits server.Limits) ! {
	mut h := vtest.start(server.ServerConfig{
		workers:         1
		io_multiplexing: backend
		handler:         et_handler
		limits:          limits
	})!
	defer {
		h.stop()
	}
	up := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  et_upgrade_req
					until: vtest.count('101 Switching Protocols', 1)
				},
			]
		},
	])!
	assert !up.conns[0].unmet, '${backend}: upgrade not answered: ${up.conns[0].raw.bytestr()}'
	witness := h.fire([et_silent])!
	assert witness.conns[0].eof, '${backend}: the silent witness must be reaped'
	again := h.send(up.group, 'ping-after-idle'.bytes(), vtest.count('ping-after-idle', 1))!
	c := again.conns[0]
	assert !c.eof, '${backend}: a taken-over connection must not be idle-reaped'
	assert !c.unmet, '${backend}: echo after the quiet period missing: ${c.raw.bytestr()}'
}

// check_takeover_quiet_after_partial_frame: a taken-over connection holds a
// read deadline only while a frame is partly buffered. Once the frame
// completes, the connection may sit quiet for longer than that budget. The
// partial frame goes out first, then a plain request on a second connection
// is answered: with workers: 1 the worker has read the partial by then (its
// event was queued first), so the frame really spans two bursts.
fn check_takeover_quiet_after_partial_frame(backend server.IOBackend) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         et_handler
		workers:         1
		limits:          server.Limits{
			read_timeout_ms: 300
		}
	})!
	defer {
		h.stop()
	}
	up := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  et_lines_req
					until: vtest.count('101 Switching Protocols', 1)
				},
			]
		},
	])!
	assert !up.conns[0].unmet, '${backend}: upgrade not answered: ${up.conns[0].raw.bytestr()}'
	h.send(up.group, 'par'.bytes(), et_always)!
	barrier := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send: et_req
				},
			]
		},
	])!
	assert barrier.conns[0].frames.len == 1, '${backend}: barrier request not answered'
	line := h.send(up.group, 'tial\n'.bytes(), vtest.count('partial\n', 1))!
	assert !line.conns[0].eof && !line.conns[0].unmet, '${backend}: the split frame was not echoed: ${line.conns[0].raw.bytestr()}'
	// Server time passes: two silent witnesses, each reaped by its own 300 ms
	// accept-time deadline, so the partial frame's deadline has long passed.
	w1 := h.fire([et_silent])!
	assert w1.conns[0].eof, '${backend}: the silent witness must be reaped'
	w2 := h.fire([et_silent])!
	assert w2.conns[0].eof, '${backend}: the silent witness must be reaped'
	again := h.send(up.group, 'ping\n'.bytes(), vtest.count('ping\n', 1))!
	c := again.conns[0]
	assert !c.eof && !c.unmet, '${backend}: a taken-over connection was reaped on the deadline of a completed frame: ${c.raw.bytestr()}'
}

// check_parked_request_not_reaped: a request parked on a watch (a timerfd that
// fires after 3x the budgets) waits on its fd, not on the client: neither the
// accept-time deadline nor idle may reap it. Once the continuation answers,
// the connection is back at rest and the idle deadline must close it.
fn check_parked_request_not_reaped(backend server.IOBackend, limits server.Limits) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         et_handler
		limits:          limits
	})!
	defer {
		h.stop()
	}
	out := h.fire([
		vtest.Script{
			rounds:   [
				vtest.Round{
					send: et_delay_req
					want: 1
				},
			]
			then_eof: true
		},
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert !c.unmet, '${backend}: a parked request was reaped before its watch fired: ${c.raw.bytestr()}'
	assert c.frames.len == 1
	assert c.frames[0].bytestr().ends_with('delayed'), '${backend}: expected the continuation answer, got: ${c.raw.bytestr()}'
	assert c.eof, '${backend}: after the resumed response the idle deadline must close the connection'
	assert !c.raw.bytestr().contains('408'), '${backend}: idle close must be silent'
}

// check_lost_resume_closed: a continuation that returns .suspend without a
// live watch (watch_fd failed, or was never called) can never be resumed. The
// connection must be closed then — not left waiting forever with no deadline
// holding its max_connections slot. then_eof: only the server can end it.
fn check_lost_resume_closed(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         et_handler
		limits:          server.Limits{
			read_timeout_ms: 300
		}
	}, [
		vtest.Script{
			rounds:   [
				vtest.Round{
					send: et_lost_req
					want: 0
				},
			]
			then_eof: true
		},
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert c.eof, '${backend}: a suspend that cannot be resumed must close the connection'
	assert out.active_after == 0
}

// check_unwatched_suspend_closed: three pipelined requests, the middle one's
// handler returns .suspend without a watch. Nothing can resume it, so the
// connection is closed (the poll backend, which has no watch reactor, drops it
// too) — after the first request's answer is flushed, and without answering
// the third in the middle one's place: its client would take that answer for
// the middle one's. Also run on io_uring, which has the same drain.
fn check_unwatched_suspend_closed(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         et_handler
		limits:          server.Limits{
			read_timeout_ms: 300
		}
	}, [
		vtest.Script{
			rounds:   [
				vtest.Round{
					send: et_ok_nowatch_ok
					want: 1
				},
			]
			then_eof: true
		},
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert c.frames.len == 1, '${backend}: want only the first answer, got: ${c.raw.bytestr()}'
	assert c.frames[0] == et_ok, '${backend}: the first answer was not flushed: ${c.raw.bytestr()}'
	assert c.eof
	assert out.active_after == 0
}

// check_streaming_watch_not_idle_reaped: a continuation that streams (append,
// .suspend, flushed, re-parked) for several idle budgets is not at rest between
// pieces — the idle clock must not start at those flushes (they run BEFORE the
// runtime re-parks the connection). After the last piece it is at rest again.
fn check_streaming_watch_not_idle_reaped(backend server.IOBackend, limits server.Limits) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         et_handler
		limits:          limits
	})!
	defer {
		h.stop()
	}
	out := h.fire([
		vtest.Script{
			rounds:   [
				vtest.Round{
					send: et_stream_req
					want: 1
				},
			]
			then_eof: true
		},
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert !c.unmet, '${backend}: a streaming response was cut mid-stream: ${c.raw.bytestr()}'
	assert c.frames.len == 1
	assert c.frames[0].bytestr().ends_with('tick\n'.repeat(et_ticks)), '${backend}: stream incomplete: ${c.raw.bytestr()}'
	assert c.eof, '${backend}: after the stream completed the idle deadline must close the connection'
}

// check_expect_100_under_timeouts: Expect: 100-continue with read and idle
// armed. The client holds the body for longer than the idle budget after the
// interim 100 (the idle witness): the head is buffered, so the connection is
// mid-request — the read deadline governs, idle must not fire. Then the final
// 200, then idle closes the connection silently.
fn check_expect_100_under_timeouts(backend server.IOBackend) ! {
	mut h := vtest.start(server.ServerConfig{
		workers:         1
		io_multiplexing: backend
		handler:         et_handler
		limits:          server.Limits{
			read_timeout_ms: 5000
			idle_timeout_ms: 300
		}
	})!
	defer {
		h.stop()
	}
	exp := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send: et_expect_head
					want: 1
				},
			]
		},
	])!
	assert exp.conns[0].frames.len == 1
	assert exp.conns[0].frames[0].bytestr().starts_with('HTTP/1.1 100'), '${backend}: interim 100 missing'
	witness := h.fire([et_idle_witness])!
	assert witness.conns[0].eof, '${backend}: the idle witness must be reaped'
	fin := h.send(exp.group, et_expect_body, vtest.frames(2))!
	c := fin.conns[0]
	assert !c.eof && !c.unmet, '${backend}: a request held after 100-continue was reaped: ${c.raw.bytestr()}'
	assert c.frames.len == 2
	assert c.frames[1].bytestr().starts_with('HTTP/1.1 200')
	closed := h.wait(exp.group, et_never)!
	assert closed.conns[0].eof, '${backend}: idle must close the connection after the final response'
	assert !closed.conns[0].raw.bytestr().contains('408')
}

// check_streamed_upload_under_timeouts: a > 1 MiB body takes the drain path
// (head answered and held, body consumed unseen). The client stalls mid-body
// for longer than the idle budget (the idle witness): a draining connection
// is mid-request, so idle must not fire. Then a second full upload on the same
// connection proves the drain was exact and keep-alive survived.
fn check_streamed_upload_under_timeouts(backend server.IOBackend) ! {
	head := 'POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: ${et_upload_body_len}\r\n\r\n'.bytes()
	first_chunk := []u8{len: et_upload_chunk_len, init: u8(0x61)}
	rest := []u8{len: et_upload_body_len - et_upload_chunk_len, init: u8(0x61)}
	full_body := []u8{len: et_upload_body_len, init: u8(0x61)}
	mut h := vtest.start(server.ServerConfig{
		workers:         1
		io_multiplexing: backend
		handler:         et_handler
		limits:          server.Limits{
			max_request_bytes: 8 * 1024 * 1024
			read_timeout_ms:   5000
			idle_timeout_ms:   300
		}
	})!
	defer {
		h.stop()
	}
	up := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send: et_concat(head, first_chunk)
					want: 0
				},
			]
		},
	])!
	witness := h.fire([et_idle_witness])!
	assert witness.conns[0].eof, '${backend}: the idle witness must be reaped'
	one := h.send(up.group, rest, vtest.frames(1))!
	assert !one.conns[0].eof && !one.conns[0].unmet, '${backend}: an upload stalled mid-body was idle-reaped: ${one.conns[0].raw.bytestr()}'
	two := h.send(up.group, et_concat(head, full_body), vtest.frames(2))!
	c := two.conns[0]
	assert !c.eof && !c.unmet, '${backend}: keep-alive after a drained upload broke'
	assert c.frames.len == 2
	for f in c.frames {
		assert f.bytestr().ends_with('uploaded'), '${backend}: unexpected upload answer: ${f.bytestr()}'
	}
}

// check_connect_storm_served: many connections whose request is written right
// behind the connect, with an accept-time deadline armed. Some of them reach
// the worker as ONE event carrying the birth EPOLLOUT and the request's
// EPOLLIN; under EPOLLET the EPOLLIN half must be served in that same event,
// or the request is never reported again and the client waits forever.
fn check_connect_storm_served(backend server.IOBackend, limits server.Limits) ! {
	if !et_many_fds() {
		eprintln('[test] RLIMIT_NOFILE hard limit <= 2048: skipping the connect storm')
		return
	}
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         et_handler
		limits:          limits
	}, vtest.repeat(128, vtest.Script{
		rounds: [
			vtest.Round{
				send: et_req
				want: 1
			},
		]
	}))!
	for i, c in out.conns {
		assert c.connect_err == '', c.connect_err
		assert c.frames.len == 1, '${backend}: storm conn ${i} not served'
	}
}

// check_vanished_streams_released: many streams parked on their timers, and
// every client goes away at once (stop() closes them all, with ticks still
// unread, so most peers reset). In one batch a client's close and its timer's
// tick then arrive in either order, and the flush of a tick can be the first
// to see the peer gone. Every connection must be released exactly once. A
// stale event for an fd already closed in the batch (a client, or the timer
// its hangup tore down) must not release it again (active_conns drifts below
// zero) or build a zombie. Every stream's timer is closed with its connection
// too, including when a tick's flush is the first to see the peer gone (the
// re-armed watch is torn down there).
fn check_vanished_streams_released(backend server.IOBackend) ! {
	if !et_many_fds() {
		eprintln('[test] RLIMIT_NOFILE hard limit <= 2048: skipping the vanished streams')
		return
	}
	before := et_open_fds()
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         et_handler
		workers:         1
		limits:          server.Limits{
			read_timeout_ms: 60000 // accept-time births on; nothing expires here
			idle_timeout_ms: -1
		}
	}, vtest.repeat(128, vtest.Script{
		rounds: [
			vtest.Round{
				send:  et_forever_req
				until: vtest.count('xxx', 1)
			},
		]
	}))!
	for i, c in out.conns {
		assert c.connect_err == '', c.connect_err
		assert !c.unmet, '${backend}: stream ${i} did not start: ${c.raw.bytestr()}'
	}
	assert out.active_after == 0, '${backend}: active_conns drifted to ${out.active_after}'
	// Every stream's timer must be closed with its connection. drive() settles
	// the connection count; a timer closed on the tick that found its peer gone
	// may follow a moment later, so allow the same bounded settle. The stopped
	// server keeps 2 fds of its own; a leaked timer per vanished stream would
	// be one per stream (128).
	mut leaked := et_open_fds() - before
	for _ in 0 .. 500 {
		if leaked < 6 {
			break
		}
		time.sleep(time.millisecond)
		leaked = et_open_fds() - before
	}
	assert leaked < 6, '${backend}: ${leaked} fds leaked — a watch outlived its client'
}

fn et_open_fds() int {
	$if windows {
		return C.vt_open_sockets()
	}
	fds := os.ls(et_fd_dir) or { return 0 }
	return fds.len
}

fn et_always(acc []u8) bool {
	return true
}

// et_big_mismatch returns the first index where raw stops being a prefix of
// the /big response (head, then only fill bytes), or -1 if it is one.
@[direct_array_access]
fn et_big_mismatch(raw []u8) int {
	for i in 0 .. raw.len {
		want := if i < et_big_head.len { et_big_head[i] } else { et_big_fill }
		if i >= et_big_head.len + et_big_len || raw[i] != want {
			return i
		}
	}
	return -1
}

// check_pipelined_partial_fresh_deadline: a request that arrives behind a
// completed one gets its own read deadline from its first byte. It must not
// inherit the clock armed at accept (or for the request before it). `first`
// starts a request, `second` completes it and starts the next one, `third`
// completes that one. Budgets: read 1200 ms, idle 800 ms (sweep 200 ms). The
// idle witness takes 800 to ~1000 ms. `second` goes out before the first
// request's deadline (1200 ms from accept); `third` goes out well after that
// deadline, but within 1200 ms of `second`. workers: 1, so each witness shares
// the sweep with the connection under test.
fn check_pipelined_partial_fresh_deadline(backend server.IOBackend, first []u8, second []u8, third []u8) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         et_handler
		workers:         1
		limits:          server.Limits{
			read_timeout_ms: 1200
			idle_timeout_ms: 800
		}
	})!
	defer {
		h.stop()
	}
	conn := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send: first
					want: 0
				},
			]
		},
	])!
	w1 := h.fire([et_idle_witness])!
	assert w1.conns[0].eof, '${backend}: the idle witness must be reaped'
	one := h.send(conn.group, second, vtest.frames(1))!
	assert !one.conns[0].eof && !one.conns[0].unmet, '${backend}: the first request was not answered: ${one.conns[0].raw.bytestr()}'
	w2 := h.fire([et_idle_witness])!
	assert w2.conns[0].eof, '${backend}: the idle witness must be reaped'
	two := h.send(conn.group, third, vtest.frames(2))!
	c := two.conns[0]
	assert !c.eof && !c.unmet, "${backend}: the pipelined request was reaped on the previous request's clock: ${c.raw.bytestr()}"
	assert c.frames.len == 2
	assert c.frames[1].bytestr().starts_with('HTTP/1.1 200'), '${backend}: unexpected answer: ${c.frames[1].bytestr()}'
}

// check_no_408_inside_pending_response: a read deadline that expires while a
// response is still pending must close silently. The 408 must not be written
// into the middle of that response. /big (7 MiB) is parked part-sent because
// the client does not read. A streamed upload then stalls mid-body: its
// response is held until the body drains, and that hold also stops the
// writable drain of /big. The client then reads what was sent, so the socket
// has room when the upload's read deadline expires. The bytes received must be
// exactly a prefix of the /big response, and the connection must end.
fn check_no_408_inside_pending_response(backend server.IOBackend) ! {
	upload_head := 'POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: ${et_upload_body_len}\r\n\r\n'.bytes()
	// One full read buffer (8 KiB) starts the streamed drain. The send still
	// fits a fresh socket's send buffer, so it goes out in one call and the
	// client reads nothing yet.
	upload_start := et_concat(upload_head, []u8{len: 8192, init: u8(0x61)})
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         et_handler
		workers:         1
		limits:          server.Limits{
			read_timeout_ms: 1000
			idle_timeout_ms: 300
		}
	})!
	defer {
		h.stop()
	}
	big := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send: et_big_req
					want: 0
				},
			]
		},
	])!
	// Server time passes: /big is answered and parks part-sent. Its request is
	// complete and nothing is buffered, so no read or idle deadline is armed.
	w1 := h.fire([et_idle_witness])!
	assert w1.conns[0].eof, '${backend}: the idle witness must be reaped'
	// et_always: write the upload start and return without reading.
	h.send(big.group, upload_start, et_always)!
	// Server time passes again (300 to ~400 ms): the upload head has been read
	// and the drain has started. Its read deadline (1000 ms) is still ahead.
	w2 := h.fire([et_idle_witness])!
	assert w2.conns[0].eof, '${backend}: the idle witness must be reaped'
	out := h.wait(big.group, et_never)!
	c := out.conns[0]
	assert c.eof, '${backend}: the stalled upload must be reaped'
	assert c.raw.len > et_big_head.len, '${backend}: precondition: /big should be part-sent, got ${c.raw.len} bytes'
	assert c.raw.len < et_big_head.len + et_big_len, '${backend}: precondition: /big should still be pending, but all of it arrived'
	bad := et_big_mismatch(c.raw)
	assert bad < 0, '${backend}: bytes after offset ${bad} are not /big response bytes (408 inside it?): ${c.raw#[bad..bad + 120].bytestr()}'
}

// check_stalled_upload_408: a streamed upload that stalls mid-body until its
// read deadline passes gets a 408, then the close (plaintext epoll sends the
// 408 when part of a request arrived). The upload's own reply is held in
// write_buf until the body drains. The client has not seen it, so it must
// not suppress the 408: the 408 replaces it. But when a request pipelined
// ahead of the upload still has its reply held too, a 408 would be read as
// the answer to that request: the close is silent then.
fn check_stalled_upload_408(backend server.IOBackend) ! {
	upload := et_concat('POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: ${et_upload_body_len}\r\n\r\n'.bytes(),
		[]u8{len: et_upload_chunk_len, init: u8(0x61)})
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         et_handler
		limits:          server.Limits{
			read_timeout_ms: 500
		}
	}, [
		vtest.Script{
			rounds:   [
				vtest.Round{
					send: upload
					want: 0
				},
			]
			then_eof: true
		},
		vtest.Script{
			rounds:   [
				vtest.Round{
					send: et_concat(et_req, upload)
					want: 0
				},
			]
			then_eof: true
		},
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert c.eof, '${backend}: the stalled upload must be reaped'
	assert c.raw.bytestr().starts_with('HTTP/1.1 408'), '${backend}: a stalled upload must get its 408, got ${c.raw.len} bytes: ${c.raw.bytestr()}'
	assert !c.raw.bytestr().contains('uploaded'), '${backend}: the held reply went out for an incomplete upload'
	behind := out.conns[1]
	assert behind.connect_err == '', behind.connect_err
	assert behind.eof, '${backend}: the stalled upload must be reaped'
	assert behind.raw.len == 0, '${backend}: a 408 ahead of the reply owed to the pipelined GET: ${behind.raw.bytestr()}'
	assert out.active_after == 0
}

// check_stalled_upload_408_after_expect: an upload with Expect: 100-continue
// whose client sends the first body bytes in the same write as the head
// (RFC 9110 §10.1.1 lets it skip the wait), then stalls. The server queues the
// interim 100 in the burst that also starts the streamed drain, so the 100 is
// held with the upload's reply and never sent. It is that request's own
// output, not a response owed to an earlier request: the stall still gets its
// 408. When the client does wait for the 100, the 408 follows it.
fn check_stalled_upload_408_after_expect(backend server.IOBackend) ! {
	head := 'POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: ${et_upload_body_len}\r\nExpect: 100-continue\r\n\r\n'.bytes()
	chunk := []u8{len: et_upload_chunk_len, init: u8(0x61)}
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         et_handler
		limits:          server.Limits{
			read_timeout_ms: 500
		}
	}, [
		vtest.Script{
			rounds:   [
				vtest.Round{
					send: et_concat(head, chunk)
					want: 0
				},
			]
			then_eof: true
		},
		vtest.Script{
			rounds:   [
				vtest.Round{
					send: head
					want: 1
				},
				vtest.Round{
					send: chunk
					want: 0
				},
			]
			then_eof: true
		},
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert c.eof, '${backend}: the stalled upload must be reaped'
	assert c.raw.bytestr().starts_with('HTTP/1.1 408'), '${backend}: a stalled upload whose 100 Continue was never sent must get its 408, got ${c.raw.len} bytes: ${c.raw.bytestr()}'
	assert !c.raw.bytestr().contains('uploaded'), '${backend}: the held reply went out for an incomplete upload'
	waited := out.conns[1]
	assert waited.connect_err == '', waited.connect_err
	assert waited.eof, '${backend}: the stalled upload must be reaped'
	assert waited.raw.bytestr().starts_with('HTTP/1.1 100'), '${backend}: interim 100 missing: ${waited.raw.bytestr()}'
	assert waited.raw.bytestr().contains('\r\n\r\nHTTP/1.1 408'), '${backend}: no 408 after the 100 Continue: ${waited.raw.bytestr()}'
	assert !waited.raw.bytestr().contains('uploaded'), '${backend}: the held reply went out for an incomplete upload'
	assert out.active_after == 0
}

// check_stepped_away_watch_not_adopted: a continuation that steps from one fd
// to another keeps the first one open. That fd stays registered, and its
// level-triggered EPOLLOUT keeps coming back with no watch and no connection
// behind it. It must not be taken for a new connection's birth: adopted, its
// state expired and closed the app's fd, which also decremented active_conns
// for a connection that was never counted. Only a socket accepted on the
// listener is born. `uds` = '' listens on TCP; otherwise on that unix socket
// path, where the app's fd (a socketpair end) is AF_UNIX too, but unnamed.
fn check_stepped_away_watch_not_adopted(backend server.IOBackend, uds string) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing:  backend
		handler:          et_handler
		workers:          1
		unix_socket_path: uds
		limits:           server.Limits{
			read_timeout_ms: 300
		}
	}, [
		vtest.Script{
			rounds:   [
				vtest.Round{
					send: et_sock_req
					want: 1
				},
			]
			then_eof: true // idle-reaped; any adopted fd expired earlier
		},
		et_silent, // reaped by its accept-time deadline: births work here
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert c.frames.len == 1, '${backend} ${uds}: /sock not answered: ${c.raw.bytestr()}'
	assert c.eof
	assert out.conns[1].connect_err == '', out.conns[1].connect_err
	assert out.conns[1].eof, '${backend} ${uds}: the silent connection must be reaped'
	assert out.active_after == 0, '${backend} ${uds}: active_conns drifted to ${out.active_after}'
}

// check_pooled_fd_eof_no_spin: a pooled fd kept open after its watch finished
// stays registered, level-triggered. Once its upstream closes it, it reads
// EOF on every epoll_wait, with no watch and no connection behind it. The
// worker must not busy-loop on it (a report dropped on every wait never lets
// epoll_wait block), must not adopt it as a connection (its close would free
// a slot that was never counted) and must leave it open (the app owns it). The
// window is the silent witness, reaped by its accept-time deadline after at
// least 500 ms; the worker, blocked in epoll_wait, should use next to no CPU
// in it. `uds` = '' listens on TCP; otherwise on that unix socket path.
fn check_pooled_fd_eof_no_spin(backend server.IOBackend, uds string) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing:  backend
		handler:          et_handler
		workers:          1
		unix_socket_path: uds
		limits:           server.Limits{
			read_timeout_ms: 500
			idle_timeout_ms: -1 // the client connection stays at rest meanwhile
		}
	})!
	defer {
		h.stop()
	}
	pool := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send: et_pool_req
					want: 1
				},
			]
		},
	])!
	assert !pool.conns[0].unmet, '${backend} ${uds}: /pool not answered: ${pool.conns[0].raw.bytestr()}'
	witness, cpu_us := et_fire_cpu(mut h, [et_silent])!
	assert witness.conns[0].eof, '${backend} ${uds}: the silent witness must be reaped'
	assert cpu_us < 100_000, '${backend} ${uds}: the worker busy-looped on a pooled fd whose upstream closed: ${cpu_us} us of CPU in a window of at least 500 ms'
	again := h.send(pool.group, et_req, vtest.frames(2))!
	assert !again.conns[0].eof && !again.conns[0].unmet, '${backend} ${uds}: the client connection stopped serving: ${again.conns[0].raw.bytestr()}'
	assert again.active_after == 1, '${backend} ${uds}: active_conns drifted to ${again.active_after}'
	pooled := int(stdatomic.load_i64(&et_pool.fd))
	assert et_fd_inode(pooled) == u64(stdatomic.load_i64(&et_pool.inode)), '${backend} ${uds}: the pooled end was closed under the app'
	C.close(pooled)
}

// check_self_watch_keepalive: a request parks on its own client socket
// becoming writable (watch_fd(client_fd, .writable)), then answers. The
// connection must go on serving: its next request is read and answered, and
// it is then idle-reaped as usual. A watch that replaced the socket's
// EPOLLIN|EPOLLET registration with a one-shot EPOLLOUT would leave it
// reporting nothing once the watch fired.
fn check_self_watch_keepalive(backend server.IOBackend) ! {
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         et_handler
		limits:          server.Limits{
			idle_timeout_ms: 300
		}
	}, [
		vtest.Script{
			rounds:   [
				vtest.Round{
					send: et_self_req
					want: 1
				},
				vtest.Round{
					send: et_req
					want: 1
				},
			]
			then_eof: true // idle-reaped after the second answer
		},
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert c.frames.len == 2, '${backend}: the request after a self-watch was not answered: ${c.raw.bytestr()}'
	for f in c.frames {
		assert f == et_ok, '${backend}: unexpected answer: ${f.bytestr()}'
	}
	assert c.eof
	assert out.active_after == 0, '${backend}: active_conns drifted to ${out.active_after}'
}

// Accept-time births on, with nothing expiring during a check.
const et_births_on = server.Limits{
	read_timeout_ms: 60000
	idle_timeout_ms: -1
}

fn et_births(limits server.Limits) string {
	return if limits.read_timeout_ms > 0 || limits.idle_timeout_ms > 0 {
		'births on'
	} else {
		'births off'
	}
}

fn et_uds_server(path string, limits server.Limits) server.ServerConfig {
	return server.ServerConfig{
		io_multiplexing:  et_reactor()
		handler:          et_handler
		workers:          1
		unix_socket_path: path
		limits:           limits
	}
}

fn et_one(req []u8) vtest.Script {
	return vtest.Script{
		rounds: [
			vtest.Round{
				send: req
				want: 1
			},
		]
	}
}

// et_fire_cpu is h.fire, with the CPU time (us) the process used meanwhile. The
// collector is off for that long: one collection can take over 100 ms of it on
// Windows, which is not a worker that spins.
fn et_fire_cpu(mut h vtest.Harness, scripts []vtest.Script) !(vtest.Outcome, i64) {
	gc_disable()
	defer {
		gc_enable()
	}
	cpu0 := C.clock()
	o := h.fire(scripts)!
	return o, C.clock() - cpu0
}

// check_408_to_vanished_peer_no_sigpipe (#155): the sweep's 408 goes to a
// peer that left after epoll_wait collected the batch, so its hangup is only
// reported by the next one. Client A sends part of a request (it earns a 408);
// /block408 holds the worker past A's 500 ms deadline and parks on an fd that
// is already ready. The next pass (hot: epoll_wait(0), its clock now past the
// deadline) runs the continuation, which closes A; its sweep then writes the
// 408 to a closed AF_UNIX peer: EPIPE, and without MSG_NOSIGNAL a SIGPIPE,
// whose default action kills this test binary. The witness proves the sweep ran.
fn check_408_to_vanished_peer_no_sigpipe() ! {
	path := et_uds('408')
	et_ch_reset()
	mut c := unsafe { et_ch }
	mut h := vtest.start(et_uds_server(path, server.Limits{ read_timeout_ms: 500 }))!
	defer {
		h.stop()
	}
	stdatomic.store_i64(&c.a, i64(et_dial(path, 'GET / HTTP/1.1\r\nHo'.bytes())!))
	x := h.fire([et_one(et_block408_req)])!
	assert !x.conns[0].unmet && x.conns[0].frames.len == 1, '/block408 not answered: ${x.conns[0].raw.bytestr()}'
	witness := h.fire([et_silent])!
	assert witness.conns[0].eof, 'the silent witness must be reaped'
}

// check_pipelined_head_flush_failure (#155 H2): two clients pipelined on one
// mock upstream. The head's continuation streams its response head and
// suspends (its result is still in flight), and that flush finds client A
// gone. Its queue slot must become a tombstone that consumes A's result when
// it arrives; dropping it handed A's result (`1`) to the next client.
fn check_pipelined_head_flush_failure(limits server.Limits) ! {
	path := et_uds('pq')
	et_ch_reset()
	mut c := unsafe { et_ch }
	mut h := vtest.start(et_uds_server(path, limits))!
	defer {
		et_stop(mut h)
		et_ch_close(&c.up0)
		et_ch_close(&c.up1)
	}
	label := et_births(limits)
	stdatomic.store_i64(&c.a, i64(et_dial(path, et_pq_req)!))
	second := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send: et_pq_req
					want: 0 // parks behind A, answered at the end
				},
			]
		},
	])!
	feed := h.fire([et_one(et_req)])! // accepted before the orchestrated batch

	orch := h.fire([et_one(et_qorch_req)])!
	assert orch.conns[0].frames.len == 1, '${label}: /qorch not answered'
	fed := h.send(feed.group, et_qfeed_req, vtest.frames(2))!
	assert fed.conns[0].frames.len == 2, '${label}: /qfeed not answered'
	out := h.wait(second.group, vtest.frames(1))!
	r := out.conns[0]
	assert !r.unmet && r.frames.len == 1, '${label}: the second client was not answered: ${r.raw.bytestr()}'
	assert r.frames[0] == et_concat(et_pq_head, '2'.bytes()), "${label}: the second client got the first client's in-flight result: ${r.frames[0].bytestr()}"
	// A's hangup was still queued in the batch whose flush closed it: a stale
	// event, which must not release A again (the second client, the feed and
	// the orchestrator stay open).
	assert out.active_after == 3, '${label}: active_conns drifted to ${out.active_after}'
}

// check_stepped_away_watch (#155 H4): a continuation that steps from one fd
// to another, keeping the first open, leaves it registered, level-triggered,
// with no watch behind it — and with births off nothing else ever looks at it.
// /stepw leaves a writable end for 500 ms: it reports on every epoll_wait, so
// the worker spun. /stepr leaves a readable end with a request in it: the
// worker served it as a client connection — read the request, wrote the
// response back into it.
fn check_stepped_away_watch(limits server.Limits) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: et_reactor()
		handler:         et_handler
		workers:         1
		limits:          limits
	})!
	defer {
		h.stop()
	}
	label := et_births(limits)
	w, cpu_us := et_fire_cpu(mut h, [et_one(et_stepw_req)])!
	assert !w.conns[0].unmet && w.conns[0].frames.len == 1, '${label}: /stepw not answered: ${w.conns[0].raw.bytestr()}'
	assert cpu_us < 100_000, '${label}: the worker busy-looped on an end a continuation stepped away from: ${cpu_us} us of CPU in 500 ms'
	r := h.fire([et_one(et_stepr_req)])!
	assert !r.conns[0].unmet && r.conns[0].frames.len == 1, '${label}: /stepr not answered: ${r.conns[0].raw.bytestr()}'
	assert r.conns[0].frames[0] == et_ok, '${label}: the end a continuation stepped away from was served as a connection'
	assert r.active_after == 2, '${label}: active_conns drifted to ${r.active_after}'
}

// check_stale_event_after_close (#155 H5): an event for an fd the worker
// closed earlier in the same batch describes a registration that is gone. It
// must be dropped, births on or off. /hupfirst closes client A (parked on x)
// and then makes x readable: A's hangup tears x down, and x's stale event
// built a zombie on the closed number, whose close released a slot that was
// never taken. /readyfirst makes x readable first: its continuation closes
// A, and A's stale hangup released A a second time. Either way active_conns
// fell below the two connections open (the orchestrator's and the barrier's).
fn check_stale_event_after_close(limits server.Limits, orch []u8) ! {
	path := et_uds('h5')
	et_ch_reset()
	mut c := unsafe { et_ch }
	mut h := vtest.start(et_uds_server(path, limits))!
	defer {
		et_stop(mut h)
		et_ch_close(&c.peer)
	}
	label := '${et_births(limits)} ${orch.bytestr().all_before(' HTTP')}'
	stdatomic.store_i64(&c.a, i64(et_dial(path, et_park_req)!))
	barrier := h.fire([et_one(et_req)])! // accepted before the orchestrated batch
	o := h.fire([et_one(orch)])!
	assert o.conns[0].frames.len == 1, '${label}: orchestrator not answered'
	after := h.send(barrier.group, et_req, vtest.frames(2))!
	assert after.conns[0].frames.len == 2, '${label}: barrier not answered'
	assert after.active_after == 2, '${label}: active_conns is ${after.active_after} with 2 connections open: a stale event released a closed connection again'
}

// check_stale_event_not_routed_to_new_watch (#155 H6): in one batch, client
// A's hangup tears down its watch fd x, client B's request then parks on a
// fresh timer that takes x's number, and x's stale readiness follows. It must
// not reach B's continuation, which would run with nothing ready (or block,
// on a blocking fd): B answers `ok` only once its timer expires.
fn check_stale_event_not_routed_to_new_watch(limits server.Limits) ! {
	path := et_uds('h6')
	et_ch_reset()
	mut c := unsafe { et_ch }
	mut h := vtest.start(et_uds_server(path, limits))!
	defer {
		et_stop(mut h)
		et_ch_close(&c.peer)
		et_ch_close(&c.b)
	}
	label := et_births(limits)
	stdatomic.store_i64(&c.a, i64(et_dial(path, et_park_req)!))
	stdatomic.store_i64(&c.b, i64(et_dial(path, []u8{})!))
	o := h.fire([et_one(et_h6orch_req)])!
	assert o.conns[0].frames.len == 1, '${label}: orchestrator not answered'
	resp := et_read_response(int(stdatomic.load_i64(&c.b)))
	assert stdatomic.load_i64(&c.pinned) == 1, "${label}: precondition: /h6new's timer did not take the torn-down number"
	assert stdatomic.load_i64(&c.spurious) == 0, '${label}: a stale event for a torn-down fd ran the continuation of the new watch on its number'
	assert resp == et_ok, '${label}: /h6new answered ${resp.bytestr()}'
}

// et_await_parks makes barrier round trips until `want` requests have parked
// (et_ch.tparked), for at most et_park_wait, and returns the frames the
// barrier has seen (it had seen `n`). A request on a connection opened just
// before is not always served before a barrier request sent after it on an
// open connection: the worker sees the new connection only once the accept
// thread has handed it over, and the open one's request can come first.
// How many round trips that takes depends on when the accept thread next
// runs, so the bound is a time, not a count: under load 8 round trips went
// by before it did. The first few are back to back; then one per millisecond.
fn et_await_parks(mut h vtest.Harness, barrier vtest.Group, n int, want i64) !int {
	mut seen := n
	waited := time.new_stopwatch()
	for stdatomic.load_i64(unsafe { &et_ch.tparked }) < want && waited.elapsed() < et_park_wait {
		if seen - n >= 8 {
			time.sleep(time.millisecond)
		}
		seen++
		h.send(barrier, et_req, vtest.frames(seen))!
	}
	return seen
}

// check_tombstone_steps_to_new_fd (#231): client A parks on a pooled upstream
// (watch_fd_persistent) and hangs up; when the upstream answers, A's tombstone
// runs the continuation, which retries on a fresh persistent fd. Numbered past
// the watch table (`pin` 4000 > conn_table_min), that fd panicked the server:
// index out of range. Numbered inside it, its watch was never recorded (its
// continuation never ran), and the tombstone stayed at the upstream's head with
// its old continuation, so it ate the next live client's reply: that client
// was never answered. `pin` 0 leaves the fresh end at its natural number. On
// io_uring a parked client's hangup is only seen when its request resumes, so
// A is not tombstoned there and the step runs on the live path: the check
// holds on both backends, but only epoll exercises the dead-mode step (the
// io_uring twin, drain_pipelined_iou, got the same fix).
fn check_tombstone_steps_to_new_fd(backend server.IOBackend, limits server.Limits, pin int) ! {
	path := et_uds('t231')
	et_ch_reset()
	mut c := unsafe { et_ch }
	stdatomic.store_i64(&c.pin, pin)
	stdatomic.store_i64(&c.step, 1)
	mut h := vtest.start(server.ServerConfig{
		...et_uds_server(path, limits)
		io_multiplexing: backend
	})!
	defer {
		et_stop(mut h)
		et_ch_close(&c.up0)
		et_ch_close(&c.up1)
		et_ch_close(&c.x)
		et_ch_close(&c.peer)
	}
	label := '${backend} ${et_births(limits)}, fresh fd ${if pin > 0 {
		'pinned to ${pin}'
	} else {
		'unpinned'
	}}'
	stdatomic.store_i64(&c.a, i64(et_dial(path, et_tpark_req)!))
	// Served after A's /tpark (one worker), and accepted before the orchestrated
	// batch: each round trip below is also a barrier for the events before it.
	barrier := h.fire([et_one(et_req)])!
	assert stdatomic.load_i64(&c.tparked) == 1, '${label}: precondition: A did not park'
	o := h.fire([et_one(et_torch_req)])! // A hangs up, then the upstream answers
	assert o.conns[0].frames.len == 1, '${label}: /torch not answered'
	mut seen := h.send(barrier.group, et_req, vtest.frames(2))!
	fresh := stdatomic.load_i64(&c.x)
	assert fresh >= 0, "${label}: A's tombstone did not run the continuation"
	if pin > 0 {
		assert fresh == pin, '${label}: precondition: the fresh end is ${fresh}, not ${pin} (ulimit -n?)'
	}
	// The fresh fd answers: its continuation must run, once, in dead mode.
	seen = h.send(barrier.group, et_tretry_req, vtest.frames(3))!
	seen = h.send(barrier.group, et_req, vtest.frames(4))!
	assert stdatomic.load_i64(&c.retried) == 1, "${label}: the fresh fd's continuation ran ${stdatomic.load_i64(&c.retried)} times"
	// A live client parks on the upstream, which answers it: the reply is its own.
	stdatomic.store_i64(&c.step, 0)
	live := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send: et_tpark_req
					want: 0 // answered once /tfire feeds the upstream
				},
			]
		},
	])!
	seen = h.send(barrier.group, et_req, vtest.frames(5))!
	n := et_await_parks(mut h, barrier.group, 5, 2)! + 1
	assert stdatomic.load_i64(&c.tparked) == 2, '${label}: precondition: the live client did not park'
	seen = h.send(barrier.group, et_tfire_req, vtest.frames(n))!
	assert seen.conns[0].frames.len == n, '${label}: /tfire not answered'
	out := h.wait(live.group, vtest.frames(1))!
	r := out.conns[0]
	assert !r.unmet && r.frames.len == 1 && r.frames[0] == et_ok, "${label}: the live client was not answered (A's tombstone took its reply): ${r.raw.bytestr()}"
	// The barrier, the orchestrator and the live client stay open; A is gone.
	// (io_uring counts active connections only under max_connections.)
	if et_is_reactor(backend) {
		assert out.active_after == 3, '${label}: active_conns drifted to ${out.active_after}'
	}
}

// check_pipelined_head_steps_to_new_fd (#231, live): two clients pipelined on
// the mock upstream; the first reply's continuation steps to a fresh fd (a
// retry, a backoff timer) instead of finishing. Its slot stayed at the head of
// the upstream's queue with its old continuation: the second reply ran it, the
// first client got an answer meant for the second, and the second client was
// never answered.
fn check_pipelined_head_steps_to_new_fd(limits server.Limits) ! {
	path := et_uds('t231p')
	et_ch_reset()
	mut c := unsafe { et_ch }
	stdatomic.store_i64(&c.step, 1)
	mut h := vtest.start(et_uds_server(path, limits))!
	defer {
		et_stop(mut h)
		et_ch_close(&c.up0)
		et_ch_close(&c.up1)
		et_ch_close(&c.x)
		et_ch_close(&c.peer)
	}
	label := et_births(limits)
	parked := vtest.Script{
		rounds: [
			vtest.Round{
				send: et_tpark_req
				want: 0 // answered later, by the check
			},
		]
	}
	first := h.fire([parked])!
	barrier := h.fire([et_one(et_req)])!
	second := h.fire([parked])!
	mut seen := h.send(barrier.group, et_req, vtest.frames(2))!
	mut n := et_await_parks(mut h, barrier.group, 2, 2)!
	assert stdatomic.load_i64(&c.tparked) == 2, '${label}: precondition: both clients did not park'
	// The first reply: its continuation steps to a fresh fd.
	n++
	seen = h.send(barrier.group, et_tfire_req, vtest.frames(n))!
	n++
	seen = h.send(barrier.group, et_req, vtest.frames(n))!
	assert stdatomic.load_i64(&c.x) >= 0, "${label}: the first client's continuation did not step"
	// The second reply is the second client's.
	stdatomic.store_i64(&c.step, 0)
	n++
	seen = h.send(barrier.group, et_tfire_req, vtest.frames(n))!
	r2 := h.wait(second.group, vtest.frames(1))!
	assert !r2.conns[0].unmet && r2.conns[0].frames.len == 1, "${label}: the second client was not answered (the first one's stale slot took its reply): ${r2.conns[0].raw.bytestr()}"
	// The fresh fd answers the first client, once.
	n++
	seen = h.send(barrier.group, et_tretry_req, vtest.frames(n))!
	r1 := h.wait(first.group, vtest.frames(1))!
	assert !r1.conns[0].unmet && r1.conns[0].frames.len == 1 && r1.conns[0].frames[0] == et_ok, '${label}: the first client: ${r1.conns[0].raw.bytestr()}'
	assert stdatomic.load_i64(&c.retried) == 1, "${label}: the fresh fd's continuation ran ${stdatomic.load_i64(&c.retried)} times"
	assert seen.conns[0].frames.len == n
}

// check_tombstone_multi_step_same_fd (#231): a tombstone's continuation that
// re-arms the fd it drains for its next step, with another interest
// (writable), continuation and payload. The re-arm kept the tombstone's first
// continuation and armed the fd for reading only, so the next step never ran:
// a pooled exchange left half done.
fn check_tombstone_multi_step_same_fd(limits server.Limits) ! {
	path := et_uds('t231s')
	et_ch_reset()
	mut c := unsafe { et_ch }
	mut h := vtest.start(et_uds_server(path, limits))!
	defer {
		et_stop(mut h)
		et_ch_close(&c.up0)
		et_ch_close(&c.up1)
	}
	label := et_births(limits)
	stdatomic.store_i64(&c.a, i64(et_dial(path, et_tstep_req)!))
	barrier := h.fire([et_one(et_req)])!
	assert stdatomic.load_i64(&c.tparked) == 1, '${label}: precondition: A did not park'
	o := h.fire([et_one(et_torch_req)])! // A hangs up, then the upstream answers
	assert o.conns[0].frames.len == 1, '${label}: /torch not answered'
	mut seen := h.send(barrier.group, et_req, vtest.frames(2))!
	// The second step runs one batch after the first, which may have shared a
	// batch with that barrier: more round trips (a batch each) let it run.
	mut n := 2
	for n < 6 && stdatomic.load_i64(&c.step2) == 0 {
		n++
		seen = h.send(barrier.group, et_req, vtest.frames(n))!
	}
	assert seen.conns[0].frames.len == n
	assert stdatomic.load_i64(&c.step2) == 1, "${label}: the tombstone's second step ran ${stdatomic.load_i64(&c.step2)} times with its own payload"
}

// et_open_timerfds counts the timerfds open in this process (/proc/self/fd).
// Only the checks make timers: the server makes none, and the harness's
// sockets, which come and go, are not counted.
fn et_open_timerfds() int {
	mut n := 0
	for name in os.ls('/proc/self/fd') or { return -1 } {
		if (os.readlink('/proc/self/fd/${name}') or { '' }) == 'anon_inode:[timerfd]' {
			n++
		}
	}
	return n
}

// et_strand_a makes client A's request a tombstone on the mock upstream, and
// has its continuation (et_tup_done, in the `step` mode set) run once, in dead
// mode, on the upstream's reply. It returns the barrier: a connection served
// and kept open, whose round trips order the events, and the frames it has
// seen. On epoll A parks (/tpark) and hangs up, and /torch makes the upstream
// readable in the batch that sees the hangup (#231's choreography). io_uring
// notices a hangup only when the parked request resumes, so there A rejects
// its own park (/trej), which tombstones it too, and /tfire feeds the
// upstream once the server has closed A. The barrier is opened first there:
// opened after, it could take A's number.
fn et_strand_a(backend server.IOBackend, path string, mut h vtest.Harness, label string) !(vtest.Group, int) {
	mut c := unsafe { et_ch }
	if et_is_reactor(backend) {
		stdatomic.store_i64(&c.a, i64(et_dial(path, et_tpark_req)!))
		barrier := h.fire([et_one(et_req)])!
		assert stdatomic.load_i64(&c.tparked) == 1, '${label}: precondition: A did not park'
		o := h.fire([et_one(et_torch_req)])! // A hangs up, then the upstream answers
		assert o.conns[0].frames.len == 1, '${label}: /torch not answered'
		seen := h.send(barrier.group, et_req, vtest.frames(2))!
		assert seen.conns[0].frames.len == 2
		return barrier.group, 2
	}
	barrier := h.fire([et_one(et_req)])!
	stdatomic.store_i64(&c.a, i64(et_dial(path, et_trej_req)!))
	refused := et_read_response(int(stdatomic.load_i64(&c.a)))
	assert refused.len == 0, '${label}: /trej answered: ${refused.bytestr()}'
	et_ch_close(&c.a)
	assert stdatomic.load_i64(&c.tparked) == 1, '${label}: precondition: A did not park'
	mut seen := h.send(barrier.group, et_tfire_req, vtest.frames(2))! // the upstream answers
	seen = h.send(barrier.group, et_req, vtest.frames(3))!
	assert seen.conns[0].frames.len == 3
	return barrier.group, 3
}

fn et_tombstone_server(backend server.IOBackend, path string, limits server.Limits) server.ServerConfig {
	return server.ServerConfig{
		...et_uds_server(path, limits)
		io_multiplexing: backend
	}
}

// check_tombstone_timer_step_no_leak (#257): a tombstone's continuation steps
// to a backoff timer it has just created (request-owned: watch_fd), which the
// runtime closes once the continuation returns, its client being gone. The
// kernel hands the timer the lowest free number, on an idle server the one
// the dead client just freed, and the runtime never closes that number,
// which a self-watch can name while another worker's new connection holds
// it: the timer leaked, one fd per occurrence. The run now holds that number,
// so the timer gets another one (et_step_timer finds the number taken:
// `pinned` stays 0), which is closed.
fn check_tombstone_timer_step_no_leak(backend server.IOBackend, limits server.Limits) ! {
	path := et_uds('t257l')
	et_ch_reset()
	mut c := unsafe { et_ch }
	stdatomic.store_i64(&c.step, 2)
	mut h := vtest.start(et_tombstone_server(backend, path, limits))!
	defer {
		et_stop(mut h)
		et_ch_close(&c.up0)
		et_ch_close(&c.up1)
	}
	label := '${backend} ${et_births(limits)}'
	timers := et_open_timerfds()
	et_strand_a(backend, path, mut h, label)!
	timer := stdatomic.load_i64(&c.x)
	assert timer >= 0, "${label}: A's tombstone did not run the continuation"
	left := et_open_timerfds() - timers
	assert left <= 0, "${label}: ${left} timer(s) leaked: the tombstone stepped to timer fd ${timer} (the dead client's number: ${stdatomic.load_i64(&c.pinned) == 1}), and nothing closed it"
	assert stdatomic.load_i64(&c.spurious) == 0, "${label}: the timer's continuation ran"
}

// check_tombstone_repeat_step_one_slot (#257): a tombstone's continuation
// watches its fresh connection twice in one run, for writing, then for
// reading with payload 2. Each watch queued a dead slot on that end: the
// first one took the end's reply with the first watch's payload, and the
// second stayed queued, to take the next reply there, whoever parks on it
// next. A repeat now updates the run's slot in place, as a live re-arm does.
fn check_tombstone_repeat_step_one_slot(backend server.IOBackend, limits server.Limits) ! {
	path := et_uds('t257d')
	et_ch_reset()
	mut c := unsafe { et_ch }
	stdatomic.store_i64(&c.step, 3)
	mut h := vtest.start(et_tombstone_server(backend, path, limits))!
	defer {
		et_stop(mut h)
		et_ch_close(&c.up0)
		et_ch_close(&c.up1)
		et_ch_close(&c.x)
		et_ch_close(&c.peer)
	}
	label := '${backend} ${et_births(limits)}'
	barrier, mut n := et_strand_a(backend, path, mut h, label)!
	assert stdatomic.load_i64(&c.x) >= 0, "${label}: A's tombstone did not run the continuation"
	// The fresh end answers the tombstone: one run, with the second payload.
	n++
	mut seen := h.send(barrier, et_tretry_req, vtest.frames(n))!
	n++
	seen = h.send(barrier, et_req, vtest.frames(n))!
	assert stdatomic.load_i64(&c.spurious) == 0, "${label}: the first watch queued a dead slot of its own, which took the fresh end's reply"
	assert stdatomic.load_i64(&c.retried) == 1, "${label}: the tombstone ran ${stdatomic.load_i64(&c.retried)} times with the second watch's payload"
	// A live client parks on the fresh end, which answers it: the reply is its own.
	live := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send: et_txpark_req
					want: 0 // answered once /tretry feeds the fresh end
				},
			]
		},
	])!
	n++
	seen = h.send(barrier, et_req, vtest.frames(n))!
	n = et_await_parks(mut h, barrier, n, 2)!
	assert stdatomic.load_i64(&c.tparked) == 2, '${label}: precondition: the live client did not park'
	n++
	seen = h.send(barrier, et_tretry_req, vtest.frames(n))!
	n++
	seen = h.send(barrier, et_req, vtest.frames(n))!
	assert stdatomic.load_i64(&c.retried) == 1 && stdatomic.load_i64(&c.spurious) == 0, "${label}: a second dead slot took the live client's reply"
	out := h.wait(live.group, vtest.frames(1))!
	r := out.conns[0]
	assert !r.unmet && r.frames.len == 1 && r.frames[0] == et_ok, '${label}: the live client on the fresh end: ${r.raw.bytestr()}'
	assert seen.conns[0].frames.len == n
}

// check_tombstone_refused_step_pops (#257): a tombstone's continuation reads
// its reply, then steps to a persistent fd that cannot be watched: step 4 an
// fd epoll refuses (/dev/null, EPERM; io_uring polls it as always ready, so
// epoll only), step 5 a failed fd (-1). The step armed nothing, and the
// tombstone, whose reply was consumed, stayed at the head of the upstream
// with its old continuation: it took the next live client's reply, and that
// client was never answered.
fn check_tombstone_refused_step_pops(backend server.IOBackend, limits server.Limits, step int) ! {
	path := et_uds('t257r')
	et_ch_reset()
	mut c := unsafe { et_ch }
	stdatomic.store_i64(&c.step, step)
	mut null := os.open(os.path_devnull)!
	stdatomic.store_i64(&c.bad, i64(null.fd))
	mut h := vtest.start(et_tombstone_server(backend, path, limits))!
	defer {
		et_stop(mut h)
		et_ch_close(&c.up0)
		et_ch_close(&c.up1)
		null.close()
	}
	label := '${backend} ${et_births(limits)}, ${if step == 4 {
		'an fd epoll refuses'
	} else {
		'a failed fd'
	}}'
	barrier, mut n := et_strand_a(backend, path, mut h, label)!
	assert stdatomic.load_i64(&c.refused) == 1, "${label}: precondition: A's tombstone did not run the continuation"
	// A live client parks on the upstream, which answers it: the reply is its own.
	live := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send: et_pq_req
					want: 0 // answered once /tfire feeds the upstream
				},
			]
		},
	])!
	n++
	mut seen := h.send(barrier, et_req, vtest.frames(n))!
	n = et_await_parks(mut h, barrier, n, 2)!
	assert stdatomic.load_i64(&c.tparked) == 2, '${label}: precondition: the live client did not park'
	n++
	seen = h.send(barrier, et_tfire_req, vtest.frames(n))!
	n++
	seen = h.send(barrier, et_req, vtest.frames(n))!
	assert stdatomic.load_i64(&c.refused) == 1, "${label}: A's tombstone stayed at the upstream's head after its refused step, and took the live client's reply"
	out := h.wait(live.group, vtest.frames(1))!
	r := out.conns[0]
	assert !r.unmet && r.frames.len == 1 && r.frames[0] == et_concat(et_pq_head, 'y'.bytes()), '${label}: the live client: ${r.raw.bytestr()}'
	assert seen.conns[0].frames.len == n
}

// check_tombstone_steps_to_pooled_fd_on_its_number (#257): client A dies
// parked on the mock upstream, and before the upstream answers, a live request
// makes the worker open a pooled connection (/tdial) that takes A's number.
// A's tombstone then reads its reply and goes on on that connection, parking
// on it persistently. The step must count: the run cannot hold the number
// (the pooled fd has it), so the watch is a pooled step like any other.
// Refused as a watch on the client's own number, it popped the tombstone with
// the connection's reply still due, and that reply went to whoever parked
// there next.
fn check_tombstone_steps_to_pooled_fd_on_its_number(backend server.IOBackend, limits server.Limits) ! {
	path := et_uds('t257n')
	et_ch_reset()
	mut c := unsafe { et_ch }
	stdatomic.store_i64(&c.step, 6)
	mut h := vtest.start(et_tombstone_server(backend, path, limits))!
	defer {
		et_stop(mut h)
		et_ch_close(&c.up0)
		et_ch_close(&c.up1)
		et_ch_close(&c.x)
		et_ch_close(&c.peer)
	}
	label := '${backend} ${et_births(limits)}'
	mut barrier := vtest.Group([]int{})
	mut n := 0
	if et_is_reactor(backend) {
		stdatomic.store_i64(&c.a, i64(et_dial(path, et_tpark_req)!))
		b := h.fire([et_one(et_req)])!
		barrier = b.group
		n = 1
		assert stdatomic.load_i64(&c.tparked) == 1, '${label}: precondition: A did not park'
		n++
		h.send(barrier, et_tclose_req, vtest.frames(n))! // A hangs up
	} else {
		// io_uring: A rejects its own park (see et_strand_a).
		b := h.fire([et_one(et_req)])!
		barrier = b.group
		n = 1
		stdatomic.store_i64(&c.a, i64(et_dial(path, et_trej_req)!))
		refused := et_read_response(int(stdatomic.load_i64(&c.a)))
		assert refused.len == 0, '${label}: /trej answered: ${refused.bytestr()}'
		et_ch_close(&c.a)
		assert stdatomic.load_i64(&c.tparked) == 1, '${label}: precondition: A did not park'
	}
	n++
	mut seen := h.send(barrier, et_req, vtest.frames(n))!
	// The pool dials, and the connection takes A's number.
	n++
	seen = h.send(barrier, et_tdial_req, vtest.frames(n))!
	assert stdatomic.load_i64(&c.pinned) == 1, "${label}: precondition: the pooled connection did not take A's number"
	// The upstream answers A's tombstone, which goes on on that connection.
	n++
	seen = h.send(barrier, et_tfire_req, vtest.frames(n))!
	n++
	seen = h.send(barrier, et_req, vtest.frames(n))!
	n++
	seen = h.send(barrier, et_tretry_req, vtest.frames(n))!
	n++
	seen = h.send(barrier, et_req, vtest.frames(n))!
	assert stdatomic.load_i64(&c.retried) == 1, "${label}: the tombstone's step to the pooled connection on its number ran ${stdatomic.load_i64(&c.retried)} times"
	// A live client parks on that connection, which answers it: the reply is its own.
	live := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send: et_txpark_req
					want: 0 // answered once /tretry feeds the connection
				},
			]
		},
	])!
	n++
	seen = h.send(barrier, et_req, vtest.frames(n))!
	n = et_await_parks(mut h, barrier, n, 2)!
	assert stdatomic.load_i64(&c.tparked) == 2, '${label}: precondition: the live client did not park'
	n++
	seen = h.send(barrier, et_tretry_req, vtest.frames(n))!
	out := h.wait(live.group, vtest.frames(1))!
	r := out.conns[0]
	assert !r.unmet && r.frames.len == 1 && r.frames[0] == et_ok, '${label}: the live client on the pooled connection: ${r.raw.bytestr()}'
	assert stdatomic.load_i64(&c.retried) == 1, "${label}: a dead slot took the live client's reply"
	assert seen.conns[0].frames.len == n
}

// et_kcmp_available reports whether kcmp(2) works here. A seccomp filter
// (Docker's default profile) or a kernel without CONFIG_CHECKPOINT_RESTORE
// refuses it, and the runtime then closes a tombstone's hold unchecked.
fn et_kcmp_available() bool {
	mut sv := [2]i32{}
	if C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) != 0 {
		return false
	}
	d := C.fcntl(int(sv[0]), C.F_DUPFD_CLOEXEC, 0)
	mut same := -1
	$if linux {
		pid := C.getpid()
		same = unsafe { C.syscall(C.SYS_kcmp, pid, pid, 0, int(sv[0]), d) } // 0 = KCMP_FILE
	}
	C.close(d)
	C.close(int(sv[0]))
	C.close(int(sv[1]))
	return d >= 0 && same == 0
}

// check_tombstone_hold_released_once (#257): a tombstone's continuation that
// closes its client's number itself (misuse: the runtime owns that socket)
// closes the runtime's hold on that number, and a new fd can take it, here a
// socketpair end standing in for another worker's connection. Closing the
// hold again once the run returned closed that fd.
fn check_tombstone_hold_released_once(backend server.IOBackend, limits server.Limits) ! {
	if !et_kcmp_available() {
		eprintln('[test] kcmp(2) unavailable (a seccomp filter?): the runtime closes the hold unchecked there; skipping')
		return
	}
	path := et_uds('t257c')
	et_ch_reset()
	mut c := unsafe { et_ch }
	stdatomic.store_i64(&c.step, 7)
	mut h := vtest.start(et_tombstone_server(backend, path, limits))!
	defer {
		et_stop(mut h)
		et_ch_close(&c.up0)
		et_ch_close(&c.up1)
		et_ch_close(&c.x)
		et_ch_close(&c.peer)
	}
	label := '${backend} ${et_births(limits)}'
	et_strand_a(backend, path, mut h, label)!
	x := stdatomic.load_i64(&c.x)
	assert x >= 0, "${label}: A's tombstone did not run the continuation"
	assert stdatomic.load_i64(&c.pinned) == 1, "${label}: precondition: the new fd did not take A's number"
	assert et_fd_inode(int(x)) == u64(stdatomic.load_i64(&c.xino)), "${label}: the runtime closed fd ${x}, which took A's number after the continuation closed it"
}

// check_pooled_fd_eof_births_off: check_pooled_fd_eof_no_spin with births off
// (the default Limits), where no birth guard looks at an fd with no state.
// The pooled end reading EOF was taken for a client hanging up: the worker
// closed the app's fd under it and released a slot that was never taken. The
// window is a /delay request (900 ms), with the worker blocked in epoll_wait.
fn check_pooled_fd_eof_births_off(uds string) ! {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing:  et_reactor()
		handler:          et_handler
		workers:          1
		unix_socket_path: uds
	})!
	defer {
		h.stop()
	}
	pool := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send: et_pool_req
					want: 1
				},
			]
		},
	])!
	assert !pool.conns[0].unmet, '${uds}: /pool not answered: ${pool.conns[0].raw.bytestr()}'
	window, cpu_us := et_fire_cpu(mut h, [et_one(et_delay_req)])!
	assert window.conns[0].frames.len == 1, '${uds}: /delay not answered'
	assert cpu_us < 100_000, '${uds}: the worker busy-looped on a pooled fd whose upstream closed: ${cpu_us} us of CPU in 900 ms'
	again := h.send(pool.group, et_req, vtest.frames(2))!
	assert !again.conns[0].eof && !again.conns[0].unmet, '${uds}: the client connection stopped serving: ${again.conns[0].raw.bytestr()}'
	assert again.active_after == 2, '${uds}: active_conns drifted to ${again.active_after}'
	pooled := int(stdatomic.load_i64(&et_pool.fd))
	assert et_fd_inode(pooled) == u64(stdatomic.load_i64(&et_pool.inode)), '${uds}: the pooled end was closed under the app'
	C.close(pooled)
}

fn test_epoll_408_to_vanished_peer_no_sigpipe() ! {
	$if linux {
		check_408_to_vanished_peer_no_sigpipe()!
	}
}

fn test_epoll_pipelined_head_flush_failure() ! {
	$if linux {
		check_pipelined_head_flush_failure(et_births_on)!
		check_pipelined_head_flush_failure(server.Limits{})!
	}
}

fn test_epoll_stepped_away_watch() ! {
	$if linux {
		check_stepped_away_watch(server.Limits{})!
		check_stepped_away_watch(et_births_on)!
	}
}

fn test_epoll_stale_event_after_close() ! {
	$if linux {
		for limits in [server.Limits{}, et_births_on] {
			check_stale_event_after_close(limits, et_hupfirst_req)!
			check_stale_event_after_close(limits, et_readyfirst_req)!
		}
	}
}

fn test_epoll_stale_event_not_routed_to_new_watch() ! {
	$if linux {
		check_stale_event_not_routed_to_new_watch(server.Limits{})!
		check_stale_event_not_routed_to_new_watch(et_births_on)!
	}
}

fn test_epoll_tombstone_steps_to_new_fd() ! {
	$if linux {
		for limits in [server.Limits{}, et_births_on] {
			et_pinned_tombstone_step(.epoll, limits)!
			check_tombstone_steps_to_new_fd(.epoll, limits, 0)!
		}
	}
}

fn test_epoll_pipelined_head_steps_to_new_fd() ! {
	$if linux {
		check_pipelined_head_steps_to_new_fd(server.Limits{})!
		check_pipelined_head_steps_to_new_fd(et_births_on)!
	}
}

fn test_epoll_tombstone_multi_step_same_fd() ! {
	$if linux {
		check_tombstone_multi_step_same_fd(server.Limits{})!
		check_tombstone_multi_step_same_fd(et_births_on)!
	}
}

fn test_epoll_tombstone_timer_step_no_leak() ! {
	$if linux {
		check_tombstone_timer_step_no_leak(.epoll, server.Limits{})!
		check_tombstone_timer_step_no_leak(.epoll, et_births_on)!
	}
}

fn test_epoll_tombstone_repeat_step_one_slot() ! {
	$if linux {
		check_tombstone_repeat_step_one_slot(.epoll, server.Limits{})!
		check_tombstone_repeat_step_one_slot(.epoll, et_births_on)!
	}
}

fn test_epoll_tombstone_refused_step_pops() ! {
	$if linux {
		for limits in [server.Limits{}, et_births_on] {
			check_tombstone_refused_step_pops(.epoll, limits, 4)!
			check_tombstone_refused_step_pops(.epoll, limits, 5)!
		}
	}
}

fn test_epoll_tombstone_steps_to_pooled_fd_on_its_number() ! {
	$if linux {
		check_tombstone_steps_to_pooled_fd_on_its_number(.epoll, server.Limits{})!
		check_tombstone_steps_to_pooled_fd_on_its_number(.epoll, et_births_on)!
	}
}

fn test_epoll_tombstone_hold_released_once() ! {
	$if linux {
		check_tombstone_hold_released_once(.epoll, server.Limits{})!
		check_tombstone_hold_released_once(.epoll, et_births_on)!
	}
}

// The #257 checks on io_uring, where a rejected park makes the tombstone.
fn test_iouring_tombstone_step_gaps() ! {
	$if linux {
		if !server.iou_backend_available() {
			eprintln('[test] io_uring_setup blocked (sandboxed runner); skipping')
			return
		}
		check_tombstone_timer_step_no_leak(.io_uring, server.Limits{})!
		check_tombstone_repeat_step_one_slot(.io_uring, server.Limits{})!
		check_tombstone_refused_step_pops(.io_uring, server.Limits{}, 5)!
		check_tombstone_steps_to_pooled_fd_on_its_number(.io_uring, server.Limits{})!
		check_tombstone_hold_released_once(.io_uring, server.Limits{})!
	}
}

fn test_iouring_tombstone_steps_to_new_fd() ! {
	$if linux {
		if !server.iou_backend_available() {
			eprintln('[test] io_uring_setup blocked (sandboxed runner); skipping')
			return
		}
		et_pinned_tombstone_step(.io_uring, server.Limits{})!
		check_tombstone_steps_to_new_fd(.io_uring, server.Limits{}, 0)!
	}
}

fn test_epoll_pooled_fd_eof_births_off() ! {
	$if linux {
		check_pooled_fd_eof_births_off('')!
		check_pooled_fd_eof_births_off(et_uds('pool_off'))!
	}
}

fn test_epoll_takeover_not_idle_reaped() ! {
	$if linux {
		check_takeover_not_idle_reaped(.epoll, server.Limits{
			read_timeout_ms: 300
		})!
		check_takeover_not_idle_reaped(.epoll, server.Limits{
			idle_timeout_ms: 300
		})!
	}
}

fn test_epoll_takeover_quiet_after_partial_frame() ! {
	$if linux {
		check_takeover_quiet_after_partial_frame(.epoll)!
	}
}

fn test_epoll_parked_request_not_reaped() ! {
	$if linux {
		check_parked_request_not_reaped(.epoll, server.Limits{
			read_timeout_ms: 300
		})!
		check_parked_request_not_reaped(.epoll, server.Limits{
			idle_timeout_ms: 300
		})!
	}
}

fn test_epoll_streaming_watch_not_idle_reaped() ! {
	$if linux {
		check_streaming_watch_not_idle_reaped(.epoll, server.Limits{
			read_timeout_ms: 300
		})!
	}
}

fn test_epoll_lost_resume_closed() ! {
	$if linux {
		check_lost_resume_closed(.epoll)!
	}
}

fn test_epoll_unwatched_suspend_closed() ! {
	$if linux {
		check_unwatched_suspend_closed(.epoll)!
	}
}

fn test_iouring_unwatched_suspend_closed() ! {
	$if linux {
		if !server.iou_backend_available() {
			eprintln('[test] io_uring_setup blocked (sandboxed runner); skipping')
			return
		}
		check_unwatched_suspend_closed(.io_uring)!
	}
}

fn test_epoll_reaped_under_gc_signals() ! {
	$if linux {
		check_reaped_under_gc_signals(.epoll)!
	}
}

fn test_epoll_pipelined_partial_fresh_deadline() ! {
	$if linux {
		// A partial head, completed together with the next request's partial.
		check_pipelined_partial_fresh_deadline(.epoll, 'GET / HTTP/1.1\r\nHost: x\r\n'.bytes(),
			'\r\nGET / HTTP/1.1\r\nHo'.bytes(), 'st: x\r\n\r\n'.bytes())!
		// A streamed upload, whose body completes together with the next
		// request's partial.
		head := 'POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: ${et_upload_body_len}\r\n\r\n'.bytes()
		chunk := []u8{len: et_upload_chunk_len, init: u8(0x61)}
		rest := []u8{len: et_upload_body_len - et_upload_chunk_len, init: u8(0x61)}
		check_pipelined_partial_fresh_deadline(.epoll, et_concat(head, chunk), et_concat(rest,
			'GET / HTTP/1.1\r\nHo'.bytes()), 'st: x\r\n\r\n'.bytes())!
	}
}

fn test_epoll_no_408_inside_pending_response() ! {
	$if linux {
		check_no_408_inside_pending_response(.epoll)!
	}
}

fn test_epoll_stalled_upload_408() ! {
	$if linux {
		check_stalled_upload_408(.epoll)!
	}
}

fn test_epoll_stalled_upload_408_after_expect() ! {
	$if linux {
		check_stalled_upload_408_after_expect(.epoll)!
	}
}

fn test_epoll_stepped_away_watch_not_adopted() ! {
	$if linux {
		check_stepped_away_watch_not_adopted(.epoll, '')!
		check_stepped_away_watch_not_adopted(.epoll, os.join_path(os.temp_dir(),
			'vanilla_et_sock_${os.getpid()}.sock'))!
	}
}

fn test_epoll_pooled_fd_eof_no_spin() ! {
	$if linux {
		check_pooled_fd_eof_no_spin(.epoll, '')!
		check_pooled_fd_eof_no_spin(.epoll, os.join_path(os.temp_dir(), 'vanilla_et_pool_${os.getpid()}.sock'))!
	}
}

fn test_epoll_self_watch_keepalive() ! {
	$if linux {
		check_self_watch_keepalive(.epoll)!
	}
}

fn test_epoll_expect_100_under_timeouts() ! {
	$if linux {
		check_expect_100_under_timeouts(.epoll)!
	}
}

fn test_epoll_pipelined_expect_gets_its_100() ! {
	$if linux {
		check_pipelined_expect_gets_its_100(.epoll)!
	}
}

fn test_epoll_streamed_expect_uploads_get_their_100() ! {
	$if linux {
		check_streamed_expect_uploads_get_their_100(.epoll)!
	}
}

fn test_epoll_streamed_upload_under_timeouts() ! {
	$if linux {
		check_streamed_upload_under_timeouts(.epoll)!
	}
}

fn test_epoll_connect_storm_served() ! {
	$if linux {
		check_connect_storm_served(.epoll, server.Limits{
			read_timeout_ms: 2000
		})!
		check_connect_storm_served(.epoll, server.Limits{
			idle_timeout_ms: 2000
		})!
	}
}

fn test_epoll_vanished_streams_released() ! {
	$if linux {
		check_vanished_streams_released(.epoll)!
	}
}

// --- poll (-d vanilla_poll): the checks that need no watch reactor ----------

fn test_poll_pipelined_partial_fresh_deadline() ! {
	$if linux {
		$if vanilla_poll ? {
			check_pipelined_partial_fresh_deadline(.poll, 'GET / HTTP/1.1\r\nHost: x\r\n'.bytes(),
				'\r\nGET / HTTP/1.1\r\nHo'.bytes(), 'st: x\r\n\r\n'.bytes())!
			head := 'POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: ${et_upload_body_len}\r\n\r\n'.bytes()
			chunk := []u8{len: et_upload_chunk_len, init: u8(0x61)}
			rest := []u8{len: et_upload_body_len - et_upload_chunk_len, init: u8(0x61)}
			check_pipelined_partial_fresh_deadline(.poll, et_concat(head, chunk), et_concat(rest,
				'GET / HTTP/1.1\r\nHo'.bytes()), 'st: x\r\n\r\n'.bytes())!
		}
	}
}

fn test_poll_no_408_inside_pending_response() ! {
	$if linux {
		$if vanilla_poll ? {
			check_no_408_inside_pending_response(.poll)!
		}
	}
}

fn test_poll_stalled_upload_408() ! {
	$if linux {
		$if vanilla_poll ? {
			check_stalled_upload_408(.poll)!
		}
	}
}

fn test_poll_expect_100_under_timeouts() ! {
	$if linux {
		$if vanilla_poll ? {
			check_expect_100_under_timeouts(.poll)!
		}
	}
}

fn test_poll_pipelined_expect_gets_its_100() ! {
	$if linux {
		$if vanilla_poll ? {
			check_pipelined_expect_gets_its_100(.poll)!
		}
	}
}

fn test_poll_streamed_expect_uploads_get_their_100() ! {
	$if linux {
		$if vanilla_poll ? {
			check_streamed_expect_uploads_get_their_100(.poll)!
		}
	}
}

fn test_poll_unwatched_suspend_closed() ! {
	$if linux {
		$if vanilla_poll ? {
			check_unwatched_suspend_closed(.poll)!
		}
	}
}

fn test_poll_streamed_upload_under_timeouts() ! {
	$if linux {
		$if vanilla_poll ? {
			check_streamed_upload_under_timeouts(.poll)!
		}
	}
}

fn test_poll_connect_storm_served() ! {
	$if linux {
		$if vanilla_poll ? {
			check_connect_storm_served(.poll, server.Limits{
				read_timeout_ms: 2000
			})!
			check_connect_storm_served(.poll, server.Limits{
				idle_timeout_ms: 2000
			})!
		}
	}
}

fn test_poll_reaped_under_gc_signals() ! {
	$if linux {
		$if vanilla_poll ? {
			check_reaped_under_gc_signals(.poll)!
		}
	}
}

// check_poll_stalled_expect_upload_408: the stalled-upload 408 when the head
// also asks for 100-continue and comes in one write with body bytes. The first
// read fills the read buffer, so the interim 100 is queued and the drain
// starts in the same burst, before any flush. That unsent 100 belongs to the
// upload itself, not to an earlier request: the 408 replaces it along with the
// held reply. With a GET pipelined ahead, its reply is owed first: silent.
fn check_poll_stalled_expect_upload_408(backend server.IOBackend) ! {
	upload := et_concat('POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: ${et_upload_body_len}\r\nExpect: 100-continue\r\n\r\n'.bytes(),
		[]u8{len: et_upload_chunk_len, init: u8(0x61)})
	out := vtest.drive(server.ServerConfig{
		io_multiplexing: backend
		handler:         et_handler
		limits:          server.Limits{
			read_timeout_ms: 500
		}
	}, [
		vtest.Script{
			rounds:   [
				vtest.Round{
					send: upload
					want: 0
				},
			]
			then_eof: true
		},
		vtest.Script{
			rounds:   [
				vtest.Round{
					send: et_concat(et_req, upload)
					want: 0
				},
			]
			then_eof: true
		},
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert c.eof, '${backend}: the stalled upload must be reaped'
	assert c.raw.bytestr().starts_with('HTTP/1.1 408'), '${backend}: a stalled Expect: 100-continue upload must get its 408, got ${c.raw.len} bytes: ${c.raw.bytestr()}'
	assert !c.raw.bytestr().contains('uploaded'), '${backend}: the held reply went out for an incomplete upload'
	behind := out.conns[1]
	assert behind.connect_err == '', behind.connect_err
	assert behind.eof, '${backend}: the stalled upload must be reaped'
	assert behind.raw.len == 0, '${backend}: a 408 ahead of the reply owed to the pipelined GET: ${behind.raw.bytestr()}'
	assert out.active_after == 0
}

fn test_poll_stalled_expect_upload_408() ! {
	$if linux {
		$if vanilla_poll ? {
			check_poll_stalled_expect_upload_408(.poll)!
		}
	}
}

// --- kqueue (macOS) -----------------------------------------------------------
// On macOS `IOBackend` has the single member `kqueue` (= 0), so the casts keep
// this file compiling on every OS. The two takeover checks run with clang
// (takeover is inert under tcc, #173). Not here:
//   - tombstone_timer_step_no_leak, tombstone_hold_released_once: they are
//     about the dead client's number, which a tombstone's run is given on
//     epoll (event_loop.client_fd) and not on kqueue (-1 there), and they
//     count timerfds in /proc and compare files with kcmp(2);
//   - tombstone_refused_step_pops, step 4: /dev/null is an fd epoll refuses
//     (EPERM); kqueue watches it.

fn test_kqueue_takeover_not_idle_reaped() ! {
	$if macos && !tinyc {
		kq := unsafe { server.IOBackend(0) }
		check_takeover_not_idle_reaped(kq, server.Limits{
			read_timeout_ms: 300
		})!
		check_takeover_not_idle_reaped(kq, server.Limits{
			idle_timeout_ms: 300
		})!
	}
}

fn test_kqueue_takeover_quiet_after_partial_frame() ! {
	$if macos && !tinyc {
		check_takeover_quiet_after_partial_frame(unsafe { server.IOBackend(0) })!
	}
}

fn test_kqueue_reaped_under_gc_signals() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_reaped_under_gc_signals(kq)!
	}
}

fn test_kqueue_pipelined_expect_gets_its_100() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_pipelined_expect_gets_its_100(kq)!
	}
}

fn test_kqueue_streamed_expect_uploads_get_their_100() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_streamed_expect_uploads_get_their_100(kq)!
	}
}

fn test_kqueue_unwatched_suspend_closed() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_unwatched_suspend_closed(kq)!
	}
}

fn test_kqueue_expect_100_under_timeouts() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_expect_100_under_timeouts(kq)!
	}
}

fn test_kqueue_streamed_upload_under_timeouts() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_streamed_upload_under_timeouts(kq)!
	}
}

fn test_kqueue_connect_storm_served() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_connect_storm_served(kq, server.Limits{
			read_timeout_ms: 2000
		})!
		check_connect_storm_served(kq, server.Limits{
			idle_timeout_ms: 2000
		})!
	}
}

fn test_kqueue_pipelined_partial_fresh_deadline() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_pipelined_partial_fresh_deadline(kq, 'GET / HTTP/1.1\r\nHost: x\r\n'.bytes(),
			'\r\nGET / HTTP/1.1\r\nHo'.bytes(), 'st: x\r\n\r\n'.bytes())!
		head := 'POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: ${et_upload_body_len}\r\n\r\n'.bytes()
		chunk := []u8{len: et_upload_chunk_len, init: u8(0x61)}
		rest := []u8{len: et_upload_body_len - et_upload_chunk_len, init: u8(0x61)}
		check_pipelined_partial_fresh_deadline(kq, et_concat(head, chunk), et_concat(rest,
			'GET / HTTP/1.1\r\nHo'.bytes()), 'st: x\r\n\r\n'.bytes())!
	}
}

fn test_kqueue_no_408_inside_pending_response() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_no_408_inside_pending_response(kq)!
	}
}

fn test_kqueue_stalled_upload_408() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_stalled_upload_408(kq)!
	}
}

fn test_kqueue_stalled_upload_408_after_expect() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_stalled_upload_408_after_expect(kq)!
	}
}

fn test_kqueue_self_watch_keepalive() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_self_watch_keepalive(kq)!
	}
}

fn test_kqueue_parked_request_not_reaped() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_parked_request_not_reaped(kq, server.Limits{
			read_timeout_ms: 300
		})!
		check_parked_request_not_reaped(kq, server.Limits{
			idle_timeout_ms: 300
		})!
	}
}

fn test_kqueue_streaming_watch_not_idle_reaped() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_streaming_watch_not_idle_reaped(kq, server.Limits{
			read_timeout_ms: 300
		})!
	}
}

fn test_kqueue_lost_resume_closed() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_lost_resume_closed(kq)!
	}
}

fn test_kqueue_vanished_streams_released() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_vanished_streams_released(kq)!
	}
}

fn test_kqueue_stepped_away_watch_not_adopted() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_stepped_away_watch_not_adopted(kq, '')!
		check_stepped_away_watch_not_adopted(kq, et_uds('sock'))!
	}
}

fn test_kqueue_pooled_fd_eof_no_spin() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_pooled_fd_eof_no_spin(kq, '')!
		check_pooled_fd_eof_no_spin(kq, et_uds('pool'))!
	}
}

fn test_kqueue_pooled_fd_eof_births_off() ! {
	$if macos {
		check_pooled_fd_eof_births_off('')!
		check_pooled_fd_eof_births_off(et_uds('pool_off'))!
	}
}

fn test_kqueue_stepped_away_watch() ! {
	$if macos {
		check_stepped_away_watch(server.Limits{})!
		check_stepped_away_watch(et_births_on)!
	}
}

fn test_kqueue_408_to_vanished_peer_no_sigpipe() ! {
	$if macos {
		check_408_to_vanished_peer_no_sigpipe()!
	}
}

fn test_kqueue_stale_event_after_close() ! {
	$if macos {
		for limits in [server.Limits{}, et_births_on] {
			check_stale_event_after_close(limits, et_hupfirst_req)!
			check_stale_event_after_close(limits, et_readyfirst_req)!
		}
	}
}

fn test_kqueue_stale_event_not_routed_to_new_watch() ! {
	$if macos {
		check_stale_event_not_routed_to_new_watch(server.Limits{})!
		check_stale_event_not_routed_to_new_watch(et_births_on)!
	}
}

fn test_kqueue_tombstone_steps_to_new_fd() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		for limits in [server.Limits{}, et_births_on] {
			et_pinned_tombstone_step(kq, limits)!
			check_tombstone_steps_to_new_fd(kq, limits, 0)!
		}
	}
}

fn test_kqueue_tombstone_multi_step_same_fd() ! {
	$if macos {
		check_tombstone_multi_step_same_fd(server.Limits{})!
		check_tombstone_multi_step_same_fd(et_births_on)!
	}
}

fn test_kqueue_tombstone_repeat_step_one_slot() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_tombstone_repeat_step_one_slot(kq, server.Limits{})!
		check_tombstone_repeat_step_one_slot(kq, et_births_on)!
	}
}

fn test_kqueue_tombstone_refused_step_pops() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_tombstone_refused_step_pops(kq, server.Limits{}, 5)!
		check_tombstone_refused_step_pops(kq, et_births_on, 5)!
	}
}

fn test_kqueue_tombstone_steps_to_pooled_fd_on_its_number() ! {
	$if macos {
		kq := unsafe { server.IOBackend(0) }
		check_tombstone_steps_to_pooled_fd_on_its_number(kq, server.Limits{})!
		check_tombstone_steps_to_pooled_fd_on_its_number(kq, et_births_on)!
	}
}

fn test_kqueue_pipelined_head_flush_failure() ! {
	$if macos {
		check_pipelined_head_flush_failure(et_births_on)!
		check_pipelined_head_flush_failure(server.Limits{})!
	}
}

fn test_kqueue_pipelined_head_steps_to_new_fd() ! {
	$if macos {
		check_pipelined_head_steps_to_new_fd(server.Limits{})!
		check_pipelined_head_steps_to_new_fd(et_births_on)!
	}
}

// --- iocp (Windows) ----------------------------------------------------------
// Not here: the two that are not run on kqueue for what a tombstone's run is
// told of its dead client (see above), and that is the same on this worker.

fn test_iocp_takeover_not_idle_reaped() ! {
	$if windows && !tinyc {
		check_takeover_not_idle_reaped(.iocp, server.Limits{
			read_timeout_ms: 300
		})!
		check_takeover_not_idle_reaped(.iocp, server.Limits{
			idle_timeout_ms: 300
		})!
	}
}

fn test_iocp_takeover_quiet_after_partial_frame() ! {
	$if windows && !tinyc {
		check_takeover_quiet_after_partial_frame(.iocp)!
	}
}

fn test_iocp_reaped_under_gc_signals() ! {
	$if windows {
		check_reaped_under_gc_signals(.iocp)!
	}
}

fn test_iocp_pipelined_expect_gets_its_100() ! {
	$if windows {
		check_pipelined_expect_gets_its_100(.iocp)!
	}
}

fn test_iocp_streamed_expect_uploads_get_their_100() ! {
	$if windows {
		check_streamed_expect_uploads_get_their_100(.iocp)!
	}
}

fn test_iocp_unwatched_suspend_closed() ! {
	$if windows {
		check_unwatched_suspend_closed(.iocp)!
	}
}

fn test_iocp_expect_100_under_timeouts() ! {
	$if windows {
		check_expect_100_under_timeouts(.iocp)!
	}
}

fn test_iocp_streamed_upload_under_timeouts() ! {
	$if windows {
		check_streamed_upload_under_timeouts(.iocp)!
	}
}

fn test_iocp_connect_storm_served() ! {
	$if windows {
		check_connect_storm_served(.iocp, server.Limits{
			read_timeout_ms: 2000
		})!
		check_connect_storm_served(.iocp, server.Limits{
			idle_timeout_ms: 2000
		})!
	}
}

fn test_iocp_pipelined_partial_fresh_deadline() ! {
	$if windows {
		check_pipelined_partial_fresh_deadline(.iocp, 'GET / HTTP/1.1\r\nHost: x\r\n'.bytes(),
			'\r\nGET / HTTP/1.1\r\nHo'.bytes(), 'st: x\r\n\r\n'.bytes())!
		head := 'POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: ${et_upload_body_len}\r\n\r\n'.bytes()
		chunk := []u8{len: et_upload_chunk_len, init: u8(0x61)}
		rest := []u8{len: et_upload_body_len - et_upload_chunk_len, init: u8(0x61)}
		check_pipelined_partial_fresh_deadline(.iocp, et_concat(head, chunk), et_concat(rest,
			'GET / HTTP/1.1\r\nHo'.bytes()), 'st: x\r\n\r\n'.bytes())!
	}
}

fn test_iocp_no_408_inside_pending_response() ! {
	$if windows {
		check_no_408_inside_pending_response(.iocp)!
	}
}

fn test_iocp_stalled_upload_408() ! {
	$if windows {
		check_stalled_upload_408(.iocp)!
	}
}

fn test_iocp_stalled_upload_408_after_expect() ! {
	$if windows {
		check_stalled_upload_408_after_expect(.iocp)!
	}
}

fn test_iocp_self_watch_keepalive() ! {
	$if windows {
		check_self_watch_keepalive(.iocp)!
	}
}

fn test_iocp_parked_request_not_reaped() ! {
	$if windows {
		check_parked_request_not_reaped(.iocp, server.Limits{
			read_timeout_ms: 300
		})!
		check_parked_request_not_reaped(.iocp, server.Limits{
			idle_timeout_ms: 300
		})!
	}
}

fn test_iocp_streaming_watch_not_idle_reaped() ! {
	$if windows {
		check_streaming_watch_not_idle_reaped(.iocp, server.Limits{
			read_timeout_ms: 300
		})!
	}
}

fn test_iocp_lost_resume_closed() ! {
	$if windows {
		check_lost_resume_closed(.iocp)!
	}
}

fn test_iocp_vanished_streams_released() ! {
	$if windows {
		check_vanished_streams_released(.iocp)!
	}
}

fn test_iocp_stepped_away_watch_not_adopted() ! {
	$if windows {
		check_stepped_away_watch_not_adopted(.iocp, '')!
		check_stepped_away_watch_not_adopted(.iocp, et_uds('sock'))!
	}
}

fn test_iocp_pooled_fd_eof_no_spin() ! {
	$if windows {
		check_pooled_fd_eof_no_spin(.iocp, '')!
		check_pooled_fd_eof_no_spin(.iocp, et_uds('pool'))!
	}
}

fn test_iocp_pooled_fd_eof_births_off() ! {
	$if windows {
		check_pooled_fd_eof_births_off('')!
		check_pooled_fd_eof_births_off(et_uds('pool_off'))!
	}
}

fn test_iocp_stepped_away_watch() ! {
	$if windows {
		check_stepped_away_watch(server.Limits{})!
		check_stepped_away_watch(et_births_on)!
	}
}

fn test_iocp_408_to_vanished_peer_no_sigpipe() ! {
	$if windows {
		check_408_to_vanished_peer_no_sigpipe()!
	}
}

fn test_iocp_stale_event_after_close() ! {
	$if windows {
		for limits in [server.Limits{}, et_births_on] {
			check_stale_event_after_close(limits, et_hupfirst_req)!
			check_stale_event_after_close(limits, et_readyfirst_req)!
		}
	}
}

fn test_iocp_stale_event_not_routed_to_new_watch() ! {
	$if windows {
		testkit.one_cpu()
		defer {
			testkit.all_cpus()
		}
		check_stale_event_not_routed_to_new_watch(server.Limits{})!
		check_stale_event_not_routed_to_new_watch(et_births_on)!
	}
}

fn test_iocp_tombstone_steps_to_new_fd() ! {
	$if windows {
		testkit.one_cpu()
		defer {
			testkit.all_cpus()
		}
		// Numbers go in steps of 4, so past the watch table is past 4096. Not the
		// same one twice: a number just freed goes to the next server's first fd.
		check_tombstone_steps_to_new_fd(.iocp, server.Limits{}, 8000)!
		check_tombstone_steps_to_new_fd(.iocp, et_births_on, 8400)!
		for limits in [server.Limits{}, et_births_on] {
			check_tombstone_steps_to_new_fd(.iocp, limits, 0)!
		}
	}
}

fn test_iocp_tombstone_multi_step_same_fd() ! {
	$if windows {
		check_tombstone_multi_step_same_fd(server.Limits{})!
		check_tombstone_multi_step_same_fd(et_births_on)!
	}
}

fn test_iocp_tombstone_repeat_step_one_slot() ! {
	$if windows {
		check_tombstone_repeat_step_one_slot(.iocp, server.Limits{})!
		check_tombstone_repeat_step_one_slot(.iocp, et_births_on)!
	}
}

fn test_iocp_tombstone_refused_step_pops() ! {
	$if windows {
		check_tombstone_refused_step_pops(.iocp, server.Limits{}, 4)!
		check_tombstone_refused_step_pops(.iocp, server.Limits{}, 5)!
		check_tombstone_refused_step_pops(.iocp, et_births_on, 5)!
	}
}

fn test_iocp_tombstone_steps_to_pooled_fd_on_its_number() ! {
	$if windows {
		testkit.one_cpu()
		defer {
			testkit.all_cpus()
		}
		check_tombstone_steps_to_pooled_fd_on_its_number(.iocp, server.Limits{})!
		check_tombstone_steps_to_pooled_fd_on_its_number(.iocp, et_births_on)!
	}
}

fn test_iocp_pipelined_head_flush_failure() ! {
	$if windows {
		check_pipelined_head_flush_failure(et_births_on)!
		check_pipelined_head_flush_failure(server.Limits{})!
	}
}

fn test_iocp_pipelined_head_steps_to_new_fd() ! {
	$if windows {
		check_pipelined_head_steps_to_new_fd(server.Limits{})!
		check_pipelined_head_steps_to_new_fd(et_births_on)!
	}
}
