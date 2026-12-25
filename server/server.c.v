module server

import socket
import time
import sync.stdatomic
import core
import tls

#include <signal.h>
#include "@VMODROOT/server/sigpipe_shim.h"
#include "@VMODROOT/core/libc_shim.h"

fn C.signal(sig int, handler voidptr) voidptr
fn C.vanilla_ignore_default_sigpipe() int

const max_thread_pool_size = core.max_thread_pool_size

// Limits is re-exported from `core` so the public config API stays ergonomic
// (`server.Limits{...}`). The real definition lives in `core` because the
// backend reads it too, and `core` is the leaf both sides depend on.
pub type Limits = core.Limits

// Server is a server with its listeners open: build it with new_server, serve
// with run(), end it with shutdown(), or only stop serving with drain(). Its
// fields are what new_server resolved
// from the ServerConfig: build it only with new_server (the zero Server has
// no listener).
pub struct Server {
pub:
	// port is the TCP port it listens on: the kernel's pick when
	// ServerConfig.port was 0. Meaningless with unix_socket_path.
	port int = 3000
	// io_multiplexing is the backend run() drives (IOBackend).
	io_multiplexing IOBackend = unsafe { IOBackend(0) }
	// socket_fd is the listening socket: the only one, except on io_uring
	// over TCP, where it is the first of listener_fds.
	socket_fd int
	// limits are the request and connection limits every worker enforces.
	limits     Limits
	tls_config &tls.Config = unsafe { nil } // nil ⇒ plain HTTP; set ⇒ HTTPS
	// Non-empty ⇒ the listener is an AF_UNIX stream socket at this filesystem
	// path (issue #122 §5) and `port` is meaningless. drain() unlinks it.
	unix_socket_path string
pub mut:
	// threads holds the worker threads run() spawns: its length is the
	// worker count (ServerConfig.workers).
	threads []thread = []thread{len: max_thread_pool_size, cap: max_thread_pool_size}
	// handler is the request handler (ServerConfig.handler).
	handler core.Handler = unsafe { nil }
	// Optional per-worker state; see ServerConfig. make_state runs once per worker
	// thread, its result reaches every handler call as the worker_state parameter.
	make_state fn () voidptr = unsafe { nil }
	// on_worker_start runs once per epoll, io_uring, kqueue or IOCP worker
	// (ServerConfig.on_worker_start).
	on_worker_start core.WorkerStartFn = unsafe { nil }
	// on_worker_stop runs once per epoll, io_uring, IOCP or poll worker, as
	// shutdown() ends it (ServerConfig.on_worker_stop).
	on_worker_stop core.WorkerStopFn = unsafe { nil }
	// Runs ONCE on the main thread the instant the server is accepting (all
	// listeners bound + workers spawned), right before run() blocks. See
	// ServerConfig.after_server_start / core.AfterStartFn.
	after_server_start core.AfterStartFn = unsafe { nil }
	// Per-worker in-flight request counters (one per worker, each on its own
	// cache line — written only by its worker, so no contention/false sharing).
	// A request counts while it runs and while it is parked on a watch.
	// drain() sums them to wait precisely.
	inflight []&core.Counter = []&core.Counter{len: max_thread_pool_size, init: &core.Counter{}}
	// Global count of open connections (incremented at accept, decremented at
	// close) — enforces max_connections. Touched per CONNECTION, not per request.
	active_conns &core.Counter = &core.Counter{}
	// Every listening socket the server accepts on. epoll uses one (socket_fd); the
	// io_uring backend uses one SO_REUSEPORT listener per worker, all created up
	// front in new_server so drain() can stop them ALL (not just worker 0's).
	listener_fds []int
	// Shared drain flag: the first drain() sets it, or listener_lost, so an
	// io_uring worker does not arm its accept again, and an IOCP acceptor stops;
	// and run() on IOCP does not start after it. The epoll and poll backends
	// stop accepting once the listener reports the shutdown (EPOLLHUP) or
	// accept() says that it is gone (socket.listener_gone).
	draining &core.Counter = &core.Counter{}
	// listeners are listener_fds, and which thread may close them
	// (socket.Listeners): on epoll the acceptor, and on io_uring and
	// poll the last worker to stop accepting, while run() has them, so no number
	// is freed under an accept (#163, #433). No acceptor of the other backends
	// holds its own yet: there drain() closes it.
	listeners &socket.Listeners = &socket.Listeners{}
	// life says whether run() has workers (life_new and the states after it),
	// where shutdown() can end them: everywhere but on kqueue.
	life &core.Counter = &core.Counter{}
	// stop_fd holds the eventfd that ends epoll's or io_uring's workers, or the
	// write end of the pipe that ends poll's, once life is life_serving, and -1
	// once shutdown() told them to (end_workers).
	stop_fd &core.Counter = &core.Counter{}
	// drain_fd holds 1 + the eventfd that tells io_uring's workers to stop
	// accepting, once run() was called.
	drain_fd &core.Counter = &core.Counter{}
	// Server push (vanilla#230): one mailbox per epoll, kqueue or IOCP worker
	// (empty on the other backends), opaque here and never freed (ConnHandles
	// may outlive the server). Its ring exists when
	// ServerConfig.push_mailbox_slots > 0; drain() signals .shutdown through it
	// either way.
	mailboxes []voidptr
	// push_watermark is the pending-write bound of a pushed connection
	// (ServerConfig.push_watermark_bytes; 0 = the default, 1 MiB).
	push_watermark int
}

