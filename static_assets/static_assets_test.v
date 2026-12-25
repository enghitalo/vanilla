module static_assets

// Pure, socket-free tests — exactly vanilla's testing style: feed a raw request
// to respond() and assert the raw response. These pin down GitHub issue #19's
// acceptance criteria (application/wasm MIME, precompressed negotiation,
// immutable caching, SPA fallback, traversal safety, conditional GET).
import os
import time
import sync.stdatomic
import core
import http1_1.request_parser
import testkit

#include <sys/stat.h>
#include "@VMODROOT/core/libc_shim.h"

// A small built bundle written to a temp dir for the suite to serve.
const fixture_root = os.join_path(os.temp_dir(), 'vanilla_static_assets_fixture')

fn testsuite_begin() {
	if os.exists(fixture_root) {
		os.rmdir_all(fixture_root) or {}
	}
	os.mkdir_all(fixture_root) or { panic(err) }
	os.mkdir_all(os.join_path(fixture_root, 'assets')) or { panic(err) }

	write('index.html', '<!doctype html><title>app</title><script src=/app.abc123.js></script>')
	write('app.abc123.js', 'export const x = 1')
	write('app.abc123.js.br', 'BROTLI-APP-JS')
	write('app.abc123.js.gz', 'GZIP-APP-JS')
	write('styles.7f7f7f.css', 'body{margin:0}')
	os.write_file_array(os.join_path(fixture_root, 'core.9f3a1c.wasm'), [u8(0x00), `a`, `s`, `m`,
		0x01, 0x00, 0x00, 0x00]) or { panic(err) }
	write('core.9f3a1c.wasm.br', 'BROTLI-WASM')
	write('assets/logo.png', 'PNGDATA')
	// A file above the default sendfile threshold (256 KiB): on Linux this is
	// served disk-backed (sendfile path); elsewhere it is just preloaded. Either
	// way the bytes a client receives must be identical. A recognizable pattern
	// lets the tests verify the exact body.
	mut big := []u8{len: big_size}
	for i in 0 .. big.len {
		big[i] = u8(i & 0xff)
	}
	os.write_file_array(os.join_path(fixture_root, 'big.0a1b2c.wasm'), big) or { panic(err) }
}

const big_size = 512 * 1024

fn testsuite_end() {
	os.rmdir_all(fixture_root) or {}
}

fn write(rel string, content string) {
	os.write_file(os.join_path(fixture_root, rel), content) or { panic(err) }
}

fn server() AssetServer {
	return new(Config{ root: fixture_root }) or { panic(err) }
}

fn req(line string) []u8 {
	return (line + '\r\n\r\n').bytes()
}

// --- MIME table -------------------------------------------------------------

fn test_mime_type() {
	assert mime_type('core.9f3a1c.wasm') == 'application/wasm' // the hard blocker
	assert mime_type('app.js') == 'text/javascript; charset=utf-8'
	assert mime_type('app.mjs') == 'text/javascript; charset=utf-8'
	assert mime_type('app.css').starts_with('text/css')
	assert mime_type('index.html').starts_with('text/html')
	assert mime_type('data.json') == 'application/json'
	assert mime_type('app.js.map') == 'application/json'
	assert mime_type('site.webmanifest') == 'application/manifest+json'
	assert mime_type('logo.png') == 'image/png'
	assert mime_type('blob.bin') == 'application/octet-stream'
}

// --- hashed-asset detection -------------------------------------------------

fn test_glob_match_detects_hashed_assets() {
	assert glob_match('*.[hash].*', 'core.9f3a1c.wasm')
	assert glob_match('*.[hash].*', 'app.abc123.js')
	assert glob_match('*.[hash].*', 'styles.7f7f7f.css')
	// not hashed: no >=6-hex interior segment
	assert !glob_match('*.[hash].*', 'index.html')
	assert !glob_match('*.[hash].*', 'styles.min.css') // "min" is not a hash
	assert !glob_match('*.[hash].*', 'app.12345.js') // only 5 hex
}

// --- WASM + immutable caching -----------------------------------------------

