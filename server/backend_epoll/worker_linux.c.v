module backend_epoll

import core
import epoll
import socket
import sync.stdatomic
import tls
import os
import time

#include <errno.h>
#include <sys/epoll.h>
#include <sched.h>
#include <sys/eventfd.h>
#include "@VMODROOT/core/libc_shim.h"

fn C.vanilla_read(fd int, buf voidptr, count u64) int

fn C.perror(s &char)
fn C.eventfd(initval u32, flags int) int
fn C.sleep(seconds u32) u32
fn C.close(fd int) int
// mask is a cpu_set_t* in <sched.h>; we hand it a raw u64 word array, so keep
// the binding untyped rather than model cpu_set_t (whose header typedef would
// clash with any V-side struct declaration).
fn C.sched_setaffinity(pid int, cpusetsize u64, mask voidptr) int

// maybe_pin_worker pins the calling worker thread to `cpu` when VANILLA_PIN_CPUS
// is set. Opt-in: pinning warms caches and stops migration on dedicated
// hardware, but can hurt on a shared box (a co-located load generator competing
// for the same core), so it is off by default. A failure (offline CPU, cgroup
// cpuset restriction) is non-fatal — the thread just stays schedulable anywhere.
fn maybe_pin_worker(cpu int) {
	if cpu < 0 || cpu >= 1024 || os.getenv('VANILLA_PIN_CPUS') == '' {
		return
	}
	mut set := [16]u64{} // CPU_SETSIZE/64 words → up to 1024 CPUs
	set[cpu / 64] |= u64(1) << u32(cpu % 64)
	C.sched_setaffinity(0, u64(sizeof(set)), voidptr(&set[0]))
}

// release_conn closes a connection: decrements the global active-connection
// count, then removes it from epoll (which closes the fd). Every
// connection-close site goes through here so max_connections accounting stays
// exact. Decrement FIRST: once the peer can observe the close, its slot is
// already free, so a client that reconnects on EOF is never refused by a
// count that has not caught up.
@[inline]
fn release_conn(epoll_fd int, fd int, active_conns &core.Counter) {
	stdatomic.add_i64(&active_conns.n, -1)
	epoll.remove_fd_from_epoll(epoll_fd, fd)
}

// (The request-serving cycle lives in async_linux.c.v — handle_readable /
// drain_requests / serve_conn — over the per-fd state in conn_state_linux.c.v.)

