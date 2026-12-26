module main

// HTTP/2 over cleartext TCP with prior knowledge (RFC 9113 §3.3) — the second
// consumer of the conn-mode seam (issue #136), and the reason the seam
// reserved an http2 arm: one engine, one application handler, now three wire
// protocols (HTTP/1.1, WebSocket, HTTP/2) on the same port.
//
// How the connection flips: an http2 client's first bytes are the connection
// preface `PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n`. Its first 18 bytes parse as a
// complete HTTP/1.1 request (method PRI, target *, empty header section), so
// it reaches `handle` like any request. The handler queues the takeover,
// appends the server preface (a SETTINGS frame) as its switching response,
// and returns `.done` — the engine flushes the SETTINGS and routes every
// later burst (starting with the `SM\r\n\r\n` tail already in the read
// buffer) to `http2_takeover_conn`.
//
// How requests are served: the http2.ServerConn state machine surfaces each
// COMPLETE request. native.v answers the ones that are worth it as they are. For
// the others the bridge (bridge.v) translates the request to HTTP/1.1 bytes,
// calls the SAME `handle` the h1 path uses (a core.Handler is bytes-in/bytes-out:
// nothing http1-specific about the contract), then re-frames the h1 response as
// HEADERS + DATA with the http1_1.client response codec doing the parsing.
// The translation and the re-framing run in per-connection buffers that are
// reused for every request (BridgeState), and what a stream that waits has
// written so far in its pooled StreamWait. The
// http2 library decodes into buffers it reuses too, so a warm connection
// allocates nothing per request; the h1 hot path is untouched either way.
//
// Async routes work over BOTH protocols (the issue #136 follow-up: .suspend
// is legal for ConnHandlers): GET /slow parks on a timer fd (a timerfd on
// Linux, a kqueue holding one timer on macOS). Served over h1
// the ENGINE parks the request. Served over http2 the bridge hands the app a
// CAPTURE event loop — the watch the app arms is recorded, re-armed on the
// real loop with a bridge continuation, and the app's resumed h1 response is
// re-framed for exactly the stream that parked. Other streams in the same
// burst, and later ones, are served while it waits: as many streams wait at
// once as a connection may have open (stream_wait.v, which also says what an
// application served over both protocols has to know).
//
// Try it (prior knowledge, no upgrade dance):
//   curl --http2-prior-knowledge http://localhost:3000/
//   curl --http2-prior-knowledge -d 'ping' http://localhost:3000/echo
//   curl --http2-prior-knowledge http://localhost:3000/slow
//   curl -N --http2-prior-knowledge http://localhost:3000/events
// and over TLS, negotiated with ALPN, in a -d vanilla_tls build:
//   curl -k --http2 https://localhost:3443/
import core
import http1_1.request_parser
import http1_1.response
import http2
import server
import strconv
import tls
import transport

// https_port is the HTTPS listener's (serve_https): HTTP/2 over TLS, negotiated
// with ALPN, beside the cleartext one on :3000.
const https_port = 3443

const home_response = 'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 23\r\nConnection: keep-alive\r\n\r\nhello over one handler\n'
const not_found_response = 'HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n'
// 501: this worker/backend cannot take connections over (queue_takeover
// returned false) — answering the preface with h1 bytes the client can see
// beats leaving it to time out on a half-spoken protocol.
const cannot_takeover_response = 'HTTP/1.1 501 Not Implemented\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'
const echo_head_prefix = 'HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: '
const echo_head_suffix = '\r\nConnection: keep-alive\r\n\r\n'

const slow_response = 'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 10\r\nConnection: keep-alive\r\n\r\nslow done\n'
const slow_unavailable_response = 'HTTP/1.1 501 Not Implemented\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n'

const get_method = 'GET'.bytes()
const post_method = 'POST'.bytes()
const pri_method = 'PRI'.bytes()
const root_path = '/'.bytes()
const echo_path = '/echo'.bytes()
const slow_path = '/slow'.bytes()
const star_target = '*'.bytes()

const h1_line_suffix = ' HTTP/1.1\r\n'
const http11_version = 'HTTP/1.1'.bytes()
const http10_version = 'HTTP/1.0'.bytes()
const h1_host_prefix = 'host: '
const h1_content_length_prefix = 'content-length: '
const h1_header_sep = ': '
const crlf = '\r\n'

