# http2_cleartext — HTTP/2 and HTTP/1.1 on one port, one handler

HTTP/2 over plain TCP with prior knowledge
([RFC 9113 §3.3](https://www.rfc-editor.org/rfc/rfc9113#section-3.3)): the
client opens with the HTTP/2 connection preface instead of an HTTP/1.1
request. The same port keeps serving HTTP/1.1, and the same `handle` function
answers the requests of both protocols, but for the few that HTTP/2 answers on
its own native path.

It is the second user of the core's takeover seam, after
[websocket_echo](../websocket_echo/). The first 18 bytes of the preface,
`PRI * HTTP/2.0\r\n\r\n`, parse as an HTTP/1.1 request, so they reach
`handle`, which flips the connection to the [http2](../../http2/) module's
`ServerConn` and answers with the server's SETTINGS frame. A bridge then
translates each HTTP/2 request into HTTP/1.1 bytes, calls `handle`, and
re-frames the HTTP/1.1 response as HEADERS + DATA frames. The HTTP/1.1 path
is untouched. Before the bridge, a native path ([native.v](src/native.v)) answers
the routes that are worth it from the decoded request itself.

## Run

```sh
v -prod run examples/http2_cleartext/src
```

It listens on `:3000` (fixed in [main.v](src/main.v)). The epoll and
io_uring (Linux), kqueue (macOS) and IOCP (Windows) workers can take a
connection over. On the poll backend, and in a build compiled with tcc (the usual compiler without
`-prod`), the preface gets `501 Not Implemented`. The client needs HTTP/2
support (`curl -V` lists `HTTP2`).

| Route | Answer |
|---|---|
| `GET /` | `hello over one handler` |
| `POST /echo` | the request body |
| `GET /slow` | `slow done`, after a 30 ms timer (an async route) |
| `GET /events` | server-sent events, one per second (HTTP/2 only) |
| anything else | 404 |

```sh
curl -i --http2-prior-knowledge http://localhost:3000/
```

```
HTTP/2 200
content-type: text/plain
content-length: 23

hello over one handler
```

```sh
curl -i --http2-prior-knowledge -d 'ping' http://localhost:3000/echo
```

```
HTTP/2 200
content-type: application/octet-stream
content-length: 4

ping
```

The async route parks the stream on a timer fd (a timerfd on Linux, a kqueue
holding one timer on macOS) and resumes it when the timer fires. Windows has no
such fd: `/slow` and `/events` answer `501` there.

```sh
curl -i --http2-prior-knowledge -w 'time_total=%{time_total}\n' http://localhost:3000/slow
```

```
HTTP/2 200
content-type: text/plain
content-length: 10

slow done
time_total=0.031120
```

Server-sent events, on a stream that stays open while the connection serves
others. For HTTP/1.1 see [examples/sse](../sse/).

```sh
curl -N --http2-prior-knowledge http://localhost:3000/events
```

```
data: tick

data: tick
```

The other routes over HTTP/1.1 on the same port:

```sh
curl -i http://localhost:3000/slow
```

```
HTTP/1.1 200 OK
Content-Type: text/plain
Content-Length: 10
Connection: keep-alive

slow done
```

There is no `Upgrade: h2c` handshake, which RFC 9113 §3.1 deprecates:
`curl --http2` (which tries that upgrade) gets a plain HTTP/1.1 answer. A request with a version other than
`HTTP/1.0`/`HTTP/1.1` that is not the preface (`GET / HTTP/2.0`, say) gets a
GOAWAY frame with `PROTOCOL_ERROR`, then the connection closes.

## Over TLS: ALPN picks h2

Built with `-d vanilla_tls` on Linux or macOS, the example also listens on `:3443` with HTTPS
(a self-signed localhost certificate, so clients pass `-k`), serving the
same `handle`. Browsers only speak HTTP/2 this way: the client offers its
protocols in the TLS handshake (ALPN, RFC 7301), and the server picks the
first of its own list that the client offers. `https_config` lists `h2`, then
`http/1.1`. A client that gets `h2` still opens with the connection preface
(RFC 9113 §3.4), so the connection flips exactly as on `:3000`; one that
offers only `http/1.1` is served HTTP/1.1. A tcc build cannot take the
preface over, so it offers `http/1.1` alone: use `-prod` or `-cc gcc`.

```sh
v -prod -d vanilla_tls run examples/http2_cleartext/src
```

```sh
curl -k -i --http2 https://localhost:3443/
```

```
HTTP/2 200
content-type: text/plain
content-length: 23

hello over one handler
```

A TLS server advertises only `http/1.1` unless told otherwise
(`tls.default_alpn`): offer `h2` (`Config.set_alpn('h2,http/1.1')`) only
from a handler that takes the preface over, as this one does.

## How it works

- **Preface, then takeover.** `handle` spots `PRI *`, takes a
  `BridgeState` holding `http2.new_server_conn()`, and calls
  `core.queue_takeover(http2_takeover_conn, bridge)` before writing anything.
  If that fails it answers `cannot_takeover_response` (501); otherwise it
  appends the server preface with `write_server_preface`. The `SM\r\n\r\n`
  tail of the client preface, already in the read buffer, goes to the
  takeover handler.
- **`http2_takeover_conn`** (a `core.ConnHandler`) runs `ServerConn.consume`,
  which handles SETTINGS, PING and WINDOW_UPDATE itself and returns complete
  requests. Each goes to `native_route`, and what that leaves, to
  `serve_http2_request`.
- **The native path.** `native_route` matches `req.method()` and `req.path()`,
  and answers on the `ServerConn` itself: `write_response_headers` with an HPACK
  block that is a `const`, then `write_response_data`. A `GET /` takes 4,000
  instructions this way, and 9,500 over the bridge (32 streams, `-prod -gc
  none`). Start with the bridge, which gives HTTP/2 to a handler as it is, and
  move the routes that are asked for the most. What it returns false for costs
  about 200 instructions more over the bridge than without it.
- **Answers in parts.** `GET /events` leaves its response open
  (`write_response_body` with `end_stream: false`) and waits on a timer with
  `event_loop.watch_fd_stream`; each tick writes one more part. It looks at
  `conn.unsent(stream_id)` first: a client whose window has no room for the last
  event misses the next, instead of having them all kept for it. A reset stream's
  timer is closed by the worker. A shutdown ends the stream at its next tick, once
  the client has taken what was left of it.
- **The bridge.** `serve_http2_request` writes an HTTP/1.1 request from the
  pseudo-headers and fields, dropping connection-specific ones
  (RFC 9113 §8.2.2), and calls `handle`. `frame_h1_response` parses the reply
  with the `http1_1/client` codec (`frame_response`, `status_code`,
  `head_len`, `body_bounds`), HPACK-encodes the status and lowercased fields
  (`append_response_fields`), and sends the body as a `vbytes` view in DATA
  frames. The request, response and header buffers live in `BridgeState` and
  are cleared and reused for every request on the connection. The HTTP/2
  decoding reuses its buffers the same way: once a connection is warm, a
  request allocates nothing.
- **Async over both protocols.** `slow_route` arms a 30 ms timer fd with
  `event_loop.watch_fd` and returns `.suspend`
  ([BEST_PRACTICES §5](../../docs/BEST_PRACTICES.md#5-side-effects-go-through-the-async-runtime--pools-off-the-hot-path)).
  Over HTTP/1.1 the engine parks the request. Over HTTP/2 the bridge passes a
  capture `EventLoop` whose `capture_register` records the watch instead of
  arming it, and then makes the wait itself, with `event_loop.watch_fd_stream`
  ([stream_wait.v](src/stream_wait.v)): the stream waits, and the connection
  goes on with the others. Every stream may wait at once. `bridge_wake` is their
  continuation: it runs the application's, and answers the stream when that is
  done. A stream's wait (`StreamWait`: the stream's id, the application's
  continuation and payload, the response so far) comes from the worker's pool:
  waiting and resuming allocate nothing.
  - An application behind the bridge is written as for HTTP/1.1. The
    differences are listed at the top of [stream_wait.v](src/stream_wait.v).
    The one to know: several requests of one connection run at once, so what
    belongs to a request goes in its `watch_payload`, never in a table under
    `client_fd` or `event_loop.conn_id()`.
  - A response goes out when it is complete: server-sent events are the native
    path's. A stream that writes without end is reset when 8 MiB wait on its
    connection.
  - A reply due on a fd the application owns (a pooled database connection,
    `watch_fd_persistent`) is consumed in its turn even when its stream was
    reset meanwhile, or its client left: it never reaches the next request on
    that fd. With 128 replies due, a connection's new requests get
    `REFUSED_STREAM` until one comes.
  - Epoll, io_uring and kqueue have such waits. On IOCP a stream that parks is reset
    (`INTERNAL_ERROR`).
- **Pooled connection state.** Under `-gc none` nothing is freed, so state
  allocated for each connection would grow the process with every client that
  comes and goes. `make_state` gives each worker a pool (`Worker`): the
  preface takes a `BridgeState` from it (`take_bridge`), and the connection's
  `.closed` wake, its last call on every close path, resets it
  (`ServerConn.reset` included) and gives it back (`bridge_event`). Once a
  worker has seen its peak of concurrent connections, a new one allocates
  nothing. A buffer that a large body grew past 16 KiB is freed, not pooled.
- **Bounds on a client that does not take its responses.** What a connection
  keeps for a client whose flow-control window is shut is capped at 8 MiB
  (`core.max_pending_write_bytes`) beside its largest response, which is kept
  whole: the response that would pass it gets `RST_STREAM`
  (`ENHANCE_YOUR_CALM`).
- **Large answers go out in parts.** The worker closes a connection with 8 MiB
  unsent, and one read can complete 128 requests. So the bridge hands over 4 MiB
  at a time (`output_limit`, `ServerConn.limit_output`): the rest of a response
  waits until the worker says that everything is sent (`event_loop.wake_on_flush`,
  the `.flushed` wake), and goes on then, in turns with the others. The requests
  that come meanwhile wait unserved, and so do those of a client whose connection
  window is shut with 2 MiB of answers behind it (`backlog_limit`). 128 uploads
  that end together are all served, whatever their answers add up to, and a slow
  client delays nobody but itself. Two kinds of answers can still pass the 8 MiB
  above and be reset: those of streams that waited, there already when they
  come, and those larger than a stream's window for a client that opens the
  connection's. Holding requests back for the latter would let a stream the
  client has paused stop all the others.
- **Bounds on the request bodies.** One body is capped at 8 MiB, as over
  HTTP/1.1: a larger one closes the connection. Above 8 MiB of bodies together
  on one connection, only the stream with the most of its body here gets its
  flow-control window back, until its request ends; then the next one does.
  The client waits with the others and is refused nothing. What counts is the bodies still
  arriving and those of requests not answered yet. Each stream may still send
  what is left of its window, so 8 MiB is where the waiting starts, not a
  ceiling: a client that tries can bring it to about 32 MiB.
- **An upload that pauses is reset.** A request whose body has not gone on for
  `limits.read_timeout_ms` (10 s here, as for a whole HTTP/1.1 request) gets
  `RST_STREAM` (`CANCEL`), its memory is freed, and the connection goes on
  (`ServerConn.limit_body_wait` and `end_stalled`, on the connection's
  `event_loop.wake_after` timer: one for all its uploads, armed only while there
  is one). The time of an upload that waits for its window does not run. The one
  the others wait for has to send 16 KiB each time, not a byte. What counts is
  whole frames, so 16 KiB in that time is the least that is always enough. The
  time does run while the window that lets an upload go on is on its way: a
  client that takes longer than that to read the responses ahead of it loses the
  upload.
- **Graceful shutdown.** On `Server.shutdown()` the same wake fn sends GOAWAY
  naming the last stream the server will answer (RFC 9113 §6.8). The open
  streams finish, those that wait included, and the connection closes after
  them; a stream the client opened before it read the GOAWAY is refused, so it
  can be retried elsewhere. On epoll, io_uring and kqueue `Server.shutdown()` waits, up to
  its grace, until each connection has answered its streams, a response the
  client's window still holds back and a request body still arriving included.
- **Static parts are consts.** The HTTP/1.1 responses are `const`s; the echo
  head is framed with `core.append_str` and `write_int` (a `strconv.write_dec`
  into a stack scratch) ([BEST_PRACTICES §3b](../../docs/BEST_PRACTICES.md#3b-dynamic-responses--append-parts-straight-into-out)).

## Tests

```sh
v -cc gcc test examples/http2_cleartext/src
```

`-cc gcc` matters: under tcc the takeover is unavailable (the preface gets
a 501), so the end-to-end test skips itself and plain `v test` passes
without exercising it. [main_test.v](src/main_test.v) runs without sockets:
the HTTP/1.1 routes, the native path against the bridge, server-sent events to a
client that reads and to one that does not, the GOAWAY for a non-HTTP/1.x version, the 501 when no
worker can take over, and the whole bridge driven as a bare `ConnHandler`
(GET, POST with a body, a peer GOAWAY that keeps the connection serving, a
stream that parks and resumes, one that cannot wait, a wait that outlives its
connection, a partial frame, a burst whose answers go out in parts), and checks
that parking and resuming a stream allocate nothing, and that a shutdown lets a
parked stream finish. One test uses a server: 128 uploads of 112 KiB that end
together.
[server_end_to_end_test.v](src/server_end_to_end_test.v) drives a real
server (epoll and io_uring on Linux, kqueue on macOS, IOCP on Windows) through `vtest`: the
preface, requests and a PING on one connection, HTTP/1.1 on another connection
to the same port, and (not on Windows) `/slow` over both protocols, with `/` on
another stream not waiting behind the parked one, `/slow` on 3 and on 128
streams at once, `/events` beside other requests, and a graceful shutdown while
streams wait.
[shared_fd_end_to_end_test.v](src/shared_fd_end_to_end_test.v) runs an
application whose requests share one fd, as those of a pooled database
connection do: streams reset, timed out and answered early, and clients that
leave, with every reply still reaching its own request.
[churn_test.v](src/churn_test.v) opens and closes 2000 connections and checks
that the heap does not grow; it measures only on Linux in a `-gc none` build
(`v -gc none -cc gcc test examples/http2_cleartext/src`).
[tls_end_to_end_test.v](src/tls_end_to_end_test.v) negotiates `h2` and
`http/1.1` over TLS; it skips itself without `-d vanilla_tls`
(`v -d vanilla_tls -cc gcc test examples/http2_cleartext/src`).

CI also runs the [h2spec](https://github.com/summerwind/h2spec) conformance
suite against this server, in cleartext
([conformance_h2spec.yml](../../.github/workflows/conformance_h2spec.yml)) and
over TLS ([tls_backend.yml](../../.github/workflows/tls_backend.yml)).

## See also

- [examples/websocket_echo](../websocket_echo/) — the takeover seam with WebSocket
- [examples/async_timer](../async_timer/) — the timerfd park on its own
- [http2/](../../http2/) — frames, HPACK and the `ServerConn` state machine
