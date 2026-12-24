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
// COMPLETE request; this file translates it to HTTP/1.1 bytes, calls the SAME
// `handle` the h1 path uses (a core.Handler is bytes-in/bytes-out — nothing
// http1-specific about the contract), then re-frames the h1 response as
// HEADERS + DATA with the http1_1.client response codec doing the parsing.
// The translation and the re-framing run in per-connection buffers that are
// reused for every request, a parked stream included (BridgeState). The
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
// burst are served while the parked one waits (v1 limit: one parked stream
// per connection — the engine's one-armed-watch contract; extra parkers are
// refused with RST_STREAM so the client retries).
//
// Try it (prior knowledge, no upgrade dance):
//   curl --http2-prior-knowledge http://localhost:3000/
//   curl --http2-prior-knowledge -d 'ping' http://localhost:3000/echo
//   curl --http2-prior-knowledge http://localhost:3000/slow
import core
import http1_1.client
import http1_1.request_parser
import http1_1.response
import http2
import server
import strconv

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
// connection preface by flipping the connection's mode. The http2 bridge
// below calls this same function for every http2 request.
fn handle(req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	hr := request_parser.decode_http_request(req) or {
		res << response.tiny_bad_request_response
		return .close
	}
	if slice_eq(hr.buffer, hr.method, pri_method) && slice_eq(hr.buffer, hr.path, star_target) {
		// The http2 client connection preface. Takeover FIRST: only answer
		// with the server preface if this worker can actually flip the mode.
		mut bridge := &BridgeState{
			conn: http2.new_server_conn()
		}
		if !core.queue_takeover(http2_takeover_conn, voidptr(bridge)) {
			core.append_str(mut res, cannot_takeover_response)
			return .close
		}
		// The engine keeps `bridge` reachable for the GC through the
		// connection's state once the mode flips (the takeover_state slot).
		bridge.conn.write_server_preface(mut res)
		return .done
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

// BridgeState is the per-connection takeover_state: the http2 protocol state
// plus the bridge's one-parked-stream bookkeeping (the engine's contract
// allows one armed watch per parked connection).
struct BridgeState {
mut:
	conn &http2.ServerConn
	// The parked stream, if any. bridge_park parks at most one stream per
	// connection, so its state lives here and the bridge itself is the watch
	// payload: parking allocates nothing. While `parked`: which stream to
	// answer, the app's continuation and payload, and the h1 response bytes
	// accumulated so far (streamed across multi-hop suspends) in park_res, a
	// buffer of its own because h1_res serves the next request in the burst.
	parked         bool
	park_stream_id u32
	park_cont      core.WakeFn = unsafe { nil }
	park_udata     voidptr
	park_res       []u8
	// Reused across bursts: consume() appends completed requests here, and we
	// clear it each call instead of allocating a fresh slice per readable
	// burst (which would leak under `-gc none`).
	reqs []http2.Http2Request
	// Per-connection scratch reused for EVERY request (cleared, capacity kept):
	// the h1-translation request, the handler's response, the HPACK response
	// block, and the lowercase header-name buffer. Allocating these per request
	// was the dominant `-gc none` leak — a full h1 round-trip's worth of bytes
	// per request, never reclaimed.
	h1_req       []u8
	h1_res       []u8
	resp_block   []u8
	name_scratch []u8
}

// WatchCapture records the ONE watch an app handler arms while served over
// http2. The bridge hands the app a capture EventLoop whose register writes
// here instead of arming anything — the real watch is armed by the bridge
// with its own continuation, so the app's resumed output is re-framed for
// the stream that parked instead of leaking raw h1 bytes onto the wire.
struct WatchCapture {
mut:
	fd       int = -1
	interest core.WatchInterest
	cont     core.WakeFn = unsafe { nil }
	udata    voidptr
}

// capture_register is the RegisterFn installed on the capture loop: it
// records the app's watch instead of arming it (el.reactor smuggles the
// WatchCapture — the capture loop never reaches a real reactor).
fn capture_register(mut el core.EventLoop, ext_fd int, interest core.WatchInterest, cont core.WakeFn, udata voidptr) {
	mut capture := unsafe { &WatchCapture(el.reactor) }
	capture.fd = ext_fd
	capture.interest = interest
	capture.cont = cont
	capture.udata = udata
	el.last_watched = ext_fd
}

// http2_takeover_conn is the core.ConnHandler for a flipped connection: the
// ServerConn consumes frames (answering acks/pings/window updates itself)
// and surfaces complete requests, which are served through `handle`. A
// stream that parks (async route) suspends the connection; the bridge's
// continuation resumes it when the watched fd fires.
fn http2_takeover_conn(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	mut bridge := unsafe { &BridgeState(takeover_state) }
	mut conn := bridge.conn
	bridge.reqs.clear()
	consumed, closing := conn.consume(buf, mut out, mut bridge.reqs)
	mut must_close := closing
	// Index, not `for x in bridge.reqs`: serve_http2_request takes `mut bridge`,
	// and V forbids passing a container as mut while ranging over it. consume
	// already finished appending, so the length is fixed here.
	for i in 0 .. bridge.reqs.len {
		req := bridge.reqs[i]
		if !serve_http2_request(mut bridge, req, mut out, client_fd, worker_state, mut event_loop) {
			must_close = true
		}
	}
	if must_close {
		// The engine tears down any watch armed by a parked stream in this
		// same call (a .close with a live watch never leaks it).
		return consumed, core.Step.close
	}
	if bridge.parked {
		return consumed, core.Step.suspend
	}
	return consumed, core.Step.done
}

// serve_http2_request bridges one http2 request through the h1 handler:
// pseudo-headers become the request line, regular fields carry over
// (connection-specific ones dropped, RFC 9113 §8.2.2), the response head is
// parsed back with the client codec and re-framed as HEADERS + DATA. An app
// handler that suspends parks the stream via bridge_park.
// Returns false when the connection must close afterwards.
fn serve_http2_request(mut bridge BridgeState, req http2.Http2Request, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) bool {
	mut conn := bridge.conn
	mut method := ''
	mut path := ''
	mut authority := ''
	for f in req.headers {
		match f.name {
			':method' { method = f.value }
			':path' { path = f.value }
			':authority' { authority = f.value }
			else {}
		}
	}
	if method == '' || path == '' {
		// Malformed request (§8.3.1) — answer 400 on the stream, keep the
		// connection.
		bridge.resp_block.clear()
		http2.encode_status(mut bridge.resp_block, 400)
		blk := bridge.resp_block
		conn.write_response_headers(mut out, req.stream_id, blk, true)
		return true
	}
	if authority == '' {
		authority = 'localhost'
	}
	// Translate to h1 request bytes in the reused per-connection buffer.
	bridge.h1_req.clear()
	core.append_str(mut bridge.h1_req, method)
	bridge.h1_req << u8(` `)
	core.append_str(mut bridge.h1_req, path)
	core.append_str(mut bridge.h1_req, h1_line_suffix)
	core.append_str(mut bridge.h1_req, h1_host_prefix)
	core.append_str(mut bridge.h1_req, authority)
	core.append_str(mut bridge.h1_req, crlf)
	for f in req.headers {
		if f.name.len == 0 || f.name[0] == `:` {
			continue
		}
		// host rides :authority; connection-specific fields do not exist in
		// http2 and must not be resurrected; te is only ever 'trailers'.
		if f.name == 'host' || f.name == 'te' || is_connection_specific(f.name) {
			continue
		}
		core.append_str(mut bridge.h1_req, f.name)
		core.append_str(mut bridge.h1_req, h1_header_sep)
		core.append_str(mut bridge.h1_req, f.value)
		core.append_str(mut bridge.h1_req, crlf)
	}
	if req.body.len > 0 {
		core.append_str(mut bridge.h1_req, h1_content_length_prefix)
		write_int(mut bridge.h1_req, i64(req.body.len))
		core.append_str(mut bridge.h1_req, crlf)
	}
	core.append_str(mut bridge.h1_req, crlf)
	if req.body.len > 0 {
		unsafe { bridge.h1_req.push_many(&req.body[0], req.body.len) }
	}
	// The same pure handler serves the translated request — against a CAPTURE
	// event loop, so an async route's watch is recorded (not armed) and the
	// bridge can re-frame its resumed output for this stream. A local view of
	// h1_req avoids passing a bridge field alongside `mut bridge.h1_res`.
	req_bytes := bridge.h1_req
	bridge.h1_res.clear()
	mut capture := WatchCapture{}
	mut probe_loop := core.EventLoop{
		client_fd: client_fd
		reactor:   unsafe { voidptr(&capture) }
		register:  capture_register
		conn_id:   event_loop.conn_id()
	}
	step := handle(req_bytes, mut bridge.h1_res, client_fd, worker_state, mut probe_loop)
	if step == .suspend {
		return bridge_park(mut bridge, req.stream_id, capture, mut out, mut event_loop)
	}
	res := bridge.h1_res
	if !frame_h1_response(mut bridge, req.stream_id, res, mut out) {
		return false
	}
	return step == .done
}

// bridge_park parks one stream: the app's captured watch is re-armed on the
// REAL event loop with bridge_wake as its continuation, and the connection
// suspends (http2_takeover_conn returns .suspend). One parked stream per
// connection — the engine's close-path teardown tracks exactly one watch —
// so a second parker is refused (RST_STREAM) and the client retries.
// Returns false when the connection must close.
fn bridge_park(mut bridge BridgeState, stream_id u32, capture WatchCapture, mut out []u8, mut event_loop core.EventLoop) bool {
	if capture.fd < 0 || capture.cont == unsafe { nil } {
		// Suspended without arming a watch — nothing would resume the stream.
		http2.write_goaway(mut out, stream_id, .internal_error)
		return false
	}
	if bridge.parked {
		// Release the app's request-owned fd (e.g. a timer fd). This branch is
		// unreachable where async routes degrade to sync answers, but it must
		// still compile everywhere.
		$if !windows {
			C.close(capture.fd)
		}
		mut conn := bridge.conn
		conn.abort_stream(mut out, stream_id, .refused_stream)
		return true
	}
	bridge.park_stream_id = stream_id
	bridge.park_cont = capture.cont
	bridge.park_udata = capture.udata
	// The parked stream owns its partial response: bridge.h1_res is reused by
	// the next request on this connection, so copy (not alias) it, into the
	// connection's park buffer (cleared, capacity kept).
	bridge.park_res.clear()
	if bridge.h1_res.len > 0 {
		unsafe { bridge.park_res.push_many(bridge.h1_res.data, bridge.h1_res.len) }
	}
	bridge.parked = true
	event_loop.watch_fd(capture.fd, capture.interest, bridge_wake, voidptr(&bridge))
	return true
}

// bridge_wake is the continuation the bridge arms for a parked stream (its
// payload is the BridgeState): it runs the app's continuation against the
// stream's PRIVATE h1 buffer, park_res (again under a capture loop, so
// multi-hop suspends re-park cleanly), then re-frames the finished h1
// response for exactly that stream.
fn bridge_wake(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut bridge := unsafe { &BridgeState(watch_payload) }
	mut capture := WatchCapture{}
	mut probe_loop := core.EventLoop{
		client_fd: event_loop.client_fd
		reactor:   unsafe { voidptr(&capture) }
		register:  capture_register
		conn_id:   event_loop.conn_id()
	}
	step := call_wake(bridge.park_cont, mut bridge.park_res, ready_fd, ready_fd_error, bridge.park_udata,
		worker_state, mut probe_loop)
	if step == .suspend {
		if capture.fd < 0 || capture.cont == unsafe { nil } {
			bridge.parked = false
			http2.write_goaway(mut out, bridge.park_stream_id, .internal_error)
			return .close
		}
		// Multi-hop park: the same stream stays parked, on the app's next fd.
		bridge.park_cont = capture.cont
		bridge.park_udata = capture.udata
		event_loop.watch_fd(capture.fd, capture.interest, bridge_wake, watch_payload)
		return .suspend
	}
	bridge.parked = false
	// A local view of park_res avoids passing a bridge field alongside `mut bridge`.
	res := bridge.park_res
	if !frame_h1_response(mut bridge, bridge.park_stream_id, res, mut out) {
		return .close
	}
	if step == .close {
		// The app asked to drop the connection after its response — say so in
		// the protocol the peer speaks.
		http2.write_goaway(mut out, 0, .no_error)
		return .close
	}
	return .done
}

// call_wake calls the app's parked continuation. Through a function whose
// parameter is the callback, not straight from bridge.park_cont: V since
// 2026-11 copies the capture (probe_loop points at it) to the heap on every
// resume when the callback comes from a struct field (vlang/v#34103).
@[inline]
fn call_wake(cont core.WakeFn, mut out []u8, ready_fd int, ready_err bool, udata voidptr, state voidptr, mut event_loop core.EventLoop) core.Step {
	return cont(mut out, ready_fd, ready_err, udata, state, mut event_loop)
}

// frame_h1_response re-frames a complete h1 response as HEADERS + DATA for
// `stream_id`. Returns false (after a GOAWAY) when the response is unusable —
// connection-fatal, since the stream would otherwise hang forever.
fn frame_h1_response(mut bridge BridgeState, stream_id u32, h1_res []u8, mut out []u8) bool {
	total := client.frame_response(h1_res)
	status := client.status_code(h1_res)
	if total <= 0 || status < 0 {
		http2.write_goaway(mut out, stream_id, .internal_error)
		return false
	}
	head := client.head_len(h1_res)
	bstart, blen := client.body_bounds(h1_res, total)
	bridge.resp_block.clear()
	http2.encode_status(mut bridge.resp_block, status)
	append_response_fields(mut bridge, h1_res, head)
	mut conn := bridge.conn
	block := bridge.resp_block
	conn.write_response_headers(mut out, stream_id, block, blen == 0)
	if blen > 0 {
		body := unsafe { (&h1_res[bstart]).vbytes(blen) }
		conn.write_response_data(mut out, stream_id, body)
	}
	return true
}

// slow_route parks the request on a one-shot 30 ms timer fd — the async_timer
// idiom: a timerfd on Linux (slow_linux.c.v), a kqueue holding one timer on
// macOS (slow_darwin.c.v). Served over h1 the ENGINE parks the request; served
// over http2 the BRIDGE captures the watch and parks the stream. Same handler,
// both protocols. Elsewhere the route degrades to a sync 501.
fn slow_route(mut res []u8, mut event_loop core.EventLoop) core.Step {
	$if linux {
		return slow_route_linux(mut res, mut event_loop)
	}
	$if macos {
		return slow_route_darwin(mut res, mut event_loop)
	}
	core.append_str(mut res, slow_unavailable_response)
	return .done
}

// append_response_fields HPACK-encodes the h1 response head's fields (after
// the status line, names lowercased, connection-specific fields dropped) into
// bridge.resp_block, lowercasing names through the reused bridge.name_scratch
// (a VIEW is passed to encode_literal — no per-header string allocation).
fn append_response_fields(mut bridge BridgeState, res []u8, head int) {
	mut pos := 0
	for pos + 1 < head && !(res[pos] == `\r` && res[pos + 1] == `\n`) {
		pos++
	}
	pos += 2
	for pos + 1 < head {
		if res[pos] == `\r` && res[pos + 1] == `\n` {
			break
		}
		mut eol := pos
		for eol + 1 < head && !(res[eol] == `\r` && res[eol + 1] == `\n`) {
			eol++
		}
		mut colon := pos
		for colon < eol && res[colon] != `:` {
			colon++
		}
		if colon > pos && colon < eol {
			bridge.name_scratch.clear()
			for i in pos .. colon {
				mut ch := res[i]
				if ch >= `A` && ch <= `Z` {
					ch += 32
				}
				bridge.name_scratch << ch
			}
			name := if bridge.name_scratch.len > 0 {
				unsafe { tos(&bridge.name_scratch[0], bridge.name_scratch.len) }
			} else {
				''
			}
			if !is_connection_specific(name) {
				mut vstart := colon + 1
				for vstart < eol && res[vstart] == u8(` `) {
					vstart++
				}
				value := if vstart < eol {
					unsafe { tos(&res[vstart], eol - vstart) }
				} else {
					''
				}
				http2.encode_literal(mut bridge.resp_block, name, value)
			}
		}
		pos = eol + 2
	}
}

// is_connection_specific reports h1 connection-level fields that MUST NOT
// cross into http2 framing (RFC 9113 §8.2.2).
fn is_connection_specific(name string) bool {
	return match name {
		'connection', 'keep-alive', 'proxy-connection', 'transfer-encoding', 'upgrade' { true }
		else { false }
	}
}

fn main() {
	// The epoll (Linux) and kqueue (macOS) workers take connections over
	// (issue #136): elsewhere queue_takeover reports false and the preface
	// answers 501 instead of a dead SETTINGS.
	mut backend := unsafe { server.IOBackend(0) }
	$if linux {
		backend = server.IOBackend.epoll
	}
	mut srv := server.new_server(server.ServerConfig{
		port:            3000
		io_multiplexing: backend
		handler:         handle
	})!
	println('HTTP/2 (cleartext, prior knowledge) + HTTP/1.1 on http://localhost:3000')
	println('  curl --http2-prior-knowledge http://localhost:3000/')
	srv.run()
}
