module http2

// ServerConn state-machine tests: client-side frames are built with the same
// symmetric writers, fed through consume in engine-realistic slices (whole
// bursts, split frames, pipelined preface), and the machine's output is
// re-parsed with the same frame codec.

struct ParsedFrame {
	fh      FrameHeader
	payload []u8
}

// frames_of splits an output buffer back into frames.
fn frames_of(buf []u8) []ParsedFrame {
	mut out := []ParsedFrame{}
	mut pos := 0
	for pos + frame_header_len <= buf.len {
		fh := parse_frame_header(buf[pos..]) or { panic(err) }
		total := frame_header_len + int(fh.length)
		assert pos + total <= buf.len
		out << ParsedFrame{
			fh:      fh
			payload: buf[pos + frame_header_len..pos + total]
		}
		pos += total
	}
	assert pos == buf.len
	return out
}

fn hf(name string, value string) HeaderField {
	return HeaderField{
		name:  name
		value: value
	}
}

// get_request_block builds a GET / request header block from static indexes:
// :method GET (2), :scheme http (6), :path / (4), :authority literal (1).
fn get_request_block() []u8 {
	mut block := []u8{}
	encode_indexed(mut block, 2)
	encode_indexed(mut block, 6)
	encode_indexed(mut block, 4)
	encode_literal_name_idx(mut block, 1, 'x.test')
	return block
}

fn get_request_fields() []HeaderField {
	return [hf(':method', 'GET'), hf(':scheme', 'http'), hf(':path', '/'), hf(':authority', 'x.test')]
}

fn test_server_preface_parses() ! {
	mut c := new_server_conn()
	mut out := []u8{}
	c.write_server_preface(mut out)
	frames := frames_of(out)
	assert frames.len == 1
	assert frames[0].fh.type_ == .settings
	assert frames[0].fh.flags & flag_ack == 0
	settings := parse_settings(frames[0].payload)!
	assert settings.len == 2
	assert settings[0].id == setting_max_concurrent_streams
	assert int(settings[0].val) == max_concurrent_streams
}

fn test_preface_tail_and_settings_handshake() {
	mut c := new_server_conn()
	mut input := []u8{}
	input << preface_tail
	write_settings(mut input, []) // empty client SETTINGS
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len
	assert !closing
	assert reqs.len == 0
	frames := frames_of(out)
	assert frames.len == 1
	assert frames[0].fh.type_ == .settings
	assert frames[0].fh.flags & flag_ack != 0
}

fn test_bad_preface_tail_closes() {
	mut c := new_server_conn()
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume('XM\r\n\r\n'.bytes(), mut out, mut reqs)
	assert closing
	frames := frames_of(out)
	assert frames.len == 1
	assert frames[0].fh.type_ == .goaway
}

// handshake feeds the preface tail + empty client SETTINGS and discards the ack.
fn handshake(mut c ServerConn) {
	mut input := []u8{}
	input << preface_tail
	write_settings(mut input, [])
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len
	assert !closing
}

fn test_get_request_and_response() ! {
	mut c := new_server_conn()
	handshake(mut c)
	block := get_request_block()
	mut input := []u8{}
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 1, block.len)
	input << block
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len
	assert !closing
	assert reqs.len == 1
	assert reqs[0].stream_id == 1
	assert reqs[0].headers == get_request_fields()
	assert reqs[0].body.len == 0

	// Respond: 200 + a body, then check the wire shape end to end.
	mut resp_block := []u8{}
	encode_status(mut resp_block, 200)
	encode_literal(mut resp_block, 'content-type', 'text/plain')
	c.write_response_headers(mut out, 1, resp_block, false)
	c.write_response_data(mut out, 1, 'hello over http2'.bytes())
	frames := frames_of(out)
	assert frames.len == 2
	assert frames[0].fh.type_ == .headers
	assert frames[0].fh.flags & flag_end_headers != 0
	assert frames[0].fh.flags & flag_end_stream == 0
	mut d := new_decoder(hpack_default_table_size)
	decoded := d.decode(frames[0].payload)!
	assert decoded == [hf(':status', '200'), hf('content-type', 'text/plain')]
	assert frames[1].fh.type_ == .data
	assert frames[1].fh.flags & flag_end_stream != 0
	assert frames[1].payload.bytestr() == 'hello over http2'
	// The stream is done — its state must be released.
	assert c.streams.len == 0
}

fn test_post_body_and_window_replenish() {
	mut c := new_server_conn()
	handshake(mut c)
	mut block := []u8{}
	encode_indexed(mut block, 3) // :method POST
	encode_indexed(mut block, 6)
	encode_indexed(mut block, 4)
	encode_literal_name_idx(mut block, 1, 'x.test')
	mut input := []u8{}
	write_frame_header(mut input, .headers, flag_end_headers, 1, block.len)
	input << block
	write_data_header(mut input, 1, 5, false)
	input << 'hello'.bytes()
	write_data_header(mut input, 1, 6, true)
	input << ' world'.bytes()
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len
	assert !closing
	assert reqs.len == 1
	assert reqs[0].body.bytestr() == 'hello world'
	// First DATA (not END_STREAM): connection + stream replenishment.
	// Second DATA (END_STREAM): connection replenishment only.
	frames := frames_of(out)
	assert frames.len == 3
	assert frames[0].fh.type_ == .window_update
	assert frames[0].fh.stream_id == 0
	assert read_u32(frames[0].payload, 0) == 5
	assert frames[1].fh.type_ == .window_update
	assert frames[1].fh.stream_id == 1
	assert read_u32(frames[1].payload, 0) == 5
	assert frames[2].fh.type_ == .window_update
	assert frames[2].fh.stream_id == 0
	assert read_u32(frames[2].payload, 0) == 6
}

fn test_partial_frame_buffering() {
	mut c := new_server_conn()
	handshake(mut c)
	block := get_request_block()
	mut whole := []u8{}
	write_frame_header(mut whole, .headers, flag_end_headers | flag_end_stream, 1, block.len)
	whole << block
	// First burst stops mid-payload: nothing consumed beyond complete frames.
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed1, closing1 := c.consume(whole[..whole.len - 3], mut out, mut reqs)
	assert consumed1 == 0
	assert !closing1
	assert reqs.len == 0
	// The engine compacts and re-calls with the tail appended.
	consumed2, closing2 := c.consume(whole, mut out, mut reqs)
	assert consumed2 == whole.len
	assert !closing2
	assert reqs.len == 1
}

fn test_ping_echo() {
	mut c := new_server_conn()
	handshake(mut c)
	opaque := [u8(9), 8, 7, 6, 5, 4, 3, 2]
	mut input := []u8{}
	write_frame_header(mut input, .ping, 0, 0, 8)
	input << opaque
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert !closing
	frames := frames_of(out)
	assert frames.len == 1
	assert frames[0].fh.type_ == .ping
	assert frames[0].fh.flags & flag_ack != 0
	assert frames[0].payload == opaque
}

fn test_flow_control_parks_and_window_update_flushes() {
	mut c := new_server_conn()
	// Client SETTINGS: initial stream window of 10 bytes.
	mut input := []u8{}
	input << preface_tail
	write_settings(mut input, [
		Setting{
			id:  setting_initial_window_size
			val: 10
		},
	])
	block := get_request_block()
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 1, block.len)
	input << block
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len
	assert !closing
	assert reqs.len == 1
	// A 25-byte body against a 10-byte stream window: 10 sent, 15 parked.
	out.clear()
	body := 'abcdefghijklmnopqrstuvwxy'.bytes()
	mut resp_block := []u8{}
	encode_status(mut resp_block, 200)
	c.write_response_headers(mut out, 1, resp_block, false)
	c.write_response_data(mut out, 1, body)
	mut frames := frames_of(out)
	assert frames.len == 2
	assert frames[1].fh.type_ == .data
	assert int(frames[1].fh.length) == 10
	assert frames[1].fh.flags & flag_end_stream == 0
	assert c.streams.len == 1
	// WINDOW_UPDATE for the stream releases the rest, END_STREAM included.
	out.clear()
	mut wu := []u8{}
	write_window_update(mut wu, 1, 15)
	_, closing2 := c.consume(wu, mut out, mut reqs)
	assert !closing2
	frames = frames_of(out)
	assert frames.len == 1
	assert frames[0].fh.type_ == .data
	assert int(frames[0].fh.length) == 15
	assert frames[0].fh.flags & flag_end_stream != 0
	assert frames[0].payload.bytestr() == 'klmnopqrstuvwxy'
	assert c.streams.len == 0
}

fn test_unknown_frame_type_ignored() {
	mut c := new_server_conn()
	handshake(mut c)
	// Type 0x0b does not exist — the frame must be skipped whole.
	input := [u8(0), 0, 2, 0x0b, 0, 0, 0, 0, 1, 0xaa, 0xbb]
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len
	assert !closing
	assert out.len == 0
}

fn test_push_promise_from_client_is_fatal() {
	mut c := new_server_conn()
	handshake(mut c)
	mut input := []u8{}
	write_frame_header(mut input, .push_promise, flag_end_headers, 1, 0)
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert closing
	frames := frames_of(out)
	assert frames[frames.len - 1].fh.type_ == .goaway
}

fn test_oversized_frame_is_fatal() {
	mut c := new_server_conn()
	handshake(mut c)
	// A frame header claiming 20000 bytes: above SETTINGS_MAX_FRAME_SIZE.
	input := [u8(0x00), 0x4e, 0x20, 0x00, 0, 0, 0, 0, 1]
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert closing
	frames := frames_of(out)
	assert frames[frames.len - 1].fh.type_ == .goaway
	assert read_u32(frames[frames.len - 1].payload, 4) == u32(ErrorCode.frame_size_error)
}

fn test_new_stream_ids_must_ascend() {
	mut c := new_server_conn()
	handshake(mut c)
	block5 := get_request_block()
	mut input := []u8{}
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 5, block5.len)
	input << block5
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing1 := c.consume(input, mut out, mut reqs)
	assert !closing1
	assert reqs.len == 1
	// Stream 3 after stream 5 — protocol error, connection-fatal.
	block3 := get_request_block()
	mut input2 := []u8{}
	write_frame_header(mut input2, .headers, flag_end_headers | flag_end_stream, 3, block3.len)
	input2 << block3
	out.clear()
	_, closing2 := c.consume(input2, mut out, mut reqs)
	assert closing2
	frames := frames_of(out)
	assert frames[frames.len - 1].fh.type_ == .goaway
}

fn test_validate_request_fields_rules() {
	ok0, cl0 := validate_request_fields([hf(':method', 'GET'), hf(':scheme', 'http'), hf(':path', '/'),
		hf(':authority', 'x')])
	assert ok0
	assert cl0 == -1
	ok1, _ := validate_request_fields([hf(':method', 'GET'), hf(':scheme', 'http')])
	assert !ok1 // missing :path
	ok2, _ := validate_request_fields([hf(':method', 'GET'), hf(':scheme', 'http'), hf('x', 'y'),
		hf(':path', '/')])
	assert !ok2 // pseudo-header after a regular field
	ok3, _ := validate_request_fields([hf(':method', 'GET'), hf(':scheme', 'http'), hf(':path', '/'),
		hf(':status', '200')])
	assert !ok3 // response pseudo-header in a request
	ok4, _ := validate_request_fields([hf(':method', 'GET'), hf(':scheme', 'http'), hf(':path', '')])
	assert !ok4 // empty :path
	ok5, _ := validate_request_fields([hf(':method', 'GET'), hf(':scheme', 'http'), hf(':path', '/'),
		hf('connection', 'close')])
	assert !ok5 // connection-specific field
	ok6, _ := validate_request_fields([hf(':method', 'GET'), hf(':scheme', 'http'), hf(':path', '/'),
		hf('te', 'gzip')])
	assert !ok6 // te may only carry 'trailers'
	ok7, cl7 := validate_request_fields([hf(':method', 'POST'), hf(':scheme', 'http'),
		hf(':path', '/'), hf('content-length', '42')])
	assert ok7
	assert cl7 == 42
	ok8, _ := validate_request_fields([hf(':method', 'POST'), hf(':scheme', 'http'), hf(':path', '/'),
		hf('content-length', '4'), hf('content-length', '5')])
	assert !ok8 // differing duplicate content-length
	ok9, _ := validate_request_fields([hf(':method', 'CONNECT'), hf(':scheme', 'http'),
		hf(':path', '/'), hf(':authority', 'x')])
	assert !ok9 // CONNECT must omit :scheme and :path
	ok10, _ := validate_request_fields([hf(':method', 'CONNECT'), hf(':authority', 'x:443')])
	assert ok10
	ok11, _ := validate_request_fields([hf(':method', 'GET'), hf(':scheme', 'http'), hf(':path', '/'),
		hf('X-Bad', 'v')])
	assert !ok11 // uppercase field name
}

