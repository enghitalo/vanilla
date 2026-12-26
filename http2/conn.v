module http2

import core
import time

// Server-side HTTP/2 connection state machine (RFC 9113), designed to sit
// behind the engine's connection-takeover seam (issue #136): `consume` has
// exactly a ConnHandler's shape — bytes in, response bytes appended to the
// caller's `out`, consumed count back — without importing core (the protocol
// module stays engine-free; the ConnHandler wrapper composing this with the
// application handler lives with its consumer, see examples/http2_cleartext).
//
// Scope (deliberate, rule 3 — don't complicate it):
//   - cleartext prior-knowledge only: the client preface's `PRI * HTTP/2.0`
//     line reaches the request handler as an ordinary parsed request, the
//     handler takes the connection over, and this machine picks up at the
//     `SM\r\n\r\n` tail left in the read buffer.
//   - requests surface only when COMPLETE (END_STREAM seen): handlers are
//     pure functions of a whole request, same as the h1 path.
//   - flow control is honored on the send side (DATA parks in the stream's
//     pending buffer until WINDOW_UPDATE) and replenished eagerly on the
//     receive side, until the bodies a connection holds pass max_held_bytes:
//     then one stream at a time gets its window back (see return_windows).
//   - a request body that stops coming ends only by the caller's leave:
//     limit_body_wait gives it a time, and end_stalled resets it.
//   - a response may end with trailers: write_response_body(end_stream=false)
//     then write_response_trailers, which waits behind any DATA still parked
//     on flow control (gRPC's grpc-status travels this way).
//   - so does one that has no end in sight (server-sent events): its parts may
//     come from any later call, while is_open. unsent tells how much of them
//     the client has not made room for.
//   - how much one call appends to `out` is up to the caller: limit_output
//     holds the response DATA past a bound back, resume_output goes on with it.
//   - trailers are decoded (HPACK state is connection-global and MUST see
//     every block) but not surfaced; PRIORITY is parsed and ignored.
//   - errors follow RFC 9113 §5.4: connection-fatal ones append a GOAWAY and
//     report close; refused/overflowing streams get RST_STREAM.
//
// The least that answers a request, with `block` a const made once with the
// encode_* functions (hpack.v):
//
//   if req.method() == 'GET' && req.path() == '/' {
//       conn.write_response_headers(mut out, req.stream_id, block, false)
//       conn.write_response_data(mut out, req.stream_id, body)
//   }

// Http2Request is one complete request: decoded header list (pseudo-headers
// like :method/:path included, in wire order) plus the reassembled body. Both
// live in the stream's pooled storage: valid until the response is written
// whole, or until the next consume, which may read the client's reset of it.
// Copy anything that must outlive that, or keep the stream id and ask again
// (ServerConn.request).
pub struct Http2Request {
pub:
	stream_id u32           // the stream to answer on
	headers   []HeaderField // pseudo-headers first, then the regular fields, as sent
	body      []u8          // the DATA payloads, reassembled
}

// method is the request's :method, a view that lives as long as `headers`.
pub fn (r &Http2Request) method() string {
	return r.pseudo_header(':method')
}

// path is the request's :path, query included: a view that lives as long as
// `headers`. Empty for CONNECT, which has none.
pub fn (r &Http2Request) path() string {
	return r.pseudo_header(':path')
}

// pseudo_header is the value of one of them. They come before the other fields:
// consume lets no other request through.
@[direct_array_access]
fn (r &Http2Request) pseudo_header(name string) string {
	for i in 0 .. r.headers.len {
		f := unsafe { &r.headers[i] }
		if f.name == name {
			return f.value
		}
		if f.name[0] != `:` {
			break
		}
	}
	return ''
}

// max_concurrent_streams is advertised in the server preface SETTINGS and
// enforced: streams opened beyond it are refused (RST_STREAM REFUSED_STREAM).
pub const max_concurrent_streams = 128

// A header block (HEADERS + CONTINUATIONs, before decompression) larger than
// this closes the connection — mirrors the h1 431 posture.
const max_header_block = 64 * 1024

// A request body larger than this closes the connection — mirrors the h1
// engine's built-in request ceiling.
const max_body_bytes = core.default_max_request_bytes

// max_held_bytes is how much request body one connection may hold, over all
// its streams, before it stops giving every stream its window back. Above it
// the client waits, and is not refused: only the stream with the most of its
// body here goes on (return_windows). Each of the others may still send what
// is left of its window, 64 KiB at most.
const max_held_bytes = i64(max_body_bytes)

// max_parked_bytes caps the response DATA one connection holds back, while its
// client's flow-control windows are shut or for limit_output, over all its
// streams but the one that holds the most: a client that asks for responses
// faster than it opens its windows would otherwise have all of them kept for it
// (backed_up tells when to serve no more of them). The response that would
// pass it is reset (RST_STREAM ENHANCE_YOUR_CALM). The largest does not count:
// one response is kept whole whatever its size, so a large one reaches a client
// whose windows are small, and the small ones beside it are served too.
const max_parked_bytes = core.max_pending_write_bytes

// min_turn_progress is how much of its body the stream that goes on alone above
// max_held_bytes sends for its time to start again (limit_body_wait): the
// others wait for it, so a byte now and then is not enough.
const min_turn_progress = default_max_frame_size

// min_output_share is the least a stream gets per turn of resume_output: a
// frame of the size every peer takes.
const min_output_share = default_max_frame_size

@[heap]
struct StreamState {
mut:
	headers []HeaderField
	body    []u8
	// END_STREAM received — the request side is complete
	remote_done bool
	// refused or malformed (§8.3): the RST already went out; keep draining the
	// stream's frames quietly, never surface it as a request
	rejected bool
	// content-length asserted by the header block, -1 = none (§8.1.1: it must
	// equal the DATA total, checked when the request side completes)
	declared_len i64 = -1
	recv_window  i64
	send_window  i64
	// limit_body_wait: when its body last went on (monotonic ns), and how much
	// of it was here then
	body_at   u64
	body_mark int
	// response DATA parked until the peer opens its window
	pending     []u8
	pending_off int
	pending_end bool
	// response trailers (an HPACK block) held back while DATA ahead of them is
	// still parked; flush_pending writes them as the stream's final HEADERS
	trailers         []u8
	trailers_pending bool
	// backing bytes of `headers`: the fields point in here (see store_headers)
	hdr_bytes []u8
}

