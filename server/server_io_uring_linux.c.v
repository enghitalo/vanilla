module server

import io_uring
import http1_1.response
import http1_1.request_parser
import socket
import core
import sync.stdatomic
import os
import strconv
import time

#include <errno.h>
#include <string.h>
#include <sched.h>
#include <sys/socket.h>
#include <sys/resource.h>
#include "@VMODROOT/core/libc_shim.h"

struct C.rlimit {
mut:
	rlim_cur u64
	rlim_max u64
}

fn C.getrlimit(resource int, rlim &C.rlimit) int
fn C.perror(s &char)
fn C.close(fd int) int
fn C.shutdown(sockfd int, how int) int
fn C.vanilla_recv(__fd int, __buf voidptr, __n u64, __flags int) int
fn C.vanilla_memmove(dest voidptr, src voidptr, n u64) voidptr
// mask is a cpu_set_t* in <sched.h>; we hand it a raw u64 word array, so keep
// the binding untyped rather than model cpu_set_t (whose header typedef would
// clash with any V-side struct declaration).
fn C.sched_setaffinity(pid int, cpusetsize u64, mask voidptr) int

// iou_probe_linux finds out whether the io_uring backend can run in this
// process (see iou_backend_status).
fn iou_probe_linux() IouProbe {
	// VANILLA_NO_IOURING is the operator/CI kill-switch. A probe cannot be
	// atomic with server startup: on a host that caps io_uring (memcg/memlock),
	// concurrent processes race for ring capacity, so a probe that passes at time
	// T does not stop worker N's ring from failing a moment later. Environments
	// like that declare themselves unfit explicitly.
	if os.getenv('VANILLA_NO_IOURING') != '' {
		return IouProbe{
			status: .disabled_by_env
		}
	}
	// Probe one minimum-size ring PER worker the backend would spawn, held
	// concurrently: hosts that allow io_uring but cap it pass a single-ring
	// probe and then kill worker N mid-startup — probing the real fan-out
	// skips instead of aborting.
	mut rings, mut errno := io_uring.probe_rings(max_thread_pool_size)
	for errno == C.ENOMEM && iou_ring_memory_due(1_000_000_000) {
		rings, errno = io_uring.probe_rings(max_thread_pool_size)
	}
	iou_note_ring_closed()
	status := iou_status_of(errno)
	return IouProbe{
		status: status
		error:  iou_errno_name(errno)
		rings:  rings
		wanted: max_thread_pool_size
		sysctl: if status == .blocked {
			(os.read_file('/proc/sys/kernel/io_uring_disabled') or { '' }).int()
		} else {
			0
		}
	}
}

// iou_status_of maps the errno of the first ring that could not be set up, 0
// for none.
fn iou_status_of(errno int) IouStatus {
	return match errno {
		0 { IouStatus.available }
		C.ENOSYS { IouStatus.unsupported }
		C.EPERM { IouStatus.blocked }
		else { IouStatus.ring_init_failed }
	}
}

// iou_errno_name names the errnos io_uring_setup and the ring's mmaps can
// fail with; any other is its number and the C library's text.
fn iou_errno_name(errno int) string {
	return match errno {
		0 { '' }
		C.ENOSYS { 'ENOSYS' }
		C.EPERM { 'EPERM' }
		C.ENOMEM { 'ENOMEM' }
		C.EMFILE { 'EMFILE' }
		C.ENFILE { 'ENFILE' }
		C.EINVAL { 'EINVAL' }
		else { 'errno ${errno}, ${os.posix_get_error_msg(errno)}' }
	}
}

// A request body larger than this is STREAMED, not buffered: the head is answered
// on its own and the body is drained off the socket into the fixed read buffer and
// discarded (see start_iou_body_drain). Keeps a multi-MB upload at O(read_buf_cap)
// memory instead of holding the whole body per connection. Mirrors the epoll
// backend's sm_stream_body_above; handlers on this path must answer by the declared
// Content-Length (request_parser.HttpRequest.content_length()), since no body is
// passed to them — the /upload profile is exactly this shape.
const iou_stream_body_above = 1024 * 1024

// iou_release decrements the global connection count (only when max_connections
// accounting is active) and returns the connection to its pool. pool_release is
// idempotent (clears owner), so this is safe to call more than once for the same
// connection and the counter stays exact: the decrement is guarded by the same
// owner!=nil check, so it fires exactly once per accepted connection. It must
// have no recv and no send in flight. A connection released while parked (no
// path is expected to, but the end of the worker) gives its park count back
// first (iou_unpark): the release
// resets awaiting_fd, and the count would otherwise leak into the drain. One
// released in the middle of an upload gives back the count of its held reply.
@[inline]
fn iou_release(worker &io_uring.Worker, mut conn io_uring.Connection, active_conns &core.Counter, track bool) {
	if track && unsafe { conn.owner != nil } {
		stdatomic.add_i64(&active_conns.n, -1)
	}
	iou_unpark(worker, mut conn)
	if conn.body_drain > 0 {
		iou_inflight_add(worker, -1) // a reply held for its upload (iou_start_body_drain)
		conn.body_drain = 0
	}
	if conn.hangup_armed {
		iou_disarm_hangup(worker, mut conn)
	}
	if conn.out_counted {
		iou_uncount_output(worker, mut conn)
	}
	if conn.wake_fn != unsafe { nil } {
		iou_queue_closed(worker, mut conn)
	}
	io_uring.pool_release_from_ptr(worker, mut conn)
}

// iou_inflight_add moves this worker's in-flight count, which
// Server.shutdown() waits for.
@[inline]
fn iou_inflight_add(worker &io_uring.Worker, n int) {
	if unsafe { worker.inflight != nil } {
		stdatomic.add_i64(&worker.inflight.n, n)
	}
}

// iou_release_closing releases a connection whose last response has gone out
// in full (close_after_send). It first reads and drops what the client sent
// that nothing will serve: closing with unread input makes the kernel answer
// with a reset, which can discard the response's untransmitted tail (RFC 9112
// §9.6). A closing connection has no recv in flight, so nothing races this.
@[noinline]
fn iou_release_closing(worker &io_uring.Worker, mut conn io_uring.Connection, active_conns &core.Counter, track bool) {
	if conn.read_buf.cap > 0 {
		for C.vanilla_recv(conn.fd, conn.read_buf.data, u64(conn.read_buf.cap), C.MSG_DONTWAIT) > 0 {
		}
	}
	iou_release(worker, mut conn, active_conns, track)
}