fn test_malformed_request_is_rst_not_fatal() {
	mut c := new_server_conn()
	handshake(mut c)
	mut block := []u8{}
	encode_indexed(mut block, 2)
	encode_indexed(mut block, 6)
	encode_indexed(mut block, 4)
	encode_literal_name_idx(mut block, 1, 'x.test')
	encode_literal(mut block, 'X-Bad', 'v') // uppercase name — malformed (§8.2)
	mut input := []u8{}
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 1, block.len)
	input << block
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len
	assert !closing
	assert reqs.len == 0
	frames := frames_of(out)
	assert frames.len == 1
	assert frames[0].fh.type_ == .rst_stream
	assert read_u32(frames[0].payload, 0) == u32(ErrorCode.protocol_error)
	// The connection lives on: a valid request on the next stream works.
	block2 := get_request_block()
	mut input2 := []u8{}
	write_frame_header(mut input2, .headers, flag_end_headers | flag_end_stream, 3, block2.len)
	input2 << block2
	out.clear()
	_, closing2 := c.consume(input2, mut out, mut reqs)
	assert !closing2
	assert reqs.len == 1
	assert reqs[0].stream_id == 3
}

fn test_content_length_mismatch_is_malformed() {
	mut c := new_server_conn()
	handshake(mut c)
	mut block := []u8{}
	encode_indexed(mut block, 3) // :method POST
	encode_indexed(mut block, 6)
	encode_indexed(mut block, 4)
	encode_literal(mut block, 'content-length', '5')
	mut input := []u8{}
	write_frame_header(mut input, .headers, flag_end_headers, 1, block.len)
	input << block
	write_data_header(mut input, 1, 2, true)
	input << 'hi'.bytes()
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len
	assert !closing
	assert reqs.len == 0 // 2 != 5 — malformed, never surfaced (§8.1.1)
	frames := frames_of(out)
	assert frames[frames.len - 1].fh.type_ == .rst_stream
	assert c.streams.len == 0
}

fn test_window_update_zero_on_stream_is_stream_error() {
	mut c := new_server_conn()
	handshake(mut c)
	block := get_request_block()
	mut input := []u8{}
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 1, block.len)
	input << block
	mut out := []u8{}
	mut reqs := []Http2Request{}
	c1, cl1 := c.consume(input, mut out, mut reqs)
	assert c1 == input.len
	assert !cl1
	out.clear()
	mut wu := []u8{}
	write_window_update(mut wu, 1, 0)
	_, closing := c.consume(wu, mut out, mut reqs)
	assert !closing // stream error, not a connection error (§6.9)
	frames := frames_of(out)
	assert frames.len == 1
	assert frames[0].fh.type_ == .rst_stream
}

fn test_ping_after_goaway_still_answered() {
	mut c := new_server_conn()
	handshake(mut c)
	// A peer GOAWAY does not close the connection (it only forbids new
	// streams; the peer closes the TCP connection itself) — a PING after it
	// must still get its ack (§6.8).
	mut input := []u8{}
	write_goaway(mut input, 0, .no_error)
	opaque := [u8(1), 2, 3, 4, 5, 6, 7, 8]
	write_frame_header(mut input, .ping, 0, 0, 8)
	input << opaque
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len
	assert !closing
	frames := frames_of(out)
	assert frames.len == 1
	assert frames[0].fh.type_ == .ping
	assert frames[0].fh.flags & flag_ack != 0
	assert frames[0].payload == opaque
}

fn test_goaway_on_a_stream_is_fatal() {
	mut c := new_server_conn()
	handshake(mut c)
	// GOAWAY is connection-level only — a non-zero stream id is a
	// connection error of type PROTOCOL_ERROR (§6.8).
	mut input := []u8{}
	write_frame_header(mut input, .goaway, 0, 1, 8)
	input << [u8(0), 0, 0, 0, 0, 0, 0, 0]
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert closing
	frames := frames_of(out)
	assert frames[frames.len - 1].fh.type_ == .goaway
	assert read_u32(frames[frames.len - 1].payload, 4) == u32(ErrorCode.protocol_error)
}

fn test_settings_window_growth_flushes_parked_data() {
	mut c := new_server_conn()
	// Handshake with an initial stream window of ZERO: every response byte
	// parks.
	mut input := []u8{}
	input << preface_tail
	write_settings(mut input, [
		Setting{
			id:  setting_initial_window_size
			val: 0
		},
	])
	block := get_request_block()
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 1, block.len)
	input << block
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert !closing
	assert reqs.len == 1
	out.clear()
	mut resp_block := []u8{}
	encode_status(mut resp_block, 200)
	c.write_response_headers(mut out, 1, resp_block, false)
	c.write_response_data(mut out, 1, 'parked'.bytes())
	mut frames := frames_of(out)
	assert frames.len == 1 // HEADERS only — all DATA parked behind window 0
	// SETTINGS raising the initial window must unpark it (§6.9.2).
	out.clear()
	mut grow := []u8{}
	write_settings(mut grow, [
		Setting{
			id:  setting_initial_window_size
			val: 1
		},
	])
	_, closing2 := c.consume(grow, mut out, mut reqs)
	assert !closing2
	frames = frames_of(out)
	assert frames.len == 2
	assert frames[0].fh.type_ == .settings
	assert frames[0].fh.flags & flag_ack != 0
	assert frames[1].fh.type_ == .data
	assert int(frames[1].fh.length) == 1
	assert frames[1].payload.bytestr() == 'p'
}

fn test_window_update_on_idle_stream_is_fatal() {
	mut c := new_server_conn()
	handshake(mut c)
	mut input := []u8{}
	write_window_update(mut input, 5, 1) // stream 5 was never opened
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert closing
	frames := frames_of(out)
	assert frames[frames.len - 1].fh.type_ == .goaway
	assert read_u32(frames[frames.len - 1].payload, 4) == u32(ErrorCode.protocol_error)
}

fn test_rst_on_idle_stream_is_fatal() {
	mut c := new_server_conn()
	handshake(mut c)
	mut input := []u8{}
	write_rst_stream(mut input, 5, .cancel) // stream 5 was never opened
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert closing
	frames := frames_of(out)
	assert frames[frames.len - 1].fh.type_ == .goaway
}

fn test_data_on_idle_stream_is_fatal() {
	mut c := new_server_conn()
	handshake(mut c)
	mut input := []u8{}
	write_data_header(mut input, 5, 2, true)
	input << 'hi'.bytes()
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert closing
	frames := frames_of(out)
	assert frames[frames.len - 1].fh.type_ == .goaway
}

fn test_extension_frame_inside_header_block_is_fatal() {
	mut c := new_server_conn()
	handshake(mut c)
	block := get_request_block()
	mut input := []u8{}
	// HEADERS without END_HEADERS opens a block...
	write_frame_header(mut input, .headers, flag_end_stream, 1, block.len)
	input << block
	// ...an unknown frame type interleaves — must kill the connection (§4.3).
	input << [u8(0), 0, 0, 0x0b, 0, 0, 0, 0, 1]
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert closing
	frames := frames_of(out)
	assert frames[frames.len - 1].fh.type_ == .goaway
}

fn test_headers_self_dependency_is_stream_error() {
	mut c := new_server_conn()
	handshake(mut c)
	block := get_request_block()
	mut input := []u8{}
	// HEADERS with the PRIORITY flag whose dependency is the stream itself.
	flags := flag_end_headers | flag_end_stream | flag_priority
	write_frame_header(mut input, .headers, flags, 1, block.len + 5)
	input << [u8(0), 0, 0, 1, 16] // depend on stream 1 (self), weight 16
	input << block
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert !closing
	assert reqs.len == 0
	frames := frames_of(out)
	assert frames[0].fh.type_ == .rst_stream
}

// Leak-regression guard: under `-gc none` a dropped &StreamState is never
// reclaimed, so 50 requests must REUSE one StreamState via the free-list, not
// leak 50. Asserts the map drains AND the free-list stays at one entry.
fn test_stream_state_reused_across_requests() {
	mut c := new_server_conn()
	handshake(mut c)
	block := get_request_block()
	mut sid := u32(1)
	for _ in 0 .. 50 {
		mut input := []u8{}
		write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, sid, block.len)
		input << block
		mut out := []u8{}
		mut reqs := []Http2Request{}
		_, closing := c.consume(input, mut out, mut reqs)
		assert !closing
		assert reqs.len == 1
		mut rb := []u8{}
		encode_status(mut rb, 200)
		c.write_response_headers(mut out, sid, rb, false)
		c.write_response_data(mut out, sid, 'ok'.bytes())
		assert !c.streams.has(sid) // released back to the free-list
		sid += 2
	}
	assert c.streams.len == 0
	assert c.free_streams.len == 1 // ONE reused state, not 50 leaked
}

// A response that fits the send window is emitted directly to `out`; nothing
// is copied into the stream's pending buffer and the stream is released.
fn test_response_data_within_window_does_not_buffer() {
	mut c := new_server_conn()
	handshake(mut c)
	block := get_request_block()
	mut input := []u8{}
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 1, block.len)
	input << block
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, _ := c.consume(input, mut out, mut reqs)
	out.clear()
	mut rb := []u8{}
	encode_status(mut rb, 200)
	c.write_response_headers(mut out, 1, rb, false)
	c.write_response_data(mut out, 1, 'hello over http2'.bytes())
	assert !c.streams.has(1) // fit the window → emitted + released, none parked
	frames := frames_of(out)
	assert frames.len == 2
	assert frames[1].fh.type_ == .data
	assert frames[1].fh.flags & flag_end_stream != 0
	assert frames[1].payload.bytestr() == 'hello over http2'
}

fn test_rst_stream_drops_state() {
	mut c := new_server_conn()
	handshake(mut c)
	block := get_request_block()
	mut input := []u8{}
	// Open stream 1 without END_STREAM (a request still uploading)...
	write_frame_header(mut input, .headers, flag_end_headers, 1, block.len)
	input << block
	// ...then the client aborts it.
	write_rst_stream(mut input, 1, .cancel)
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len
	assert !closing
	assert reqs.len == 0
	assert c.streams.len == 0
}

// A server whose streams wait for something finds those that nobody waits for.
fn test_streams_ended_and_is_open() {
	mut c := open_request_stream(100)
	mut out := []u8{}
	mut reqs := []Http2Request{}
	mut ping := []u8{}
	write_frame_header(mut ping, .ping, 0, 0, 8)
	ping << []u8{len: 8}
	c.consume(ping, mut out, mut reqs)
	assert !c.streams_ended() && c.is_open(1) && !c.is_open(3)
	mut rst := []u8{}
	write_rst_stream(mut rst, 1, .cancel)
	c.consume(rst, mut out, mut reqs)
	assert c.streams_ended() && !c.is_open(1)
	c.consume(ping, mut out, mut reqs)
	assert !c.streams_ended()
}

