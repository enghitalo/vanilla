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
	at   int // where its bytes come in all that the connection was given
	step core.Step = .done
}

fn ww_wake(mut out []u8, ready_fd int, ready_fd_error bool, sub_state voidptr, worker_state voidptr, mut event_loop core.EventLoop) core.Step {
	push := unsafe { &WwPush(sub_state) }
	out << ww_bytes(push.at, push.n)
	return push.step
}

const ww_large = 6000 * 400
const ww_pattern = []u8{len: 251 + 2 * ww_large, init: u8(index % 251)}

// ww_bytes is n bytes that tell their place in all that the connection sends.
fn ww_bytes(at int, n int) []u8 {
	return ww_pattern[at % 251..at % 251 + n]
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
	mut buf := []u8{len: 2 * ww_large}
	mut file := os.open(os.executable())! // for the file regions
	mut waited := [2]int{} // steps that left a response waiting, and only pushes
	mut moved := [2]int{} // the same, for the steps that dropped sent bytes (drop_sent)
	for round in 0 .. 300 {
		mut sv := [2]i32{}
		assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM | C.SOCK_NONBLOCK | C.SOCK_CLOEXEC, 0, &sv[0]) == 0
		fd, peer := int(sv[0]), int(sv[1])
		// Some rounds are large enough for drop_sent. They have no file, and check
		// what the client reads.
		scale := if round % 10 < 2 { 400 } else { 1 }
		small := if scale > 1 { 100_000 } else { 4096 } // below any net.core.wmem_max
		C.setsockopt(fd, C.SOL_SOCKET, C.SO_SNDBUF, &small, 4)
		assert epoll.add_fd_to_epoll(ep, fd, client_in()) == 0
		mut push := WwPush{}
		mut cs := state_for(mut st, fd)
		cs.takeover = ww_taken_over
		cs.wake_fn = ww_wake
		cs.sub_state = &push
		cs.no_sendfile = round % 2 == 1
		mut got := 0 // bytes that the client read
		mut total := 0 // bytes the connection was given to send
		mut resp_end := 0 // where the last response ends in them
		mut open := true
		for i := 0; open; i++ {
			n := 1 + rand.intn(6000 * scale)!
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
			held := cs.write_buf.len - cs.write_off
			before := cs.write_off
			match op {
				0, 1 {
					cs.write_buf << ww_bytes(total, n)
					total += n
					if op == 1 && scale == 1 {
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
					push.at = total
					push.step = if i < 100 { core.Step.done } else { core.Step.close }
					total += n
					assert deliver_wake(mut r, ep, fd, .posted, 0, unsafe { nil }, 0, limits, st.inflight,
						st.active_conns, mut st, mut cs, no_state)
					open = unsafe { st.conns[fd] != nil }
				}
				else {
					read := C.vanilla_recv(peer, buf.data, u64(2 * n), 0)
					if read > 0 && scale > 1 {
						same := buf[..read] == ww_bytes(got, read)
						assert same, 'round ${round}, step ${i}: not the bytes at ${got}'
						got += read
					}
					open = handle_writable_plain(ep, fd, cs, st.active_conns, mut st)
				}
			}
			if !open || cs.fin_sent {
				break // closed, or it only waits for its client's end (close_drained)
			}
			unsent := cs.write_buf.len - cs.write_off
			if op !in [2, 3, 4] { // a push behind bytes that wait sends nothing
				assert cs.write_buf.len <= core.max_pending_write_bytes || cs.write_off < unsent || unsent > core.max_pending_write_bytes, 'round ${round}, step ${i}: ${cs.write_off} sent bytes are kept, of ${cs.write_buf.len}'
			}
			pending := unsent + int(cs.file_remaining)
			want := if total - pending < resp_end { i64(1) } else { i64(0) }
			assert st.inflight.n == want, 'round ${round}, step ${i} (${op}): ${pending} bytes wait, the last response ends ${total - resp_end} before the end'
			if pending > 0 {
				kind := if want == 1 { 0 } else { 1 }
				waited[kind]++
				if scale > 1 && held > 0 && cs.write_off < before {
					moved[kind]++
				}
			}
		}
		assert st.inflight.n == 0, 'round ${round}: the closed connection left a count'
		C.close(peer)
		if open {
			discard_while_closing(ep, fd, st.active_conns, mut st, mut cs)
			assert unsafe { st.conns[fd] == nil }, 'round ${round}: open after its client closed'
		}
	}
	assert waited[0] > 1000 && waited[1] > 1000, 'too few waits to mean anything: ${waited}'
	assert moved[0] > 5 && moved[1] > 1, 'too few moves to mean anything: ${moved}'
	file.close()
	C.close(ep)
}

// A move takes every place in the buffer with it, and none before its start.
fn test_a_move_takes_every_place_with_it() {
	sent := core.max_pending_write_bytes
	mut cs := ConnState{
		write_buf: ww_bytes(0, 1000)
		write_off: sent
		drain_off: sent - 1
		http_end:  sent + 200
		resp_end:  sent + 300
		resp_seen: sent + 1000
	}
	cs.write_buf.prepend([]u8{len: sent})
	drop_sent(mut cs)
	assert [cs.write_off, cs.drain_off, cs.http_end, cs.resp_end, cs.resp_seen] == [0, 0, 200,
		300, 1000]
	assert cs.write_buf == ww_bytes(0, 1000)
}

// More than the cap waits: a move would hold the worker, and nothing more comes.
fn test_no_move_of_more_than_the_cap() {
	n := core.max_pending_write_bytes + 1
	mut cs := ConnState{
		write_buf: []u8{len: 2 * n}
		write_off: n
	}
	drop_sent(mut cs)
	assert cs.write_off == n
	cs.write_off++
	drop_sent(mut cs)
	assert cs.write_off == 0 && cs.write_buf.len == n - 1
}
