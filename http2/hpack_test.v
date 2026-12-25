module http2

// HPACK decoder/encoder tests. The multi-block sequences are the RFC 7541
// Appendix C examples byte-for-byte (C.3 requests without Huffman, C.4 with,
// C.5 responses with a 256-byte table forcing evictions) — including the
// RFC's published dynamic-table sizes after every block.
import encoding.hex
import rand

fn hx(s string) []u8 {
	return hex.decode(s) or { panic(err) }
}

fn int_decoding_fails(buf []u8, prefix int) bool {
	decode_int(buf, 0, prefix) or { return true }
	return false
}

fn field(name string, value string) HeaderField {
	return HeaderField{
		name:  name
		value: value
	}
}

fn test_decode_int_edges() ! {
	// RFC 7541 C.1.1: 10 in a 5-bit prefix.
	v0, p0 := decode_int([u8(0x0a)], 0, 5)!
	assert v0 == 10
	assert p0 == 1
	// RFC 7541 C.1.2: 1337 in a 5-bit prefix.
	v1, p1 := decode_int([u8(0x1f), 0x9a, 0x0a], 0, 5)!
	assert v1 == 1337
	assert p1 == 3
	// RFC 7541 C.1.3: 42 in an 8-bit prefix.
	v2, p2 := decode_int([u8(0x2a)], 0, 8)!
	assert v2 == 42
	assert p2 == 1
	// Exactly the prefix maximum needs a zero continuation byte.
	v3, p3 := decode_int([u8(0x1f), 0x00], 0, 5)!
	assert v3 == 31
	assert p3 == 2
	// Truncated continuation.
	assert int_decoding_fails([u8(0x1f)], 5)
	// Unbounded continuation must be rejected, not wrapped.
	assert int_decoding_fails([u8(0x1f), 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f], 5)
}

fn test_encode_int_roundtrip() ! {
	values := [u32(0), 1, 15, 16, 30, 31, 32, 127, 128, 255, 256, 16383, 16384, 1048576]
	for prefix in [4, 5, 6, 7] {
		for v in values {
			mut out := []u8{}
			encode_int(mut out, 0x00, prefix, v)
			got, p := decode_int(out, 0, prefix)!
			assert got == v
			assert p == out.len
		}
	}
}

fn test_huffman_decode_known_strings() ! {
	// RFC 7541 C.4.1: Huffman('www.example.com').
	mut out := []u8{}
	huffman_decode(hx('f1e3c2e5f23a6ba0ab90f4ff'), mut out)!
	assert out.bytestr() == 'www.example.com'
	// RFC 7541 C.4.2: Huffman('no-cache').
	out.clear()
	huffman_decode(hx('a8eb10649cbf'), mut out)!
	assert out.bytestr() == 'no-cache'
	// RFC 7541 C.4.3: Huffman('custom-key') / Huffman('custom-value').
	out.clear()
	huffman_decode(hx('25a849e95ba97d7f'), mut out)!
	assert out.bytestr() == 'custom-key'
	out.clear()
	huffman_decode(hx('25a849e95bb8e8b4bf'), mut out)!
	assert out.bytestr() == 'custom-value'
}

fn test_huffman_rejects_bad_padding_and_eos() {
	// '0' (00000) + 3 zero padding bits: padding must be all ones.
	mut out := []u8{}
	if _ := huffman_decode([u8(0x00)], mut out) {
		assert false
	}
	// The 30-bit EOS code + 2 one-bits of padding: EOS in data is an error.
	out.clear()
	if _ := huffman_decode([u8(0xff), 0xff, 0xff, 0xff], mut out) {
		assert false
	}
}

fn test_static_indexed_fields() ! {
	mut d := new_decoder(hpack_default_table_size)
	got := d.decode(hx('8288'))!
	assert got == [field(':method', 'GET'), field(':status', '200')]
	assert d.dynamic_size() == 0
}

fn test_index_errors() {
	mut d := new_decoder(hpack_default_table_size)
	// Index 0 is a decoding error (RFC 7541 §6.1).
	if _ := d.decode([u8(0x80)]) {
		assert false
	}
	// Index 64 with an empty dynamic table is out of range.
	if _ := d.decode([u8(0xc0)]) {
		assert false
	}
}

