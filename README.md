<img src="./logo.png" alt="vanilla Logo" width="100">

# vanilla

A minimalist, high-performance HTTP server written in [V](https://vlang.io).

## Features

- **Fast**: Multi-threaded, non-blocking I/O, lock-free, copy-free, I/O multiplexing, `SO_REUSEPORT` (native load balancing on Linux)
- **Modular**: Easy to extend with custom controllers and handlers.
- **Routing without allocation**: route by `match` over the path's segments with [`http1_1.router`](http1_1/router/router.v), which reads the method and a zero-copy path cursor straight from the request line (the fastest, [`examples/router/`](examples/router/)), or declare `@['GET /users/:id']` methods and let [`http1_1.veb_like`](http1_1/veb_like/router.v) compile them into a trie at startup ([`examples/veb_like/`](examples/veb_like/)). Either way routing allocates nothing — a hit, a 404 or a 405 — and handlers keep the full contract (`.suspend` included).
- **Memory Safety**: No race conditions.
- **No Magic**: Transparent and straightforward.
- **E2E Testing**: Test handlers in-process by passing raw requests directly to `handle_request()`, or drive a running server — TCP or unix socket — with the `vtest` scripted client (raw fds via `transport.dial_tcp`/`dial_unix`; see [`tests/backend_behaviors_test.v`](tests/backend_behaviors_test.v)).
- **SSE Friendly**: Built-in Server-Sent Events support (sync and async).
- **ETag Friendly**: Conditional GETs with `ETag` and `If-None-Match` headers.
- **Database Friendly**: Example with PostgreSQL connection pool.
- **Graceful Shutdown**: Drain in-flight requests on `SIGTERM`/`SIGINT` and end the workers via `srv.shutdown(grace_ms)`; `srv.run()` returns.
- **Multiple Backends**: epoll, io_uring (Linux), kqueue (macOS), IOCP (Windows).
- **Local IPC**: listen on a unix domain socket (`ServerConfig.unix_socket_path`) instead of TCP — ≈2.5–3× lower RTT than TCP loopback ([docs/LOCAL_IPC.md](docs/LOCAL_IPC.md)), filesystem permissions as access control, kernel-verified peer identity (`socket.peer_cred`: pid/uid/gid via `SO_PEERCRED`/`getpeereid`); dial other local services with `transport.dial_unix`/`dial_tcp`.
- **One Handler Contract**: a single `handler` signature covers every use case, with every input as an explicit, self-describing parameter — append the response and return `.done`, suspend/resume on any fd (DB sockets, timers, upstream proxies) with `event_loop.watch_fd(...)` + `.suspend`, and reach lock-free per-worker state (e.g. a per-thread DB connection — no shared pool, no mutex) via the `worker_state` parameter.
- **Compliant with HTTP standards**: Follows [RFC 9112](https://datatracker.ietf.org/doc/rfc9112/) and the [IANA Field Name Registry](https://www.iana.org/assignments/http-fields/http-fields.xhtml). A dedicated [`examples/conformance/`](examples/conformance/) handler is probed in CI by [h1spec](https://github.com/dropseed/h1spec) and [Http11Probe](https://github.com/MDA2AV/Http11Probe) — see [Conformance Testing](#conformance-testing).

---

## Usage Examples

### 1. Simple HTTP Server

```v
import server
import core

fn handle_request(request []u8, mut response []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	// Parse the request and APPEND the complete raw HTTP response
	// (status line + headers + body) to `response`. The server owns it,
	// reuses it across requests and batches pipelined responses into a
	// single send — never free or keep it. Return `.done` when the
	// response is complete, `.close` to flush-and-drop the connection, or
	// `.suspend` after parking the request via `event_loop.watch_fd(...)`.
	// The server never reads `Connection`: return `.close` when the
	// request says `Connection: close`.
	core.append_str(mut response, 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok')
	return .done
}

fn main() {
	mut backend := unsafe { server.IOBackend(0) }
	$if linux {
		backend = server.IOBackend.epoll
	}
	$if darwin {
		backend = server.IOBackend.kqueue
	}
	mut srv := server.new_server(server.ServerConfig{
		port:            3000
		handler:         handle_request
		io_multiplexing: backend
	})!
	srv.run()
}
```

### 2. End-to-End Testing

Call the handler directly — no server needed:

```v
fn test_handle_request() {
	request := 'GET / HTTP/1.1\r\nHost: localhost\r\n\r\n'.bytes()
	mut response := []u8{}
	mut event_loop := core.EventLoop{}
	assert handle_request(request, mut response, -1, unsafe { nil }, mut event_loop) == .done
	assert response.starts_with('HTTP/1.1 200 OK'.bytes())
}
```

Or drive a running server over a real client socket — the `vtest` module owns
the whole lifecycle (ephemeral bind or unix socket, readiness, shutdown) and
dials raw non-blocking fds through `transport`, with scripts as data. This
exercises the full framing / keep-alive / suspend-resume path and
never hangs on a stalled stream. See
[`tests/backend_behaviors_test.v`](tests/backend_behaviors_test.v)
for the pattern (pipelining, framing across TCP segments, timeouts, graceful
shutdown) and the `*_end_to_end_test.v` files under [`examples/`](examples/) for
per-app end-to-end tests.

### 3. Graceful Shutdown

```v
import server
import os
import sync

// close_app ends the process: flush a log, close a pool, exit. Two threads may
// get here, so the lock is never given back: the second waits while the first
// exits.
@[noreturn]
fn close_app(mut once sync.Mutex) {
	once.lock()
	// ... yours
	exit(0)
}

fn main() {
	mut srv := server.new_server(server.ServerConfig{ ... })!
	mut once := sync.new_mutex()

	// A signal handler runs in async-signal context, on whichever thread the
	// kernel interrupts (possibly a worker), so it only writes one byte to a
	// pipe: write(2) is async-signal-safe.
	wake := os.pipe()!
	on_signal := fn [wake] (_ os.Signal) {
		saved := C.errno // leave the interrupted code's errno untouched
		C.write(wake.write_fd, c'x', 1)
		C.errno = saved
	}
	os.signal_opt(.term, on_signal)!
	os.signal_opt(.int, on_signal)!

	// An ordinary thread waits for that byte, then ends the server.
	spawn fn [srv, wake, mut once] () {
		os.fd_read(wake.read_fd, 1) // blocks until SIGTERM / SIGINT
		if !srv.shutdown(2000) { // stop accepting, drain up to 2 s, end the workers
			close_app(mut once) // run() may never return
		}
	}()

	srv.run() // returns once shutdown() has ended the workers
	close_app(mut once)
}
```

`shutdown()` gives `true` when nothing of the server is left: its threads and
connections are gone, and `run()` returns. It gives `false`, at most a second
after the grace, when a handler is still running (`run()` returns once it has).
Then the thread ends the process itself. Keep the `if`, so that otherwise the end
is `main`'s; and keep the lock, because a slow handler may return just then, and
two `exit()` at once can crash a process on a glibc older than 2.41.

What each worker made in `make_state` is released in
`ServerConfig.on_worker_stop`, the last thing a worker runs. If your workers have
something left to do once the server has stopped accepting, call
`srv.drain(grace_ms)` first: it stops accepting and waits for the requests in
flight, and leaves the workers running until `shutdown()`.

`run()` also returns when the listener dies and nobody called either: the server
ends, with a line on stderr, instead of going on with its port closed. A program
that a supervisor restarts should then exit, with a status that is not 0. (Not
noticed on epoll, io_uring and kqueue: the program's own code closing the
listener's number. The kernel says nothing of that.)

Don't call `srv.shutdown()` or `exit()` inside the signal handler itself.
Neither one is async-signal-safe. `exit()` runs `atexit` handlers and flushes
stdio, so it can deadlock on a lock that the interrupted thread holds. And if the
signal lands on a worker, that worker spins inside `shutdown()` and can't finish
its own in-flight request, so the drain waits out the whole grace period and the
request is dropped anyway. [`examples/graceful_shutdown/`](examples/graceful_shutdown/)
is this pattern as a runnable program.

### 4. Startup hook (`after_server_start`)

`run()` blocks in the accept loop, so there is no "server is up" return to hook
onto. `after_server_start` fills that gap: a callback that fires **once**, on the
main thread, the moment every listener is bound and the workers are spawned —
right before `run()` blocks. Works on every backend (epoll / io_uring / kqueue /
IOCP). Use it to log readiness, register in service discovery, write a
PID/health/ready file, notify a supervisor, or — in tests — signal a channel so a
client proceeds the instant the server is ready instead of polling for it:

```v
ready := chan bool{cap: 1}
mut srv := server.new_server(server.ServerConfig{
	handler:            handle_request
	after_server_start: fn [ready] () {
		ready <- true
	}
})!
spawn fn [mut srv] () {
	srv.run()
}()
_ := <-ready // deterministic readiness — the server is now accepting
```

### 5. Server-Sent Events (SSE)

**Run the example:**

```sh
v -prod run examples/sse/src
```

**Subscribe (front-end):**

```html
<script>
  const es = new EventSource("http://localhost:3000/events");
  es.onmessage = e => document.body.innerHTML += `<p>${e.data}</p>`;
</script>
```

**Broadcast a message:**

```sh
curl -X POST http://localhost:3000/broadcast
```

### 6. ETag Support

```sh
curl -v http://localhost:3000/user/1
curl -v -H "If-None-Match: c4ca4238a0b923820dcc509a6f75849b" http://localhost:3000/user/1
```

### 7. Database Example (PostgreSQL)

**Start the database:**

```sh
docker-compose -f examples/database/docker-compose.yml up -d
```

**Run the server:**

```sh
v -prod run examples/database/src
```

**Example handler (pool captured via closure):**

```v
fn main() {
	mut pool := new_connection_pool(pg.Config{ ... }, 5) or { panic(err) }

	mut srv := server.new_server(server.ServerConfig{
		port:            3000
		io_multiplexing: backend
		handler:         fn [mut pool] (request []u8, mut response []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
			// Use pool.acquire() / pool.release() for DB access;
			// append the raw HTTP response to `response`.
			return .done
		}
	})!
	srv.run()
}
```

---

## More Examples

| Directory | Description |
|---|---|
| `examples/tiny/` | Minimal "Hello, World!" — the benchmark target |
| `examples/simple/` | Basic CRUD routing on `string` views of the request |
| `examples/simple2/` | The same routes routed by byte offsets in place, the id a zero-copy `[]u8` view |
| `examples/simple3/` | simple's routes as methods on an `App` struct that holds shared resources (a SQLite pool) |
| `examples/auth/` | Argon2id password hashing (RFC 9106), JWT with `exp` (HMAC-SHA256), API key auth |
| `examples/chunked_streaming/` | Chunked transfer encoding |
| `examples/compression/` | `Accept-Encoding` negotiation over precompressed brotli/zstd/gzip const responses |
| `examples/conformance/` | RFC 9112/9110-conformant handler (rejects malformed requests with the right 4xx/5xx); probed in CI by h1spec + Http11Probe |
| `examples/cookies_sessions/` | Cookie-based sessions |
| `examples/cors/` | CORS preflight and origin allowlist |
| `examples/csrf/` | CSRF token protection |
| `examples/database/` | PostgreSQL connection pool |
| `examples/date_header/` | RFC 7231 `Date` header (shared cache, zero-alloc hot path) |
| `examples/efficient_date/` | Cached `Date` header (per-worker, lazy 1×/s refresh) |
| `examples/etag/` | ETag and conditional requests |
| `examples/graceful_shutdown/` | SIGTERM/SIGINT drain |
| `examples/hexagonal/` | Hexagonal architecture |
| `examples/ip_block/` | IP allowlist / blocklist |
| `examples/json_api/` | JSON API with multipart upload |
| `examples/mesh/` | Local mesh: edge on TCP calling a backend on UDS via `http1_1.client` + a pooled per-worker connection + watch/suspend |
| `examples/https/` | HTTPS server (`-d vanilla_tls`): a self-signed identity persisted across restarts, or a CA-issued PEM pair from `HTTPS_CERT`/`HTTPS_KEY` |
| `examples/https_upstream/` | A handler calling a third-party HTTPS API without blocking its worker: the `http1_1.upstream` pooled client (TLS 1.3 verify-full, keep-alive reuse, deadlines, retries, DNS refreshed off the workers) |
| `examples/logging/` | Access log that never writes on the request path: per-worker JSON lines flushed by the worker's timer, size rotation and reopen on `SIGHUP`, shipped to a collector over `http1_1.upstream`, drops counted |
| `examples/middleware/` | Middleware chain (auth, RBAC, 404) |
| `examples/observability/` | `/healthz`, `/readyz`, `/metrics` |
| `examples/proxy_aware/` | `X-Forwarded-For` / real-IP extraction |
| `examples/rate_limit/` | Token-bucket rate limiting |
| `examples/redirects/` | 301/303/308 redirects |
| `examples/request_limits/` | 413/431 body and header size limits, max connections, read/idle/write timeouts |
| `examples/security_headers/` | HSTS, CSP, and other security headers |
| `examples/sse/` | Server-Sent Events: a broadcast from any worker to every subscriber, with heartbeats (server push) |
| `examples/spa_static_assets/` | CSR/WASM SPA bundle (`application/wasm`, `.br`/`.gz`, immutable caching, SPA fallback) |
| `examples/static_files/` | Static file serving (MIME, Range, ETag, traversal safety) |
| `examples/url_form/` | Query-string and URL-encoded form parsing |
| `examples/router/` | Routing as code: `match` over path segments with `http1_1.router`'s zero-copy cursor — the fastest option |
| `examples/veb_like/` | Declarative routing with `http1_1.veb_like`: `@['GET /users/:id']` methods compiled into a trie at startup, zero allocations per request |
| `examples/websocket_echo/` | RFC 6455 WebSocket echo over the connection-takeover seam (`core.queue_takeover` — one engine, two protocols on one connection) |
| `examples/http2_cleartext/` | HTTP/2 (cleartext, prior-knowledge, RFC 9113) over the same seam — the `PRI *` preface flips the connection, then the SAME handler serves h1 and http2 requests, and a native path answers the busiest ones, and server-sent events, without the HTTP/1.1 round-trip. Built with `-d vanilla_tls`, also over TLS, negotiated with ALPN |
| `examples/video_stream/` | HTTP video streaming |
| `examples/async_sse/` | SSE from a timer: a finite chunked stream on `wake_after` (server push) |
| `examples/async_db_pg/` | PostgreSQL queries via async handler |
| `examples/pg_transactions/` | An atomic PostgreSQL transaction in one round trip (`async_submit_batch`), run again on a serialization failure (40001) as `pg_async.TxRetry` decides, after a jittered wait on a timerfd |
| `examples/async_timer/` | Async per-request timer |
| `examples/async_fan_out/` | Fan-out: one request waits on N operations in parallel through one aggregator fd (an epoll instance of its own), answering after the slowest, not the sum; a budget answers 504 with what arrived |
| `examples/io_uring_demo/` | Backend selection through `ServerConfig.io_multiplexing`: io_uring on Linux where the process can use it, epoll otherwise |

---

## End-to-End Testing

Two layers, no bespoke test mode on the server:

- **In-process** — call the handler directly (`handle_request(req, mut out, ...)`)
  and assert on the bytes it appends. Deterministic, no sockets, no threads; ideal
  for routing and response-shape assertions.
- **Over a real socket** — drive the server with `vtest` (scripts as data,
  lifecycle owned by the harness) or dial raw fds yourself with
  `transport.dial_tcp`/`dial_unix` + `testkit`'s deadline-bounded `fd_*`
  readers (so a broken stream fails fast instead of hanging). Either way this
  drives the real backend end to end —
  epoll / io_uring / kqueue — including pipelining, request framing across TCP
  segments, keep-alive, `Expect: 100-continue`, half-close, read/idle timeouts,
  and the async suspend/resume path. See
  [`tests/backend_behaviors_test.v`](tests/backend_behaviors_test.v)
  and the `*_end_to_end_test.v` files under [`examples/`](examples/).

---

## Conformance Testing

[`examples/conformance/`](examples/conformance/) is a handler written to be
**correct under an HTTP/1.1 conformance probe** rather than to show off a feature:
it calls the stdlib `request_parser.validate_http1()` plus the field-syntax and
framing checks in [`validate.v`](examples/conformance/src/validate.v), so
malformed requests get the RFC-mandated status instead of being served as valid.
Two probes drive it from CI — [h1spec](https://github.com/dropseed/h1spec)
(RFC 9112/9110, every push) and [Http11Probe](https://github.com/MDA2AV/Http11Probe)
(~215 tests incl. request-smuggling, on merge).

The scorecard below is the live `h1spec --strict` result, **rewritten by CI on
every merge to `main`** — 🟢 passed, ⚪ blocked (no response — transient or a
tracked backend edge), 🔴 a real conformance gap. Both the deterministic
`v test examples/conformance/src` layer **and** the live `h1spec` probe gate the
build: a merge is blocked by any handler-decision regression *and* by any 🔴 real
conformance failure over a live socket. (⚪ blocked does not gate — it can be
socket-timing noise on a hosted runner, and the `v test` layer already asserts
those decisions.)

<!-- CONFORMANCE_SCORECARD:START -->
**Live `h1spec --strict` scorecard** — 33/33 of the checks that get an answer pass.

🟢 **33 pass**

> [!TIP]
> **Fully conformant.** Every `h1spec --strict` check passes over a live socket — [#103](https://github.com/enghitalo/vanilla/issues/103) is fixed, so the probe is now a hard gate.

**Request line — RFC 9112 §3**

| | Check | |
|:--:|---|---|
| 🟢 | Simple GET accepted | pass |
| 🟢 | POST with Content-Length body | pass |
| 🟢 | OPTIONS * request-target accepted | pass |
| 🟢 | Absolute-form request-target accepted | pass |
| 🟢 | CONNECT authority-form accepted | pass |
| 🟢 | Invalid HTTP version rejected | pass |
| 🟢 | Malformed request line rejected | pass |

**Headers — RFC 9112 §5**

| | Check | |
|:--:|---|---|
| 🟢 | Missing Host header rejected | pass |
| 🟢 | Duplicate Host rejected | pass |
| 🟢 | Invalid Host value rejected | pass |
| 🟢 | Invalid header name rejected | pass |
| 🟢 | Obsolete line folding rejected | pass |
| 🟢 | Space before colon rejected | pass |
| 🟢 | Null byte in header rejected | pass |

**Body — RFC 9112 §6–7**

| | Check | |
|:--:|---|---|
| 🟢 | Chunked encoding accepted | pass |
| 🟢 | Chunked + HTTP/1.0 rejected | pass |
| 🟢 | Chunked + Content-Length rejected | pass |
| 🟢 | Chunked + Content-Length closes connection | pass |
| 🟢 | Unknown transfer-coding rejected | pass |
| 🟢 | Chunked not-final coding rejected | pass |
| 🟢 | Invalid Content-Length rejected | pass |
| 🟢 | Conflicting Content-Length rejected | pass |
| 🟢 | Invalid chunk-size rejected | pass |
| 🟢 | Missing chunk terminator rejected | pass |
| 🟢 | Expect: 100-continue handling | pass |

**Response semantics — RFC 9110**

| | Check | |
|:--:|---|---|
| 🟢 | HEAD response has no body | pass |
| 🟢 | Error response is self-delimiting | pass |

**Connection — RFC 9112 §9**

| | Check | |
|:--:|---|---|
| 🟢 | Keep-alive default (HTTP/1.1) | pass |
| 🟢 | Connection: close honored | pass |
| 🟢 | HTTP/1.0 closes by default | pass |

**Hardening — implementation-defined limits**

| | Check | |
|:--:|---|---|
| 🟢 | Oversized request line | pass |
| 🟢 | Header flood | pass |
| 🟢 | Oversized header | pass |

_h1spec `--strict`, live socket · commit `7b7be6f` · [run log](https://github.com/enghitalo/vanilla/actions/runs/51957554709) · regenerated by CI on every merge_
<!-- CONFORMANCE_SCORECARD:END -->

<sub>The live-probe pass/blocked split can shift from run to run (⚪ blocked can be socket-timing noise on a hosted runner); the `v test` gate and [`examples/conformance/README.md`](examples/conformance/README.md) are the stable references. The former core gaps [#103](https://github.com/enghitalo/vanilla/issues/103) (half-close), [#104](https://github.com/enghitalo/vanilla/issues/104) (CL+TE framing) and [#109](https://github.com/enghitalo/vanilla/issues/109) (chunk-data CRLF) are fixed, and so are the framing gaps [#184](https://github.com/enghitalo/vanilla/issues/184) (ambiguous framing), [#185](https://github.com/enghitalo/vanilla/issues/185) (chunked trailers and chunk-size lines) and [#186](https://github.com/enghitalo/vanilla/issues/186) (field-value whitespace).</sub>

---

## Installation

### From the Repository Root

1. Create the target directory:

```bash
mkdir -p ~/.vmodules/enghitalo/vanilla
```

2. Copy this repository into it:

```bash
cp -r ./ ~/.vmodules/enghitalo/vanilla
```

3. Run an example:

```bash
v -prod crun examples/simple/src
```

### Via `v install`

```bash
v install https://github.com/enghitalo/vanilla
```

### System libraries

None on Linux: the io_uring backend drives the kernel ring through the raw
`io_uring_setup` / `io_uring_enter` / `io_uring_register` syscalls, not
liburing, so neither building nor running a vanilla binary needs liburing
(`ldd` lists only libc and libm). Minimal images (`-slim`, distroless) work
as they are.

---

## Benchmarking

```sh
# Basic throughput
wrk -H 'Connection: keep-alive' --connections 512 --threads 16 --duration 30s http://localhost:3000

# Conditional GET (ETag)
wrk -t16 -c512 -d30s -H "If-None-Match: c4ca4238a0b923820dcc509a6f75849b" http://localhost:3000/user/1
```

See [BENCHMARK_RESULTS_MACOS.md](BENCHMARK_RESULTS_MACOS.md) for full benchmark results on Apple M4,
and [docs/PERF_TUNING.md](docs/PERF_TUNING.md) for the worker count, CPU split,
kernel limits and load-generator setup that decide what a run measures.

---

## Documentation

| Resource | Description |
|---|---|
| [Wiki](https://github.com/enghitalo/vanilla/wiki) | Architecture deep-dives, async reactor, memory management under `-gc none`, Postgres pipelining, and lessons learned |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | The module tree, the one-direction dependency rule between modules, and where new protocols/platforms land |
| [docs/BEST_PRACTICES.md](docs/BEST_PRACTICES.md) | How to write handlers, build responses, allocate, handle concurrency, security, testing, and benchmarking |
| [docs/V_PERF_TOOLBOX.md](docs/V_PERF_TOOLBOX.md) | V performance attributes, array flags, the C escape hatch, profiling allocations, and known gotchas |
| [docs/LOCAL_IPC.md](docs/LOCAL_IPC.md) | HTTP over unix domain sockets: what loopback TCP costs, measured TCP-vs-UDS numbers, how `unix_socket_path` was built, peer credentials, fd passing, pitfalls |
| [docs/PERF_GAP_ANALYSIS.md](docs/PERF_GAP_ANALYSIS.md) | Comparison against the fastest HTTP servers (tokio, io_uring C, Zig, Rust) and what was done to close the gaps |
| [docs/PERF_TUNING.md](docs/PERF_TUNING.md) | Running a server fast: build flags, `VANILLA_WORKERS` and `taskset`, `ulimit -n`, the listen backlog and `somaxconn`, buffer sizing, io_uring and kTLS host requirements, measuring your own box |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Rules, raw-request testing with netcat/socat, benchmarking commands |
| [CHECKLIST.md](CHECKLIST.md) | Full improvement backlog with phases, priorities, and progress tracking |

---

## Roadmap

### vanilla — future improvements

- [ ] Parallelize the epoll central acceptor ([#82](https://github.com/enghitalo/vanilla/issues/82)) — one thread still accepts every connection and round-robins the fds to the workers, so under connection churn the workers sit idle behind it. The plan keeps the central-acceptor model, which has tested faster than per-worker `SO_REUSEPORT` accept on keep-alive: a small pool of acceptor threads sharing the one listener, with `TCP_NODELAY` moved off the accept path. Related: the acceptor, not `shutdown()`, closes the listener ([#163](https://github.com/enghitalo/vanilla/issues/163)), so a pool has to close it once its last acceptor has stopped
- [x] Dynamic route matching (`/user/:id`) — `http1_1.router` (segment cursor + `match`) and `http1_1.veb_like` (attribute routes compiled into a segment trie); zero allocations per request, 404/405/HEAD handled
- [x] Query-string parser (`?key=value&…`) as a zero-copy slice view — `HttpRequest.get_query_slice(key)` returns a `Slice` into the request buffer, `has_query(key)` also sees a bare `?flag`. Values are raw; `request_parser.percent_decode_into(src, mut out, plus_as_space)` decodes one into a reused buffer without allocating, and `examples/url_form/` decodes once at the edge
- [x] Case-insensitive header lookup (IANA registry compliance) — `get_header_value_slice` / `count_header` fold ASCII case
- [x] `Host` header validation (RFC 9112 §3.2) — `validate_http1()` (exactly-one Host); demonstrated end-to-end in `examples/conformance/`
- [x] Reject ambiguous framing at the framing layer — `Content-Length` + `Transfer-Encoding` ([#104](https://github.com/enghitalo/vanilla/issues/104)), duplicate `Content-Length` and non-chunked `Transfer-Encoding` ([#184](https://github.com/enghitalo/vanilla/issues/184)): the smuggling cases the conformance handler can't fix alone
- [x] Flush a queued response before tearing down a half-closed connection ([#103](https://github.com/enghitalo/vanilla/issues/103)) — unblocks the live h1spec/Http11Probe gate
- [x] Request timeouts — `Limits.read_timeout_ms` / `write_timeout_ms` / `idle_timeout_ms`, enforced by the per-worker deadline sweep. The first request's read deadline starts at accept (it bounds a silent connect and the TLS handshake); 408 only for a partial request, silent close otherwise; idle keep-alive connections are reaped after `idle_timeout_ms` (0 = inherit `read_timeout_ms`, -1 = never)
- [x] Park deadlines ([#200](https://github.com/enghitalo/vanilla/issues/200)) — `Limits.park_timeout_ms` and per-watch `watch_fd_deadline` / `watch_fd_persistent_deadline`: a parked request whose fd never becomes ready gets its continuation once with `event_loop.timed_out()` (answer 504), from a per-worker heap that needs no other timeout; a pooled fd's late reply is drained in order by a tombstone, whose run sees `event_loop.orphaned()`, as after a client disconnect ([#349](https://github.com/enghitalo/vanilla/issues/349)). `pg_async` keeps BackendKeyData and `PgConn.cancel` sends a non-blocking CancelRequest (over TLS when the session is). The deadlines are enforced by the epoll worker (plain HTTP and HTTPS), by io_uring, kqueue and IOCP
- [x] Server push ([#230](https://github.com/enghitalo/vanilla/issues/230)) — a taken-over connection subscribes (`event_loop.subscribe`) and keeps reading its client while its wake fn gets posts from any thread (`core.ConnHandle`, generation-checked, through a per-worker lock-free mailbox: `ServerConfig.push_mailbox_slots`), `wake_after` timers, a `.flushed` when all it wrote is out (`wake_on_flush`: send in parts, as fast as the client reads), `.shutdown` and exactly one `.closed`; zero allocations per post; `examples/websocket_chat`, `examples/sse` and `examples/async_sse`. The epoll, kqueue and IOCP workers, plain HTTP and HTTPS, and io_uring (on kqueue the mailbox wakes through an `EVFILT_USER` event and `wake_after` is an `EVFILT_TIMER`; on IOCP a message to the worker's port wakes it)
- [x] Waits that do not park their connection ([#141](https://github.com/enghitalo/vanilla/issues/141)) — `event_loop.watch_fd_stream` lets a taken-over connection wait on several fds at once, or several times on one, and keep reading its client meanwhile (HTTP/2 streams); `cancel_stream` ends one wait, and every accepted wait gets exactly one last call, which is when its state can be freed. The epoll and kqueue workers, plain HTTP and HTTPS, and io_uring; not IOCP
- [x] Connection identity ([#350](https://github.com/enghitalo/vanilla/issues/350)) — `event_loop.conn_id()` names the connection a handler or continuation serves: the same across a keep-alive connection's requests, never given to another connection in the process, so what belongs to the connection (peer credentials, the peer's address) can be cached under it rather than under the fd number the next connection reuses. No allocation, one `u64` copied per burst: each worker takes ids from one process-wide counter 65,536 at a time. The epoll, io_uring, kqueue and IOCP workers (plain HTTP and HTTPS); 0, unknown, on the poll backend
- [x] Chunked transfer-encoding in the request parser (`frame_chunked_total`), trailer sections included ([#185](https://github.com/enghitalo/vanilla/issues/185))
- [x] HTTP/2 — cleartext prior-knowledge, and over TLS with ALPN, via the takeover seam: HPACK (RFC 7541, Appendix C-verified), multiplexed streams, which wait in parallel, one per async route in flight ([#143](https://github.com/enghitalo/vanilla/issues/143): epoll, io_uring and kqueue), send-side flow control (`http2/` + `examples/http2_cleartext/`)
- [x] HTTP/2 native path ([#146](https://github.com/enghitalo/vanilla/issues/146)) — a request answered from what `ServerConn` decoded, whole or in parts (server-sent events), at less than half the instructions of the HTTP/1.1 bridge, which stays for everything else. Not planned: the HTTP/1.1 `Upgrade: h2c` handshake, which RFC 9113 §3.1 deprecates
- [x] WebSocket upgrade (framing, ping/pong, close handshake) — `websocket/` codec + `examples/websocket_echo/` over the takeover seam
- [ ] Server push follow-ups ([#230](https://github.com/enghitalo/vanilla/issues/230)) — a per-connection outbound queue for backpressure ([#23](https://github.com/enghitalo/vanilla/issues/23))
- [x] TLS/HTTPS — epoll (Linux), kqueue (macOS) and IOCP (Windows) backends via `ServerConfig.tls_config`; `tls.new_self_signed()` issues a localhost/loopback certificate with proper SANs, `sans: ['IP:203.0.113.5']` targets a real host and `persist_dir:` keeps the identity across restarts (or `tls.new_from_pem` for CA-issued certs); the handshake is bounded from accept by `read_timeout_ms` (or, without one, `idle_timeout_ms`). HTTPS runs on the same epoll worker as plain HTTP, so `.suspend`, park deadlines, takeover, server push, `on_worker_start` and flush-then-close all work over TLS. After the handshake the record crypto moves into the kernel (kTLS) when the host supports it, and `static_assets` then `sendfile(2)`s file bodies with no userspace copy (without kTLS they are encrypted a chunk at a time). The kqueue and IOCP workers serve HTTPS on their own connection state too (pipelining, `.suspend` on a watched fd, parked writes, flush-then-close, the timeouts), always in userspace: macOS and Windows have no kTLS. `new_server` refuses a `tls_config` on every other backend ([#156](https://github.com/enghitalo/vanilla/issues/156))
- [x] PostgreSQL over TLS — `pg_async.ConnConfig.ssl_mode` (`.require` / `.verify_ca` / `.verify_full`, with `ssl_root_cert` or the system CA bundle), TLS 1.3 through the same Mbed TLS 4 shim as the server (`-d vanilla_tls`); pooled connections re-dial over TLS without blocking, zero allocations per query
- [x] PostgreSQL token authentication ([#197](https://github.com/enghitalo/vanilla/issues/197): Aurora DSQL, RDS IAM) — a cleartext password answered only over TLS and only when `ConnConfig.allowed_auth` lists it, `password_fn` for a fresh credential on every connection attempt, `max_lifetime_ms` + `lifetime_jitter_ms` (connections recycled by the maintenance timer, never on the request path), StartupMessage `params` (`application_name`), and re-dials and recycles that never resolve the host on the worker once the pool follows a `transport.Resolver` (`PgPool.follow`, [#351](https://github.com/enghitalo/vanilla/issues/351)). A SigV4 token generator is not included yet
- [x] HTTPS server example ([`examples/https/`](examples/https/)) — a self-signed identity persisted across restarts (`curl --cacert certs/cert.pem`) or a CA-issued PEM pair; `examples/https_upstream/` covers the client side
- [x] Outbound HTTP/1.1 + HTTPS client for handlers ([#229](https://github.com/enghitalo/vanilla/issues/229)) — `http1_1.upstream`: a per-worker pool parked on the reactor (`watch_fd_persistent`), TLS 1.3 verify-full + SNI, resumable framing (`client.Framer`: HEAD, 1xx, close-delimited bodies, keep-alive), pre-use liveness probe + one safe retry, connect/response deadlines from a maintenance timer (and `Limits.park_timeout_ms`, which bounds each wait, when it passes first, [#322](https://github.com/enghitalo/vanilla/issues/322)), DNS off the workers (`Resolver`, i.e. `transport.Resolver`, which `pg_async` pools follow too: each origin looked up on its own, so one provider's slow DNS delays only its own refreshes, [#366](https://github.com/enghitalo/vanilla/issues/366); `allow_unresolved` starts an origin whose DNS is down at boot, [#348](https://github.com/enghitalo/vanilla/issues/348)), IPv4/IPv6 dialing (`transport.dial_addr`), zero allocations per exchange; `examples/https_upstream/`
- [x] Body-size cap + max-connections via `Limits` (`max_body_bytes` → 413, `max_request_bytes`, `max_connections`); pair `max_connections` with a read or idle timeout — reaping silent and idle connections is what frees their slots. A per-connection request-count limit is still open
- [x] kqueue (macOS) parity ([#154](https://github.com/enghitalo/vanilla/issues/154)) — `max_connections`, read/write/idle timeouts, a per-connection read buffer (split and pipelined requests), parked writes, connection takeover (`core.queue_takeover`: WebSocket and h2c, `tests/takeover_test.v`), server push (`event_loop.subscribe`, the mailbox and `wake_after`: `tests/conn_push_test.v`), and an acceptor that waits for a free fd when `accept` hits `EMFILE` (macOS drops the connection a failed `accept` had no fd for). Park deadlines, clientless watches (`on_worker_start`, `watch_fd_background`) and several requests parked on one fd work as on epoll
- [x] IOCP (Windows) parity — the watch reactor for `.suspend` ([#117](https://github.com/enghitalo/vanilla/issues/117)): a socket is polled by the kernel's AFD driver, which answers through the worker's completion port (sockets only: Windows reports no other fd). On it, as on epoll: park deadlines, clientless watches (`on_worker_start`, `watch_fd_background`), several requests parked on one fd, connection takeover, server push and connection identity. HTTPS ([#115](https://github.com/enghitalo/vanilla/issues/115)), unix domain sockets ([#122](https://github.com/enghitalo/vanilla/issues/122)), and `core.queue_file` ([#114](https://github.com/enghitalo/vanilla/issues/114)): large static files are read and sent a piece at a time rather than kept in memory (not with `TransmitFile`, which client editions of Windows run two at a time, system-wide). The suites in `tests/` run on it too, except the PostgreSQL ones and those of POSIX calls; its HTTPS ones are not in CI yet
- [ ] `Last-Modified` / `If-Modified-Since` — `static_assets` already precomputes a strong ETag, a 304 and `Cache-Control` per file; no module sends `Last-Modified` yet, and dynamic responses build their own ETag (`examples/etag/`)
- [x] Logging examples — `examples/logging/` (per-worker JSON lines written by each worker's timer, size rotation and reopen on `SIGHUP`, shipped to a collector over `http1_1.upstream`, drops counted), `examples/middleware/` (`access_log.v`: a buffered, zero-alloc access log written to a file) and `examples/observability/` (one structured line per request, plus `/healthz`, `/readyz` and `/metrics`)
- [ ] API documentation (godoc-style, inline) — 573 of 707 public declarations carry a doc comment that starts with their name (81%, `scripts/doc_coverage.sh`), and `tls/`, `server/` and `pg_async/` have all of theirs; the largest gaps are `io_uring/` (32 undocumented), `http2/` (23), `websocket/` (14), `socket/` (12) and `kqueue/` (11)
- [x] Architecture documentation — [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) (the module tree, each module's role, the grep-enforced dependency rule) and [server/README.md](server/README.md) (the engine, its backends, limits and TLS)
- [ ] Security best-practices guide (injection, timing, header limits) — [docs/BEST_PRACTICES.md](docs/BEST_PRACTICES.md) §8 lists the defaults and points at the `auth`, `cors`, `csrf`, `rate_limit`, `request_limits` and `security_headers` examples; a dedicated guide is still open
- [x] Performance tuning guide — [docs/PERF_TUNING.md](docs/PERF_TUNING.md) for operators (build flags, `VANILLA_WORKERS` + `taskset`, `ulimit -n`, `net.core.somaxconn` and other kernel parameters, buffer sizing, io_uring and kTLS requirements); [docs/V_PERF_TOOLBOX.md](docs/V_PERF_TOOLBOX.md) for `-gc none` vs the default GC and profiling
- [x] Example READMEs for every `examples/` directory — each one says how to run it, shows real responses and links the code it explains
- [x] Tests for every example ([#129](https://github.com/enghitalo/vanilla/issues/129)), all run in CI — the 52 examples on Linux, the 41 that run on macOS there too (and `examples/https` over TLS in the macOS `tls` job)
- [ ] Backend stress tests — connect storms, pipelined storms, slow readers with parked writes, large-upload drains, and fd exhaustion (`EMFILE`) at listen and at accept (`tests/accept_starved_test.v`, [#256](https://github.com/enghitalo/vanilla/issues/256)) are covered; a sustained high-concurrency soak is not
- [x] Request-parser edge-case tests — split-point fuzzing over every prefix of a request, malformed and ambiguous framing (`tests/framing_ambiguity_test.v`), chunked trailers (`tests/chunked_trailer_test.v`), requests split across TCP segments (`tests/backend_behaviors_test.v`), plus the h1spec/Http11Probe CI gates
- [x] End-to-end integration test suite across all backends — `tests/backend_behaviors_test.v` runs the same behaviour checks on epoll, io_uring, poll, IOCP and kqueue; `tests/watch_park_test.v` runs the checks for a request parked on a watch on epoll, io_uring, kqueue and IOCP, and so do the watch runtime's own suites (`park_deadline`, `orphaned_run`, `late_detach`, `stale_watch_slot`; on epoll and kqueue also `pg_async_e2e`, `pg_async_cancel`), and the suites written against the epoll worker run on kqueue and IOCP too where they have the feature (`close_flush_test.v`, `shutdown_drain_test.v`, `listener_gone_test.v`, `epoll_timeouts_test.v`)

### V language — upstream issues vanilla filed (all resolved)

Limitations in the V compiler and standard library that vanilla's hot paths
exercised. We filed them upstream; as of the pinned V master build
(`badd3466…`) **every one is fixed**. Kept here as a record — and as a guide to
what the current pin buys and which workarounds it retires.

- [x] **`[]T{}` allocated even at `len == 0, cap == 0`** — fixed: `__new_array`
  now guards on `cap > 0`, so a zero-length/zero-cap literal or default-initialized
  array field no longer calls `alloc_array_data`. The append-or-`const` workaround
  is no longer needed. ([vlang/v#27487](https://github.com/vlang/v/issues/27487))
- [x] **GC allocation did not scale across cores** — fixed by **thread-local
  allocation**: Boehm's `GC_malloc` no longer takes a process-global lock, so N
  workers allocate concurrently instead of serializing (16 cores ≈ 16×, not ≈ 1×).
  This removes the GC-lock penalty that was the main reason for `-gc none`; `-gc none`
  is still used where the hot path is already alloc-free.
  ([vlang/v#27488](https://github.com/vlang/v/issues/27488), [#27486](https://github.com/vlang/v/issues/27486))
- [x] **`error()` boxed a `MessageError` on every call** — fixed: builtin now
  exports **`error_sentinel`**, a cached allocation-free `IError`; a hot "not found"
  `!T` path can `return error_sentinel` (like `none` for `?T`) instead of allocating.
  (The `Ok`-side Result construction is a separate cost — addressed in vanilla by the
  plain-`int` framing twin `frame_request_length_lim_idx`.)
  ([vlang/v#27508](https://github.com/vlang/v/issues/27508))
- [x] **No zero-alloc integer formatter in the stdlib** — fixed:
  **`strconv.write_dec(n i64, mut buf []u8)`** and `write_dec_u(n u64, …)` write
  decimal digits into a caller-provided buffer with no allocation — use these instead
  of `.str()` / `${}` on the response hot path. They write at `buf[0]` (they don't
  append): format into a stack scratch and append it, as `wi` does in the examples.
  ([vlang/v#27509](https://github.com/vlang/v/issues/27509))
- [x] **`array.slice()` marked the source buffer on every call** — closed: V added a
  `.noslices` array flag, but `a[start..]` still marks by default, so vanilla keeps
  its hand-built non-marking `buf_view` window — now used by **both** the epoll and
  io_uring backends. ([vlang/v#27507](https://github.com/vlang/v/issues/27507))
- [x] **`&Struct{}` in an `if`-expression branch miscompiled in some build modes** —
  fixed in cgen; the statement-form (`mut x := &T(unsafe{nil}); if … {}`) workaround
  is no longer required. ([vlang/v#27329](https://github.com/vlang/v/issues/27329))
- [x] **stdlib formatter / KDF gaps** — `strings.Builder.write_decimal` gained an
  unsigned `u64` variant + JS-backend parity ([vlang/v#27510](https://github.com/vlang/v/issues/27510));
  bcrypt/scrypt/pbkdf2 are now documented in the crypto README
  ([vlang/v#27511](https://github.com/vlang/v/issues/27511)).
- **`runtime.nr_cpus()` ignores CPU affinity** *(not a V change — handled
  vanilla-side)*: it is `sysconf`, blind to `taskset`/cpuset, so on a pinned or
  CPU-capped host it over-counts. vanilla sizes its pool from `core.worker_count()`
  = `VANILLA_WORKERS` → `nr_cpus()`; **set `VANILLA_WORKERS`** to pin the worker count
  inside a cpuset or CPU-limited container. (An affinity-aware auto-count was tried
  and reverted — it under-sized the DB profiles.)
