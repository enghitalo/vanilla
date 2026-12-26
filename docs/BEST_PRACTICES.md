<img src="../logo.png" alt="vanilla Logo" width="80">

# Best Practices

Guidelines for writing fast, correct, and maintainable code with the **vanilla**
HTTP server. They follow the project's three rules from
[CONTRIBUTING.md](../CONTRIBUTING.md):

> 1. Don't slow down performance.
> 2. Always keep abstraction to a minimum.
> 3. Don't complicate it.

Everything below is a concrete way to honor those rules.

---

## 1. Handlers append into the connection's write buffer (zero-alloc)

A request handler is a **pure function of the request that APPENDS the complete
raw response into `out`** — the connection's persistent, server-owned write
buffer — and returns a `core.Step`. It must not touch the socket, read globals,
or perform hidden I/O.

```v
// out is the connection's reused write buffer. Append the full response
// (status line + headers + body) into it; the server batches everything
// appended during one readiness event into a single send. Never free or keep it.
// Return .done when the response is complete; append a canned error response
// and return .close on a bad request; park on an fd via event_loop.watch_fd(...)
// and return .suspend to wait without blocking the worker (§5). Every input is
// an explicit parameter: client_fd (who), worker_state (this thread's
// make_state value), event_loop (how to wait).
fn handle(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
    // parse req, append bytes into out. Nothing else.
    return .done
}
```

> **Why append instead of returning `[]u8`?** Returning a freshly-built `[]u8`
> per request is one heap allocation (plus a copy into `out`) per request. That
> is invisible on a laptop but **compounds catastrophically under V's GC at high
> core counts**: on the 64-core HttpArena, switching the handler from
> `out << build()` to appending directly into `out` took **json from 115K→485K
> req/s (+322%)** and, once the *last* per-request allocation (the router's
> `all_before('?')`) was also removed, **pipelined from 2.4M→34.9M (+1365%)**.
> Per-request allocation is the single biggest performance lever at scale —
> keep the hot path at **zero allocations**.

**Do**

- Treat the parsed request as immutable input.
- Append the full response **into `out`** (status line + headers + body); let
  the core batch and send it.
- Keep all framing decisions (Content-Length, chunking) in the core, not in
  the handler.
- Return `.close` after the response when the client asked to close
  (`Connection: close`, §7): the core never reads `Connection`.

**Don't**

- Read from `client_fd` inside a handler — the body is already framed for
  you.
- Mutate shared state without synchronization (see §6).
- Block on disk, DNS, or a database call on the hot path without a pool (see §5).

---

## 2. Stay zero-copy: work with slices, not copies

The request body and headers are **views (`Slice`) into the request buffer**.
Reach for the bytes you already have before allocating new ones.

**Do**

- Parse over the existing buffer: `req.body.to_string(req.buffer)` only when you
  truly need a `string`.
