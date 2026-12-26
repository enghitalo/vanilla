module tls

import os
import encoding.base64

// These exercise the real Mbed TLS-backed implementation, so they only do
// anything under `-d vanilla_tls`. In the default (stub) build they compile and
// pass trivially, keeping `v test` green without an Mbed TLS dependency.

fn test_self_signed_generation() {
	$if vanilla_tls ? {
		initialize() or { panic('initialize: ${err}') }
		cfg := new_self_signed() or { panic('gen: ${err}') }
		pem := cfg.cert_pem()
		assert pem.starts_with('-----BEGIN CERTIFICATE-----')
		assert pem.contains('-----END CERTIFICATE-----')
		assert pem.len > 200
		cfg.free()
	}
}

// ALPN is configurable (default http/1.1) and overridable. Negotiation itself
// happens during the handshake; this just exercises the config path doesn't err.
fn test_alpn_config() {
	$if vanilla_tls ? {
		initialize() or { panic('initialize: ${err}') }
		cfg := new_self_signed() or { panic('gen: ${err}') }
		// Default is applied by the constructor; an explicit override must also work.
		cfg.set_alpn('h2,http/1.1') or { panic('set_alpn list: ${err}') }
		cfg.set_alpn('http/1.1') or { panic('set_alpn single: ${err}') }
		cfg.free()
	}
}

// A session is created from a config whose kTLS settings were changed, and
// set_ktls(false) makes its enable_ktls take the clean opt-out (no handshake
// needed). That runs every atomic in the C shim, so `v test tls/` builds and
// runs the session path with each compiler. tcc, V's default, miscompiled an
// __atomic_load in vtls_session_new: every HTTPS server it built crashed on
// its first connection, and only the e2e tests reached that code. The
// session never touches its fd here.
fn test_new_session_after_ktls_settings() {
	$if vanilla_tls ? {
		initialize() or { panic('initialize: ${err}') }
		cfg := new_self_signed() or { panic('gen: ${err}') }
		cfg.set_ktls_rx_no_pad(true)
		cfg.set_ktls(false)
		mut p := os.pipe() or { panic('pipe: ${err}') }
		s := cfg.new_session(p.read_fd) or { panic('new_session failed') }
		assert !s.enable_ktls(p.read_fd), 'set_ktls(false) must keep the session on userspace TLS'
		assert !s.ktls_failed() && !s.ktls_active()
		s.free()
		p.close()
		cfg.free()
	}
}

// The default certificate must be usable by real clients: SANs for localhost
// and both loopback IPs, and an exportable key so the pair can be kept.
fn test_self_signed_default_has_key_and_cert() {
	$if vanilla_tls ? {
		cfg := new_self_signed() or { panic('gen: ${err}') }
		assert cfg.cert_pem().starts_with('-----BEGIN CERTIFICATE-----')
		key := cfg.key_pem()
		assert key.starts_with('-----BEGIN')
		assert key.contains('PRIVATE KEY-----')
		cfg.free()
	}
}

// Custom SANs (an IP, a hostname) generate fine, and the exported pair
// reloads through new_from_pem - the exact path persist_dir relies on.
fn test_self_signed_custom_sans_roundtrip() {
	$if vanilla_tls ? {
		cfg := new_self_signed(sans: ['IP:203.0.113.5', 'DNS:api.example.test', 'IP:2001:db8::1']) or {
			panic('gen: ${err}')
		}
		reloaded := new_from_pem(cfg.cert_pem().bytes(), cfg.key_pem().bytes()) or {
			panic('reload: ${err}')
		}
		assert reloaded.cert_pem() == cfg.cert_pem()
		reloaded.free()
		cfg.free()
	}
}

fn test_self_signed_rejects_bad_sans() {
	$if vanilla_tls ? {
		if _ := new_self_signed(sans: ['api.example.test']) {
			assert false, 'a SAN without a DNS:/IP: prefix must be rejected'
		}
		if _ := new_self_signed(sans: ['IP:not-an-address']) {
			assert false, 'an unparsable IP must be rejected'
		}
		if _ := new_self_signed(sans: []) {
			assert false, 'an empty SAN list must be rejected'
		}
	}
}