// Accept loop for the main epoll thread. Distributes new client connections to worker threads (round-robin).
// `conn_events` is the mask each new fd is registered with (see
// accept_events). Returns once the listener is gone.
fn handle_accept_loop(socket_fd int, drain_fd int, main_epoll_fd int, epoll_fds []int, limits core.Limits, active_conns &core.Counter, conn_events u32, queues []&BirthQueue) {
	mut next_worker := 0
	mut event := C.epoll_event{}
	// With accept-time births (EPOLLOUT in conn_events) the registration is
	// tagged, so the worker knows a connection's first event. Decided once.
	births := conn_events & u32(C.EPOLLOUT) != 0
	mut next_log := u64(0) // rate limit of the accept-pause notice

	for {
		// Wait for events on the main epoll fd (listening socket)
		num_events := C.epoll_wait(main_epoll_fd, &event, 1, -1)
		$if verbose ? {
			eprintln('[epoll] epoll_wait returned ${num_events}')
		}
		if num_events < 0 {
			if C.errno == C.EINTR {
				continue
			}
			C.perror(c'epoll_wait')
			return
		}

		if num_events > 1 {
			eprintln('More than one event in epoll_wait, this should not happen.')
			continue
		}

		if C.v_epoll_event_get_fd(&event) == drain_fd {
			return // Server.drain(): the listener's own event may never come (#481)
		}
		// A live listener never reports EPOLLHUP or EPOLLERR. Once it is shut
		// down (Server.shutdown), it reports EPOLLHUP on every wait: a TCP
		// listener stops listening, and an AF_UNIX one also reports EPOLLIN
		// while accept() fails with EAGAIN. Waiting again would spin (#163):
		// stop.
		if event.events & (u32(C.EPOLLHUP) | u32(C.EPOLLERR)) != 0 {
			return
		}

		if event.events & u32(C.EPOLLIN) != 0 {
			$if verbose ? {
				eprintln('[epoll] EPOLLIN event on listening socket')
			}
			for {
				// Accept new client connection (already non-blocking via accept4).
				client_conn_fd := socket.accept_client(socket_fd)
				$if verbose ? {
					println('[epoll] accept() returned ${client_conn_fd}')
				}
				if client_conn_fd < 0 {
					err := C.errno
					// Check for EAGAIN or EWOULDBLOCK, usually represented by errno 11.
					if err == C.EAGAIN || err == C.EWOULDBLOCK {
						$if verbose ? {
							println('[epoll] No more incoming connections to accept (EAGAIN/EWOULDBLOCK)')
						}
						break // No more incoming connections; exit loop.
					}
					if socket.accept_starved(err) {
						// Out of fds (or socket buffers, or memory). Retrying now
						// would spin: the connection stays in the backlog, and on a
						// full fd table accept4 fails like this even with nothing
						// pending (#256). Pause, then go back to epoll_wait, which
						// blocks unless a client is waiting.
						next_log = socket.note_accept_pause(err, next_log)
						time.sleep(socket.accept_pause)
						break
					}
					if socket.listener_gone(err) {
						// Shut down after epoll_wait returned (EINVAL: a TCP
						// listener, by Server.shutdown), or closed behind the
						// server's back: the number is free, or already names
						// another file. Stop.
						return
					}
					eprintln(@LOCATION)
					C.perror(c'Accept failed')
					continue
				}
				// Enforce max_connections: refuse (close immediately) once at the cap.
				if limits.max_connections > 0
					&& stdatomic.load_i64(&active_conns.n) >= i64(limits.max_connections) {
					socket.close_socket(client_conn_fd)
					continue
				}
				// A tagged registration needs the fd below epoll.accept_tag; one
				// that high only exists if nr_open was raised past 2^30. Refuse it
				// rather than mistake its events for another fd's.
				if client_conn_fd >= epoll.accept_tag {
					socket.close_socket(client_conn_fd)
					continue
				}
				// Disable Nagle so small responses are not delayed.
				socket.set_tcp_nodelay(client_conn_fd)
				// Distribute client connection to worker threads (round-robin)
				epoll_fd := epoll_fds[next_worker]
				worker := next_worker
				next_worker = (next_worker + 1) % epoll_fds.len
				$if verbose ? {
					eprintln('[epoll] Adding client fd ${client_conn_fd} to worker epoll fd ${epoll_fd}')
				}
				// Count it BEFORE registering: once the fd is in the worker's epoll
				// set the worker can close it (and decrement) at any moment — with
				// the accept-time EPOLLOUT edge that is immediate — so counting
				// after the ADD could briefly undercount and over-admit.
				stdatomic.add_i64(&active_conns.n, 1)
				if !births {
					// Tagged too: the worker tells a connection's events from those
					// of an app's fd left in its epoll (event_tagged) with births
					// off as well, at no cost — the same epoll_ctl.
					if epoll.add_fd_to_epoll_tagged(epoll_fd, client_conn_fd, conn_events) < 0 {
						stdatomic.add_i64(&active_conns.n, -1)
						socket.close_socket(client_conn_fd)
					}
					continue
				}
				// A worker is told about the connection through its birth queue
				// instead of an EPOLLOUT edge (which would wake it once more per
				// connection); the entry's close_seq is read BEFORE the fd is
				// registered (see BirthQueue). A full queue falls back to EPOLLOUT.
				mut q := queues[worker]
				queued := q != unsafe { nil } && q.has_room()
				seq := if queued { stdatomic.load_u64(&q.close_seq) } else { u64(0) }
				events := if queued { client_in() } else { conn_events }
				if epoll.add_fd_to_epoll_tagged(epoll_fd, client_conn_fd, events) < 0 {
					stdatomic.add_i64(&active_conns.n, -1)
					socket.close_socket(client_conn_fd)
					continue
				}
				if queued {
					q.push(client_conn_fd, seq, time.sys_mono_now())
				}
			}
		}
	}
}

