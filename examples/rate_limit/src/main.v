module main

// Rate limiting — reference design (token bucket per client).
//
// Protects against abuse and accidental floods. The token-bucket algorithm is
// the standard: each client has a bucket that refills at a fixed rate up to a
// cap; each request spends one token; an empty bucket means 429.
//
// WHY TOKEN BUCKET: it allows short bursts (up to bucket size) while bounding
// the sustained rate — the behavior real APIs want. Sliding-window-log is more
// precise but costs more memory; fixed-window is cheap but allows 2x bursts at
// window edges. Token bucket is the sweet spot.
//
// THE HARD PART IS IDENTITY, NOT THE ALGORITHM:
//   The key MUST NOT be client-controlled. `X-Forwarded-For` is a request
//   header: a client can send any value, a new value per request is a new
//   bucket, and a limiter keyed on it never limits. Proxies APPEND to it, so
//   its LEFT-MOST hop is whatever the client wrote. The key is therefore:
//     - the socket peer IP (`socket.peer_ipv4(fd)`), unless that peer is a
//       proxy YOU run (`trusted_proxies`); then
//     - the RIGHT-MOST `X-Forwarded-For` hop that is not one of your proxies —
//       examples/proxy_aware's trust rule, copied here verbatim.
//   `trusted_proxies` is empty by default (nothing in front of the server), so
//   `X-Forwarded-For` is ignored until you list your own proxies. Trusting too
//   much makes the limiter bypassable; trusting nothing behind a proxy makes
//   every client share the proxy's bucket.
//
// THE KEY IS A NUMBER: the client's IPv4 address as a u32 (`map[u32]Bucket`).
//   The peer comes from `socket.peer_ipv4(fd)` and XFF hops are parsed in
//   place, so a request allocates nothing; only a NEW client's bucket is an
//   insert, bounded by `max_buckets`.
//
// BOUNDED STATE: every new key is a map entry, so an unbounded table is a
//   memory-exhaustion vector. A bucket that has refilled to capacity is
//   identical to a fresh one, so an idle sweep drops it with no effect on any
//   decision; `max_buckets` caps the table on top, failing CLOSED (429) for new
//   keys while it is full.
//
// CORRECT RESPONSE: 429 Too Many Requests + `Retry-After` + the
//   `RateLimit-*` headers (draft standard) so clients can self-throttle.
//
// WORKS TODAY end to end: the core exposes `socket.peer_ipv4(fd)` for the
// direct peer IP.
import server
import core
import http1_1.request_parser
import http1_1.response
import socket
import strconv
import sync
import time

struct Bucket {
mut:
	tokens  f64
	last_ns i64
}

struct Limiter {
	rate        f64 // tokens added per second
	capacity    f64 // max burst
	max_buckets int = 100_000 // hard cap on tracked clients (~30 B each)
mut:
	mu         &sync.Mutex = sync.new_mutex()
	buckets    map[u32]Bucket // keyed by client IPv4 (see client_key)
	next_sweep i64            // monotonic ns of the next idle sweep
}

// allow refills the client's bucket based on elapsed time, then tries to spend
// one token. Returns (allowed, tokens_remaining).
//
// SOLUTION 4 — the clock is INJECTED (`now`, nanoseconds), not read inside.
// Tests pass a fake clock and advance it deterministically: no sleeps, no
// flakiness. main() passes `i64(time.sys_mono_now())`.
fn (mut l Limiter) allow(client u32, now i64) (bool, int) {
	l.mu.lock()
	defer { l.mu.unlock() }
	// Idle sweep, at most once per refill period (`capacity / rate` seconds,
	// the longest an empty bucket takes to refill): its O(n) walk is amortized
	// over every request in that period. rate 0 never refills: nothing to drop.
	if l.rate > 0 && now >= l.next_sweep {
		l.sweep(now)
		l.next_sweep = now + i64(l.capacity / l.rate * 1e9)
	}
	mut b := l.buckets[client] or {
		if l.buckets.len >= l.max_buckets {
			// Table full: fail CLOSED until a sweep frees room. Failing open
			// would hand the bypass back to whoever filled it.
			return false, 0
		}
		Bucket{
			tokens:  l.capacity
			last_ns: now
		}
	}
	elapsed := f64(now - b.last_ns) / 1e9
	b.tokens = math_min(l.capacity, b.tokens + elapsed * l.rate)
	b.last_ns = now
	mut ok := false
	if b.tokens >= 1.0 {
		b.tokens -= 1.0
		ok = true
	}
	l.buckets[client] = b
	return ok, int(b.tokens)
}

// sweep drops every bucket that has refilled to capacity by `now`. A full
// bucket is exactly what allow() creates for a new key, so dropping it changes
// no decision. Caller holds `mu`. Deleting inside the loop is safe: V iterates
// a snapshot of the map (one copy per sweep, not per request).
fn (mut l Limiter) sweep(now i64) {
	for key, b in l.buckets {
		if b.tokens + f64(now - b.last_ns) / 1e9 * l.rate >= l.capacity {
			l.buckets.delete(key)
		}
	}
}