// persist_dir: the first call writes cert.pem + key.pem (key 0600), the
// second call loads them and yields the SAME certificate instead of a new one.
fn test_self_signed_persist_dir_keeps_identity() {
	$if vanilla_tls ? {
		dir := os.join_path(os.temp_dir(), 'vanilla_tls_persist_${os.getpid()}')
		os.rmdir_all(dir) or {}
		defer {
			os.rmdir_all(dir) or {}
		}
		first := new_self_signed(persist_dir: dir) or { panic('first: ${err}') }
		assert os.exists(os.join_path(dir, 'cert.pem'))
		assert os.exists(os.join_path(dir, 'key.pem'))
		$if !windows { // no such modes there: the folder's permissions hold
			assert os.inode(os.join_path(dir, 'key.pem')).bitmask() & 0o077 == 0, 'key.pem must not be group/world readable'
		}
		second := new_self_signed(persist_dir: dir) or { panic('second: ${err}') }
		assert second.cert_pem() == first.cert_pem()
		// Without persistence every call is a different identity.
		fresh := new_self_signed() or { panic('fresh: ${err}') }
		assert fresh.cert_pem() != first.cert_pem()
		fresh.free()
		second.free()
		first.free()
	}
}

// A CA's RSA pair, not only the EC one new_self_signed makes, is accepted.
fn test_an_rsa_pair_is_accepted() {
	$if vanilla_tls ? {
		cfg := new_from_pem(rsa_cert.bytes(), rsa_key.bytes()) or { panic(err) }
		cfg.free()
	}
}

// A key that is not the certificate's is an error when the config is built, not
// a server whose every handshake fails (#284): another EC key, an RSA key, and
// what persist_dir reads back. One that does not parse is another error.
fn test_a_key_of_another_certificate_is_refused() {
	$if vanilla_tls ? {
		mismatch := 'vtls: the private key does not match the certificate'
		cfg := new_self_signed() or { panic('gen: ${err}') }
		other := new_self_signed() or { panic('gen: ${err}') }
		cert := cfg.cert_pem().bytes()
		for name, key in {
			'EC':  other.key_pem()
			'RSA': rsa_key
		} {
			mut got := ''
			if c := new_from_pem(cert, key.bytes()) {
				c.free()
			} else {
				got = err.msg()
			}
			assert got == mismatch, name
		}
		mut got := ''
		if c := new_from_pem(cert, cert) {
			c.free()
		} else {
			got = err.msg()
		}
		assert got == 'vtls: failed to parse PEM cert/key'

		dir := os.join_path(os.temp_dir(), 'vanilla_tls_mismatch_${os.getpid()}')
		os.rmdir_all(dir) or {}
		defer {
			os.rmdir_all(dir) or {}
		}
		first := new_self_signed(persist_dir: dir) or { panic('first: ${err}') }
		key_path := os.join_path(dir, 'key.pem')
		os.write_file(key_path, other.key_pem()) or { panic(err) }
		got = ''
		if c := new_self_signed(persist_dir: dir) {
			c.free()
		} else {
			got = err.msg()
		}
		assert got.starts_with(mismatch) && got.contains(key_path), got
		first.free()
		other.free()
		cfg.free()
	}
}

// rsa_cert and rsa_key are a throwaway pair, made for the tests above. The key is
// PKCS #8, the form for which Mbed TLS 4.2's mbedtls_pk_check_pair fails on a
// pair that matches.
const rsa_cert = '-----BEGIN CERTIFICATE-----
MIICBjCCAW+gAwIBAgIUQTBJkF0p0+nq61kCjno3AXw8ANYwDQYJKoZIhvcNAQEL
BQAwFDESMBAGA1UEAwwJbG9jYWxob3N0MCAXDTI2MTIyNjAzMDI0M1oYDzIxMjYx
MjAyMDMwMjQzWjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwgZ8wDQYJKoZIhvcNAQEB
BQADgY0AMIGJAoGBALO/E52+XljLPrNeZSoJ8qfKM6cAX+uj2ROVGFSRMsotmSAA
zsj4asnlDe5u+fYzBx40msTt2Gy5AxUjj87908MgPJhfttNxGwGOFRP2erhP8yLf
I/kxRayzVKt35O9jQ/5P5YIRUFOqRJJnSoyq0x3P7ZPWNazqn3IuR4SYEinJAgMB
AAGjUzBRMB0GA1UdDgQWBBSL1ur3DzHbEgXuUIP1fwnZtrJOuTAfBgNVHSMEGDAW
gBSL1ur3DzHbEgXuUIP1fwnZtrJOuTAPBgNVHRMBAf8EBTADAQH/MA0GCSqGSIb3
DQEBCwUAA4GBAIYLc+vrhPKb3z/T4GTnkaswFR7rf3DF+Mssd28nG5aKcCYteObL
kUofAxhiZim1BbT2bSgH6TwVU6fUlcHO7TrC+tXbNOqmxU/A5D1Ycg87BY839NpK
T86p8BGyPa/oMR7zyud32F52+rjVKpWASHOIyfxhTuOt9/sRU2zMMSZ2
-----END CERTIFICATE-----
'

