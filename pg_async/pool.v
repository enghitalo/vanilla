module pg_async

import tls
import time
import transport

// rollback_timeout bounds the wait for the ROLLBACK release() queues: a
// server that does not answer one within it is treated as lost, and the
// connection is re-dialed.
const rollback_timeout = u64(5 * time.second)

// PgPool is a per-worker pool of PostgreSQL connections. Each worker owns its
// own pool — no cross-worker sharing, so no locks (the make_state model): only
// that worker's thread touches it. The connections are brought up (connect +
// authentication) blocking at init, then flipped to non-blocking for the
// reactor-driven query path. A request takes a connection one of two ways:
//   - acquire(): exclusively, until release(). An explicit BEGIN … COMMIT
//     goes on such a connection (tx.v), and release() rolls back one left in
//     a transaction before anyone else gets it;
//   - acquire_pipelined() / acquire_pipelined_for(): shared, several parked
//     requests pipelining up to ConnConfig.max_inflight queries on it.
//
// A connection the server closes (restart, failover, pg_terminate_backend, an
// idle or lifetime timeout) breaks (PgConn.is_broken): acquire() and
// acquire_pipelined() skip it and re-dial it in place, non-blocking, once the
// requests parked on it have collected their errors (redial.v). So a dead
// connection costs at most the queries that were already on it — the other
// slots keep serving, and the slot comes back on its own.
//
// With max_lifetime_ms, maintain() also recycles connections that have been up
// that long, before the server's own cap closes them under a query: one at a
// time, out of the idle set, so no request ever waits on its re-dial
// (maintenance.v).
//
// A re-dial resolves ConnConfig.host again, on the worker, unless the pool
// follows a transport.Resolver (follow): its re-dials and recycles then dial
// from an address table that Resolver keeps fresh (vanilla#351).
//
// Backends: a request parks on its pooled fd with
// event_loop.watch_fd_persistent, several requests on one fd when they
// pipeline. The epoll worker (plain HTTP and HTTPS) and io_uring keep such an
// fd open when a parked client leaves, and run every request parked on it.
// kqueue keeps it open too, but parks one request per fd: use acquire() there,
// not acquire_pipelined() (a second request parking on the fd is closed).
// IOCP and poll cannot park a request. Park deadlines need the epoll or the
// kqueue worker; start_maintenance and PgConn.cancel the epoll worker.
pub struct PgPool {
mut:
	conns []PgConn
	// idle[i] ⇒ conns[i] is free to take a query. False while acquire() holds
	// it, and while the ROLLBACK release() queued on it is in flight
	// (conns[i].rollback_deadline != 0).
	idle  []bool
	cfg   ConnConfig // to re-dial a lost connection
	scram &ScramCache = unsafe { nil } // PBKDF2 result shared by every connection and re-dial (one password, salt and count)
	// tls_cfg is the client TLS config every connection's session comes from
	// (ssl_mode != .disable): the trusted CAs are parsed once per pool, not
	// per connection or per re-dial.
	tls_cfg &tls.Config = unsafe { nil }
	// The maintenance timer (start_maintenance), -1 if none; closed tells its
	// next tick to stop.
	timer_fd int = -1
	closed   bool
	// clock is the monotonic time of the last maintain() tick: release()
	// compares lifetime deadlines with it, so the query path reads no clock.
	clock u64
	// recycling is the connection being recycled for max_lifetime_ms (-1 if
	// none): the pool holds it out of the idle set until maintain() has
	// re-dialed it.
	recycling int = -1
	// addrs is the address table re-dials dial from once the pool follows a
	// Resolver (follow), empty before: maintain() takes the Resolver's updates
	// into it from feed.
	addrs []transport.Addr
	feed  transport.Feed
}

