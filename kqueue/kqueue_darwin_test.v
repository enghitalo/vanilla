// vtest build: macos
// The timer and user-event wrappers the kqueue worker's server push rests on
// (server/push_darwin.c.v, server/mailbox_darwin.c.v): what each reports,
// with which udata, and when.
module kqueue

import time

// one waits up to ms for one event of kq.
fn one(kq int, ms int) ?C.kevent {
	mut evs := [1]C.kevent{}
	if wait_kqueue(kq, &evs[0], 1, ms) == 1 {
		return evs[0]
	}
	return none
}

fn test_user_event_reports_once_per_burst_of_triggers() {
	kq := create_kqueue_fd()
	assert kq >= 0
	defer {
		C.close(kq)
	}
	assert add_user_event(kq, 1, voidptr(7)) == 0
	assert one(kq, 20) == none, 'an event nobody triggered reported'
	// Two triggers, one of them from another thread, before anyone waits.
	assert trigger_user_event(kq, 1, voidptr(7)) == 0
	t := spawn trigger_user_event(kq, 1, voidptr(7))
	assert t.wait() == 0
	ev := one(kq, 1000) or {
		assert false, 'a triggered event did not report'
		return
	}
	assert ev.filter == evfilt_user && ev.ident == 1 && ev.udata == voidptr(7)
	assert one(kq, 20) == none, 'ev_clear: one report per burst'
	// It is still there: the next trigger reports again.
	assert trigger_user_event(kq, 1, voidptr(7)) == 0
	assert one(kq, 1000) != none
}

fn test_a_trigger_sets_the_udata_the_event_carries() {
	kq := create_kqueue_fd()
	defer {
		C.close(kq)
	}
	assert add_user_event(kq, 1, voidptr(7)) == 0
	assert trigger_user_event(kq, 1, unsafe { nil }) == 0
	ev := one(kq, 1000) or {
		assert false
		return
	}
	// Why every trigger passes the udata the event was added with.
	assert ev.udata == unsafe { nil }
}

fn test_a_trigger_wakes_a_blocked_wait() {
	kq := create_kqueue_fd()
	defer {
		C.close(kq)
	}
	assert add_user_event(kq, 1, voidptr(7)) == 0
	t := spawn fn [kq] () int {
		time.sleep(50 * time.millisecond)
		return trigger_user_event(kq, 1, voidptr(7))
	}()
	sw := time.new_stopwatch()
	ev := one(kq, 5000) or {
		assert false, 'the wait was not woken'
		return
	}
	took := sw.elapsed().milliseconds()
	assert t.wait() == 0
	assert ev.filter == evfilt_user
	assert took >= 40 && took < 2000, 'woken after ${took} ms'
}

fn test_timer_reports_once_at_its_deadline() {
	kq := create_kqueue_fd()
	defer {
		C.close(kq)
	}
	sw := time.new_stopwatch()
	assert arm_timer(kq, 99, 60, voidptr(3)) == 0
	assert one(kq, 20) == none, 'a 60 ms timer reported within 20 ms'
	ev := one(kq, 2000) or {
		assert false, 'the timer did not report'
		return
	}
	took := sw.elapsed().milliseconds()
	assert ev.filter == evfilt_timer && ev.ident == 99 && ev.udata == voidptr(3)
	assert took >= 55 && took < 1000, 'a 60 ms timer reported after ${took} ms'
	assert one(kq, 150) == none, 'a one-shot timer reported twice'
	// Reported, so gone: nothing to delete.
	assert delete_timer(kq, 99) < 0 && C.errno == C.ENOENT
}

fn test_arming_a_pending_timer_replaces_it() {
	kq := create_kqueue_fd()
	defer {
		C.close(kq)
	}
	sw := time.new_stopwatch()
	assert arm_timer(kq, 5, 40, voidptr(1)) == 0
	assert arm_timer(kq, 5, 200, voidptr(2)) == 0
	ev := one(kq, 3000) or {
		assert false, 'the timer did not report'
		return
	}
	took := sw.elapsed().milliseconds()
	assert ev.udata == voidptr(2), 'the first arming reported'
	assert took >= 190, 'the first deadline was kept: ${took} ms'
	assert one(kq, 100) == none, 'both armings reported'
}

fn test_a_deleted_timer_does_not_report() {
	kq := create_kqueue_fd()
	defer {
		C.close(kq)
	}
	assert arm_timer(kq, 5, 40, voidptr(1)) == 0
	assert delete_timer(kq, 5) == 0
	assert one(kq, 150) == none, 'a deleted timer reported'
}

// A timer that expired but whose event nobody read yet, armed again: what
// does the kqueue report? The worker's wake_after depends on the answer
// (server/push_darwin.c.v: a connection re-arms its timer from a frame that
// was served while the timer's event waited).
fn test_arming_an_expired_unread_timer_replaces_it() {
	kq := create_kqueue_fd()
	assert kq >= 0
	defer {
		C.close(kq)
	}
	assert arm_timer(kq, 9, 20, voidptr(1)) == 0
	time.sleep(60 * time.millisecond) // expired, unread
	assert arm_timer(kq, 9, 300, voidptr(2)) == 0
	mut evs := [4]C.kevent{}
	sw := time.new_stopwatch()
	early := wait_kqueue(kq, &evs[0], 4, 100)
	assert early == 0, 'the expired timer still reported after it was armed again (udata ${u64(evs[0].udata)})'
	n := wait_kqueue(kq, &evs[0], 4, 1000)
	assert n == 1 && evs[0].udata == voidptr(2)
	took := sw.elapsed().milliseconds()
	assert took >= 250, 'the new deadline was ${took} ms'
}
