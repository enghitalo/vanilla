module main

// In-process tests: the h1 routes as plain handler calls, the preface guard,
// and the whole http2 bridge (ServerConn + translation + re-framing) driven
// as a bare ConnHandler — no sockets, no engine, pure bytes.
import core
import http2
import server
import transport
import vtest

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
	consumed, step := http2_takeover_conn(input, mut out, 99, voidptr(&bridge), unsafe { nil }, mut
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

// Engine is what the bridge needs of a worker: it keeps the last wait made
// through watch_fd_stream, the last payload cancelled, and whether a .flushed is
// due.
struct Engine {
mut:
	fd        int         = -1
	cont      core.WakeFn = unsafe { nil }
	payload   voidptr
	opts      core.StreamWatch
	cancelled voidptr
	timer     int // the last wake_after
	refuses   bool
	flush     bool // the bridge asked for a .flushed
}

const engine_hooks = core.ConnHooks{
	watch:      engine_watch
	on_flush:   engine_on_flush
	wake_after: engine_wake_after
}

fn engine_wake_after(mut el core.EventLoop, ms int) bool {
	mut engine := unsafe { &Engine(el.reactor) }
	engine.timer = ms
	return true
}

fn engine_on_flush(mut el core.EventLoop) bool {
	mut engine := unsafe { &Engine(el.reactor) }
	engine.flush = true
	return true
}

fn engine_watch(mut el core.EventLoop, fd int, _interest core.WatchInterest, cont core.WakeFn, payload voidptr, opts core.StreamWatch) bool {
	mut engine := unsafe { &Engine(el.reactor) }
	if cont == unsafe { nil } {
		engine.cancelled = payload
		return true
	}
	if engine.refuses {
		return false
	}
	engine.fd = fd
	engine.cont = cont
	engine.payload = payload
	engine.opts = opts
	return true
}

fn (mut e Engine) loop(reason core.WakeReason) core.EventLoop {
	return core.EventLoop{
		client_fd:  99
		reactor:    unsafe { voidptr(&e) }
		conn_hooks: &engine_hooks
		reason:     reason
	}
}

// opened_bridge is a connection past its handshake.
fn opened_bridge(worker_state voidptr) &BridgeState {
	mut bridge := take_bridge(worker_state)
	mut handshake := []u8{}
	handshake << http2.preface_tail
	http2.write_settings(mut handshake, [])
	_, step, _ := bridge_step(mut bridge, handshake)
	assert step == .done
	return bridge
}

fn get_frame(stream_id u32, block []u8) []u8 {
	mut b := []u8{}
	http2.write_frame_header(mut b, .headers, http2.flag_end_headers | http2.flag_end_stream,
		stream_id, block.len)
	b << block
	return b
}

fn test_bridge_parks_and_resumes_async_stream() ! {
	$if linux || macos {
		mut bridge := opened_bridge(unsafe { nil })
		// One burst, two streams: /slow parks on a timer fd, / answers now.
		mut input := get_frame(1, get_block_path('/slow'))
		input << get_frame(3, get_block(4))
		mut engine := Engine{}
		mut el := engine.loop(.ready)
		mut out := []u8{}
		consumed, step :=
			http2_takeover_conn(input, mut out, 99, voidptr(bridge), unsafe { nil }, mut el)
		assert consumed == input.len
		assert step == .done // the connection goes on
		assert bridge.waits.len == 1
		assert engine.fd >= 0 // the app's real timer fd
		assert !engine.opts.persistent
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
		out.clear()
		assert engine.cont(mut out, engine.fd, false, engine.payload, unsafe { nil }, mut el) == .done
		assert bridge.waits.len == 0
		frames2 := split_frames(out)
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

// A worker that has no such waits, or refuses one: the stream is reset, and
// the connection goes on.
fn test_a_stream_that_cannot_wait_is_reset() {
	$if linux || macos {
		w := make_worker()
		mut bridge := opened_bridge(w)
		mut engine := Engine{
			refuses: true
		}
		mut el := engine.loop(.ready)
		mut out := []u8{}
		_, step := http2_takeover_conn(get_frame(1, get_block_path('/slow')), mut out, 99,
			voidptr(bridge), w, mut el)
		assert step == .done
		frames := split_frames(out)
		assert frames.len == 1 && frames[0].fh.type_ == .rst_stream
		assert frames[0].payload == [u8(0), 0, 0, 2] // INTERNAL_ERROR
		assert bridge.waits.len == 0
		assert unsafe { &Worker(w) }.free_waits.len == 1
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
// wrote `head`, then watched a fd), and runs the continuation the bridge gave
// the worker, as the worker would when the fd fires.
fn park_and_resume(mut bridge BridgeState, worker_state voidptr, head string, mut el core.EventLoop, mut engine Engine, mut out []u8) {
	bridge.h1_res.clear()
	core.append_str(mut bridge.h1_res, head)
	unsafe {
		out.len = 0
	}
	// The fd is never read: finish_slow answers without it.
	mut app_watch := WatchCapture{
		fd:           1 << 20
		cont:         finish_slow
		worker_state: worker_state
	}
	bridge_park(mut bridge, 1, mut app_watch, mut out, mut el)
	step := engine.cont(mut out, engine.fd, false, engine.payload, worker_state, mut el)
	if step != .done || bridge.waits.len > 0 {
		panic('the parked stream did not complete')
	}
}

// Parking a stream and resuming it allocates nothing once the worker has made
// as many StreamWaits as wait at once. bridge_park and bridge_wake are driven
// directly, 20k times.
fn test_park_and_resume_allocate_nothing() {
	$if gcboehm ? {
		w := make_worker()
		mut bridge := take_bridge(w)
		// What the app wrote before it suspended.
		head := slow_response.all_before('slow done')
		mut engine := &Engine{}
		mut el := engine.loop(.ready)
		mut out := []u8{cap: 4096}
		park_and_resume(mut bridge, w, head, mut el, mut engine, mut out) // warm-up
		frames := split_frames(out)
		assert frames.len == 1 // HEADERS only: stream 1 was never opened, so no DATA
		assert frames[0].fh.type_ == .headers
		assert frames[0].fh.stream_id == 1
		rounds := 20_000
		before := gc_heap_usage().total_bytes
		for _ in 0 .. rounds {
			park_and_resume(mut bridge, w, head, mut el, mut engine, mut out)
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
		mut bridge := opened_bridge(unsafe { nil })
		mut engine := Engine{}
		mut el := engine.loop(.ready)
		mut out := []u8{}
		_, step := http2_takeover_conn(get_frame(1, get_block_path('/slow')), mut out, 99,
			voidptr(bridge), unsafe { nil }, mut el)
		assert step == .done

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
		assert late_step == .done // stream 1 still waits
		refused := split_frames(late_out)
		assert refused.len == 1 && refused[0].fh.type_ == .rst_stream
		assert refused[0].fh.stream_id == 3
		assert refused[0].payload == [u8(0), 0, 0, 0x7] // REFUSED_STREAM

		out.clear()
		assert engine.cont(mut out, engine.fd, false, engine.payload, unsafe { nil }, mut el) == .close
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
	mut goaway := []u8{}
	b.conn.goaway(mut goaway, .no_error)
	b.h1_res << 'left over'.bytes()
	b.resp_block << []u8{len: 1 << 20}
	mut closed := core.EventLoop{
		reason: .closed
	}
	mut scratch := []u8{}
	bridge_event(mut scratch, -1, false, voidptr(b), w, mut closed)
	again := take_bridge(w)
	assert voidptr(again) == voidptr(b)
	assert !again.conn.going_away()
	assert again.h1_res.len == 0 && again.h1_res.cap > 0
	assert again.resp_block.cap < 1 << 20 // a large buffer is not pooled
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

// A connection that closes while a stream waits on a fd the application owns
// gives its state back at once: the wait outlives it, for the reply that is
// due, and answers nobody.
fn test_a_wait_outlives_its_connection() {
	w := make_worker()
	mut b := take_bridge(w)
	mut engine := Engine{}
	mut el := engine.loop(.ready)
	mut app_watch := WatchCapture{
		fd:           1 << 20
		cont:         finish_slow
		persistent:   true
		timeout_ms:   7
		worker_state: w
	}
	mut out := []u8{}
	bridge_park(mut b, 1, mut app_watch, mut out, mut el)
	assert engine.opts.persistent && engine.opts.timeout_ms == 7
	mut closed := core.EventLoop{
		reason: .closed
	}
	bridge_event(mut out, -1, false, voidptr(b), w, mut closed)
	mut next := take_bridge(w)
	assert voidptr(next) == voidptr(b) && next.waits.len == 0
	mut late := engine.loop(.orphaned)
	out.clear()
	assert bridge_wake(mut out, 1 << 20, false, engine.payload, w, mut late) == .done
	assert out.len == 0
	worker := unsafe { &Worker(w) }
	assert worker.free_waits.len == 1 && voidptr(worker.free_waits[0]) == engine.payload
}

// flushed delivers the .flushed the bridge asked for: `out` was sent.
fn (mut e Engine) flushed(mut bridge BridgeState, worker_state voidptr, mut out []u8) core.Step {
	assert e.flush, 'nobody asked for it'
	e.flush = false
	out.clear()
	mut el := e.loop(.flushed)
	return bridge_event(mut out, 99, false, voidptr(bridge), worker_state, mut el)
}

// upload_opening is what a client sends that uploads `size` bytes to /echo on
// each of `streams` streams at once: everything but the ends, with its own
// windows wide open, or as they are by default. In turns: above 8 MiB together,
// each stream can send only the 64 KiB window it has left.
fn upload_opening(streams int, size int, wide bool) []u8 {
	mut input := []u8{}
	if wide {
		http2.write_settings(mut input, [
			http2.Setting{
				id:  4 // INITIAL_WINDOW_SIZE
				val: 0x7fffffff
			},
		])
		http2.write_window_update(mut input, 0, 0x7fffffff - 65535)
	}
	mut block := []u8{}
	http2.encode_indexed(mut block, 3) // :method POST
	http2.encode_indexed(mut block, 6) // :scheme http
	http2.encode_literal_name_idx(mut block, 4, '/echo') // :path
	for i in 0 .. streams {
		http2.write_frame_header(mut input, .headers, http2.flag_end_headers, u32(1 + 2 * i),
			block.len)
		input << block
	}
	assert size % 16384 == 0
	for _ in 0 .. size / 16384 {
		for i in 0 .. streams {
			http2.write_frame_header(mut input, .data, 0, u32(1 + 2 * i), 16384)
			input << []u8{len: 16384, init: u8(`a` + i % 26)}
		}
	}
	return input
}

// upload_ends ends those uploads, all in one write.
fn upload_ends(streams int) []u8 {
	mut input := []u8{}
	for i in 0 .. streams {
		http2.write_data_header(mut input, u32(1 + 2 * i), 0, true)
	}
	return input
}

// assert_echoed checks the answers to those uploads in `frames`.
fn assert_echoed(frames []TestFrame, streams int, size int) {
	mut got := map[u32]int{}
	mut ended := 0
	for f in frames {
		assert f.fh.type_ != .rst_stream, 'stream ${f.fh.stream_id} was refused'
		if f.fh.type_ == .data {
			got[f.fh.stream_id] += f.payload.len
			assert f.payload.all(it == u8(`a` + (f.fh.stream_id / 2) % 26))
			if f.fh.flags & http2.flag_end_stream != 0 {
				ended++
			}
		}
	}
	assert ended == streams
	for i in 0 .. streams {
		assert got[u32(1 + 2 * i)] == size, 'stream ${1 + 2 * i} was cut'
	}
}

// One burst can complete as many requests as there are streams (#435). They
// are served in parts, each as large as output_limit, and none is refused:
// what does not fit waits for the .flushed the bridge asks for.
fn test_a_burst_of_large_responses_is_served_in_parts() {
	// streams, their size, what the write buffer held before, and the wakes it
	// takes: what the buffer held before may be sent already, but nothing tells.
	for c in [[128, 112 * 1024, 0, 3], [7, 1024 * 1024, 0, 1], [40, 64 * 1024, 7 * 1024 * 1024,
		1], [20, 16 * 1024, 0, 0]] {
		streams, size, before, wakes := c[0], c[1], c[2], c[3]
		mut engine := Engine{}
		mut bridge := opened_bridge(unsafe { nil })
		bridge.conn.limit_output(output_limit)
		consumed, step, _ := bridge_step(mut bridge, upload_opening(streams, size, true))
		assert consumed > 0 && step == .done
		mut out := []u8{len: before}
		mut el := engine.loop(.ready)
		_, step2 := http2_takeover_conn(upload_ends(streams), mut out, 99, voidptr(bridge),
			unsafe { nil }, mut el)
		assert step2 == .done
		mut frames := split_frames(out[before..].clone())
		mut woken := 0
		for engine.flush {
			assert out.len <= if before > output_limit { before } else { output_limit } + 1024
			assert engine.flushed(mut bridge, unsafe { nil }, mut out) == .done
			frames << split_frames(out.clone())
			woken++
		}
		assert woken == wakes
		assert_echoed(frames, streams, size)
		assert bridge.conn.open_streams() == 0 && bridge.held.len == 0
	}
}

// The same from a client that keeps the default windows, 64 KiB for all its
// streams together, and opens them as it reads: the requests whose answers
// could only be kept wait, and none is refused.
fn test_a_burst_of_large_responses_through_small_windows() {
	for c in [[128, 112 * 1024], [7, 1024 * 1024]] {
		streams, size := c[0], c[1]
		mut engine := Engine{}
		mut bridge := opened_bridge(unsafe { nil })
		bridge.conn.limit_output(output_limit)
		mut frames := []TestFrame{}
		mut out := []u8{}
		mut input := upload_opening(streams, size, false)
		input << upload_ends(streams)
		mut most_held := 0
		for input.len > 0 {
			out.clear()
			mut el := engine.loop(.ready)
			consumed, step := http2_takeover_conn(input, mut out, 99, voidptr(bridge),
				unsafe { nil }, mut el)
			assert consumed == input.len && step == .done
			if bridge.held.len > most_held {
				most_held = bridge.held.len
			}
			mut got := split_frames(out.clone())
			for engine.flush {
				assert engine.flushed(mut bridge, unsafe { nil }, mut out) == .done
				got << split_frames(out.clone())
			}
			input.clear()
			for f in got {
				if f.fh.type_ == .data && f.payload.len > 0 {
					http2.write_window_update(mut input, 0, u32(f.payload.len))
					if f.fh.flags & http2.flag_end_stream == 0 {
						http2.write_window_update(mut input, f.fh.stream_id, u32(f.payload.len))
					}
				}
			}
			frames << got
		}
		assert most_held > 0
		assert_echoed(frames, streams, size)
		assert bridge.conn.open_streams() == 0 && bridge.held.len == 0
	}
}

// A small answer asked for while a large one goes out in parts comes with the
// next part, not after the last one.
fn test_a_small_answer_beside_a_large_one() {
	mut engine := Engine{}
	mut bridge := opened_bridge(unsafe { nil })
	bridge.conn.limit_output(output_limit)
	size := 2 * output_limit
	_, step, _ := bridge_step(mut bridge, upload_opening(1, size, true))
	assert step == .done
	mut out := []u8{}
	mut el := engine.loop(.ready)
	mut input := upload_ends(1)
	input << get_frame(3, get_block(4))
	http2_takeover_conn(input, mut out, 99, voidptr(bridge), unsafe { nil }, mut el)
	assert bridge.held == [u32(3)]
	mut large := split_frames(out.clone()).filter(it.fh.stream_id == 1)
	assert engine.flushed(mut bridge, unsafe { nil }, mut out) == .done
	frames := split_frames(out.clone())
	assert frames[0].fh.stream_id == 3 && bridge.held.len == 0
	assert !bridge.conn.is_open(3) && bridge.conn.is_open(1)
	large << frames.filter(it.fh.stream_id == 1)
	assert engine.flushed(mut bridge, unsafe { nil }, mut out) == .done
	large << split_frames(out.clone())
	assert_echoed(large, 1, size)
	assert !engine.flush && bridge.conn.open_streams() == 0
}

// large_answer is an application whose every response has a body as large as an
// upload may be.
fn large_answer(req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	size := core.max_pending_write_bytes
	core.append_str(mut res, 'HTTP/1.1 200 OK\r\nContent-Length: ${size}\r\n\r\n')
	res << []u8{len: size, init: `x`}
	return .done
}

// Requests that come one by one, each for a large response, while `out` is sent
// as soon as it is written: what waits behind them stays bounded, and none is
// refused.
fn test_large_responses_asked_for_one_by_one() {
	mut w := &Worker{
		app: large_answer
	}
	mut engine := Engine{}
	mut bridge := opened_bridge(voidptr(w))
	bridge.conn.limit_output(output_limit)
	bridge_step(mut bridge, upload_opening(0, 0, true))
	streams := 12
	mut out := []u8{}
	mut got := 0
	mut ended := 0
	mut el := engine.loop(.ready)
	for i in 0 .. streams {
		out.clear()
		http2_takeover_conn(get_frame(u32(1 + 2 * i), get_block(4)), mut out, 99, voidptr(bridge),
			voidptr(w), mut el)
		got += data_bytes(out)
		ended += split_frames(out).filter(it.fh.type_ == .data
			&& it.fh.flags & http2.flag_end_stream != 0).len
		assert !split_frames(out).any(it.fh.type_ == .rst_stream)
	}
	for engine.flush {
		assert engine.flushed(mut bridge, voidptr(w), mut out) == .done
		frames := split_frames(out)
		assert !frames.any(it.fh.type_ == .rst_stream), 'a response was refused'
		got += data_bytes(out)
		ended += frames.filter(it.fh.type_ == .data && it.fh.flags & http2.flag_end_stream != 0).len
	}
	assert ended == streams && got == streams * core.max_pending_write_bytes
	assert bridge.conn.open_streams() == 0 && bridge.held.len == 0
}

// Requests that wait to be served: one the client resets is not served, and
// is forgotten at once; Server.shutdown() serves the others before the
// connection closes, and refuses what comes after its GOAWAY.
fn test_requests_that_wait_to_be_served() {
	mut engine := Engine{}
	mut bridge := opened_bridge(unsafe { nil })
	bridge.conn.limit_output(output_limit)
	mut out := []u8{len: output_limit}
	mut el := engine.loop(.ready)
	mut input := []u8{}
	for id in [u32(1), 3, 5] {
		input << get_frame(id, get_block_path('/'))
	}
	http2_takeover_conn(input, mut out, 99, voidptr(bridge), unsafe { nil }, mut el)
	assert bridge.held == [u32(1), 3, 5] && engine.flush
	assert out.len == output_limit, 'something was served with no room for it'
	input.clear()
	http2.write_rst_stream(mut input, 3, .cancel)
	http2_takeover_conn(input, mut out, 99, voidptr(bridge), unsafe { nil }, mut el)
	assert bridge.held == [u32(1), 5]
	el.reason = .shutdown
	assert bridge_event(mut out, -1, false, voidptr(bridge), unsafe { nil }, mut el) == .suspend
	before := out.len
	http2_takeover_conn(get_frame(7, get_block_path('/')), mut out, 99, voidptr(bridge),
		unsafe { nil }, mut el)
	refused := split_frames(out[before..].clone())
	assert refused.len == 1 && refused[0].fh.type_ == .rst_stream && refused[0].fh.stream_id == 7
	assert bridge.held == [u32(1), 5]
	assert engine.flushed(mut bridge, unsafe { nil }, mut out) == .close
	served := split_frames(out).filter(it.fh.type_ == .headers)
	assert served.map(it.fh.stream_id) == [u32(1), 5]
	assert !engine.flush && bridge.finished()
	// The next connection of the state starts with none.
	bridge.held << 9
	bridge.reset()
	assert bridge.held.len == 0 && !bridge.conn.holds_output()
}

// data_bytes is how much DATA is in acc.
fn data_bytes(acc []u8) int {
	mut n := 0
	mut pos := 0
	for pos + 9 <= acc.len {
		fh := http2.parse_frame_header(acc[pos..]) or { break }
		pos += 9 + int(fh.length)
		if fh.type_ == .data && pos <= acc.len {
			n += int(fh.length)
		}
	}
	return n
}

// 128 uploads of 112 KiB that end together (#435): 14 MiB of answers at once,
// almost twice what a connection may have unsent. Every one is served.
fn test_http2_uploads_that_end_together() ! {
	$if tinyc {
		eprintln('[test] takeover is inert under tcc; skipping')
		return
	}
	streams := http2.max_concurrent_streams
	size := 112 * 1024
	mut opening := []u8{}
	opening << http2.preface
	opening << upload_opening(streams, size, true)
	http2.write_frame_header(mut opening, .ping, 0, 0, 8)
	opening << []u8{len: 8, init: `p`}
	out := vtest.drive(server.ServerConfig{
		handler:              handle
		make_state:           make_worker
		push_watermark_bytes: core.max_pending_write_bytes
	}, [
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  opening
					until: fn (acc []u8) bool { // the PING's answer: the bodies are there
						return acc.len >= 8 && acc[acc.len - 8..].all(it == `p`)
					}
				},
				vtest.Round{
					send:  upload_ends(streams)
					until: fn [streams, size] (acc []u8) bool {
						return data_bytes(acc) >= streams * size
					}
				},
			]
		},
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert !c.unmet, 'cut after ${c.raw.len} bytes'
	assert_echoed(split_frames(c.raw), streams, size)
	assert out.inflight_after == 0 && out.active_after == 0
}

// An upload that pauses is reset after Worker.upload_wait_ms, and only it: what
// its client still sends of it does no harm, and the connection goes on (#447).
fn test_http2_a_paused_upload_ends() ! {
	$if tinyc {
		eprintln('[test] takeover is inert under tcc; skipping')
		return
	}
	mut opening := []u8{}
	opening << http2.preface
	opening << upload_opening(2, 16384, false)
	mut rest := []u8{}
	http2.write_data_header(mut rest, 1, 5, true)
	rest << 'late!'.bytes()
	rest << get_frame(5, get_block(4))
	out := vtest.drive(server.ServerConfig{
		handler:    handle
		make_state: fn () voidptr {
			return &Worker{
				upload_wait_ms: 300
			}
		}
	}, [
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  opening
					until: fn (acc []u8) bool {
						return split_whole(acc).filter(it.fh.type_ == .rst_stream).len == 2
					}
				},
				vtest.Round{
					send:  rest
					until: fn (acc []u8) bool {
						return split_whole(acc).any(it.fh.stream_id == 5
							&& it.fh.flags & http2.flag_end_stream != 0)
					}
				},
			]
		},
	])!
	c := out.conns[0]
	assert c.connect_err == '', c.connect_err
	assert !c.unmet, c.raw.hex()
	frames := split_frames(c.raw)
	assert !frames.any(it.fh.type_ == .goaway)
	for f in frames.filter(it.fh.type_ == .rst_stream) {
		assert f.payload == [u8(0), 0, 0, u8(http2.ErrorCode.cancel)]
	}
	assert out.inflight_after == 0 && out.active_after == 0
}

// The bridge arms one timer for the uploads of a connection, and none for the
// requests that came whole.
fn test_one_timer_for_the_uploads() {
	mut engine := Engine{}
	mut w := &Worker{
		upload_wait_ms: 5000
	}
	mut bridge := opened_bridge(voidptr(w))
	bridge.conn.limit_body_wait(w.upload_wait_ms)
	mut out := []u8{}
	mut el := engine.loop(.ready)
	http2_takeover_conn(get_frame(1, get_block(4)), mut out, 99, voidptr(bridge), voidptr(w), mut
		el)
	assert engine.timer == 0 && !bridge.timed
	mut block := []u8{}
	http2.encode_indexed(mut block, 3)
	http2.encode_indexed(mut block, 6)
	http2.encode_literal_name_idx(mut block, 4, '/echo')
	mut opening := []u8{}
	http2.write_frame_header(mut opening, .headers, http2.flag_end_headers, 3, block.len)
	opening << block
	http2_takeover_conn(opening, mut out, 99, voidptr(bridge), voidptr(w), mut el)
	assert engine.timer == 5000 && bridge.timed
	engine.timer = 0
	mut end := []u8{}
	http2.write_data_header(mut end, 3, 2, true)
	end << 'ok'.bytes()
	http2_takeover_conn(end, mut out, 99, voidptr(bridge), voidptr(w), mut el)
	assert engine.timer == 0, 'data armed the timer again'
	el.reason = .timeout
	assert bridge_event(mut out, 99, false, voidptr(bridge), voidptr(w), mut el) == .done
	assert engine.timer == 0 && !bridge.timed
	assert !split_frames(out).any(it.fh.type_ == .rst_stream)
}

// split_whole is split_frames for bytes that may end within a frame.
fn split_whole(acc []u8) []TestFrame {
	mut end := 0
	for end + 9 <= acc.len {
		fh := http2.parse_frame_header(acc[end..]) or { break }
		if end + 9 + int(fh.length) > acc.len {
			break
		}
		end += 9 + int(fh.length)
	}
	return split_frames(acc[..end])
}

// answer_of is what a client reads of a stream's answer: its fields and body.
fn answer_of(out []u8, stream_id u32) !([]http2.HeaderField, string) {
	mut fields := []http2.HeaderField{}
	mut body := ''
	for f in split_frames(out).filter(it.fh.stream_id == stream_id) {
		if f.fh.type_ == .headers {
			mut dec := http2.new_decoder(http2.hpack_default_table_size)
			fields = dec.decode(f.payload)!
		} else {
			body += f.payload.bytestr()
		}
	}
	return fields, body
}

// The native path and the bridge answer GET / alike, and what is not the native
// path's goes to the bridge.
fn test_the_native_path_answers_as_the_bridge_does() ! {
	w := make_worker()
	mut native := opened_bridge(w)
	mut bridged := opened_bridge(unsafe { nil })
	mut el := core.EventLoop{}
	mut a := []u8{}
	mut b := []u8{}
	http2_takeover_conn(get_frame(1, get_block(4)), mut a, 99, voidptr(native), w, mut el)
	http2_takeover_conn(get_frame(1, get_block(4)), mut b, 99, voidptr(bridged), unsafe { nil }, mut
		el)
	assert native.h1_req.len == 0 && bridged.h1_req.len > 0
	fields, body := answer_of(a, 1)!
	assert fields == [hf(':status', '200'), hf('content-type', 'text/plain'),
		hf('content-length', '23')]
	bridged_fields, bridged_body := answer_of(b, 1)!
	assert fields == bridged_fields && body == bridged_body && body.len == 23
	assert split_frames(a).last().fh.flags & http2.flag_end_stream != 0

	mut out := []u8{}
	http2_takeover_conn(get_frame(3, get_block_path('/nothing')), mut out, 99, voidptr(native), w, mut
		el)
	other, _ := answer_of(out, 3)!
	assert other[0] == hf(':status', '404') && native.h1_req.len > 0
	mut post := []u8{}
	http2.encode_indexed(mut post, 3) // :method POST
	http2.encode_indexed(mut post, 6)
	http2.encode_indexed(mut post, 4)
	out.clear()
	http2_takeover_conn(get_frame(5, post), mut out, 99, voidptr(native), w, mut el)
	posted, _ := answer_of(out, 5)!
	assert posted[0] == hf(':status', '404')
}

// events_opened is a connection with GET /events open on stream 1.
fn events_opened(w voidptr, mut engine Engine, first_window u32) !&BridgeState {
	mut bridge := opened_bridge(w)
	mut el := engine.loop(.ready)
	mut input := []u8{}
	http2.write_settings(mut input, [
		http2.Setting{
			id:  http2.setting_initial_window_size
			val: first_window
		},
	])
	input << get_frame(1, get_block_path('/events'))
	mut out := []u8{}
	_, step := http2_takeover_conn(input, mut out, 99, voidptr(bridge), w, mut el)
	assert step == .done
	fields, body := answer_of(out, 1)!
	assert fields == [hf(':status', '200'), hf('content-type', 'text/event-stream'),
		hf('cache-control', 'no-cache')]
	assert body == if first_window > 0 { tick_event.bytestr() } else { '' }
	assert bridge.waits.len == 1 && bridge.conn.is_open(1)
	return bridge
}

// GET /events: an event per tick for as long as the client is there. One that
// takes nothing is not written to again, and gets the next when it does.
fn test_events_are_sent_in_parts() ! {
	$if linux || macos {
		w := &Worker{
			native:  native_route
			tick_ms: 5
		}
		mut engine := Engine{}
		mut bridge := events_opened(w, mut engine, http2.default_window_size)!
		mut el := engine.loop(.ready)
		mut out := []u8{}
		for _ in 0 .. 3 {
			out.clear()
			assert engine.cont(mut out, engine.fd, false, engine.payload, w, mut el) == .done
			frames := split_frames(out)
			assert frames.len == 1 && frames[0].payload == tick_event
			assert frames[0].fh.flags & http2.flag_end_stream == 0
		}
		// The client resets the stream: the wait is cancelled, and given back at
		// its last call.
		mut reset := []u8{}
		http2.write_rst_stream(mut reset, 1, .cancel)
		http2_takeover_conn(reset, mut out, 99, voidptr(bridge), w, mut el)
		assert engine.cancelled == engine.payload && bridge.waits.len == 0
		el.reason = .cancelled
		engine.cont(mut out, -1, false, engine.payload, w, mut el)
		assert w.free_waits.len == 1
		transport.close_fd(engine.fd) // the worker's to do

		// No window: the first event waits, and no other joins it.
		bridge = events_opened(w, mut engine, 0)!
		el.reason = .ready
		for _ in 0 .. 3 {
			out.clear()
			engine.cont(mut out, engine.fd, false, engine.payload, w, mut el)
			assert out.len == 0 && bridge.conn.unsent(1) == tick_event.len
		}
		mut window := []u8{}
		http2.write_window_update(mut window, 1, 1000)
		http2_takeover_conn(window, mut out, 99, voidptr(bridge), w, mut el)
		assert split_frames(out)[0].payload == tick_event && bridge.conn.unsent(1) == 0
		out.clear()
		engine.cont(mut out, engine.fd, false, engine.payload, w, mut el)
		assert split_frames(out)[0].payload == tick_event

		// A shutdown ends the stream at the next tick, and the connection.
		out.clear()
		el.reason = .shutdown
		assert bridge_event(mut out, -1, false, voidptr(bridge), w, mut el) == .suspend
		out.clear()
		el.reason = .ready
		assert engine.cont(mut out, engine.fd, false, engine.payload, w, mut el) == .close
		last := split_frames(out)
		assert last.len == 1 && last[0].payload.len == 0
		assert last[0].fh.flags & http2.flag_end_stream != 0
		assert bridge.waits.len == 0 && w.free_waits.len == 1
	}
}

// An event that finds the output full goes out at the .flushed that its tick asks
// for: with its windows open, the client may have nothing to send that would.
// And the wait of a stream that is over by the server's doing ends at the tick.
fn test_events_behind_a_full_output() ! {
	$if linux || macos {
		w := &Worker{
			native: native_route
		}
		mut engine := Engine{}
		mut bridge := events_opened(w, mut engine, http2.default_window_size)!
		bridge.conn.limit_output(output_limit)
		mut el := engine.loop(.ready)
		mut full := []u8{len: output_limit}
		assert engine.cont(mut full, engine.fd, false, engine.payload, w, mut el) == .done
		assert full.len == output_limit && bridge.conn.unsent(1) == tick_event.len
		assert engine.flush
		mut out := []u8{}
		assert engine.flushed(mut bridge, w, mut out) == .done
		assert split_frames(out)[0].payload == tick_event && bridge.conn.unsent(1) == 0

		bridge.conn.abort_stream(mut out, 1, .enhance_your_calm)
		out.clear()
		el.reason = .ready
		assert engine.cont(mut out, engine.fd, false, engine.payload, w, mut el) == .done
		assert out.len == 0 && bridge.waits.len == 0 && w.free_waits.len == 1
	}
}

// Where a stream cannot wait, GET /events says so, and keeps nothing.
fn test_events_without_waits_are_a_501() ! {
	w := make_worker()
	mut bridge := opened_bridge(w)
	mut engine := Engine{
		refuses: true
	}
	mut el := engine.loop(.ready)
	mut out := []u8{}
	http2_takeover_conn(get_frame(1, get_block_path('/events')), mut out, 99, voidptr(bridge), w, mut
		el)
	fields, _ := answer_of(out, 1)!
	assert fields == [hf(':status', '501')]
	assert bridge.waits.len == 0 && !bridge.conn.is_open(1)
}