// trailers_block builds a `grpc-status: 0` trailer block (a literal field).
fn trailers_block() []u8 {
	mut block := []u8{}
	encode_literal(mut block, 'grpc-status', '0')
	return block
}

// open_request_stream runs the handshake plus one complete GET on stream 1 and
// returns the connection ready for its response.
fn open_request_stream(window u32) &ServerConn {
	mut c := new_server_conn()
	mut input := []u8{}
	input << preface_tail
	if window > 0 {
		write_settings(mut input, [
			Setting{
				id:  setting_initial_window_size
				val: window
			},
		])
	} else {
		write_settings(mut input, [])
	}
	block := get_request_block()
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 1, block.len)
	input << block
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len
	assert !closing
	assert reqs.len == 1
	return c
}

fn test_response_trailers_follow_an_open_body() ! {
	mut c := open_request_stream(0)
	mut out := []u8{}
	mut resp_block := []u8{}
	encode_status(mut resp_block, 200)
	encode_literal(mut resp_block, 'content-type', 'application/grpc')
	c.write_response_headers(mut out, 1, resp_block, false)
	c.write_response_body(mut out, 1, [u8(0), 0, 0, 0, 2, 0x08, 0x03], false)
	// the body went out without END_STREAM: the stream waits for its trailers
	assert c.streams.len == 1
	c.write_response_trailers(mut out, 1, trailers_block())
	frames := frames_of(out)
	assert frames.len == 3
	assert frames[0].fh.type_ == .headers
	assert frames[0].fh.flags & flag_end_stream == 0
	assert frames[1].fh.type_ == .data
	assert frames[1].fh.flags & flag_end_stream == 0
	assert frames[1].payload == [u8(0), 0, 0, 0, 2, 0x08, 0x03]
	assert frames[2].fh.type_ == .headers
	assert frames[2].fh.flags & flag_end_stream != 0
	assert frames[2].fh.flags & flag_end_headers != 0
	mut d := new_decoder(hpack_default_table_size)
	_ := d.decode(frames[0].payload)!
	assert d.decode(frames[2].payload)! == [hf('grpc-status', '0')]
	assert c.streams.len == 0
}

fn test_response_trailers_wait_for_parked_data() {
	// A 25-byte open body against a 10-byte stream window: 10 bytes go out, 15
	// park, and the trailers must not overtake them.
	mut c := open_request_stream(10)
	mut out := []u8{}
	mut resp_block := []u8{}
	encode_status(mut resp_block, 200)
	c.write_response_headers(mut out, 1, resp_block, false)
	c.write_response_body(mut out, 1, 'abcdefghijklmnopqrstuvwxy'.bytes(), false)
	c.write_response_trailers(mut out, 1, trailers_block())
	mut frames := frames_of(out)
	assert frames.len == 2
	assert frames[1].fh.type_ == .data
	assert int(frames[1].fh.length) == 10
	assert frames[1].fh.flags & flag_end_stream == 0
	assert c.streams.len == 1
	// The window reopens: the rest of the body, then the trailers, in that order.
	out.clear()
	mut wu := []u8{}
	write_window_update(mut wu, 1, 15)
	mut reqs := []Http2Request{}
	_, closing := c.consume(wu, mut out, mut reqs)
	assert !closing
	frames = frames_of(out)
	assert frames.len == 2
	assert frames[0].fh.type_ == .data
	assert frames[0].fh.flags & flag_end_stream == 0
	assert frames[0].payload.bytestr() == 'klmnopqrstuvwxy'
	assert frames[1].fh.type_ == .headers
	assert frames[1].fh.flags & flag_end_stream != 0
	assert c.streams.len == 0
}

fn test_empty_open_body_then_trailers() {
	mut c := open_request_stream(0)
	mut out := []u8{}
	mut resp_block := []u8{}
	encode_status(mut resp_block, 200)
	c.write_response_headers(mut out, 1, resp_block, false)
	// an empty, still-open body writes nothing
	c.write_response_body(mut out, 1, []u8{}, false)
	assert frames_of(out).len == 1
	c.write_response_trailers(mut out, 1, trailers_block())
	frames := frames_of(out)
	assert frames.len == 2
	assert frames[1].fh.type_ == .headers
	assert frames[1].fh.flags & flag_end_stream != 0
	assert c.streams.len == 0
}

// post_request_block builds a POST header block whose :path and a custom
// header are literals, so their strings come out of the decoder's arena.
fn post_request_block(path string, tag string) []u8 {
	mut block := []u8{}
	encode_indexed(mut block, 3) // :method POST
	encode_indexed(mut block, 6) // :scheme http
	encode_literal_name_idx(mut block, 4, path) // :path
	encode_literal_name_idx(mut block, 1, 'x.test') // :authority
	encode_literal(mut block, 'x-tag', tag)
	return block
}

fn test_request_headers_survive_an_interleaved_block() {
	mut c := new_server_conn()
	handshake(mut c)
	mut input := []u8{}
	// stream 1: headers only, its body still to come
	b1 := post_request_block('/first/path', 'one')
	write_frame_header(mut input, .headers, flag_end_headers, 1, b1.len)
	input << b1
	// stream 3: a complete request whose literals overwrite the decoder arena
	b3 := post_request_block('/third', 'three-three')
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 3, b3.len)
	input << b3
	// stream 1's body ends it
	write_data_header(mut input, 1, 2, true)
	input << 'hi'.bytes()
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len
	assert !closing
	assert reqs.len == 2
	assert reqs[0].stream_id == 3
	assert reqs[0].headers == [hf(':method', 'POST'), hf(':scheme', 'http'), hf(':path', '/third'),
		hf(':authority', 'x.test'), hf('x-tag', 'three-three')]
	assert reqs[1].stream_id == 1
	assert reqs[1].headers == [hf(':method', 'POST'), hf(':scheme', 'http'),
		hf(':path', '/first/path'), hf(':authority', 'x.test'), hf('x-tag', 'one')]
	assert reqs[1].body.bytestr() == 'hi'
}

// A connection that is reset serves a new one from scratch (#269): its open
// streams are retired, the client's stream ids start over, the HPACK table
// is empty again and the windows are back to the defaults, while its buffers
// stay.
fn test_reset_starts_a_new_connection() ! {
	mut c := new_server_conn()
	handshake(mut c)
	// Stream 1 asks with an indexed literal (a dynamic-table entry) and is
	// left open with response data parked on a shrunk window.
	mut block := []u8{}
	encode_indexed(mut block, 2)
	encode_indexed(mut block, 6)
	encode_indexed(mut block, 4)
	block << u8(0x41) // :authority, literal with incremental indexing
	encode_str(mut block, 'x.test')
	mut input := []u8{}
	write_settings(mut input, [Setting{
		id:  setting_initial_window_size
		val: 4
	}])
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 1, block.len)
	input << block
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len && !closing
	assert reqs.len == 1
	assert c.dec.dynamic_size() > 0
	mut resp := []u8{}
	encode_status(mut resp, 200)
	c.write_response_headers(mut out, 1, resp, false)
	c.write_response_data(mut out, 1, 'more than four bytes'.bytes())
	assert c.streams.len == 1 // parked on flow control

	c.reset()
	assert c.streams.len == 0
	assert c.dec.dynamic_size() == 0
	assert c.last_stream == 0
	assert c.init_send_window == i64(default_window_size)
	// The new connection: the preface again, and stream 1 is new again.
	handshake(mut c)
	block2 := get_request_block()
	mut input2 := []u8{}
	write_frame_header(mut input2, .headers, flag_end_headers | flag_end_stream, 1, block2.len)
	input2 << block2
	out.clear()
	reqs.clear()
	consumed2, closing2 := c.consume(input2, mut out, mut reqs)
	assert consumed2 == input2.len && !closing2
	assert reqs.len == 1
	assert reqs[0].headers == get_request_fields()
	// A whole response fits the default window again.
	c.write_response_headers(mut out, 1, resp, false)
	c.write_response_data(mut out, 1, 'more than four bytes'.bytes())
	assert c.streams.len == 0
	// Index 62 named the old connection's entry: the table is empty now.
	mut stale := []u8{}
	encode_indexed(mut stale, 62)
	mut input3 := []u8{}
	write_frame_header(mut input3, .headers, flag_end_headers | flag_end_stream, 3, stale.len)
	input3 << stale
	out.clear()
	_, closing3 := c.consume(input3, mut out, mut reqs)
	assert closing3 // COMPRESSION_ERROR: GOAWAY
}

// A pooled connection costs nothing once warm: reset, handshake, a request
// with an indexed header and its response, many times over (#269).
fn test_reset_and_reuse_allocate_nothing() {
	$if gcboehm ? {
		mut c := new_server_conn()
		mut out := []u8{cap: 4096}
		mut reqs := []Http2Request{cap: 4}
		mut opening := []u8{}
		opening << preface_tail
		write_settings(mut opening, [])
		mut block := []u8{}
		encode_indexed(mut block, 2)
		encode_indexed(mut block, 6)
		encode_indexed(mut block, 4)
		block << u8(0x41)
		encode_str(mut block, 'x.test')
		write_frame_header(mut opening, .headers, flag_end_headers | flag_end_stream, 1,
			block.len)
		opening << block
		mut resp := []u8{}
		encode_status(mut resp, 200)
		body := 'pooled'.bytes()
		cycle := fn [opening, resp, body] (mut c ServerConn, mut out []u8, mut reqs []Http2Request) {
			c.reset()
			unsafe {
				out.len = 0
				reqs.len = 0
			}
			c.consume(opening, mut out, mut reqs)
			c.write_response_headers(mut out, 1, resp, false)
			c.write_response_data(mut out, 1, body)
		}
		cycle(mut c, mut out, mut reqs)
		rounds := 20_000
		before := gc_heap_usage().total_bytes
		for _ in 0 .. rounds {
			cycle(mut c, mut out, mut reqs)
		}
		grown := gc_heap_usage().total_bytes - before
		assert grown < 4096, 'reset + reuse allocated ${grown} bytes over ${rounds} connections'
		assert reqs.len == 1
	}
}

// reset leaves no scalar of the old connection behind: every one is dirtied
// here, whatever fields ServerConn has, and must come back as in a new one.
fn test_reset_restores_every_scalar_field() {
	mut c := new_server_conn()
	fresh := new_server_conn()
	mut dirtied := 0
	$for field in ServerConn.fields {
		$if field.typ is bool {
			c.$(field.name) = true
			dirtied++
		} $else $if field.typ is u32 {
			c.$(field.name) = 77
			dirtied++
		} $else $if field.typ is int {
			c.$(field.name) = 77
			dirtied++
		} $else $if field.typ is i64 {
			c.$(field.name) = 77
			dirtied++
		}
	}
	assert dirtied >= 14
	c.hdr_block << 'half a block'.bytes()
	c.reset()
	$for field in ServerConn.fields {
		$if field.typ is bool {
			assert c.$(field.name) == fresh.$(field.name), field.name
		} $else $if field.typ is u32 {
			assert c.$(field.name) == fresh.$(field.name), field.name
		} $else $if field.typ is int {
			assert c.$(field.name) == fresh.$(field.name), field.name
		} $else $if field.typ is i64 {
			assert c.$(field.name) == fresh.$(field.name), field.name
		}
	}
	assert c.hdr_block.len == 0
}

