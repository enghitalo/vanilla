// vtest build: linux
module backend_epoll

import core
import epoll
import os
import rand

#include <sys/socket.h>

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int

// Unit test of what a connection whose bytes wait to go out holds of its
// worker's in-flight counter, which Server.shutdown() waits for
// (count_response): one count exactly while a byte of a response waits, and
// none for what a wake fn wrote, wherever that lies among the responses. A
// random mix of responses, some with a file region (sent with sendfile(2), and
// in every other round as bytes, as over userspace TLS), pushes and reads by
// the client, over a socketpair: its buffer stays full until the client reads,
// while over TCP the first bytes that wait can go out by themselves. The e2e
// behaviour is in tests/shutdown_drain_test.v and tests/conn_push_test.v.

// WwPush is what the wake fn does at its next run.
struct WwPush {
mut:
	n    int
	step core.Step = .done
}

fn ww_wake(mut out []u8, ready_fd int, ready_fd_error bool, sub_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	push := unsafe { &WwPush(sub_state) }
	out << []u8{len: push.n, init: `p`}
	return push.step
}

fn ww_taken_over(buf []u8, mut out []u8, client_fd int, takeover_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) (int, core.Step) {
	return 0, .done
}

fn test_a_waiting_response_holds_one_count_until_its_last_byte() {
	rand.seed([u32(4), 22]) // the same mix every time
	ep := epoll.create_epoll_fd()
	no_state := unsafe { voidptr(nil) }
	limits := core.Limits{}
	mut st := new_plain_state() // one for every round: a closed connection's state is reused
	st.inflight = &core.Counter{}
	st.active_conns = &core.Counter{}
	st.push_watermark = max_int
	mut r := Reactor{
		st: unsafe { &st }
	}
	st.reactor = unsafe { &r }
	mut buf := []u8{len: 12000}
	mut file := os.open(os.executable())! // for the file regions
	mut waited := [2]int{} // steps that left a response waiting, and only pushes
	for round in 0 .. 300 {
		mut sv := [2]i32{}
		assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM | C.SOCK_NONBLOCK | C.SOCK_CLOEXEC, 0, &sv[0]) == 0
		fd, peer := int(sv[0]), int(sv[1])
		small := 4096
		C.setsockopt(fd, C.SOL_SOCKET, C.SO_SNDBUF, &small, 4)
		assert epoll.add_fd_to_epoll(ep, fd, client_in()) == 0
		mut push := WwPush{}
		mut cs := state_for(mut st, fd)
		cs.takeover = ww_taken_over
		cs.wake_fn = ww_wake
		cs.sub_state = &push
		cs.no_sendfile = round % 2 == 1
		mut total := 0 // bytes the connection was given to send
		mut resp_end := 0 // where the last response ends in them
		mut open := true
		for i := 0; open; i++ {
			n := 1 + rand.intn(6000)!
			// Nothing is appended behind a file region (the runtime reads it into
			// the buffer first). After 100 steps comes a push that ends the
			// connection, and then only reads.
			op := if cs.file_remaining > 0 {
				9
			} else if i < 100 {
				rand.intn(10)!
			} else if !cs.close_after_flush {
				2
			} else {
				9
			}
			match op {
				0, 1 {
					cs.write_buf << []u8{len: n, init: `r`}
					total += n
					if op == 1 {
						cs.file_fd = file.fd
						cs.file_off = 0
						cs.file_remaining = 1 + rand.intn(100_000)!
						total += int(cs.file_remaining)
					}
					resp_end = total
					open = flush_batch(ep, fd, limits, st.active_conns, mut st, mut cs)
				}
				2, 3, 4 {
					push.n = n
					push.step = if i < 100 { core.Step.done } else { core.Step.close }
					total += n
					assert deliver_wake(mut r, ep, fd, .posted, 0, unsafe { nil }, 0, limits, st.inflight,
						st.active_conns, mut st, mut cs, no_state)
					open = unsafe { st.conns[fd] != nil }
				}
				else {
					C.vanilla_recv(peer, buf.data, u64(2 * n), 0)
					open = handle_writable_plain(ep, fd, cs, st.active_conns, mut st)
				}
			}
			if !open {
				break
			}
			pending := cs.write_buf.len - cs.write_off + int(cs.file_remaining)
			want := if total - pending < resp_end { i64(1) } else { i64(0) }
			assert st.inflight.n == want, 'round ${round}, step ${i} (${op}): ${pending} bytes wait, the last response ends ${total - resp_end} before the end'
			if pending > 0 {
				waited[if want == 1 { 0 } else { 1 }]++
			}
		}
		assert st.inflight.n == 0, 'round ${round}: the closed connection left a count'
		C.close(peer)
	}
	assert waited[0] > 1000 && waited[1] > 1000, 'too few waits to mean anything: ${waited}'
	file.close()
	C.close(ep)
}
