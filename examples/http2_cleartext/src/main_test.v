module main

// In-process tests: the h1 routes as plain handler calls, the preface guard,
// and the whole http2 bridge (ServerConn + translation + re-framing) driven
// as a bare ConnHandler — no sockets, no engine, pure bytes.
import core
import http2

fn serve_h1(req string) (core.Step, string) {
	mut res := []u8{}
	mut event_loop := core.EventLoop{}
	step := handle(req.bytes(), mut res, -1, unsafe { nil }, mut event_loop)
	return step, res.bytestr()
}

fn test_h1_routes() {
	step, home := serve_h1('GET / HTTP/1.1\r\nHost: x\r\n\r\n')
	assert step == .done
	assert home == home_response
	step2, echoed := serve_h1('POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\nping')
	assert step2 == .done
	assert echoed.starts_with('HTTP/1.1 200 OK\r\n')
	assert echoed.ends_with('\r\n\r\nping')
	step3, missing := serve_h1('GET /nope HTTP/1.1\r\nHost: x\r\n\r\n')
	assert step3 == .done
	assert missing.starts_with('HTTP/1.1 404')
}

fn test_non_http1x_version_gets_goaway_and_close() {
	// A garbled http2 preface parses as an h1 request with a non-HTTP/1.x
	// version — answer in the protocol the peer attempted: a
	// GOAWAY(PROTOCOL_ERROR) frame, then drop the connection (RFC 9113 §3.5).
	mut res := []u8{}
	mut event_loop := core.EventLoop{}
	step := handle('INVALID CONNECTION PREFACE\r\n\r\n'.bytes(), mut res, -1, unsafe { nil }, mut
		event_loop)
	assert step == .close
	frames := split_frames(res)
	assert frames.len == 1
	assert frames[0].fh.type_ == .goaway
}

fn test_preface_without_capable_worker_is_501() {
	// This test binary never calls core.enable_takeover(), so queue_takeover
	// reports false and the preface must be answered with the visible 501.
	step, res := serve_h1('PRI * HTTP/2.0\r\n\r\n')
	assert step == .close
	assert res == cannot_takeover_response
}

struct TestFrame {
	fh      http2.FrameHeader
	payload []u8
}

fn split_frames(buf []u8) []TestFrame {
	mut out := []TestFrame{}
	mut pos := 0
	for pos + 9 <= buf.len {
		fh := http2.parse_frame_header(buf[pos..]) or { panic(err) }
		total := 9 + int(fh.length)
		assert pos + total <= buf.len
		out << TestFrame{
			fh:      fh
			payload: buf[pos + 9..pos + total]
		}
		pos += total
	}
	assert pos == buf.len
	return out
}

fn hf(name string, value string) http2.HeaderField {
	return http2.HeaderField{
		name:  name
		value: value
	}
}

// bridge_step feeds one burst to the takeover ConnHandler over `bridge`.
fn bridge_step(mut bridge BridgeState, input []u8) (int, core.Step, []u8) {
	mut out := []u8{}
	mut event_loop := core.EventLoop{}
	consumed, step := http2_takeover_conn(input, mut out, -1, voidptr(&bridge), unsafe { nil }, mut
		event_loop)
	return consumed, step, out
}

fn get_block(path_idx int) []u8 {
	mut block := []u8{}
	http2.encode_indexed(mut block, 2) // :method GET
	http2.encode_indexed(mut block, 6) // :scheme http
	http2.encode_indexed(mut block, path_idx) // 4 = /
	http2.encode_literal_name_idx(mut block, 1, 'x.test')
	return block
}