// A pooled connection does not keep the buffers a large message grew.
fn test_reset_drops_large_buffers() {
	mut c := new_server_conn()
	mut s := c.new_stream(1)
	s.body << []u8{len: 1 << 20}
	s.pending << []u8{len: 1 << 20}
	mut small := c.new_stream(3)
	small.body << []u8{len: 1000}
	c.dec.arena = []u8{cap: 1 << 20}
	c.reset()
	assert c.free_streams.len == 2
	for st in c.free_streams {
		assert st.body.cap <= kept_buffer_bytes && st.pending.cap <= kept_buffer_bytes
	}
	assert small.body.cap >= 1000 && small.body.len == 0
	assert c.dec.arena.cap <= kept_buffer_bytes
}

// A request reset in the burst that completed it is not served: its stream's
// state is already the next stream's, whose request it would be read as.
fn test_a_request_reset_in_the_same_burst_is_dropped() {
	mut c := new_server_conn()
	handshake(mut c)
	first := post_request_block('/first', 'a')
	third := post_request_block('/third', 'b')
	mut input := []u8{}
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 1, first.len)
	input << first
	write_rst_stream(mut input, 1, .cancel)
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 3, third.len)
	input << third
	mut out := []u8{}
	mut reqs := []Http2Request{}
	consumed, closing := c.consume(input, mut out, mut reqs)
	assert consumed == input.len && !closing
	assert reqs.len == 1
	assert reqs[0].stream_id == 3
	assert reqs[0].headers.any(it.name == ':path' && it.value == '/third')
}

// The last stream a GOAWAY names never rises afterwards (§6.8), and a stream
// whose header block is still arriving is an open one.
fn test_goaway_keeps_its_last_stream() {
	mut c := new_server_conn()
	handshake(mut c)
	block := get_request_block()
	mut half := []u8{}
	write_frame_header(mut half, .headers, flag_end_stream, 1, 1)
	half << block[0]
	mut out := []u8{}
	mut reqs := []Http2Request{}
	c.consume(half, mut out, mut reqs)
	assert c.open_streams() == 1
	c.goaway(mut out, .no_error)
	assert c.going_away() && !c.refuses(1) && c.refuses(3)
	mut rest := []u8{}
	write_frame_header(mut rest, .continuation, flag_end_headers, 1, block.len - 1)
	rest << block[1..]
	write_frame_header(mut rest, .headers, flag_end_headers | flag_end_stream, 3, block.len)
	rest << block
	write_frame_header(mut rest, .ping, 0, 0, 1) // a PING is 8 bytes: fatal
	rest << u8(0)
	out.clear()
	_, closing := c.consume(rest, mut out, mut reqs)
	assert closing
	assert reqs.len == 1 && c.open_streams() == 1 // the stream 3 was refused
	frames := frames_of(out)
	assert frames[0].fh.type_ == .rst_stream && frames[0].fh.stream_id == 3
	last := frames.last()
	assert last.fh.type_ == .goaway
	assert last.payload[..4] == [u8(0), 0, 0, 1]
}

// A malformed request is reset at once, and its client may never end it: it
// does not keep a connection that is going away open.
fn test_a_malformed_stream_is_not_an_open_one() {
	mut c := new_server_conn()
	handshake(mut c)
	mut block := []u8{}
	encode_indexed(mut block, 2) // :method alone
	mut input := []u8{}
	write_frame_header(mut input, .headers, flag_end_headers, 1, block.len)
	input << block
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert !closing && reqs.len == 0
	assert frames_of(out).last().fh.type_ == .rst_stream
	assert c.open_streams() == 0
}

// response_headers_split answers stream 1 with a block of block_len bytes to a
// client whose SETTINGS_MAX_FRAME_SIZE is max_frame, and checks the split: the
// frames the block takes, in order and whole.
fn response_headers_split(max_frame int, block_len int, end_stream bool) []FrameHeader {
	mut c := open_request_stream(0)
	mut settings := []u8{}
	write_settings(mut settings, [
		Setting{
			id:  setting_max_frame_size
			val: u32(max_frame)
		},
	])
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(settings, mut out, mut reqs)
	assert !closing
	out.clear()
	block := []u8{len: block_len, init: u8(index % 251)}
	c.write_response_headers(mut out, 1, block, end_stream)
	assert c.streams.len == if end_stream { 0 } else { 1 }
	mut sent := []u8{}
	mut heads := []FrameHeader{}
	for f in frames_of(out) {
		assert f.fh.stream_id == 1
		assert f.payload.len <= max_frame
		sent << f.payload
		heads << f.fh
	}
	assert sent == block
	return heads
}

// A header block larger than the client's max frame size goes out as HEADERS
// and CONTINUATIONs (RFC 9113 §4.3, §6.10): only the last carries END_HEADERS,
// and END_STREAM is on the HEADERS however many follow.
fn test_response_headers_split_at_the_peers_max_frame() {
	for max_frame in [default_max_frame_size, 20_000] {
		for end_stream in [false, true] {
			for block_len, frames in {
				max_frame - 1:     1
				max_frame:         1
				max_frame + 1:     2
				2 * max_frame:     2
				2 * max_frame + 1: 3
				4 * max_frame:     4
				4 * max_frame + 7: 5
			} {
				heads := response_headers_split(max_frame, block_len, end_stream)
				assert heads.len == frames, '${block_len} bytes, frames of ${max_frame}'
				for i, h in heads {
					assert h.type_ == if i == 0 { FrameType.headers } else { .continuation }
					assert (h.flags & flag_end_headers != 0) == (i == heads.len - 1)
					assert (h.flags & flag_end_stream != 0) == (i == 0 && end_stream)
				}
			}
		}
	}
}

// Trailers that waited for the body are split the same way, right behind it.
fn test_large_trailers_split_after_parked_data() {
	mut c := open_request_stream(10)
	mut out := []u8{}
	block := []u8{len: 2 * default_max_frame_size + 1, init: u8(index % 251)}
	c.write_response_body(mut out, 1, 'abcdefghijklmno'.bytes(), false)
	c.write_response_trailers(mut out, 1, block)
	out.clear()
	mut wu := []u8{}
	write_window_update(mut wu, 1, 5)
	mut reqs := []Http2Request{}
	c.consume(wu, mut out, mut reqs)
	frames := frames_of(out)
	assert frames.map(it.fh.type_) == [FrameType.data, .headers, .continuation, .continuation]
	assert frames.map(it.fh.flags) == [u8(0), flag_end_stream, 0, flag_end_headers]
	mut sent := []u8{}
	for f in frames[1..] {
		sent << f.payload
	}
	assert sent == block
	assert c.streams.len == 0
}

// open_more_streams sends n more GETs, on the streams after `after`.
fn open_more_streams(mut c ServerConn, after u32, n int) {
	block := get_request_block()
	mut input := []u8{}
	for i in 0 .. n {
		write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream,
			after + 2 * u32(i + 1), block.len)
		input << block
	}
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert !closing
	assert reqs.len == n
}

// parked_bytes is what the streams of a connection hold for a window.
fn (c &ServerConn) parked_bytes() int {
	mut n := 0
	for i in 0 .. stream_slots {
		if c.streams.ids[i] != 0 {
			n += c.streams.vals[i].pending.len
		}
	}
	assert n == c.parked
	return n
}

// A client that never opens a window has at most max_parked_bytes kept for
// it beside one response, however many it asks for: the stream that would pass
// that is reset, and the others still get their whole body.
fn test_parked_data_is_capped_per_connection() {
	mib := 1024 * 1024
	mut c := open_request_stream(1)
	open_more_streams(mut c, 1, 10)
	body := []u8{len: mib + 1, init: u8(index % 251)}
	mut out := []u8{}
	// 1 byte sent and 1 MiB parked on each of the first nine: one, and exactly
	// the cap beside it.
	for i in 0 .. 9 {
		c.write_response_data(mut out, u32(1 + 2 * i), body)
	}
	assert c.parked_bytes() == max_parked_bytes + mib
	assert frames_of(out).all(it.fh.type_ == .data && it.payload.len == 1)
	// The tenth is reset, before any of its body goes out.
	out.clear()
	sent_window := c.conn_send_window
	c.write_response_data(mut out, 19, body)
	mut frames := frames_of(out)
	assert frames.len == 1
	assert frames[0].fh.type_ == .rst_stream
	assert frames[0].fh.stream_id == 19
	assert read_u32(frames[0].payload, 0) == u32(ErrorCode.enhance_your_calm)
	assert c.conn_send_window == sent_window
	assert !c.streams.has(19)
	assert c.parked_bytes() == max_parked_bytes + mib
	// One that fits the window parks nothing: it is served.
	out.clear()
	c.write_response_data(mut out, 21, [u8(7)])
	frames = frames_of(out)
	assert frames.len == 1
	assert frames[0].fh.type_ == .data
	assert frames[0].fh.flags & flag_end_stream != 0
	// The client opens stream 3's window: all of it comes, and its room is
	// another response's.
	out.clear()
	mut wu := []u8{}
	write_window_update(mut wu, 0, 1 << 21)
	write_window_update(mut wu, 3, 1 << 20)
	mut reqs := []Http2Request{}
	_, closing := c.consume(wu, mut out, mut reqs)
	assert !closing
	mut got := [body[0]]
	for f in frames_of(out) {
		assert f.fh.stream_id == 3
		got << f.payload
	}
	assert got == body
	assert c.parked_bytes() == max_parked_bytes
	open_more_streams(mut c, 21, 1)
	out.clear()
	c.write_response_data(mut out, 23, body)
	assert frames_of(out).len == 1
	assert c.parked_bytes() == max_parked_bytes + mib
	// A stream the client gives up on frees its room too.
	mut rst := []u8{}
	write_rst_stream(mut rst, 5, .cancel)
	c.consume(rst, mut out, mut reqs)
	assert c.parked_bytes() == max_parked_bytes
}

// A window that a smaller SETTINGS made negative (§6.9.2) sends nothing, and
// all of the body counts as parked.
fn test_a_negative_window_parks_the_whole_body() {
	mut c := open_request_stream(100)
	mut out := []u8{}
	c.write_response_body(mut out, 1, []u8{len: 60}, false)
	mut settings := []u8{}
	write_settings(mut settings, [
		Setting{
			id:  setting_initial_window_size
			val: 10
		},
	])
	mut reqs := []Http2Request{}
	c.consume(settings, mut out, mut reqs)
	out.clear()
	c.write_response_data(mut out, 1, []u8{len: 25})
	assert out.len == 0
	assert c.parked_bytes() == 25
	// 50 bytes over: the window opens past zero before anything goes out.
	mut wu := []u8{}
	write_window_update(mut wu, 1, 50)
	c.consume(wu, mut out, mut reqs)
	assert out.len == 0
	wu.clear()
	write_window_update(mut wu, 1, 25)
	c.consume(wu, mut out, mut reqs)
	frames := frames_of(out)
	assert frames.len == 1
	assert frames[0].payload.len == 25
	assert frames[0].fh.flags & flag_end_stream != 0
}

// One response is kept whole whatever its size: a client with small windows
// that opens them as it reads gets all of it.
fn test_one_large_response_reaches_a_client_with_small_windows() {
	mut c := open_request_stream(0)
	body := []u8{len: max_parked_bytes + 300_000, init: u8(index % 251)}
	mut out := []u8{}
	mut reqs := []Http2Request{}
	c.write_response_data(mut out, 1, body)
	mut got := []u8{cap: body.len}
	for got.len < body.len {
		mut n := 0
		for f in frames_of(out) {
			assert f.fh.type_ == .data
			got << f.payload
			n += f.payload.len
		}
		assert n > 0
		out.clear()
		mut wu := []u8{}
		write_window_update(mut wu, 0, u32(n))
		write_window_update(mut wu, 1, u32(n))
		c.consume(wu, mut out, mut reqs)
	}
	assert got == body
	assert c.streams.len == 0
}