// ServerConn is one connection's HTTP/2 state. Allocate with new_server_conn
// and keep it per connection (it is the natural takeover_state value).
@[heap]
pub struct ServerConn {
mut:
	dec          HpackDecoder
	preface_seen bool
	last_stream  u32
	streams      StreamTable // open streams by id (fixed table, see streams.v)
	// reused id list for walks over the open streams whose body may release
	// some (the flow-control flushes)
	iter_ids []u32
	// Per-connection free-list of retired StreamStates, each retaining its
	// body + pending buffers. release_stream resets and pushes here instead of
	// dropping the pointer; new_stream pops from here instead of allocating.
	// Under `-gc none` a dropped &StreamState is never reclaimed, so allocating
	// one per request (load generators drive millions) is an unbounded leak —
	// reuse keeps steady-state allocation at zero and RSS flat. Bounded by the
	// peak concurrent stream count (≤ max_concurrent_streams).
	free_streams []&StreamState
	// Reused decode target for one header block: HPACK must decode every block
	// (dynamic-table state), but a refused/trailers block is discarded and a
	// real request's fields are copied into its own StreamState.headers. One
	// buffer, cleared per block — never a fresh slice per request.
	scratch_fields []HeaderField
	// header-block assembly: HEADERS..CONTINUATION must be contiguous (§4.3)
	hdr_expecting  bool
	hdr_stream     u32
	hdr_end_stream bool
	hdr_refused    bool
	hdr_late       bool // refuse_incomplete came before its end: its stream is refused then
	hdr_trailers   bool
	hdr_malformed  bool
	hdr_block      []u8
	// peer-declared limits and both directions' flow-control windows
	peer_max_frame   int = default_max_frame_size
	init_send_window i64 = i64(default_window_size)
	conn_send_window i64 = i64(default_window_size)
	conn_recv_window i64 = i64(default_window_size)
	// request body bytes held, over the streams: those still arriving, and
	// those of requests whose response is not written yet
	body_held i64
	// what the body buffers take, those of the retired streams included
	body_memory i64
	// above_bound: body_held is above max_held_bytes, and only the stream
	// goes_on gets its window back (0 = none, see may_go_on)
	above_bound bool
	goes_on     u32
	// a GOAWAY went out (goaway): the last stream it named
	goaway_sent bool
	goaway_last u32
	// a stream was retired during this consume (drop_retired)
	retired bool
	// limit_output: `out` takes response DATA up to this length (0: no bound),
	// and whether some was held back for it (holds_output)
	out_limit int
	out_held  bool
	// where resume_output starts in the stream table: after the last it served
	out_turn int
	// the bytes of all the streams' pending buffers (can_park, backed_up)
	parked i64
	// limit_body_wait, in ns (0: none), and whether a request without its end
	// has come since end_stalled last found none
	body_wait   u64
	awaits_body bool
	clock       u64 // now() of this call, 0 until something asks for it
}

// kept_buffer_bytes is the capacity a pooled connection's buffer keeps from
// one connection to the next (clear_buffer).
const kept_buffer_bytes = 16 * 1024

// clear_buffer empties buf for the next connection. It keeps its capacity,
// unless a large message grew it past kept_buffer_bytes: a pooled state would
// otherwise hold the largest body it has ever seen for good. The buffer then
// frees each block it outgrows (.noslices), which V otherwise leaves to the
// collector: under -gc none, every large message would leak its growth. So
// nothing may view buf across an append.
pub fn clear_buffer(mut buf []u8) {
	if buf.cap > kept_buffer_bytes {
		unsafe { buf.free() }
		buf = []u8{}
	}
	unsafe {
		buf.len = 0 // not clear(): it drops the block of a buffer that was sliced
		buf.flags.set(.noslices)
	}
}

// new_server_conn returns a fresh connection state (heap — it must outlive
// the handler invocation that created it).
pub fn new_server_conn() &ServerConn {
	return &ServerConn{
		dec:      new_decoder(hpack_default_table_size)
		streams:  new_stream_table()
		iter_ids: []u32{cap: max_concurrent_streams}
	}
}

// reset returns the connection state to what new_server_conn gives, for a new
// connection, keeping the buffers it grew (the large ones aside, see
// clear_buffer): the stream table, the retired StreamStates and their
// buffers, the HPACK decoder's table and arena, the header-block scratch. A
// server that keeps ServerConns in a per-worker pool (#269) resets one when
// its connection closes, so a connection allocates nothing once the pool is
// warm. Open streams are retired too: whatever referenced their headers and
// bodies is gone with the old connection.
pub fn (mut c ServerConn) reset() {
	c.above_bound = false // the client is gone: nobody to give a window back to
	c.goes_on = 0
	mut unsent := []u8{}
	c.streams.ids_into(mut c.iter_ids)
	for id in c.iter_ids {
		c.release_stream(mut unsent, id)
	}
	c.iter_ids.clear()
	c.body_memory = 0
	for i in 0 .. c.free_streams.len {
		mut s := c.free_streams[i]
		clear_buffer(mut s.body)
		c.body_memory += i64(s.body.cap)
		clear_buffer(mut s.pending)
		clear_buffer(mut s.trailers)
		clear_buffer(mut s.hdr_bytes)
		clear_fields(mut s.headers)
	}
	c.dec.reset()
	c.preface_seen = false
	c.last_stream = 0
	clear_fields(mut c.scratch_fields)
	c.hdr_expecting = false
	c.hdr_stream = 0
	c.hdr_end_stream = false
	c.hdr_refused = false
	c.hdr_late = false
	c.hdr_trailers = false
	c.hdr_malformed = false
	clear_buffer(mut c.hdr_block)
	c.peer_max_frame = default_max_frame_size
	c.init_send_window = i64(default_window_size)
	c.conn_send_window = i64(default_window_size)
	c.conn_recv_window = i64(default_window_size)
	c.body_held = 0
	c.goaway_sent = false
	c.goaway_last = 0
	c.retired = false
	c.out_limit = 0
	c.out_held = false
	c.out_turn = 0
	c.parked = 0
	c.body_wait = 0
	c.awaits_body = false
}

// clear_fields is clear_buffer for a list of header fields.
fn clear_fields(mut fields []HeaderField) {
	if fields.cap * int(sizeof(HeaderField)) > kept_buffer_bytes {
		unsafe { fields.free() }
		fields = []HeaderField{}
	}
	fields.clear()
	unsafe { fields.flags.set(.noslices) }
}

// goaway appends a GOAWAY naming the last stream this connection processes:
// the newest the client had opened when the first one was sent. A later
// GOAWAY repeats it, since the client may be retrying the streams above it
// elsewhere already (RFC 9113 §6.8). The connection goes on serving the ones up
// to it, and refuses those above; see going_away for a graceful end.
pub fn (mut c ServerConn) goaway(mut out []u8, code ErrorCode) {
	if !c.goaway_sent {
		c.goaway_sent = true
		c.goaway_last = c.last_stream
	}
	write_goaway(mut out, c.goaway_last, code)
}

// going_away reports whether a GOAWAY went out on this connection.
pub fn (c &ServerConn) going_away() bool {
	return c.goaway_sent
}

// refuses reports whether the GOAWAY told the client that stream_id would not
// be processed. A request that crossed it on the wire is refused as it comes,
// so that a client cannot keep the connection open with more of them.
fn (c &ServerConn) refuses(stream_id u32) bool {
	return c.goaway_sent && stream_id > c.goaway_last
}

// refuse_incomplete resets the streams whose requests are still arriving
// (REFUSED_STREAM: not processed, the client may ask again elsewhere): at once,
// or when its header block ends. For a server that is to close the connection
// without waiting for the client. What the client has sent of them meanwhile is
// dropped as it comes.
pub fn (mut c ServerConn) refuse_incomplete(mut out []u8) {
	c.streams.ids_into(mut c.iter_ids)
	for id in c.iter_ids {
		mut s := c.streams.get(id) or { continue }
		if !s.remote_done && !s.rejected {
			write_rst_stream(mut out, id, .refused_stream)
			s.rejected = true
			c.answered(mut out, mut s)
		}
	}
	c.hdr_late = c.hdr_expecting
}

// limit_body_wait bounds how long a request may go without a byte of its body,
// the header block and END_STREAM counting as one: `ms` after the last, 0 (the
// default) for ever. The timer is the caller's: with a body_wait_ms after
// consume, call end_stalled that much later.
//
// The time runs only while the client can go on. Above max_held_bytes that is
// one stream (return_windows), and the others wait for it: so it has to send
// min_turn_progress each time, or the last of its body. The time of the others
// starts when they get their window back.
pub fn (mut c ServerConn) limit_body_wait(ms int) {
	c.body_wait = if ms > 0 { u64(ms) * 1_000_000 } else { u64(0) }
}