// PushStats are the server's push counters, summed over its workers'
// mailboxes (push_stats).
pub struct PushStats {
pub:
	posted    u64 // posts enqueued
	full      u64 // posts refused because the mailbox was full
	delivered u64 // posts delivered to a wake fn
	stale     u64 // posts dropped: the connection was gone, or no longer subscribed, when its worker took them
}

// push_stats sums the push counters of every worker's mailbox (zero when the
// mailbox is off).
pub fn (s &Server) push_stats() PushStats {
	$if linux {
		return push_stats_linux(s.mailboxes)
	}
	$if darwin {
		return push_stats_darwin(s.mailboxes)
	}
	$if windows {
		return push_stats_windows(s.mailboxes)
	}
	return PushStats{}
}

// drain stops serving and leaves the workers alive: it stops every listener,
// so the kernel refuses NEW connections, then waits up to `grace_ms` for what
// is in flight. run() goes on blocking, timers and watches go on firing, and a
// client that is still connected is still answered. For an application that
// needs its workers after it has stopped accepting (a last write through their
// connections); otherwise call shutdown(), which drains first.
//
// When it returns, the listener is closed and its number free, and so is its
// unix_socket_path: whatever the grace, it waits for that close, microseconds.
// But when the acceptor is held (by after_server_start, for one, or on io_uring
// and poll, whose workers accept, by requests that came before), it waits a
// second and returns; the listener, which refuses clients by then, is closed
// once the acceptor is let go.
// An epoll listener is closed by the acceptor, woken by a shutdown(2) (#163:
// closed from here, its number could go to a new listener while that thread
// still called accept() on it), io_uring's and poll's by the last worker to
// stop accepting, for the same reason (#433), and the other backends' by drain()
// itself.
//
// Only the first drain() or shutdown() stops anything. A later one, or one
// made meanwhile, waits the same way, up to its own grace_ms.
//
// In flight includes a request PARKED on a watch (.suspend: an async DB query,
// an upstream call, a timer) until its continuation answers it, so size
// grace_ms for the slowest parked operation (DB or upstream timeout); a
// request parked for good (a stream that waits on a watch) holds the drain
// for the whole grace. A parked client that disconnects stops counting at
// once.
//
// A response still going out to a client that reads slowly is in flight too, on
// epoll and io_uring (not yet on kqueue, IOCP and poll: #422), until its last
// byte is handed to the kernel, whether it waits in the write buffer or is a
// file region (core.queue_file). A client that stops reading holds the drain
// for the whole grace, unless Limits.write_timeout_ms closes it first. So,
// there too, is the reply to a streamed upload (a body above 1 MiB), which goes out
// only once the whole body came; Limits.read_timeout_ms bounds one that stalls.
// What a ConnHandler has not written yet is not, unless its connection asks to
// be waited for (below): an HTTP/2 response that waits for its client's
// flow-control window.
//
// A subscribed connection (core.EventLoop.subscribe: an SSE stream, a
// WebSocket) is not parked: its wake fn gets .shutdown, and the drain waits
// for that delivery, not for the connection, nor for a client that is slow to
// read what the wake fn wrote. On epoll and kqueue the wake fn may ask for
// more: when it returns .suspend, the connection is in flight until it closes.
// So is a wait that did not park it (core.EventLoop.watch_fd_stream), while it
// is open.
//
// The drain is PRECISE: it sums the per-worker in-flight counters and returns
// the instant they all hit zero, so an idle server drains in ~milliseconds
// rather than waiting the whole grace. The counters are per-worker and each on
// its own cache line, so the per-request increment is uncontended and free on
// the hot path (measured: no throughput change). Idle keep-alive connections
// hold no in-flight work.
//
// Do NOT call it, shutdown() or `exit` inside a signal handler: the handler
// runs in async-signal context, on whichever thread the kernel interrupts, and
// none of them is async-signal-safe (a worker interrupted there would also
// spin here, unable to finish its own request). Let the handler only write(2)
// a byte to a pipe, and call them from an ordinary thread blocked on that pipe
// (see shutdown).
pub fn (s Server) drain(grace_ms int) {
	s.drain_for(grace_ms, end_wait_ms)
}