// RFC 7541 C.3 — three request blocks on one connection, no Huffman.
fn test_rfc7541_c3_requests_plain() ! {
	mut d := new_decoder(hpack_default_table_size)
	first := d.decode(hx('828684410f7777772e6578616d706c652e636f6d'))!
	assert first == [field(':method', 'GET'), field(':scheme', 'http'), field(':path', '/'),
		field(':authority', 'www.example.com')]
	assert d.dynamic_size() == 57
	second := d.decode(hx('828684be58086e6f2d6361636865'))!
	assert second == [field(':method', 'GET'), field(':scheme', 'http'), field(':path', '/'),
		field(':authority', 'www.example.com'), field('cache-control', 'no-cache')]
	assert d.dynamic_size() == 110
	third := d.decode(hx('828785bf400a637573746f6d2d6b65790c637573746f6d2d76616c7565'))!
	assert third == [field(':method', 'GET'), field(':scheme', 'https'), field(':path', '/index.html'),
		field(':authority', 'www.example.com'), field('custom-key', 'custom-value')]
	assert d.dynamic_size() == 164
}

// RFC 7541 C.4 — the same three requests, Huffman-encoded strings.
fn test_rfc7541_c4_requests_huffman() ! {
	mut d := new_decoder(hpack_default_table_size)
	first := d.decode(hx('828684418cf1e3c2e5f23a6ba0ab90f4ff'))!
	assert first == [field(':method', 'GET'), field(':scheme', 'http'), field(':path', '/'),
		field(':authority', 'www.example.com')]
	assert d.dynamic_size() == 57
	second := d.decode(hx('828684be5886a8eb10649cbf'))!
	assert second == [field(':method', 'GET'), field(':scheme', 'http'), field(':path', '/'),
		field(':authority', 'www.example.com'), field('cache-control', 'no-cache')]
	assert d.dynamic_size() == 110
	third := d.decode(hx('828785bf408825a849e95ba97d7f8925a849e95bb8e8b4bf'))!
	assert third == [field(':method', 'GET'), field(':scheme', 'https'), field(':path', '/index.html'),
		field(':authority', 'www.example.com'), field('custom-key', 'custom-value')]
	assert d.dynamic_size() == 164
}

// RFC 7541 C.5-shaped responses: a table-size update to 256 leads the first
// block, and the third block's inserts evict earlier entries.
fn test_response_blocks_with_eviction() ! {
	mut d := new_decoder(hpack_default_table_size)
	first :=
		d.decode(hx('3fe101488264025885aec3771a4b6196d07abe941054d444a8200595040b8166e082a62d1bff6e919d29ad171863c78f0b97c8e9ae82ae43d3'))!
	assert first == [field(':status', '302'), field('cache-control', 'private'),
		field('date', 'Mon, 21 Oct 2013 20:13:21 GMT'), field('location', 'https://www.example.com')]
	assert d.dynamic_size() == 222
	second := d.decode(hx('4883640effc1c0bf'))!
	assert second == [field(':status', '307'), field('cache-control', 'private'),
		field('date', 'Mon, 21 Oct 2013 20:13:21 GMT'), field('location', 'https://www.example.com')]
	assert d.dynamic_size() == 222
	third :=
		d.decode(hx('88c16196d07abe941054d444a8200595040b8166e084a62d1bffc05a839bd9ab77ad94e7821dd7f2e6c7b335dfdfcd5b3960d5af27087f3672c1ab270fb5291f9587316065c003ed4ee5b1063d5007'))!
	assert third == [field(':status', '200'), field('cache-control', 'private'),
		field('date', 'Mon, 21 Oct 2013 20:13:22 GMT'), field('location', 'https://www.example.com'),
		field('content-encoding', 'gzip'), field('set-cookie',
			'foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1')]
	assert d.dynamic_size() == 215
	assert d.dynamic_size() <= 256
}

fn test_huffman_rejects_padding_longer_than_7_bits() {
	// 16 all-one bits decode to no symbol: more than 7 bits of "padding" is
	// an incomplete symbol and must be rejected (RFC 7541 §5.2).
	mut out := []u8{}
	if _ := huffman_decode([u8(0xff), 0xff], mut out) {
		assert false
	}
}

