// vtest build: linux
module server

import core
import io_uring
import os
import socket

fn C.socketpair(domain int, typ int, protocol int, sv &i32) int
fn C.close(fd int) int

// A worker that ends frees its connections' buffers once iou_empty_ring gives
// true, so no recv may be posted by then: the kernel would write to them. Not
// to be seen from outside: iou_empty_ring shuts the sockets down first.
fn test_no_recv_is_posted_once_the_ring_is_empty() {
	$if linux {
		if iou_unavailable_reason() != '' {
			assert os.getenv('VANILLA_REQUIRE_IOURING') == '', iou_unavailable_reason()
			eprintln('[test] io_uring unavailable (${iou_unavailable_reason()}); skipping')
			return
		}
		mut w := &io_uring.Worker{}
		io_uring.pool_init(mut w)
		iou_init_ring(&w.ring, 256, true) or { panic(err) }
		mut env := &IouEnv{
			worker:  w
			life:    &IouLife{
				stop:      &core.Counter{}
				drain:     &core.Counter{}
				listeners: &socket.Listeners{}
			}
			watches: []IouWatchEntry{len: 64}
		}
		mut fds := []int{}
		for i in 0 .. 5 {
			mut sv := [i32(-1), -1]! // C ints
			assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0
			fds << [int(sv[0]), int(sv[1])]
			mut c := io_uring.pool_acquire_from_ptr(w, sv[0])
			c.conn_id = u64(i + 1)
			assert io_uring.prepare_recv(&w.ring, mut *c)
		}
		assert io_uring.submit(&w.ring) == 5
		assert env.iou_empty_ring()
		ts := io_uring.KernelTimespec{
			tv_nsec: 50_000_000
		}
		io_uring.submit_and_wait_timeout(&w.ring, 1, &ts)
		mut cqes := unsafe { [io_uring.drain_batch]&io_uring.Cqe{} }
		assert io_uring.peek_batch_cqe(&w.ring, &cqes[0], 8) == 0, 'a recv was still posted'
		io_uring.queue_exit(&w.ring)
		for fd in fds {
			C.close(fd)
		}
	}
}
