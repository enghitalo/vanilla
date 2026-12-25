module http2

// FrameType is the type of an HTTP/2 frame (RFC 9113 §6). An unknown type
// MUST be ignored: ServerConn.consume checks the byte before it trusts this.
pub enum FrameType {
	data          = 0x0
	headers       = 0x1
	priority      = 0x2
	rst_stream    = 0x3
	settings      = 0x4
	push_promise  = 0x5
	ping          = 0x6
	goaway        = 0x7
	window_update = 0x8
	continuation  = 0x9
}

// SettingsId names the SETTINGS identifiers (RFC 9113 §6.5.2). The codec
// works with the setting_* u16 consts, which can also carry unknown ones.
pub enum SettingsId {
	settings_header_table_size      = 0x1
	settings_enable_push            = 0x2
	settings_max_concurrent_streams = 0x3
	settings_initial_window_size    = 0x4
	settings_max_frame_size         = 0x5
	settings_max_header_list_size   = 0x6
}

// ErrorCode is an HTTP/2 error code (RFC 9113 §7), as RST_STREAM and GOAWAY
// carry it.
pub enum ErrorCode {
	no_error            = 0x0
	protocol_error      = 0x1
	internal_error      = 0x2
	flow_control_error  = 0x3
	settings_timeout    = 0x4
	stream_closed       = 0x5
	frame_size_error    = 0x6
	refused_stream      = 0x7
	cancel              = 0x8
	compression_error   = 0x9
	connect_error       = 0xa
	enhance_your_calm   = 0xb
	inadequate_security = 0xc
	http_1_1_required   = 0xd
}

// FrameHeader is a frame's fixed 9-byte header, parsed (RFC 9113 §4.1).
pub struct FrameHeader {
pub:
	length    u32       // payload length, 24 bits
	type_     FrameType // may hold a value FrameType does not name: check before matching
	flags     u8        // the flag_* bits that apply to the type
	stream_id u32       // 31 bits; 0 is the connection
}