fn test_table_size_update_after_a_field_rejected() {
	// Indexed field, then a size update — updates only lead a block (§4.2).
	mut d := new_decoder(hpack_default_table_size)
	if _ := d.decode(hx('823fe101')) {
		assert false
	}
}

fn test_table_size_update_above_settings_limit_rejected() {
	mut d := new_decoder(128)
	// Update to 256 when the advertised limit is 128 — connection error.
	if _ := d.decode(hx('3fe101')) {
		assert false
	}
}

fn test_encoder_helpers_roundtrip() ! {
	mut d := new_decoder(hpack_default_table_size)
	mut out := []u8{}
	encode_status(mut out, 200)
	assert out == [u8(0x88)]
	encode_status(mut out, 302)
	encode_literal_name_idx(mut out, 21, '120') // 21 = age
	encode_literal(mut out, 'x-custom', 'yes')
	encode_literal(mut out, 'x-empty', '')
	got := d.decode(out)!
	assert got == [field(':status', '200'), field(':status', '302'), field('age', '120'),
		field('x-custom', 'yes'), field('x-empty', '')]
	// Stateless encoding must leave the peer's dynamic table untouched.
	assert d.dynamic_size() == 0
}

fn test_decode_into_table_entries_outlive_the_arena() ! {
	mut d := new_decoder(hpack_default_table_size)
	mut fields := []HeaderField{}
	// literal with incremental indexing, new name: custom-key: custom-header
	// (RFC 7541 C.2.1) — the table must keep its own copy
	d.decode_into(hx('400a637573746f6d2d6b65790d637573746f6d2d686561646572'), mut fields)!
	assert fields.len == 1
	assert fields[0].name == 'custom-key'
	assert fields[0].value == 'custom-header'
	// a later block's literals reuse the arena; index 62 must still read back
	mut other := []u8{}
	encode_literal(mut other, 'other-name', 'a-longer-other-value-to-overwrite')
	d.decode_into(other, mut fields)!
	assert fields[0].value == 'a-longer-other-value-to-overwrite'
	d.decode_into(hx('be'), mut fields)!
	assert fields.len == 1
	assert fields[0].name == 'custom-key'
	assert fields[0].value == 'custom-header'
}

// rfc7541_code_len is the code length of every symbol in the RFC 7541
// Appendix B table (0..255, then 256 = EOS). A canonical Huffman code is fully
// determined by its lengths, so the tests below rebuild the decode tables from
// these 257 numbers alone.
// vfmt off
const rfc7541_code_len = [
	u8(13), 23, 28, 28, 28, 28, 28, 28, 28, 24, 30, 28, 28, 30, 28, 28,
	28, 28, 28, 28, 28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 28,
	6, 10, 10, 12, 13, 6, 8, 11, 10, 10, 8, 11, 8, 6, 6, 6,
	5, 5, 5, 6, 6, 6, 6, 6, 6, 6, 7, 8, 15, 6, 12, 10,
	13, 6, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7,
	7, 7, 7, 7, 7, 7, 7, 7, 8, 7, 8, 13, 19, 13, 14, 6,
	15, 5, 6, 5, 6, 5, 6, 6, 6, 5, 7, 7, 6, 6, 6, 5,
	6, 7, 6, 5, 5, 6, 7, 7, 7, 7, 7, 15, 11, 14, 13, 28,
	20, 22, 20, 20, 22, 22, 22, 23, 22, 23, 23, 23, 23, 23, 24, 23,
	24, 24, 22, 23, 24, 23, 23, 23, 23, 21, 22, 23, 22, 23, 23, 24,
	22, 21, 20, 22, 22, 23, 23, 21, 23, 22, 22, 24, 21, 22, 23, 23,
	21, 21, 22, 21, 23, 22, 23, 23, 20, 22, 22, 22, 23, 22, 22, 23,
	26, 26, 20, 19, 22, 23, 22, 25, 26, 26, 26, 27, 27, 26, 24, 25,
	19, 21, 26, 27, 27, 26, 27, 24, 21, 21, 26, 26, 28, 27, 27, 27,
	20, 24, 20, 21, 22, 21, 21, 23, 22, 22, 25, 25, 24, 24, 26, 23,
	26, 27, 26, 26, 27, 27, 27, 27, 27, 28, 27, 27, 27, 27, 27, 26,
	30,]!
