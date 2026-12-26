module main

// The h1 bridge: how an HTTP/2 connection is served by the SAME core.Handler
// that serves HTTP/1.1 (see main.v for the preface that flips a connection
// here). Each complete HTTP/2 request is translated into HTTP/1.1 bytes, the
// handler answers it as it answers any request, and its HTTP/1.1 response is
// re-framed as HEADERS + DATA on the request's stream.
import core
import http1_1.client
import http2

// output_limit is how much of its responses a connection hands over at a time:
// half of what the worker lets a connection have unsent before it closes it.
// The rest, and the requests not served yet, go on when that is sent
// (go_on_when_sent), so what one client asks for at once is all served,
// whatever it adds up to: a client that opens its connection's window but not
// its streams' can still have more kept for it than ServerConn takes.
const output_limit = core.max_pending_write_bytes / 2

// backlog_limit is how much of the responses may wait, for room in the output
// or for the client's windows, before the requests that follow are left
// unserved (has_room). Far enough below what the ServerConn keeps
// (core.max_pending_write_bytes) for the response of the one served last.
const backlog_limit = output_limit / 2

// BridgeState is the per-connection takeover_state: the http2 protocol state
// and the waits of its streams.
struct BridgeState {
mut:
	conn &http2.ServerConn
	// The streams that wait, and the streams that are over whose reply is
	// still due on a fd the application owns (stream_wait.v).
	waits []&StreamWait
	// Reused across bursts: consume() appends completed requests here, and we
	// clear it each call instead of allocating a fresh slice per readable
	// burst (which would leak under `-gc none`).
	reqs []http2.Http2Request
	// The streams whose complete requests wait for room in the output, in the
	// order they came (serve_held).
	held []u32
	// The connection's timer is armed, for the uploads (watch_uploads).
	timed bool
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
//
// free_waits is the same for the streams that wait: a stream takes one when it
// parks, and the runtime's last call gives it back.
@[heap]
struct Worker {
	app core.Handler = handle // the application behind the bridge
	// what answers before it, without the bridge (native.v); nil: nothing does
	native NativeRoute = unsafe { nil }
	// how long an upload may pause: what HTTP/1.1 gives a whole request
	upload_wait_ms int = limits.read_timeout_ms
	tick_ms        int = 1000 // how often GET /events sends one
mut:
	free_bridges []&BridgeState
	free_waits   []&StreamWait
}

fn make_worker() voidptr {
	return &Worker{
		native: native_route
	}
}

// app_of is the handler that serves the requests of HTTP/2 connections.
fn app_of(worker_state voidptr) core.Handler {
	if worker_state == unsafe { nil } {
		return handle
	}
	return unsafe { &Worker(worker_state) }.app
}

// upload_wait_ms is how long an upload of the worker's connections may pause.
fn upload_wait_ms(worker_state voidptr) int {
	if worker_state == unsafe { nil } {
		return limits.read_timeout_ms
	}
	return unsafe { &Worker(worker_state) }.upload_wait_ms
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
	// What is still due on the application's fds comes for nobody.
	for mut w in b.waits {
		w.bridge = unsafe { nil }
		w.stream_id = 0
	}
	b.waits.clear()
	b.reqs.clear()
	b.held.clear()
	b.timed = false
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
//   .flushed  — what the connection had to send is out: more of it follows
//               (go_on_when_sent);
//   .timeout  — uploads that paused for too long are reset (watch_uploads);
//   .closed   — the last call: the connection is gone, whatever closed it,
//               and its state goes back to the pool.
fn bridge_event(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut bridge := unsafe { &BridgeState(watch_payload) }
	match event_loop.reason() {
		.shutdown {
			bridge.conn.goaway(mut out, .no_error)
			// .suspend: the drain waits for the streams still open.
			return if bridge.finished() { core.Step.close } else { core.Step.suspend }
		}
		.flushed {
			// Half of the room at most for the requests that wait: neither they
			// nor a large response keep the other waiting.
			bridge.serve_held(output_limit / 2, mut out, ready_fd, worker_state, mut event_loop)
			bridge.conn.resume_output(mut out)
			bridge.serve_held(output_limit, mut out, ready_fd, worker_state, mut event_loop)
			bridge.go_on_when_sent(mut event_loop)
			if bridge.finished() {
				return .close
			}
		}
		.timeout {
			bridge.watch_uploads(bridge.conn.end_stalled(mut out), mut event_loop)
			if bridge.finished() {
				return .close
			}
		}
		.closed {
			give_back_bridge(worker_state, mut bridge)
		}
		else {}
	}
	return .done
}

// leave says GOAWAY: the application asked to close the connection after a
// response (.close). The other requests are answered first (finished), but for
// those still arriving: their client could take as long as it likes.
fn (mut b BridgeState) leave(mut out []u8) {
	if !b.conn.going_away() {
		b.conn.goaway(mut out, .no_error)
	}
	b.conn.refuse_incomplete(mut out)
}

// finished reports whether the connection said GOAWAY and has answered every
// stream since: nothing is left but to close it.
fn (b &BridgeState) finished() bool {
	return b.conn.going_away() && b.conn.open_streams() == 0
}

// http2_takeover_conn is the core.ConnHandler for a flipped connection: the
// ServerConn consumes frames (answering acks/pings/window updates itself)
// and surfaces complete requests, which are served through the worker's
// application. A stream that parks (async route) waits on its own: the
// connection goes on, and bridge_wake answers the stream (stream_wait.v).
fn http2_takeover_conn(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	mut bridge := unsafe { &BridgeState(takeover_state) }
	mut conn := bridge.conn
	bridge.reqs.clear()
	consumed, closing := conn.consume(buf, mut out, mut bridge.reqs)
	if conn.streams_ended() {
		if bridge.waits.len > 0 {
			bridge.cancel_ended_waits(mut event_loop)
		}
		if bridge.held.len > 0 {
			bridge.drop_ended_held()
		}
	}
	if !conn.holds_output() {
		bridge.serve_held(output_limit, mut out, client_fd, worker_state, mut event_loop)
	}
	// Index, not `for x in bridge.reqs`: serve_http2_request takes `mut bridge`,
	// and V forbids passing a container as mut while ranging over it. consume
	// already finished appending, so the length is fixed here.
	for i in 0 .. bridge.reqs.len {
		req := bridge.reqs[i]
		if bridge.held.len > 0 || conn.holds_output() || !bridge.has_room(out, output_limit) {
			bridge.held << req.stream_id
			continue
		}
		serve_or_refuse(mut bridge, req, mut out, client_fd, worker_state, mut event_loop)
	}
	bridge.go_on_when_sent(mut event_loop)
	if !bridge.timed {
		bridge.watch_uploads(conn.body_wait_ms(), mut event_loop)
	}
	return consumed, if closing || bridge.finished() {
		core.Step.close
	} else {
		core.Step.done
	}
}

// watch_uploads arms the connection's timer while requests are arriving (`ms`
// is above 0): at .timeout, those that have not gone on for upload_wait_ms are
// reset. One timer for all of them, that data does not touch: end_stalled tells
// when to look again.
@[inline]
fn (mut b BridgeState) watch_uploads(ms int, mut event_loop core.EventLoop) {
	b.timed = ms > 0 && event_loop.wake_after(ms)
}

// go_on_when_sent asks for the .flushed that goes on with what is left to do
// (bridge_event), if anything is that does not wait for the client's windows.
// Every worker that takes a connection over here has it: `handle` turns the
// others away.
fn (b &BridgeState) go_on_when_sent(mut event_loop core.EventLoop) {
	if b.conn.holds_output() || (b.held.len > 0 && !b.conn.backed_up(backlog_limit)) {
		event_loop.wake_on_flush()
	}
}

// has_room reports whether one more request can be served now: less than
// `limit` is in `out`, and less than backlog_limit waits.
@[inline]
fn (b &BridgeState) has_room(out []u8, limit int) bool {
	return out.len < limit && !b.conn.backed_up(backlog_limit)
}

// serve_held serves the requests that wait, while there is room for `limit`.
fn (mut b BridgeState) serve_held(limit int, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) {
	if b.held.len == 0 {
		return
	}
	mut served := 0
	for served < b.held.len && b.has_room(out, limit) {
		stream_id := b.held[served]
		served++
		req := b.conn.request(stream_id) or { continue }
		serve_or_refuse(mut b, req, mut out, client_fd, worker_state, mut event_loop)
	}
	left := b.held.len - served
	for i in 0 .. left {
		b.held[i] = b.held[served + i]
	}
	unsafe {
		b.held.len = left
	}
}

// drop_ended_held forgets the requests the client has reset: it may open and
// reset streams for as long as it reads nothing.
fn (mut b BridgeState) drop_ended_held() {
	mut kept := 0
	for i in 0 .. b.held.len {
		if b.conn.is_open(b.held[i]) {
			b.held[kept] = b.held[i]
			kept++
		}
	}
	unsafe {
		b.held.len = kept
	}
}

// serve_or_refuse serves one request, or refuses it (REFUSED_STREAM: not
// processed, the client may ask again) when as many replies as a connection may
// have streams are still due, to streams the client has reset. Before the
// application runs: past it, one more would be.
fn serve_or_refuse(mut bridge BridgeState, req http2.Http2Request, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) {
	if bridge.waits.len >= http2.max_concurrent_streams {
		bridge.conn.abort_stream(mut out, req.stream_id, .refused_stream)
		return
	}
	if worker_state != unsafe { nil } {
		native := unsafe { &Worker(worker_state) }.native
		if native != unsafe { nil }
			&& call_native(native, mut bridge, req, mut out, worker_state, mut event_loop) {
			return
		}
	}
	serve_http2_request(mut bridge, req, mut out, client_fd, worker_state, mut event_loop)
}

// serve_http2_request bridges one http2 request through the h1 handler:
// pseudo-headers become the request line, regular fields carry over
// (connection-specific ones dropped, RFC 9113 §8.2.2), the response head is
// parsed back with the client codec and re-framed as HEADERS + DATA. An app
// handler that suspends parks the stream via bridge_park.
fn serve_http2_request(mut bridge BridgeState, req http2.Http2Request, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) {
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
		return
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
	mut capture := WatchCapture{
		worker_loop:  unsafe { &event_loop }
		client_fd:    client_fd
		worker_state: worker_state
		bridge:       unsafe { &bridge }
	}
	mut app_loop := core.EventLoop{
		client_fd: client_fd
		reactor:   unsafe { voidptr(&capture) }
		register:  capture_register
		conn_id:   event_loop.conn_id()
	}
	step := call_app(app_of(worker_state), req_bytes, mut bridge.h1_res, client_fd, worker_state, mut
		app_loop)
	if step == .suspend {
		bridge_park(mut bridge, req.stream_id, mut capture, mut out, mut event_loop)
		return
	}
	capture.end_watch() // it may have watched a fd, and then answered
	res := bridge.h1_res
	frame_h1_response(mut bridge, req.stream_id, res, mut out)
	if step == .close {
		bridge.leave(mut out)
	}
}

// call_app calls the application, for the reason call_wake gives.
@[inline]
fn call_app(app core.Handler, req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	return app(req, mut res, client_fd, worker_state, mut event_loop)
}

// frame_h1_response re-frames a complete h1 response as HEADERS + DATA for
// `stream_id`, and resets the stream when the response is unusable: it would
// otherwise hang forever.
fn frame_h1_response(mut bridge BridgeState, stream_id u32, h1_res []u8, mut out []u8) {
	total := client.frame_response(h1_res)
	status := client.status_code(h1_res)
	if total <= 0 || status < 0 {
		bridge.conn.abort_stream(mut out, stream_id, .internal_error)
		return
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