// drain_for is drain(), which waits for the listener's close up to
// `close_wait_ms` past the grace.
fn (s Server) drain_for(grace_ms int, close_wait_ms int) {
	sw := time.new_stopwatch()
	// Once only: by a second call the listeners' numbers may name other files
	// (a new server's listener), which it would shut down and close.
	if stdatomic.compare_and_swap_u64(unsafe { &u64(&s.draining.n) }, 0, 1) {
		s.stop_listening()
	}
	// Precise drain: poll the per-worker in-flight counters and return as soon
	// as they all reach zero (or the grace deadline elapses).
	for {
		ms := sw.elapsed().milliseconds()
		if !s.listeners.released() {
			if ms >= i64(grace_ms) + close_wait_ms {
				return
			}
		} else if ms >= grace_ms || s.in_flight() == 0 {
			return
		}
		time.sleep(time.millisecond)
	}
}

// shutdown ends the server: it drains (drain(), unless that was done), then
// ends the workers, and run() returns. Each worker closes its connections (an
// idle client sees the end, a subscription gets .closed) and its request-owned
// and clientless watches, and runs on_worker_stop. A request still in flight
// when `grace_ms` is over is cut. So is one that a connected client sends in
// the instant between the end of the drain, nothing in flight, and the end of
// the workers.
//
// true: nothing is left. false: something is, `grace_ms` plus a second after
// the call:
//   - a worker is held by a handler that has not returned. It ends by itself
//     once the handler returns, and run() with it; another shutdown() then
//     gives true. Called from a handler, shutdown() waits for that very
//     handler, and gives false;
//   - the backend's workers cannot be ended yet (kqueue): run()
//     does not return, only the process's exit ends them;
//   - on epoll, a connection that never sent a byte could not be found, and
//     stays open: they are listed in /proc, which is not mounted, or the
//     process is out of fds;
//   - on epoll, the program closed the listener's number itself: nothing wakes
//     the thread in run(), which never returns.
//
// Call it from an ordinary thread, never from a signal handler (see drain),
// and clean up after run(), not after shutdown(): the main thread leaves run()
// meanwhile, and its return ends the process. The way out on a signal:
//
//	spawn fn [srv, wake] () {
//		os.fd_read(wake.read_fd, 1) // a byte the SIGTERM handler wrote
//		if !srv.shutdown(2000) {
//			close_app(mut once)
//		}
//	}()
//	srv.run()
//	close_app(mut once)
//
// The `if` is not optional: without it a process with a held worker, or on a
// backend that cannot end them, never exits. And close_app ends the process
// itself, once: it takes a lock that it never gives back, cleans up, and calls
// exit(0). A held handler may return at any time, and run() with it, so both
// threads may get there; two exit() at once can crash a process on a glibc
// older than 2.41. See "Graceful Shutdown" in the README and
// examples/graceful_shutdown.
pub fn (s Server) shutdown(grace_ms int) bool {
	sw := time.new_stopwatch()
	// io_uring's and poll's workers accept themselves: one that a handler holds keeps the
	// listeners open, and must not keep the others from ending in time.
	mut close_wait_ms := end_wait_ms
	$if linux {
		if s.io_multiplexing != .epoll {
			close_wait_ms = 0
		}
	}
	s.drain_for(grace_ms, close_wait_ms)
	if !ends_workers(s.io_multiplexing) {
		return false
	}
	for {
		// Once only, by whichever call finds them serving.
		if stdatomic.compare_and_swap_u64(unsafe { &u64(&s.life.n) }, u64(life_serving),
			u64(life_ending)) {
			s.end_workers()
		}
		if s.listeners.released() {
			// Once only too. Before run(), which will find no listener to hold.
			if stdatomic.compare_and_swap_u64(unsafe { &u64(&s.life.n) }, u64(life_new),
				u64(life_ended)) {
				s.never_ran()
			}
			if stdatomic.load_i64(&s.life.n) == life_ended {
				// A connection nobody closed would still be counted.
				return stdatomic.load_i64(&s.active_conns.n) == 0
			}
		}
		if sw.elapsed().milliseconds() >= i64(grace_ms) + end_wait_ms {
			return false
		}
		time.sleep(time.millisecond)
	}
	return false
}

