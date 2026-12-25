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