fn test_serves_wasm_with_application_wasm() {
	resp := server().respond(req('GET /core.9f3a1c.wasm HTTP/1.1'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 200')
	assert resp.contains('Content-Type: application/wasm')
	assert resp.contains('Cache-Control: public, max-age=31536000, immutable')
}

fn test_hashed_css_is_immutable() {
	resp := server().respond(req('GET /styles.7f7f7f.css HTTP/1.1'))!.bytestr()
	assert resp.contains('Cache-Control: public, max-age=31536000, immutable')
}

// --- precompressed negotiation ----------------------------------------------

fn test_negotiates_brotli_when_accepted() {
	resp :=
		server().respond(req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br, gzip'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 200')
	assert resp.contains('Content-Encoding: br')
	assert resp.contains('Vary: Accept-Encoding')
	assert resp.contains('BROTLI-APP-JS') // the .br sibling bytes, not the source
}

fn test_falls_back_to_gzip_when_br_not_accepted() {
	resp := server().respond(req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: gzip'))!.bytestr()
	assert resp.contains('Content-Encoding: gzip')
	assert resp.contains('GZIP-APP-JS')
}

fn test_q_value_zero_disables_encoding() {
	// br is explicitly disabled (q=0) -> must pick gzip, not br
	resp :=
		server().respond(req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br;q=0, gzip'))!.bytestr()
	assert resp.contains('Content-Encoding: gzip')
	assert !resp.contains('Content-Encoding: br')
}

fn test_serves_raw_when_encoding_not_accepted() {
	resp := server().respond(req('GET /app.abc123.js HTTP/1.1'))!.bytestr()
	assert !resp.contains('Content-Encoding')
	assert resp.contains('export const x = 1') // identity source bytes
}

// --- HTML entrypoint + SPA fallback -----------------------------------------

fn test_index_html_is_no_cache() {
	resp := server().respond(req('GET / HTTP/1.1'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 200')
	assert resp.contains('Content-Type: text/html')
	assert resp.contains('Cache-Control: no-cache')
}

fn test_spa_fallback_for_client_route() {
	// deep link / refresh on a client route with no file -> serve index.html
	resp := server().respond(req('GET /users/42 HTTP/1.1'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 200')
	assert resp.contains('Content-Type: text/html')
	assert resp.contains('Cache-Control: no-cache')
}

fn test_missing_asset_looking_path_is_404_not_fallback() {
	// asset-looking 404s must NOT be masked by the SPA fallback
	resp := server().respond(req('GET /nope.9f3a1c.wasm HTTP/1.1'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 404')
}

fn test_nested_asset_served() {
	resp := server().respond(req('GET /assets/logo.png HTTP/1.1'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 200')
	assert resp.contains('Content-Type: image/png')
}

// --- security ---------------------------------------------------------------

fn test_path_traversal_refused() {
	resp := server().respond(req('GET /../../etc/passwd HTTP/1.1'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 404') || resp.starts_with('HTTP/1.1 400')
}

// --- conditional GET / ETag -------------------------------------------------

fn test_etag_conditional_get_returns_304() {
	s := server()
	etag := s.etag_for('core.9f3a1c.wasm')!
	resp := s.respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nIf-None-Match: ' + etag))!.bytestr()
	assert resp.starts_with('HTTP/1.1 304')
	assert resp.contains('ETag: ' + etag)
}

fn test_etag_wildcard_matches() {
	resp := server().respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nIf-None-Match: *'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 304')
}

fn test_stale_etag_serves_200() {
	resp :=
		server().respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nIf-None-Match: "deadbeef"'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 200')
}

// --- method + HEAD + Range --------------------------------------------------

fn test_method_not_allowed() {
	resp := server().respond(req('POST / HTTP/1.1'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 405')
	assert resp.contains('Allow: GET, HEAD')
}

fn test_head_returns_headers_without_body() {
	resp := server().respond(req('HEAD /core.9f3a1c.wasm HTTP/1.1'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 200')
	assert resp.contains('Content-Length: 8') // wasm magic is 8 bytes
	// nothing follows the header terminator
	idx := resp.index('\r\n\r\n') or { -1 }
	assert idx >= 0
	assert idx + 4 == resp.len
}

fn test_range_request_returns_206() {
	resp := server().respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nRange: bytes=0-3'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 206')
	assert resp.contains('Content-Range: bytes 0-3/8')
	assert resp.contains('Content-Length: 4')
}

// --- large (disk-backed / sendfile on Linux) assets -------------------------
//
// In a unit test no sendfile-capable worker is running, so respond_into() takes
// the read-fallback and produces the full bytes — letting us verify the body is
// correct (the same bytes sendfile would deliver in the live server).

fn full_response(resp []u8) (string, []u8) {
	s := resp.bytestr()
	if i := s.index('\r\n\r\n') {
		return s[..i], resp[i + 4..]
	}
	return s, []u8{}
}

fn test_large_asset_respond_returns_full_body() {
	resp := server().respond(req('GET /big.0a1b2c.wasm HTTP/1.1'))!
	headers, body := full_response(resp)
	assert headers.starts_with('HTTP/1.1 200')
	assert headers.contains('Content-Type: application/wasm')
	assert headers.contains('Content-Length: ${big_size}')
	assert headers.contains('Cache-Control: public, max-age=31536000, immutable')
	assert body.len == big_size
	assert body[0] == 0 && body[255] == 255 && body[256] == 0 // the i&0xff pattern
}

fn test_large_asset_respond_into_appends_full_body() {
	// No sendfile-capable worker in a test → respond_into reads the body into out.
	mut out := []u8{}
	server().respond_into(req('GET /big.0a1b2c.wasm HTTP/1.1'), mut out)!
	headers, body := full_response(out)
	assert headers.starts_with('HTTP/1.1 200')
	assert headers.contains('Content-Type: application/wasm')
	assert body.len == big_size
	assert body[1000] == u8(1000 & 0xff)
}

fn test_large_asset_head_has_no_body() {
	mut out := []u8{}
	server().respond_into(req('HEAD /big.0a1b2c.wasm HTTP/1.1'), mut out)!
	headers, body := full_response(out)
	assert headers.starts_with('HTTP/1.1 200')
	assert headers.contains('Content-Length: ${big_size}')
	assert body.len == 0
}

fn test_large_asset_etag_round_trips_304() {
	s := server()
	etag := s.etag_for('big.0a1b2c.wasm')!
	assert etag.len > 2 // quoted, non-empty
	resp := s.respond(req('GET /big.0a1b2c.wasm HTTP/1.1\r\nIf-None-Match: ' + etag))!.bytestr()
	assert resp.starts_with('HTTP/1.1 304')
}

fn test_large_asset_range() {
	resp := server().respond(req('GET /big.0a1b2c.wasm HTTP/1.1\r\nRange: bytes=10-13'))!
	headers, body := full_response(resp)
	assert headers.starts_with('HTTP/1.1 206')
	assert headers.contains('Content-Range: bytes 10-13/${big_size}')
	assert headers.contains('Content-Length: 4')
	assert body.len == 4
	assert body[0] == 10 && body[3] == 13 // the i&0xff pattern at offset 10
}

// --- conditional GET + Range edge cases (zero-copy slice parsing) ------------
//
// These pin the byte-scan etag_matches_slice / parse_range_slice parsers, which
// read straight off the request buffer with no per-request allocation. Range
// follows RFC 9110 §14 (#308): an end past the body is clamped, a range that
// cannot be satisfied gets a 416, and anything that is not one valid byte range
// is ignored (a 200).

fn test_etag_weak_validator_matches() {
	s := server()
	etag := s.etag_for('core.9f3a1c.wasm')!
	resp := s.respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nIf-None-Match: W/' + etag))!.bytestr()
	assert resp.starts_with('HTTP/1.1 304')
}

fn test_etag_list_matches_later_member() {
	s := server()
	etag := s.etag_for('core.9f3a1c.wasm')!
	resp :=
		s.respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nIf-None-Match: "nope", ' + etag))!.bytestr()
	assert resp.starts_with('HTTP/1.1 304')
}

fn test_etag_list_no_member_serves_200() {
	resp :=
		server().respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nIf-None-Match: "a", "b"'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 200')
}

fn test_range_suffix_returns_last_bytes() {
	// 8-byte asset; `-3` is the last 3 bytes (offsets 5..7).
	resp := server().respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nRange: bytes=-3'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 206')
	assert resp.contains('Content-Range: bytes 5-7/8')
	assert resp.contains('Content-Length: 3')
}

fn test_range_open_ended_runs_to_eof() {
	resp := server().respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nRange: bytes=5-'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 206')
	assert resp.contains('Content-Range: bytes 5-7/8')
	assert resp.contains('Content-Length: 3')
}

fn test_range_multi_dash_falls_through_to_200() {
	// More than one '-' is not a single range → serve the full 200, not a 206.
	resp := server().respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nRange: bytes=0-1-2'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 200')
}

fn test_range_wrong_unit_falls_through_to_200() {
	resp := server().respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nRange: items=0-3'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 200')
}

// A start past the end of the body (8-byte asset) is unsatisfiable: a 416
// with the body's length, no body, and no ETag, Cache-Control or Vary (#308;
// it was ignored for a 200). The same bytes through respond_into.
fn test_range_unsatisfiable_gets_416() {
	s := server()
	want := 'HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */8\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n'
	for rng in ['bytes=900-1000', 'bytes=8-', 'bytes=8-8', 'bytes=-0'] {
		r := req('GET /core.9f3a1c.wasm HTTP/1.1\r\nRange: ' + rng)
		assert s.respond(r)!.bytestr() == want, rng
		mut out := []u8{}
		s.respond_into(r, mut out)!
		assert out.bytestr() == want, rng
	}
}

// A number past i64 saturates instead of wrapping (2^64 would wrap to offset
// 0): as a start it is past the end, a 416 (#308; it was ignored for a 200),
// and as an end or a suffix it takes the whole body.
fn test_range_absurd_number_saturates() {
	s := server()
	resp :=
		s.respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nRange: bytes=18446744073709551616-'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 416 Range Not Satisfiable\r\n')
	assert resp.contains('\r\nContent-Range: bytes */8\r\n')
	for rng in ['bytes=0-18446744073709551615', 'bytes=-18446744073709551616'] {
		whole := s.respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nRange: ' + rng))!
		assert whole.bytestr().starts_with('HTTP/1.1 206'), rng
		assert header_value(whole, 'Content-Range') == 'bytes 0-7/8', rng
		assert body_of(whole) == [u8(0x00), `a`, `s`, `m`, 0x01, 0x00, 0x00, 0x00], rng
	}
	// A LAST below its FIRST is not a valid range, saturated or not: ignored.
	resp2 :=
		s.respond(req('GET /core.9f3a1c.wasm HTTP/1.1\r\nRange: bytes=18446744073709551616-0'))!.bytestr()
	assert resp2.starts_with('HTTP/1.1 200')
}

// range_of is parse_range_slice as a string: `start-end` for a satisfiable
// range, else the outcome's name. The spec sits inside a larger buffer, with
// digits after it, so a parser reading outside its slice shows.
fn range_of(spec string, size i64) string {
	buf := ('Range: ' + spec + '77').bytes()
	kind, s, e := parse_range_slice(buf, request_parser.Slice{ start: 7, len: spec.len }, size)
	return if kind == .satisfiable { '${s}-${e}' } else { '${kind}' }
}

// On an 18-byte body. RFC 9110 §14.1.2: a LAST at or past the end, or none,
// runs to the last byte (#308), and a SUFFIX longer than the body is all of it.
fn test_parse_range_slice() {
	assert range_of('bytes=0-3', 18) == '0-3'
	assert range_of('bytes=7-11', 18) == '7-11'
	assert range_of('bytes=4-4', 18) == '4-4'
	assert range_of('bytes=7-1000', 18) == '7-17'
	assert range_of('bytes=0-17', 18) == '0-17'
	assert range_of('bytes=0-18', 18) == '0-17'
	assert range_of('bytes=10-', 18) == '10-17' // open-ended
	assert range_of('bytes=17-', 18) == '17-17'
	assert range_of('bytes=-3', 18) == '15-17' // suffix: the last 3 bytes
	assert range_of('bytes=-18', 18) == '0-17'
	assert range_of('bytes=-100', 18) == '0-17'
	assert range_of('bytes=007-011', 18) == '7-11' // leading zeros are digits
}

// RFC 9110 §14.1.2: unsatisfiable are a FIRST at or past the end, so any
// FIRST on an empty body, and a SUFFIX of 0.
fn test_parse_range_slice_unsatisfiable() {
	assert range_of('bytes=900-1000', 18) == 'unsatisfiable'
	assert range_of('bytes=18-', 18) == 'unsatisfiable'
	assert range_of('bytes=18-30', 18) == 'unsatisfiable'
	assert range_of('bytes=-0', 18) == 'unsatisfiable'
	assert range_of('bytes=0-', 0) == 'unsatisfiable'
	assert range_of('bytes=0-0', 0) == 'unsatisfiable'
	assert range_of('bytes=-0', 0) == 'unsatisfiable'
}

// A SUFFIX above 0 on an empty body is satisfiable (RFC 9110 §14.1.2) but
// selects no byte a 206 could carry, so it is ignored: a 200 with the empty
// body (§14.2 lets a server ignore Range on an empty representation).
fn test_parse_range_slice_suffix_on_empty_body_is_ignored() {
	assert range_of('bytes=-5', 0) == 'ignore'
	assert range_of('bytes=-1', 0) == 'ignore'
	assert range_of('bytes=-99999999999999999999999', 0) == 'ignore'
	assert range_of('bytes=-1', 1) == '0-0' // one byte is enough for a 206
}

// Not one valid byte range: ignored, so the caller serves a 200. LAST below
// FIRST, another unit (the unit is matched lowercase), more than one range, a
// side that is not all digits (until #308 its leading digits were read, so
// `bytes= 7-9` was served as bytes 0-9), no number at all.
fn test_parse_range_slice_ignores_invalid_specs() {
	for spec in ['bytes=900-100', 'bytes=9-3', 'items=0-9', 'Bytes=0-9', 'bytes=0-99-100',
		'bytes=0-1,5-6', 'bytes=0-1,5', 'bytes=-1,-2', 'bytes=0-0,-1', 'bytes=-', 'bytes=', 'bytes=5',
		'bytes=a-b', 'bytes=5x-10', 'bytes=0-9x', 'bytes= 7-9', 'bytes=7 -9', 'bytes=-x', '-5',
		'', 'bytes'] {
		assert range_of(spec, 18) == 'ignore', spec
	}
	assert range_of('bytes=5-2', 0) == 'ignore' // invalid comes first, even on an empty body
}

// RFC 9110 §14.1.2: a recipient expects numbers of any length. Past max_i64
// a position saturates instead of wrapping (2^64 would wrap to offset 0).
fn test_parse_range_slice_saturates_huge_numbers() {
	assert range_of('bytes=18446744073709551616-', 18) == 'unsatisfiable'
	assert range_of('bytes=99999999999999999999999-99999999999999999999999', 18) == 'unsatisfiable'
	assert range_of('bytes=0-18446744073709551615', 18) == '0-17'
	assert range_of('bytes=-18446744073709551616', 18) == '0-17'
	assert range_of('bytes=18446744073709551616-0', 18) == 'ignore' // LAST < FIRST
	dec := '9223372036854775807 9223372036854775808 922337203685477580 0'.bytes()
	assert parse_dec_window(dec, 0, 19) == max_i64
	assert parse_dec_window(dec, 20, 39) == max_i64
	assert parse_dec_window(dec, 40, 58) == 922337203685477580
	assert parse_dec_window(dec, 59, 60) == 0
	assert parse_dec_window(dec, 3, 3) == -1 // empty window
	assert parse_dec_window(dec, 17, 21) == -1 // `07 9`: not all digits
}

// A LAST at or past the end of the body runs to its last byte (#308; it was
// ignored for a 200 with the whole body), and so does a SUFFIX longer than
// the body. In RAM and disk-backed alike, through respond and respond_into.
fn test_range_end_past_the_body_is_clamped() {
	s := server()
	e_js := s.etag_for('app.abc123.js')!
	clamped := 'HTTP/1.1 206 Partial Content\r\nContent-Type: text/javascript; charset=utf-8\r\nContent-Range: bytes 7-17/18\r\nContent-Length: 11\r\nAccept-Ranges: bytes\r\nETag: ${e_js}\r\nCache-Control: public, max-age=31536000, immutable\r\nVary: Accept-Encoding\r\nConnection: keep-alive\r\n\r\nconst x = 1'
	r := req('GET /app.abc123.js HTTP/1.1\r\nRange: bytes=7-1000')
	assert s.respond(r)!.bytestr() == clamped
	mut out := []u8{}
	s.respond_into(r, mut out)!
	assert out.bytestr() == clamped
	for rng in ['bytes=0-17', 'bytes=0-99', 'bytes=0-', 'bytes=-18', 'bytes=-100'] {
		whole := s.respond(req('GET /app.abc123.js HTTP/1.1\r\nRange: ' + rng))!
		assert whole.bytestr().starts_with('HTTP/1.1 206 Partial Content\r\n'), rng
		assert header_value(whole, 'Content-Range') == 'bytes 0-17/18', rng
		assert header_value(whole, 'Content-Length') == '18', rng
		assert body_of(whole).bytestr() == 'export const x = 1', rng
	}
	big_req := req('GET /big.0a1b2c.wasm HTTP/1.1\r\nRange: bytes=524000-9999999')
	big := s.respond(big_req)!
	assert header_value(big, 'Content-Range') == 'bytes 524000-524287/${big_size}'
	assert header_value(big, 'Content-Length') == '288'
	mut want := []u8{}
	for i in 524000 .. big_size {
		want << u8(i & 0xff)
	}
	assert body_of(big) == want
	out.clear()
	s.respond_into(big_req, mut out)!
	assert out == big
}

// A disk-backed body gets the same 416, and respond_into appends it after
// what `out` already holds (a pipelined response before it).
fn test_range_unsatisfiable_disk_backed_and_appended() {
	s := server()
	want := 'HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */${big_size}\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n'
	r := req('GET /big.0a1b2c.wasm HTTP/1.1\r\nRange: bytes=${big_size}-')
	assert s.respond(r)!.bytestr() == want
	earlier := 'HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n'
	mut out := earlier.bytes()
	s.respond_into(r, mut out)!
	assert out.bytestr() == earlier + want
}

// Range is evaluated after If-None-Match (RFC 9110 §13.2.2), which is
// compared with the identity ETag alone, as for a 206: a current identity
// copy gets its 304, even when the range would get a 416, and a current br
// copy does not. An If-Range that is not the identity ETag ignores the Range,
// unsatisfiable or not (§13.1.5).
fn test_range_unsatisfiable_with_preconditions() {
	s := server()
	e_id := s.etag_for('app.abc123.js')!
	e_br := header_value(s.respond(req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br'))!,
		'ETag')
	unsat := 'GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br\r\nRange: bytes=900-1000'
	want_416 := 'HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */18\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n'
	assert s.respond(req(unsat))!.bytestr() == want_416
	nm := s.respond(req(unsat + '\r\nIf-None-Match: ' + e_id))!.bytestr()
	assert nm == 'HTTP/1.1 304 Not Modified\r\nETag: ${e_id}\r\nCache-Control: public, max-age=31536000, immutable\r\nVary: Accept-Encoding\r\nConnection: keep-alive\r\n\r\n'
	// Neither a stale ETag nor the br one validates a range of the identity bytes.
	for tag in ['"deadbeefdeadbeef"', e_br] {
		assert s.respond(req(unsat + '\r\nIf-None-Match: ' + tag))!.bytestr() == want_416, tag
	}
	// If-Range: the identity ETag lets the Range apply; anything else ignores it,
	// and the request is served as without one: negotiated, validated.
	assert s.respond(req(unsat + '\r\nIf-Range: ' + e_id))!.bytestr() == want_416
	ignored := unsat + '\r\nIf-Range: "deadbeefdeadbeef"'
	full := s.respond(req(ignored))!
	assert full.bytestr().starts_with('HTTP/1.1 200')
	assert header_value(full, 'Content-Encoding') == 'br'
	assert body_of(full).bytestr() == 'BROTLI-APP-JS'
	assert s.respond(req(ignored + '\r\nIf-None-Match: ' + e_br))!.bytestr().starts_with('HTTP/1.1 304')
	mut out := []u8{}
	s.respond_into(req(ignored), mut out)!
	assert out == full
}

// RFC 9110 §14.2 defines range handling for GET only: a HEAD with a Range,
// whatever it asks for, gets exactly the plain HEAD response, in RAM and
// disk-backed alike.
fn test_head_ignores_range() {
	s := server()
	for path in ['/app.abc123.js', '/big.0a1b2c.wasm'] {
		plain := s.respond(req('HEAD ${path} HTTP/1.1'))!
		assert plain.bytestr().starts_with('HTTP/1.1 200 OK\r\n'), path
		assert body_of(plain).len == 0, path
		for rng in ['bytes=0-3', 'bytes=10-100000000', 'bytes=-3', 'bytes=900000-', 'bytes=-0',
			'bytes=9-3', 'bytes=0-1,5-6', 'items=0-4'] {
			r := req('HEAD ${path} HTTP/1.1\r\nRange: ' + rng)
			assert s.respond(r)! == plain, '${path} ${rng}'
			mut out := []u8{}
			s.respond_into(r, mut out)!
			assert out == plain, '${path} ${rng}'
		}
	}
}

// An empty body: any FIRST and a SUFFIX of 0 are unsatisfiable (416 with
// length 0); a SUFFIX above 0, and an invalid spec, are ignored: the GET gets
// the plain 200 of the empty file, byte for byte.
fn test_range_on_an_empty_body() {
	dir := fd_dir('empty_body')
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'empty.txt'), '') or { panic(err) }
	s := new(Config{ root: dir }) or { panic(err) }
	plain := s.respond(req('GET /empty.txt HTTP/1.1'))!
	assert plain.bytestr().starts_with('HTTP/1.1 200 OK\r\n')
	assert header_value(plain, 'Content-Length') == '0'
	want_416 := 'HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */0\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n'
	for rng in ['bytes=0-', 'bytes=0-0', 'bytes=-0'] {
		assert s.respond(req('GET /empty.txt HTTP/1.1\r\nRange: ' + rng))!.bytestr() == want_416, rng
	}
	for rng in ['bytes=-5', 'bytes=-1', 'bytes=5-2'] {
		assert s.respond(req('GET /empty.txt HTTP/1.1\r\nRange: ' + rng))! == plain, rng
	}
}

// --- url_prefix mount -------------------------------------------------------

fn mounted_server() AssetServer {
	return new(Config{ root: fixture_root, url_prefix: '/static/' }) or { panic(err) }
}

fn test_url_prefix_serves_under_mount() {
	// The same bundle, mounted at /static/: the prefix is stripped before keying.
	resp := mounted_server().respond(req('GET /static/app.abc123.js HTTP/1.1'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 200')
	assert resp.contains('export const x = 1')
}

fn test_url_prefix_negotiates_under_mount() {
	// Precompressed negotiation still works through the mount.
	resp :=
		mounted_server().respond(req('GET /static/app.abc123.js HTTP/1.1\r\nAccept-Encoding: br'))!.bytestr()
	assert resp.contains('Content-Encoding: br')
	assert resp.contains('BROTLI-APP-JS')
}

fn test_url_prefix_path_outside_mount_is_404() {
	// A path that does not start with the mount prefix is not owned by this server.
	resp := mounted_server().respond(req('GET /app.abc123.js HTTP/1.1'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 404')
}

fn test_url_prefix_traversal_still_blocked() {
	// `..` under the mount is still refused (cannot escape via the prefix).
	resp := mounted_server().respond(req('GET /static/../core.9f3a1c.wasm HTTP/1.1'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 404')
}

fn test_no_prefix_default_still_serves_at_root() {
	// Regression: default (no url_prefix) serves at the root exactly as before.
	resp := server().respond(req('GET /app.abc123.js HTTP/1.1'))!.bytestr()
	assert resp.starts_with('HTTP/1.1 200')
}

// --- per-representation ETags, 304 with Vary, exact 206 ---------------------

fn header_value(resp []u8, name string) string {
	head, _ := full_response(resp)
	for line in head.split('\r\n') {
		if line.to_lower().starts_with(name.to_lower() + ': ') {
			return line[name.len + 2..]
		}
	}
	return ''
}

fn test_each_representation_has_its_own_etag() {
	s := server()
	ident := s.respond(req('GET /app.abc123.js HTTP/1.1'))!
	br := s.respond(req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br'))!
	gz := s.respond(req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: gzip'))!
	e_id := header_value(ident, 'ETag')
	e_br := header_value(br, 'ETag')
	e_gz := header_value(gz, 'ETag')
	assert e_id.len == 18 && e_br.len == 18 && e_gz.len == 18
	assert e_id != e_br && e_id != e_gz && e_br != e_gz
	assert e_id == s.etag_for('app.abc123.js')!
}

fn test_304_uses_the_negotiated_representation_and_carries_vary() {
	s := server()
	br := s.respond(req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br'))!
	e_br := header_value(br, 'ETag')
	nm := s.respond(req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br\r\nIf-None-Match: ' +
		e_br))!.bytestr()
	assert nm == 'HTTP/1.1 304 Not Modified\r\nETag: ${e_br}\r\nCache-Control: public, max-age=31536000, immutable\r\nVary: Accept-Encoding\r\nConnection: keep-alive\r\n\r\n'
	// The identity ETag does not validate the br representation.
	e_id := s.etag_for('app.abc123.js')!
	full := s.respond(req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br\r\nIf-None-Match: ' +
		e_id))!.bytestr()
	assert full.starts_with('HTTP/1.1 200')
	assert full.contains('Content-Encoding: br')
	// A non-negotiable asset's 304 has no Vary; respond_into gives the same bytes.
	e_css := s.etag_for('styles.7f7f7f.css')!
	mut out := []u8{}
	s.respond_into(req('GET /styles.7f7f7f.css HTTP/1.1\r\nIf-None-Match: ' + e_css), mut out)!
	assert out.bytestr() == 'HTTP/1.1 304 Not Modified\r\nETag: ${e_css}\r\nCache-Control: public, max-age=31536000, immutable\r\nConnection: keep-alive\r\n\r\n'
}

fn test_206_bytes_are_exact() {
	s := server()
	// Small (in RAM) and large (disk-backed on Linux) identity bodies.
	e_small := s.etag_for('app.abc123.js')!
	// RFC 9110 §15.3.7: the Cache-Control and Vary a 200 would carry.
	small_want := 'HTTP/1.1 206 Partial Content\r\nContent-Type: text/javascript; charset=utf-8\r\nContent-Range: bytes 7-11/18\r\nContent-Length: 5\r\nAccept-Ranges: bytes\r\nETag: ${e_small}\r\nCache-Control: public, max-age=31536000, immutable\r\nVary: Accept-Encoding\r\nConnection: keep-alive\r\n\r\nconst'
	// A Range ignores Accept-Encoding: it is always a range of the identity bytes.
	small_req := req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br\r\nRange: bytes=7-11')
	assert s.respond(small_req)!.bytestr() == small_want
	mut out := []u8{}
	s.respond_into(small_req, mut out)!
	assert out.bytestr() == small_want

	e_big := s.etag_for('big.0a1b2c.wasm')!
	big_req := req('GET /big.0a1b2c.wasm HTTP/1.1\r\nRange: bytes=1000-1999')
	big_head := 'HTTP/1.1 206 Partial Content\r\nContent-Type: application/wasm\r\nContent-Range: bytes 1000-1999/${big_size}\r\nContent-Length: 1000\r\nAccept-Ranges: bytes\r\nETag: ${e_big}\r\nCache-Control: public, max-age=31536000, immutable\r\nConnection: keep-alive\r\n\r\n'
	mut want := big_head.bytes()
	for i in 1000 .. 2000 {
		want << u8(i & 0xff)
	}
	assert s.respond(big_req)! == want
	out.clear()
	s.respond_into(big_req, mut out)!
	assert out == want

	// The entrypoint's policy, and no Vary: index.html has no encoded sibling.
	idx := s.respond(req('GET /index.html HTTP/1.1\r\nRange: bytes=0-8'))!
	assert idx.bytestr().starts_with('HTTP/1.1 206')
	assert header_value(idx, 'Cache-Control') == 'no-cache'
	assert header_value(idx, 'Vary') == ''
}

fn test_if_range() {
	s := server()
	e_id := s.etag_for('app.abc123.js')!
	e_br := header_value(s.respond(req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br'))!,
		'ETag')
	ranged := 'GET /app.abc123.js HTTP/1.1\r\nRange: bytes=0-5\r\nIf-Range: '
	// The identity ETag, exactly: the Range is served.
	for tag in [e_id, e_id + ' \t'] {
		part := s.respond(req(ranged + tag))!
		assert part.bytestr().starts_with('HTTP/1.1 206')
		assert body_of(part).bytestr() == 'export'
	}
	// RFC 9110 §13.1.5: anything else ignores the Range and serves the whole
	// representation: a stale ETag, the right one made weak (strong comparison),
	// another representation's ETag, an HTTP-date (no Last-Modified is sent).
	for tag in ['"deadbeefdeadbeef"', 'W/' + e_id, e_br, 'Wed, 21 Oct 2015 07:28:00 GMT'] {
		full := s.respond(req(ranged + tag))!
		assert full.bytestr().starts_with('HTTP/1.1 200'), tag
		assert body_of(full).bytestr() == 'export const x = 1'
		mut out := []u8{}
		s.respond_into(req(ranged + tag), mut out)!
		assert out == full
	}
	// An ignored Range leaves the request as it would be without one: the
	// representation is negotiated, and If-None-Match validates it.
	enc := 'GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br\r\nRange: bytes=0-5\r\nIf-Range: "deadbeefdeadbeef"'
	r := s.respond(req(enc))!
	assert r.bytestr().starts_with('HTTP/1.1 200')
	assert header_value(r, 'Content-Encoding') == 'br'
	assert body_of(r).bytestr() == 'BROTLI-APP-JS'
	assert s.respond(req(enc + '\r\nIf-None-Match: ' + e_br))!.bytestr().starts_with('HTTP/1.1 304')
	// If-None-Match comes first (RFC 9110 §13.2.2): a matching one is a 304.
	nm := s.respond(req(ranged + e_id + '\r\nIf-None-Match: ' + e_id))!
	assert nm.bytestr().starts_with('HTTP/1.1 304')
	// Without a Range, If-Range is ignored.
	assert s.respond(req('GET /app.abc123.js HTTP/1.1\r\nIf-Range: "deadbeefdeadbeef"'))! == s.respond(req('GET /app.abc123.js HTTP/1.1'))!
	// The same for a disk-backed body (on Linux).
	e_big := s.etag_for('big.0a1b2c.wasm')!
	big := 'GET /big.0a1b2c.wasm HTTP/1.1\r\nRange: bytes=10-13\r\nIf-Range: '
	big_part := s.respond(req(big + e_big))!
	assert big_part.bytestr().starts_with('HTTP/1.1 206')
	assert body_of(big_part).len == 4
	big_full := s.respond(req(big + '"deadbeefdeadbeef"'))!
	assert big_full.bytestr().starts_with('HTTP/1.1 200')
	assert body_of(big_full).len == big_size
}

fn test_range_if_none_match_uses_the_identity_etag() {
	s := server()
	e_id := s.etag_for('app.abc123.js')!
	e_br := header_value(s.respond(req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br'))!,
		'ETag')
	// A Range selects the identity bytes whatever Accept-Encoding says, and RFC
	// 9110 evaluates If-None-Match before Range: against the identity ETag.
	ranged := 'GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br\r\nRange: bytes=0-5\r\nIf-None-Match: '
	nm := s.respond(req(ranged + e_id))!.bytestr()
	assert nm == 'HTTP/1.1 304 Not Modified\r\nETag: ${e_id}\r\nCache-Control: public, max-age=31536000, immutable\r\nVary: Accept-Encoding\r\nConnection: keep-alive\r\n\r\n'
	mut out := []u8{}
	s.respond_into(req(ranged + e_id), mut out)!
	assert out.bytestr() == nm
	// The br ETag does not validate a range of the identity bytes.
	part := s.respond(req(ranged + e_br))!
	assert part.bytestr().starts_with('HTTP/1.1 206')
	assert header_value(part, 'ETag') == e_id
	assert body_of(part).bytestr() == 'export'
	// A Range that does not apply is ignored: the negotiated representation is
	// validated and served as without one. Here it is not a valid range (a
	// LAST below its FIRST); an unsatisfiable one applies and gets a 416 (#308,
	// test_range_unsatisfiable_with_preconditions).
	ignored := 'GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: br\r\nRange: bytes=9-3\r\nIf-None-Match: '
	assert s.respond(req(ignored + e_br))!.bytestr().starts_with('HTTP/1.1 304')
	full := s.respond(req(ignored + e_id))!
	assert full.bytestr().starts_with('HTTP/1.1 200')
	assert header_value(full, 'Content-Encoding') == 'br'
}

fn test_disk_backed_etag_is_stable_across_replicas() {
	// Two copies of one file, as two replicas (or a restart over another
	// overlay mount) see it: the same bytes and mtime, another inode and ctime.
	a_dir := fd_dir('replica_a')
	b_dir := fd_dir('replica_b')
	defer {
		os.rmdir_all(a_dir) or {}
		os.rmdir_all(b_dir) or {}
	}
	big := pattern(40 * 1024, 19)
	mtime := i64(1_700_000_000)
	for dir in [a_dir, b_dir] {
		path := os.join_path(dir, 'f.bin')
		os.write_file_array(path, big) or { panic(err) }
		os.utime(path, mtime, mtime) or { panic(err) }
	}
	$if !windows {
		assert os.stat(os.join_path(a_dir, 'f.bin'))!.inode != os.stat(os.join_path(b_dir,
			'f.bin'))!.inode
	}
	a := new(Config{ root: a_dir, sendfile_min_bytes: fd_threshold })!
	b := new(Config{ root: b_dir, sendfile_min_bytes: fd_threshold })!
	$if linux || macos || windows {
		assert !snap_of(a, 'f.bin', slot_identity).in_memory // disk-backed: not hashed from the bytes
	}
	assert a.etag_for('f.bin')! == b.etag_for('f.bin')!
	$if linux || macos || windows {
		// ... but from size and mtime, so another mtime is another ETag.
		os.utime(os.join_path(b_dir, 'f.bin'), mtime + 1, mtime + 1)!
		b2 := new(Config{ root: b_dir, sendfile_min_bytes: fd_threshold })!
		assert b2.etag_for('f.bin')! != a.etag_for('f.bin')!
	}
}

fn test_disk_backed_file_truncated_in_place_stays_framed() {
	dir := fd_dir('truncated')
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'f.bin')
	a := pattern(40 * 1024, 20)
	os.write_file_array(path, a) or { panic(err) }
	s := new(Config{ root: dir, sendfile_min_bytes: fd_threshold })!
	// Truncated in place (same inode) under a snapshot that does not follow the
	// disk: the Content-Length it promises stays true, the lost tail is zeros.
	os.write_file_array(path, a[..1000]) or { panic(err) }
	r := get(s, '/f.bin')
	assert header_value(r, 'Content-Length') == '${a.len}'
	body := body_of(r)
	assert body.len == a.len
	$if linux || macos || windows {
		assert body[..1000] == a[..1000]
		assert body[1000..].all(it == 0)
	} $else {
		assert body == a // kept in RAM since new()
	}
	mut out := []u8{}
	s.respond_into(req('GET /f.bin HTTP/1.1\r\nRange: bytes=30000-30999'), mut out)!
	assert header_value(out, 'Content-Length') == '1000'
	assert body_of(out).len == 1000
}

// --- follow_disk -------------------------------------------------------------
//
// Each test serves its own temp dir. revalidate_ms: 0 (a stat on every request)
// unless noted, so every request sees the file as it is on disk.

const fd_threshold = 16 * 1024

fn fd_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'vanilla_sa_follow_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

// pattern returns `n` recognisable bytes; a different `seed` gives different bytes.
fn pattern(n int, seed int) []u8 {
	mut b := []u8{len: n}
	for i in 0 .. n {
		b[i] = u8((i * 7 + seed * 31 + i / 251) & 0xff)
	}
	return b
}

// replace writes `content` to a temporary file in `dir` and renames it over
// `name`, the way a deploy replaces a file: a new inode under the same name.
fn replace(dir string, name string, content []u8) {
	tmp := os.join_path(dir, '.tmp-' + name)
	os.write_file_array(tmp, content) or { panic(err) }
	testkit.replace_file(tmp, os.join_path(dir, name)) or { panic(err) }
}

fn follow_server(dir string, memory_fallback bool) AssetServer {
	return new(Config{
		root:               dir
		follow_disk:        true
		revalidate_ms:      0
		sendfile_min_bytes: fd_threshold
		memory_fallback:    memory_fallback
	}) or { panic(err) }
}

// get serves `path` through respond_into (no sendfile-capable worker on a test
// thread, so the body is appended) and checks respond() gives the same bytes.
fn get(s &AssetServer, path string) []u8 {
	r := req('GET ${path} HTTP/1.1')
	mut out := []u8{}
	s.respond_into(r, mut out) or { panic(err) }
	assert s.respond(r) or { panic(err) } == out
	return out
}

fn body_of(resp []u8) []u8 {
	_, body := full_response(resp)
	return body
}

fn snap_of(s &AssetServer, rel string, slot int) &Snap {
	return s.assets[rel] or { panic('no asset ${rel}') }.reps[slot].snap()
}

fn check_same_length_rename(tag string, size int, memory_fallback bool) {
	dir := fd_dir(tag)
	defer {
		os.rmdir_all(dir) or {}
	}
	a := pattern(size, 1)
	b := pattern(size, 2)
	os.write_file_array(os.join_path(dir, 'f.bin'), a) or { panic(err) }
	s := follow_server(dir, memory_fallback)
	r1 := get(s, '/f.bin')
	assert body_of(r1) == a
	$if linux || macos || windows {
		snap := snap_of(s, 'f.bin', slot_identity)
		assert snap.in_memory == (size < fd_threshold || memory_fallback)
		assert (snap.file_fd >= 0) == (size >= fd_threshold)
	}
	// Served from disk only, B has another ETag because it has another mtime,
	// and file times advance in ticks (1-4 ms; up to 16 ms on Windows).
	time.sleep(20 * time.millisecond)
	replace(dir, 'f.bin', b)
	r2 := get(s, '/f.bin')
	assert body_of(r2) == b
	assert header_value(r2, 'Content-Length') == header_value(r1, 'Content-Length')
	assert header_value(r2, 'ETag') != header_value(r1, 'ETag')
	assert header_value(r2, 'ETag') == s.etag_for('f.bin') or { panic(err) }
}

fn test_follow_same_length_rename() {
	check_same_length_rename('small', 1000, false)
	check_same_length_rename('large', 40 * 1024, false)
	check_same_length_rename('large_mem', 40 * 1024, true)
}

fn check_restore_with_older_mtime(tag string, size int) {
	dir := fd_dir(tag)
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'f.bin')
	a := pattern(size, 3)
	b := pattern(size, 4)
	os.write_file_array(path, a) or { panic(err) }
	old_mtime := os.file_last_mod_unix(path) - 3600 // well before anything below
	os.utime(path, old_mtime, old_mtime) or { panic(err) }
	s := follow_server(dir, false)
	assert body_of(get(s, '/f.bin')) == a
	replace(dir, 'f.bin', b)
	assert body_of(get(s, '/f.bin')) == b
	// Restore A the way `cp -p` would: same bytes, the OLD mtime. A "newer
	// mtime" rule would keep serving B; signature inequality does not.
	tmp := os.join_path(dir, '.restore')
	os.write_file_array(tmp, a) or { panic(err) }
	os.utime(tmp, old_mtime, old_mtime) or { panic(err) }
	testkit.replace_file(tmp, path) or { panic(err) }
	assert body_of(get(s, '/f.bin')) == a
}

fn test_follow_restore_with_older_mtime() {
	check_restore_with_older_mtime('restore_small', 1000)
	check_restore_with_older_mtime('restore_large', 40 * 1024)
}

fn test_follow_in_place_same_size() {
	dir := fd_dir('inplace')
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'f.txt')
	a := pattern(800, 5)
	b := pattern(800, 6)
	os.write_file_array(path, a) or { panic(err) }
	ino := os.stat(path) or { panic(err) }.inode
	s := follow_server(dir, false)
	assert body_of(get(s, '/f.txt')) == a
	// Same inode, same size: only mtime_ns/ctime_ns change. Kernel timestamps
	// are coarse (a tick is 1-4 ms, on Windows up to 16), so the writes are
	// 20 ms apart.
	time.sleep(20 * time.millisecond)
	os.write_file_array(path, b) or { panic(err) }
	assert os.stat(path) or { panic(err) }.inode == ino
	assert body_of(get(s, '/f.txt')) == b
	time.sleep(20 * time.millisecond)
	os.write_file_array(path, a) or { panic(err) }
	assert body_of(get(s, '/f.txt')) == a
}

fn check_same_size_same_mtime(tag string, size int) {
	dir := fd_dir(tag)
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'f.bin')
	a := pattern(size, 17)
	b := pattern(size, 18)
	mtime := i64(1_700_000_000) // whole seconds: os.utime sets no nanoseconds
	os.write_file_array(path, a) or { panic(err) }
	os.utime(path, mtime, mtime) or { panic(err) }
	s := follow_server(dir, false)
	r1 := get(s, '/f.bin')
	assert body_of(r1) == a
	tmp := os.join_path(dir, '.same')
	os.write_file_array(tmp, b) or { panic(err) }
	os.utime(tmp, mtime, mtime) or { panic(err) }
	testkit.replace_file(tmp, path) or { panic(err) }
	// Only the inode and ctime tell the two versions apart.
	mut st := C.vanilla_sa_sig{}
	rc := C.vanilla_sa_stat(&char(path.str), &st)
	assert rc == 0
	old := snap_of(s, 'f.bin', slot_identity).sig
	assert st.size == old.size && st.mtime_ns == old.mtime_ns && st.ino != old.ino
	r2 := get(s, '/f.bin')
	assert body_of(r2) == b
	assert header_value(r2, 'Content-Length') == header_value(r1, 'Content-Length')
	// A body in RAM gets a new ETag (a hash of the bytes). A disk-backed one
	// keeps it (a hash of size and mtime_ns, both unchanged here), but its body
	// is read from the new inode all the same.
	if snap_of(s, 'f.bin', slot_identity).in_memory {
		assert header_value(r2, 'ETag') != header_value(r1, 'ETag')
	}
}

fn test_follow_same_size_same_mtime_new_inode() {
	check_same_size_same_mtime('same_mtime_small', 1000)
	check_same_size_same_mtime('same_mtime_large', 40 * 1024)
}

fn check_sibling_only(ext string, token string) {
	dir := fd_dir('sibling' + ext)
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'f.css'), 'body{margin:0}') or { panic(err) }
	os.write_file(os.join_path(dir, 'f.css' + ext), 'COMPRESSED-ONE') or { panic(err) }
	s := follow_server(dir, false)
	enc_req := req('GET /f.css HTTP/1.1\r\nAccept-Encoding: ' + token)
	ident_before := get(s, '/f.css')
	first := s.respond(enc_req) or { panic(err) }
	assert body_of(first).bytestr() == 'COMPRESSED-ONE'
	replace(dir, 'f.css' + ext, 'COMPRESSED-TWO!'.bytes())
	second := s.respond(enc_req) or { panic(err) }
	assert body_of(second).bytestr() == 'COMPRESSED-TWO!'
	assert header_value(second, 'Content-Encoding') == token
	assert header_value(second, 'Content-Length') == '15'
	assert header_value(second, 'ETag') != header_value(first, 'ETag')
	// The identity representation did not change: byte-identical, same ETag.
	assert get(s, '/f.css') == ident_before
}

fn test_follow_sibling_only() {
	check_sibling_only('.br', 'br')
	check_sibling_only('.gz', 'gzip')
}

fn test_follow_range_does_not_revalidate_encoded_representations() {
	dir := fd_dir('range_enc')
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'f.css'), 'body{margin:0}') or { panic(err) }
	os.write_file(os.join_path(dir, 'f.css.br'), 'COMPRESSED-ONE') or { panic(err) }
	s := follow_server(dir, false)
	br_boot := snap_of(s, 'f.css', slot_br)
	replace(dir, 'f.css.br', 'COMPRESSED-TWO!'.bytes())
	// A Range is served from the identity representation alone: the br one is
	// neither negotiated nor stat'ed, so it is still the boot snapshot.
	r := s.respond(req('GET /f.css HTTP/1.1\r\nAccept-Encoding: br\r\nRange: bytes=0-3')) or {
		panic(err)
	}
	assert body_of(r).bytestr() == 'body'
	assert voidptr(snap_of(s, 'f.css', slot_br)) == voidptr(br_boot)
	// So is a 416: the Range is unsatisfiable for the identity body.
	r416 := s.respond(req('GET /f.css HTTP/1.1\r\nAccept-Encoding: br\r\nRange: bytes=900-')) or {
		panic(err)
	}
	assert r416.bytestr().starts_with('HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */14\r\n')
	assert voidptr(snap_of(s, 'f.css', slot_br)) == voidptr(br_boot)
	// The next request that negotiates br picks the new version up.
	r2 := s.respond(req('GET /f.css HTTP/1.1\r\nAccept-Encoding: br')) or { panic(err) }
	assert body_of(r2).bytestr() == 'COMPRESSED-TWO!'
	assert voidptr(snap_of(s, 'f.css', slot_br)) != voidptr(br_boot)
}

fn test_follow_size_change_and_threshold_crossing() {
	dir := fd_dir('cross')
	defer {
		os.rmdir_all(dir) or {}
	}
	small := pattern(1000, 7)
	large := pattern(40 * 1024, 8)
	smaller := pattern(500, 9)
	os.write_file_array(os.join_path(dir, 'f.bin'), small) or { panic(err) }
	s := follow_server(dir, false)
	r1 := get(s, '/f.bin')
	assert body_of(r1) == small
	assert header_value(r1, 'Content-Length') == '1000'
	replace(dir, 'f.bin', large)
	r2 := get(s, '/f.bin')
	assert body_of(r2) == large
	assert header_value(r2, 'Content-Length') == '${40 * 1024}'
	$if linux || macos || windows {
		assert !snap_of(s, 'f.bin', slot_identity).in_memory // now disk-backed
	}
	replace(dir, 'f.bin', smaller)
	r3 := get(s, '/f.bin')
	assert body_of(r3) == smaller
	assert header_value(r3, 'Content-Length') == '500'
	assert snap_of(s, 'f.bin', slot_identity).in_memory
	// HEAD and Range follow the new version too.
	mut out := []u8{}
	s.respond_into(req('HEAD /f.bin HTTP/1.1'), mut out) or { panic(err) }
	assert header_value(out, 'Content-Length') == '500'
	assert body_of(out).len == 0
	out.clear()
	s.respond_into(req('GET /f.bin HTTP/1.1\r\nRange: bytes=-10'), mut out) or { panic(err) }
	assert header_value(out, 'Content-Range') == 'bytes 490-499/500'
	assert body_of(out) == smaller[490..]
}

fn test_follow_deleted_file_keeps_serving() {
	dir := fd_dir('deleted')
	defer {
		os.rmdir_all(dir) or {}
	}
	a := pattern(1000, 10)
	os.write_file_array(os.join_path(dir, 'f.bin'), a) or { panic(err) }
	s := follow_server(dir, false)
	r1 := get(s, '/f.bin')
	os.rm(os.join_path(dir, 'f.bin')) or { panic(err) }
	assert get(s, '/f.bin') == r1
	// A file added after new() is not followed (the key set is fixed).
	os.write_file(os.join_path(dir, 'new.txt'), 'late') or { panic(err) }
	assert get(s, '/new.txt').bytestr().starts_with('HTTP/1.1 404')
}

fn test_follow_replaced_file_is_not_a_version() {
	dir := fd_dir('unlinked')
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'f.bin')
	os.write_file_array(path, pattern(1000, 25)) or { panic(err) }
	fd := C.vanilla_sa_open(&char(path.str))
	assert fd >= 0
	defer {
		C.vanilla_sa_close(fd)
	}
	mut st := C.vanilla_sa_sig{}
	linked := C.vanilla_sa_fstat(fd, &st)
	assert linked == 0
	// Renamed over, the open file is the outgoing version: no link left. It
	// is refused, the way a request that stats it in the middle of the rename
	// refuses it, instead of being republished as a new snapshot.
	replace(dir, 'f.bin', pattern(1000, 26))
	replaced := C.vanilla_sa_fstat(fd, &st)
	assert replaced == -1
	by_path := C.vanilla_sa_stat(&char(path.str), &st)
	assert by_path == 0
}

// mkfifo under vanilla's own name (core/libc_shim.h): vlib os declares C.mkfifo too, with a mode
// type that differs per OS, and V refuses a second declaration with another signature.
fn C.vanilla_mkfifo(path &char, mode u32) int

// make_fifo puts a FIFO at path. Windows has none in a directory: a directory
// stands in for it there.
fn make_fifo(path string) {
	$if windows {
		os.mkdir(path) or { panic(err) }
	} $else {
		// Not inside the assert: -prod builds drop asserts, call included.
		rc := C.vanilla_mkfifo(&char(path.str), 0o644)
		assert rc == 0
	}
}

fn test_follow_non_regular_file_keeps_serving() {
	dir := fd_dir('fifo')
	defer {
		os.rmdir_all(dir) or {}
	}
	a := pattern(1000, 21)
	os.write_file_array(os.join_path(dir, 'f.bin'), a) or { panic(err) }
	// A FIFO with no writer present at boot: new() does not block opening it,
	// and it is not served.
	make_fifo(os.join_path(dir, 'boot.bin'))
	s := follow_server(dir, false)
	assert get(s, '/boot.bin').bytestr().starts_with('HTTP/1.1 404')
	r1 := get(s, '/f.bin')
	assert body_of(r1) == a
	// A FIFO renamed over the file: no request blocks on it, and the last good
	// version keeps being served.
	make_fifo(os.join_path(dir, '.fifo'))
	$if windows {
		os.rm(os.join_path(dir, 'f.bin'))! // nothing renames a directory over a file
	}
	os.rename(os.join_path(dir, '.fifo'), os.join_path(dir, 'f.bin')) or { panic(err) }
	assert get(s, '/f.bin') == r1
	$if windows {
		os.rmdir(os.join_path(dir, 'f.bin'))!
	}
	// A regular file in its place again is followed.
	b := pattern(1000, 22)
	replace(dir, 'f.bin', b)
	assert body_of(get(s, '/f.bin')) == b
}

fn test_follow_disk_off_stays_immutable() {
	dir := fd_dir('immutable')
	defer {
		os.rmdir_all(dir) or {}
	}
	a := pattern(1000, 11)
	os.write_file_array(os.join_path(dir, 'f.bin'), a) or { panic(err) }
	s := new(Config{ root: dir, revalidate_ms: 0 }) or { panic(err) }
	r1 := get(s, '/f.bin')
	assert body_of(r1) == a
	replace(dir, 'f.bin', pattern(1000, 12))
	assert get(s, '/f.bin') == r1
	assert isnil(snap_of(s, 'f.bin', slot_identity).prev)
}

// The file of a disk-backed snapshot is open, and a rename does not replace an
// open file on Windows (MoveFileEx, os.rename): deleting it first does, while the
// server still has the old one.
fn test_follow_file_deleted_then_renamed() {
	dir := fd_dir('del_ren')
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'f.bin')
	a := pattern(40 * 1024, 27)
	b := pattern(40 * 1024, 28)
	os.write_file_array(path, a) or { panic(err) }
	s := follow_server(dir, false)
	assert body_of(get(s, '/f.bin')) == a
	os.rm(path) or { panic(err) }
	assert body_of(get(s, '/f.bin')) == a
	tmp := os.join_path(dir, '.next')
	os.write_file_array(tmp, b) or { panic(err) }
	os.rename(tmp, path) or { panic(err) }
	assert body_of(get(s, '/f.bin')) == b
}

fn test_follow_revalidate_window() {
	dir := fd_dir('window')
	defer {
		os.rmdir_all(dir) or {}
	}
	a := pattern(1000, 13)
	b := pattern(1000, 14)
	os.write_file_array(os.join_path(dir, 'f.bin'), a) or { panic(err) }
	s := new(Config{
		root:          dir
		follow_disk:   true
		revalidate_ms: 200
	}) or { panic(err) }
	assert body_of(get(s, '/f.bin')) == a
	replace(dir, 'f.bin', b)
	// Inside the window nothing stats: this one may still be A.
	early := body_of(get(s, '/f.bin'))
	assert early == a || early == b
	time.sleep(250 * time.millisecond)
	assert body_of(get(s, '/f.bin')) == b
}

fn test_follow_revalidate_window_serves_the_old_version_until_it_ends() {
	dir := fd_dir('long_window')
	defer {
		os.rmdir_all(dir) or {}
	}
	a := pattern(1000, 23)
	b := pattern(1000, 24)
	os.write_file_array(os.join_path(dir, 'f.bin'), a) or { panic(err) }
	s := new(Config{
		root:          dir
		follow_disk:   true
		revalidate_ms: 10_000
	}) or { panic(err) }
	rep := s.assets['f.bin'] or { panic('no asset') }.reps[slot_identity]
	r1 := get(s, '/f.bin')
	assert body_of(r1) == a
	replace(dir, 'f.bin', b)
	// The window opened at new() and lasts 10 s: no request stats the file, so
	// A is still served, byte for byte, and its ETag still validates.
	assert get(s, '/f.bin') == r1
	e_a := header_value(r1, 'ETag')
	nm := s.respond(req('GET /f.bin HTTP/1.1\r\nIf-None-Match: ' + e_a)) or { panic(err) }
	assert nm.bytestr().starts_with('HTTP/1.1 304')
	assert isnil(rep.snap().prev) // nothing was rebuilt
	// End the window, as the clock would 10 s later: the next request stats the
	// file and serves B, and opens the next window.
	stdatomic.store_u64(&rep.next_check, 0)
	r2 := get(s, '/f.bin')
	assert body_of(r2) == b
	assert header_value(r2, 'ETag') != e_a
	replace(dir, 'f.bin', a)
	assert get(s, '/f.bin') == r2
}

// --- the sendfile hand-off follows the disk ----------------------------------
//
// The hand-off slot is thread-local, so the probe acts as a sendfile-capable
// worker on a thread of its own (a fresh slot) and only records what it saw;
// the asserts run on the test thread. Under tcc the slot is inert.

struct HandoffProbe {
	queued         bool
	head_only      bool // `out` held the headers only
	file_fd        int
	off            i64
	len            i64
	file_bytes     []u8 // pread of the queued region
	refused_queued bool // queued although the gate was closed
	refused_full   []u8 // the response with the gate closed
}

fn handoff_probe(s &AssetServer) HandoffProbe {
	core.enable_sendfile()
	mut out := []u8{}
	s.respond_into(req('GET /f.bin HTTP/1.1'), mut out) or { panic(err) }
	mut p := HandoffProbe{
		head_only: body_of(out).len == 0 && out.bytestr().ends_with('\r\n\r\n')
	}
	if qf := core.take_queued_file() {
		mut bytes := []u8{}
		core.append_file_region(mut bytes, qf.file_fd, qf.off, qf.len)
		p = HandoffProbe{
			...p
			queued:     true
			file_fd:    qf.file_fd
			off:        qf.off
			len:        qf.len
			file_bytes: bytes
		}
	}
	core.set_queue_file_allowed(false)
	mut closed := []u8{}
	s.respond_into(req('GET /f.bin HTTP/1.1'), mut closed) or { panic(err) }
	mut refused_queued := false
	if _ := core.take_queued_file() {
		refused_queued = true
	}
	return HandoffProbe{
		...p
		refused_queued: refused_queued
		refused_full:   closed
	}
}

fn check_handoff(tag string, memory_fallback bool) {
	dir := fd_dir(tag)
	defer {
		os.rmdir_all(dir) or {}
	}
	a := pattern(40 * 1024, 15)
	b := pattern(40 * 1024, 16)
	os.write_file_array(os.join_path(dir, 'f.bin'), a) or { panic(err) }
	s := follow_server(dir, memory_fallback)
	boot := snap_of(s, 'f.bin', slot_identity)
	replace(dir, 'f.bin', b)
	p := spawn handoff_probe(&s)
	probe := p.wait()
	// With the gate closed, the body is appended: from RAM with memory_fallback,
	// by pread without it. Either way it is B, complete.
	assert !probe.refused_queued
	assert body_of(probe.refused_full) == b
	$if (linux || macos || windows) && !tinyc {
		assert probe.queued
		assert probe.head_only
		assert probe.file_fd >= 0 && probe.file_fd != boot.file_fd
		assert probe.off == 0 && probe.len == b.len
		assert probe.file_bytes == b
	} $else {
		assert !probe.queued
	}
	$if linux || macos || windows {
		assert snap_of(s, 'f.bin', slot_identity).in_memory == memory_fallback
	}
}

fn test_follow_sendfile_handoff() {
	check_handoff('handoff', false)
	check_handoff('handoff_mem', true)
}

// --- no allocation per request -----------------------------------------------
//
// Each request is served on its own: a warm-up, then alloc_rounds times while
// the GC's lifetime allocation counter is watched (it stays 0 on -gc none and
// -race builds). It must grow by less than alloc_budget, so a path that leaks
// even one byte per request fails, whichever path it is.

const alloc_rounds = 2000
const alloc_budget = u64(1024)

// shown names a request in a failure message: its lines, CRLF made visible.
fn shown(r []u8) string {
	return r.bytestr().trim_space().replace('\r\n', ' | ')
}

fn test_respond_into_does_not_allocate() {
	s := server()
	e_js := s.etag_for('app.abc123.js')!
	reqs := [
		req('GET /app.abc123.js HTTP/1.1'),
		req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: gzip, br'),
		req('GET /app.abc123.js HTTP/1.1\r\nIf-None-Match: ' + e_js),
		req('HEAD /core.9f3a1c.wasm HTTP/1.1'),
		req('GET /core.9f3a1c.wasm HTTP/1.1\r\nRange: bytes=2-5'),
		req('GET /app.abc123.js HTTP/1.1\r\nRange: bytes=0-5\r\nIf-Range: ' + e_js),
		req('GET /app.abc123.js HTTP/1.1\r\nRange: bytes=0-5\r\nIf-Range: "deadbeefdeadbeef"'),
		req('GET /big.0a1b2c.wasm HTTP/1.1'), // disk-backed on Linux: pread into out
		req('GET /big.0a1b2c.wasm HTTP/1.1\r\nRange: bytes=100-50000'),
		req('GET /core.9f3a1c.wasm HTTP/1.1\r\nRange: bytes=2-1000'), // a clamped 206
		req('GET /big.0a1b2c.wasm HTTP/1.1\r\nRange: bytes=524000-9999999'), // clamped, disk-backed
		req('GET /core.9f3a1c.wasm HTTP/1.1\r\nRange: bytes=900-1000'), // 416
		req('GET /core.9f3a1c.wasm HTTP/1.1\r\nRange: bytes=-0'), // 416
		req('GET /big.0a1b2c.wasm HTTP/1.1\r\nRange: bytes=99999999999999999999999-'), // 416, saturated
		req('GET /app.abc123.js HTTP/1.1\r\nRange: bytes=900-\r\nIf-None-Match: ' + e_js), // 304 over a 416
		req('GET /app.abc123.js HTTP/1.1\r\nRange: bytes=0-1,5-6'), // ignored: 200
		req('HEAD /core.9f3a1c.wasm HTTP/1.1\r\nRange: bytes=900-'), // HEAD ignores Range
		req('GET /users/42 HTTP/1.1'),
		req('GET /nope.9f3a1c.wasm HTTP/1.1'),
	]
	mut out := []u8{cap: 2 * big_size}
	for r in reqs {
		for _ in 0 .. 3 {
			out.clear()
			s.respond_into(r, mut out)!
		}
		before := gc_heap_usage().total_bytes
		for _ in 0 .. alloc_rounds {
			out.clear()
			s.respond_into(r, mut out)!
		}
		grown := gc_heap_usage().total_bytes - before
		assert grown < alloc_budget, 'respond_into allocated ${grown} bytes over ${alloc_rounds} of: ${shown(r)}'
	}
}

fn test_respond_does_not_allocate_for_in_memory_replies() {
	s := server()
	e_js := s.etag_for('app.abc123.js')!
	// A 200, HEAD or 304 of a snapshot is a view of its bytes and a 404 or 405
	// a constant: respond() has nothing to allocate for them, Range or not.
	reqs := [
		req('GET /app.abc123.js HTTP/1.1'),
		req('GET /app.abc123.js HTTP/1.1\r\nAccept-Encoding: gzip, br'),
		req('GET /app.abc123.js HTTP/1.1\r\nIf-None-Match: ' + e_js),
		req('GET /app.abc123.js HTTP/1.1\r\nRange: bytes=0-5\r\nIf-Range: "deadbeefdeadbeef"'),
		req('GET /app.abc123.js HTTP/1.1\r\nRange: bytes=900-\r\nIf-Range: "deadbeefdeadbeef"'),
		req('GET /app.abc123.js HTTP/1.1\r\nRange: bytes=900-\r\nIf-None-Match: ' + e_js),
		req('GET /app.abc123.js HTTP/1.1\r\nRange: bytes=0-1,5-6'),
		req('HEAD /core.9f3a1c.wasm HTTP/1.1\r\nRange: bytes=900-'),
		req('HEAD /big.0a1b2c.wasm HTTP/1.1'),
		req('GET /users/42 HTTP/1.1'),
		req('GET /nope.9f3a1c.wasm HTTP/1.1'),
		req('POST / HTTP/1.1'),
	]
	for r in reqs {
		mut total := 0
		for _ in 0 .. 3 {
			total += s.respond(r)!.len
		}
		before := gc_heap_usage().total_bytes
		for _ in 0 .. alloc_rounds {
			total += s.respond(r)!.len
		}
		grown := gc_heap_usage().total_bytes - before
		assert total > 0
		assert grown < alloc_budget, 'respond allocated ${grown} bytes over ${alloc_rounds} of: ${shown(r)}'
	}
}