// listener_lost is what a backend calls, on any of its threads, when it can
// accept no more: the listener is gone, or the wait on it failed. After a
// drain() that is as it should be. Before one the server would go on, with its
// port closed, for the clients it has: it ends instead, as with shutdown(0), and
// run() returns, so that whoever runs the process can start it again.
fn listener_lost(srv voidptr) {
	s := unsafe { &Server(srv) }
	if !stdatomic.compare_and_swap_u64(unsafe { &u64(&s.draining.n) }, 0, 1) {
		return
	}
	eprintln('[server] the listener was lost, with no drain() or shutdown(): the server ends')
	s.stop_listening()
	if stdatomic.compare_and_swap_u64(unsafe { &u64(&s.life.n) }, u64(life_serving), u64(life_ending)) {
		s.end_workers()
	}
}

// end_wait_ms is how long past its grace drain() waits for the acceptor to
// close the listener, and shutdown() for the workers to end.
const end_wait_ms = 1000

// The states of Server.life.
const life_new = i64(0) // run() was not called yet
const life_serving = i64(1)
const life_ending = i64(2) // shutdown() told the workers to end
const life_ended = i64(3) // they have, or there will be none

// in_flight is the number of requests in flight, summed over the workers.
fn (s Server) in_flight() i64 {
	mut active := i64(0)
	for c in s.inflight {
		active += stdatomic.load_i64(&c.n)
	}
	return active
}

// stop_listening is the first drain()'s part: it says goodbye to the
// subscribed connections and stops every listener. The `draining` flag is set
// by now, so the accept-error completion of an io_uring listener observes it.
fn (s Server) stop_listening() {
	// Subscribed connections (vanilla#230) get .shutdown, to say goodbye; the
	// drain waits for those deliveries, not for the connections.
	$if linux || darwin || windows {
		signal_push_shutdown(s.mailboxes, s.inflight)
	}
	// io_uring's workers end their own accepts. (shutdown(2) would do, on TCP
	// only: on an AF_UNIX listener it completes no armed accept.)
	$if linux {
		if s.io_multiplexing == .io_uring {
			iou_signal_drain(s.drain_fd)
		}
	}
	// The socket file outlives the process unless removed. Before the listener
	// closes: from then on another server may own the path
	// (create_unix_server_socket also unlinks a stale one defensively).
	if s.unix_socket_path != '' {
		socket.unlink_socket_path(s.unix_socket_path)
	}
	s.listeners.shut()
}

// Certificates is unused: nothing reads ServerConfig.certificates (#287).
// Configure HTTPS with ServerConfig.tls_config instead, e.g.
// `tls.new_from_pem(cert_pem, key_pem)!`.
pub struct Certificates {
pub:
	cert_pem    []u8 // PEM certificate (chain); ignored, see Certificates
	key_pem     []u8 // PEM private key; ignored
	ca_cert_pem []u8 // PEM CA certificate; ignored
}