// iou_arm_recv posts the next recv and arms the read deadline. Every wait for
// request bytes goes through here, so a wait for a request's first byte is
// bounded whenever an idle budget is on, and a partial request whenever
// read_timeout_ms is (with only an idle budget, a started request is not):
//   * a partial request is buffered: arm the read deadline (read_timeout_ms)
//     unless one is already armed — the accept-time deadline or this request's
//     own is kept, never refreshed by progress (slowloris bound);
//   * nothing is buffered and no deadline is armed: a keep-alive wait (or a new
//     connection without read_timeout_ms), so arm the IDLE deadline
//     (worker.idle_ns); handle_io_uring_read drops it on the first byte.
// An empty buffer WITH a deadline is a new connection's accept-time deadline,
// which stays. Callers clear a spent deadline before arming (flush, park, the
// no-output drain in handle_io_uring_read). Gated on read_timeout_ms / idle_ns,
// so the default path pays two compares (no clock read, no shared state).
// Returns false if the SQ is full.
@[inline]
fn iou_arm_recv(worker &io_uring.Worker, mut conn io_uring.Connection, limits Limits) bool {
	if (limits.read_timeout_ms > 0 || worker.idle_ns > 0) && conn.read_deadline == 0 {
		if conn.read_buf.len > 0 {
			if limits.read_timeout_ms > 0 {
				conn.read_deadline = time.sys_mono_now() + u64(limits.read_timeout_ms) * 1_000_000
			}
		} else if worker.idle_ns > 0 {
			conn.read_deadline = time.sys_mono_now() + worker.idle_ns
			conn.idle = true
		}
	}
	return io_uring.prepare_recv(&worker.ring, mut conn)
}

// iou_arm_send posts a send and arms the write deadline: the whole response batch
// must finish draining within write_timeout_ms of the FIRST send (armed once, not
// refreshed on each partial-send remainder — so a peer that stops reading
// mid-response is reaped). Cleared when the batch fully drains. Gated on
// write_timeout_ms > 0, so the default path pays nothing. Returns false if the SQ
// is full.
@[inline]
fn iou_arm_send(worker &io_uring.Worker, mut conn io_uring.Connection, data &u8, data_len u64, limits Limits) bool {
	if limits.write_timeout_ms > 0 && conn.write_deadline == 0 {
		conn.write_deadline = time.sys_mono_now() + u64(limits.write_timeout_ms) * 1_000_000
	}
	return io_uring.prepare_send(&worker.ring, mut conn, data, data_len)
}

// iou_arm_drain_recv posts the next length-clamped discard-recv while a large
// upload body is being streamed (conn.body_drain > 0). It keeps a read deadline
// armed (gated on read_timeout_ms) so a peer that stalls mid-body is still reaped
// — body_drain, not read_buf.len, is the "mid-read" signal here. Returns false if
// the SQ is full.
@[inline]
fn iou_arm_drain_recv(worker &io_uring.Worker, mut conn io_uring.Connection, limits Limits) bool {
	if limits.read_timeout_ms > 0 && conn.read_deadline == 0 {
		conn.read_deadline = time.sys_mono_now() + u64(limits.read_timeout_ms) * 1_000_000
	}
	return io_uring.prepare_recv_n(&worker.ring, mut conn, u64(conn.body_drain))
}

// iou_flush_response arms the batched send for everything still pending in
// response_buffer ([bytes_sent..len)), drops any read deadline (we are sending,
// not read-stalled) and counts the in-flight response so Server.shutdown() drains
// it. Used by every send site (normal completion, large-body drain completion, and
// the head-only error path), so they cannot drift apart. Returns false if the SQ
// is full.
@[inline]
fn iou_flush_response(worker &io_uring.Worker, mut conn io_uring.Connection, limits Limits) bool {
	conn.read_deadline = 0
	// Send from the borrowed buffer (a preloaded static asset handed off via
	// queue_buf) when one is queued, else from the per-conn response_buffer.
	borrowed := conn.send_buf != unsafe { nil }
	total := if borrowed { conn.send_total } else { conn.response_buffer.len }
	ptr := if borrowed {
		unsafe { &u8(conn.send_buf) + conn.bytes_sent }
	} else {
		unsafe { &u8(conn.response_buffer.data) + conn.bytes_sent }
	}
	posted := iou_arm_send(worker, mut conn, ptr, u64(total - conn.bytes_sent), limits)
	// Count the in-flight response ONLY once the send is actually queued. If the SQ
	// is full (posted == false) no send CQE will ever arrive, so a pre-increment
	// would leak into worker.inflight and make Server.shutdown() wait out its whole
	// grace period. (A full SQ still leaves the connection without an in-flight op —
	// a pre-existing limitation of the send-side call sites, reachable only on a
	// degraded ring; the counter, at least, now stays exact. The recv arms instead
	// release the connection when their SQE cannot be queued.)
	if posted && unsafe { worker.inflight != nil } {
		stdatomic.add_i64(&worker.inflight.n, 1)
	}
	return posted
}

// maybe_pin_worker pins the calling worker thread to `cpu` when VANILLA_PIN_CPUS
// is set. Opt-in: pinning warms caches and stops migration on dedicated
// hardware, but can hurt on a shared box (a co-located load generator competing
// for the same core), so it is off by default. Failure (offline CPU, cgroup
// cpuset restriction) is non-fatal — the thread just stays schedulable anywhere.
fn maybe_pin_worker(cpu int) {
	if cpu < 0 || cpu >= 1024 || os.getenv('VANILLA_PIN_CPUS') == '' {
		return
	}
	mut set := [16]u64{} // CPU_SETSIZE/64 words → up to 1024 CPUs
	set[cpu / 64] |= u64(1) << u32(cpu % 64)
	C.sched_setaffinity(0, u64(sizeof(set)), voidptr(&set[0]))
}

// --- io_uring CQE handlers -------------------------------------------------
//
// Every handler only QUEUES SQEs (via the prepare_* helpers); nothing submits.
// The single io_uring_submit_and_wait at the top of the worker loop flushes
// everything queued during the previous drain. Each connection has exactly one
// op in flight at a time (recv → send → recv …), so its buffers are never
// touched by two operations concurrently. (A parked connection may be written to
// while it sends, and has a buffer for each: server_io_uring_stream_linux.c.v. A
// taken-over one reads and sends at once: server_io_uring_takeover_linux.c.v.)

// iou_conn_ids is where every io_uring worker of every server in the process
// takes its connection identities (core.EventLoop.conn_id), a block at a time:
// one shared atomic add per iou_conn_id_block connections. The epoll workers
// have a counter of their own that starts at 0; bit 62 keeps the two apart.
const iou_conn_ids = &core.Counter{}

const iou_conn_id_block = 1 << 16
const iou_conn_id_space = u64(1) << 62

@[inline]
fn iou_take_conn_id(worker &io_uring.Worker) u64 {
	mut w := unsafe { &io_uring.Worker(worker) }
	if w.next_conn_id == w.end_conn_id {
		mut ids := unsafe { iou_conn_ids }
		w.end_conn_id = iou_conn_id_space + u64(stdatomic.add_i64(&ids.n, iou_conn_id_block)) + 1
		w.next_conn_id = w.end_conn_id - u64(iou_conn_id_block)
	}
	id := w.next_conn_id
	w.next_conn_id++
	return id
}

