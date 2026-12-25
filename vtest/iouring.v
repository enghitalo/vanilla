module vtest

import os
import server

// iouring_ready tells an io_uring test whether to run. Where the backend is
// unavailable it prints why and returns false (the test skips), unless
// VANILLA_REQUIRE_IOURING is set: then it returns the reason as an error, so
// that a run meant to exercise io_uring cannot pass by skipping.
//
//	if !vtest.iouring_ready()! {
//		return
//	}
pub fn iouring_ready() !bool {
	why := server.iou_unavailable_reason()
	if why == '' {
		return true
	}
	if os.getenv('VANILLA_REQUIRE_IOURING') != '' {
		return error('VANILLA_REQUIRE_IOURING is set, but io_uring is unavailable (${why})')
	}
	eprintln('[test] io_uring unavailable (${why}); skipping')
	return false
}