// body_wait_ms is what limit_body_wait gives while a request may be without its
// end: one has come since end_stalled last found none. Else 0.
@[inline]
pub fn (c &ServerConn) body_wait_ms() int {
	return if c.awaits_body { int(c.body_wait / 1_000_000) } else { 0 }
}

// end_stalled resets the streams whose request body has not gone on for the
// time limit_body_wait gives (CANCEL), and lets the next upload go on. Returns
// in how many milliseconds to call it again: 0 when no request is left to wait
// for. What the client still sends of one, before it reads the reset, is
// dropped as it comes. Walks the stream table.
pub fn (mut c ServerConn) end_stalled(mut out []u8) int {
	if c.body_wait == 0 {
		return 0
	}
	c.clock = 0
	now := c.now()
	mut next := u64(0)
	c.streams.ids_into(mut c.iter_ids)
	for id in c.iter_ids {
		mut s := c.streams.get(id) or { continue }
		if s.remote_done || s.rejected {
			continue
		}
		mut left := c.body_wait
		if !c.above_bound || c.goes_on == id {
			passed := i64(now - s.body_at) // below 0: its turn came in this very walk
			if passed >= i64(c.body_wait) {
				write_rst_stream(mut out, id, .cancel)
				s.rejected = true
				c.answered(mut out, mut s) // the next upload's turn
				continue
			}
			if passed > 0 {
				left -= u64(passed)
			}
		}
		if next == 0 || left < next {
			next = left
		}
	}
	c.awaits_body = next > 0
	return int((next + 999_999) / 1_000_000)
}

// now is the time of this call, read once.
fn (mut c ServerConn) now() u64 {
	if c.clock == 0 {
		c.clock = time.sys_mono_now()
	}
	return c.clock
}

// open_streams is how many streams still await the end of their request or of
// their response: one parked on flow control counts, and so does one whose
// header block is still arriving. A malformed or refused one does not, reset
// already or to be when its header block ends: its client may never send
// anything on it again. Walks the stream table.
pub fn (c &ServerConn) open_streams() int {
	mut n := 0
	if c.hdr_expecting && !c.hdr_trailers && !c.hdr_refused && !c.hdr_late
		&& !c.refuses(c.hdr_stream) {
		n = 1
	}
	for i in 0 .. stream_slots {
		if c.streams.ids[i] != 0 && !c.streams.vals[i].rejected {
			n++
		}
	}
	return n
}

// is_open reports whether the stream still awaits the end of its request or of
// its response.
pub fn (c &ServerConn) is_open(stream_id u32) bool {
	return c.streams.has(stream_id)
}

// streams_ended reports whether a stream ended during the last consume, or
// since: the client reset it, or a window it opened let an answer out. A server
// whose streams wait for something looks then for those that nobody waits for
// any more (is_open).
pub fn (c &ServerConn) streams_ended() bool {
	return c.retired
}

// request is the complete request of a stream that has no answer yet, as
// consume gave it: for a server that answers it later, after other consumes.
// none: the client has reset it meanwhile.
pub fn (c &ServerConn) request(stream_id u32) ?Http2Request {
	s := c.streams.get(stream_id)?
	if !s.remote_done {
		return none
	}
	return Http2Request{
		stream_id: stream_id
		headers:   unsafe { s.headers }
		body:      unsafe { s.body }
	}
}

// limit_output bounds what the connection appends: once `out` is `bytes` long
// it takes no more response DATA, whatever the client's windows allow. The rest
// waits in its stream, as for a window. For a caller that sends `out` in parts:
// it asks holds_output, and calls resume_output when `out` is sent. 0, the
// default, is no bound.
pub fn (mut c ServerConn) limit_output(bytes int) {
	c.out_limit = bytes
}

// holds_output reports whether response DATA was held back for limit_output
// since the last resume_output.
pub fn (c &ServerConn) holds_output() bool {
	return c.out_held
}

// resume_output goes on with what limit_output held back, up to the bound
// again. The streams take turns, an eighth of the bound each, so a large
// response does not keep the others waiting until its end.
pub fn (mut c ServerConn) resume_output(mut out []u8) {
	if !c.out_held {
		return
	}
	bound := c.out_limit
	limit := if bound > 0 { bound } else { max_int }
	share := if limit > 8 * min_output_share { limit / 8 } else { min_output_share }
	c.streams.ids_from(c.out_turn, mut c.iter_ids)
	for c.out_held && out.len < limit {
		c.out_held = false
		for id in c.iter_ids {
			if out.len >= limit {
				c.out_held = true // not all had their turn
				break
			}
			c.out_limit = if limit - out.len > share { out.len + share } else { limit }
			slot := c.streams.find(id)
			c.flush_pending(mut out, id)
			// The next slot, or this one if its stream ended: remove may have
			// moved another there.
			c.out_turn = if c.streams.has(id) { slot + 1 } else { slot }
		}
	}
	c.out_limit = bound
}

// backed_up reports whether `bytes` or more of response DATA wait, beside the
// stream that holds the most, and one more response would only add to it: the
// client's connection window is shut, or limit_output holds some back. What
// waits for the window of its own stream is in nobody's way: in the second case
// it does not count. A caller
// that can serve a request later (request) leaves it until that has changed:
// after resume_output, or after consume, which brings the client's windows and
// resets.
pub fn (c &ServerConn) backed_up(bytes int) bool {
	if c.parked < bytes {
		return false
	}
	if c.conn_send_window <= 0 {
		return c.parked_beside_largest(0, 0, false) >= bytes
	}
	return c.out_held && c.parked_beside_largest(0, 0, true) >= bytes
}

// can_park reports whether `more` bytes of the stream's response DATA can wait
// for a window within max_parked_bytes. What counts is the memory: what is
// unsent, and what was sent but not dropped yet (drop_sent), at most as much
// again. Walks the stream table once that much waits.
fn (c &ServerConn) can_park(stream_id u32, more int) bool {
	return c.parked + more <= max_parked_bytes
		|| c.parked_beside_largest(stream_id, more, false) <= max_parked_bytes
}

// parked_beside_largest is what all the pending buffers hold but the largest,
// were `more` bytes added to stream_id's; with `sendable`, of the streams whose
// own window is open.
fn (c &ServerConn) parked_beside_largest(stream_id u32, more int, sendable bool) i64 {
	mut total := i64(0)
	mut largest := i64(0)
	for i in 0 .. stream_slots {
		id := c.streams.ids[i]
		if id != 0 && !(sendable && c.streams.vals[i].send_window <= 0) {
			mut n := i64(c.streams.vals[i].pending.len)
			if id == stream_id {
				n += more
			}
			total += n
			if n > largest {
				largest = n
			}
		}
	}
	return total - largest
}

// write_server_preface appends the server connection preface — the SETTINGS
// frame RFC 9113 §3.4 requires as the server's first bytes. The upgrade
// handler appends this as its "switching response" when queueing the
// takeover, so it is flushed before any client frame is answered.
pub fn (mut c ServerConn) write_server_preface(mut out []u8) {
	write_settings(mut out, server_settings)
}