// vfmt on

// canonical_codes assigns the canonical code of every symbol from its length:
// shorter codes first, and within a length in symbol order (RFC 7541 App. B
// is such a code).
fn canonical_codes() []u32 {
	mut codes := []u32{len: 257}
	mut code := u32(0)
	mut prev := 0
	for l in 1 .. 31 {
		for s in 0 .. 257 {
			if int(rfc7541_code_len[s]) == l {
				code <<= u32(l - prev)
				prev = l
				codes[s] = code
				code++
			}
		}
	}
	// The code is complete: the codes of 30 bits fill the space exactly.
	assert u64(code) << u64(30 - prev) == u64(1) << 30
	return codes
}

// huffman_encode is a test-only encoder over canonical_codes, with the EOS
// prefix as padding (RFC 7541 §5.2).
fn huffman_encode(src []u8, codes []u32) []u8 {
	mut out := []u8{}
	mut cur := u64(0)
	mut nbits := 0
	for b in src {
		l := int(rfc7541_code_len[b])
		cur = cur << u64(l) | u64(codes[b])
		nbits += l
		for nbits >= 8 {
			nbits -= 8
			out << u8(cur >> u64(nbits))
		}
	}
	if nbits > 0 {
		out << u8(cur << u64(8 - nbits)) | u8(0xff >> nbits)
	}
	return out
}

fn test_huffman_tables_are_the_rfc_code() {
	codes := canonical_codes()
	// Spot checks against the RFC 7541 Appendix B table itself.
	assert codes[`0`] == 0x0 && rfc7541_code_len[`0`] == 5
	assert codes[`a`] == 0x3 && rfc7541_code_len[`a`] == 5
	assert codes[` `] == 0x14 && rfc7541_code_len[` `] == 6
	assert codes[0] == 0x1ff8 && rfc7541_code_len[0] == 13
	assert codes[255] == 0x3ffffee && rfc7541_code_len[255] == 26
	assert codes[256] == 0x3fffffff && rfc7541_code_len[256] == 30
	// Every length class of the decode tables, rebuilt from the lengths.
	mut class := 0
	mut base := 0
	for l in 1 .. 31 {
		mut syms := []u16{}
		for s in 0 .. 257 {
			if int(rfc7541_code_len[s]) == l {
				syms << u16(s)
			}
		}
		if syms.len == 0 {
			continue
		}
		assert huff_len[class] == u8(l), 'class ${class}'
		assert huff_first[class] == codes[syms[0]], 'class ${class}'
		assert huff_count[class] == u16(syms.len), 'class ${class}'
		assert huff_base[class] == u16(base), 'class ${class}'
		for j, s in syms {
			assert huff_symbol[base + j] == s, 'class ${class} symbol ${j}'
		}
		base += syms.len
		class++
	}
	assert class == huff_len.len
	assert base == 257
}

fn test_huff_fast8_is_derived_from_the_tables() {
	mut want := [256]u16{}
	mut filled := 0
	for i in 0 .. huff_len.len {
		l := int(huff_len[i])
		if l > 8 {
			break
		}
		for j in 0 .. int(huff_count[i]) {
			code := int(huff_first[i]) + j
			e := u16(l << 8) | huff_symbol[int(huff_base[i]) + j]
			for k in 0 .. 1 << (8 - l) {
				want[code << (8 - l) | k] = e
				filled++
			}
		}
	}
	assert filled == 254
	for i in 0 .. 256 {
		assert huff_fast8[i] == want[i], 'index ${i}'
	}
}

fn test_huffman_decodes_every_symbol() ! {
	codes := canonical_codes()
	mut out := []u8{}
	for s in 0 .. 256 {
		// Alone, then between short codes, so long codes are decoded at
		// every bit offset the fast path leaves behind.
		for src in [[u8(s)], [u8(`a`), u8(s), `e`], [u8(`:`), `a`, u8(s), u8(s)]] {
			out.clear()
			huffman_decode(huffman_encode(src, codes), mut out)!
			assert out == src, 'symbol ${s}'
		}
	}
}

