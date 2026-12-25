// vtest build: linux
// suite: one-at-a-time io_uring
// End-to-end smoke tests for the io_uring backend, migrated from
// server/io_uring_backend_test.v onto vtest (docs/VTEST.md). They guard
// the rewrite that turned the backend from "single request per recv,
// pipelining broken" into the framed, pipelined, batched-send path — and in
// particular the bug where the ring was set up on the main thread but driven
// on a worker thread, which made every io_uring_submit_and_wait fail.
//
// io_uring is Linux-only AND requires the io_uring_setup syscall to be
// permitted by the sandbox. GitHub's hosted runners deny it under seccomp, so
// both tests SELF-SKIP via vtest.iouring_ready() instead of
// aborting (and fail there under VANILLA_REQUIRE_IOURING=1). The backend runs one live ring per process: drive() fully stops
// each server (shutdown drain included) before returning, so the sequential
// tests in this binary never overlap rings. The pure multishot-accept
// kernel-gate test (release-string parsing, no sockets) stays in
// server/io_uring_backend_test.v — it needs module-internal access.
import server
import core
import vtest
import os

const get_root = 'GET / HTTP/1.1\r\nHost: localhost\r\n\r\n'.bytes()
const get_missing = 'GET /notfound HTTP/1.1\r\nHost: localhost\r\n\r\n'.bytes()

const ok_response = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK'.bytes()
const notfound_response = 'HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n\r\nNot Found'.bytes()

fn iou_handler(req []u8, mut res []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if req.bytestr().contains('/notfound') {
		res << notfound_response
		return .done
	}
	res << ok_response
	return .done
}

fn pipeline(req []u8, n int) []u8 {
	mut out := []u8{cap: req.len * n}
	for _ in 0 .. n {
		out << req
	}
	return out
}

// Routing + keep-alive: 200 then 404 on ONE connection. Rounds sequence within
// the connection, so the second request goes out only after the first response
// arrived. Compile-time `$if linux` (the .io_uring enum value exists only
// there) + runtime vtest.iouring_ready() (skip when the syscall is
// sandboxed, e.g. on hosted CI runners).
fn test_io_uring_end_to_end() ! {
	$if !linux {
		eprintln('[test] io_uring backend is Linux-only; skipping')
		return
	}
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		out := vtest.drive(server.ServerConfig{
			io_multiplexing: .io_uring
			handler:         iou_handler
		}, [
			vtest.Script{
				rounds: [
					vtest.Round{
						send: get_root
					},
					vtest.Round{
						send: get_missing
					},
				]
			},
		])!
		assert out.conns[0].connect_err == '', out.conns[0].connect_err
		assert out.conns[0].frames.len == 2
		assert out.conns[0].frames[0].bytestr().starts_with('HTTP/1.1 200'), 'GET / not answered 200'
		assert out.conns[0].frames[1].bytestr().starts_with('HTTP/1.1 404'), 'GET /notfound not answered 404'
		assert out.inflight_after == 0
	}
}

// Pipelining: 4 requests in ONE write must yield 4 responses. Guards the
// io_uring batched-send / framed pipelining path (the exact regression the
// file header calls out). kqueue can't do this — hence it lives in the
// io_uring file only.
fn test_io_uring_pipelined() ! {
	$if !linux {
		eprintln('[test] io_uring backend is Linux-only; skipping')
		return
	}
	$if linux {
		if !vtest.iouring_ready()! {
			return
		}
		out := vtest.drive(server.ServerConfig{
			io_multiplexing: .io_uring
			handler:         iou_handler
		}, [
			vtest.Script{
				rounds: [vtest.Round{
					send: pipeline(get_root, 4)
					want: 4
				}]
			},
		])!
		assert out.conns[0].connect_err == '', out.conns[0].connect_err
		assert out.conns[0].frames.len == 4, 'pipelined 4 requests expected 4 responses, got ${out.conns[0].frames.len}'
		for f in out.conns[0].frames {
			assert f.bytestr().starts_with('HTTP/1.1 200')
		}
		assert out.inflight_after == 0
	}
}

// Where io_uring cannot run, a test skips saying why; under
// VANILLA_REQUIRE_IOURING it fails, so that a skip cannot pass for a run (#153).
fn test_io_uring_skip_names_the_reason_and_can_be_refused() {
	$if linux {
		names := ['VANILLA_NO_IOURING', 'VANILLA_REQUIRE_IOURING']
		before := names.map(os.getenv_opt(it))
		defer {
			for i, name in names {
				if v := before[i] {
					os.setenv(name, v, true)
				} else {
					os.unsetenv(name)
				}
			}
		}
		os.setenv('VANILLA_NO_IOURING', '1', true)
		os.unsetenv('VANILLA_REQUIRE_IOURING')
		assert server.iou_backend_status() == .disabled_by_env
		assert !server.iou_backend_available()
		ready := vtest.iouring_ready() or { panic('skips by default, got: ${err}') }
		assert !ready
		os.setenv('VANILLA_REQUIRE_IOURING', '1', true)
		if _ := vtest.iouring_ready() {
			assert false, 'a required io_uring that cannot run must fail the test'
		} else {
			assert err.msg().contains('disabled by VANILLA_NO_IOURING'), err.msg()
		}
	}
}
