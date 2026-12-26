// vtest build: linux
// suite: one-at-a-time io_uring
// A process a handler starts must not inherit the server's descriptors (#315).
// One that did would hold the listener, so its port or its path stays taken
// after the server ended, and the connections, so a client never sees its
// response end while the child lives.
//
// The handler dials two sockets of its own, as one that talks to an upstream
// does, then starts a child that lists the descriptors open in it. What the
// child had before the server existed (the test runner's own) does not count.
//
// Linux only for now. macOS and Windows still leak (#315): a system joins with
// its branch in cf_child_fds and its name in the header above.
import os
import server
import core
import socket
import transport
import vtest

// CfCase is one server: its backend, over TCP or AF_UNIX.
struct CfCase {
	backend server.IOBackend
	uds     bool
}

// CfState is what the handler dials, and what it saw.
@[heap]
struct CfState {
	port int
	path string
mut:
	dialed int
	fds    []string
}

// cf_child_fds starts a child and returns what is open in it past its standard
// streams, as `number -> file`.
fn cf_child_fds() []string {
	mut fds := []string{}
	$if linux {
		// `ls` reads its own directory through one more descriptor: the only
		// one that leads to /proc.
		listed := os.exec(['ls', '-l', '/proc/self/fd'])
		assert listed.exit_code == 0, listed.output
		for line in listed.output.split_into_lines() {
			at := line.index(' -> ') or { continue }
			number := line[..at].all_after_last(' ').int()
			if number > 2 && !line[at..].starts_with(' -> /proc/') {
				fds << '${number}${line[at..]}'
			}
		}
	}
	return fds
}

fn cf_handler(req []u8, mut out []u8, client_fd int, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	mut st := unsafe { &CfState(worker_state) }
	tcp := transport.dial_tcp('127.0.0.1', st.port) or { -1 }
	uds := transport.dial_unix(st.path) or { -1 }
	st.fds = cf_child_fds()
	for fd in [tcp, uds] {
		if fd >= 0 {
			st.dialed++
			transport.close_fd(fd)
		}
	}
	core.append_str(mut out, 'HTTP/1.1 204 No Content\r\n\r\n')
	return .done
}

fn cf_path(name string) string {
	return os.join_path(os.temp_dir(), 'vanilla_cf_${name}_${os.getpid()}.sock')
}

fn cf_check(case CfCase) ! {
	before := cf_child_fds()
	// Listeners of the test, for the handler to dial: its backlog takes them.
	tcp := socket.create_server_socket(0)!
	path := cf_path('upstream')
	uds := socket.create_unix_server_socket(path)!
	st := &CfState{
		port: socket.local_port(tcp)
		path: path
	}
	out := vtest.drive(server.ServerConfig{
		io_multiplexing:  case.backend
		unix_socket_path: if case.uds { cf_path('server') } else { '' }
		workers:          2
		handler:          cf_handler
		make_state:       fn [st] () voidptr {
			return voidptr(st)
		}
	}, [
		vtest.Script{
			rounds: [
				vtest.Round{
					send: 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'.bytes()
				},
			]
		},
	])!
	socket.close_socket(tcp)
	socket.close_socket(uds)
	os.rm(path) or {}
	assert out.conns[0].frames.len == 1, '${case}'
	assert st.dialed == 2, '${case}'
	inherited := st.fds.filter(it !in before)
	assert inherited == [], '${case}'
}

fn test_a_handlers_child_inherits_no_descriptor() ! {
	mut backends := [unsafe { server.IOBackend(0) }]
	$if linux {
		if vtest.iouring_ready()! {
			backends << .io_uring
		}
		$if vanilla_poll ? {
			backends << .poll
		}
	}
	for backend in backends {
		cf_check(CfCase{backend, false})!
		cf_check(CfCase{backend, true})!
	}
}