fn test_http2_get_bridges_to_the_h1_handler() ! {
	mut bridge := &BridgeState{
		conn: http2.new_server_conn()
	}
	mut input := []u8{}
	input << http2.preface_tail
	http2.write_settings(mut input, [])
	block := get_block(4)
	http2.write_frame_header(mut input, .headers, http2.flag_end_headers | http2.flag_end_stream,
		1, block.len)
	input << block
	consumed, step, out := bridge_step(mut bridge, input)
	assert consumed == input.len
	assert step == .done
	frames := split_frames(out)
	// SETTINGS ack, then the response: HEADERS + DATA.
	assert frames.len == 3
	assert frames[0].fh.type_ == .settings
	assert frames[0].fh.flags & http2.flag_ack != 0
	assert frames[1].fh.type_ == .headers
	assert frames[1].fh.flags & http2.flag_end_headers != 0
	assert frames[1].fh.flags & http2.flag_end_stream == 0
	mut dec := http2.new_decoder(http2.hpack_default_table_size)
	fields := dec.decode(frames[1].payload)!
	assert fields[0] == hf(':status', '200')
	assert hf('content-type', 'text/plain') in fields
	assert hf('content-length', '23') in fields
	// Connection-specific h1 fields must not leak into http2 framing.
	for f in fields {
		assert f.name != 'connection'
	}
	assert frames[2].fh.type_ == .data
	assert frames[2].fh.flags & http2.flag_end_stream != 0
	assert frames[2].payload.bytestr() == 'hello over one handler\n'
}

fn test_http2_post_echo_with_body() ! {
	mut bridge := &BridgeState{
		conn: http2.new_server_conn()
	}
	mut handshake := []u8{}
	handshake << http2.preface_tail
	http2.write_settings(mut handshake, [])
	_, step0, _ := bridge_step(mut bridge, handshake)
	assert step0 == .done
	mut block := []u8{}
	http2.encode_indexed(mut block, 3) // :method POST
	http2.encode_indexed(mut block, 6)
	http2.encode_literal_name_idx(mut block, 4, '/echo')
	http2.encode_literal_name_idx(mut block, 1, 'x.test')
	mut input := []u8{}
	http2.write_frame_header(mut input, .headers, http2.flag_end_headers, 1, block.len)
	input << block
	http2.write_data_header(mut input, 1, 4, true)
	input << 'ping'.bytes()
	consumed, step, out := bridge_step(mut bridge, input)
	assert consumed == input.len
	assert step == .done
	frames := split_frames(out)
	// WINDOW_UPDATE (connection) for the DATA, then HEADERS + DATA back.
	assert frames[0].fh.type_ == .window_update
	assert frames[0].fh.stream_id == 0
	assert frames[1].fh.type_ == .headers
	mut dec := http2.new_decoder(http2.hpack_default_table_size)
	fields := dec.decode(frames[1].payload)!
	assert fields[0] == hf(':status', '200')
	assert hf('content-length', '4') in fields
	assert frames[2].fh.type_ == .data
	assert frames[2].payload.bytestr() == 'ping'
	assert frames[2].fh.flags & http2.flag_end_stream != 0
}

fn test_http2_goaway_keeps_the_connection_serving() {
	mut bridge := &BridgeState{
		conn: http2.new_server_conn()
	}
	mut handshake := []u8{}
	handshake << http2.preface_tail
	http2.write_settings(mut handshake, [])
	_, step0, _ := bridge_step(mut bridge, handshake)
	assert step0 == .done
	// A peer GOAWAY does not close the connection — the peer does. The
	// bridge keeps serving (a PING after it still gets an ack).
	mut input := []u8{}
	http2.write_goaway(mut input, 0, .no_error)
	http2.write_frame_header(mut input, .ping, 0, 0, 8)
	input << [u8(1), 2, 3, 4, 5, 6, 7, 8]
	consumed, step, out := bridge_step(mut bridge, input)
	assert consumed == input.len
	assert step == .done
	frames := split_frames(out)
	assert frames.len == 1
	assert frames[0].fh.type_ == .ping
	assert frames[0].fh.flags & http2.flag_ack != 0
}

fn get_block_path(path string) []u8 {
	mut block := []u8{}
	http2.encode_indexed(mut block, 2) // :method GET
	http2.encode_indexed(mut block, 6) // :scheme http
	http2.encode_literal_name_idx(mut block, 4, path)
	http2.encode_literal_name_idx(mut block, 1, 'x.test')
	return block
}