// server_settings is what the server preface announces. A const, built once:
// an array literal at the call site allocated it again for every connection.
const server_settings = [
	Setting{
		id:  setting_max_concurrent_streams
		val: u32(max_concurrent_streams)
	},
	Setting{
		id:  setting_header_table_size
		val: u32(hpack_default_table_size)
	},
]

// consume processes as many complete frames as `buf` holds. Completed
// requests are appended to `reqs`; protocol-mandated replies (SETTINGS ack,
// PING ack, WINDOW_UPDATE, RST_STREAM, GOAWAY) are appended to `out`.
// Returns the bytes consumed and whether the connection must close (GOAWAY
// written or received) — a ConnHandler maps that straight to .done/.close.
pub fn (mut c ServerConn) consume(buf []u8, mut out []u8, mut reqs []Http2Request) (int, bool) {
	first := reqs.len
	c.retired = false
	c.clock = 0
	consumed, closing := c.consume_frames(buf, mut out, mut reqs)
	if c.retired && reqs.len > first {
		c.drop_retired(mut reqs, first)
	}
	return consumed, closing
}

// drop_retired takes out of reqs[first..] the requests whose stream ended
// after they completed, in the same burst (the client reset it). Nobody waits
// for their answer, and their headers and body may be another stream's by
// now: a retired StreamState goes to the next stream that opens.
fn (c &ServerConn) drop_retired(mut reqs []Http2Request, first int) {
	mut kept := first
	for i in first .. reqs.len {
		if c.streams.has(reqs[i].stream_id) {
			reqs[kept] = reqs[i]
			kept++
		}
	}
	unsafe {
		reqs.len = kept
	}
}

fn (mut c ServerConn) consume_frames(buf []u8, mut out []u8, mut reqs []Http2Request) (int, bool) {
	mut consumed := 0
	if !c.preface_seen {
		if buf.len < preface_tail.len {
			return 0, false
		}
		for i in 0 .. preface_tail.len {
			if buf[i] != preface_tail[i] {
				c.goaway(mut out, .protocol_error)
				return consumed, true
			}
		}
		consumed = preface_tail.len
		c.preface_seen = true
	}
	for {
		rest := buf.len - consumed
		if rest < frame_header_len {
			break
		}
		fh := parse_frame_header(unsafe { (&buf[consumed]).vbytes(rest) }) or {
			c.goaway(mut out, .internal_error)
			return consumed, true
		}
		if int(fh.length) > default_max_frame_size {
			// We never raise SETTINGS_MAX_FRAME_SIZE, so a bigger frame is a
			// peer error (§4.2) — and the ceiling on buffering one frame.
			c.goaway(mut out, .frame_size_error)
			return consumed, true
		}
		total := frame_header_len + int(fh.length)
		if rest < total {
			break // partial frame — the engine buffers the tail and re-calls
		}
		payload := if fh.length > 0 {
			unsafe { (&buf[consumed + frame_header_len]).vbytes(int(fh.length)) }
		} else {
			[]u8{}
		}
		if u8(fh.type_) > u8(FrameType.continuation) {
			if c.hdr_expecting {
				// A header block must be a contiguous frame sequence — even
				// unknown frame types cannot interleave (§4.3).
				c.goaway(mut out, .protocol_error)
				return consumed, true
			}
			consumed += total // unknown frame types MUST be ignored (§4.1)
			continue
		}
		code := c.frame(fh, payload, mut out, mut reqs)
		consumed += total
		if code != .no_error {
			c.goaway(mut out, code)
			return consumed, true
		}
	}
	return consumed, false
}

// frame dispatches one complete frame. Any code but .no_error is
// connection-fatal (consume answers with GOAWAY).
fn (mut c ServerConn) frame(fh FrameHeader, payload []u8, mut out []u8, mut reqs []Http2Request) ErrorCode {
	if c.hdr_expecting && fh.type_ != .continuation {
		return .protocol_error // a header block must be contiguous (§4.3)
	}
	match fh.type_ {
		.data {
			return c.on_data(fh, payload, mut out, mut reqs)
		}
		.headers {
			return c.on_headers(fh, payload, mut out, mut reqs)
		}
		.priority {
			if fh.stream_id == 0 {
				return .protocol_error
			}
			if payload.len != 5 {
				return .frame_size_error
			}
			dep := read_u32(payload, 0) & 0x7fffffff
			if dep == fh.stream_id {
				// A stream cannot depend on itself — stream error (§5.3.1).
				write_rst_stream(mut out, fh.stream_id, .protocol_error)
				c.release_stream(mut out, fh.stream_id)
			}
			return .no_error // deprecated scheme — parsed, otherwise ignored (§6.3)
		}
		.rst_stream {
			if fh.stream_id == 0 || fh.stream_id > c.last_stream {
				return .protocol_error // includes RST on an idle stream (§6.4)
			}
			if payload.len != 4 {
				return .frame_size_error
			}
			c.release_stream(mut out, fh.stream_id)
			return .no_error
		}
		.settings {
			return c.on_settings(fh, payload, mut out)
		}
		.push_promise {
			return .protocol_error // clients cannot push (§8.4)
		}
		.ping {
			if fh.stream_id != 0 {
				return .protocol_error
			}
			if payload.len != 8 {
				return .frame_size_error
			}
			if fh.flags & flag_ack == 0 {
				write_ping_ack(mut out, payload)
			}
			return .no_error
		}
		.goaway {
			if fh.stream_id != 0 {
				return .protocol_error // GOAWAY is connection-level only (§6.8)
			}
			if payload.len < 8 {
				return .frame_size_error
			}
			// A peer GOAWAY only forbids NEW streams from our side (we open
			// none — no push). Keep serving: in-flight streams finish, pings
			// still get acks, and the peer closes the TCP connection when it
			// is done (the engine reaps the EOF). Closing eagerly here turned
			// the peer's follow-up frames into TCP resets (§6.8).
			return .no_error
		}
		.window_update {
			return c.on_window_update(fh, payload, mut out)
		}
		.continuation {
			if !c.hdr_expecting || fh.stream_id != c.hdr_stream {
				return .protocol_error
			}
			if c.hdr_block.len + payload.len > max_header_block {
				return .enhance_your_calm
			}
			if payload.len > 0 {
				unsafe { c.hdr_block.push_many(&payload[0], payload.len) }
			}
			if fh.flags & flag_end_headers != 0 {
				return c.finish_header_block(mut out, mut reqs)
			}
			return .no_error
		}
	}
	return .no_error
}

fn (mut c ServerConn) on_headers(fh FrameHeader, payload []u8, mut out []u8, mut reqs []Http2Request) ErrorCode {
	if fh.stream_id == 0 || fh.stream_id & 1 == 0 {
		return .protocol_error // client streams are odd (§5.1.1)
	}
	mut off := 0
	mut end := payload.len
	if fh.flags & flag_padded != 0 {
		if payload.len < 1 {
			return .protocol_error
		}
		pad := int(payload[0])
		off = 1
		if off + pad > payload.len {
			return .protocol_error
		}
		end = payload.len - pad
	}
	c.hdr_trailers = false
	c.hdr_refused = false
	c.hdr_late = false
	c.hdr_malformed = false
	if fh.flags & flag_priority != 0 {
		if off + 5 > end {
			return .protocol_error
		}
		dep := read_u32(payload, off) & 0x7fffffff
		if dep == fh.stream_id {
			c.hdr_malformed = true // self-dependency — stream error (§5.3.1)
		}
		off += 5
	}
	if s := c.streams.get(fh.stream_id) {
		if s.remote_done {
			return .stream_closed // HEADERS on half-closed (remote) (§5.1)
		}
		// A second HEADERS on an open stream: trailers — only valid when the
		// block also closes the request side (§8.1).
		if fh.flags & flag_end_stream == 0 {
			return .protocol_error
		}
		c.hdr_trailers = true
	} else {
		if fh.stream_id <= c.last_stream {
			return .protocol_error // new stream ids must ascend (§5.1.1)
		}
		c.last_stream = fh.stream_id
		if c.streams.len >= max_concurrent_streams && !c.forget_rejected(mut out) {
			// The block still decodes below — HPACK state is connection-wide
			// (§4.3) — but the stream itself is refused.
			c.hdr_refused = true
		}
	}
	c.hdr_stream = fh.stream_id
	c.hdr_end_stream = fh.flags & flag_end_stream != 0
	c.hdr_block.clear()
	if end > off {
		unsafe { c.hdr_block.push_many(&payload[off], end - off) }
	}
	if fh.flags & flag_end_headers != 0 {
		return c.finish_header_block(mut out, mut reqs)
	}
	c.hdr_expecting = true
	return .no_error
}