// PgPool.connect brings up `size` connections (size >= 1) and returns a ready
// pool. On any failure it closes whatever it already opened. Each connection
// comes up as PgConn.connect brings one up, blocking, one after the other: call
// it from make_state (new_pool), not from a handler. The trusted CAs are parsed
// once, for the whole pool.
pub fn PgPool.connect(cfg ConnConfig, size int) !PgPool {
	if size < 1 {
		return error('pg pool: size must be >= 1')
	}
	check_startup_params(cfg.params) or { return error('pg pool: ${err}') }
	check_max_inflight(cfg.max_inflight) or { return error('pg pool: ${err}') }
	check_send_buf_cap(cfg.send_buf_cap) or { return error('pg pool: ${err}') }
	mut tls_cfg := &tls.Config(unsafe { nil })
	if cfg.ssl_mode != .disable {
		tls_cfg = new_tls_config(&cfg) or { return error('pg pool: ${err}') }
	}
	mut conns := []PgConn{cap: size}
	scram := &ScramCache{}
	too_large := frame_too_large_error(cfg.send_buf_cap) // every connection's buffer is that size
	for i in 0 .. size {
		mut c := PgConn{
			recv_buf:     []u8{cap: 16 * 1024}
			scram_cache:  scram
			tls_cfg:      tls_cfg
			inflight_cap: cfg.max_inflight
		}
		c.bring_up(&cfg) or {
			c.teardown()
			close_all(mut conns)
			free_tls_config(tls_cfg)
			return error('pg pool: connection ${i} failed: ${err}')
		}
		c.set_nonblocking() or {
			c.close()
			close_all(mut conns)
			free_tls_config(tls_cfg)
			return error('pg pool: set_nonblocking on connection ${i} failed: ${err}')
		}
		// Once it is up, as PgConn.connect does: a failed bring-up allocates none.
		c.send_buf = []u8{len: cfg.send_buf_cap}
		c.frame_too_large = too_large
		c.expires_at = c.lifetime_deadline(&cfg, time.sys_mono_now())
		conns << c
	}
	return PgPool{
		conns:   conns
		idle:    []bool{len: size, init: true}
		cfg:     cfg
		scram:   scram
		tls_cfg: tls_cfg
	}
}

fn free_tls_config(c &tls.Config) {
	if c != unsafe { nil } {
		c.free()
	}
}

fn close_all(mut conns []PgConn) {
	for mut c in conns {
		c.close()
	}
}

// new_pool brings up a pool and returns it on the heap — convenient for a
// make_state callback that hands the pool back to the worker as an opaque
// voidptr (the make_state / ctx.state contract).
pub fn new_pool(cfg ConnConfig, size int) !&PgPool {
	pool := PgPool.connect(cfg, size)!
	return &pool
}

// follow has the pool's re-dials dial from an address table that the
// Resolver `r` keeps fresh on its own threads, so the worker never resolves
// ConnConfig.host after startup (vanilla#351): a lost connection's re-dial
// and a max_lifetime_ms recycle both dial the addresses r found last, and an
// attempt whose address failed asks r for a refresh (PgPool.redial). Call it
// in make_state, after new_pool: it resolves the host once more to fill the
// table (blocking, with ConnConfig.resolve when set), then follows r, whose
// lookup threads re-resolve it with the same resolve. Each re-dial attempt
// takes r's updates first, and maintain() takes them at every tick, which
// keeps the pipe from filling: run start_maintenance (or maintain() from your
// own timer). One Resolver can serve every pool of every worker, and
// http1_1.upstream's pools too. Without follow, each re-dial attempt resolves
// the host on the worker.
pub fn (mut p PgPool) follow(mut r transport.Resolver) ! {
	if p.feed.followed() {
		return error('pg pool: the pool already follows a resolver')
	}
	found := lookup(&p.cfg) or { return error('pg pool: ${err}') }
	mut table := []transport.Addr{cap: transport.max_addrs}
	for a in found {
		if table.len < transport.max_addrs {
			table << a
		}
	}
	p.feed = r.follow(p.cfg.host, p.cfg.port, p.cfg.resolve)!
	p.addrs = table
}