// slice_eq compares a request Slice against a small const byte pattern.
@[direct_array_access]
fn slice_eq(buf []u8, s request_parser.Slice, want []u8) bool {
	if s.len != want.len {
		return false
	}
	for i in 0 .. want.len {
		if buf[s.start + i] != want[i] {
			return false
		}
	}
	return true
}

// write_int appends n's decimal digits — itoa into a stack scratch, then
// push_many (docs/BEST_PRACTICES.md: no `.str()` on the serving path).
fn write_int(mut out []u8, n i64) {
	mut scratch := [24]u8{}
	mut view := unsafe { (&scratch[0]).vbytes(scratch.len) }
	written := strconv.write_dec(n, mut view)
	if written > 0 {
		unsafe { out.push_many(&scratch[0], written) }
	}
}

// handle serves BOTH protocols: h1 requests directly, and the http2
// connection preface by flipping the connection's mode. The http2 bridge calls
// this same function for every http2 request that native_route leaves to it.
fn handle(req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	hr := request_parser.decode_http_request(req) or {
		res << response.tiny_bad_request_response
		return .close
	}
	if slice_eq(hr.buffer, hr.method, pri_method) && slice_eq(hr.buffer, hr.path, star_target) {
		return take_over(mut res, worker_state, mut event_loop)
	}
	if !slice_eq(hr.buffer, hr.version, http11_version)
		&& !slice_eq(hr.buffer, hr.version, http10_version) {
		// Not an HTTP/1.x request — a garbled http2 connection preface. Speak
		// the language the peer attempted: a GOAWAY(PROTOCOL_ERROR) frame,
		// then drop the connection (RFC 9113 §3.5). h1 error bytes here would
		// only feed a confused http2 frame parser on the other side.
		http2.write_goaway(mut res, 0, .protocol_error)
		return .close
	}
	return app_route(hr, mut res, mut event_loop)
}

// take_over answers the http2 client connection preface. Takeover FIRST: only
// answer with the server preface if this worker can actually flip the mode. Out
// of line: once per http2 connection, in the way of every h1 request.
@[noinline]
fn take_over(mut res []u8, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut bridge := take_bridge(worker_state)
	if !core.queue_takeover(http2_takeover_conn, voidptr(bridge)) {
		give_back_bridge(worker_state, mut bridge) // never handed out
		core.append_str(mut res, cannot_takeover_response)
		return .close
	}
	// The connection's close gives its state back (#269): the wake fn's
	// .closed is its last call, on every close path. Where it cannot
	// subscribe, the worker does not take the connection over either: a
	// preface with a body so large that the worker streams it.
	if event_loop.subscribe(bridge_event, voidptr(bridge)).is_nil() {
		core.take_queued_takeover()
		give_back_bridge(worker_state, mut bridge)
		core.append_str(mut res, cannot_takeover_response)
		return .close
	}
	bridge.conn.limit_output(output_limit)
	bridge.conn.limit_body_wait(upload_wait_ms(worker_state))
	bridge.conn.write_server_preface(mut res)
	return .done
}

// app_route is the application: plain h1 routes, protocol-blind. Async routes
// park through event_loop — over h1 that is the engine's loop; over http2 it
// is the bridge's capture loop (see serve_http2_request).
fn app_route(hr request_parser.HttpRequest, mut res []u8, mut event_loop core.EventLoop) core.Step {
	if slice_eq(hr.buffer, hr.method, get_method) && slice_eq(hr.buffer, hr.path, root_path) {
		core.append_str(mut res, home_response)
		return .done
	}
	if slice_eq(hr.buffer, hr.method, get_method) && slice_eq(hr.buffer, hr.path, slow_path) {
		return slow_route(mut res, mut event_loop)
	}
	if slice_eq(hr.buffer, hr.method, post_method) && slice_eq(hr.buffer, hr.path, echo_path) {
		core.append_str(mut res, echo_head_prefix)
		write_int(mut res, i64(hr.body.len))
		core.append_str(mut res, echo_head_suffix)
		if hr.body.len > 0 {
			unsafe { res.push_many(&hr.buffer[hr.body.start], hr.body.len) }
		}
		return .done
	}
	core.append_str(mut res, not_found_response)
	return .done
}