// A download above the cap does not take the others down: what waits beside it
// is counted without it, whichever was asked for first. A body written in
// pieces is one response too, however much of it waits.
fn test_a_large_response_leaves_room_for_the_others() {
	large := []u8{len: max_parked_bytes + 1024 * 1024}
	small := []u8{len: 1000}
	mut out := []u8{}
	mut c := open_request_stream(0)
	c.conn_send_window = 0
	open_more_streams(mut c, 1, 4)
	c.write_response_data(mut out, 1, large)
	c.write_response_data(mut out, 3, small)
	assert out.len == 0
	assert c.parked_bytes() == large.len + small.len
	// A second large one passes the cap. So does the piece that makes an open
	// body the second largest.
	c.write_response_data(mut out, 5, large)
	assert out.len == frame_header_len + 4 && !c.streams.has(5)
	out.clear()
	c.write_response_body(mut out, 7, large[..max_parked_bytes / 2], false)
	assert out.len == 0
	c.write_response_body(mut out, 7, large[..max_parked_bytes / 2], false)
	assert out.len == frame_header_len + 4 && !c.streams.has(7)
	assert c.parked_bytes() == large.len + small.len
	// The small one first.
	out.clear()
	c = open_request_stream(0)
	c.conn_send_window = 0
	open_more_streams(mut c, 1, 1)
	c.write_response_data(mut out, 1, small)
	c.write_response_data(mut out, 3, large)
	assert out.len == 0
	// Alone, in two pieces.
	c = open_request_stream(0)
	c.conn_send_window = 0
	c.write_response_body(mut out, 1, large, false)
	c.write_response_body(mut out, 1, large, true)
	assert out.len == 0
	assert c.parked_bytes() == 2 * large.len
}

// Open bodies that were sent whole hold nothing: they leave the room to the
// others while their trailers are still to come.
fn test_an_open_body_sent_whole_holds_nothing() {
	mut c := open_request_stream(0)
	c.conn_send_window = 0
	open_more_streams(mut c, 1, 2)
	body := []u8{len: 5 * 1024 * 1024}
	mut out := []u8{}
	mut reqs := []Http2Request{}
	for id in [u32(1), 3] {
		c.write_response_body(mut out, id, body, false)
		mut wu := []u8{}
		write_window_update(mut wu, 0, u32(body.len))
		write_window_update(mut wu, id, u32(body.len))
		c.consume(wu, mut out, mut reqs)
	}
	assert c.parked_bytes() == 0
	assert c.held_bytes() <= 2 * kept_buffer_bytes
	out.clear()
	c.write_response_data(mut out, 5, body)
	assert out.len == 0 && c.streams.has(5)
	assert c.parked_bytes() == body.len
}

// held_bytes is what the pending buffers of a connection take, those of the
// retired streams included.
fn (c &ServerConn) held_bytes() int {
	mut n := 0
	for i in 0 .. stream_slots {
		if c.streams.ids[i] != 0 {
			n += c.streams.vals[i].pending.cap
		}
	}
	for s in c.free_streams {
		n += s.pending.cap
	}
	return n
}

// The cap is on the memory, not only on the bytes that wait: a client that
// gives a response up, or takes all but the end of it, frees its room.
fn test_parked_buffers_are_given_back() {
	streams := 16
	body := []u8{len: 4 * 1024 * 1024}
	mut out := []u8{}
	mut reqs := []Http2Request{}
	mut c := open_request_stream(1)
	open_more_streams(mut c, 1, streams - 1)
	for i in 0 .. streams {
		id := u32(1 + 2 * i)
		out.clear()
		c.write_response_data(mut out, id, body)
		assert c.streams.has(id)
		mut rst := []u8{}
		write_rst_stream(mut rst, id, .cancel)
		c.consume(rst, mut out, mut reqs)
	}
	assert c.held_bytes() <= streams * kept_buffer_bytes
	c = open_request_stream(1)
	open_more_streams(mut c, 1, streams - 1)
	for i in 0 .. streams {
		id := u32(1 + 2 * i)
		out.clear()
		c.write_response_data(mut out, id, body)
		assert c.streams.has(id)
		mut wu := []u8{}
		write_window_update(mut wu, 0, u32(body.len))
		write_window_update(mut wu, id, u32(body.len - 2))
		c.consume(wu, mut out, mut reqs)
	}
	assert c.streams.len == streams
	assert c.held_bytes() <= streams * kept_buffer_bytes
}

// An open body written in pieces to a client that is always a little behind
// keeps what is unsent, not everything it ever parked.
fn test_an_open_body_keeps_only_what_is_unsent() {
	mut c := open_request_stream(300)
	mut out := []u8{}
	mut reqs := []Http2Request{}
	mut sent := []u8{}
	mut got := []u8{}
	mut largest := 0
	for i in 0 .. 2000 {
		piece := []u8{len: 1000, init: u8((i * 7 + index) % 251)}
		sent << piece
		out.clear()
		c.write_response_body(mut out, 1, piece, false)
		mut wu := []u8{}
		write_window_update(mut wu, 0, 1000)
		// 300 bytes of the first piece fit, and it waits for nothing more:
		// from then on the client stays 700 bytes behind.
		if i > 0 {
			write_window_update(mut wu, 1, 1000)
		}
		c.consume(wu, mut out, mut reqs)
		for f in frames_of(out) {
			got << f.payload
		}
		s := c.streams.get(1) or { panic('stream 1 is gone') }
		if s.pending.len > largest {
			largest = s.pending.len
		}
	}
	assert c.parked_bytes() == 700
	assert largest <= 4000, 'pending grew to ${largest} bytes'
	// An empty last piece ends the body behind what is parked, not ahead.
	out.clear()
	c.write_response_data(mut out, 1, []u8{})
	assert out.len == 0
	mut wu := []u8{}
	write_window_update(mut wu, 0, 1000)
	write_window_update(mut wu, 1, 1000)
	c.consume(wu, mut out, mut reqs)
	frames := frames_of(out)
	assert frames.len == 1
	assert frames[0].fh.flags & flag_end_stream != 0
	got << frames[0].payload
	assert got == sent
	assert c.streams.len == 0
}

// The bound on the request bodies of one connection (vanilla#436): above
// max_held_bytes a stream does not get its window back, but the one with the
// most of its body here does, so an upload always ends. The client below
// keeps the windows as a real one does and sends whatever they let it: when it
// can send nothing and has something left, the server has stalled it.

struct UploadStream {
	id   u32
	size int
mut:
	sent   int
	window int = default_window_size
	ended  bool // its END_STREAM went out, or it was reset
}

struct Uploader {
mut:
	conn    &ServerConn
	streams []UploadStream
	window  int = default_window_size
	reqs    []Http2Request
	out     []u8
	peak    i64 // of what the connection held
	refused int
}

fn upload_byte(id u32, at int) u8 {
	return u8((int(id) * 31 + at) % 251)
}

// upload_wait is the limit_body_wait of an Uploader's connection, in ms: long,
// for a test makes the time pass.
const upload_wait = 1_000_000

// pass makes `ms` go by for the requests that are arriving.
fn (mut c ServerConn) pass(ms int) {
	for i in 0 .. stream_slots {
		if c.streams.ids[i] != 0 {
			mut s := c.streams.vals[i]
			s.body_at -= u64(ms) * 1_000_000
		}
	}
}

// end_stalled takes in the streams that the server ended for their pause, and
// returns their ids.
fn (mut u Uploader) end_stalled() []u32 {
	next := u.conn.end_stalled(mut u.out)
	assert next >= 0 && next <= upload_wait
	assert (next > 0) == u.conn.awaits_body
	mut ended := []u32{}
	for f in frames_of(u.out) {
		if f.fh.type_ == .rst_stream {
			assert read_u32(f.payload, 0) == u32(ErrorCode.cancel)
			ended << f.fh.stream_id
			u.streams[int(f.fh.stream_id - 1) / 2].ended = true
		}
	}
	u.read_windows()
	return ended
}

// new_uploader opens a stream for each size, in one burst.
fn new_uploader(sizes []int) &Uploader {
	mut u := &Uploader{
		conn: new_server_conn()
	}
	u.conn.limit_body_wait(upload_wait)
	mut input := []u8{}
	input << preface_tail
	write_settings(mut input, [])
	block := post_request_block('/up', 'x')
	for i, size in sizes {
		id := u32(1 + 2 * i)
		write_frame_header(mut input, .headers, flag_end_headers, id, block.len)
		input << block
		u.streams << UploadStream{
			id:   id
			size: size
		}
	}
	u.feed(input)
	return u
}

// feed gives the server bytes, and takes in the windows it opens.
fn (mut u Uploader) feed(input []u8) {
	consumed, closing := u.conn.consume(input, mut u.out, mut u.reqs)
	assert consumed == input.len
	assert !closing
	if u.conn.body_held > u.peak {
		u.peak = u.conn.body_held
	}
	u.read_windows()
}

fn (mut u Uploader) read_windows() {
	for f in frames_of(u.out) {
		if f.fh.type_ == .rst_stream {
			u.refused++
		}
		if f.fh.type_ != .window_update {
			continue
		}
		n := int(read_u32(f.payload, 0))
		if f.fh.stream_id == 0 {
			u.window += n
			assert u.window <= default_window_size
			continue
		}
		mut s := &u.streams[int(f.fh.stream_id - 1) / 2]
		assert !s.ended, 'WINDOW_UPDATE on stream ${s.id}, which had ended'
		s.window += n
		assert s.window <= default_window_size
	}
	u.out.clear()
	// What the server does not count, it gave back; what it kept, it owes.
	for s in u.streams {
		if st := u.conn.streams.get(s.id) {
			assert s.ended || int(st.recv_window) == s.window
		}
	}
}

// send sends up to one frame on a stream, `keep` bytes short of its end, and
// reports whether it could.
fn (mut u Uploader) send(i int, keep int) bool {
	mut s := &u.streams[i]
	mut n := s.size - keep - s.sent
	for limit in [default_max_frame_size, s.window, u.window] {
		if n > limit {
			n = limit
		}
	}
	if s.ended || n <= 0 {
		return false
	}
	mut input := []u8{cap: n + frame_header_len}
	last := s.sent + n == s.size
	write_data_header(mut input, s.id, n, last)
	for at in s.sent .. s.sent + n {
		input << upload_byte(s.id, at)
	}
	s.sent += n
	s.window -= n
	u.window -= n
	s.ended = last
	u.feed(input)
	return true
}

// send_all goes round the streams until none can send.
fn (mut u Uploader) send_all(keep int) {
	for {
		mut moved := false
		for i in 0 .. u.streams.len {
			if u.send(i, keep) {
				moved = true
			}
		}
		if !moved {
			break
		}
	}
}

fn (mut u Uploader) reset_stream(i int) {
	mut input := []u8{}
	write_rst_stream(mut input, u.streams[i].id, .cancel)
	u.streams[i].ended = true
	u.feed(input)
}

// answer checks the bodies of the requests that completed, and answers them.
fn (mut u Uploader) answer() int {
	n := u.reqs.len
	for req in u.reqs {
		s := u.streams[int(req.stream_id - 1) / 2]
		assert req.body.len == s.size
		for at := 0; at < s.size; at += 97 {
			assert req.body[at] == upload_byte(s.id, at), 'stream ${s.id}: byte ${at}'
		}
		u.conn.write_response_data(mut u.out, req.stream_id, [u8(1)])
	}
	u.reqs.clear()
	u.read_windows()
	return n
}

fn (u &Uploader) waiting() int {
	mut n := 0
	for s in u.streams {
		if !s.ended {
			n++
		}
	}
	return n
}

// body_bytes is the sum body_held stands for.
fn (c &ServerConn) body_bytes() i64 {
	mut n := i64(0)
	for i in 0 .. stream_slots {
		if c.streams.ids[i] != 0 {
			n += c.streams.vals[i].body.len
		}
	}
	return n
}