// redial advances connection i's re-dial by one non-blocking step
// (PgConn.redial): from the address table when the pool follows a Resolver,
// taking its latest updates first, else resolving ConnConfig.host on the
// worker. An attempt whose address failed (no connection) asks the Resolver
// for a refresh, in case the server moved: at most one ask per connection per
// redial_backoff, and the Resolver answers the asks of every pool of that
// host:port with one lookup of that host alone, at once or one refresh gap
// after its last lookup (transport.Feed.ask). Never inlined: the cold
// path of acquire*() and maintain(), whose call sites pass only the pool and
// the index.
@[noinline]
fn (mut p PgPool) redial(i int) bool {
	return p.conns[i].redial(p.cfg, mut p.addrs, mut p.feed)
}

// size is the number of connections in the pool.
pub fn (p &PgPool) size() int {
	return p.conns.len
}

// idx_of_fd maps a socket fd back to its connection index — used by a resume
// continuation to find which connection woke it (its ready_fd) without
// threading the index through watch_payload. A linear scan; none when no
// connection holds that fd (a re-dial moves a connection to another socket).
pub fn (p &PgPool) idx_of_fd(fd int) ?int {
	for i in 0 .. p.conns.len {
		if p.conns[i].fd == fd {
			return i
		}
	}
	return none
}

// acquire returns the index of an idle, live connection (marking it busy), or
// none if every connection is busy or broken (the caller sheds load — e.g. 503
// — or queues). An idle broken slot it passes gets its re-dial advanced one
// non-blocking step (name resolution aside, unless the pool follows a
// Resolver: ConnConfig.host), and is taken the moment it is ready again.
//
// A connection that still carries pipelined queries (acquire_pipelined) is
// not idle for acquire(), even though nobody holds it exclusively: the
// borrower's release() would find those queries in flight and retire the
// connection, failing the requests they belong to. Nor is one whose session
// is in a transaction nobody holds (a BEGIN sent through acquire_pipelined):
// the borrower would run inside it. maintain() rolls such a connection back.
//
// acquire() is the borrow for an explicit transaction (BEGIN … COMMIT across
// park/resume): the connection is the borrower's alone until release(), and
// acquire_pipelined() never shares it. It allocates only off the common path:
// in a re-dial step it advances, or for the error of a release-time ROLLBACK
// that failed.
pub fn (mut p PgPool) acquire() ?int {
	for i in 0 .. p.conns.len {
		if !p.idle[i] && (p.conns[i].rollback_deadline == 0 || !p.finish_rollback(i)) {
			continue // held, or its release-time ROLLBACK is still in flight
		}
		if p.conns[i].inflight.len == 0
			&& (p.conns[i].state == .ready || p.redial(i))
			&& p.conns[i].ready_status == tx_idle {
			p.idle[i] = false
			return i
		}
	}
	return none
}

// release returns a connection taken with acquire() to the idle set (call once
// its query completes, successfully or not). A connection from
// acquire_pipelined*() is shared and is not released: release() would retire
// it if other requests' queries were in flight on it (below). A connection
// released with a query still in flight — the borrower gave up on it, e.g.
// after a failed or partial flush — is retired instead of reused: its late
// reply would go to the next borrower. It is
// re-dialed like a lost one. A connection past its max_lifetime_ms (as of the
// last maintain() tick) is kept by the pool instead, and recycled by
// maintain() before anyone takes it again.
//
// A connection released inside a transaction (in_transaction: a BEGIN without
// its COMMIT or ROLLBACK — an error path, a continuation that bailed out, a
// client that disconnected mid-transaction — or a failed transaction block)
// must not reach the next borrower, who would run inside that transaction.
// release() queues a ROLLBACK on it and returns at once; the connection
// stays out of the idle set until that ROLLBACK's ReadyForQuery reports the
// session idle. Nobody is parked on it any more, so acquire(),
// acquire_pipelined() and maintain() read that reply as they pass it
// (finish_rollback). If the ROLLBACK fails or gets no answer within
// rollback_timeout, the connection is broken and re-dialed instead. The
// common release, of a connection not in a transaction, is just the flag.
//
// A connection both past its lifetime and inside a transaction is rolled
// back first; maintain() recycles it once that ROLLBACK is answered.
pub fn (mut p PgPool) release(idx int) {
	if idx >= 0 && idx < p.idle.len {
		if p.conns[idx].inflight.len > 0 {
			p.conns[idx].lose('released with a query in flight')
			p.conns[idx].inflight.clear()
			p.conns[idx].rollback_deadline = 0
		} else if p.conns[idx].ready_status != tx_idle && p.conns[idx].state == .ready {
			p.start_rollback(idx)
			return
		}
		if p.conns[idx].expires_at <= p.clock && p.recycling < 0 {
			p.recycling = idx
			return
		}
		p.idle[idx] = true
	}
}