// finish_header_block runs once END_HEADERS arrives: decompress, then either
// surface trailers-completion, refuse, or open the stream (and complete the
// request when END_STREAM rode the HEADERS).
// new_stream returns a StreamState for `stream_id`, reusing one from the
// free-list (its body/pending buffers retained, capacity intact) or allocating
// only when the free-list is empty. All fields are reset to the fresh-stream
// defaults; the caller fills headers/rejected/declared_len.
fn (mut c ServerConn) new_stream(stream_id u32) &StreamState {
	mut s := if c.free_streams.len > 0 {
		c.free_streams.pop()
	} else {
		mut fresh := &StreamState{}
		clear_buffer(mut fresh.body) // from here on it frees what it outgrows
		fresh
	}
	s.remote_done = false
	s.rejected = false
	s.declared_len = -1
	s.recv_window = i64(default_window_size)
	s.send_window = c.init_send_window
	s.pending_off = 0
	s.pending_end = false
	s.trailers_pending = false
	s.headers.clear()
	clear_buffer(mut s.pending)
	s.trailers.clear()
	s.hdr_bytes.clear()
	c.streams.put(stream_id, s)
	return s
}

// forget_rejected gives the place of the oldest stream that was reset, and
// whose client has not ended it since, to a new one. Its frames were dropped
// until now, however late they came; from here on they are an error. False when
// there is none.
@[noinline]
fn (mut c ServerConn) forget_rejected(mut out []u8) bool {
	mut oldest := u32(0)
	for i in 0 .. stream_slots {
		id := c.streams.ids[i]
		if id != 0 && (oldest == 0 || id < oldest) && c.streams.vals[i].rejected {
			oldest = id
		}
	}
	if oldest == 0 {
		return false
	}
	c.release_stream(mut out, oldest)
	return true
}

// release_stream retires a stream: its StreamState is reset and pushed to the
// free-list for reuse (NOT dropped — that leaks under `-gc none`), and the map
// entry removed. Any Http2Request still referencing the stream's headers/body
// must already have been served (the handler writes the response, which
// releases the stream — the request is done being read by then).
fn (mut c ServerConn) release_stream(mut out []u8, stream_id u32) {
	if mut s := c.streams.get(stream_id) {
		if s.body.len > 0 {
			c.release_body(mut out, stream_id, mut s)
		}
		s.headers.clear()
		c.parked -= s.pending.len
		clear_buffer(mut s.pending) // a large one is freed, not kept for the next stream
		s.trailers.clear()
		c.free_streams << s
		c.retired = true
	}
	c.streams.remove(stream_id)
}

// release_body is release_stream's part for a request that had a body, out of
// line: most have none. The stream leaves the table before the kept windows
// go out, since nothing may follow a stream's end.
@[noinline]
fn (mut c ServerConn) release_body(mut out []u8, stream_id u32, mut s StreamState) {
	c.drop_body(mut s)
	c.streams.remove(stream_id)
	if c.above_bound {
		c.return_windows(mut out)
	}
}

// drop_body gives a request's body back. Its buffer is kept for the next one,
// unless the streams keep more than max_held_bytes in all: then a large one
// is freed, or each stream would come to keep a buffer of the largest body.
fn (mut c ServerConn) drop_body(mut s StreamState) {
	c.body_held -= i64(s.body.len)
	if s.body.cap > kept_buffer_bytes && c.body_memory > max_held_bytes {
		c.body_memory -= i64(s.body.cap)
		clear_buffer(mut s.body)
	} else {
		unsafe {
			s.body.len = 0 // not clear(): it drops the block of a body the handler sliced
		}
	}
}

// answered drops the body of a request whose response is written, but still
// waits for the client's window: the client may be slow to open it.
fn (mut c ServerConn) answered(mut out []u8, mut s StreamState) {
	if s.body.len > 0 {
		c.drop_body(mut s)
		if c.above_bound {
			c.return_windows(mut out)
		}
	}
}

// return_windows follows every change of the bodies held. Above max_held_bytes
// one stream goes on until its request ends, and then the next: its window
// comes back, the others' stay kept. Back within the bound, all of them do.
@[noinline]
fn (mut c ServerConn) return_windows(mut out []u8) {
	c.clock = 0 // also called for a response, long after the last consume
	if c.body_held > max_held_bytes {
		c.above_bound = true
		if s := c.streams.get(c.goes_on) {
			if !s.remote_done && !s.rejected {
				return
			}
		}
		c.goes_on = c.may_go_on()
		if mut s := c.streams.get(c.goes_on) {
			s.return_window(mut out, c.goes_on)
			c.body_went_on(mut s)
		}
		return
	}
	c.above_bound = false
	c.goes_on = 0
	for i in 0 .. stream_slots {
		if c.streams.ids[i] != 0 {
			mut s := c.streams.vals[i]
			if !s.remote_done && !s.rejected {
				s.return_window(mut out, c.streams.ids[i])
				c.body_went_on(mut s)
			}
		}
	}
}

// body_went_on starts a stream's time again (limit_body_wait).
@[inline]
fn (mut c ServerConn) body_went_on(mut s StreamState) {
	if c.body_wait > 0 {
		s.body_at = c.now()
		s.body_mark = s.body.len
	}
}

// may_go_on picks the stream that goes on above max_held_bytes: of the
// requests still arriving, the one with the most of its body here, so the one
// that can still add the least. A stream that is open but has sent
// nothing is not it, and holds nobody up. One that pauses after it was picked
// does hold the others up until it goes on or is reset (by limit_body_wait at
// the latest, where there is one): giving its turn away would let a client bring every stream to max_body_bytes, one after another.
// 0 = none: complete requests alone pass the bound, and answering them is what
// makes room.
fn (c &ServerConn) may_go_on() u32 {
	mut complete := i64(0)
	mut most := 0
	mut id := u32(0)
	for i in 0 .. stream_slots {
		if c.streams.ids[i] == 0 {
			continue
		}
		s := c.streams.vals[i]
		if s.remote_done {
			complete += i64(s.body.len)
		} else if s.body.len > most {
			most = s.body.len
			id = c.streams.ids[i]
		}
	}
	return if complete > max_held_bytes { u32(0) } else { id }
}

// return_window brings the client's window on a stream back to full.
fn (mut s StreamState) return_window(mut out []u8, stream_id u32) {
	kept := i64(default_window_size) - s.recv_window
	if kept > 0 {
		write_window_update(mut out, stream_id, u32(kept))
		s.recv_window = i64(default_window_size)
	}
}

