module http2

// HTTP/2 frame codec (RFC 9113 §4) — parsing stays zero-copy (headers are
// fixed offsets over the read buffer), writers append straight into the
// caller's `out` buffer (docs/BEST_PRACTICES.md: no intermediate
// allocations on the serving path).

// preface is the client connection preface (RFC 9113 §3.4). Its first 18
// bytes parse as an HTTP/1.1 request line (`PRI * HTTP/2.0` + an empty header
// section), so a prior-knowledge client reaches the request handler as method
// PRI — the handler answers by taking the connection over.
pub const preface = 'PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n'.bytes()

// preface_tail is what remains of the preface in the read buffer once its
// first 18 bytes were served as that PRI request: where ServerConn.consume
// starts.
pub const preface_tail = 'SM\r\n\r\n'.bytes()

// frame_header_len is the size of every frame's fixed header (RFC 9113 §4.1).
pub const frame_header_len = 9

// flag_end_stream ends the sender's side of a stream (DATA, HEADERS). These
// flags are the ones this codec acts on (RFC 9113 §6).
pub const flag_end_stream = u8(0x01)

// flag_ack marks a SETTINGS or PING frame as the answer to the peer's.
pub const flag_ack = u8(0x01)

// flag_end_headers ends a header block (HEADERS, CONTINUATION).
pub const flag_end_headers = u8(0x04)

// flag_padded says a pad length byte leads the payload (DATA, HEADERS).
pub const flag_padded = u8(0x08)

// flag_priority says a HEADERS payload starts with the deprecated priority
// fields, which are parsed and ignored.
pub const flag_priority = u8(0x20)

// default_max_frame_size is SETTINGS_MAX_FRAME_SIZE's initial value, the
// largest frame payload until a peer raises it (RFC 9113 §6.5.2). This server
// never raises its own.
pub const default_max_frame_size = 16384

// default_window_size is SETTINGS_INITIAL_WINDOW_SIZE's initial value, and
// the connection's flow-control window at the start (RFC 9113 §6.9.2).
pub const default_window_size = 65535

// max_window is the largest flow-control window, 2^31-1 (RFC 9113 §6.9.1).
pub const max_window = u32(0x7fffffff)

// setting_header_table_size is SETTINGS_HEADER_TABLE_SIZE as a wire value.
// The setting_* identifiers are u16 consts, not the SettingsId enum: unknown
// identifiers MUST be ignored, and V enums cannot carry unknown values safely.
pub const setting_header_table_size = u16(0x1)

// setting_enable_push is SETTINGS_ENABLE_PUSH as a wire value.
pub const setting_enable_push = u16(0x2)

// setting_max_concurrent_streams is SETTINGS_MAX_CONCURRENT_STREAMS as a wire
// value.
pub const setting_max_concurrent_streams = u16(0x3)

// setting_initial_window_size is SETTINGS_INITIAL_WINDOW_SIZE as a wire value.
pub const setting_initial_window_size = u16(0x4)

// setting_max_frame_size is SETTINGS_MAX_FRAME_SIZE as a wire value.
pub const setting_max_frame_size = u16(0x5)

// setting_max_header_list_size is SETTINGS_MAX_HEADER_LIST_SIZE as a wire
// value.
pub const setting_max_header_list_size = u16(0x6)

// Setting is one SETTINGS parameter (RFC 9113 §6.5.1).
pub struct Setting {
pub:
	id  u16 // the identifier, a setting_* value (unknown ones are kept, and ignored)
	val u32 // its value
}

// parse_frame_header reads the fixed 9-byte frame header at data[0]
// (RFC 9113 §4.1).
pub fn parse_frame_header(data []u8) !FrameHeader {
	if data.len < frame_header_len {
		return error('Frame header too short')
	}
	length := (u32(data[0]) << 16) | (u32(data[1]) << 8) | u32(data[2])
	type_ := unsafe { FrameType(data[3]) }
	flags := data[4]
	mut stream_id := (u32(data[5]) << 24) | (u32(data[6]) << 16) | (u32(data[7]) << 8) | u32(data[8])
	stream_id &= 0x7FFFFFFF // clear the reserved bit
	return FrameHeader{
		length:    length
		type_:     type_
		flags:     flags
		stream_id: stream_id
	}
}