// huffman_decode_scan is huffman_decode without the huff_fast8 lookup: the
// plain canonical scan, as reference.
fn huffman_decode_scan(src []u8, mut out []u8) ! {
	mut cur := u64(0)
	mut nbits := 0
	for b in src {
		cur = cur << 8 | u64(b)
		nbits += 8
		for {
			mut matched := false
			for i in 0 .. huff_len.len {
				l := int(huff_len[i])
				if l > nbits {
					break
				}
				top := u32(cur >> (nbits - l))
				if top >= huff_first[i] && top < huff_first[i] + u32(huff_count[i]) {
					sym := huff_symbol[int(huff_base[i]) + int(top - huff_first[i])]
					if sym == 256 {
						return error('hpack: EOS symbol in huffman data')
					}
					out << u8(sym)
					nbits -= l
					cur &= (u64(1) << nbits) - 1
					matched = true
					break
				}
			}
			if !matched {
				if nbits >= 30 {
					return error('hpack: invalid huffman code')
				}
				break
			}
		}
	}
	if nbits > 7 {
		return error('hpack: huffman padding longer than 7 bits')
	}
	if cur != (u64(1) << nbits) - 1 {
		return error('hpack: invalid huffman padding')
	}
}

fn test_huffman_fast_path_matches_the_scan() {
	codes := canonical_codes()
	mut seed := u64(0x9e3779b97f4a7c15)
	mut fast := []u8{}
	mut scan := []u8{}
	mut src := []u8{}
	for n in 0 .. 20000 {
		src.clear()
		seed = seed * 6364136223846793005 + 1442695040888963407
		len := int(seed >> 59) // 0..31
		for _ in 0 .. len {
			seed = seed * 6364136223846793005 + 1442695040888963407
			src << u8(seed >> 56)
		}
		// Half raw bytes (mostly invalid codes or padding), half valid
		// encodings of the bytes, mostly short codes.
		input := if n % 2 == 0 {
			src.clone()
		} else {
			huffman_encode(src.map(if it < 0xc0 { it & 0x7f } else { it }), codes)
		}
		fast.clear()
		scan.clear()
		mut fast_err := ''
		mut scan_err := ''
		huffman_decode(input, mut fast) or { fast_err = err.msg() }
		huffman_decode_scan(input, mut scan) or { scan_err = err.msg() }
		assert fast_err == scan_err, 'input ${input.hex()}'
		if fast_err == '' {
			assert fast == scan, 'input ${input.hex()}'
		}
	}
}

// ModelTable is the dynamic table done the obvious way (RFC 7541 §2.3.2,
// §4), newest first: the reference the allocation-free table is checked
// against.
struct ModelTable {
mut:
	entries []HeaderField
	size    int
	max     int
}

fn (mut m ModelTable) add(f HeaderField) {
	sz := f.name.len + f.value.len + 32
	for m.entries.len > 0 && m.size + sz > m.max {
		last := m.entries.pop()
		m.size -= last.name.len + last.value.len + 32
	}
	if sz > m.max {
		m.entries.clear()
		m.size = 0
		return
	}
	m.entries.insert(0, f)
	m.size += sz
}

fn (mut m ModelTable) resize(n int) {
	m.max = n
	for m.entries.len > 0 && m.size > m.max {
		last := m.entries.pop()
		m.size -= last.name.len + last.value.len + 32
	}
}

fn model_str(n int, salt int) string {
	mut b := []u8{len: n}
	for i in 0 .. n {
		b[i] = u8(`a` + (i * 7 + salt) % 26)
	}
	return b.bytestr()
}

// borrows reports whether s is empty, a static table string, or a view into
// the used bytes of the decoder's current arena or table.
fn borrows(d &HpackDecoder, s string) bool {
	if s.len == 0 {
		return true
	}
	for i in 0 .. 61 {
		if s.str == static_name[i].str || s.str == static_value[i].str {
			return true
		}
	}
	for buf in [d.arena, d.tbl] {
		at := u64(s.str) - u64(buf.data)
		if u64(s.str) >= u64(buf.data) && at + u64(s.len) <= u64(buf.len) {
			return true
		}
	}
	return false
}