fn math_min(a f64, b f64) f64 {
	return if a < b { a } else { b }
}

// ---- responses (consts — the hot path appends, never builds) ----------------
// Both responses carry `RateLimit-Limit`, the bucket's capacity (the burst a
// client can spend at once), and `RateLimit-Remaining`. The limit is written
// from the Limiter's own `capacity`, so it cannot drift from the configured
// burst; the 200's remaining count is the only other varying part. Each
// response is consts around those decimal writes. The 429 has no body and the
// 200's body `{"ok":true}` is fixed (11 bytes), so both Content-Lengths are
// constants.
const response_429_head = 'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 1\r\nRateLimit-Limit: '
const response_429_tail = '\r\nRateLimit-Remaining: 0\r\nContent-Length: 0\r\n\r\n'
const response_200_head = 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nRateLimit-Limit: '
const response_200_mid = '\r\nRateLimit-Remaining: '
const response_200_tail = '\r\nContent-Length: 11\r\n\r\n{"ok":true}'

// wi appends n's decimal digits into `out` — itoa into a stack scratch, then
// append. No allocation, no `.str()` (BEST_PRACTICES §3b).
fn wi(mut out []u8, n i64) {
	mut scratch := [24]u8{}
	mut view := unsafe { (&scratch[0]).vbytes(scratch.len) }
	written := strconv.write_dec(n, mut view)
	if written > 0 {
		unsafe { out.push_many(&scratch[0], written) }
	}
}

// ---- client identity (examples/proxy_aware's trust rule, verbatim) ----------
// Trusted proxy networks: `X-Forwarded-For` is believed ONLY when the socket
// peer is inside one of these. List only proxies you operate — your load
// balancer's subnet, '127.0.0.1/32' for nginx on the same host — never a range
// clients can connect from. Empty: nothing in front, `X-Forwarded-For` ignored.
const trusted_proxies = []string{}

// Parsed ONCE at module init into (network, mask) pairs: per-request membership
// is a mask-and-compare on the u32 address.
const trusted_cidrs = parse_cidrs(trusted_proxies)

struct Cidr {
	net  u32 // network address, pre-masked at init
	mask u32
}

// parse_ipv4 converts dotted-quad text to a host-order u32 (the form
// socket.peer_ipv4 returns), or `none` when the text is not a valid IPv4
// address. A zero-allocation byte scan; it runs per XFF hop on the hot path.
@[direct_array_access]
fn parse_ipv4(s string) ?u32 {
	mut ip := u32(0)
	mut octet := u32(0)
	mut digits := 0
	mut dots := 0
	for i in 0 .. s.len {
		c := s[i]
		if c == `.` {
			if digits == 0 || dots == 3 {
				return none
			}
			ip = ip << 8 | octet
			octet = 0
			digits = 0
			dots++
		} else if c >= `0` && c <= `9` {
			octet = octet * 10 + u32(c - `0`)
			digits++
			if digits > 3 || octet > 255 {
				return none
			}
		} else {
			return none
		}
	}
	if dots != 3 || digits == 0 {
		return none
	}
	return ip << 8 | octet
}

// parse_cidr parses one 'a.b.c.d/bits' entry strictly: exactly four octets
// 0..255, one '/', then 1-2 decimal digits in 0..32 with no leading zero and
// nothing after them, and no address bit set below the prefix. Anything else
// is an error — a lenient parse read '10.0.0.0/' as 0.0.0.0/0, and masking
// host bits away turns a dropped digit ('127.0.0.1/3') or '10.0.0.0/0' into a
// wide range: either way a typo silently trusts far more peers (#393).
fn parse_cidr(s string) !Cidr {
	slash := s.index_u8(`/`)
	if slash < 0 {
		return error('invalid CIDR `${s}` in trusted_proxies: missing /prefix')
	}
	net := parse_ipv4(s[..slash]) or {
		return error('invalid CIDR `${s}` in trusted_proxies: network must be four octets 0-255')
	}
	bits_txt := s[slash + 1..]
	if bits_txt.len == 0 || bits_txt.len > 2 || (bits_txt.len == 2 && bits_txt[0] == `0`) {
		return error('invalid CIDR `${s}` in trusted_proxies: prefix must be 0-32, no leading zero')
	}
	mut bits := 0
	for c in bits_txt {
		if c < `0` || c > `9` {
			return error('invalid CIDR `${s}` in trusted_proxies: prefix must be 0-32')
		}
		bits = bits * 10 + int(c - `0`)
	}
	if bits > 32 {
		return error('invalid CIDR `${s}` in trusted_proxies: prefix must be 0-32')
	}
	mask := if bits == 0 { u32(0) } else { u32(0xffffffff) << u32(32 - bits) }
	if net & ~mask != 0 {
		return error('invalid CIDR `${s}` in trusted_proxies: address has bits set below the /prefix')
	}
	return Cidr{
		net:  net
		mask: mask
	}
}