// The epoll worker, for plain HTTP and HTTPS alike (tls_cfg nil or set):
// owns the per-fd connection state table (persistent buffers, cross-edge
// reads, EPOLLOUT writes), plus the watch registry that resumes parked
// requests when a watched fd fires. ONE worker, ONE handler contract: a
// handler that never suspends just appends and returns .done, so the only
// extra hot-path cost over the old synchronous-only worker is a per-event
// `watches[fd].active` load. TLS adds its handshake and record I/O per
// connection (tls_conn_linux.c.v); every other part of the worker serves both.
@[direct_array_access; manualfree]
fn process_events_plain(worker_id int, epoll_fd int, handler core.Handler, make_state fn () voidptr, on_worker_start core.WorkerStartFn, limits core.Limits, counter &core.Counter, active_conns &core.Counter, listen_port int, listen_uds bool, births_q &BirthQueue, mbox &Mailbox, push_watermark int, tls_cfg &tls.Config, stop_fd int, stop &core.Counter, on_worker_stop core.WorkerStopFn) {
	maybe_pin_worker(worker_id)
	// Build THIS worker's per-thread state once (e.g. its own DB connection);
	// every handler call on this worker receives it as the worker_state parameter.
	mut state := voidptr(unsafe { nil })
	if make_state != unsafe { nil } {
		state = make_state()
	}
	mut reactor := Reactor{
		watches: []WatchEntry{len: conn_table_min}
	} // flat fd-indexed table of parked requests (grows by doubling)
	// This worker can hand a connection over to another protocol's state machine
	// (the conn-mode seam, issue #136): handlers upgrade via core.queue_takeover.
	core.enable_takeover()
	mut events := [socket.max_connection_size]C.epoll_event{}
	mut st := new_plain_state()
	st.inflight = counter // parked requests count toward the shutdown drain (park_conn)
	st.active_conns = active_conns
	st.tls_cfg = tls_cfg // HTTPS: every connection starts with its handshake
	st.reactor = unsafe { &reactor }
	reactor.st = unsafe { &st }
	// Arm clientless background watches (timerfd refresh, signalfd, ...) on THIS
	// worker's loop, once, before serving. client_fd = -1 makes the watch + its
	// continuation take the clientless path (no conn, scratch buffer).
	if on_worker_start != unsafe { nil } {
		mut startup_loop := core.EventLoop{
			client_fd: -1
			loop_fd:   epoll_fd
			reactor:   unsafe { voidptr(&reactor) }
			register:  register_watch
		}
		on_worker_start(state, mut startup_loop)
		// No request is being answered: a takeover queued here would be
		// installed on this worker's first connection.
		if _ := core.take_queued_takeover() {
		}
	}
	// This worker can stream file bodies with sendfile(2): let handlers hand a
	// file off via core.queue_file instead of copying it through write_buf.
	// Enabled after on_worker_start, which is no handler call: queue_file
	// answers false there, where a region it took would follow the first
	// response this worker serves (#411).
	core.enable_sendfile()
	// Only run the clock and the timeout sweep if a deadline is actually
	// configured (sweep_interval_ms is 0 when read, write and idle are all off).
	sweep_ms := limits.sweep_interval_ms()
	sweep_on := sweep_ms > 0
	sweep_ns := u64(sweep_ms) * 1_000_000
	st.read_ns = if limits.read_timeout_ms > 0 {
		u64(limits.read_timeout_ms) * 1_000_000
	} else {
		0
	}
	st.idle_ns = u64(limits.idle_ms()) * 1_000_000
	st.park_ns = if limits.park_timeout_ms > 0 {
		u64(limits.park_timeout_ms) * 1_000_000
	} else {
		0
	}
	st.listen_port = listen_port
	st.listen_uds = listen_uds
	st.births_q = births_q
	// Subscriptions (push_linux.c.v): the mailbox (posts, when its ring is on,
	// and the shutdown signal) and the pending-write bound of a pushed
	// connection.
	st.mbox = mbox
	st.posts = mbox != unsafe { nil } && mbox.slots.len > 0
	st.push_watermark = if push_watermark > 0 && push_watermark < core.max_pending_write_bytes {
		push_watermark
	} else if push_watermark > 0 {
		core.max_pending_write_bytes
	} else {
		push_default_watermark
	}
	if st.posts {
		// Producers wake this worker through its eventfd (mailbox_post), and
		// so does Server.shutdown() (mailbox_signal_shutdown). With posts off
		// the first subscription arms it (subscribe_conn).
		st.mbox_armed = st.mbox.arm(epoll_fd)
		if !st.mbox_armed {
			exit(1)
		}
	}
	// With a read or idle timeout on, every connection gets its state and a
	// deadline without having to speak (conn_birth): from births_q, with its
	// accept time, or — when the queue was full, or its first event comes
	// before its entry is drained — at its first event, with the batch clock
	// (the EPOLLOUT edge accept then registered the fd for, see accept_events).
	births := st.read_ns != 0 || st.idle_ns != 0
	if st.births_q != unsafe { nil } {
		// The accept thread's wake-up for this worker when it sleeps (push).
		if epoll.add_fd_to_epoll(epoll_fd, st.births_q.wake_fd, u32(C.EPOLLIN) | u32(C.EPOLLET)) < 0 {
			exit(1) // without it a sleeping worker could never learn of a silent connection
		}
	}
	// Adaptive epoll_wait timeout (busy-poll hybrid). After a wait that returned
	// events, poll again with timeout 0: under sustained load the next batch is
	// usually already queued, so we skip the block→wake scheduler round-trip that
	// a blocking epoll_wait pays per iteration. An EMPTY poll drops straight back
	// to a blocking wait (until the next sweep is due — at most sweep_ms — while
	// a deadline is armed; with a birth queue, one grace wait of sweep_ms; then
	// -1 = sleep until the next event), so an idle worker burns zero CPU — it
	// only ever spins while there is work to do.
	mut hot := false
	if epoll.add_fd_to_epoll(epoll_fd, stop_fd, u32(C.EPOLLIN)) < 0 {
		exit(1) // without it Server.shutdown() could never end this worker
	}
	// rested: the last grace wait ran out with no event, no birth and no
	// signal, so the next wait may be announced and have no timeout.
	mut rested := false
	mut announced := false // this wait was announced to the accept thread (birth_queue_pending)
	for {
		mut grace := false
		mut wait_ms := if hot {
			0
		} else if sweep_on && st.parked > 0 {
			rested = false // a quiet stretch starts once nothing is armed
			// The end-of-batch check below keeps next_sweep ahead of st.now
			// whenever a deadline is armed; +1 rounds the ms up.
			if st.next_sweep > st.now { int((st.next_sweep - st.now) / 1_000_000) + 1 } else { 0 }
		} else if st.births_q != unsafe { nil } {
			if !rested {
				// Just went quiet: one bounded look first (a queued connection is
				// born at the next pass), so connection churn does not pay the
				// eventfd wake-up of a sleeping worker.
				grace = true
				sweep_ms
			} else if birth_queue_pending(mut st.births_q) {
				0 // entries arrived while deciding to sleep: take them now
			} else {
				// Quiet for a whole interval: sleep until the next event. The
				// accept thread wakes this worker through its eventfd when it
				// queues a connection (birth_queue_pending announced the sleep).
				announced = true
				-1
			}
		} else {
			-1 // nothing armed: sleep until the next event
		}
		if st.timers.len > 0 && wait_ms != 0 {
			// A park deadline or wake_after timer is armed: block no longer than
			// until the earliest is due (park_deadline_linux.c.v). Such a wait is
			// not a finished grace wait; an announced sleep stays announced (at
			// worst the accept thread writes the eventfd once more).
			park_ms := st.park_wait_ms()
			if wait_ms < 0 || park_ms < wait_ms {
				wait_ms = park_ms
				grace = false
			}
		}
		// Posts (mailbox_linux.c.v): announce every wait that may block, then
		// look at the ring once more: a post published before the announcement
		// is seen here, one published after it writes the eventfd.
		mut mbox_announced := false
		if st.posts && wait_ms != 0 {
			if st.mbox.announce() {
				wait_ms = 0
				grace = false
			} else {
				mbox_announced = true
			}
		}
		mut num_events := C.epoll_wait(epoll_fd, &events[0], socket.max_connection_size,
			wait_ms)
		if num_events < 0 {
			hot = false
			if C.errno != C.EINTR {
				C.perror(c'epoll_wait')
				break
			}
			// Interrupted (e.g. a GC stop-the-world signal): an empty batch. It
			// still reads the clock and reaches the sweep check below, so a
			// steady stream of signals cannot postpone the sweep forever. Not
			// a finished grace wait.
			num_events = 0
			grace = false
		}
		if announced {
			stdatomic.store_u64(&st.births_q.sleeping, 0)
			announced = false
		}
		if mbox_announced {
			stdatomic.store_u64(&st.mbox.sleeping, 0)
		}
		// The batch clock: one read per iteration, reused by every deadline,
		// while a Limits timeout or a park deadline is armed. A deadline armed
		// in this batch reads the clock itself (arm_park_timer), so with none
		// armed here none can be due after it.
		parks_due := st.timers.len > 0
		if sweep_on || parks_due {
			st.tick()
		}
		st.batch_seq = st.close_seq // closes from here on are in this batch (closed_in_batch)
		reactor.batch++ // watches ADDed from here on are in this batch (WatchEntry.added)
		if st.births_q != unsafe { nil } {
			// Connections the accept thread queued: born now, with their accept
			// time, before their first events below are handled. Any event or
			// birth ends a quiet stretch; a grace wait that ran out ends it rested.
			born := drain_births(mut st)
			if num_events > 0 || born > 0 {
				rested = false
			} else if grace {
				rested = true
			}
		}
		if st.posts {
			// Posts published so far, delivered between client bursts (one
			// atomic load when there are none).
			drain_mailbox(mut reactor, epoll_fd, limits, counter, active_conns, mut st, state,
				stop)
		}
		hot = num_events > 0
		for i in 0 .. num_events {
			// Server.shutdown() ended the server (signal_stop). Looked at before
			// every event, not every batch: a batch of slow handlers would run
			// long past the grace.
			if stdatomic.load_i64(&stop.n) < 0 {
				break
			}
			fd := epoll.event_fd(events[i])
			mut ev := events[i].events
			// A watched external fd became ready → run its continuation (a parked
			// request resume, or a clientless background watch like a refresh
			// timerfd). `reactor.armed` is the pure-sync fast path: until the
			// first watch is ever armed, this is one predictable bool test.
			if reactor.armed && fd < reactor.watches.len && reactor.watches[fd].active {
				if reactor.watches[fd].added == reactor.batch {
					// The watch ADDed this fd earlier in this batch, so the
					// number was not in the epoll set when the batch was
					// collected: this event describes a file that is gone (closed
					// — by the runtime or the app — and its number reused).
					// Routed on, it would run the new owner's continuation with
					// the old mask: "your fd hung up", or a read of an fd that is
					// not ready. Or fd is a connection whose request parked on its
					// own socket earlier in this batch (#440, #449): the watch's
					// MOD looked at the socket again, so what is ready for it comes
					// with the next wait, and what is not is served when the watch
					// ends.
					continue
				}
				if !epoll.event_tagged(events[i]) {
					on_watch_ready(handler, mut reactor, epoll_fd, fd, ev, limits, counter,
						active_conns, mut st, state)
					continue
				}
				// A registration of the accept thread's: a watch's never carries
				// the tag (register_watch ADDs and MODs the plain fd). So the
				// app closed the watched fd under its slot, and the number is a
				// new connection's (#342). Handed to the watch, its first event
				// ran the old continuation with the client's socket as ready_fd,
				// and the request behind that spent edge was never read. Retire
				// the slot and serve the event as the connection's, below.
				reactor.retire_stale(epoll_fd, fd)
			}
			// fd's state, looked up ONCE per event and handed to the handlers.
			mut cs := unsafe { &ConnState(nil) }
			if fd < st.conns.len {
				cs = st.conns[fd]
			}
			if unsafe { cs == nil } {
				if st.births_q != unsafe { nil } && fd == st.births_q.wake_fd {
					// The accept thread queued a connection while this worker
					// slept: reset the eventfd (drain_births above took the entry).
					mut n := u64(0)
					C.vanilla_read(fd, &n, 8)
					continue
				}
				if st.mbox_armed && fd == st.mbox.wake_fd {
					// A producer posted while this worker waited (drain_mailbox
					// takes the posts), or Server.shutdown() signalled.
					on_mailbox_wake(mut reactor, epoll_fd, limits, counter, active_conns, mut
						st, state)
					continue
				}
				if st.closed_in_batch(fd) {
					// Closed earlier in this batch — a client, or a watch fd torn
					// down with it: this event describes the registration that
					// close removed (accept may already have reused the number,
					// for a connection whose own first event arrives with a later
					// wait). Handled, it released the closed connection a second
					// time, or built a zombie on the number. Nothing to do.
					continue
				}
				// No state yet, and active watch fds were routed above. Accept
				// registers every connection TAGGED (epoll.add_fd_to_epoll_tagged).
				// With births on it is born before it speaks: from births_q at the
				// top of this iteration, or by its first report here (queued too
				// late for this pass, or queue full, so registered for EPOLLOUT,
				// which a new socket reports at once, even when the peer already
				// reset or half-closed it). With births off its first event gives
				// it its state below (handle_readable).
				if !epoll.event_tagged(events[i]) {
					if fd == stop_fd {
						continue // signal_stop: seen below
					}
					// Not an accept registration: an app's fd that a finished watch
					// left registered, level-triggered (a pooled connection kept
					// open after .done, or one a continuation stepped away from).
					// Never served as a connection — its zombie state would read
					// the app's bytes, answer into them and later close the fd.
					// Detach it (never close it: the app owns it) so it cannot
					// spin the worker: it would report again on every wait. Its
					// next watch_fd adds it back (register_watch falls back to ADD)
					// and a level-triggered fd then reports its readiness again.
					// Only an OPEN fd that is not a socket accepted on the listener
					// is detached. A closed one has no registration left: a DEL
					// could only hit a connection accept reused the number for in
					// between. An accepted socket is kept: the number was reused,
					// and its own tagged event follows.
					if st.leftover_fd(fd) {
						epoll.detach_fd_from_epoll(epoll_fd, fd)
					}
					continue
				}
				if births {
					// A tagged event on an fd with no state, not closed in this
					// batch: the connection's first report (its birth-queue entry,
					// if any, then finds it born).
					cs = conn_birth(fd, st.now, mut st)
					// Born, with nothing to write: skip the EPOLLOUT half. Read on
					// EPOLLIN (the request often arrives with the connection, and
					// under EPOLLET a skipped edge is never reported again) and on
					// EPOLLHUP/EPOLLERR too (the recv sees the EOF or the error and
					// closes). The fd stays registered for EPOLLOUT until its next
					// event: that one carries EPOLLOUT too, and handle_writable_plain
					// drops it (a spurious wake). Leaving it until then, after this
					// read drained the socket, never re-queues an edge, and a
					// connection closed before its next event never pays a MOD.
					ev = if ev & (u32(C.EPOLLIN) | u32(C.EPOLLHUP) | u32(C.EPOLLERR)) != 0 {
						u32(C.EPOLLIN) | (ev & u32(C.EPOLLRDHUP))
					} else {
						0
					}
				}
			}
			if ev & (u32(C.EPOLLHUP) | u32(C.EPOLLERR)) != 0 {
				on_hangup(mut reactor, epoll_fd, fd, ev, cs, active_conns, mut st)
				continue
			}
			if ev & u32(C.EPOLLOUT) != 0 {
				on_writable(handler, mut reactor, epoll_fd, fd, ev, cs, limits, counter, active_conns, mut
					st, state)
				continue
			}
			if ev & u32(C.EPOLLIN) != 0 {
				handle_readable(handler, mut reactor, epoll_fd, fd, ev, cs, limits, counter, active_conns, mut
					st, state)
			}
		}
		if stdatomic.load_i64(&stop.n) < 0 {
			break
		}
		// Timers due (as of the batch clock): parks whose deadline passed get
		// their continuation, wake_after timers their wake fn, with the
		// timeout reason.
		if parks_due && st.timers.len > 0 && st.timers[0].at <= st.now {
			fire_timers(handler, mut reactor, epoll_fd, limits, counter, active_conns, mut st,
				state, stop)
		}
		// After handling this batch (or a timeout wake with num_events == 0),
		// reap any connection whose read/write/idle deadline has passed — at most
		// once per sweep interval, so a busy worker does not walk its connection
		// table after every batch.
		if sweep_on && st.parked > 0 && st.now >= st.next_sweep {
			sweep_timeouts(epoll_fd, active_conns, mut st)
			st.next_sweep = st.now + sweep_ns
		}
		// .flushed and .closed, for the connections they came due for in this
		// iteration, before the next wait.
		if st.has_notes
			&& run_notes(mut reactor, epoll_fd, limits, counter, active_conns, mut st, state, stop) {
			hot = true
		}
	}
	end_worker(mut reactor, epoll_fd, limits, counter, active_conns, mut st, state, on_worker_stop)
}