// body_buffers is the sum body_memory stands for.
fn (c &ServerConn) body_buffers() i64 {
	mut n := i64(0)
	for i in 0 .. stream_slots {
		if c.streams.ids[i] != 0 {
			n += c.streams.vals[i].body.cap
		}
	}
	for s in c.free_streams {
		n += s.body.cap
	}
	return n
}

// As many uploads as there are streams, 38 MiB together. While none ends (the
// client keeps the last byte of each back) the server holds the bound, what is
// left of each window, and one whole body. Then all of them end, each with its
// own body.
fn test_uploads_above_the_bound_all_end() {
	size := 300_000
	mut u := new_uploader([]int{len: max_concurrent_streams, init: size})
	u.send_all(1)
	assert u.reqs.len == 0
	for i in 0 .. stream_slots {
		if u.conn.streams.ids[i] != 0 {
			// Its buffer frees the blocks it outgrows, from its first body on.
			assert u.conn.streams.vals[i].body.flags.has(.noslices)
		}
	}
	assert u.conn.above_bound
	assert u.peak > max_held_bytes
	assert u.peak <= max_held_bytes + i64(max_concurrent_streams) * default_window_size + size
	mut served := 0
	for u.waiting() > 0 {
		before := served
		u.send_all(0)
		served += u.answer()
		assert served > before, '${u.waiting()} uploads wait for a window nobody opens'
	}
	assert served == max_concurrent_streams
	assert u.refused == 0
	assert u.conn.body_held == 0 && !u.conn.above_bound
	assert u.conn.streams.len == 0
	assert u.conn.body_memory <= max_held_bytes + i64(max_concurrent_streams) * kept_buffer_bytes
}

// The same uploads, answered as each ends.
fn test_uploads_answered_at_once_all_end() {
	mut u := new_uploader([]int{len: max_concurrent_streams, init: 100_000 + index * 1000})
	mut served := 0
	for u.waiting() > 0 {
		mut moved := false
		for i in 0 .. u.streams.len {
			if u.send(i, 0) {
				moved = true
				served += u.answer()
			}
		}
		assert moved, '${u.waiting()} uploads wait for a window nobody opens'
	}
	assert served == max_concurrent_streams && u.refused == 0
	assert u.conn.body_held == 0 && !u.conn.above_bound
}

// stalled returns a connection above the bound: the first stream has `most`
// bytes, and the others have used up a window that was not given back.
fn stalled(most int) &Uploader {
	mut sizes := []int{len: 64, init: 1 << 20}
	sizes[0] = most + 1
	mut u := new_uploader(sizes)
	for u.streams[0].sent < most {
		assert u.send(0, 1)
	}
	for i in 1 .. u.streams.len {
		for u.send(i, 1) {
		}
	}
	assert u.conn.above_bound
	assert u.conn.goes_on == 1
	mut empty := 0
	for s in u.streams {
		if s.window == 0 {
			empty++
		}
	}
	assert empty > 30
	return u
}

// An upload that pauses with the turn (#447) is reset when its time is up, and
// the others, whose time did not run meanwhile, all end.
fn test_a_paused_upload_gives_its_turn_up() {
	mut u := stalled(6 * 1024 * 1024)
	u.conn.pass(upload_wait - 1000)
	assert u.end_stalled() == []
	u.conn.pass(1000)
	assert u.end_stalled() == [u32(1)]
	assert u.conn.goes_on != 1
	// What was on its way when the client read the reset is dropped, and is no
	// error.
	mut late := []u8{}
	write_data_header(mut late, 1, 1, true)
	late << `x`
	u.window--
	u.feed(late)
	assert !u.conn.streams.has(1)
	for u.waiting() > 0 {
		u.send_all(0)
		assert u.answer() > 0
	}
	assert u.refused == 1
	assert u.end_stalled() == [] && u.conn.body_wait_ms() == 0

	// Still above the bound without it: the turn is the next one's, whose time
	// starts then.
	u = new_uploader([]int{len: 100, init: 200_000})
	u.send_all(1)
	first := u.conn.goes_on
	assert first > 0
	u.conn.pass(upload_wait)
	assert u.end_stalled() == [first]
	second := u.conn.goes_on
	assert second !in [u32(0), first] && u.conn.above_bound
	assert u.end_stalled() == []
	for u.waiting() > 0 {
		u.send_all(0)
		assert u.answer() > 0
	}
	assert u.refused == 1
}

// The time runs from the last byte of the body, or from the header block. Above
// max_held_bytes a few bytes are not enough for the stream that the others wait
// for.
fn test_the_time_of_an_upload() {
	mut u := new_uploader([100_000, 100_000, 0x100000])
	assert u.conn.body_wait_ms() == upload_wait
	u.conn.pass(upload_wait - 1000)
	assert u.send(0, 0)
	u.conn.pass(1000)
	assert u.end_stalled() == [u32(3), 5], 'or the one that went on was ended'
	u.conn.pass(upload_wait - 1000)
	mut one := []u8{}
	write_data_header(mut one, 1, 1, false)
	one << upload_byte(1, u.streams[0].sent)
	u.streams[0].sent++
	u.streams[0].window--
	u.window--
	u.feed(one)
	u.conn.pass(1000)
	assert u.end_stalled() == []

	u = new_uploader([6 * 1024 * 1024, 4 * 1024 * 1024])
	for u.streams[0].sent < 5 * 1024 * 1024 {
		assert u.send(0, 0)
	}
	for !u.conn.above_bound {
		assert u.send(1, 0)
	}
	assert u.conn.goes_on == 1
	for _ in 0 .. 5 { // a frame each time does
		u.conn.pass(upload_wait - 1000)
		assert u.send(0, 0)
		assert u.end_stalled() == []
	}
	for i in 0 .. 4 {
		u.conn.pass(upload_wait / 4)
		assert u.end_stalled() == if i < 3 { []u32{} } else { [u32(1)] }
		if i < 3 {
			mut byte_ := []u8{}
			write_data_header(mut byte_, 1, 1, false)
			byte_ << `x`
			u.streams[0].sent++
			u.streams[0].window--
			u.window--
			u.feed(byte_)
		}
	}
}

// A stream that was reset stays in the table, so that what its client still
// sends of it, however late, is dropped. It leaves when a new stream needs its
// place, the oldest first: or the pauses of a long connection would use up every
// stream it may have.
fn test_ended_uploads_make_room() {
	mut u := new_uploader([]int{len: max_concurrent_streams, init: 10})
	assert u.send(2, 0)
	u.conn.pass(upload_wait)
	assert u.end_stalled().len == max_concurrent_streams - 1 // all but 5, complete
	assert u.conn.open_streams() == 1 && u.conn.body_wait_ms() == 0
	u.conn.pass(10 * upload_wait)
	assert u.end_stalled() == []
	mut late := []u8{}
	write_data_header(mut late, 1, 1, false)
	late << `x`
	u.window--
	u.feed(late) // fails on a GOAWAY
	id := u32(2 * max_concurrent_streams + 1)
	block := get_request_block()
	for i in 0 .. max_concurrent_streams {
		mut input := []u8{}
		write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, id + 2 * u32(i),
			block.len)
		input << block
		mut out := []u8{}
		mut reqs := []Http2Request{}
		_, closing := u.conn.consume(input, mut out, mut reqs)
		assert !closing
		if i < max_concurrent_streams - 1 {
			assert reqs.len == 1 && out.len == 0, 'stream ${id + 2 * u32(i)}'
			assert u.conn.is_open(5)
			assert !u.conn.is_open(if i < 2 { u32(1 + 2 * i) } else { u32(3 + 2 * i) })
		} else {
			// The other 127 and 5 wait for their answers.
			assert reqs.len == 0
			assert read_u32(frames_of(out)[0].payload, 0) == u32(ErrorCode.refused_stream)
		}
	}
	// Without a limit nothing is ended, and nobody has to ask.
	mut c := new_server_conn()
	mut out := []u8{}
	mut reqs := []Http2Request{}
	mut open := []u8{}
	open << preface_tail
	write_settings(mut open, [])
	write_frame_header(mut open, .headers, flag_end_headers, 1, block.len)
	open << block
	c.consume(open, mut out, mut reqs)
	assert c.streams.len == 1 && c.body_wait_ms() == 0
	assert c.end_stalled(mut out) == 0 && c.streams.len == 1
}

// An answer may give an upload its window back long after the last consume: its
// time starts then, not at that consume.
fn test_the_time_starts_when_the_window_comes_back() {
	mut u := stalled(6 * 1024 * 1024)
	assert u.send(0, 0) // complete, and still held
	assert u.conn.above_bound
	u.conn.clock -= u64(upload_wait) * 1_000_000 // the consume was that long ago
	u.conn.pass(upload_wait)
	u.answer()
	assert !u.conn.above_bound
	assert u.end_stalled() == []
}

// The windows come back when room does, whichever way: the upload that had the
// most ends and is answered, is reset by its client, by the application, or by
// the server, for trailers that are not allowed.
fn test_kept_windows_come_back() {
	most := 6 * 1024 * 1024
	for how in ['answered', 'reset', 'aborted', 'trailers'] {
		mut u := stalled(most)
		held := u.conn.body_held
		match how {
			'answered' {
				assert u.send(0, 0)
				assert u.reqs.len == 1
				// Complete and not answered: it is still held.
				assert u.conn.body_held > max_held_bytes && u.conn.above_bound
				u.answer()
			}
			'reset' {
				u.reset_stream(0)
			}
			'aborted' {
				u.streams[0].ended = true
				u.conn.abort_stream(mut u.out, 1, .cancel)
				u.read_windows()
			}
			else {
				// Trailers that are not allowed: the request is malformed.
				mut block := []u8{}
				encode_literal(mut block, ':path', '/')
				mut input := []u8{}
				write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 1,
					block.len)
				input << block
				u.streams[0].ended = true
				u.feed(input)
				assert u.refused == 1
			}
		}

		assert u.conn.body_held <= held - most, how
		assert !u.conn.above_bound, how
		for i in 1 .. u.streams.len {
			assert u.streams[i].window == default_window_size, '${how}: stream ${u.streams[i].id}'
		}
	}
}

// When the upload that goes on ends without making enough room, by its last
// DATA or by trailers, the next one gets its window, and only that one.
fn test_the_next_upload_goes_on() {
	for how in ['data', 'trailers'] {
		mut u := stalled(max_body_bytes - 1)
		if how == 'data' {
			assert u.send(0, 0)
		} else {
			mut block := []u8{}
			encode_literal(mut block, 'x-sum', '1')
			mut input := []u8{}
			write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 1,
				block.len)
			input << block
			u.streams[0].ended = true
			u.feed(input)
		}
		assert u.reqs.len == 1 // and nobody answers it
		assert u.conn.above_bound
		next := u.conn.goes_on
		assert next > 1
		for s in u.streams[1..] {
			assert s.window == if s.id == next { default_window_size } else { 0 }, '${how}: stream ${s.id}'
		}
	}
}

// The upload whose reset makes room is one that waited itself: nothing is
// sent on it any more (read_windows checks).
fn test_no_window_for_a_stream_that_ended() {
	mut u := stalled(6 * 1024 * 1024)
	for i := u.streams.len - 1; u.conn.above_bound; i-- {
		assert u.streams[i].window == 0
		u.reset_stream(i)
	}
	assert u.conn.body_held <= max_held_bytes
}