- Compare header names/values against the slice directly.
- Defer `.clone()` / `.to_string()` until the byte data must outlive the buffer.
- Build a map lookup key as a non-owning view — `unsafe { tos(ptr, len) }` —
  when the map never retains it (it only hashes the key bytes). The
  [static_assets module](../static_assets/static_assets.v#L392-L400)
  is the canonical example: `key := tos(&buf[rs], rel_len)`, a view straight into
  the request buffer, so routing costs no allocation.
- **Whenever a view suffices, use a view.** `unsafe { (&buf[start]).vbytes(len) }`
  is the `[]u8` twin of `tos`: a header-only window over existing memory
  ("the data is reused, NOT copied" — builtin), with none of the per-call
  slice-marking of `buf[a..b]` (see
  [V_PERF_TOOLBOX.md](V_PERF_TOOLBOX.md)). Feed views to any API that only
  *reads* its input — hash/hmac/argon2, base64 decode, comparisons.
  [examples/auth](../examples/auth/src/main.v) passes password, API key and
  bearer token as views straight from the request buffer. Two rules: guard
  `len > 0` before taking `&buf[start]` (indexing bounds-checks), and never
  let a view outlive the buffer it borrows.

**Don't**

- Copy the whole body to inspect a few bytes.
- Slice `out` (`out[start..]`), even to read back what you appended. The slice
  marks the server's write buffer for good, and V's `array.clear()`, which the
  server calls after every flush, then drops a marked buffer (`data = nil`,
  `cap = 0`) instead of keeping its capacity: every later request regrows it,
  and under `-gc none` each dropped block leaks. Pass `start` as an offset, take
  `unsafe { (&out[start]).vbytes(out.len - start) }`, and roll back with
  `unsafe { out.len = mark }`, never `out.trim(mark)`. An append may move `out`
  and free the block it had, so take the view again after one, and do not append
  a view of `out` to `out` itself
  ([examples/security_headers](../examples/security_headers/src/main.v)
  splices headers in place this way).
- Take a view as `&req.buffer[i]` when it leaves the handler (returned, or
  passed to a function that returns it, or to one returning `!T`/`?T`): V then
  moves the whole `HttpRequest` to the heap, a `memdup` on every request, even
  on routes that never reach the view. Take it from the handler's own
  `req_buffer` parameter (or `buf := req.buffer` first). `-warn-about-allocs`
  reports it as "local moved to the heap: its address escapes". Since vlang/v
  `1fc4cbe0` the same goes for an `HttpRequest` taken by value as a parameter:
  the function copies it to the heap on every call, and `-warn-about-allocs`
  says nothing (vlang/v#30856; more shapes in
  [V_PERF_TOOLBOX.md](V_PERF_TOOLBOX.md)).
- Build intermediate `string`s in a loop — concatenation reallocates.
- Build a lookup key with a slice expression like `route[8..]` — V `string.substr`
  does `malloc_noscan(len+1)` + `memcpy`, a fresh heap string **every request**
  (a permanent leak under `-gc none`). Isolated proof (2026-06): 20M lookups into
  the same `map[string]int`, `-prod -gc none` — `route[8..]` grows RSS +625 MiB,
  monotonic (~31 B/request); `tos(route.str + 8, route.len - 8)` stays flat at
  +28 KiB. The vanilla library already uses the `tos` view; an HttpArena benchmark
  handler is what regressed here.

---

## 3. Avoid `${}` interpolation on the hot path

String interpolation (`'... ${x} ...'`) is **not free in V**: it allocates a new
`string`, and for non-string values it first calls `.str()` — another
allocation — to format them. On a per-request response builder that overhead is
real and adds GC pressure. The core proves the pattern: it never interpolates to
build responses.

### 3a. Static responses → a `const` string, appended with `core.append_str`

If a response never changes, write it **once, as a `const` string**, and append
it with [`core.append_str`](../core/append_str.v):

```v
const resp_404 = 'HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n'

core.append_str(mut out, resp_404)
```

No allocation, no formatting — ever. A `const` string is static data, and the
inlined append compiles to a few fixed-size moves: 2.5 ns for a 102-byte
response against 4.7 ns for `out << resp` with a `const ... .bytes()`, whose
bytes are also copied to the heap at startup
([V_PERF_TOOLBOX.md](V_PERF_TOOLBOX.md#appending-a-static-response)). Keep
`.bytes()` for a const used as a `[]u8` value — returned, compared, compressed,
or passed to `C.vanilla_send` — and for the library's public `[]u8` consts
(`out << response.status_413_response`).

### 3b. Dynamic responses → append parts straight into `out`

For responses with dynamic values, append the literal segments and the integers
**directly into `out`** — no intermediate `strings.Builder`, no return-then-copy.
`core.append_str` pushes a string's bytes; for integers, a small local `wi`
formats with `strconv.write_dec` into a stack scratch and appends the digits.
(`write_dec(n, mut buf)` writes at `buf[0]` and returns the digit count: it
does not append, so `strconv.write_dec(n, mut out)` would overwrite the start
of the response.)

```v
fn wi(mut out []u8, n i64) {
    mut scratch := [24]u8{} // any i64; keep it small, a fixed array is zeroed per call
    mut view := unsafe { (&scratch[0]).vbytes(scratch.len) }
    written := strconv.write_dec(n, mut view)
    if written > 0 {
        unsafe { out.push_many(&scratch[0], written) }
    }
}

fn write_json(mut out []u8, body string) {
    core.append_str(mut out, 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ')
    wi(mut out, i64(body.len)) // no .str(), no alloc
    core.append_str(mut out, '\r\nConnection: keep-alive\r\n\r\n')
    core.append_str(mut out, body)
}
```

A `strings.new_builder` (seeded with `header_overhead + body.len`, written via
`write_string`/`write_decimal`) is still fine where you genuinely need a `string`
result — but on the response hot path, appending into `out` avoids the builder
allocation *and* the builder→`out` copy. **Fully static** responses are a `const`
string appended with `core.append_str` (§3a).

Two things that make the builder go further when a dynamic string is
unavoidable:

- `strings.Builder` **is** `[]u8` (`pub type Builder = []u8`), so you can hand
  the builder's bytes to any `[]u8` API *mid-assembly* and keep appending, and
  `return sb` satisfies a `[]u8` return type. The same trick works on `out`
  itself, with no builder at all: [examples/auth](../examples/auth/src/main.v)
  encodes the JWT's `header.payload` straight into `out`, HMAC-signs a `vbytes`
  view of those bytes, then appends the signature.
- **"Slow route" is not an excuse to concatenate.** A login route that pays
  ~200 ms of argon2id still frames its response with `core.append_str`/`wi` and
  writes its JWT straight into `out`. Rules stay simple by having no carve-outs;
  the only place `${}` belongs is off-path diagnostics (below).

Compare to the slow form — every `${}` here allocates:

```v
// DON'T: 3+ hidden allocations per response
sb.write_string('HTTP/1.1 ${status} ${reason}\r\n')
sb.write_string('Content-Length: ${body.len}\r\n')
```

**Do**

- Precompute fixed responses as `const`; reuse them.
- Keep literal header text in plain string literals, not interpolated ones.
- Format ints with `wi` (`strconv.write_dec`/`write_dec_u` into a stack
  scratch, then append) or `Builder.write_decimal`; `write_u8` (single bytes), `write_string` (literals).
- Seed the builder with `header_overhead + body.len`.
- Always send an accurate `Content-Length` (or `Transfer-Encoding: chunked`).
- Set `Connection: keep-alive` unless you intend to close.

**Don't**

- Use `${}` to assemble response lines on the hot path.
- Concatenate strings (`+`) or interpolate **anywhere in request-serving
  code** — even on a deliberately slow route. Every `'${a}.${b}'` is an
  allocation the builder/append patterns above do for free.
- Call `.str()` / `int.str()` just to concatenate — `wi` (`strconv.write_dec`) avoids it.
- Forget the blank line (`\r\n\r\n`) between headers and body.
- Compute the body twice (once for the length, once for the payload).

> `${}` is fine **off** the hot path — in `eprintln`/`error()` for logs and
> diagnostics, where readability beats the one-time allocation. That's how the
> core uses it.

**Worked example — the `Date` header.** `examples/date_header`, `examples/efficient_date`
and `examples/async_date_timerfd` cache the 1-second-resolution `Date` line and just
append it. `date_header` now builds the response from two `const` string halves +
the cached line appended straight into `out` — no per-request `strings.Builder` (which
also leaked under `-gc none`, §4). `efficient_date` checks the current second with a
cheap `C.time()` instead of constructing a full calendar `time.utc()` on every request.
Honest measurement (wrk `-t8 -c512`, 8 workers pinned, load generator on separate cores):
at the I/O-bound throughput ceiling the three are indistinguishable from each other AND
within run-to-run noise (~3-4%) of a response carrying **no `Date` header at all**. So the
payoff is a zero-allocation, minimal-CPU hot path — mandatory under `-gc none` and
valuable for latency/headroom — **not** raw req/s. Correct, cheap, paid once per second.

> **Worked example — content negotiation.**
> [examples/compression](../examples/compression/src/main.v) takes the const
> pattern to its conclusion: a static body is compressed ONCE at
> init (stdlib brotli/zstd/gzip) into four **complete** const responses, and the
> per-request work is parse → whole-token scan of the `Accept-Encoding` bytes by
> offsets → one `out <<` append. Emitted-C-verified: zero slice/alloc calls in
> the handler.
>
> **Worked example — auth.** [examples/auth](../examples/auth/src/main.v) applies the
> same byte discipline where responses *can't* all be consts: argon2id login
> (slow by design), the JWT encoded and signed in place in `out`, verification
> over `vbytes` views of the token with a per-worker HMAC-SHA256 (`make_state`,
> `sum_into` a stack array), `core.append_str`/`wi` framing the one dynamic
> response. `/protected` and `/service` allocate nothing per request
> (`test_hot_path_allocates_nothing`).

---

## 4. Allocate on the hot path with intent

The build mode differs by backend: **epoll ships `-prod -gc none`** — no garbage
collector, **nothing is ever freed**, so a per-request allocation is not "GC
pressure" but a permanent **leak** that grows RSS linearly with traffic; the hot
path must be *literally allocation-free*. **io_uring ships `-prod`** with the
default Boehm GC (per-request allocs are reclaimed). On the pinned V master the
GC's allocation lock is gone (thread-local alloc), so default-GC allocation scales
across cores — the alloc-free patterns below still matter (they cut GC
**collection** pauses), and remain mandatory under `-gc none`. See
[V_PERF_TOOLBOX.md](V_PERF_TOOLBOX.md) and the
[wiki](https://github.com/enghitalo/vanilla/wiki/Memory-Management-under-gc-none).

The recurring zero-allocation patterns:

- **Reuse a per-worker buffer** — reset `len=0`, grow to a high-water mark, keep
  it. The worker is single-threaded, so one buffer is safe across requests (this
  is what the per-worker render scratch does). This is the single most important
  pattern.
- **Borrow, don't copy** — return `tos`/slice views into the read buffer; defer
  `.clone()`/`.bytes()` until bytes must outlive the buffer (they rarely do —
  responses are built synchronously before the buffer is recycled).
- **Append bytes directly** — `core.append_str(mut out, s)`; never
  build an intermediate `string`/`[]u8` just to append it.
- **Pool structs on a free-list** — reuse a heap object across requests, resetting
  its fields on release (the per-worker `ConnState` and per-request `Stash` pools
  do this), instead of `&T{}` per request.
- **No error-boxing on the hot path** — `error("msg")` allocates a `MessageError`;
  on a hot `!T` "not found" return the cached `error_sentinel` (alloc-free, like
  `none` for `?T`) or a plain-int twin (`find_byte_idx`, `frame_request_length_lim_idx`).
- **No transient array literals** — `buf << [u8(0),0,0,0]` heap-allocates a
  temporary array; append the elements or use a module `const`. (Empty `[]T{}` at
  `len==0,cap==0` no longer allocates on the pinned V — that leak is fixed.)
- **Sizing (default-GC builds only):** `[]u8{cap: n}` is uninitialized/noscan,
  `{len: n}` is zeroed, and a large `cap` is GC pressure. Under `-gc none` it is
  the *reuse* that matters, not the flag — a fresh buffer of any size leaks.

---

## 5. Side effects go through the async runtime + pools, off the hot path

Databases, upstreams, and other blocking resources must not stall the event
loop. The watch runtime exists exactly for this: a handler that must wait calls
`event_loop.watch_fd(fd, interest, continuation, watch_payload)` and returns `.suspend`; the
worker parks the connection, serves others, and runs the continuation when
`ext_fd` is ready. The DB driver (`pg_async`), upstream calls, and timers are all
consumers of this one primitive — see the
[wiki](https://github.com/enghitalo/vanilla/wiki/Async-Postgres-and-Pipelining).
On Windows `ext_fd` must be a socket: a pipe or a file is refused there, so a
helper thread reports back through a connected pair of sockets
([examples/auth](../examples/auth/) does, for a password hash).

For Postgres specifically, `pg_async` is a native (no-libpq) wire client with a
per-worker pool and **cross-request pipelining** (`max_inflight` queries per
connection). Pool connections are **persistent**: park on a pooled fd with
`event_loop.watch_fd_persistent(...)`, never `watch_fd`. Then a client
disconnecting mid-query tombstones the parked request rather than closing the
connection. The continuation still runs when the reply arrives, with
`event_loop.orphaned()` true (its response is discarded), so it drains the
reply and releases the slot, and the pooled conn (and its SCRAM handshake)
survives client churn. An orphaned run may skip the rest of the request's
work: a transaction's next statement and its COMMIT (`release()` rolls the
transaction back), another query or upstream call whose answer nobody will
read. The draining run may also step to another fd like any continuation:
a `watch_fd_persistent` fd runs it the same way when ready, orphaned too.
After a `watch_fd` step (a backoff timer), the runtime closes that fd once
the run returns and the run is never resumed. So an orphaned run should not
open a fd for such a step: check `event_loop.orphaned()` first, and release
the pool slot. Besides being of no use, that fd leaks once in a while: the
runtime never closes a number that may be somebody else's, and the new fd can
have got such a one (the departed client's, if another thread closed it during
the run). Nor is a run resumed after
a watch the runtime refuses, such as a `watch_fd` on the departed client's
fd number. A `watch_fd_persistent` on that number is refused only while the
runtime holds the number for the run or it is a connection of this worker;
otherwise it is taken as a pooled connection that has the number now, which
may also be another worker's connection. Watching a client fd stored in the
payload from such a run is misuse. Watch one fd per step:
a second watch on the same fd replaces the first, and one on another fd ends
the first as if the request had left it (a `watch_fd` fd is closed, a
persistent one gets an orphaned run for the reply due). With a plain `watch_fd` the
runtime closes the pooled fd and the continuation never runs: the slot leaks,
and once every slot has leaked the worker sheds every query with 503
([vanilla#190](https://github.com/enghitalo/vanilla/issues/190)). Keep
`watch_fd` for per-request fds (a timerfd, a pipe), which must be closed with
their request.

**Fan-out: N operations, one watched fd.** A request waits on one fd at a
time. To wait on N at once (N upstreams for one page, a scatter-gather),
register their fds in an epoll instance of the request's own, an aggregator,
and watch that: it is readable whenever a member is. Each wake drains the
members that finished (`epoll_wait(agg, …, 0)`, closing each) and parks
again until none is left, so the request takes as long as its slowest member,
not the sum, with no engine change and nothing on the hot path. Watch the
aggregator with `watch_fd_persistent_deadline`, not `watch_fd`: the request
owns the members, and on a client hangup the epoll runtime closes a
request-owned fd without running the continuation, which would leave all N
members open. A caller-owned aggregator becomes a tombstone instead, whose
continuation runs when a member is ready and closes them. After a timeout,
cancel the members still open (fire a timer now, `shutdown(2)` a socket)
rather than closing the aggregator: the tombstone stays on its number until
the run that closes the last member, and that run closes the aggregator too.
[examples/async_fan_out](../examples/async_fan_out/) does all of this with
per-worker groups and no allocation. Several waits of one taken-over
connection, each with a continuation of its own, are another matter:
`event_loop.watch_fd_stream` (`core/stream_watch.v`), which is how the streams
of an HTTP/2 connection wait.

**Bound every park.** A parked request has no read, write or idle deadline:
it waits as long as its fd does, so a database or upstream that stops
answering holds the request, its client and its pool slot for good. Set
`Limits.park_timeout_ms` as the server-wide bound, and give a call its own
budget with `event_loop.watch_fd_deadline(...)` /
`watch_fd_persistent_deadline(...)` (`timeout_ms` < 0 exempts a long poll;
each watch arms a fresh deadline, so pass the time left to bound a multi-step
request). When the deadline passes first, the continuation runs once with
`event_loop.timed_out()` true: answer 504 and return `.done` (an
`http1_1.upstream` exchange is the exception: call `advance()`, below). On a
pooled fd the reply is still due, and the park's tombstone consumes it in
order (the continuation runs again, against a discarded buffer, when it
arrives, with `event_loop.orphaned()` true), so in the timeout branch don't
read the fd and don't release the connection:

```v
if event_loop.timed_out() {
    // pg_async: the server abandons the query, its 57014 comes back at once,
    // and the orphaned run consumes it (and releases the slot).
    st.pool.conn(idx).cancel(mut event_loop) or {}
    core.append_str(mut out, resp_504)
    return .done
}
```

`PgConn.cancel` sends PostgreSQL's CancelRequest on a second connection to the
same server (over TLS when the session is), without blocking the worker: it
runs as a background watch on the worker's loop.

To give up on the connection instead, `shutdown(2)` its socket: the
tombstone's run then sees the hangup, and releases the connection. A
`close(2)` leaves no run to do that (a closed fd reports nothing), so release
it in the timeout branch then. The epoll worker drops the tombstone once the
number names another file, a client or an fd you watch, whose events it
would otherwise take
([vanilla#342](https://github.com/enghitalo/vanilla/issues/342)). io_uring
cannot tell when the number goes to another **pooled** fd: there, always
`shutdown(2)` before the `close(2)`. Never close
a connection that other requests still wait on, though: they wait for their
deadlines, or are closed once the number names another file. Shut it down,
and their runs see the hangup.

**Do**

- Use the **pool**, not a connection per request; build params/queries into
  reused per-worker buffers (the DB path is allocation-free under `-gc none`).
- Read results with the typed `Row` accessors (`int4`, `text`, `uuid_into`,
  `time`, `numeric_i64_scaled`, `array_iter`, …): they decode the binary
  values in place and allocate nothing, errors included, and the `_into`
  variants append into a buffer you reuse. When you walk an `array_iter`
  yourself, append each element with `push_many`: `out << v.bytes` inside that
  loop makes V move the iterator to the heap, an allocation per call. The
  bytes the accessors return borrow the connection's buffer: copy what must
  outlive the continuation. A typed accessor rejects SQL NULL; read a nullable
  column with `row.col(i)` and test `is_null`. To address columns by name,
  resolve each index once per result (`cols := res.columns()!`, then
  `cols.index('name')`), not once per row. The accessors check a value's
  width, not its column's type: when the query doesn't fix the types, compare
  `cols.type_oid(i)` with `oid_*` once per result.
- Under saturation, **shed with the honest status**: `503 Service Unavailable`
  when the pool is momentarily full, not `400`/`404`. A backpressure shed is not
  a client error — misreporting it as `4xx` showed up as spurious failures in the
  benchmark (see the wiki's *Gotchas* page). Genuine `400` (bad body) / `404`
  (missing row) stay as they are. The pool tells a shed from a real failure
  (`pg_async/shed.v`, [vanilla#51](https://github.com/enghitalo/vanilla/issues/51)):
  take the connection with `pool.acquire_pipelined_for(pg_async.query_frame_len(sql, params))`
  (`batch_frame_len` for a batch) and submit with `conn.submit(sql, params)` /
  `conn.submit_batch(stmts)`, then map the error by its type:

  | error | meaning | answer |
  |---|---|---|
  | `pg_async.Shed` (`.reason`: `no_connection`, `pipeline_full`, `send_buffer_full`) | momentarily full; nothing was sent | `503` with `Retry-After` (a second or two), and count it |
  | `pg_async.FrameTooLarge` | the frame is larger than the send buffer (`ConnConfig.send_buf_cap`, 64 KiB by default; `conn.max_frame_len()`): no connection will ever take it | `500`, or `413` when the size comes from the request; bound that input |
  | `pg_async.ConnBroken` | the connection was lost; the pool re-dials it | `503` (or retry once on a fresh `acquire_pipelined_for`) |

  `acquire_pipelined_for` already looked at every connection: a shed from it
  is final for this request, and a submit on the connection it returned
  succeeds. Refusing allocates nothing (`Shed` is a constant, each
  connection's `FrameTooLarge` is boxed when it is made, and an oversized
  frame is never serialized).
  `acquire_pipelined()` / `async_submit()` keep their `none` / `false`, which
  do not say why. `ConnConfig.max_inflight` (default 8, up to 256) is the
  pipeline depth per connection: each slot keeps a reply buffer for the life
  of the connection, 16 KiB grown to the largest reply it held, so it costs at
  least `max_inflight × 16 KiB` per connection per worker. A deeper pipeline
  helps cheap queries and turns a slow one's sheds into latency
  ([pg_async/PIPELINING_DESIGN.md](../pg_async/PIPELINING_DESIGN.md)).
  `ConnConfig.send_buf_cap` (default 64 KiB, 16 KiB to 16 MiB) is each
  connection's send buffer, allocated once at connect, and so the largest
  query frame the pipelined path sends: it costs
  `connections × workers × send_buf_cap`. Once frames near that size are
  sent, each connection's serialization scratch has doubled up to match and
  stays that size: count twice `send_buf_cap`, three times for a size that
  is not a power of two (under `-gc none`, plus the smaller scratches it
  outgrew, about as much again, once). Size it for the largest statement with its
  parameters (a large `jsonb` document, a batch of many rows), or lower it
  when every query is small.
- Keep the pool sized to the worker/thread model.
- Expect pooled connections to die (restart, failover, `pg_terminate_backend`,
  idle or lifetime caps): the pool skips a broken connection and re-dials it
  without waiting on the database, so `release` a connection from `acquire()`
  on every path, error or not (one from `acquire_pipelined*()` is shared: no
  release, which would retire it under the other requests' queries). Decide
  retries on the typed error — `err is pg_async.PgError && err.sqlstate == '40001'` —
  and on `conn.is_broken()` for a lost connection, never on the message text.
- Have a pool that reaches its database by name follow a
  `transport.Resolver`. Otherwise each re-dial attempt resolves
  `ConnConfig.host` again, on the worker: getaddrinfo takes as long as the DNS
  does, exactly when the database is in trouble (a failover, a DNS change).
  Build the Resolver before `new_server` (`transport.Resolver.new(30_000)`,
  `start()`), call `pool.follow(mut resolver)` in `make_state` after
  `new_pool`, and run `start_maintenance` (elsewhere than the epoll worker,
  `maintain()` from your own timer), whose ticks take its updates. Re-dials
  and `max_lifetime_ms` recycles then dial the addresses it keeps fresh (each
  attempt takes the latest first), and an attempt whose address failed
  (refused, unreachable, or timed out while connecting) asks it for a
  refresh of that host alone: at once, or a refresh gap (1 s) after the
  host's last lookup. One Resolver serves every worker's pools,
  `http1_1.upstream`'s too
  ([vanilla#351](https://github.com/enghitalo/vanilla/issues/351)), and looks
  each host up on its own, so a failover's lookups never wait behind another
  host's slow DNS, nor re-resolve the HTTP origins
  ([vanilla#366](https://github.com/enghitalo/vanilla/issues/366)). An IP
  address needs none.
- Send a multi-statement write as ONE batch when no statement needs another's
  result: `conn.async_submit_batch(stmts)` ends them with a single Sync, so
  they commit or roll back together in one round trip, and a batch without
  BEGIN is as safe on `acquire_pipelined()` as one query. A transaction that
  spans park/resume (BEGIN … COMMIT) goes on `acquire()`, never
  `acquire_pipelined()`: whatever other requests pipeline onto a shared
  connection would run inside it. `release()` it on every path — a connection
  left in a transaction gets a ROLLBACK before anyone else can take it. On a
  serialization failure (40001: SERIALIZABLE, every conflict on Aurora DSQL)
  run the whole transaction again, as `pg_async.TxRetry` decides — never by
  sleeping on the worker: `release()` the connection, park on
  `policy.park_backoff(attempt, ...)` (a timerfd armed for
  `backoff_ms(attempt)`), and acquire a connection again when it fires, with
  the attempt number in `watch_payload`. Close that timer once it has fired,
  in the continuation it wakes or a later one
  ([examples/pg_transactions](../examples/pg_transactions/src/main.v) closes
  it in the attempt's reply).
  Aurora DSQL also caps a transaction at 3,000 modified rows, 10 MiB written
  and 5 minutes, and keeps DDL and DML apart (`pg_async/tx.v`).
- Call third-party HTTP APIs through `http1_1.upstream`, the same shape for
  HTTP: a per-worker `Pool` per origin (built in `make_state`, maintenance
  started in `on_worker_start`), `acquire()` / `send()` + `.suspend` in the
  handler, `advance()` in the continuation, `release()` on every path. Shed
  with 503 when `acquire()` has nothing, answer 502 / 504 from `failure()`
  with `.done`. An exchange ends at its own deadline (`connect_timeout_ms`,
  `response_timeout_ms`, kept by the pool's maintenance timer) or at
  `Limits.park_timeout_ms`, which bounds each wait, whichever passes first:
  either way `advance()` answers `.failed` with `.timeout`, once. Call it in
  every run of the continuation, `event_loop.timed_out()` included, instead
  of answering the timeout yourself: a `release()` in that run would close
  the socket while the runtime still watches it
  ([vanilla#342](https://github.com/enghitalo/vanilla/issues/342)).
  `Pool.new` fails for an origin that does not resolve, so one
  provider's DNS outage at boot stops the server: `allow_unresolved` (with a
  `Resolver`) starts that pool empty instead, once the lookup gives up, and
  its calls fail at once with `.dns` until the name resolves. An exchange's
  views (`body_view`, `header_value`) borrow its buffer until `release()`.
  Request heads are validated (a CR/LF/NUL in a target or a header fails the
  exchange instead of injecting a line); share one `tls.new_client` config
  across workers. An HTTPS origin may be an IP address: its certificate must
  then carry it as an `IP:` SAN, as for a database (below). See
  [examples/https_upstream](../examples/https_upstream/src/main.v).
- Talk TLS to any database that is not on the same host: `ssl_mode:
  .verify_full` (with `ssl_root_cert` for a private CA; the system bundle
  otherwise) is what managed PostgreSQL needs (Aurora DSQL, RDS with
  `rds.force_ssl`, Cloud SQL, Azure, Supabase, Neon) and the only mode that
  authenticates the server — `.require` encrypts against a passive eavesdropper
  but accepts any certificate. Build with `-d vanilla_tls` (Mbed TLS 4, the
  library the HTTPS server uses); without it every TLS mode fails to connect
  rather than falling back to plaintext. The query path is unchanged: the same
  pool, the same `watch_fd_persistent` parking, zero allocations per query;
  the trusted CAs are parsed once per pool and each connection's TLS session
  is allocated once and re-armed on every re-dial. TLS 1.3 only. To reach the
  database by IP address, its certificate must carry that address as an `IP:`
  SAN: `.verify_full` matches an IP host (`10.0.0.5`, or any spelling
  getaddrinfo dials as an address, such as `fe80::1%eth0`) against iPAddress
  SANs only (never a `DNS:` spelling, a wildcard or the CN) and sends it no
  SNI (RFC 9525, RFC 6066; CPython's `ssl` does the same for `10.0.0.5`).
  That is stricter than libpq, whose `verify-full` also takes a `DNS:` or CN
  spelling of the IP: a certificate psql accepts by IP may need an `IP:` SAN
  here.
- For token authentication (Aurora DSQL, RDS / Aurora IAM), where the server
  asks for a short-lived token as a cleartext password over TLS: set
  `allowed_auth: [.cleartext_password]` with `ssl_mode: .verify_full`, and
  `password_fn` to mint the token. It is called once per connection attempt
  (each pooled connection's bring-up, every re-dial), on the worker thread:
  sign locally, never fetch over the network there. pg_async refuses to send
  a cleartext password over plaintext, or when `allowed_auth` does not list it
  (the default is SCRAM only). Keep connections younger than the server's own
  cap (DSQL closes them at 60 min) with `max_lifetime_ms` and
  `lifetime_jitter_ms`, and run the maintenance timer: it recycles a due
  connection, one at a time, after its pipelined queries drain, so no request
  meets the server's close or waits on the re-dial. `params:
  {'application_name': 'orders-api'}` names the sessions in
  `pg_stat_activity`.

**Don't**

- Open/close a socket or connection inside every handler invocation.
- Block the worker on a DB/upstream call — `watch` + `.suspend` instead.
- Park on a database or an upstream with no deadline: one that stops
  answering then holds every request parked on it, for good
  (`Limits.park_timeout_ms`, `watch_fd_deadline`, above).
- Return `200` for a request whose query was shed: empty data for a read
  that never ran, or success for a *write* that never happened (a lie about a
  mutation). `503` with `Retry-After` is the honest answer to a `Shed`
  ([vanilla#51](https://github.com/enghitalo/vanilla/issues/51)).
- Log synchronously to disk on the hot path — batch or hand off (see
  [examples/middleware](../examples/middleware) access log).

---

## 6. Concurrency: no shared mutable state without protection

The server is multi-threaded, lock-free, and uses `SO_REUSEPORT`. Memory safety
is a first-class guarantee — keep it that way.

**Do**

- Prefer per-connection / per-request state over global state.
- If you must share, protect it (atomics, channels, or a lock) and measure the
  cost.
- Verify with the race detector before merging — ThreadSanitizer, with the V
  file:line stacks of both accesses in each report:

  ```sh
  v -race -o vanilla .
  ./vanilla          # drive it with real traffic; exit status 66 = a race was found
  v -race test tests/
  ```

  CI runs the epoll e2e suites under `-race`
  ([race_detector.yml](../.github/workflows/race_detector.yml)). Prefer it to
  `valgrind --tool=helgrind`, which does not model C11 atomics and reports
  atomically published data (the BirthQueue ring, #164) as races.

- Reach a connection from another thread through its `core.ConnHandle`
  (`post_wake` / `post_bytes`, `ServerConfig.push_mailbox_slots`): the post
  goes through the owning worker's mailbox and its wake fn writes the bytes,
  on that worker, in order with everything else the connection sends. Keep
  your registries keyed by handle, and drop a handle in the wake fn's
  `.closed` (see [examples/websocket_chat](../examples/websocket_chat/src/main.v)
  and [examples/sse](../examples/sse/src/main.v)).
- Cache what belongs to a connection (peer credentials read once with
  `socket.peer_cred`, the peer's address, a request count) under
  `event_loop.conn_id()`, never under `client_fd` alone. The kernel gives
  the fd number to the next connection as soon as this one closes, maybe on
  another worker; the id is never given to another connection in the
  process. Nothing tells a handler that its HTTP/1.1 connection closed, so
  keep such state in a per-worker table indexed by fd, with the id beside
  the value: a slot whose id is not the current one is an earlier
  connection's, so overwrite it (a map keyed by the id would only grow). An
  id of 0 means unknown (no client, a tombstone's run, or the poll
  backend): don't cache then
  ([vanilla#350](https://github.com/enghitalo/vanilla/issues/350)).

**Don't**

- Mutate a package-level `mut` variable from a handler.
- Assume handlers run serially — they don't.
- `send()` to a connection's fd from another thread, or keep connections in a
  registry by fd number: the write races the worker's own flush and skips its
  backpressure, and a number the kernel reused after a disconnect delivers to
  another client.
- Cache per connection what a request's own headers establish
  (`Authorization`, a session cookie): a reverse proxy's pooled upstream
  connection carries many users' requests, and a server must not assume two
  requests on one connection come from the same user agent (RFC 9110 §3.3).

---

## 7. Follow the HTTP standards

vanilla targets [RFC 9112](https://datatracker.ietf.org/doc/rfc9112/) and the
[IANA Field Name Registry](https://www.iana.org/assignments/http-fields/http-fields.xhtml).

**Do**

- Use canonical, registered header field names.
- Frame bodies by `Content-Length` or `Transfer-Encoding: chunked` — never
  guess.
- Return correct status codes and reason phrases.
- Treat header names case-insensitively when matching.
- Close the connection when the client asks. A request whose `Connection`
  lists `close` MUST have its connection closed after its response (RFC 9112
  §9.6). Neither the core nor the library reads `Connection` for you: like
  every other header, the handler reads it from the raw request and decides.
  Say `Connection: close` in the response (a SHOULD) and return `.close`.
  [examples/conformance](../examples/conformance/src/main.v)'s `wants_close`
  is one way to read it. vanilla does not support HTTP/1.0, so nothing applies
  its close-by-default (RFC 9112 §9.3); a handler that accepts HTTP/1.0
  decides that itself, as conformance does. The other examples skip this
  check, as most skip `validate_http1()`: each shows one feature, and
  conformance is the one written to be correct.

**Don't**

- Emit non-standard headers when a registered one exists.
- Send a body with a status that forbids one (`204`, `304`).

---

## 8. Security defaults

- Validate and bound every input: enforce request-size limits
  (see [examples/request_limits](../examples/request_limits)).
- Add the standard protective headers
  (see [examples/security_headers](../examples/security_headers)).
- Apply CORS, CSRF, and rate limiting where relevant
  ([cors](../examples/cors), [csrf](../examples/csrf),
  [rate_limit](../examples/rate_limit)).
- Never reflect raw user input into responses without encoding (`json.encode`
  for JSON, escape for HTML).
- Don't leak internal errors to clients — log detail server-side, return a
  generic message.
- Never `panic` on request input; answer a `4xx`/`5xx` instead. A V `panic`
  exits the whole process (all workers, every open connection), not just the
  worker that hit it, and vanilla installs no recovery around handler calls.
  Run the server under a supervisor that restarts it (systemd `Restart=always`,
  a container restart policy).

---

## 9. Test without a running server

Handlers are pure, so you can feed them raw requests directly via
`handle_request()` — no listening socket required.

**Do**

- Write end-to-end tests that pass raw request bytes and assert on the response
  bytes (see [examples/simple](../examples/simple) `*_test.v`).
- Cover malformed input, truncated bodies, and oversized requests.
- Exercise edge cases with raw requests:

  ```sh
  printf "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n" \
    | nc localhost 3000
  ```

See the README's [End-to-End Testing](../README.md#end-to-end-testing) section
for both layers (in-process and over a real socket), and
[VTEST.md](VTEST.md) for the `vtest` scripted client that drives a running
server.

---

## 10. Benchmark before and after every perf change

Performance claims must be measured, not assumed.

**Do**

- Wipe caches (`v wipe-cache`) and free the port between runs; sandboxed `wrk` is
  noisy — prefer A/B comparisons or a micro-benchmark.
- Build with `-prod` for any timing run; build `-prod -gc none` to match
  production.
- To tell a real change from machine noise, drive micro-benchmarks through
  [`bench/measure.sh`](../bench/measure.sh). It pins the work to one core, prints
  the environment that shaped the numbers (governor, turbo, SMT sibling) with the
  exact fix when it isn't quiesced, and reports the **minimum** across N runs — not
  the mean. The minimum is the right estimator: every source of noise (an
  interrupt, a migration, a turbo step-down) only makes a run *slower*, so the
  fastest run is closest to the true cost. The reported spread is your noise floor
  — a delta smaller than the spread is not measurable on that machine.

  ```sh
  v -prod -gc none -o /tmp/bench bench/request_parser/request_parser_bench.v
  bench/measure.sh /tmp/bench              # min / median / spread
  BENCH_PERF=1 bench/measure.sh /tmp/bench # + perf stat (cycles, IPC, misses)
  ```

  ```sh
  v -prod -gc none .
  wrk -H 'Connection: keep-alive' --connections 512 --threads 16 \
      --duration 10s http://localhost:3000
  ```

- For any change that touches allocation, **also check the RSS slope under `-gc
  none`** (it must be flat) — measure the growth *in excess of a Boehm build's*,
  and use callgrind to attribute any residual per-request allocation by call
  site. See [V_PERF_TOOLBOX.md](V_PERF_TOOLBOX.md) ("Profiling allocations").
- Confirm perf changes on a **high-core** run, not just a laptop: a couple of
  small per-request allocs look like noise at 4–16 cores but can be a multiple-x
  swing at 64 (and under `-gc none`, a runaway leak at scale).

**Don't**

- Compare a `-prod` build against a debug build.
- Report a single noisy run as a result.
- Trust a flat RSS line alone — subtract the Boehm floor first (see above).

---

## Checklist before every commit / PR

- [ ] **`v fmt -w .` run from the repo root, changes included.** CI gates on
      `v fmt -verify .` with the V pinned in `.v-version` — an unformatted file
      (even a pre-existing one a newer formatter rule now rewrites) fails the
      whole PR.
- [ ] Handler stays a pure `(request) -> response` function.
- [ ] No new hidden I/O or shared mutable state on the hot path.
- [ ] Responses carry correct framing and standard headers.
- [ ] Inputs are bounded and validated.
- [ ] Tests added/updated (raw-request E2E where it fits).
- [ ] `v -race` clean; benchmark shows no regression.
- [ ] No new abstraction layer that wasn't strictly necessary.
