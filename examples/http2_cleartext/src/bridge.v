module main

// The h1 bridge: how an HTTP/2 connection is served by the SAME core.Handler
// that serves HTTP/1.1 (see main.v for the preface that flips a connection
// here). Each complete HTTP/2 request is translated into HTTP/1.1 bytes, the
// handler answers it as it answers any request, and its HTTP/1.1 response is
// re-framed as HEADERS + DATA on the request's stream.
import core
import http1_1.client
import http2
import transport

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
	park_shared    bool // the app watches a caller-owned fd (watch_fd_persistent)
	shared_due     bool // a park on one timed out: its reply still wakes this state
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

// Worker is this example's per-worker state (ServerConfig.make_state): the
// pool of h2 connection states (#269). A connection takes one when its
// preface arrives (take_bridge) and gives it back when it closes (its wake
// fn's .closed, bridge_event), so connection churn allocates nothing once a
// worker has seen its peak of concurrent h2 connections: the state keeps its
// buffers, its ServerConn its stream table, stream states and HPACK table.
// Only its worker thread touches it: no lock.
@[heap]
struct Worker {
mut:
	free_bridges []&BridgeState
}

fn make_worker() voidptr {
	return &Worker{}
}

// take_bridge is a connection's state: a pooled one, or a new one
// when the pool is empty, or when there is no Worker (a server without
// make_state, a test).
fn take_bridge(worker_state voidptr) &BridgeState {
	if worker_state != unsafe { nil } {
		mut w := unsafe { &Worker(worker_state) }
		if w.free_bridges.len > 0 {
			return w.free_bridges.pop()
		}
	}
	return &BridgeState{
		conn: http2.new_server_conn()
	}
}

// give_back_bridge returns a connection's state, reset, to its worker's pool
// once nothing references it any more: the connection closed (bridge_event's
// .closed), or never got it (a takeover the worker refused). Without a Worker
// it is left to the collector.
fn give_back_bridge(worker_state voidptr, mut b BridgeState) {
	if worker_state != unsafe { nil } {
		mut w := unsafe { &Worker(worker_state) }
		b.reset()
		w.free_bridges << unsafe { &b }
	}
}

// reset makes the state a new connection's: the protocol state from scratch,
// every buffer cleared, its capacity kept unless a large message grew it.
fn (mut b BridgeState) reset() {
	b.conn.reset()
	b.parked = false
	b.park_shared = false
	b.shared_due = false
	b.park_stream_id = 0
	b.park_cont = unsafe { nil }
	b.park_udata = unsafe { nil }
	http2.clear_buffer(mut b.park_res)
	b.reqs.clear()
	http2.clear_buffer(mut b.h1_req)
	http2.clear_buffer(mut b.h1_res)
	http2.clear_buffer(mut b.resp_block)
	http2.clear_buffer(mut b.name_scratch)
}

// bridge_event is the h2 connection's wake fn (core.EventLoop.subscribe,
// right after the takeover): the engine calls it for what is not client
// bytes, on the connection's worker, never during the ConnHandler.
//   .shutdown — Server.shutdown(): a GOAWAY(NO_ERROR) naming the last stream
//               this connection will serve tells the client to open no more
//               (RFC 9113 §6.8). The connection closes at once when it has no
//               open stream, else after the last one is answered;
//   .closed   — the last call: the connection is gone, whatever closed it,
//               and its state goes back to the pool.
fn bridge_event(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut bridge := unsafe { &BridgeState(watch_payload) }
	match event_loop.reason() {
		.shutdown {
			bridge.conn.goaway(mut out, .no_error)
			// .suspend: the drain waits for the streams still open (epoll).
			return if bridge.finished() { core.Step.close } else { core.Step.suspend }
		}
		.closed {
			// A stream parked, or timed out, on a caller-owned fd that others
			// wait on: the worker still runs bridge_wake for it, to consume its
			// reply in order, so the state cannot be another connection's. It
			// is left out of the pool.
			if !(bridge.shared_due || (bridge.parked && bridge.park_shared)) {
				give_back_bridge(worker_state, mut bridge)
			}
		}
		else {}
	}
	return .done
}