fn (mut c ServerConn) finish_header_block(mut out []u8, mut reqs []Http2Request) ErrorCode {
	c.hdr_expecting = false
	c.dec.decode_into(c.hdr_block, mut c.scratch_fields) or {
		return .compression_error // table state is unrecoverable (RFC 7541 §5.3)
	}
	stream_id := c.hdr_stream
	if c.hdr_trailers {
		if !valid_trailer_fields(c.scratch_fields) {
			// Pseudo-headers or connection-specific fields in trailers make
			// the request malformed (§8.1, §8.3) — stream error.
			write_rst_stream(mut out, stream_id, .protocol_error)
			c.release_stream(mut out, stream_id)
			return .no_error
		}
		// Trailers kept the HPACK state consistent; their fields are not
		// surfaced (v1) — they complete the request as END_STREAM does.
		c.complete_stream(stream_id, mut out, mut reqs)
		if c.above_bound {
			c.return_windows(mut out)
		}
		return .no_error
	}
	if c.hdr_refused {
		write_rst_stream(mut out, stream_id, .refused_stream)
		return .no_error
	}
	ok, declared := validate_request_fields(c.scratch_fields)
	malformed := c.hdr_malformed || !ok
	mut s := c.new_stream(stream_id)
	// Copy the decoded fields into the stream's own retained storage: the
	// scratch and the decoder's arena are overwritten by the next block, but
	// a request's headers must survive until it is served (and other streams
	// may decode meanwhile).
	s.store_headers(c.scratch_fields)
	refused := c.hdr_late || c.refuses(stream_id)
	s.rejected = malformed || refused
	s.declared_len = declared
	if s.rejected {
		// Malformed request (§8.3): a stream error, never surfaced. The
		// rejected stream state stays so the client's in-flight frames for it
		// drain quietly instead of escalating to a connection error. So with
		// one refused for a GOAWAY.
		write_rst_stream(mut out, stream_id, if malformed {
			ErrorCode.protocol_error
		} else {
			ErrorCode.refused_stream
		})
	}
	if c.hdr_end_stream {
		c.complete_stream(stream_id, mut out, mut reqs)
	} else if c.body_wait > 0 {
		c.awaits_body = true
		c.body_went_on(mut s)
	}
	return .no_error
}

// complete_stream ends a stream's request side: rejected streams and
// content-length violations are dropped, everything else surfaces as a
// complete request (the stream stays for the response to be written).
// store_headers copies a decoded block into the stream: the field bytes go to
// hdr_bytes, sized before the first copy so it never reallocates under the
// fields pointing into it, and each field is re-pointed at its copy. Both
// buffers are retained across the pooled StreamState's lives, so this
// allocates nothing in steady state, and frees what it outgrows.
fn (mut s StreamState) store_headers(fields []HeaderField) {
	mut total := 0
	for f in fields {
		total += f.name.len + f.value.len
	}
	if s.hdr_bytes.cap < total {
		unsafe { s.hdr_bytes.free() }
		s.hdr_bytes = []u8{cap: total}
	}
	if s.headers.cap < fields.len {
		unsafe { s.headers.free() }
		s.headers = []HeaderField{cap: fields.len}
	}
	for f in fields {
		name := s.hdr_copy(f.name)
		value := s.hdr_copy(f.value)
		s.headers << HeaderField{
			name:  name
			value: value
		}
	}
}

@[inline]
fn (mut s StreamState) hdr_copy(v string) string {
	if v.len == 0 {
		return ''
	}
	off := s.hdr_bytes.len
	core.append_str(mut s.hdr_bytes, v)
	return unsafe { tos(&s.hdr_bytes[off], v.len) }
}

fn (mut c ServerConn) complete_stream(stream_id u32, mut out []u8, mut reqs []Http2Request) {
	mut s := c.streams.get(stream_id) or { return }
	s.remote_done = true
	if s.rejected {
		c.release_stream(mut out, stream_id)
		return
	}
	if s.declared_len >= 0 && s.declared_len != i64(s.body.len) {
		// content-length must equal the DATA total (§8.1.1) — malformed.
		write_rst_stream(mut out, stream_id, .protocol_error)
		c.release_stream(mut out, stream_id)
		return
	}
	mut headers := unsafe { s.headers }
	mut body := unsafe { s.body }
	unsafe {
		// The stream's buffers free what they outgrow (clear_buffer): a
		// caller that appends to its request must not.
		headers.flags.clear(.noslices)
		body.flags.clear(.noslices)
	}
	reqs << Http2Request{
		stream_id: stream_id
		headers:   headers
		body:      body
	}
}

// validate_request_fields enforces the malformed-request rules of RFC 9113
// §8.2/§8.3 on a decoded request header list. Returns validity plus the
// declared content-length (-1 when absent).
fn validate_request_fields(fields []HeaderField) (bool, i64) {
	mut seen_regular := false
	mut method := ''
	mut n_method := 0
	mut n_scheme := 0
	mut n_path := 0
	mut n_authority := 0
	mut declared := i64(-1)
	for f in fields {
		if f.name.len == 0 {
			return false, -1
		}
		if f.name[0] == `:` {
			if seen_regular {
				return false, -1 // pseudo-header after a regular field (§8.3)
			}
			match f.name {
				':method' {
					n_method++
					method = f.value
				}
				':scheme' {
					n_scheme++
				}
				':path' {
					n_path++
					if f.value.len == 0 {
						return false, -1 // empty :path (§8.3.1)
					}
				}
				':authority' {
					n_authority++
				}
				else {
					return false, -1 // unknown or response pseudo-header (§8.3)
				}
			}
			continue
		}
		seen_regular = true
		if !valid_regular_field_name(f.name) {
			return false, -1
		}
		if f.name == 'te' && f.value != 'trailers' {
			return false, -1 // te may only carry 'trailers' (§8.2.2)
		}
		if f.name == 'content-length' {
			n := parse_content_length(f.value)
			if n < 0 {
				return false, -1
			}
			if declared >= 0 && declared != n {
				return false, -1 // differing duplicates (§8.1.1)
			}
			declared = n
		}
	}
	if n_method != 1 || n_authority > 1 {
		return false, -1
	}
	if method == 'CONNECT' {
		// CONNECT omits :scheme and :path and requires :authority (§8.5).
		if n_scheme != 0 || n_path != 0 || n_authority != 1 {
			return false, -1
		}
	} else if n_scheme != 1 || n_path != 1 {
		return false, -1 // exactly one of each (§8.3.1)
	}
	return true, declared
}

// valid_regular_field_name rejects uppercase (http2 field names are
// lowercase on the wire, §8.2) and the connection-specific fields that must
// not exist in http2 framing (§8.2.2).
fn valid_regular_field_name(name string) bool {
	for ch in name {
		if (ch >= `A` && ch <= `Z`) || ch == ` ` || ch == 0 {
			return false
		}
	}
	return match name {
		'connection', 'keep-alive', 'proxy-connection', 'transfer-encoding', 'upgrade' { false }
		else { true }
	}
}

// valid_trailer_fields: trailers carry only regular fields (§8.1).
fn valid_trailer_fields(fields []HeaderField) bool {
	for f in fields {
		if f.name.len == 0 || f.name[0] == `:` || !valid_regular_field_name(f.name) {
			return false
		}
	}
	return true
}