// slow_route parks the request on a one-shot 30 ms timer fd (timer_linux.c.v):
// the async_timer idiom. Served over h1 the ENGINE parks the request; served
// over http2 the BRIDGE captures the watch and parks the stream. Same handler,
// both protocols. Without timer fds the route degrades to a sync 501.
fn slow_route(mut res []u8, mut event_loop core.EventLoop) core.Step {
	timer := open_timer(30, false)
	if timer < 0 {
		core.append_str(mut res, slow_unavailable_response)
		return .done
	}
	event_loop.watch_fd(timer, .readable, slow_done, unsafe { nil })
	return .suspend
}

// slow_done runs when the timer has fired: close it (the request owns it),
// append the response, and finish.
fn slow_done(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	transport.close_fd(ready_fd)
	core.append_str(mut out, slow_response)
	return .done
}

// https_config is the TLS identity of the HTTPS listener: a self-signed
// localhost certificate (clients pass -k), whose ALPN list offers h2 first
// (RFC 7301, RFC 9113 §3.2). That is how browsers reach HTTP/2: they offer
// both in the handshake, the server picks h2, and they open with the same
// connection preface a prior-knowledge client sends, so `handle` flips the
// connection as on the cleartext port. A TLS server advertises only http/1.1
// unless told otherwise (tls.default_alpn): offer h2 only where the handler
// can take the preface over, which a tcc build cannot. Fails in a build
// without -d vanilla_tls.
fn https_config() !&tls.Config {
	cfg := tls.new_self_signed()!
	$if !tinyc {
		cfg.set_alpn('h2,http/1.1')!
	}
	return cfg
}

// limits are the server's deadlines. read_timeout_ms is what a whole HTTP/1.1
// request may take. On an HTTP/2 connection it is what a frame may take, or the
// worker closes the connection, and what an upload may pause for between two of
// them (Worker.upload_wait_ms). There is no write_timeout_ms: it does not start
// again as the client reads, so it would cut the connection of a client that is
// slow to read a large response, with all its streams.
const limits = server.Limits{
	read_timeout_ms: 10_000
	idle_timeout_ms: 60_000
}

// listener_config is what the example's two listeners share.
fn listener_config(backend server.IOBackend) server.ServerConfig {
	return server.ServerConfig{
		port:                 3000
		io_multiplexing:      backend
		handler:              handle
		make_state:           make_worker
		limits:               limits
		// A subscribed connection that has this much unsent is closed when its
		// wake fn runs (bridge_event). An h2 connection's unsent bytes are
		// responses, not pushes: the bound every connection has.
		push_watermark_bytes: core.max_pending_write_bytes
	}
}

// serve_https runs the same handler on a second listener, in a thread of its
// own: a server serves either plain HTTP or HTTPS. Each has a worker per
// core; with real traffic on both, split the cores (ServerConfig.workers).
fn serve_https(backend server.IOBackend) ! {
	mut srv := server.new_server(server.ServerConfig{
		...listener_config(backend)
		port:       https_port
		tls_config: https_config()!
	})!
	spawn fn [mut srv] () {
		srv.run()
	}()
	println('HTTP/2 over TLS (ALPN h2) + HTTP/1.1 on https://localhost:${https_port}')
	println('  curl -k --http2 https://localhost:${https_port}/')
}

fn main() {
	// The epoll and io_uring (Linux), kqueue (macOS) and IOCP (Windows) workers
	// take connections over (issue #136), HTTPS ones included, but for io_uring,
	// which has no TLS: elsewhere
	// queue_takeover reports false and the preface answers 501 instead of a
	// dead SETTINGS. No HTTPS listener on Windows: CI does not build TLS there.
	mut backend := unsafe { server.IOBackend(0) }
	$if linux {
		backend = server.IOBackend.epoll
	}
	$if linux || macos {
		serve_https(backend) or { println('no HTTPS listener: ${err}') }
	}
	mut srv := server.new_server(listener_config(backend))!
	println('HTTP/2 (cleartext, prior knowledge) + HTTP/1.1 on http://localhost:3000')
	println('  curl --http2-prior-knowledge http://localhost:3000/')
	srv.run()
}