// The allocation-free dynamic table decodes exactly what the reference model
// expects over many blocks of random fields: literals with incremental
// indexing (new names, static and dynamic names), indexed static and dynamic
// fields, literals without indexing, and table-size updates, with entries
// from empty to longer than the whole table, so eviction, the wrap of the
// entry bytes to the start of the buffer and the fields pinned before an
// insert overwrites their entry are all exercised (#147).
fn test_dynamic_table_matches_the_model() ! {
	rand.seed([u32(147), 2026])
	max := 512
	mut d := new_decoder(max)
	mut m := ModelTable{
		max: max
	}
	mut got := []HeaderField{}
	for round in 0 .. 4000 {
		mut block := []u8{}
		mut want := []HeaderField{}
		if rand.intn(10)! == 0 {
			n := rand.intn(max + 1)!
			encode_int(mut block, 0x20, 5, u32(n))
			m.resize(n)
		}
		fields := 1 + rand.intn(12)!
		for f in 0 .. fields {
			kind := rand.intn(6)!
			salt := round * 31 + f
			if kind == 0 {
				i := 1 + rand.intn(61)!
				encode_int(mut block, 0x80, 7, u32(i))
				want << field(static_name[i - 1], static_value[i - 1])
			} else if kind == 1 && m.entries.len > 0 {
				di := rand.intn(m.entries.len)!
				encode_int(mut block, 0x80, 7, u32(62 + di))
				want << m.entries[di]
			} else if kind == 2 {
				name := model_str(1 + rand.intn(40)!, salt)
				value := model_str(rand.intn(if rand.intn(8)! == 0 { 600 } else { 60 })!, salt + 3)
				block << u8(0x40)
				encode_str(mut block, name)
				encode_str(mut block, value)
				want << field(name, value)
				m.add(field(name, value))
			} else if kind == 3 {
				i := 1 + rand.intn(61)!
				value := model_str(rand.intn(80)!, salt + 5)
				encode_int(mut block, 0x40, 6, u32(i))
				encode_str(mut block, value)
				want << field(static_name[i - 1], value)
				m.add(field(static_name[i - 1], value))
			} else if kind == 4 && m.entries.len > 0 {
				di := rand.intn(m.entries.len)!
				name := m.entries[di].name
				value := model_str(rand.intn(80)!, salt + 7)
				encode_int(mut block, 0x40, 6, u32(62 + di))
				encode_str(mut block, value)
				want << field(name, value)
				m.add(field(name, value))
			} else {
				name := model_str(1 + rand.intn(20)!, salt + 11)
				value := model_str(rand.intn(50)!, salt + 13)
				encode_literal(mut block, name, value)
				want << field(name, value)
			}
		}
		d.decode_into(block, mut got)!
		assert got == want, 'round ${round}'
		// Every string still points where the decoder keeps it: a view left in
		// an arena that was replaced would read freed memory.
		for f in got {
			assert borrows(d, f.name) && borrows(d, f.value), 'round ${round}'
		}
		assert d.dynamic_size() == m.size, 'round ${round}'
	}
}