const rsa_key = '-----BEGIN PRIVATE KEY-----
MIICdgIBADANBgkqhkiG9w0BAQEFAASCAmAwggJcAgEAAoGBALO/E52+XljLPrNe
ZSoJ8qfKM6cAX+uj2ROVGFSRMsotmSAAzsj4asnlDe5u+fYzBx40msTt2Gy5AxUj
j87908MgPJhfttNxGwGOFRP2erhP8yLfI/kxRayzVKt35O9jQ/5P5YIRUFOqRJJn
Soyq0x3P7ZPWNazqn3IuR4SYEinJAgMBAAECgYAN9zaq9vOVqpUAksEBdyxnZQqG
Wz0Yre5b2yW8zFtJ4ikXl3h5nPOPJEDk2bKKMoTHEAdGbcR3DhjzN4Qg7Q/a4/n3
NdhjORgVy9mbfzsx3daEdUet7aGD8LntkNlBJsbdXYsz0Xz8OiXyNuJ/FEMv8Vtx
+L/NN/9z++2DeE7iQQJBANwahET782S9sxxS0YGPC96j4egumt8MGHTrZ9h3gwRZ
Od6FPKemwY8g+i4buORy4od4zEYFh0JdhH1UQEfkHp0CQQDRD55E+yxkR6S4LHkd
GxP1ArhtmbTt53ONjPHWL5XLthJy9NC9ewfK/fiCJXpZEJXzn3JJg02vqhlcab6w
/dodAkBEDJa0VUks7lGAAkLv0XAUB4sCo9YR+8Vb8KQMkvaY05VGrN7R3oadX865
jqydRL+wrrJJO9BTvmIF9ZRiJa8pAkAZF6DNcsA/QQIaQOxAfBGHJM5yCTLYIyGR
actVA90c2DuapJuxQmULDjSXmlv2+LCmzwpunF3kqavllaOXpsBZAkEAmW0rwtfI
0p4aR40Vl6O8PHKm1nGaPGXeujOxvP/0/8YCgr9S0QCDFwb1hWv6pWAjtsBBJ///
xqm3eFjxOuqi3w==
-----END PRIVATE KEY-----
'

// der_len reads the DER length at b[i] (short or long form) and returns
// (length, index of the first content byte).
fn der_len(b []u8, i int) (int, int) {
	if b[i] < 0x80 {
		return int(b[i]), i + 1
	}
	n := int(b[i] & 0x7f)
	mut l := 0
	for k in 0 .. n {
		l = (l << 8) | int(b[i + 1 + k])
	}
	return l, i + 1 + n
}

// The certificate serial is a DER INTEGER: it must be minimally encoded and
// positive, or OpenSSL 3 clients refuse the certificate ("illegal padding").
// A random 12-byte serial written as is breaks that 1 time in 512; 2048 fresh
// certificates (~2 s) catch such a regression ~98% of the time.
fn test_self_signed_serial_is_minimal_positive_der() {
	$if vanilla_tls ? {
		for _ in 0 .. 2048 {
			cfg := new_self_signed() or { panic('gen: ${err}') }
			pem := cfg.cert_pem()
			cfg.free()
			body := pem.all_after('-----BEGIN CERTIFICATE-----').all_before('-----END CERTIFICATE-----').replace('\n',
				'')
			der := base64.decode(body)
			// Certificate SEQUENCE -> tbsCertificate SEQUENCE -> [0] version -> serial.
			assert der[0] == 0x30
			_, tbs := der_len(der, 1)
			assert der[tbs] == 0x30
			_, inner := der_len(der, tbs + 1)
			assert der[inner] == 0xa0 // explicit version tag
			vlen, vstart := der_len(der, inner + 1)
			si := vstart + vlen
			assert der[si] == 0x02, 'serial must be an INTEGER'
			slen, sstart := der_len(der, si + 1)
			assert slen >= 1
			assert der[sstart] & 0x80 == 0, 'serial must be positive'
			if slen > 1 {
				assert !(der[sstart] == 0 && der[sstart + 1] & 0x80 == 0), 'serial must be minimally encoded'
			}
		}
	}
}

// Each leg of the TLS CI lane (.github/workflows/tls_backend.yml) builds Mbed
// TLS one way and says which: the threading leg must really link a build with
// MBEDTLS_THREADING_C (no crypto lock in the shim), the default leg one
// without it (every call takes the lock), or the e2e tests after this would
// exercise the other path than the leg claims. No-op without the define.
fn test_parallel_crypto_matches_the_linked_build() {
	$if vanilla_tls ? {
		$if vanilla_expect_parallel_crypto ? {
			assert parallel_crypto(), 'this leg builds Mbed TLS with MBEDTLS_THREADING_C, but the shim was compiled without it'
		} $else $if vanilla_expect_serialized_crypto ? {
			assert !parallel_crypto(), 'this leg builds the default Mbed TLS config, without MBEDTLS_THREADING_C, but the shim was compiled with it'
		}
	}
}