// lifetime_deadline is when a connection that came up at `now` is due for
// recycling: max_u64 (never) unless cfg.max_lifetime_ms is set. A random share
// of lifetime_jitter_ms comes off it, so connections opened together (every
// worker's pool, at startup) spread over the jitter instead of coming due in
// the same tick. The share hashes the clock with the connection's address
// (splitmix64): per connection, no shared RNG, no lock, no allocation.
fn (c &PgConn) lifetime_deadline(cfg &ConnConfig, now u64) u64 {
	if cfg.max_lifetime_ms <= 0 {
		return max_u64
	}
	life := u64(cfg.max_lifetime_ms) * u64(time.millisecond)
	mut span := if cfg.lifetime_jitter_ms > 0 {
		u64(cfg.lifetime_jitter_ms) * u64(time.millisecond)
	} else {
		u64(0)
	}
	if span >= life {
		span = life - 1 // a connection always gets some lifetime
	}
	return now + life - splitmix64(now ^ u64(voidptr(c))) % (span + 1)
}

// splitmix64 is one round of the SplitMix64 generator's output mix (Steele,
// Lea and Flood, 2014): nearby inputs (two clock readings, two addresses)
// come out unrelated.
@[inline]
fn splitmix64(x u64) u64 {
	mut z := x + 0x9e37_79b9_7f4a_7c15
	z = (z ^ (z >> 30)) * 0xbf58_476d_1ce4_e5b9
	z = (z ^ (z >> 27)) * 0x94d0_49bb_1331_11eb
	return z ^ (z >> 31)
}

// start_rollback queues a ROLLBACK on connection idx, released inside a
// transaction, and keeps the slot out of the idle set until finish_rollback
// sees the session idle. Never waits: a ROLLBACK the socket does not take now
// is sent from finish_rollback, and a failed send breaks the connection,
// which finish_rollback then finds. Allocates nothing: the submit reuses the
// connection's buffers.
@[noinline]
fn (mut p PgPool) start_rollback(idx int) {
	p.idle[idx] = false
	mut c := p.conn(idx)
	if !c.async_submit('rollback', []?[]u8{}) {
		// Nothing is in flight on a live connection, so the submit fits; if it
		// ever does not, the session cannot be cleaned: re-dial it.
		c.lose('could not queue a ROLLBACK at release')
		p.idle[idx] = true
		return
	}
	c.async_flush() or {}
	c.rollback_deadline = time.sys_mono_now() + rollback_timeout
}

// finish_rollback advances the ROLLBACK start_rollback queued on connection i
// by one non-blocking step (send what the socket did not take, read what
// arrived) and reports whether the slot is back in the idle set: once that
// ROLLBACK's ReadyForQuery reports the session idle. A connection lost
// meanwhile, a ROLLBACK that failed, or one with no answer within
// rollback_timeout breaks the connection; the slot then goes back to the idle
// set too, to be re-dialed like any lost connection. Never inlined: the cold
// path of acquire*() and maintain().
@[noinline]
fn (mut p PgPool) finish_rollback(i int) bool {
	mut c := p.conn(i)
	if c.async_wants_write() {
		c.async_flush() or {}
	}
	if poll := c.async_on_readable() {
		if !poll.ready {
			if time.sys_mono_now() < c.rollback_deadline {
				return false // not answered yet
			}
			c.lose('no answer to the ROLLBACK queued at release')
		} else if c.ready_status != tx_idle {
			c.lose('the ROLLBACK queued at release left the session in a transaction')
		}
	} else {
		// lose keeps the first cause: a connection lost before the reply
		// already says why.
		c.lose('the ROLLBACK queued at release failed')
	}
	c.inflight.clear() // the ROLLBACK, when it got no answer: nobody else reads it
	c.rollback_deadline = 0
	p.idle[i] = true
	return true
}