// parse_cidrs expands 'a.b.c.d/bits' entries. Runs once at init (and in
// tests), so its substring allocations never touch the hot path. Panics on a
// bad entry: a malformed trust list is a deployment error.
fn parse_cidrs(list []string) []Cidr {
	mut out := []Cidr{cap: list.len}
	for c in list {
		out << parse_cidr(c) or { panic(err.msg()) }
	}
	return out
}

// ip_in_cidrs — true when `ip` falls inside any CIDR: a mask-and-compare.
fn ip_in_cidrs(ip u32, cidrs []Cidr) bool {
	for c in cidrs {
		if (ip & c.mask) == c.net {
			return true
		}
	}
	return false
}

// client_key returns the key to rate-limit on, over an INJECTED peer and
// trust list (handle() passes `socket.peer_ipv4(fd)` and `trusted_cidrs`):
//   1. peer NOT trusted: the peer itself. `X-Forwarded-For` is ignored — it is
//      exactly what a spoofing client controls.
//   2. peer trusted: the RIGHT-MOST `X-Forwarded-For` hop that is not a
//      trusted proxy (everything right of it was appended by your proxies; the
//      client can only pre-seed the left). All hops trusted: the left-most.
//      No usable hop: the peer. A hop that is not an IPv4 address (an IPv6
//      client, `unknown`, garbage) has no u32 key, and every hop left of it
//      is the client's to write, so the scan stops there and the key is the
//      peer: such clients share the proxy's bucket, never a fresh one each.
//   3. no peer address (none: getpeername failure, a UDS listener): key 0,
//      one shared 'unknown' bucket (0.0.0.0 is never a TCP peer). Documented,
//      not hidden.
//
// ZERO-COPY: the XFF value is scanned IN PLACE from the right by offsets
// (comma split + OWS trim); each hop is an `unsafe tos` VIEW into the request
// buffer that parse_ipv4 turns into the u32 key — nothing retains the view.
@[direct_array_access]
fn client_key(req request_parser.HttpRequest, peer ?u32, trusted []Cidr) u32 {
	p := peer or { return 0 }
	if !ip_in_cidrs(p, trusted) {
		return p
	}
	s := req.get_header_value_slice('X-Forwarded-For') or { return p }
	mut leftmost := p // left-most hop, for the all-hops-trusted case
	mut end := s.start + s.len // exclusive end of the hop being scanned
	for i := s.start + s.len - 1; i >= s.start - 1; i-- {
		// A comma at i — or the virtual one just before the value — closes the
		// hop (i+1 .. end).
		if i >= s.start && req.buffer[i] != `,` {
			continue
		}
		mut hs := i + 1
		mut he := end
		for hs < he && (req.buffer[hs] == ` ` || req.buffer[hs] == u8(9)) {
			hs++
		}
		for he > hs && (req.buffer[he - 1] == ` ` || req.buffer[he - 1] == u8(9)) {
			he--
		}
		if he > hs { // empty hops (",," / whitespace-only) are skipped
			hop := parse_ipv4(unsafe { tos(&req.buffer[hs], he - hs) }) or { return p }
			if !ip_in_cidrs(hop, trusted) {
				return hop
			}
			leftmost = hop
		}
		end = i
	}
	return leftmost
}

fn handle(req_buffer []u8, mut out []u8, client_fd int, _worker_state voidptr, mut _event_loop core.EventLoop, mut limiter Limiter) core.Step {
	req := request_parser.decode_http_request(req_buffer) or {
		out << response.tiny_bad_request_response
		return .close
	}
	key := client_key(req, socket.peer_ipv4(client_fd), trusted_cidrs)

	// sys_mono_now: monotonic ns, no calendar conversion, immune to NTP jumps —
	// exactly what elapsed-time refill needs (time.now() reads CLOCK_REALTIME
	// and pays localtime_r per call).
	allowed, remaining := limiter.allow(key, i64(time.sys_mono_now()))
	// capacity is set once at construction and never written after, so it is
	// read here without the limiter's lock.
	limit := i64(limiter.capacity)
	if !allowed {
		core.append_str(mut out, response_429_head)
		wi(mut out, limit)
		core.append_str(mut out, response_429_tail)
		return .done
	}
	core.append_str(mut out, response_200_head)
	wi(mut out, limit)
	core.append_str(mut out, response_200_mid)
	wi(mut out, remaining)
	core.append_str(mut out, response_200_tail)
	return .done
}

fn main() {
	mut limiter := &Limiter{
		rate:     10.0 // 10 req/s sustained
		capacity: 20.0 // burst up to 20
	}
	// Explicit per-OS backend selection (other OSes keep the default = 0).
	mut backend := unsafe { server.IOBackend(0) }
	$if linux {
		backend = server.IOBackend.epoll
	}
	$if darwin {
		backend = server.IOBackend.kqueue
	}
	mut srv := server.new_server(server.ServerConfig{
		port:            3000
		io_multiplexing: backend
		handler:         fn [mut limiter] (req_buffer []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
			return handle(req_buffer, mut out, client_fd, worker_state, mut event_loop, mut limiter)
		}
	})!
	println('Rate-limit demo on http://localhost:3000/  (token bucket per client IP)')
	srv.run()
}