fn handle_io_uring_accept(worker &io_uring.Worker, cqe &io_uring.Cqe, mut env IouEnv, limits Limits, active_conns &core.Counter) {
	mut w := unsafe { &io_uring.Worker(worker) }
	res := cqe.res
	// Multishot accept delivers one CQE per connection with F_MORE set while it
	// stays armed. Single-shot accept never sets it.
	if (cqe.flags & io_uring.ioring_cqe_f_more) == 0 {
		w.accept_armed = false
	}
	if res >= 0 {
		fd := res
		if fd < env.watches.len && env.watches[fd].active {
			// The number was free, so the app closed the file it is watched for:
			// nothing would tell the watch, and it would run on this client's
			// socket (#342).
			env.iou_retire(fd)
		}
		track := limits.max_connections > 0
		// Enforce max_connections at accept (mirrors the epoll backend): refuse
		// once the global count is at the cap. The counter is touched only when a
		// cap is set, so the default path stays shared-nothing.
		if track && stdatomic.load_i64(&active_conns.n) >= i64(limits.max_connections) {
			C.close(fd)
		} else {
			// Disable Nagle so small responses are not delayed (missing before).
			socket.set_tcp_nodelay(fd)
			mut nc := io_uring.pool_acquire_from_ptr(worker, fd)
			if unsafe { nc != nil } {
				nc.conn_id = iou_take_conn_id(worker)
				if track {
					stdatomic.add_i64(&active_conns.n, 1)
				}
				// Birth: the first request must arrive COMPLETE within read_timeout_ms
				// of accept, so a peer that connects and never sends is reaped.
				// Without a read timeout, iou_arm_recv arms the idle deadline instead
				// (a connection that has sent nothing is idle).
				if limits.read_timeout_ms > 0 {
					nc.read_deadline = time.sys_mono_now() + u64(limits.read_timeout_ms) * 1_000_000
				}
				if !iou_arm_recv(worker, mut *nc, limits) {
					iou_release(worker, mut *nc, active_conns, track)
				}
			} else {
				C.close(fd) // pool exhausted
			}
		}
	} else if !w.accept_armed && !env.life.draining() && socket.accept_starved(-res) {
		// Out of fds (or socket buffers, or memory), and the accept has ended.
		// Re-arming it now would spin this worker: the kernel allocates the fd
		// before it looks at the backlog, so the new accept fails the same way
		// at once (#256). Re-arm it from a timer instead (op_accept_resume →
		// iou_resume_accept).
		w.accept_log = socket.note_accept_pause(-res, w.accept_log)
		resume := io_uring.encode_user_data(io_uring.op_accept_resume, unsafe { nil })
		if io_uring.prepare_timeout(&worker.ring, &worker.accept_pause_ts, resume) {
			return
		}
		// SQ full: flush it and retry once; failing that, re-arm below as before.
		io_uring.submit(&worker.ring)
		if io_uring.prepare_timeout(&worker.ring, &worker.accept_pause_ts, resume) {
			return
		}
	} else if socket.listener_gone(-res) {
		// The listener was shut down or closed. Whoever did it, a new accept
		// would fail the same way at once: re-arming it would spin this worker
		// (#163).
		listener_lost(env.life.server)
		env.iou_stop_accepting()
		return
	}
	if !w.accept_armed {
		iou_resume_accept(mut env)
	}
}

// iou_resume_accept arms the accept again, which ended by itself or paused
// (see handle_io_uring_accept), unless the server is draining.
fn iou_resume_accept(mut env IouEnv) {
	if env.life.draining() {
		env.iou_stop_accepting()
		return
	}
	iou_arm_accept(env.worker)
}

// iou_arm_accept arms the listener's accept. On a full SQ it flushes the SQ
// and retries once: nothing else would ever re-arm the accept, and this
// worker would stop accepting for good.
fn iou_arm_accept(worker &io_uring.Worker) {
	mut w := unsafe { &io_uring.Worker(worker) }
	w.accept_armed = io_uring.prepare_accept(&worker.ring, worker.socket_fd, worker.use_multishot)
	if !w.accept_armed {
		io_uring.submit(&worker.ring)
		w.accept_armed = io_uring.prepare_accept(&worker.ring, worker.socket_fd,
			worker.use_multishot)
		if !w.accept_armed {
			eprintln('io_uring worker ${worker.cpu_id}: SQ full, the accept could not be re-armed; this worker takes no new connections')
		}
	}
}