// on_hangup handles a client event that carries EPOLLHUP or EPOLLERR: the
// connection failed, or both its sides have ended. In a staged close
// (close_drained) the second is what it waits for, and what the client sent before
// its end is read first: closed with that unread, the connection is reset.
@[noinline]
fn on_hangup(mut reactor Reactor, epoll_fd int, fd int, ev u32, known &ConnState, active_conns &core.Counter, mut st PlainState) {
	mut cs := unsafe { known }
	if unsafe { cs != nil } && cs.fin_sent && ev & u32(C.EPOLLERR) == 0 {
		cs.fin = true
		discard_while_closing(epoll_fd, fd, active_conns, mut st, mut cs)
		return
	}
	close_client(mut reactor, epoll_fd, fd, active_conns, mut st) // tears any watch down first
}

// on_writable handles a client event that carries EPOLLOUT: the writable half
// (handle_writable_plain), then the readable one. The worker's in-flight count
// is held across both: the last bytes of a response end its own count
// (end_write_wait), with the close that follows them, or the request that
// waited behind its file, still to do.
@[noinline]
fn on_writable(h core.Handler, mut reactor Reactor, epoll_fd int, fd int, ev u32, known &ConnState, limits core.Limits, counter &core.Counter, active_conns &core.Counter, mut st PlainState, state voidptr) {
	stdatomic.add_i64(&counter.n, 1)
	defer {
		stdatomic.add_i64(&counter.n, -1)
	}
	if !handle_writable_plain(epoll_fd, fd, known, active_conns, mut st) {
		return // connection closed — skip the EPOLLIN half of this event
	}
	mut cs := unsafe { known }
	// What held the connection is out (send_file_first): serve what waited behind
	// it now, as if the client had spoken; no edge reports bytes already read.
	resumed := cs.held && cs.write_off >= cs.write_buf.len && cs.file_remaining <= 0
	if resumed {
		cs.held = false
	}
	if resumed || ev & u32(C.EPOLLIN) != 0 {
		handle_readable(h, mut reactor, epoll_fd, fd, ev, cs, limits, counter, active_conns, mut st,
			state)
	}
}