// serialize_frame_header allocates a 9-byte header (tests/tools). On the
// serving path use write_frame_header, which appends into `out` instead.
pub fn serialize_frame_header(header FrameHeader) []u8 {
	mut data := []u8{cap: frame_header_len}
	write_frame_header(mut data, header.type_, header.flags, header.stream_id, int(header.length))
	return data
}

// write_frame_header appends a 9-byte frame header (RFC 9113 §4.1).
pub fn write_frame_header(mut out []u8, type_ FrameType, flags u8, stream_id u32, length int) {
	header := [
		u8((length >> 16) & 0xff),
		u8((length >> 8) & 0xff),
		u8(length & 0xff),
		u8(type_),
		flags,
		u8((stream_id >> 24) & 0x7f), // reserved bit is 0
		u8((stream_id >> 16) & 0xff),
		u8((stream_id >> 8) & 0xff),
		u8(stream_id & 0xff),
	]!
	unsafe { out.push_many(&header[0], frame_header_len) }
}

fn write_u32(mut out []u8, v u32) {
	out << u8(v >> 24)
	out << u8((v >> 16) & 0xff)
	out << u8((v >> 8) & 0xff)
	out << u8(v & 0xff)
}

fn read_u32(buf []u8, pos int) u32 {
	mut v := u32(buf[pos]) << 24
	v |= u32(buf[pos + 1]) << 16
	v |= u32(buf[pos + 2]) << 8
	v |= u32(buf[pos + 3])
	return v
}

// write_settings appends a SETTINGS frame carrying `settings` (RFC 9113 §6.5).
pub fn write_settings(mut out []u8, settings []Setting) {
	write_frame_header(mut out, .settings, 0, 0, settings.len * 6)
	for s in settings {
		out << u8(s.id >> 8)
		out << u8(s.id & 0xff)
		write_u32(mut out, s.val)
	}
}

// write_settings_ack appends the empty ACK a received SETTINGS requires.
pub fn write_settings_ack(mut out []u8) {
	write_frame_header(mut out, .settings, flag_ack, 0, 0)
}

// setting_len is the size of one entry of a SETTINGS payload (§6.5.1).
const setting_len = 6

// read_setting reads the entry of a SETTINGS payload that starts at pos.
@[inline]
fn read_setting(payload []u8, pos int) Setting {
	return Setting{
		id:  u16(payload[pos]) << 8 | u16(payload[pos + 1])
		val: read_u32(payload, pos + 2)
	}
}

// parse_settings decodes a SETTINGS payload (the caller passes the payload
// view, not the whole frame) into a new array.
pub fn parse_settings(payload []u8) ![]Setting {
	if payload.len % setting_len != 0 {
		return error('SETTINGS payload not a multiple of 6')
	}
	mut out := []Setting{cap: payload.len / setting_len}
	for pos := 0; pos < payload.len; pos += setting_len {
		out << read_setting(payload, pos)
	}
	return out
}

// write_ping_ack appends a PING ACK echoing the 8 opaque payload bytes
// (RFC 9113 §6.7).
pub fn write_ping_ack(mut out []u8, opaque []u8) {
	write_frame_header(mut out, .ping, flag_ack, 0, 8)
	out << opaque
}

// write_goaway appends a GOAWAY with no debug data (RFC 9113 §6.8).
pub fn write_goaway(mut out []u8, last_stream_id u32, code ErrorCode) {
	write_frame_header(mut out, .goaway, 0, 0, 8)
	write_u32(mut out, last_stream_id & 0x7fffffff)
	write_u32(mut out, u32(code))
}

// write_rst_stream appends a RST_STREAM (RFC 9113 §6.4).
pub fn write_rst_stream(mut out []u8, stream_id u32, code ErrorCode) {
	write_frame_header(mut out, .rst_stream, 0, stream_id, 4)
	write_u32(mut out, u32(code))
}

// write_window_update appends a WINDOW_UPDATE for `increment` bytes on a
// stream (0 = the connection window) (RFC 9113 §6.9).
pub fn write_window_update(mut out []u8, stream_id u32, increment u32) {
	write_frame_header(mut out, .window_update, 0, stream_id, 4)
	write_u32(mut out, increment & 0x7fffffff)
}

// write_data_header appends a DATA frame header for a `length`-byte payload;
// the caller appends the payload bytes right after.
pub fn write_data_header(mut out []u8, stream_id u32, length int, end_stream bool) {
	flags := if end_stream { flag_end_stream } else { u8(0) }
	write_frame_header(mut out, .data, flags, stream_id, length)
}