fn handle_io_uring_read(worker &io_uring.Worker, cqe &io_uring.Cqe, mut env IouEnv, limits Limits, active_conns &core.Counter) {
	track := limits.max_connections > 0
	res := cqe.res
	c_ptr := io_uring.decode_connection_ptr(cqe.user_data)
	if unsafe { c_ptr == nil } {
		return
	}
	mut conn := unsafe { &io_uring.Connection(c_ptr) }
	if res <= 0 {
		// res == 0: peer closed (EOF, incl. the half-close from a timeout sweep).
		// res < 0: recv error (e.g. -ECONNRESET, -ECANCELED).
		iou_release(worker, mut *conn, active_conns, track)
		return
	}
	// Streaming-drain: these `res` bytes are a large upload's body being consumed
	// off the socket and DISCARDED — the head was already answered and its response
	// is held in response_buffer. prepare_recv_n clamped the recv to the body
	// remainder, so res never includes the next pipelined request.
	if conn.body_drain > 0 {
		conn.body_drain -= res
		if conn.body_drain > 0 {
			// More body to consume. A recv that cannot be queued would leave the
			// connection with no op in flight — nothing could ever complete (or
			// reap) it — so drop it instead.
			if !iou_arm_drain_recv(worker, mut *conn, limits) {
				iou_release(worker, mut *conn, active_conns, track)
			}
		} else {
			// Whole body drained — now send the response prepared from the head.
			// The posted send takes over the count held since the head was
			// answered; if it cannot be posted, nothing would ever end this
			// connection, so drop it.
			if !iou_flush_response(worker, mut *conn, limits) {
				iou_release(worker, mut *conn, active_conns, track)
			}
			iou_inflight_add(worker, -1)
		}
		return
	}
	// First byte of a request after an idle wait: drop the idle deadline. If the
	// request stays partial, iou_arm_recv below arms a fresh read deadline.
	if conn.idle {
		conn.idle = false
		conn.read_deadline = 0
	}
	unsafe {
		conn.read_buf.len += res
	}
	// In-flight window for the graceful-shutdown drain while the handlers run,
	// as on epoll (per-worker counter, own cache line — uncontended): held
	// until this returns, by which time each answered request is counted by
	// its posted send, or by its park.
	if unsafe { worker.inflight != nil } {
		stdatomic.add_i64(&worker.inflight.n, 1)
	}
	defer {
		if unsafe { worker.inflight != nil } {
			stdatomic.add_i64(&worker.inflight.n, -1)
		}
	}
	// Answer every complete request now buffered (pipelining), appending each
	// raw response to response_buffer and compacting the partial leftover. The
	// drain PARKS the connection at the first .suspend.
	env.cur_conn = conn
	if iou_drain_requests(mut env, mut *conn, limits) {
		// Parked: send what is answered, and arm no recv — the op_poll completion
		// on awaiting_fd resumes this connection (iou_finish_resume then flushes /
		// re-arms). See the runtime module comment for the invariant. Or taken over.
		if conn.response_buffer.len > 0 || conn.takeover != unsafe { nil } {
			iou_after_burst(mut env, mut *conn, limits, active_conns)
		}
		return
	}
	req_cap := if limits.max_request_bytes > 0 {
		limits.max_request_bytes
	} else {
		core.default_max_request_bytes
	}
	// Enforce the single-request ceiling on a leftover partial that never frames
	// (mirrors the epoll backend's req_cap check).
	if !conn.close_after_send && conn.read_buf.len > req_cap {
		conn.response_buffer << response.status_413_response
		conn.close_after_send = true
	}
	if conn.send_buf != unsafe { nil } || conn.response_buffer.len > conn.bytes_sent {
		// One batched send for every response produced this burst (arms the write
		// deadline, counts the in-flight response for graceful shutdown). send_buf is
		// set when drain handed off a borrowed static-asset buffer (response_buffer
		// then stays empty — the asset is sent directly, not copied through it).
		iou_flush_response(worker, mut *conn, limits)
		return
	}
	if conn.close_after_send {
		// A .close (or error) can leave nothing pending to send — drop now
		// rather than fall through to arming a recv on a condemned connection.
		iou_release_closing(worker, mut *conn, active_conns, track)
		return
	}
	// Nothing complete yet. A body too large to be worth buffering is STREAMED:
	// answer it from the head alone, then drain+discard the body. This keeps memory
	// at O(read_buf_cap) instead of growing read_buf into a multi-MB block and
	// ping-ponging recv→CQE→re-arm thousands of times for a 20 MiB upload.
	total := request_parser.frame_expected_total(conn.read_buf)
	if total > iou_stream_body_above && total <= req_cap {
		env.cur_conn = conn
		started := iou_start_body_drain(mut env, mut *conn, total, limits)
		if started {
			if conn.close_after_send || conn.body_drain == 0 {
				// Handler errored on the head (send the error, then close), or the
				// whole body happened to be buffered already — either way send now.
				iou_flush_response(worker, mut *conn, limits)
			} else if !iou_arm_drain_recv(worker, mut *conn, limits) {
				// Could not start draining the body (SQ full): drop, as above.
				iou_release(worker, mut *conn, active_conns, track)
			}
			return
		}
		// Head not fully buffered yet → fall through to normal buffering.
	}
	// Read more into the same buffer (arming the read deadline since a partial
	// request is now buffered). When the body length is already known
	// (Content-Length), pre-size read_buf to the exact message length in ONE
	// allocation; otherwise prepare_recv doubles toward it.
	if conn.read_buf.len == conn.read_buf.cap && total > conn.read_buf.cap && total <= req_cap {
		unsafe { conn.read_buf.grow_cap(total - conn.read_buf.cap) }
	}
	if conn.read_buf.len == 0 {
		// Every buffered request was answered with nothing to send (a handler
		// returned .done with no output): its read deadline is spent. Clear it so
		// iou_arm_recv arms the idle deadline for this keep-alive wait.
		conn.read_deadline = 0
	}
	// No op in flight if the recv cannot be queued (degraded ring): drop the
	// connection rather than leave it unreachable by any completion or sweep.
	if !iou_arm_recv(worker, mut *conn, limits) {
		iou_release(worker, mut *conn, active_conns, track)
	}
}

// buf_view returns a non-owning []u8 window into buf[start..start+length] with the
// `.managed` flag cleared, so V skips the per-slice slice-aliasing bookkeeping
// (mark_buffer_has_slices + header/flag churn) that the native `buf[a..b]` operator
// runs unconditionally. read_buf is manually managed here (grown via grow_cap,
// compacted via memmove, len reset — never `delete`d with a live slice), so that
// bookkeeping is pure waste: callgrind showed the native slices as ~23% of the
// io_uring worker's pipelined instructions (builtin__array_slice), absent from the
// epoll backend, which already frames with this same helper. Mirrors
// backend_epoll/conn_state_linux.c.v:buf_view.
@[inline]
fn buf_view(buf []u8, start int, length int) []u8 {
	mut v := unsafe { buf }
	unsafe {
		v.data = &u8(buf.data) + start
		v.len = length
		v.cap = length
		v.flags.clear(.managed)
	}
	return v
}

fn handle_io_uring_write(worker &io_uring.Worker, cqe &io_uring.Cqe, mut env IouEnv, limits Limits, active_conns &core.Counter) {
	track := limits.max_connections > 0
	res := cqe.res
	c_ptr := io_uring.decode_connection_ptr(cqe.user_data)
	if unsafe { c_ptr == nil } {
		return
	}
	mut conn := unsafe { &io_uring.Connection(c_ptr) }
	if res <= 0 {
		// 0 on a non-empty send (or <0) means the peer is gone — drop it. The
		// response was in flight, so settle the drain counter before releasing.
		if unsafe { worker.inflight != nil } {
			stdatomic.add_i64(&worker.inflight.n, -1)
		}
		iou_release(worker, mut *conn, active_conns, track)
		return
	}
	conn.bytes_sent += res
	// The response is sent either from a BORROWED buffer (a preloaded static asset
	// handed off via queue_buf; send_buf != nil) or from the per-conn response_buffer.
	borrowed := conn.send_buf != unsafe { nil }
	pending_total := if borrowed { conn.send_total } else { conn.response_buffer.len }
	if conn.bytes_sent < pending_total {
		// Partial send — resume from the offset. iou_arm_send keeps the existing
		// write deadline (armed on the first send), so the whole batch must drain
		// within write_timeout_ms regardless of how many partial sends it takes.
		// Still in flight — the inflight count stays held until the batch finishes.
		ptr := if borrowed {
			unsafe { &u8(conn.send_buf) + conn.bytes_sent }
		} else {
			unsafe { &u8(conn.response_buffer.data) + conn.bytes_sent }
		}
		if !iou_arm_send(worker, mut *conn, ptr, u64(pending_total - conn.bytes_sent),
			limits) {
			// SQ full: no completion would ever come for it again. Drop it.
			iou_inflight_add(worker, -1)
			iou_release(worker, mut *conn, active_conns, track)
		}
		return
	}
	// Whole response sent — the write is no longer outstanding; release the drain
	// hold on return, not here: the requests pipelined behind it may be answered
	// below, and their handlers are in flight until their send is posted.
	conn.write_deadline = 0
	defer {
		if unsafe { worker.inflight != nil } {
			stdatomic.add_i64(&worker.inflight.n, -1)
		}
	}
	if conn.close_after_send {
		iou_release_closing(worker, mut *conn, active_conns, track)
		return
	}
	if borrowed {
		conn.send_buf = unsafe { nil } // borrowed buffer is never freed here
		conn.send_total = 0
	} else {
		conn.response_buffer.clear() // len = 0, capacity kept for the next batch
	}
	conn.bytes_sent = 0
	// Requests pipelined behind an answered one may still sit in read_buf. Drain
	// them now instead of arming a recv that would wait for bytes that never come.
	if conn.read_buf.len > 0 {
		env.cur_conn = conn
		if iou_drain_requests(mut env, mut *conn, limits) {
			iou_after_burst(mut env, mut *conn, limits, active_conns)
			return
		}
		if conn.send_buf != unsafe { nil } || conn.response_buffer.len > conn.bytes_sent {
			iou_flush_response(worker, mut *conn, limits)
			return
		}
		if conn.close_after_send {
			iou_release_closing(worker, mut *conn, active_conns, track)
			return
		}
	}
	// Keep-alive: read the next request. The flush cleared the read deadline;
	// read_buf still holds any pipelined leftover, so iou_arm_recv arms a read
	// deadline if that leftover is a partial request, else the idle deadline.
	if !iou_arm_recv(worker, mut *conn, limits) {
		iou_release(worker, mut *conn, active_conns, track)
	}
}