fn test_bridge_parks_and_resumes_async_stream() ! {
	$if linux || macos {
		mut bridge := &BridgeState{
			conn: http2.new_server_conn()
		}
		mut handshake := []u8{}
		handshake << http2.preface_tail
		http2.write_settings(mut handshake, [])
		_, s0, _ := bridge_step(mut bridge, handshake)
		assert s0 == .done
		// One burst, two streams: /slow parks on a timer fd, / answers now.
		slow_block := get_block_path('/slow')
		home_block := get_block(4)
		mut input := []u8{}
		http2.write_frame_header(mut input, .headers,
			http2.flag_end_headers | http2.flag_end_stream, 1, slow_block.len)
		input << slow_block
		http2.write_frame_header(mut input, .headers,
			http2.flag_end_headers | http2.flag_end_stream, 3, home_block.len)
		input << home_block
		// Engine-loop stand-in: capture what the bridge arms for the park.
		mut engine_capture := WatchCapture{}
		mut el := core.EventLoop{
			client_fd: -1
			reactor:   unsafe { voidptr(&engine_capture) }
			register:  capture_register
		}
		mut out := []u8{}
		consumed, step :=
			http2_takeover_conn(input, mut out, -1, voidptr(bridge), unsafe { nil }, mut el)
		assert consumed == input.len
		assert step == .suspend
		assert bridge.parked
		assert bridge.park_stream_id == 1
		assert engine_capture.fd >= 0 // the app's real timer fd, re-armed by the bridge
		assert el.last_watched == engine_capture.fd
		assert engine_capture.udata == voidptr(bridge) // the bridge is the watch payload
		// Stream 3 answered immediately; stream 1 has nothing yet.
		frames := split_frames(out)
		mut saw_home := false
		for f in frames {
			assert f.fh.stream_id != 1
			if f.fh.type_ == .data && f.fh.stream_id == 3 {
				assert f.payload.bytestr() == 'hello over one handler\n'
				saw_home = true
			}
		}
		assert saw_home
		// The timer "fires": run the continuation the engine would run.
		mut resume_capture := WatchCapture{}
		mut el2 := core.EventLoop{
			client_fd: -1
			reactor:   unsafe { voidptr(&resume_capture) }
			register:  capture_register
		}
		mut out2 := []u8{}
		rstep := engine_capture.cont(mut out2, engine_capture.fd, false, engine_capture.udata,
			unsafe { nil }, mut el2)
		assert rstep == .done
		assert !bridge.parked
		frames2 := split_frames(out2)
		assert frames2.len == 2
		assert frames2[0].fh.type_ == .headers
		assert frames2[0].fh.stream_id == 1
		mut dec := http2.new_decoder(http2.hpack_default_table_size)
		fields := dec.decode(frames2[0].payload)!
		assert fields[0] == hf(':status', '200')
		assert frames2[1].fh.type_ == .data
		assert frames2[1].fh.stream_id == 1
		assert frames2[1].fh.flags & http2.flag_end_stream != 0
		assert frames2[1].payload.bytestr() == 'slow done\n'
	}
}

fn test_second_parker_is_refused_with_rst() {
	$if linux || macos {
		mut bridge := &BridgeState{
			conn: http2.new_server_conn()
		}
		mut handshake := []u8{}
		handshake << http2.preface_tail
		http2.write_settings(mut handshake, [])
		_, s0, _ := bridge_step(mut bridge, handshake)
		assert s0 == .done
		// TWO /slow streams in one burst: the first parks, the second is
		// refused (one armed watch per parked connection — engine contract).
		slow1 := get_block_path('/slow')
		slow3 := get_block_path('/slow')
		mut input := []u8{}
		http2.write_frame_header(mut input, .headers,
			http2.flag_end_headers | http2.flag_end_stream, 1, slow1.len)
		input << slow1
		http2.write_frame_header(mut input, .headers,
			http2.flag_end_headers | http2.flag_end_stream, 3, slow3.len)
		input << slow3
		mut engine_capture := WatchCapture{}
		mut el := core.EventLoop{
			client_fd: -1
			reactor:   unsafe { voidptr(&engine_capture) }
			register:  capture_register
		}
		mut out := []u8{}
		consumed, step :=
			http2_takeover_conn(input, mut out, -1, voidptr(bridge), unsafe { nil }, mut el)
		assert consumed == input.len
		assert step == .suspend
		frames := split_frames(out)
		mut saw_rst := false
		for f in frames {
			if f.fh.type_ == .rst_stream && f.fh.stream_id == 3 {
				assert f.payload == [u8(0), 0, 0, 7] // REFUSED_STREAM
				saw_rst = true
			}
		}
		assert saw_rst
		// The parked stream still completes.
		mut resume_capture := WatchCapture{}
		mut el2 := core.EventLoop{
			client_fd: -1
			reactor:   unsafe { voidptr(&resume_capture) }
			register:  capture_register
		}
		mut out2 := []u8{}
		rstep := engine_capture.cont(mut out2, engine_capture.fd, false, engine_capture.udata,
			unsafe { nil }, mut el2)
		assert rstep == .done
		frames2 := split_frames(out2)
		assert frames2.len == 2
		assert frames2[1].payload.bytestr() == 'slow done\n'
	}
}

