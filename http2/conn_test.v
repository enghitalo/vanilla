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
	assert reqs.len == 2 && c.open_streams() == 2
	frames := frames_of(out)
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