fn dispatch_io_uring_cqe(worker &io_uring.Worker, cqe &io_uring.Cqe, mut env IouEnv, limits Limits, active_conns &core.Counter) {
	op := io_uring.decode_op_type(cqe.user_data)
	match op {
		io_uring.op_accept {
			handle_io_uring_accept(worker, cqe, mut env, limits, active_conns)
		}
		io_uring.op_read {
			handle_io_uring_read(worker, cqe, mut env, limits, active_conns)
		}
		io_uring.op_write {
			handle_io_uring_write(worker, cqe, mut env, limits, active_conns)
		}
		io_uring.op_poll {
			// A watched external fd became ready: resume the parked continuation(s).
			handle_io_uring_poll(cqe, mut env, limits, active_conns)
		}
		io_uring.op_parked_write {
			handle_io_uring_parked_write(cqe, mut env, limits, active_conns)
		}
		io_uring.op_takeover_read {
			handle_io_uring_takeover_read(cqe, mut env, limits, active_conns)
		}
		io_uring.op_hangup {
			handle_io_uring_hangup(cqe, mut env, limits, active_conns)
		}
		io_uring.op_mailbox {
			iou_on_mailbox_wake(mut env, limits, active_conns)
		}
		io_uring.op_accept_resume {
			iou_resume_accept(mut env)
		}
		io_uring.op_wake {
			// Server.drain(). (Server.shutdown() is seen by the loop.)
			if env.life.draining() {
				env.iou_stop_accepting()
			}
		}
		else {}
	}
}

// iou_sweep_timeouts half-closes every connection whose read (including idle) OR
// write deadline passed before `now` — silently: io_uring sends no 408. It calls
// shutdown(2) (NOT close): the connection still has a recv or a send in
// flight, so closing here would free the pool slot while a completion is still
// pending — and a fresh accept could reuse that slot under the stale CQE.
// shutdown makes the in-flight op complete with an error/EOF, and
// handle_io_uring_read/write then frees the slot the normal way, after its CQE is
// drained. Run by the worker loop at most once per Limits.sweep_interval_ms(),
// and only when a timeout is configured.
@[direct_array_access]
fn iou_sweep_timeouts(worker &io_uring.Worker, now u64) {
	mut w := unsafe { &io_uring.Worker(worker) }
	// Slots below used_lo have never been handed out (see pool_acquire).
	for i in w.used_lo .. w.conns.len {
		mut c := unsafe { &w.conns[i] }
		if unsafe { c.owner == nil } {
			continue // free slot
		}
		// Clear the one that fired, so we don't shut the socket down again before
		// the CQE lands. One is enough: the shutdown ends both directions, which a
		// taken-over connection may have in flight at once.
		if c.read_deadline > 0 && now > c.read_deadline {
			C.shutdown(c.fd, C.SHUT_RDWR)
			c.read_deadline = 0
		} else if c.write_deadline > 0 && now > c.write_deadline {
			C.shutdown(c.fd, C.SHUT_RDWR)
			c.write_deadline = 0
		}
	}
}

// io_uring_worker_main is the spawned worker entry point. The ENTIRE ring
// lifecycle — create, register, submit and reap — happens on this one thread.
// SINGLE_ISSUER / DEFER_TASKRUN bind the ring to its issuing task, so setting it
// up on the main thread and driving it here would make every submit_and_wait
// fail; doing it all here keeps the ring single-owner (and matches how every
// thread-per-core io_uring server sets up).
fn io_uring_worker_main(listener int, cpu_id int, ring_cap u32, charged bool, handler core.Handler, make_state fn () voidptr, on_worker_start core.WorkerStartFn, on_worker_stop core.WorkerStopFn, limits Limits, active_conns &core.Counter, inflight &core.Counter, life &IouLife) {
	maybe_pin_worker(cpu_id)
	mut worker := &io_uring.Worker{}
	worker.cpu_id = cpu_id
	worker.socket_fd = listener
	// This worker's own in-flight counter (Server.drain).
	worker.inflight = inflight
	// This worker can consume a borrowed buffer queued by a handler (queue_buf): a
	// preloaded static asset is sent DIRECTLY instead of being copied through the
	// per-connection write buffer (which otherwise grows to the asset size and is
	// freed on release — per-request memcpy + realloc churn at high conn counts).
	core.enable_queue_buf()
	core.enable_takeover()
	io_uring.pool_init(mut worker)
	// Resolve the keep-alive idle budget once (iou_arm_recv reads it per arm).
	worker.idle_ns = u64(limits.idle_ms()) * 1_000_000
	if limits.park_timeout_ms > 0 {
		worker.park_ns = u64(limits.park_timeout_ms) * 1_000_000
	}
	worker.accept_pause_ts = io_uring.KernelTimespec{
		tv_sec:  i64(socket.accept_pause / time.second)
		tv_nsec: i64(socket.accept_pause % time.second)
	}

	ring_entries := iou_init_ring(&worker.ring, ring_cap, charged) or {
		eprintln('Failed to initialize io_uring for worker ${cpu_id}: ${err.msg()}')
		exit(1)
	}
	if ring_entries < ring_cap {
		// Fell back below the size run_io_uring_backend picked (the user's other
		// io_uring rings draw from the same RLIMIT_MEMLOCK budget). The
		// connection pool is still sized for default_ring_entries, so under a
		// burst the smaller SQ and CQ fill sooner — surface it instead of
		// silently degrading.
		eprintln('io_uring worker ${cpu_id}: using ${ring_entries} SQ entries (fell back from ${ring_cap})')
	}
	// Multishot accept needs kernel 5.19+; on older kernels stay single-shot
	// (the re-arm in handle_io_uring_accept covers it). Detected per worker at
	// startup — one uname() call, off the hot path.
	worker.use_multishot = iou_multishot_accept_supported()
	// Skip the per-enter fget/fput on the ring fd.
	io_uring.register_ring_fd(&worker.ring)

	// Per-worker state (issue #93): build THIS worker's thread-local state once
	// (e.g. its own DB pool / reused render scratch); every handler call on this
	// worker reaches it as the worker_state parameter — no sharing, no lock. make_state runs HERE
	// — on the worker thread, after CPU pinning — so its allocations are thread-
	// and NUMA-local. Mirrors the epoll backend's process_events_plain.
	mut state := voidptr(unsafe { nil })
	if make_state != unsafe { nil } {
		state = make_state()
	}

	// This worker's runtime env: the handler, its state, the watch registry for
	// parked requests (issue #83) and ring access for arming polls.
	mut env := &IouEnv{
		h:       handler
		state:   state
		worker:  worker
		watches: []IouWatchEntry{len: iou_watch_table_min}
		life:    unsafe { life }
	}

	env.iou_init_push(cpu_id)
	if on_worker_start != unsafe { nil } {
		iou_start_background(on_worker_start, mut env)
	}

	io_uring_worker_loop(worker, mut env, limits, active_conns, ring_entries)
	iou_end_worker(mut env, limits, active_conns, on_worker_stop)
}