// ServerConfig configures new_server. Only `handler` is required; every
// other field has a working default: port 3000, the platform's backend, no
// timeouts, one worker per CPU.
pub struct ServerConfig {
pub:
	// port is the TCP port to listen on. 0 lets the kernel pick a free one,
	// which new_server reads back into Server.port. Ignored with
	// unix_socket_path.
	port int = 3000
	// io_multiplexing selects the backend (IOBackend). The zero value is the
	// platform's default: epoll on Linux, kqueue on macOS, IOCP on Windows.
	// new_server errors for one the platform does not have.
	io_multiplexing IOBackend = unsafe { IOBackend(0) }
	// unix_socket_path, when set, makes the server listen on an AF_UNIX stream
	// socket at this filesystem path INSTEAD of TCP (`port` is then ignored;
	// max length socket.max_unix_path). Local IPC: ≈3× lower RTT than TCP
	// loopback, filesystem permissions as access control. Works on the epoll,
	// io_uring (single shared listener across workers — no SO_REUSEPORT for
	// UDS), kqueue and IOCP (Windows 10 1803 and later) backends.
	unix_socket_path string
	// handler is THE request handler — one contract for every use case, with
	// every input as an explicit parameter (see core.Handler): it appends the
	// raw response to `response` and returns .done, parks the request on an fd
	// via event_loop.watch_fd(...) and returns .suspend (DB sockets, upstreams,
	// timers — Linux epoll/io_uring, macOS/kqueue and Windows/IOCP), or returns
	// .close to flush-and-drop the connection.
	handler core.Handler = unsafe { nil }
	// make_state opts into lock-free per-worker state: each worker calls
	// make_state ONCE (so the value is thread-local), then every handler call on
	// that worker receives it as the worker_state parameter. Used to give each
	// worker its own DB connection / reused render scratch — no shared pool, no
	// mutex.
	make_state fn () voidptr = unsafe { nil }
	// on_worker_start runs once per worker (after make_state, before the loop) to
	// arm CLIENTLESS background watches — e.g. a periodic timerfd that refreshes
	// per-worker state with no shared state and no extra thread. Linux (epoll,
	// with or without TLS, and io_uring), macOS/kqueue and Windows/IOCP. See
	// core.WorkerStartFn.
	on_worker_start core.WorkerStartFn = unsafe { nil }
	// on_worker_stop runs once per worker, on its thread, as the last thing it
	// does when shutdown() ends it: the counterpart of make_state. Linux (epoll,
	// with or without TLS, io_uring and poll) and Windows/IOCP, the backends that
	// shutdown() ends.
	// See core.WorkerStopFn.
	on_worker_stop core.WorkerStopFn = unsafe { nil }
	// after_server_start runs ONCE on the main thread the moment the server is
	// accepting connections (all listeners bound + listening, workers spawned),
	// right before run() blocks in its accept loop. A single process-level
	// lifecycle hook that works on EVERY backend (unlike on_worker_start). Use it
	// to log readiness, register in service discovery, write a PID/ready file,
	// notify a supervisor, or signal a channel in tests. See core.AfterStartFn.
	after_server_start core.AfterStartFn = unsafe { nil }
	// push_mailbox_slots > 0 gives every epoll, kqueue or IOCP worker a mailbox
	// of that many slots (rounded up to a power of two; ~280 B each: 4096 slots
	// are ~1.1 MiB per worker), through which any thread can post to a subscribed
	// connection (core.ConnHandle.post_wake / post_bytes, vanilla#230). 0 (the
	// default) = off: posts report .unsupported; subscriptions, wake_after,
	// .shutdown and .closed still work. The epoll, kqueue and IOCP backends,
	// with or without TLS.
	push_mailbox_slots int
	// push_watermark_bytes bounds what a subscribed connection may have
	// waiting to be sent after its wake fn ran: past it the connection is
	// closed (a subscriber that stopped reading). 0 = 1 MiB; at most
	// core.max_pending_write_bytes (8 MiB).
	push_watermark_bytes int
	// certificates is ignored: nothing reads it, so setting it without
	// tls_config serves plain HTTP (#287). Use tls_config.
	certificates Certificates
	// limits bounds request sizes, the connection count and the timeouts
	// (core.Limits); the zero value arms no timeout.
	limits Limits
	// tls_config, when set, serves HTTPS (e.g. tls.new_self_signed()); the
	// program must be built with `-d vanilla_tls`. The Linux epoll backend,
	// and the macOS kqueue and Windows IOCP ones (userspace TLS there: neither
	// has kTLS): new_server rejects it on io_uring, poll and a unix socket.
	tls_config &tls.Config = unsafe { nil }
	// workers sets how many worker threads THIS server runs. 0 (default) =
	// `VANILLA_WORKERS` env → `runtime.nr_cpus()` (the process-wide default). Set it
	// PER server instance when co-hosting two servers in one process so their worker
	// threads don't oversubscribe the cores: e.g. give the high-traffic plaintext
	// server most cores and a co-hosted TLS/secondary server a small pool, keeping
	// the total ≈ nr_cpus. The meaning is uniform across backends (count of worker
	// threads); the topology differs — epoll runs a central acceptor + `workers`
	// epoll loops, io_uring runs `workers` shared-nothing rings (one SO_REUSEPORT
	// listener each).
	workers int
}