// run_epoll_backend is the Linux epoll backend behind Server.run (call that
// instead): the calling thread accepts and hands each connection round-robin
// to one epoll loop per worker thread (threads.len), serving plain HTTP or,
// with tls_config, HTTPS. It prints the listening line and calls
// after_server_start, then blocks: once the listener is gone it closes it, or
// leaves it to Server.shutdown() (`listener`, which the caller holds:
// socket.Listeners.hold), calls listener_lost(server), which ends the server if
// nobody else did, and after signal_stop(stop) it joins the workers (each runs
// on_worker_stop) and returns. exit(1) when the epoll or eventfd
// setup fails.
pub fn run_epoll_backend(socket_fd int, handler core.Handler, make_state fn () voidptr, on_worker_start core.WorkerStartFn, after_server_start core.AfterStartFn, port int, limits core.Limits, inflight []&core.Counter, active_conns &core.Counter, listener &socket.Listeners, tls_config &tls.Config, mailboxes []voidptr, push_watermark int, drain_fd int, stop &core.Counter, on_worker_stop core.WorkerStopFn, listener_lost fn (voidptr), server voidptr, mut threads []thread) {
	stop_fd := int(stdatomic.load_i64(&stop.n))
	// Create main epoll instance
	// the function of the main_epoll_fd is to monitor the listening socket for incoming connections
	// then distribute them to worker threads
	main_epoll_fd := epoll.create_epoll_fd()
	if main_epoll_fd < 0 {
		socket.close_socket(socket_fd)
		exit(1)
	}

	if epoll.add_fd_to_epoll(main_epoll_fd, socket_fd, u32(C.EPOLLIN)) < 0
		|| epoll.add_fd_to_epoll(main_epoll_fd, drain_fd, u32(C.EPOLLIN)) < 0 {
		socket.close_socket(socket_fd)
		socket.close_socket(main_epoll_fd)
		exit(1)
	}

	// the function of this epoll_fds array is to hold epoll fds for each worker thread
	// they are used to distribute client connections among worker threads
	// One worker epoll fd per worker thread. threads was sized by new_server from
	// config.workers (default nr_cpus), so its length is this server's worker count.
	mut epoll_fds := []int{len: threads.len, cap: threads.len}
	// One birth queue per worker, only when accept-time births are on (see
	// BirthQueue).
	queue_births := accept_events(limits) & u32(C.EPOLLOUT) != 0
	mut queues := []&BirthQueue{len: threads.len, init: unsafe { nil }}
	if queue_births {
		for i in 0 .. threads.len {
			queues[i] = &BirthQueue{
				wake_fd: C.eventfd(0, C.EFD_NONBLOCK | C.EFD_CLOEXEC)
			}
			if queues[i].wake_fd < 0 {
				C.perror(c'eventfd')
				exit(1)
			}
		}
	}
	// The listener's own address (once, here): a worker never detaches a
	// socket accepted on it (PlainState.leftover_fd).
	listen_family, listen_port, _ := sock_local(socket_fd)
	listen_uds := listen_family == C.AF_UNIX

	unsafe { epoll_fds.flags.set(.noslices | .noshrink | .nogrow) }
	// This thread's own copy of the handles, to join: `threads` is in the
	// caller's Server, which may be gone by then (a server run by a spawned
	// thread, after a shutdown() that gave up).
	mut workers := []thread{len: threads.len, cap: threads.len}
	for i in 0 .. threads.len {
		epoll_fds[i] = epoll.create_epoll_fd()
		if epoll_fds[i] < 0 {
			C.perror(c'epoll_create1')
			for j in 0 .. i {
				socket.close_socket(epoll_fds[j])
			}
			socket.close_socket(main_epoll_fd)
			socket.close_socket(socket_fd)
			exit(1)
		}

		counter := inflight[i] // this worker's own in-flight counter
		// The worker's mailbox (new_mailbox): posts, and the shutdown signal.
		mbox := if i < mailboxes.len {
			unsafe { &Mailbox(mailboxes[i]) }
		} else {
			unsafe { &Mailbox(nil) }
		}
		threads[i] = spawn process_events_plain(i, epoll_fds[i], handler, make_state,
			on_worker_start, limits, counter, active_conns, listen_port, listen_uds, queues[i],
			mbox, push_watermark, tls_config, stop_fd, stop, on_worker_stop)
		workers[i] = threads[i]
	}

	if tls_config != unsafe { nil } && threads.len > 1 && !tls.parallel_crypto() {
		// Correct either way (the shim serializes calls into Mbed TLS), but the
		// workers take turns in the crypto library: say how to lift that.
		eprintln('[tls] Mbed TLS was built without MBEDTLS_THREADING_C: the ${threads.len} TLS workers take turns in the crypto library (handshakes, and record crypto without kTLS). Build Mbed TLS with MBEDTLS_THREADING_C and MBEDTLS_THREADING_PTHREAD to run it in parallel.')
	}
	scheme := if tls_config != unsafe { nil } { 'https' } else { 'http' }
	println('listening on ${scheme}://localhost:${port}/')
	// Server is accepting (listener + workers up); fire the one-shot lifecycle hook
	// on this (main) thread right before we block in the accept loop.
	if after_server_start != unsafe { nil } {
		after_server_start()
	}
	handle_accept_loop(socket_fd, drain_fd, main_epoll_fd, epoll_fds, limits, active_conns, accept_events(limits),
		queues)
	socket.close_socket(main_epoll_fd)
	listener.release()
	listener_lost(server)
	end_workers(stop_fd, workers, epoll_fds, queues, active_conns)
	unsafe {
		workers.free()
		epoll_fds.free()
		queues.free()
	}
}