// iou_timed_wait is the worker's submit-and-wait when a deadline bounds it: the
// next scan, `wait_ns` from now, or the earliest park deadline. `ts` has to
// outlive it (io_uring.submit_and_wait_timeout).
@[noinline]
fn iou_timed_wait(worker &io_uring.Worker, mut ts io_uring.KernelTimespec, wait_ns u64) int {
	mut ns := wait_ns
	if worker.timers.len > 0 {
		park := iou_park_wait_ns(worker)
		if park < ns {
			ns = park
		}
	}
	ts.tv_sec = i64(ns / 1_000_000_000)
	ts.tv_nsec = i64(ns % 1_000_000_000)
	return io_uring.submit_and_wait_timeout(&worker.ring, 1, &ts)
}

// io_uring_worker_loop serves until Server.shutdown() ends the server
// (IouLife.stop). It may leave completions unhandled: iou_end_worker goes on
// from there.
@[direct_array_access]
fn io_uring_worker_loop(worker &io_uring.Worker, mut env IouEnv, limits Limits, active_conns &core.Counter, ring_entries u32) {
	stop := env.life.stop
	// on_worker_start may have filled the SQ: both flush it then.
	env.iou_arm_wakes()
	iou_resume_accept(mut env)
	if env.deferred {
		iou_run_deferred(mut env, limits, active_conns) // it may have left watches for later too
	}

	// The deadline sweep runs only when a timeout (read, write or idle) is
	// configured; otherwise the loop blocks indefinitely — no clock read, no wake
	// (zero cost on the default path). When on, the sweep interval is the scan's
	// rate limit (a busy worker does not walk its connection table after every
	// batch), and while a connection is live the wait never blocks past the next
	// due scan (a quiet worker still wakes to reap), so a deadline is acted on at
	// most one interval (plus the batch) late. Waiting a full interval after a
	// batch that landed just before the scan was due would let it slip to almost
	// two. A worker with NO live connection has nothing to reap and blocks until
	// a completion, like the default path: the accept that wakes it is followed
	// by the check below, which scans if one is due and bounds the next wait, so
	// the new connection's deadlines keep the one-interval bound.
	sweep_ms := limits.sweep_interval_ms()
	sweep_on := sweep_ms > 0
	sweep_ns := u64(sweep_ms) * 1_000_000
	mut ts := io_uring.KernelTimespec{
		tv_sec:  0
		tv_nsec: i64(sweep_ns)
	}
	mut next_sweep := u64(0)
	mut wait_ns := sweep_ns // time left until the next due scan

	mut cqes := unsafe { [io_uring.drain_batch]&io_uring.Cqe{} }
	// A completion usually queues a few SQEs at most (a recv and a send, an
	// accept re-arm, a watch poll), and the SQ is flushed only between
	// batches, so a batch is capped at a quarter of this ring's SQ: on a ring
	// that fell back below 1024 entries a full drain_batch could fill the SQ.
	// (One poll completion on a pipelined database connection resumes every
	// client queued on it, which a batch limit cannot bound.)
	batch := if ring_entries / 4 < u32(io_uring.drain_batch) {
		if ring_entries < 4 { u32(1) } else { ring_entries / 4 }
	} else {
		u32(io_uring.drain_batch)
	}
	for {
		// ONE syscall per loop iteration: flush every SQE queued during the last
		// drain and block until at least one completion is ready (or, when a
		// timeout is set and a connection is live, until the next scan is due →
		// -ETIME). free_top counts free pool slots, so a full stack means none is
		// live.
		// An armed park deadline bounds the wait likewise.
		scanning := sweep_on && worker.free_top < worker.conns.len
		ret := if env.pushing && iou_push_turn(mut env, limits, active_conns) {
			iou_timed_wait(worker, mut ts, 0) // a post is there: submit, and take what is ready
		} else if scanning || worker.timers.len > 0 {
			iou_timed_wait(worker, mut ts, if scanning { wait_ns } else { max_u64 })
		} else {
			io_uring.submit_and_wait(&worker.ring, 1)
		}
		if env.pushing {
			env.iou_push_woken()
		}
		// Read before the batch: a deadline that passes while it runs is acted on
		// after the next wait, behind the bytes that came before it and may move it.
		woke := if worker.timers.len > 0 { time.sys_mono_now() } else { u64(0) }
		if ret < 0 {
			if ret == -C.EINTR || ret == -C.ETIME {
				// EINTR: retry. ETIME: no completion this interval — fall through
				// to the (empty) drain and then the sweep.
			} else if ret == -C.EBUSY || ret == -C.EAGAIN {
				// The CQ, or the kernel's overflow backlog behind it, is full
				// (EBUSY), or the kernel is short of request memory (EAGAIN):
				// drain what is ready and try again.
			} else if ret == -C.EBADR {
				// The kernel dropped completions it could not keep (a full CQ
				// and no memory for its overflow list); reported once per drop.
				// The connections they belonged to may stall; the rest are fine.
				eprintln('io_uring: the kernel dropped completions on a full CQ; some connections may stall')
			} else {
				C.perror(c'io_uring_submit_and_wait')
				break
			}
		}
		// Batch-drain the CQ: copy out ready CQEs, dispatch (which only queues
		// new SQEs), then acknowledge the whole batch with one cq_advance.
		for {
			n := io_uring.peek_batch_cqe(&worker.ring, &cqes[0], batch)
			if n == 0 {
				break
			}
			for i in 0 .. int(n) {
				// Looked at before every completion, not every batch: a batch of
				// slow handlers would run long past the grace. Nowhere else: the
				// poll of stop_fd (iou_arm_wakes) completes too.
				if stdatomic.load_i64(&stop.n) < 0 {
					io_uring.cq_advance(&worker.ring, u32(i))
					return
				}
				dispatch_io_uring_cqe(worker, cqes[i], mut env, limits, active_conns)
			}
			io_uring.cq_advance(&worker.ring, n)
			if n < batch {
				break
			}
			// A full batch may mean more are ready: flush the SQEs queued so far
			// to free SQ slots before draining the rest (keeps the SQ from ever
			// overflowing, regardless of how many completions piled up).
			io_uring.submit(&worker.ring)
		}
		// Then the parks whose deadline has passed: a fd that became ready in
		// this batch came first.
		if woke > 0 && worker.timers.len > 0 {
			iou_fire_timers(mut env, woke, limits, active_conns)
		}
		// Re-queue watch polls that hit a momentarily-full SQ during the drain —
		// the submit at the top of the next iteration flushes them. A park is
		// never silently dropped (see iou_register_watch).
		if env.deferred {
			iou_run_deferred(mut env, limits, active_conns)
		}
		if sweep_on {
			// One clock read per iteration, reused by the scan.
			now := time.sys_mono_now()
			if now >= next_sweep {
				iou_sweep_timeouts(worker, now)
				next_sweep = now + sweep_ns
			}
			wait_ns = next_sweep - now
		}
	}
}