// finished reports whether the connection said GOAWAY and has answered every
// stream since: nothing is left but to close it.
fn (b &BridgeState) finished() bool {
	return b.conn.going_away() && b.conn.open_streams() == 0
}

// WatchCapture records the ONE watch an app handler arms while served over
// http2. The bridge hands the app a capture EventLoop whose register writes
// here instead of arming anything — the real watch is armed by the bridge
// with its own continuation, so the app's resumed output is re-framed for
// the stream that parked instead of leaking raw h1 bytes onto the wire.
//
// Watch request-owned fds (watch_fd) from a handler served over http2. The
// bridge re-arms a caller-owned one (watch_fd_persistent, a pooled database
// connection) with watch_fd too, so the worker closes it when the client
// leaves: #143.
struct WatchCapture {
mut:
	fd         int = -1
	interest   core.WatchInterest
	cont       core.WakeFn = unsafe { nil }
	udata      voidptr
	persistent bool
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
	capture.persistent = el.persistent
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
	call_start := out.len
	consumed, closing := conn.consume(buf, mut out, mut bridge.reqs)
	mut must_close := closing
	// One call can complete 128 requests, and the worker closes a connection
	// that has core.max_pending_write_bytes unsent after a call, whether its
	// client reads or not. So a request is refused (REFUSED_STREAM: not
	// processed, the client may ask again) when an answer as large as this
	// call's largest would pass that. It bounds one call, not what several add
	// before the worker sends, once it has read all there is: nothing tells a
	// ConnHandler how much of `out` went out already (vanilla#435).
	mut largest := 0
	// Index, not `for x in bridge.reqs`: serve_http2_request takes `mut bridge`,
	// and V forbids passing a container as mut while ranging over it. consume
	// already finished appending, so the length is fixed here.
	for i in 0 .. bridge.reqs.len {
		req := bridge.reqs[i]
		if conn.refuses(req.stream_id) {
			// Sent before the client read the GOAWAY, which told it this
			// stream was not processed: it may be retrying it elsewhere.
			conn.abort_stream(mut out, req.stream_id, .refused_stream)
			continue
		}
		answer_start := out.len
		if answer_start - call_start + largest > core.max_pending_write_bytes {
			conn.abort_stream(mut out, req.stream_id, .refused_stream)
			continue
		}
		if !serve_http2_request(mut bridge, req, mut out, client_fd, worker_state, mut event_loop) {
			must_close = true
		}
		if out.len - answer_start > largest {
			largest = out.len - answer_start
		}
	}
	if must_close || bridge.finished() {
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
	if method == '' || path == '' || method == 'PRI' {
		// Malformed request (§8.3.1), or the connection preface sent as a
		// request, which handle would answer by taking the connection over a
		// second time — answer 400 on the stream, keep the connection.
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
		bridge.conn.goaway(mut out, .internal_error)
		return false
	}
	if bridge.parked {
		// Release the app's request-owned fd (e.g. a timer fd).
		transport.close_fd(capture.fd)
		mut conn := bridge.conn
		conn.abort_stream(mut out, stream_id, .refused_stream)
		return true
	}
	bridge.park_stream_id = stream_id
	bridge.park_shared = capture.persistent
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
	if event_loop.timed_out() && bridge.park_shared {
		bridge.shared_due = true
	}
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
			bridge.conn.goaway(mut out, .internal_error)
			return .close
		}
		// Multi-hop park: the same stream stays parked, on the app's next fd.
		bridge.park_shared = capture.persistent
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
		bridge.conn.goaway(mut out, .no_error)
		return .close
	}
	return if bridge.finished() { core.Step.close } else { core.Step.done }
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
		bridge.conn.goaway(mut out, .internal_error)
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