// A field that names a dynamic entry stays right when a later insert of the
// same block evicts that entry and reuses its bytes: decode_into moves the
// field into the block's arena first.
fn test_a_field_survives_its_entry_evicted_later_in_the_block() ! {
	mut d := new_decoder(128)
	mut first := []u8{}
	first << u8(0x40)
	encode_str(mut first, 'aaaa')
	encode_str(mut first, 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb')
	d.decode(first)!
	// Index 62 (that entry), then an insert big enough to evict it.
	mut second := []u8{}
	encode_int(mut second, 0x80, 7, 62)
	second << u8(0x40)
	encode_str(mut second, 'cccc')
	encode_str(mut second, 'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd')
	mut out := []HeaderField{}
	d.decode_into(second, mut out)!
	assert out.len == 2
	assert out[0] == field('aaaa', 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb')
	assert out[1].name == 'cccc'
	assert d.dynamic_size() == 4 + 76 + 32
}

// Pinning leaves the arena room for the literals still to come: here four
// pinned fields nearly fill it, and the last literal must not move it under
// them.
fn test_a_literal_after_pinned_fields_does_not_move_them() ! {
	mut d := new_decoder(128)
	b60 := 'b'.repeat(60)
	mut first := []u8{}
	first << u8(0x40)
	encode_str(mut first, 'aaaa')
	encode_str(mut first, b60)
	d.decode(first)!
	mut second := []u8{}
	for _ in 0 .. 4 {
		encode_int(mut second, 0x80, 7, 62)
	}
	second << u8(0x40) // evicts the entry the four fields name
	encode_str(mut second, 'cccc')
	encode_str(mut second, '')
	encode_literal(mut second, 'e', 'f'.repeat(70))
	mut out := []HeaderField{}
	d.decode_into(second, mut out)!
	assert out.len == 6
	for i in 0 .. 4 {
		assert out[i] == field('aaaa', b60)
	}
	assert out[4] == field('cccc', '')
	assert out[5] == field('e', 'f'.repeat(70))
	for f in out {
		assert borrows(d, f.name) && borrows(d, f.value)
	}
}

// The ring needs 2 * max_size bytes: a small entry between two large ones
// stays live while the second large one is stored, and must not be
// overwritten by it (it is in a buffer 1.5 times the table).
fn test_a_large_insert_leaves_the_small_live_entry_alone() ! {
	mut d := new_decoder(512)
	for i, n in [399, 19, 419] {
		mut b := []u8{}
		b << u8(0x40)
		encode_str(mut b, 'k')
		encode_str(mut b, model_str(n, i))
		d.decode(b)!
	}
	assert d.dynamic_size() == (1 + 19 + 32) + (1 + 419 + 32)
	mut b := []u8{}
	encode_int(mut b, 0x80, 7, 62)
	encode_int(mut b, 0x80, 7, 63)
	mut out := []HeaderField{}
	d.decode_into(b, mut out)!
	assert out[0] == field('k', model_str(419, 2))
	assert out[1] == field('k', model_str(19, 1))
}

// A table full of empty entries (32 bytes each, §4.1) holds the most entries
// it can, and still reaches the oldest one.
fn test_a_table_full_of_empty_entries_reaches_the_oldest() ! {
	mut d := new_decoder(33 + 127 * 32)
	mut b := []u8{}
	b << u8(0x40)
	encode_str(mut b, 'a')
	encode_str(mut b, '')
	for _ in 0 .. 127 {
		b << u8(0x40)
		encode_str(mut b, '')
		encode_str(mut b, '')
	}
	d.decode(b)!
	assert d.dynamic_size() == 33 + 127 * 32
	mut last := []u8{}
	encode_int(mut last, 0x80, 7, 62 + 127)
	mut out := []HeaderField{}
	d.decode_into(last, mut out)!
	assert out == [field('a', '')]
}

// Once warm, decoding blocks that insert ever new values into the dynamic
// table (and evict the old ones) allocates nothing: the entries and the
// block's strings live in buffers the decoder keeps (#147). Before, every
// insert cloned its strings, a leak per request under -gc none.
fn test_decode_into_with_indexing_allocates_nothing() ! {
	$if gcboehm ? {
		mut d := new_decoder(hpack_default_table_size)
		mut out := []HeaderField{cap: 16}
		mut blocks := [][]u8{}
		for i in 0 .. 64 {
			mut b := []u8{}
			encode_int(mut b, 0x80, 7, 2) // :method GET
			encode_int(mut b, 0x40, 6, 4) // :path, indexed literal with a new value
			encode_str(mut b, model_str(20 + i % 9, i))
			b << u8(0x40) // x-request-id: a new name and value each time
			encode_str(mut b, 'x-request-id')
			encode_str(mut b, model_str(36, i * 3))
			encode_int(mut b, 0x80, 7, 63) // the :path inserted just before it
			blocks << b
		}
		for b in blocks {
			d.decode_into(b, mut out)! // warm-up: the table and the arena grow once
		}
		rounds := 20_000
		before := gc_heap_usage().total_bytes
		for r in 0 .. rounds {
			d.decode_into(blocks[r % blocks.len], mut out)!
		}
		grown := gc_heap_usage().total_bytes - before
		assert grown < 4096, 'decoding allocated ${grown} bytes over ${rounds} blocks'
		assert out.len == 4
	}
}