// iou_ring_ladder is the SQ sizes a worker ring may get, largest first. The
// smallest is the size iou_backend_available probes with.
const iou_ring_ladder = [u32(io_uring.default_ring_entries), 8192, 4096, 2048, 1024, 512,
	io_uring.min_probe_ring_entries]

// iou_ring_lock_bytes bounds the locked memory a ring of `entries` SQ entries
// is charged: its SQE array (64 B per entry) and its CQ ring (a header, two
// 16 B CQEs per entry and, without IORING_SETUP_NO_SQARRAY, a 4 B SQ index per
// entry), each rounded up to whole pages, and to a power of two pages on the
// kernels that allocate them that way. Each part is at most
// max(64 B * entries, one page), so the ring at most twice that.
fn iou_ring_lock_bytes(entries u32, page u64) u64 {
	part := u64(entries) * 64
	return 2 * (if part > page { part } else { page })
}

// iou_ring_entries_for returns the largest ladder size whose ring, times
// `workers`, fits `budget` bytes of locked memory; the smallest size when none
// does (the workers then try it, and walk on down or fail with a clear error).
fn iou_ring_entries_for(budget u64, workers int, page u64) u32 {
	n := u64(if workers < 1 { 1 } else { workers })
	for entries in iou_ring_ladder {
		if iou_ring_lock_bytes(entries, page) * n <= budget {
			return entries
		}
	}
	return iou_ring_ladder.last()
}

// iou_release_charges_rings reports whether a kernel release (`uname -r`)
// charges ring memory against RLIMIT_MEMLOCK: up to 5.11, and again from 6.14,
// when the rings moved to io_uring's memory regions. 5.12 to 6.13 charge the
// memory cgroup instead (__GFP_ACCOUNT), so the limit does not apply to rings
// there. An unparseable release reads as not charging: no cap, as before.
fn iou_release_charges_rings(release string) bool {
	parts := release.split('.')
	if parts.len < 2 {
		return false
	}
	major := parts[0].int()
	minor := parts[1].int()
	if major == 0 {
		return false
	}
	return major < 5 || (major == 5 && minor < 12) || major > 6 || (major == 6 && minor >= 14)
}

// iou_has_ipc_lock reports whether the process holds CAP_IPC_LOCK in the
// initial user namespace, the only place where it exempts rings from
// RLIMIT_MEMLOCK: bit 14 of `CapEff` in /proc/self/status, with an identity
// /proc/self/uid_map (inside a user namespace, such as `unshare -r` or a
// rootless container, CapEff shows the namespace's capabilities, not the
// initial one's). Root is not enough by itself: Docker and Kubernetes drop
// CAP_IPC_LOCK from root by default.
fn iou_has_ipc_lock(status string, uid_map string) bool {
	m := uid_map.fields()
	if m.len != 3 || m[0] != '0' || m[1] != '0' || m[2] != '4294967295' {
		return false
	}
	for line in status.split_into_lines() {
		if line.starts_with('CapEff:') {
			caps := strconv.parse_uint(line.all_after(':').trim_space(), 16, 64) or { return false }
			return caps & (u64(1) << 14) != 0
		}
	}
	return false
}

// iou_ring_entries_cap picks the SQ size every worker starts its ring at.
// Where rings count against RLIMIT_MEMLOCK (`charged`, iou_rings_charged), and
// a worker only walks down the ladder after a failure, the
// first workers would take full-size rings (up to 2 MiB each) and use the
// budget up, and a later worker could not get even the smallest ring: the
// process exited (a common default of 8 MiB holds four or five full-size
// rings). The cap shares HALF the limit evenly instead: the budget is per
// user, so the user's other rings draw from it too, and the kernel releases a
// closed ring's charge only some milliseconds after the close (and a previous
// instance's only after it has exited), so a quick restart can still find
// them counted. Not charged, or no limit (RLIM_INFINITY): full size.
fn iou_ring_entries_cap(workers int, charged bool) u32 {
	mut rl := C.rlimit{}
	if !charged || C.getrlimit(C.RLIMIT_MEMLOCK, &rl) != 0
		|| rl.rlim_cur == u64(C.RLIM_INFINITY) {
		return io_uring.default_ring_entries
	}
	return iou_ring_entries_for(rl.rlim_cur / 2, workers, u64(os.page_size()))
}

// iou_rings_charged reports whether this process's rings count against
// RLIMIT_MEMLOCK: a kernel that charges them (iou_release_charges_rings) and no
// CAP_IPC_LOCK (iou_has_ipc_lock). A kernel built without user namespaces has
// no /proc/self/uid_map: it is the initial namespace.
fn iou_rings_charged() bool {
	if !iou_release_charges_rings(os.uname().release) {
		return false
	}
	status := os.read_file('/proc/self/status') or { '' }
	uid_map := os.read_file('/proc/self/uid_map') or { '0 0 4294967295' }
	return !iou_has_ipc_lock(status, uid_map)
}