// parse_content_length parses a strictly-decimal content-length; -1 on
// anything else (signs, blanks, non-digits, absurd width).
fn parse_content_length(s string) i64 {
	if s.len == 0 || s.len > 18 {
		return -1
	}
	mut n := i64(0)
	for ch in s {
		if ch < `0` || ch > `9` {
			return -1
		}
		n = n * 10 + i64(ch - `0`)
	}
	return n
}

fn (mut c ServerConn) on_data(fh FrameHeader, payload []u8, mut out []u8, mut reqs []Http2Request) ErrorCode {
	if fh.stream_id == 0 {
		return .protocol_error
	}
	if !c.streams.has(fh.stream_id) {
		if fh.stream_id > c.last_stream {
			return .protocol_error // DATA on an idle stream (§5.1, §6.1)
		}
		return .stream_closed // DATA on a fully closed stream (§5.1)
	}
	mut s := c.streams.get(fh.stream_id) or { return .internal_error }
	if s.remote_done {
		return .stream_closed
	}
	flow := payload.len // padding counts toward flow control (§6.9.1)
	c.conn_recv_window -= i64(flow)
	s.recv_window -= i64(flow)
	if c.conn_recv_window < 0 || s.recv_window < 0 {
		return .flow_control_error
	}
	mut off := 0
	mut end := payload.len
	if fh.flags & flag_padded != 0 {
		if payload.len < 1 {
			return .protocol_error
		}
		pad := int(payload[0])
		off = 1
		if off + pad > payload.len {
			return .protocol_error
		}
		end = payload.len - pad
	}
	if !s.rejected {
		if s.body.len + (end - off) > max_body_bytes {
			return .enhance_your_calm // mirrors the h1 request-size ceiling
		}
		if end > off {
			c.body_memory -= i64(s.body.cap)
			unsafe { s.body.push_many(&payload[off], end - off) }
			c.body_memory += i64(s.body.cap)
			c.body_held += i64(end - off)
			if !c.above_bound || s.body.len - s.body_mark >= min_turn_progress {
				c.body_went_on(mut s)
			}
		}
	}
	// The connection's window always snaps back to full: it is every stream's,
	// so keeping it would stop the one that must go on. The stream's does while
	// the bodies held are within max_held_bytes.
	if flow > 0 {
		write_window_update(mut out, 0, u32(flow))
		c.conn_recv_window += i64(flow)
	}
	ends := fh.flags & flag_end_stream != 0
	if ends {
		c.complete_stream(fh.stream_id, mut out, mut reqs)
	}
	if c.body_held > max_held_bytes {
		c.return_windows(mut out)
	}
	if !ends && !s.rejected && (!c.above_bound || c.goes_on == fh.stream_id) {
		s.return_window(mut out, fh.stream_id)
	}
	return .no_error
}

fn (mut c ServerConn) on_settings(fh FrameHeader, payload []u8, mut out []u8) ErrorCode {
	if fh.stream_id != 0 {
		return .protocol_error
	}
	if fh.flags & flag_ack != 0 {
		if payload.len != 0 {
			return .frame_size_error
		}
		return .no_error
	}
	if payload.len % setting_len != 0 {
		return .frame_size_error
	}
	mut window_changed := false
	for pos := 0; pos < payload.len; pos += setting_len {
		st := read_setting(payload, pos)
		if st.id == setting_initial_window_size {
			if st.val > max_window {
				return .flow_control_error
			}
			delta := i64(st.val) - c.init_send_window
			c.init_send_window = i64(st.val)
			// §6.9.2: a changed initial window retroactively adjusts every
			// open stream's send window (it may go negative).
			for i in 0 .. stream_slots {
				if c.streams.ids[i] != 0 {
					mut s := c.streams.vals[i]
					s.send_window += delta
				}
			}
			window_changed = true
		} else if st.id == setting_max_frame_size {
			if st.val < u32(default_max_frame_size) || st.val > 16777215 {
				return .protocol_error
			}
			c.peer_max_frame = int(st.val)
		} else if st.id == setting_enable_push {
			if st.val > 1 {
				return .protocol_error
			}
		}
		// setting_header_table_size needs no action: this server's encoder
		// never indexes, so no encoder table exists to resize. Unknown
		// identifiers are ignored (§6.5.2).
	}
	write_settings_ack(mut out)
	if window_changed {
		// A grown initial window may have unparked response DATA (§6.9.2).
		c.streams.ids_into(mut c.iter_ids)
		for id in c.iter_ids {
			c.flush_pending(mut out, id)
		}
	}
	return .no_error
}

fn (mut c ServerConn) on_window_update(fh FrameHeader, payload []u8, mut out []u8) ErrorCode {
	if payload.len != 4 {
		return .frame_size_error
	}
	inc := read_u32(payload, 0) & 0x7fffffff
	if fh.stream_id == 0 {
		if inc == 0 {
			return .protocol_error
		}
		c.conn_send_window += i64(inc)
		if c.conn_send_window > i64(max_window) {
			return .flow_control_error
		}
		c.streams.ids_into(mut c.iter_ids)
		for id in c.iter_ids {
			c.flush_pending(mut out, id)
		}
		return .no_error
	}
	if fh.stream_id > c.last_stream {
		return .protocol_error // WINDOW_UPDATE on an idle stream (§5.1)
	}
	if inc == 0 {
		// Zero increment on a stream is a STREAM error (§6.9).
		write_rst_stream(mut out, fh.stream_id, .protocol_error)
		c.release_stream(mut out, fh.stream_id)
		return .no_error
	}
	if !c.streams.has(fh.stream_id) {
		return .no_error // stream already finished — stale update, ignore
	}
	mut s := c.streams.get(fh.stream_id) or { return .internal_error }
	s.send_window += i64(inc)
	if s.send_window > i64(max_window) {
		write_rst_stream(mut out, fh.stream_id, .flow_control_error)
		c.release_stream(mut out, fh.stream_id)
		return .no_error // stream-level error (§6.9.1), connection lives on
	}
	c.flush_pending(mut out, fh.stream_id)
	return .no_error
}

// abort_stream refuses or aborts a stream the server cannot serve: RST_STREAM
// with `code`, and the stream's state released. For composition layers that
// must shed a stream (e.g. a bridge over a saturated resource) — protocol
// violations are RSTed internally, this is the application-level escape.
pub fn (mut c ServerConn) abort_stream(mut out []u8, stream_id u32, code ErrorCode) {
	write_rst_stream(mut out, stream_id, code)
	c.release_stream(mut out, stream_id)
}

// write_response_headers appends the response HEADERS frame for `block` (an
// HPACK block built with the encode_* helpers — :status first, RFC 9113
// §8.3). A block wider than the peer's max frame size splits into
// CONTINUATIONs. end_stream=true finishes the response (no body follows).
pub fn (mut c ServerConn) write_response_headers(mut out []u8, stream_id u32, block []u8, end_stream bool) {
	es := if end_stream { flag_end_stream } else { u8(0) }
	if block.len <= c.peer_max_frame {
		write_frame_header(mut out, .headers, flag_end_headers | es, stream_id, block.len)
		out << block
	} else {
		write_frame_header(mut out, .headers, es, stream_id, c.peer_max_frame)
		unsafe { out.push_many(&block[0], c.peer_max_frame) }
		mut off := c.peer_max_frame
		for off < block.len {
			mut chunk := block.len - off
			mut flags := flag_end_headers
			if chunk > c.peer_max_frame {
				chunk = c.peer_max_frame
				flags = 0
			}
			write_frame_header(mut out, .continuation, flags, stream_id, chunk)
			unsafe { out.push_many(&block[off], chunk) }
			off += chunk
		}
	}
	if end_stream {
		c.release_stream(mut out, stream_id)
	}
}