fn test_http2_partial_frame_consumes_nothing() {
	mut bridge := &BridgeState{
		conn: http2.new_server_conn()
	}
	mut handshake := []u8{}
	handshake << http2.preface_tail
	http2.write_settings(mut handshake, [])
	c0, s0, _ := bridge_step(mut bridge, handshake)
	assert c0 == handshake.len
	assert s0 == .done
	block := get_block(4)
	mut whole := []u8{}
	http2.write_frame_header(mut whole, .headers, http2.flag_end_headers | http2.flag_end_stream,
		1, block.len)
	whole << block
	consumed, step, out := bridge_step(mut bridge, whole[..whole.len - 2])
	assert consumed == 0
	assert step == .done
	assert out.len == 0
	consumed2, step2, out2 := bridge_step(mut bridge, whole)
	assert consumed2 == whole.len
	assert step2 == .done
	assert split_frames(out2).len == 2 // HEADERS + DATA
}

// finish_slow stands in for an app continuation that completes a parked
// response: it appends the rest of slow_response.
fn finish_slow(mut out []u8, ready_fd int, ready_fd_error bool, watch_payload voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	core.append_str(mut out, 'slow done\n')
	return .done
}

// park_and_resume parks stream 1 the way serve_http2_request does (the app
// wrote `head`, then armed `app_watch`), and runs the continuation the bridge
// armed on the engine loop `el`, as the engine would when the fd fires.
fn park_and_resume(mut bridge BridgeState, head string, app_watch WatchCapture, mut el core.EventLoop, mut engine_capture WatchCapture, mut out []u8) {
	bridge.h1_res.clear()
	core.append_str(mut bridge.h1_res, head)
	unsafe {
		out.len = 0
	}
	bridge_park(mut bridge, 1, app_watch, mut out, mut el)
	step := engine_capture.cont(mut out, engine_capture.fd, false, engine_capture.udata,
		unsafe { nil }, mut el)
	if step != .done || bridge.parked {
		panic('the parked stream did not complete')
	}
}

// Parking a stream and resuming it allocates nothing: the parked stream lives
// in the BridgeState, its h1 bytes in the bridge's reused park buffer. (The
// old hop allocated a StreamWait and a copy of its h1 bytes per parked
// stream.) bridge_park and bridge_wake are driven directly, 20k times: the
// burst path also runs the http2 library's HPACK decoder, which copies every
// request's header fields.
fn test_park_and_resume_allocate_nothing() {
	$if gcboehm ? {
		mut bridge := &BridgeState{
			conn: http2.new_server_conn()
		}
		// What the app wrote before it suspended, and the watch it armed. The
		// fd is never read: finish_slow answers without it.
		head := slow_response.all_before('slow done')
		app_watch := WatchCapture{
			fd:   1 << 20
			cont: finish_slow
		}
		mut engine_capture := WatchCapture{}
		mut el := core.EventLoop{
			reactor:  unsafe { voidptr(&engine_capture) }
			register: capture_register
		}
		mut out := []u8{cap: 4096}
		park_and_resume(mut bridge, head, app_watch, mut el, mut engine_capture, mut out) // warm-up
		frames := split_frames(out)
		assert frames.len == 1 // HEADERS only: stream 1 was never opened, so no DATA
		assert frames[0].fh.type_ == .headers
		assert frames[0].fh.stream_id == 1
		assert bridge.park_res.bytestr() == slow_response
		rounds := 20_000
		before := gc_heap_usage().total_bytes
		for _ in 0 .. rounds {
			park_and_resume(mut bridge, head, app_watch, mut el, mut engine_capture, mut out)
		}
		grown := gc_heap_usage().total_bytes - before
		assert grown < 4096, 'park + resume allocated ${grown} bytes over ${rounds} rounds'
	}
}

