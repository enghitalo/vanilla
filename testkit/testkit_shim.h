// testkit_shim.h — module-local typedef alias for poll(2)'s pollfd. Other
// modules in a test binary (vtest, server/backend_poll) declare their own V
// bindings for pollfd-shaped structs; aliasing under a testkit_ name keeps
// this module clash-free without importing anything (V C-struct declarations
// are program-wide, so two modules must not bind the same C tag).
#ifndef VANILLA_TESTKIT_SHIM_H
#define VANILLA_TESTKIT_SHIM_H

#include <poll.h>

typedef struct pollfd testkit_pollfd;

// What watch_fd_nix.c.v needs from each OS (see there).
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

#if defined(__linux__)
#include <sys/eventfd.h>
static inline int testkit_eventfd(int ready) {
	return eventfd(ready ? 1 : 0, EFD_NONBLOCK | EFD_CLOEXEC);
}
#else
static inline int testkit_eventfd(int ready) {
	(void)ready;
	return -1;
}
#endif

#if defined(__APPLE__)
#include <sys/event.h>
// Whether fd's EVFILT_READ is registered in kqueue kq. macOS has no public
// way to list a kqueue's registrations, so this asks with a change that
// changes nothing on a connection's own registration (enabled, udata 0), and
// fails with ENOENT when there is none.
static inline int testkit_kq_reads(int kq, int fd) {
	struct kevent k;
	EV_SET(&k, fd, EVFILT_READ, EV_ENABLE, 0, 0, 0);
	return kevent(kq, &k, 1, 0, 0, 0) == 0;
}
#else
static inline int testkit_kq_reads(int kq, int fd) {
	(void)kq;
	(void)fd;
	return 0;
}
#endif

#endif
