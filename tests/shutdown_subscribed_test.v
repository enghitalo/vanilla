// suite: one-at-a-time io_uring
// Server.shutdown() and a taken-over connection whose wake fn asks to be
// waited for (vanilla#141): the wake fn that returns .suspend to .shutdown
// has more to do before its connection may close (HTTP/2 streams still open,
// a WebSocket close frame still to come), so the connection counts as in
// flight until it closes. One that returns .done does not: an SSE stream has
// no end to wait for, and is not waited for.
//
// GET /up hands the connection over to a line protocol. On .shutdown its wake
// fn sends `going` and returns .suspend (GET /up) or .done (GET /sse); the
// client's `bye` is answered `bye`, and closes the connection.
// Takeover is inert under tcc (#173): run with gcc or clang.
import server
import core
import time
import vtest

const ss_up_req = 'GET /up HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ss_sse_req = 'GET /sse HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
const ss_101 = 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: lines\r\nConnection: Upgrade\r\n\r\n'
const ss_501 = 'HTTP/1.1 501 Not Implemented\r\nContent-Length: 0\r\n\r\n'

fn ss_lines(buf []u8, mut out []u8, _client_fd int, _takeover_state voidptr, _worker_state voidptr, mut _event_loop core.EventLoop) (int, core.Step) {
	if buf.len == 0 || buf[buf.len - 1] != `\n` {
		return 0, core.Step.done
	}
	core.append_str(mut out, 'bye\n')
	return buf.len, core.Step.close
}

// ss_event is the wake fn; a payload marks the connection that asks to be
// waited for.
fn ss_event(mut out []u8, _ready_fd int, _ready_fd_error bool, payload voidptr, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if event_loop.reason() != .shutdown {
		return .done
	}
	core.append_str(mut out, 'going\n')
	return if payload != unsafe { nil } { core.Step.suspend } else { core.Step.done }
}

const ss_waits = &core.Counter{}

fn ss_handler(req []u8, mut res []u8, _client_fd int, _worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	if !core.queue_takeover(ss_lines, unsafe { nil }) {
		core.append_str(mut res, ss_501)
		return .close
	}
	event_loop.subscribe(ss_event, if req[5] == `u` { voidptr(ss_waits) } else { unsafe { nil } })
	core.append_str(mut res, ss_101)
	return .done
}

// ss_open starts a server with one connection of `req`.
fn ss_open(backend server.IOBackend, req []u8) !(&vtest.Harness, vtest.Group) {
	mut h := vtest.start(server.ServerConfig{
		io_multiplexing: backend
		handler:         ss_handler
		workers:         1
	})!
	o := h.fire([
		vtest.Script{
			rounds: [
				vtest.Round{
					send:  req
					until: vtest.count('\r\n\r\n', 1)
				},
			]
		},
	])!
	assert o.conns[0].raw.bytestr() == ss_101
	return h, o.group
}

// ss_shutdown runs shutdown(grace_ms) on a thread of its own; how long it
// took, in ms, arrives on the channel.
fn ss_shutdown(mut h vtest.Harness, grace_ms int) chan i64 {
	took := chan i64{cap: 1}
	mut srv := h.server_ref()
	spawn fn [mut srv, took, grace_ms] () {
		t0 := time.sys_mono_now()
		srv.shutdown(grace_ms)
		took <- i64(time.sys_mono_now() - t0) / 1_000_000
	}()
	return took
}

// The connection asked: shutdown() returns once the client has said `bye`.
fn check_shutdown_waits_until_it_closes(backend server.IOBackend) ! {
	mut h, g := ss_open(backend, ss_up_req)!
	defer {
		h.stop()
	}
	took := ss_shutdown(mut h, 10_000)
	h.wait(g, vtest.count('going\n', 1))!
	time.sleep(200 * time.millisecond)
	assert took.len == 0, '${backend}: shutdown() did not wait for a connection that asked it to'
	o := h.send(g, 'bye\n'.bytes(), vtest.count('bye\n', 1))!
	assert !o.conns[0].unmet, '${backend}: ${o.conns[0].raw.bytestr()}'
	ms := <-took
	assert ms >= 200 && ms < 8000, '${backend}: shutdown() took ${ms} ms'
}

// It asked, and its client says nothing: the grace is the bound.
fn check_grace_bounds_it(backend server.IOBackend) ! {
	mut h, g := ss_open(backend, ss_up_req)!
	defer {
		h.stop()
	}
	took := ss_shutdown(mut h, 300)
	h.wait(g, vtest.count('going\n', 1))!
	ms := <-took
	assert ms >= 290 && ms < 5000, '${backend}: shutdown(300) took ${ms} ms'
}

// It asked, and its client leaves: nothing is left to wait for.
fn check_client_that_leaves_ends_the_wait(backend server.IOBackend) ! {
	mut h, g := ss_open(backend, ss_up_req)!
	took := ss_shutdown(mut h, 10_000)
	h.wait(g, vtest.count('going\n', 1))!
	time.sleep(100 * time.millisecond)
	assert took.len == 0, '${backend}: shutdown() did not wait for a connection that asked it to'
	h.stop() // closes the client
	ms := <-took
	assert ms < 8000, '${backend}: shutdown() took ${ms} ms for a client that had left'
}

// It did not ask: shutdown() does not wait for it.
fn check_done_is_not_waited_for(backend server.IOBackend) ! {
	mut h, g := ss_open(backend, ss_sse_req)!
	defer {
		h.stop()
	}
	took := ss_shutdown(mut h, 10_000)
	h.wait(g, vtest.count('going\n', 1))!
	ms := <-took
	assert ms < 5000, '${backend}: shutdown() took ${ms} ms, waiting for a stream that has no end'
}

fn ss_all(backend server.IOBackend) ! {
	$if tinyc {
		eprintln('[test] takeover is inert under tcc; skipping')
		return
	}
	check_done_is_not_waited_for(backend)!
	check_grace_bounds_it(backend)!
	check_shutdown_waits_until_it_closes(backend)!
	check_client_that_leaves_ends_the_wait(backend)!
}

fn test_epoll_shutdown_of_a_subscribed_connection() ! {
	$if linux {
		ss_all(.epoll)!
	}
}

fn test_iouring_shutdown_of_a_subscribed_connection() ! {
	$if linux {
		if vtest.iouring_ready()! {
			ss_all(.io_uring)!
		}
	}
}

fn test_kqueue_shutdown_of_a_subscribed_connection() ! {
	$if macos {
		ss_all(.kqueue)!
	}
}