// acquire_pipelined returns the index of the connection with the FEWEST in-flight
// queries (the shortest pipeline), or none if every connection is already at the
// max_inflight cap (the caller sheds). It does not look at the send buffer,
// and none does not say why: acquire_pipelined_for (shed.v) picks a
// connection that can take a given frame now, and tells a shed from a frame
// that can never fit. Unlike acquire(), it does NOT take a
// connection exclusively: a connection multiplexes up to max_inflight queries, so
// several parked requests share one. Depth is read straight from the connection
// (no idle bookkeeping), and an idle connection (depth 0) is taken immediately.
// This is the pooling shape for cross-request pipelining: with only a few
// connections per worker, N in-flight queries each lifts the per-worker DB
// concurrency ceiling to conns×N without needing a large pool.
//
// A connection held exclusively by acquire() is never shared: its borrower may
// hold it across several queries (BEGIN … COMMIT over park/resume, with no
// query in flight in between), and a pipelined query would land inside that
// transaction. Nor is a connection whose session is in a transaction
// (tx_status, as of its last completed query), or whose release-time ROLLBACK
// is in flight. So a BEGIN must never go through acquire_pipelined(): the
// queries already pipelined behind it would run inside its transaction. A
// batch (async_submit_batch) without BEGIN is fine here: its one Sync ends
// its implicit transaction.
//
// Broken connections are skipped, and re-dialed once their in-flight count is
// back to 0 — which relies on the FIFO contract every pipelined caller already
// keeps: a request that submitted a query parks on the connection and consumes
// its reply (or error) with async_on_readable, even when the flush failed.
pub fn (mut p PgPool) acquire_pipelined() ?int {
	mut best := -1
	mut best_depth := 0
	for i in 0 .. p.conns.len {
		if !p.pipelinable(i) {
			continue
		}
		d := p.conns[i].inflight_count()
		if d == 0 {
			return i // idle connection — optimal, take it now
		}
		if d < p.conns[i].inflight_limit() && (best < 0 || d < best_depth) {
			best = i
			best_depth = d
		}
	}
	if best < 0 {
		return none
	}
	return best
}

// pipelinable reports whether connection i may take a pipelined query, its
// depth aside: not held by acquire(), its release-time ROLLBACK answered,
// live (a broken one gets its re-dial advanced one step), and not in a
// transaction. What acquire_pipelined and acquire_pipelined_for both skip.
@[inline]
fn (mut p PgPool) pipelinable(i int) bool {
	if !p.idle[i] && (p.conns[i].rollback_deadline == 0 || !p.finish_rollback(i)) {
		return false // held by acquire() (its borrower may be mid-transaction), or rolling back
	}
	if p.conns[i].state != .ready && !p.redial(i) {
		return false
	}
	// In a transaction, whatever is pipelined here would run inside it.
	return p.conns[i].ready_status == tx_idle
}

// conn returns a mutable reference to connection `idx`. The connection array is
// fixed after connect(), so the reference stays valid for the pool's lifetime.
// idx is an index acquire*() or idx_of_fd gave: out of range panics.
pub fn (mut p PgPool) conn(idx int) &PgConn {
	return &p.conns[idx]
}

// fd returns the raw socket fd of connection `idx` — what the reactor registers
// and watches for readiness. A re-dial closes it and opens another socket,
// whose number may differ (-1 while a failed attempt waits to retry): read it
// again after each acquire*(). Out of range panics.
pub fn (p &PgPool) fd(idx int) int {
	return p.conns[idx].fd
}

// close terminates every connection in the pool, then frees its TLS config.
// A Resolver it follows stops writing to it.
pub fn (mut p PgPool) close() {
	p.closed = true // a running maintenance timer stops at its next tick
	close_all(mut p.conns)
	free_tls_config(p.tls_cfg)
	p.tls_cfg = unsafe { nil }
	p.feed.unfollow() // the resolver thread closes its end
	if p.feed.fd >= 0 {
		C.close(p.feed.fd)
		p.feed.fd = -1
	}
}