// Server.drain() while a stream is parked: GOAWAY names the last stream the
// client opened, a later one is refused, and the parked stream is answered
// before the connection closes (RFC 9113 §6.8).
fn test_shutdown_finishes_the_parked_stream() ! {
	$if linux || macos {
		mut bridge := &BridgeState{
			conn: http2.new_server_conn()
		}
		mut handshake := []u8{}
		handshake << http2.preface_tail
		http2.write_settings(mut handshake, [])
		_, s0, _ := bridge_step(mut bridge, handshake)
		assert s0 == .done
		slow_block := get_block_path('/slow')
		mut input := []u8{}
		http2.write_frame_header(mut input, .headers,
			http2.flag_end_headers | http2.flag_end_stream, 1, slow_block.len)
		input << slow_block
		mut capture := WatchCapture{}
		mut el := core.EventLoop{
			client_fd: -1
			reactor:   unsafe { voidptr(&capture) }
			register:  capture_register
		}
		mut out := []u8{}
		_, step := http2_takeover_conn(input, mut out, -1, voidptr(bridge), unsafe { nil }, mut el)
		assert step == .suspend

		mut bye := core.EventLoop{
			reason: .shutdown
		}
		out.clear()
		assert bridge_event(mut out, -1, false, voidptr(bridge), unsafe { nil }, mut bye) == .suspend
		goaway := split_frames(out)
		assert goaway.len == 1 && goaway[0].fh.type_ == .goaway
		assert goaway[0].payload[..4] == [u8(0), 0, 0, 1]

		// A request that crossed the GOAWAY on the wire.
		home_block := get_block(4)
		mut late := []u8{}
		http2.write_frame_header(mut late, .headers,
			http2.flag_end_headers | http2.flag_end_stream, 3, home_block.len)
		late << home_block
		_, late_step, late_out := bridge_step(mut bridge, late)
		assert late_step == .suspend // stream 1 still waits
		refused := split_frames(late_out)
		assert refused.len == 1 && refused[0].fh.type_ == .rst_stream
		assert refused[0].fh.stream_id == 3
		assert refused[0].payload == [u8(0), 0, 0, 0x7] // REFUSED_STREAM

		out.clear()
		assert capture.cont(mut out, capture.fd, false, capture.udata, unsafe { nil }, mut el) == .close
		done := split_frames(out)
		assert done.len == 2
		assert done[1].fh.stream_id == 1
		assert done[1].payload.bytestr() == 'slow done\n'
	}
}

// With no stream open, shutdown says GOAWAY and closes at once.
fn test_shutdown_closes_an_idle_connection() {
	mut bridge := &BridgeState{
		conn: http2.new_server_conn()
	}
	mut bye := core.EventLoop{
		reason: .shutdown
	}
	mut out := []u8{}
	assert bridge_event(mut out, -1, false, voidptr(bridge), unsafe { nil }, mut bye) == .close
	frames := split_frames(out)
	assert frames.len == 1 && frames[0].fh.type_ == .goaway
}

// The pool hands a closed connection's state to the next one, clean.
fn test_a_closed_connections_state_is_reused() {
	w := make_worker()
	mut b := take_bridge(w)
	b.parked = true
	mut goaway := []u8{}
	b.conn.goaway(mut goaway, .no_error)
	b.h1_res << 'left over'.bytes()
	b.park_res << []u8{len: 1 << 20}
	mut closed := core.EventLoop{
		reason: .closed
	}
	mut scratch := []u8{}
	bridge_event(mut scratch, -1, false, voidptr(b), w, mut closed)
	again := take_bridge(w)
	assert voidptr(again) == voidptr(b)
	assert !again.parked && !again.conn.going_away()
	assert again.h1_res.len == 0 && again.h1_res.cap > 0
	assert again.park_res.cap < 1 << 20 // a large buffer is not pooled
	assert voidptr(take_bridge(w)) != voidptr(b) // the pool is empty again
}