// Complete requests nobody has answered hold their bodies too: above the bound
// not even the largest upload goes on, until one of them is answered.
fn test_unanswered_requests_hold_the_uploads_back() {
	mut sizes := []int{len: 12, init: 1 << 20}
	mut u := new_uploader(sizes)
	for i in 0 .. 9 {
		for u.send(i, 0) {
		}
	}
	assert u.reqs.len == 9
	u.send_all(0)
	assert u.conn.goes_on == 0
	assert u.reqs.len == 9
	assert u.conn.body_held <= max_held_bytes + (1 << 20) + 3 * default_window_size
	// One answer brings the complete ones to the bound, though the client has
	// not opened a window for it: one upload goes on.
	first := u.reqs[0]
	u.reqs.delete(0)
	u.conn.conn_send_window = 0
	u.conn.write_response_data(mut u.out, first.stream_id, [u8(1)])
	u.conn.conn_send_window = default_window_size
	u.read_windows()
	next := u.conn.goes_on
	assert next != 0
	assert u.streams[int(next - 1) / 2].window == default_window_size
	mut served := 1
	for u.waiting() > 0 {
		u.send_all(0)
		n := u.answer()
		assert n > 0
		served += n
	}
	assert served == sizes.len
}

// An answer that waits for the client's window does not hold its request.
fn test_a_parked_response_does_not_hold_the_request() {
	mut u := new_uploader([1000, 1000, 1000])
	u.conn.conn_send_window = 0
	u.send_all(0)
	assert u.conn.body_held == 3000
	u.conn.write_response_data(mut u.out, 1, u.reqs[0].body)
	assert u.conn.body_held == 2000
	u.conn.write_response_body(mut u.out, 3, [u8(1)], false)
	assert u.conn.body_held == 2000
	u.conn.write_response_body(mut u.out, 3, []u8{}, true)
	assert u.conn.body_held == 1000
	u.conn.write_response_body(mut u.out, 5, [u8(1)], false)
	u.conn.write_response_trailers(mut u.out, 5, trailers_block())
	assert u.conn.body_held == 0
	assert u.out.len == 0
	// The parked answer is a copy: the request's own body, as it was sent.
	mut wu := []u8{}
	write_window_update(mut wu, 0, 1000)
	u.conn.consume(wu, mut u.out, mut u.reqs)
	mut got := []u8{}
	for f in frames_of(u.out) {
		if f.fh.stream_id == 1 {
			got << f.payload
		}
	}
	assert got.len > 0 && got == []u8{len: got.len, init: upload_byte(1, index)}
}

// Above the bound a stream that is open but sends nothing, the first one here,
// holds nobody up.
fn test_an_idle_stream_holds_nobody_up() {
	mut u := new_uploader([]int{len: 64, init: 300_000})
	mut served := 0
	mut above := false
	for u.waiting() > 1 {
		mut moved := false
		for i in 1 .. u.streams.len {
			if u.send(i, 0) {
				moved = true
				above = above || u.conn.above_bound
				served += u.answer()
			}
		}
		assert moved, '${u.waiting()} uploads wait for a window nobody opens'
	}
	assert above
	assert served == 63
}

// Above the bound the upload with the most of its body here goes on, not the
// oldest, and it stays the one though another passes it with what was left of
// its window: or each stream in turn could grow to the largest body.
fn test_one_upload_goes_on_until_it_ends() {
	mut u := new_uploader([6 * 1024 * 1024, 6 * 1024 * 1024, 1 << 20])
	for _ in 0 .. 255 {
		assert u.send(0, 0)
	}
	for _ in 0 .. 256 {
		assert u.send(1, 0)
	}
	assert u.send(2, 0) && !u.conn.above_bound
	assert u.send(2, 0) && u.conn.above_bound
	assert u.conn.goes_on == 3
	for u.send(0, 0) {
	}
	assert u.streams[0].sent > u.streams[1].sent
	assert u.streams[0].window == 0
	assert u.conn.goes_on == 3
	assert u.send(1, 0)
	assert u.streams[1].window == default_window_size
	assert u.streams[0].window == 0
}

// A handler may slice the body it was given: the buffer is still the stream's,
// and still counted.
fn test_a_sliced_body_keeps_its_buffer() {
	mut u := new_uploader([1000])
	u.send_all(0)
	kept := u.conn.body_memory
	assert kept >= 1000
	u.conn.write_response_data(mut u.out, 1, u.reqs[0].body[..10])
	assert u.conn.body_memory == kept
	assert u.conn.body_buffers() == kept
	u.conn.reset()
	assert u.conn.body_memory == kept
	assert u.conn.body_buffers() == kept
}

// A body of max_body_bytes alone goes through at full speed, beside two open
// streams that hold nothing.
fn test_one_largest_body_goes_through() {
	mut u := new_uploader([1, max_body_bytes, 1])
	for u.waiting() > 2 {
		assert u.send(1, 0)
		assert u.streams[1].ended || u.streams[1].window == default_window_size
	}
	assert !u.conn.above_bound
	assert u.answer() == 1
	u.send_all(0)
	assert u.answer() == 2
	// The next connection's state starts from nothing.
	u = stalled(6 * 1024 * 1024)
	u.conn.reset()
	assert u.conn.body_held == 0 && !u.conn.above_bound
	assert u.conn.body_memory == u.conn.body_buffers()
}

// body_held is the sum of the bodies, whatever the client does: bodies of all
// sizes, ended, reset, reopened, answered late.
fn test_body_held_is_the_sum() {
	mut seed := u32(436)
	for round in 0 .. 2 {
		mut u := new_uploader([]int{len: max_concurrent_streams, init: 1 + (index * 7919 +
			round * 104_729) % 400_000})
		mut stuck := 0
		for step := 0; u.waiting() > 0 || u.reqs.len > 0; step++ {
			seed = seed * 1_103_515_245 + 12_345
			i := int(seed >> 8) % u.streams.len
			roll := int(seed >> 20) % 100
			if roll < 2 && !u.streams[i].ended {
				u.reset_stream(i)
				u.reqs = u.reqs.filter(u.conn.streams.has(it.stream_id))
			} else if roll < 10 {
				u.answer()
			} else if u.send(i, 0) {
				stuck = 0
			}
			stuck++
			assert u.conn.body_held == u.conn.body_bytes()
			assert u.conn.body_memory == u.conn.body_buffers()
			assert stuck < 20_000, 'the uploads stopped'
		}
		assert u.conn.body_held == 0 && !u.conn.above_bound
	}
}

// After its GOAWAY a server refuses the streams the client goes on opening,
// whose bodies may be on their way: they end quietly, count as no open stream,
// and the ones up to the GOAWAY are served.
fn test_streams_above_the_goaway_are_refused() {
	mut c := open_request_stream(100)
	mut out := []u8{}
	c.goaway(mut out, .no_error)
	out.clear()
	mut input := []u8{}
	block := get_request_block()
	for id in [u32(3), 5] {
		write_frame_header(mut input, .headers, flag_end_headers, id, block.len)
		input << block
		write_data_header(mut input, id, 5, false)
		input << 'hello'.bytes()
	}
	write_data_header(mut input, 3, 3, true)
	input << 'end'.bytes()
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert !closing && reqs.len == 0
	rst := frames_of(out).filter(it.fh.type_ == .rst_stream)
	assert rst.map(it.fh.stream_id) == [u32(3), 5]
	assert rst.all(read_u32(it.payload, 0) == u32(ErrorCode.refused_stream))
	assert c.open_streams() == 1 && !c.is_open(3) && c.body_held == 0
	c.write_response_data(mut out, 1, 'ok'.bytes())
	assert c.open_streams() == 0
}

// refuse_incomplete resets the requests still arriving, and no other: what the
// client sent of them before it read that is dropped as it comes.
fn test_refuse_incomplete() {
	mut c := open_request_stream(100)
	mut input := []u8{}
	block := get_request_block()
	for id in [u32(3), 5] {
		write_frame_header(mut input, .headers, flag_end_headers, id, block.len)
		input << block
		write_data_header(mut input, id, 5, id == 5)
		input << 'hello'.bytes()
	}
	mut out := []u8{}
	mut reqs := []Http2Request{}
	c.consume(input, mut out, mut reqs)
	assert reqs.len == 1 && c.open_streams() == 3 && c.body_held == 10
	out.clear()
	c.refuse_incomplete(mut out)
	c.refuse_incomplete(mut out) // once each
	frames := frames_of(out)
	assert frames.len == 1 && frames[0].fh.stream_id == 3
	assert read_u32(frames[0].payload, 0) == u32(ErrorCode.refused_stream)
	assert c.open_streams() == 2 && c.body_held == 5
	input.clear()
	write_data_header(mut input, 3, 5, false)
	input << 'world'.bytes()
	write_data_header(mut input, 3, 0, true)
	out.clear()
	_, closing := c.consume(input, mut out, mut reqs)
	assert !closing && reqs.len == 1
	assert !c.is_open(3) && c.body_held == 5
	// The connection's window comes back, for the other streams. Its own does not.
	assert frames_of(out).all(it.fh.type_ == .window_update && it.fh.stream_id == 0)
}

// A request whose header block has not ended is still arriving too: it counts
// as no open stream any more, and is refused when the block ends.
fn test_refuse_incomplete_header_block() {
	mut c := open_request_stream(100)
	block := get_request_block()
	mut input := []u8{}
	write_frame_header(mut input, .headers, 0, 3, 1)
	input << block[..1]
	mut out := []u8{}
	mut reqs := []Http2Request{}
	c.consume(input, mut out, mut reqs)
	assert c.open_streams() == 2
	c.goaway(mut out, .no_error)
	assert c.open_streams() == 2 // up to the GOAWAY: it would be served
	c.refuse_incomplete(mut out)
	assert c.open_streams() == 1
	out.clear()
	input.clear()
	write_frame_header(mut input, .continuation, flag_end_headers, 3, block.len - 1)
	input << block[1..]
	write_data_header(mut input, 3, 5, true)
	input << 'hello'.bytes()
	// One above the GOAWAY counts for nothing from its first frame.
	write_frame_header(mut input, .headers, 0, 5, 1)
	input << block[..1]
	_, closing := c.consume(input, mut out, mut reqs)
	assert !closing && reqs.len == 0
	rst := frames_of(out).filter(it.fh.type_ == .rst_stream)
	assert rst.len == 1 && rst[0].fh.stream_id == 3
	assert read_u32(rst[0].payload, 0) == u32(ErrorCode.refused_stream)
	assert c.open_streams() == 1
}

// large_windows opens the client's windows as wide as they go, and gives the
// largest frame it may take.
fn large_windows(mut c ServerConn) {
	mut input := []u8{}
	write_settings(mut input, [
		Setting{
			id:  setting_initial_window_size
			val: u32(max_window)
		},
		Setting{
			id:  setting_max_frame_size
			val: 16777215
		},
	])
	write_window_update(mut input, 0, u32(max_window - default_window_size))
	mut out := []u8{}
	mut reqs := []Http2Request{}
	_, closing := c.consume(input, mut out, mut reqs)
	assert !closing
}

// limit_output: `out` takes response DATA up to the bound, whatever the
// client's windows and frame size allow, and resume_output goes on with the
// rest, up to the bound each time, until every response is whole.
fn test_limited_output_goes_on_in_parts() {
	limit := 1000
	mut c := open_request_stream(1)
	open_more_streams(mut c, 1, 4)
	large_windows(mut c)
	c.limit_output(limit)
	mut block := []u8{}
	encode_status(mut block, 200)
	mut bodies := map[u32][]u8{}
	mut got := map[u32][]u8{}
	mut ended := []u32{}
	mut out := []u8{}
	for i, size in [600, 2500, 100, 0, 400] {
		id := u32(1 + 2 * i)
		bodies[id] = []u8{len: size, init: u8((index + i) % 251)}
		c.write_response_headers(mut out, id, block, false)
		c.write_response_data(mut out, id, bodies[id])
		if i == 0 {
			assert !c.holds_output(), 'a response within the bound was held'
		}
	}
	assert c.holds_output()
	mut parts := 0
	for {
		for f in frames_of(out) {
			if f.fh.type_ == .data {
				assert f.fh.stream_id !in ended
				got[f.fh.stream_id] << f.payload
				if f.fh.flags & flag_end_stream != 0 {
					ended << f.fh.stream_id
				}
			}
		}
		if !c.holds_output() {
			break
		}
		parts++
		assert parts < 10
		out.clear()
		c.resume_output(mut out)
		assert out.len > 0 && out.len <= limit + frame_header_len, '${out.len} bytes in one part'
	}
	assert ended.len == 5 && c.streams.len == 0
	for id, body in bodies {
		assert got[id] == body, 'stream ${id}'
	}
	assert parts == 3
	c.resume_output(mut out) // nothing is held: nothing to do
}