// accept_events is the epoll mask a freshly accepted fd is registered with.
// Workers create per-connection state lazily, on the fd's first event, and
// their deadline sweeps only see connections that have state — so with plain
// EPOLLIN|EPOLLET a peer that never sends a byte (or a TLS client stuck
// before its ClientHello) is invisible to the worker and is never reaped.
// When a deadline must start at accept (read_timeout_ms, or an idle budget),
// the fd is also registered for EPOLLOUT: a new socket is writable at once,
// so the kernel queues exactly one event on ADD and the worker learns about
// the connection immediately. The registration is tagged
// (epoll.add_fd_to_epoll_tagged), and the worker treats that first tagged
// EPOLLOUT on an fd without state as the connection's birth: the worker
// creates the state and arms the deadline, with no syscall (an HTTPS
// connection's session comes with its first EPOLLIN, the ClientHello). A
// worker is told through its BirthQueue instead (registered with
// EPOLLIN|EPOLLET, tagged), so this mask is only its fallback when the queue is
// full. With no timeouts the mask is unchanged and nothing is tagged, so the
// default path pays nothing.
fn accept_events(limits core.Limits) u32 {
	if limits.read_timeout_ms > 0 || limits.idle_ms() > 0 {
		return client_in() | u32(C.EPOLLOUT)
	}
	return client_in()
}