// The connection preface sent as a request over HTTP/2 is a malformed one: it
// must not reach handle, which would take a second state from the pool that
// nothing gives back.
fn test_a_preface_over_http2_is_a_400() ! {
	w := make_worker()
	mut bridge := take_bridge(w)
	mut handshake := []u8{}
	handshake << http2.preface_tail
	http2.write_settings(mut handshake, [])
	bridge_step(mut bridge, handshake)
	mut block := []u8{}
	http2.encode_literal(mut block, ':method', 'PRI')
	http2.encode_literal(mut block, ':scheme', 'http')
	http2.encode_literal(mut block, ':path', '*')
	mut input := []u8{}
	http2.write_frame_header(mut input, .headers, http2.flag_end_headers | http2.flag_end_stream,
		1, block.len)
	input << block
	_, step, out := bridge_step(mut bridge, input)
	assert step == .done
	frames := split_frames(out)
	assert frames.len == 1 && frames[0].fh.type_ == .headers
	mut dec := http2.new_decoder(4096)
	assert dec.decode(frames[0].payload)! == [hf(':status', '400')]
}

// Shutdown while a request's header block is still arriving: the GOAWAY names
// that stream, so the connection stays until it is answered.
fn test_shutdown_waits_for_a_half_received_header_block() {
	mut bridge := &BridgeState{
		conn: http2.new_server_conn()
	}
	mut opening := []u8{}
	opening << http2.preface_tail
	http2.write_settings(mut opening, [])
	block := get_block(4)
	http2.write_frame_header(mut opening, .headers, http2.flag_end_stream, 1, 1)
	opening << block[0]
	bridge_step(mut bridge, opening)
	mut bye := core.EventLoop{
		reason: .shutdown
	}
	mut out := []u8{}
	assert bridge_event(mut out, -1, false, voidptr(bridge), unsafe { nil }, mut bye) == .suspend
	assert split_frames(out)[0].payload[..4] == [u8(0), 0, 0, 1]
	mut rest := []u8{}
	http2.write_frame_header(mut rest, .continuation, http2.flag_end_headers, 1, block.len - 1)
	rest << block[1..]
	_, step, answer := bridge_step(mut bridge, rest)
	assert step == .close
	assert split_frames(answer).last().payload.bytestr() == 'hello over one handler\n'
}

// A connection that closes while its stream waits on a caller-owned fd keeps
// its state out of the pool: the worker still wakes it for the reply due.
fn test_a_state_parked_on_a_shared_fd_is_not_pooled() {
	w := make_worker()
	mut closed := core.EventLoop{
		reason: .closed
	}
	mut out := []u8{}
	for shared in [true, false] {
		mut b := take_bridge(w)
		mut capture := WatchCapture{}
		mut app_loop := core.EventLoop{
			reactor:  unsafe { voidptr(&capture) }
			register: capture_register
		}
		if shared {
			app_loop.watch_fd_persistent(9, .readable, finish_slow, unsafe { nil })
		} else {
			app_loop.watch_fd(9, .readable, finish_slow, unsafe { nil })
		}
		mut engine := WatchCapture{}
		mut el := core.EventLoop{
			reactor:  unsafe { voidptr(&engine) }
			register: capture_register
		}
		assert bridge_park(mut b, 1, capture, mut out, mut el)
		bridge_event(mut out, -1, false, voidptr(b), w, mut closed)
		again := take_bridge(w)
		assert (voidptr(again) == voidptr(b)) == !shared
	}
}