// new_server validates `config` and opens the listeners; `run` starts serving.
// A listener it cannot open (port in use, not permitted, out of fds) is
// returned as an error whose code is the errno (WSAGetLastError() on Windows).
//
// On POSIX, if SIGPIPE still has its default action, new_server sets it to
// ignored, process-wide, as nginx does. sendfile(2) has no MSG_NOSIGNAL, so a
// file sent to a peer that reset the connection would otherwise raise SIGPIPE
// and end the whole process; ignored, the send fails with EPIPE and the
// worker closes that connection. A SIGPIPE handler the application installed
// before calling new_server is kept (it must not end the process). An ignored
// signal stays ignored across exec, so child processes (os.execute, popen)
// inherit it: one that relies on SIGPIPE's default action (`yes | head`)
// should restore it.
pub fn new_server(config ServerConfig) !Server {
	if config.handler == unsafe { nil } {
		return error('provide a handler')
	}
	// on_worker_start arms clientless background watches on the epoll worker's
	// reactor, the io_uring, the kqueue and the IOCP worker's (plain HTTP or
	// HTTPS); the poll backend does not run it.
	if config.on_worker_start != unsafe { nil } {
		$if linux {
			if config.io_multiplexing == .poll {
				return error('on_worker_start requires the epoll or the io_uring backend')
			}
		} $else $if darwin || windows {
			// kqueue or IOCP, the only backend here (checked below), runs it.
		} $else {
			return error('on_worker_start is only supported on the Linux epoll and io_uring, macOS kqueue and Windows IOCP backends')
		}
	}
	// Nor does a backend whose workers shutdown() cannot end yet run
	// on_worker_stop.
	if config.on_worker_stop != unsafe { nil } && !ends_workers(config.io_multiplexing) {
		return error('on_worker_stop is not supported on the macOS kqueue backend')
	}

	if config.unix_socket_path != '' {
		if config.tls_config != unsafe { nil } {
			return error('TLS over a unix socket is not supported')
		}
	}

	// Check the backend against the OS, and TLS against the backend. Nothing is
	// bound yet, so a rejected config leaves no listener behind. The zero
	// IOBackend is the platform default (epoll, kqueue, IOCP): no defaulting
	// happens here.
	io_multiplexing := config.io_multiplexing
	$if windows {
		if io_multiplexing != .iocp {
			return error('Windows only supports IOCP backend')
		}
		// The IOCP worker serves TLS (tls_windows.c.v): tls_config is accepted.
	} $else $if linux {
		$if vanilla_poll ? {
			if io_multiplexing !in [.epoll, .io_uring, .poll] {
				return error('Linux only supports the epoll, io_uring and poll backends')
			}
			if io_multiplexing == .poll && config.tls_config != unsafe { nil } {
				return error('TLS is not supported on the poll backend')
			}
		} $else {
			if io_multiplexing == .poll {
				return error('the poll backend requires building with `-d vanilla_poll`')
			}
			if io_multiplexing != .epoll && io_multiplexing != .io_uring {
				return error('Linux only supports epoll and io_uring backends')
			}
		}
		// TLS lives in the epoll worker only (backend_epoll/tls_conn_linux.c.v).
		// The io_uring backend never reads tls_config, so accepting it would
		// serve PLAINTEXT to a server configured for HTTPS (#156).
		if io_multiplexing == .io_uring && config.tls_config != unsafe { nil } {
			return error('TLS is not yet supported on the io_uring backend; use the epoll backend')
		}
	} $else $if darwin {
		if io_multiplexing != .kqueue {
			return error('macOS only supports kqueue backend')
		}
		// The kqueue worker serves TLS (tls_darwin.c.v): tls_config is accepted.
	}

	// Per-server worker count: config.workers when set (>0), else the process-wide
	// default (VANILLA_WORKERS → nr_cpus). This is the single source of truth for
	// this server's worker fan-out — it sizes the thread / in-flight-counter /
	// io_uring-listener arrays below, and every backend derives its worker count
	// from threads.len, so two co-hosted servers can split the cores independently.
	n_workers := if config.workers > 0 { config.workers } else { max_thread_pool_size }

	// The listeners are opened only now, once the config is valid, so a rejected
	// config leaves nothing bound. A listener failure (EADDRINUSE, EACCES,
	// EMFILE…) is returned to the caller after closing every listener already
	// opened: a leaked SO_REUSEPORT listener would take a share of the port's
	// connections and never accept them.
	socket_fd := if config.unix_socket_path != '' {
		socket.create_unix_server_socket(config.unix_socket_path)!
	} else {
		socket.create_server_socket(config.port)!
	}

	// port: 0 = ephemeral. The kernel picked a free port at bind time; read it back
	// ONCE so (a) the io_uring per-worker listeners below bind the SAME port and
	// actually join the SO_REUSEPORT group (each create_server_socket(0) would pick
	// a DIFFERENT port), and (b) Server.port tells every consumer — tests dialing
	// back, co-hosted servers, the startup banners — the real port. A UDS
	// listener has no port; the address is unix_socket_path.
	mut port := config.port
	if port == 0 && config.unix_socket_path == '' {
		port = socket.local_port(socket_fd)
		if port <= 0 {
			socket.close_socket(socket_fd)
			return error('could not resolve ephemeral port for listener fd ${socket_fd}')
		}
	}

	// Listeners the server will accept on. The first is always socket_fd. The
	// io_uring backend is shared-nothing with one SO_REUSEPORT listener PER worker,
	// so create the rest up front (worker 0 reuses socket_fd): then drain() can
	// stop them ALL, and there is no extra never-accepted listener. epoll and the
	// other backends accept on the single socket_fd.
	// For a UDS listener there is no SO_REUSEPORT group: every io_uring worker
	// arms its accept on the ONE shared listener (the kernel wakes one armed
	// accept per connection), so listener_fds stays [socket_fd].
	mut listener_fds := [socket_fd]
	$if linux {
		if io_multiplexing == .io_uring && config.unix_socket_path == '' {
			for _ in 1 .. n_workers {
				fd := socket.create_server_socket(port) or {
					for l in listener_fds {
						socket.close_socket(l)
					}
					return err
				}
				listener_fds << fd
			}
		}
	}

	// Server push mailboxes (vanilla#230): one per epoll, kqueue or IOCP worker,
	// built once the listeners are open, here so drain() can reach them;
	// never freed. With push_mailbox_slots = 0 one has no ring and no wake
	// (eventfd; EVFILT_USER on kqueue; a message to its port on IOCP) until its
	// worker's first subscription, only what drain() needs to deliver
	// .shutdown.
	mut mailboxes := []voidptr{}
	$if linux {
		if io_multiplexing == .epoll {
			mailboxes = new_push_mailboxes(n_workers, config.push_mailbox_slots)
		}
	}
	$if darwin || windows {
		mailboxes = new_push_mailboxes(n_workers, config.push_mailbox_slots)
	}

	// sendfile(2) has no MSG_NOSIGNAL: a write to a peer that reset the
	// connection raises SIGPIPE, whose default action kills the whole process.
	// Ignore it, unless the application set its own disposition (see the doc
	// comment above). Windows has no SIGPIPE; the shim is a no-op there.
	C.vanilla_ignore_default_sigpipe()

	return Server{
		port:               port
		io_multiplexing:    config.io_multiplexing
		socket_fd:          socket_fd
		unix_socket_path:   config.unix_socket_path
		handler:            config.handler
		make_state:         config.make_state
		on_worker_start:    config.on_worker_start
		on_worker_stop:     config.on_worker_stop
		after_server_start: config.after_server_start
		limits:             config.limits
		tls_config:         config.tls_config
		threads:            []thread{len: n_workers, cap: n_workers}
		inflight:           []&core.Counter{len: n_workers, init: &core.Counter{}}
		listener_fds:       listener_fds
		listeners:          socket.new_listeners(listener_fds)
		mailboxes:          mailboxes
		push_watermark:     config.push_watermark_bytes
	}
}