// write_response_data appends the response body as DATA frames, respecting
// the connection and stream send windows and the peer's max frame size.
// Whatever the windows cannot take is parked in the stream's pending buffer
// and flushed as the peer's WINDOW_UPDATEs arrive (through consume). The
// last DATA frame carries END_STREAM and releases the stream state. If parking
// the rest would leave the connection holding more than max_parked_bytes
// (8 MiB) beside its largest response, none of `body` is sent: the stream is
// reset with ENHANCE_YOUR_CALM.
pub fn (mut c ServerConn) write_response_data(mut out []u8, stream_id u32, body []u8) {
	c.write_response_body(mut out, stream_id, body, true)
}

// write_response_body is write_response_data with the ending left to the
// caller: end_stream=false sends the body without END_STREAM and keeps the
// stream open, for the next part or for write_response_trailers.
pub fn (mut c ServerConn) write_response_body(mut out []u8, stream_id u32, body []u8, end_stream bool) {
	mut s := c.streams.get(stream_id) or { return }
	if body.len == 0 {
		if end_stream && s.pending_off < s.pending.len {
			s.pending_end = true // the end goes out with the last parked byte
			c.answered(mut out, mut s)
		} else if end_stream {
			write_data_header(mut out, stream_id, 0, true)
			c.release_stream(mut out, stream_id)
		}
		return
	}
	// Emit directly from `body` as far as the connection + stream send windows
	// and the peer's max frame size allow; only the UNSENT tail is copied into
	// `pending` (flushed on later WINDOW_UPDATEs). The common case — the whole
	// response fits the window — copies nothing (was: a full-body copy per
	// request, an unbounded churn source under `-gc none`).
	mut allow := c.conn_send_window
	if s.send_window < allow {
		allow = s.send_window
	}
	if c.out_limit > 0 && body.len > c.out_limit - out.len {
		// What `out` does not take waits, and what comes after it waits behind it.
		c.out_held = true
		if s.pending_off < s.pending.len || out.len >= c.out_limit {
			allow = 0
		} else if i64(c.out_limit - out.len) < allow {
			allow = i64(c.out_limit - out.len)
		}
	} else if s.pending_off < s.pending.len {
		allow = 0
	}
	mut sendable := body.len
	if i64(sendable) > allow {
		sendable = if allow > 0 { int(allow) } else { 0 }
		if !c.can_park(stream_id, body.len - sendable) {
			c.abort_stream(mut out, stream_id, .enhance_your_calm)
			return
		}
	}
	mut off := 0
	for off < sendable {
		mut chunk := sendable - off
		if chunk > c.peer_max_frame {
			chunk = c.peer_max_frame
		}
		last := off + chunk == body.len && end_stream
		write_data_header(mut out, stream_id, chunk, last)
		unsafe { out.push_many(&body[off], chunk) }
		off += chunk
		c.conn_send_window -= i64(chunk)
		s.send_window -= i64(chunk)
	}
	if off < body.len {
		c.drop_sent(mut s)
		unsafe { s.pending.push_many(&body[off], body.len - off) }
		c.parked += body.len - off
		s.pending_end = end_stream
		if end_stream {
			c.answered(mut out, mut s)
		}
	} else if end_stream {
		c.release_stream(mut out, stream_id)
	}
}

// drop_sent gives back what was sent of pending, once that is at least half of
// it, so a byte is moved once on average: a stream whose client leaves its last
// bytes waiting, or whose open body is written in pieces, would otherwise keep
// all it ever parked. A large buffer is replaced by one of the size left.
fn (mut c ServerConn) drop_sent(mut s StreamState) {
	rest := s.pending.len - s.pending_off
	if s.pending_off < rest || s.pending_off == 0 {
		return
	}
	c.parked -= s.pending_off
	unsafe {
		left := &u8(s.pending.data) + s.pending_off
		if s.pending.cap > kept_buffer_bytes {
			mut fresh := []u8{cap: rest}
			fresh.flags.set(.noslices)
			fresh.push_many(left, rest)
			s.pending.free()
			s.pending = fresh
		} else {
			vmemcpy(s.pending.data, left, rest)
			s.pending.len = rest
		}
	}
	s.pending_off = 0
}

// unsent is how many bytes of a stream's response DATA wait, for the client's
// windows or for limit_output. An open response is kept whole however much its
// caller writes: one that writes for as long as the client stays asks this
// first, and leaves out what a slow client has no room for.
//
// 0 is also the answer for a stream that is over: is_open tells the two apart.
// And it does not count what went to `out` already: a client that opens huge
// windows, and then stops reading its socket, has it at 0 while the server's own
// buffer fills, up to limit_output, or without one until the server closes the
// connection (core.max_pending_write_bytes). To write only when what came before
// has left the server, ask for a wake_on_flush (core.EventLoop).
pub fn (c &ServerConn) unsent(stream_id u32) int {
	s := c.streams.get(stream_id) or { return 0 }
	return s.pending.len - s.pending_off
}

// write_response_trailers ends an open response (write_response_body with
// end_stream=false) with a trailer header block, as HEADERS + END_STREAM. If
// part of the body is still parked on flow control, the block is copied and
// sent right after that DATA drains, so trailers never overtake the body.
pub fn (mut c ServerConn) write_response_trailers(mut out []u8, stream_id u32, block []u8) {
	mut s := c.streams.get(stream_id) or { return }
	if s.pending_off < s.pending.len {
		s.trailers.clear()
		s.trailers << block
		s.trailers_pending = true
		c.answered(mut out, mut s)
		return
	}
	c.write_response_headers(mut out, stream_id, block, true)
}

fn (mut c ServerConn) flush_pending(mut out []u8, stream_id u32) {
	mut s := c.streams.get(stream_id) or { return }
	for s.pending_off < s.pending.len {
		mut allow := c.conn_send_window
		if s.send_window < allow {
			allow = s.send_window
		}
		if allow <= 0 {
			// parked until a WINDOW_UPDATE reopens a window
			c.drop_sent(mut s)
			return
		}
		if c.out_limit > 0 && i64(c.out_limit - out.len) < allow {
			if out.len >= c.out_limit {
				c.out_held = true
				c.drop_sent(mut s)
				return
			}
			allow = i64(c.out_limit - out.len)
		}
		mut chunk := s.pending.len - s.pending_off
		if i64(chunk) > allow {
			chunk = int(allow)
		}
		if chunk > c.peer_max_frame {
			chunk = c.peer_max_frame
		}
		last := s.pending_off + chunk == s.pending.len && s.pending_end
		write_data_header(mut out, stream_id, chunk, last)
		unsafe { out.push_many(&s.pending[s.pending_off], chunk) }
		s.pending_off += chunk
		c.conn_send_window -= i64(chunk)
		s.send_window -= i64(chunk)
	}
	if s.pending_off == s.pending.len {
		if s.pending_end {
			c.release_stream(mut out, stream_id)
		} else if s.trailers_pending {
			// write_response_headers releases the stream (clearing s.trailers)
			// only after the block has been copied into out
			s.trailers_pending = false
			c.write_response_headers(mut out, stream_id, s.trailers, true)
		} else {
			c.drop_sent(mut s) // an open body: nothing of it waits
		}
	}
}