// A large response held back does not keep the small ones waiting until its
// end: the streams take turns, those that had none first.
fn test_limited_output_takes_turns() {
	limit := 8 * min_output_share
	mut c := open_request_stream(1)
	open_more_streams(mut c, 1, 100)
	large_windows(mut c)
	c.limit_output(limit)
	mut out := []u8{}
	c.write_response_data(mut out, 1, []u8{len: 20 * limit, init: `x`})
	for i in 1 .. 100 {
		c.write_response_data(mut out, u32(1 + 2 * i), []u8{len: limit / 16, init: `y`})
	}
	mut large := 0
	mut parts := 0
	for c.streams.len > 2 { // the large one, and the one never answered
		assert c.holds_output()
		out.clear()
		c.resume_output(mut out)
		large += frames_of(out).filter(it.fh.stream_id == 1).len
		assert c.parked_bytes() > 0
		parts++
	}
	// 99 sixteenths, and what the large one took beside them.
	assert parts <= 8, '${parts} parts'
	assert large > 0 && c.streams.has(1)
	// It has all the room once it is alone, and 0 lifts the bound.
	out.clear()
	c.resume_output(mut out)
	assert out.len >= limit
	c.limit_output(0)
	c.resume_output(mut out)
	assert !c.holds_output() && !c.streams.has(1) && c.parked_bytes() == 0
}

// The turns go round though the streams' places in the table do not follow
// their ids: those 512 apart share one, and lie past it.
fn test_limited_output_turns_with_shared_slots() {
	limit := 8 * min_output_share
	mut c := open_request_stream(1)
	open_more_streams(mut c, 1, 9)
	open_more_streams(mut c, 511, 30)
	large_windows(mut c)
	c.limit_output(limit)
	mut out := []u8{}
	mut last := map[u32]int{}
	c.streams.ids_into(mut c.iter_ids)
	ids := c.iter_ids.clone()
	assert ids.len == 40
	for id in ids {
		c.write_response_data(mut out, id, []u8{len: 200_000, init: `x`})
	}
	for part in 1 .. 70 {
		out.clear()
		c.resume_output(mut out)
		for f in frames_of(out) {
			last[f.fh.stream_id] = part
		}
		for id in ids {
			// a round is 5 parts, and a stream that moves back misses one
			assert !c.streams.has(id) || part - last[id] <= 11, 'stream ${id} is left out'
		}
		if c.streams.len == 0 {
			break
		}
	}
	assert c.streams.len == 0
}

// backed_up: so much waits beside the largest response, for the client's
// connection window or for room in the output.
fn test_backed_up() {
	mut c := open_request_stream(u32(max_window))
	open_more_streams(mut c, 1, 2)
	mut out := []u8{}
	c.write_response_data(mut out, 1, []u8{len: int(default_window_size) + 5000})
	assert !c.backed_up(1000), 'the largest response counted'
	c.write_response_data(mut out, 3, []u8{len: 1000})
	assert c.backed_up(1000) && !c.backed_up(1001)
	assert c.parked_bytes() == 6000
	mut reqs := []Http2Request{}
	for how in ['open', 'reset'] {
		mut input := []u8{}
		if how == 'open' {
			write_window_update(mut input, 0, 5500) // all of one, half of the other
		} else {
			c.write_response_data(mut out, 5, []u8{len: 3000})
			assert c.backed_up(500), how
			write_rst_stream(mut input, 5, .cancel)
		}
		c.consume(input, mut out, mut reqs)
		assert !c.backed_up(501), how
		c.parked_bytes()
	}
	c.reset()
	assert c.parked_bytes() == 0 && !c.backed_up(1)
	// For room, though the windows are open.
	c = open_request_stream(1)
	open_more_streams(mut c, 1, 2)
	large_windows(mut c)
	c.limit_output(1000)
	out.clear()
	c.write_response_data(mut out, 1, []u8{len: 2000})
	c.write_response_data(mut out, 3, []u8{len: 600})
	assert c.backed_up(600) && !c.backed_up(601)
	mut shut := c.streams.get(3) or { panic('') }
	shut.send_window = 0
	assert !c.backed_up(600), 'what waits for its own window counted'
	shut.send_window = 1000
	out.clear()
	c.limit_output(0)
	c.resume_output(mut out)
	assert !c.backed_up(1) && c.parked_bytes() == 0
}

// What a stream holds back goes before what is written to it afterwards: the
// next piece of an open body, its trailers, its end, though `out` has room
// again.
fn test_limited_output_keeps_the_order_of_a_stream() {
	for how in ['trailers', 'end'] {
		mut c := open_request_stream(1)
		large_windows(mut c)
		c.limit_output(100)
		mut sent := []u8{}
		mut out := []u8{}
		mut got := []u8{}
		mut last := FrameType.data
		mut ended := false
		for i in 0 .. 4 {
			piece := []u8{len: 80, init: u8(i * 80 + index)}
			sent << piece
			c.write_response_body(mut out, 1, piece, false)
			if i != 1 {
				continue // the second one overflows, and `out` is sent after it
			}
			for f in frames_of(out) {
				got << f.payload
			}
			out.clear()
		}
		if how == 'trailers' {
			c.write_response_trailers(mut out, 1, trailers_block())
		} else {
			c.write_response_data(mut out, 1, []u8{})
		}
		for _ in 0 .. 5 {
			for f in frames_of(out) {
				last = f.fh.type_
				ended = f.fh.flags & flag_end_stream != 0
				if last == .data {
					got << f.payload
				}
			}
			out.clear()
			c.resume_output(mut out)
		}
		assert got == sent, how
		assert ended && (last == .headers) == (how == 'trailers')
		assert c.streams.len == 0 && !c.holds_output()
	}
}

// A window that opens while `out` is full sends nothing, and forgets nothing.
fn test_a_window_that_opens_on_a_full_output() {
	mut c := open_request_stream(10)
	c.limit_output(50)
	mut out := []u8{}
	c.write_response_data(mut out, 1, []u8{len: 40, init: `x`})
	assert frames_of(out).len == 1 && !c.holds_output() // the window holds it, not the bound
	out << []u8{len: 40}
	before := out.len
	mut wu := []u8{}
	write_window_update(mut wu, 1, 100)
	mut reqs := []Http2Request{}
	c.consume(wu, mut out, mut reqs)
	assert out.len == before && c.holds_output()
	out.clear()
	c.resume_output(mut out)
	frames := frames_of(out)
	assert frames.len == 1 && frames[0].payload.len == 30
	assert frames[0].fh.flags & flag_end_stream != 0
	assert !c.holds_output()
}

// request gives a complete request again, after other consumes, until its
// stream ends.
fn test_a_request_is_kept_until_it_is_answered() {
	mut c := open_request_stream(100)
	mut input := []u8{}
	mut block := []u8{}
	encode_indexed(mut block, 3)
	encode_indexed(mut block, 6)
	encode_literal_name_idx(mut block, 4, '/upload')
	encode_literal_name_idx(mut block, 1, 'x.test')
	write_frame_header(mut input, .headers, flag_end_headers, 3, block.len)
	input << block
	write_data_header(mut input, 3, 5, false)
	input << 'hello'.bytes()
	mut out := []u8{}
	mut reqs := []Http2Request{}
	c.consume(input, mut out, mut reqs)
	assert reqs.len == 0
	if _ := c.request(3) {
		assert false, 'its body is still arriving'
	}
	input.clear()
	write_data_header(mut input, 3, 6, true)
	input << ' world'.bytes()
	c.consume(input, mut out, mut reqs)
	assert reqs.len == 1
	open_more_streams(mut c, 3, 20)
	req := c.request(3) or { panic('stream 3 waits for its answer') }
	assert req.stream_id == 3 && req.body.bytestr() == 'hello world'
	assert req.headers == [hf(':method', 'POST'), hf(':scheme', 'http'), hf(':path', '/upload'),
		hf(':authority', 'x.test')]
	c.write_response_data(mut out, 3, 'ok'.bytes())
	if _ := c.request(3) {
		assert false, 'it is answered'
	}
	input.clear()
	write_rst_stream(mut input, 5, .cancel)
	c.consume(input, mut out, mut reqs)
	if _ := c.request(5) {
		assert false, 'the client has reset it'
	}
}

// method and path are the request's own, wherever its other pseudo-headers are,
// and views: nothing is copied. A regular field cannot pass for one.
fn test_method_and_path() {
	mut c := new_server_conn()
	mut out := []u8{}
	mut reqs := []Http2Request{}
	mut input := []u8{}
	input << preface_tail
	write_settings(mut input, [])
	mut block := []u8{}
	encode_literal(mut block, ':authority', 'x')
	encode_literal(mut block, ':path', '/a?b=1')
	encode_literal(mut block, ':scheme', 'http')
	encode_literal(mut block, ':method', 'PUT')
	encode_literal(mut block, 'path', '/no')
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 1, block.len)
	input << block
	block.clear()
	encode_literal(mut block, ':method', 'CONNECT')
	encode_literal(mut block, ':authority', 'x')
	encode_literal(mut block, 'x-a', '/no')
	write_frame_header(mut input, .headers, flag_end_headers | flag_end_stream, 3, block.len)
	input << block
	c.consume(input, mut out, mut reqs)
	assert reqs.len == 2
	assert reqs[0].method() == 'PUT' && reqs[0].path() == '/a?b=1'
	assert voidptr(reqs[0].path().str) == voidptr(reqs[0].headers[1].value.str)
	assert reqs[1].method() == 'CONNECT' && reqs[1].path() == ''
	assert Http2Request{}.method() == ''
}

// unsent is what an open response still has here: for the stream's window, the
// connection's, or limit_output.
fn test_unsent() {
	mut u := new_uploader([1])
	assert u.send(0, 0)
	mut c := u.conn
	mut out := []u8{}
	c.write_response_headers(mut out, 1, [u8(0x88)], false)
	assert c.unsent(1) == 0
	c.write_response_body(mut out, 1, []u8{len: default_window_size}, false)
	assert c.unsent(1) == 0 // sent, all of it
	c.write_response_body(mut out, 1, []u8{len: 100}, false)
	c.write_response_body(mut out, 1, []u8{len: 20}, false)
	assert c.unsent(1) == 120
	mut more := []u8{}
	write_window_update(mut more, 0, 1000)
	write_window_update(mut more, 1, 70)
	out.clear()
	u.feed(more)
	assert c.unsent(1) == 50 && c.is_open(1)
	write_window_update(mut more, 1, 1000)
	u.feed(more[more.len - 13..])
	assert c.unsent(1) == 0
	out.clear()
	c.limit_output(10)
	c.write_response_body(mut out, 1, []u8{len: 30}, true)
	assert c.unsent(1) == 20 && c.holds_output()
	c.limit_output(0)
	c.resume_output(mut out)
	assert c.unsent(1) == 0 && !c.is_open(1) // over
	assert c.unsent(99) == 0
}