// The same when the park timed out: the stream is answered, and the reply
// still due on the caller-owned fd wakes the state later, even after another
// stream parked on a request-owned fd and completed.
fn test_a_timed_out_park_on_a_shared_fd_is_not_pooled() {
	w := make_worker()
	mut out := []u8{}
	for timed_out in [true, false] {
		mut b := take_bridge(w)
		for persistent in [true, false] {
			capture := WatchCapture{
				fd:         9
				cont:       finish_slow
				persistent: persistent
			}
			mut engine := WatchCapture{}
			mut el := core.EventLoop{
				reactor:  unsafe { voidptr(&engine) }
				register: capture_register
			}
			b.h1_res.clear()
			core.append_str(mut b.h1_res, slow_response.all_before('slow done'))
			assert bridge_park(mut b, 1, capture, mut out, mut el)
			el.reason = if timed_out && persistent {
				core.WakeReason.timeout
			} else {
				core.WakeReason.ready
			}
			assert bridge_wake(mut out, 9, false, voidptr(b), w, mut el) == .done
			assert !b.parked
		}
		mut closed := core.EventLoop{
			reason: .closed
		}
		bridge_event(mut out, -1, false, voidptr(b), w, mut closed)
		again := take_bridge(w)
		assert (voidptr(again) == voidptr(b)) == !timed_out
	}
}

// echo_burst completes `streams` POST /echo of `size` bytes in one burst, from
// a client with open windows, on a connection whose write buffer already holds
// `before` bytes. It returns how many were served and refused, and what the
// burst added.
fn echo_burst(streams int, size int, before int) (int, int, int) {
	mut bridge := &BridgeState{
		conn: http2.new_server_conn()
	}
	mut input := []u8{}
	input << http2.preface_tail
	http2.write_settings(mut input, [
		http2.Setting{
			id:  4 // INITIAL_WINDOW_SIZE
			val: 0x7fffffff
		},
	])
	http2.write_window_update(mut input, 0, 0x7fffffff - 65535)
	mut block := []u8{}
	http2.encode_indexed(mut block, 3) // :method POST
	http2.encode_indexed(mut block, 6) // :scheme http
	http2.encode_literal_name_idx(mut block, 4, '/echo') // :path
	chunk := []u8{len: 16384, init: `x`}
	assert size % chunk.len == 0
	for i in 0 .. streams {
		id := u32(1 + 2 * i)
		http2.write_frame_header(mut input, .headers, http2.flag_end_headers, id, block.len)
		input << block
	}
	// In turns: above 8 MiB together, each stream can send only the 64 KiB
	// window it has left.
	for _ in 0 .. size / chunk.len {
		for i in 0 .. streams {
			http2.write_frame_header(mut input, .data, 0, u32(1 + 2 * i), chunk.len)
			input << chunk
		}
	}
	consumed, step, _ := bridge_step(mut bridge, input)
	assert consumed == input.len && step == .done
	input.clear()
	for i in 0 .. streams {
		http2.write_frame_header(mut input, .data, http2.flag_end_stream, u32(1 + 2 * i),
			0)
	}
	mut out := []u8{len: before}
	mut event_loop := core.EventLoop{}
	_, step2 := http2_takeover_conn(input, mut out, -1, voidptr(bridge), unsafe { nil }, mut
		event_loop)
	assert step2 == .done
	mut served := map[u32]int{}
	mut refused := 0
	for f in split_frames(out[before..]) {
		if f.fh.type_ == .data {
			served[f.fh.stream_id] += f.payload.len
		} else if f.fh.type_ == .rst_stream {
			assert f.payload == [u8(0), 0, 0, u8(http2.ErrorCode.refused_stream)]
			refused++
		}
	}
	for id, n in served {
		assert n == size, 'stream ${id} was cut'
	}
	assert bridge.conn.open_streams() == 0
	return served.len, refused, out.len - before
}

// One burst can complete as many requests as there are streams. What does not
// fit in the worker's bound is refused instead of served, so the worker does
// not close the connection for it; what fits is served.
fn test_a_burst_of_large_responses_is_bounded() {
	mut served, mut refused, mut grown := echo_burst(128, 112 * 1024, 0)
	assert served == 73 && refused == 55
	assert grown <= core.max_pending_write_bytes
	served, refused, grown = echo_burst(7, 1024 * 1024, 0)
	assert served == 7 && refused == 0
	// What the write buffer held before may be sent already: it does not count.
	served, refused, grown = echo_burst(40, 64 * 1024, 7 * 1024 * 1024)
	assert served == 40 && refused == 0
}
