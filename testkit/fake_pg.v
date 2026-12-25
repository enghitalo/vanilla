module testkit

import os
import time

// fake_pg_script is pg_async/testdata/fake_pg.py in this checkout: the
// scriptable fake PostgreSQL server (python3, stdlib only) that makes a
// server-side close, a FATAL or a hung reply deterministic in tests. Its
// docstring lists the modes.
pub const fake_pg_script = os.join_path(@VMODROOT, 'pg_async', 'testdata', 'fake_pg.py')

// fake_pg_available reports whether the fake server can run here: python3 on
// PATH. A test that needs it skips when it is missing, unless
// VANILLA_REQUIRE_FAKE_PG is set (CI), where a missing python3 is a failure.
pub fn fake_pg_available() bool {
	if _ := os.find_abs_path_of_executable('python3') {
		return true
	}
	if os.getenv('VANILLA_REQUIRE_FAKE_PG') != '' {
		panic('VANILLA_REQUIRE_FAKE_PG is set but python3 is not on PATH')
	}
	return false
}

// start_fake_pg starts fake_pg.py with extra command-line `args` (e.g.
// ['--close', 'fatal']). Point a pg_async.ConnConfig at 127.0.0.1:port (user
// anything, password 'secret' unless --password or --password-file). Its
// counters (Fake.stat): accepted, authenticated, queries (one per Sync),
// statements (one per Bind), rollbacks, conflicts, server_closes, ssl_requests,
// tls_handshakes, sni, tickets, cancel_requests, password_messages, terminates.
pub fn start_fake_pg(args []string) !Fake {
	return start_fake_py(fake_pg_script, args)
}

// gen_test_ca_script is pg_async/testdata/gen_test_ca.sh: the throwaway test
// CA and server certificates for TLS tests (openssl, at test time).
pub const gen_test_ca_script = os.join_path(@VMODROOT, 'pg_async', 'testdata', 'gen_test_ca.sh')

// test_certs_available reports whether test_certs can run here: openssl on
// PATH. Like fake_pg_available, a missing openssl is a failure instead of a
// skip when VANILLA_REQUIRE_FAKE_PG is set (CI).
pub fn test_certs_available() bool {
	if _ := os.find_abs_path_of_executable('openssl') {
		return true
	}
	if os.getenv('VANILLA_REQUIRE_FAKE_PG') != '' {
		panic('VANILLA_REQUIRE_FAKE_PG is set but openssl is not on PATH')
	}
	return false
}

// test_certs writes a fresh test CA and certificates (gen_test_ca.sh: ca.crt,
// server.crt/.key for localhost, 127.0.0.1 and ::1, wronghost.crt/.key,
// other_ca.crt) into a new temporary directory and returns it. The keys are
// generated here, never committed; remove the directory when done.
pub fn test_certs() !string {
	dir := os.join_path(os.temp_dir(), 'vanilla_test_certs_${os.getpid()}_${time.sys_mono_now()}')
	res := os.execute('${os.quoted_path(gen_test_ca_script)} ${os.quoted_path(dir)}')
	if res.exit_code != 0 {
		return error('gen_test_ca.sh failed: ${res.output}')
	}
	return dir
}
