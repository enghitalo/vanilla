module tls

// Public TLS surface (types + status codes) shared by both builds.
//
// The Mbed TLS 4 implementation is heavy (links libmbedtls/x509/crypto and
// compiles vanilla_tls.c), so it is opt-in: it only compiles when the program
// is built with `-d vanilla_tls`. Without that flag a thin stub is compiled
// instead, so a plain-HTTP server (and the benchmark entry) builds with no
// Mbed TLS dependency at all.
//
// The server side is the HTTPS worker's; the client side (new_client) is
// pg_async's TLS to PostgreSQL.
//
//   real impl  -> tls_mbedtls_d_vanilla_tls.c.v   (built with `-d vanilla_tls`)
//   stub       -> tls_stub_notd_vanilla_tls.c.v   (built by default)
//
// The types and constants below are identical in both builds, so the rest of
// the server module (worker dispatch, the TLS connection state machine) type-checks
// and compiles regardless; only the C-backed bodies differ.

// want is the status a Session call (handshake, read_into, write_from)
// returns when it would block until the socket is readable: call it again on
// the next readable edge (EPOLLIN), after mark_readable. Like want_write and
// closed it is negative, so it never collides with a byte count; the values
// mirror the C shim's VTLS_*.
pub const want = -2

// want_write is the status a Session call returns when it would block until
// the socket is writable: call it again, with the same arguments, on the next
// writable edge (EPOLLOUT).
pub const want_write = -3

// closed is the status a Session call returns when the session is over: a
// fatal TLS or socket error, or the peer's close (peer_closed tells them
// apart). Free the session and close the connection.
pub const closed = -1

// default_alpn is the ALPN list every server config advertises until set_alpn
// replaces it: `http/1.1` alone. A client that negotiates `h2` opens with the
// HTTP/2 connection preface, which reaches the handler as an HTTP/1.1 request
// (PRI *), so only a handler that takes such a connection over can serve it
// (RFC 7301 §3.2: never advertise a protocol you cannot speak). A server whose
// handler does offers h2 itself with set_alpn('h2,http/1.1'), h2 first:
// examples/http2_cleartext.
pub const default_alpn = 'http/1.1'

// Config is a TLS configuration that sessions are created from: a server's
// (certificate + key: new_self_signed, new_from_pem) or a client's (trusted
// CAs: new_client). Workers may create sessions from one Config concurrently;
// of its setters only set_ktls may run while they do. The memory is C-owned,
// released by free().
pub struct Config {
	ctx voidptr
}

// SelfSignedOpts configures new_self_signed. Every field is optional:
// `tls.new_self_signed()` gives a localhost/loopback certificate that lives
// only as long as the process.
@[params]
pub struct SelfSignedOpts {
pub:
	// Subject Alternative Names the certificate is valid for, as `DNS:<host>`
	// or `IP:<v4-or-v6>`. Clients match the connection target against these
	// and ignore the CN (browsers, Android, Java, Go, Python; only curl still
	// falls back to the CN), so list every host or IP you will connect with.
	// The first entry's value doubles as the subject CN.
	sans []string = ['DNS:localhost', 'IP:127.0.0.1', 'IP:::1']
	// Directory to keep the identity in. On first use the generated
	// `cert.pem` and `key.pem` (mode 0600, dir 0700) are written there; later
	// runs load them instead of generating anew, so the certificate - and
	// anything pinned to it (`curl --cacert`, an Android trust anchor) -
	// survives restarts. Empty: in-memory only, a fresh certificate every
	// start. When the files exist, `sans` is ignored: delete them to re-issue.
	// Windows has no such modes: there whoever may read the folder may read the
	// key, so choose one that only the server's account can.
	persist_dir string
}

// Verify is how a client checks the server's certificate (new_client).
pub enum Verify {
	off   // not at all: the connection is encrypted, the server is not authenticated
	chain // the certificate chains to a trusted CA
	full  // ...and names the host dialed (a DNS or IP SAN)
}

// Session is a per-connection TLS session bound to a non-blocking fd: an
// accepted one (Config.new_session) or a connected one (new_client_session).
// The zero Session is no session at all (active() is false). Its calls are
// safe from several threads on distinct sessions, but one session is driven
// by one thread at a time (the worker that owns its fd). The session does not
// own the fd: free() it, then close the fd.
pub struct Session {
	sess voidptr
}

// active reports whether this is a live session rather than the zero Session:
// the one check pg_async's I/O makes to pick TLS or the plain socket.
@[inline]
pub fn (s &Session) active() bool {
	return s.sess != unsafe { nil }
}
