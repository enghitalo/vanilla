module main

// The native path: an HTTP/2 request answered from what the ServerConn decoded,
// with nothing of HTTP/1.1 in between. native_route has the first look at every
// request, and what it does not answer goes through the bridge (bridge.v), to the
// handler that serves HTTP/1.1.
//
// It takes less than half of the bridge's instructions, so it is where the
// routes that are asked for the most belong. It is also the only one that can
// answer in parts (GET /events): the bridge waits for the end of a response.
//
// A response is:
//   - conn.write_response_headers, with an HPACK block built by http2's encode_*
//     functions. One whose fields never change is a const (home_block);
//   - conn.write_response_data, when the body is there whole, or
//     conn.write_response_body for each part, with end_stream in the last one. A
//     stream takes parts from any wake fn of its connection, for as long as
//     conn.is_open(stream_id).
// What the client's windows do not take waits in the ServerConn. One that writes
// parts for as long as its client stays looks at conn.unsent(stream_id) first.
import core
import http2
import transport

// NativeRoute answers a request, now or later, or returns false: the bridge
// serves it then.
type NativeRoute = fn (mut bridge BridgeState, req http2.Http2Request, mut out []u8, worker_state voidptr, mut event_loop core.EventLoop) bool

const home_body = 'hello over one handler\n'.bytes()

// home_block is home_response's head as HTTP/2 has it, built once.
const home_block = response_block('text/plain', home_body.len)

const events_block = events_head()
const tick_event = 'data: tick\n\n'.bytes()

// The static table's names (RFC 7541, appendix A).
const cache_control_index = 24
const content_length_index = 28
const content_type_index = 31

// response_block is the header block of a 200 (HPACK), without a content-length
// when `length` is below 0.
fn response_block(content_type string, length int) []u8 {
	mut block := []u8{cap: 64}
	http2.encode_status(mut block, 200)
	http2.encode_literal_name_idx(mut block, content_type_index, content_type)
	if length >= 0 {
		http2.encode_literal_name_idx(mut block, content_length_index, length.str())
	}
	return block
}

fn events_head() []u8 {
	mut block := response_block('text/event-stream', -1)
	http2.encode_literal_name_idx(mut block, cache_control_index, 'no-cache')
	return block
}

// native_route is the example's NativeRoute.
fn native_route(mut bridge BridgeState, req http2.Http2Request, mut out []u8, worker_state voidptr, mut event_loop core.EventLoop) bool {
	if req.method() != 'GET' {
		return false
	}
	match req.path() {
		'/' {
			mut conn := bridge.conn
			conn.write_response_headers(mut out, req.stream_id, home_block, false)
			conn.write_response_data(mut out, req.stream_id, home_body)
			return true
		}
		'/events' {
			open_events(mut bridge, req.stream_id, mut out, worker_state, mut event_loop)
			return true
		}
		else {
			return false
		}
	}
}

// call_native calls the worker's route, for the reason call_wake gives.
@[inline]
fn call_native(route NativeRoute, mut bridge BridgeState, req http2.Http2Request, mut out []u8, worker_state voidptr, mut event_loop core.EventLoop) bool {
	return route(mut bridge, req, mut out, worker_state, mut event_loop)
}

// open_events answers GET /events: server-sent events, one now and one every
// Worker.tick_ms, until the client resets the stream, leaves, or the server shuts
// down. The stream waits on a timer of its own, as one that the bridge parks does
// on its application's fd, and its StreamWait is counted and cancelled with
// theirs. 501 where a stream cannot wait, or there are no timers.
fn open_events(mut bridge BridgeState, stream_id u32, mut out []u8, worker_state voidptr, mut event_loop core.EventLoop) {
	timer := open_timer(unsafe { &Worker(worker_state) }.tick_ms, true)
	if timer >= 0 {
		mut w := take_wait(worker_state, mut bridge, stream_id)
		w.fd = timer
		if event_loop.watch_fd_stream(timer, .readable, events_wake, voidptr(w), timeout_ms: -1) {
			bridge.conn.write_response_headers(mut out, stream_id, events_block, false)
			bridge.conn.write_response_body(mut out, stream_id, tick_event, false)
			return
		}
		give_back_wait(worker_state, mut w)
		transport.close_fd(timer)
	}
	bridge.resp_block.clear()
	http2.encode_status(mut bridge.resp_block, 501)
	bridge.conn.write_response_headers(mut out, stream_id, bridge.resp_block, true)
}

// events_wake sends an event each time the timer fires. A client whose window has
// no room for the last one misses this one. For one that keeps its window open
// and stops reading its socket they pile up in the worker's buffer first, up to
// output_limit.
fn events_wake(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut w := unsafe { &StreamWait(watch_payload) }
	if event_loop.reason() == .cancelled {
		give_back_wait(worker_state, mut w) // the timer is closed
		return .done
	}
	mut bridge := w.bridge
	timer_fired(ready_fd)
	// The stream may be over without its client's doing: what the connection
	// kept had no room for an event (write_response_data).
	if bridge.conn.is_open(w.stream_id) && !bridge.conn.going_away() {
		if bridge.conn.unsent(w.stream_id) == 0 {
			bridge.conn.write_response_body(mut out, w.stream_id, tick_event, false)
		}
		if event_loop.watch_fd_stream(ready_fd, .readable, events_wake, voidptr(w), timeout_ms: -1) {
			bridge.go_on_when_sent(mut event_loop) // the event may wait for that
			return .done
		}
	}
	bridge.conn.write_response_body(mut out, w.stream_id, []u8{}, true)
	give_back_wait(worker_state, mut w)
	transport.close_fd(ready_fd)
	bridge.go_on_when_sent(mut event_loop)
	return if bridge.finished() { core.Step.close } else { core.Step.done }
}