// iou_init_ring sets the ring up at the largest ladder size no larger than
// `cap` (iou_ring_entries_cap), walking down the ladder when a size fails, so
// a ring still comes up when the user's other rings hold part of
// RLIMIT_MEMLOCK. At each size it tries SINGLE_ISSUER|DEFER_TASKRUN (kernel
// 6.0+, the recommended setup), then SINGLE_ISSUER|COOP_TASKRUN (5.19+), then
// plain flags. SQPOLL is intentionally never used. A size that fails with
// ENOMEM shortly after this process closed a ring is tried again
// (iou_ring_memory_due). Returns the negotiated SQ entry count; errors only if
// every entry/flag combination fails.
fn iou_init_ring(ring &io_uring.Ring, cap u32, charged bool) !u32 {
	mut last := 0
	for entries in iou_ring_ladder {
		if entries > cap && entries != iou_ring_ladder.last() {
			continue
		}
		for {
			for flags in [
				io_uring.setup_single_issuer | io_uring.setup_defer_taskrun,
				io_uring.setup_single_issuer | io_uring.setup_coop_taskrun,
				0,
			]! {
				last = io_uring.queue_init(entries, ring, u32(flags))
				if last == 0 {
					return entries
				}
			}
			wait_ns := if entries == iou_ring_ladder.last() {
				i64(1_000_000_000)
			} else {
				250_000_000
			}
			if last != -C.ENOMEM || !iou_ring_memory_due(wait_ns) {
				break
			}
		}
	}
	if last == -C.ENOMEM && charged {
		return error('io_uring_setup failed for all ring entry/flag combinations (ENOMEM: ring memory counts against RLIMIT_MEMLOCK, raise `ulimit -l`)')
	}
	return error('io_uring_setup failed for all ring entry/flag combinations (${os.posix_get_error_msg(-last)})')
}

// iou_ring_closed_at is when this process last closed a ring (monotonic ns).
const iou_ring_closed_at = &core.Counter{}

fn iou_note_ring_closed() {
	stdatomic.store_i64(&iou_ring_closed_at.n, i64(time.sys_mono_now()))
}

// iou_ring_memory_due reports, 2 ms later, whether a set-up that failed with
// ENOMEM may do better now: the memory of a ring this process closed a moment
// ago, an earlier server's or the availability probe's, still counts against
// RLIMIT_MEMLOCK. The kernel gives it back about 20 ms after the close, later on
// a busy machine; `wait_ns` after it, this says no.
fn iou_ring_memory_due(wait_ns i64) bool {
	closed := stdatomic.load_i64(&iou_ring_closed_at.n)
	if closed == 0 || i64(time.sys_mono_now()) - closed > wait_ns {
		return false
	}
	time.sleep(2 * time.millisecond)
	return true
}

// iou_multishot_accept_supported reports whether the running kernel supports
// multishot accept (IORING_OP_ACCEPT + IORING_ACCEPT_MULTISHOT, kernel 5.19+).
// There is NO params.features bit for it and no way to probe the multishot
// *flavour* of accept (plain accept has been a supported opcode since 5.5), so
// the kernel release is the only reliable signal. Requesting multishot on an
// older kernel makes every accept SQE fail with -EINVAL, and the re-arm in
// handle_io_uring_accept would respin it forever, so this gate must be correct.
fn iou_multishot_accept_supported() bool {
	return iou_release_supports_multishot(os.uname().release)
}

// iou_release_supports_multishot parses a `uname -r` release string
// ("6.8.0-41-generic") and returns true for kernel >= 5.19. Split out so it can
// be unit-tested without a live kernel. A backported kernel that reports an
// older release simply falls back to single-shot accept: correct, only slower.
fn iou_release_supports_multishot(release string) bool {
	parts := release.split('.')
	if parts.len < 2 {
		return false
	}
	major := parts[0].int()
	minor := parts[1].int()
	return major > 5 || (major == 5 && minor >= 19)
}

// run_io_uring_backend spawns one shared-nothing worker per core, each owning
// its own ring + SO_REUSEPORT listener + connection pool.
//
// Limits parity with the epoll backend: max_request_bytes/header/body (413/431),
// max_connections (refused at accept), read_timeout_ms (from accept for the first
// request, so a silent connect is reaped too; a later partial request that stalls
// is reaped the same way), idle_timeout_ms (a keep-alive connection that sends no
// byte of its next request) and write_timeout_ms (a peer that stops reading
// mid-response) are all enforced by the per-worker sweep, which half-closes the
// connection silently (no 408 on this backend).
//
// It keeps the calling thread until Server.shutdown() has ended the workers, or
// returns at once when drain() or shutdown() came first. See
// server_io_uring_stop_linux.c.v.
pub fn run_io_uring_backend(srv Server, mut threads []thread) {
	// Worker count = the thread array new_server sized from config.workers (one
	// SO_REUSEPORT listener was created per worker, so server.listener_fds.len matches).
	num_workers := threads.len
	life := iou_begin(unsafe { &srv }, num_workers) or { return }
	// One ring size for every worker, from an even share of RLIMIT_MEMLOCK
	// where rings are charged to it.
	charged := iou_rings_charged()
	ring_cap := iou_ring_entries_cap(num_workers, charged)
	if ring_cap < io_uring.default_ring_entries {
		eprintln('io_uring: ${num_workers} rings of ${io_uring.default_ring_entries} SQ entries do not fit half of RLIMIT_MEMLOCK (`ulimit -l`); every worker starts at ${ring_cap} (fell back from ${io_uring.default_ring_entries})')
	}

	for i in 0 .. num_workers {
		// One SO_REUSEPORT listener per worker, all created in new_server so
		// Server.shutdown() can stop them all (worker 0 reuses socket_fd). The
		// kernel load-balances accepts across them; none is left un-accepted.
		// (Listeners aren't ring-bound, so they live on the main thread — only the
		// ring itself must stay on its worker thread.)
		// UDS has no SO_REUSEPORT group: listener_fds is then just [socket_fd]
		// and every worker arms its accept on that ONE shared listener (issue
		// #122 §5) — the modulo collapses to it.
		listener := srv.listener_fds[i % srv.listener_fds.len]
		if listener < 0 {
			eprintln('Failed to create listener for worker ${i}')
			exit(1)
		}
		threads[i] = spawn io_uring_worker_main(listener, i, ring_cap, charged, srv.handler,
			srv.make_state, srv.on_worker_start, srv.on_worker_stop, srv.limits, srv.active_conns,
			srv.inflight[i], life)
	}

	if srv.unix_socket_path != '' {
		println('listening on unix:${srv.unix_socket_path} (io_uring)')
	} else {
		println('listening on http://localhost:${srv.port}/ (io_uring)')
	}
	// Server is accepting (per-worker listeners + rings up); fire the one-shot
	// lifecycle hook on this (main) thread right before we block.
	if srv.after_server_start != unsafe { nil } {
		srv.after_server_start()
	}

	iou_end(srv, life, threads)
}
