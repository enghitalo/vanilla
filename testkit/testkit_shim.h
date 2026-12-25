// testkit_shim.h — module-local typedef alias for poll(2)'s pollfd. Other
// modules in a test binary (vtest, server/backend_poll) declare their own V
// bindings for pollfd-shaped structs; aliasing under a testkit_ name keeps
// this module clash-free without importing anything (V C-struct declarations
// are program-wide, so two modules must not bind the same C tag).
#ifndef VANILLA_TESTKIT_SHIM_H
#define VANILLA_TESTKIT_SHIM_H

#include <poll.h>

typedef struct pollfd testkit_pollfd;

// What watch_fd.c.v needs from each OS (see there).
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
static inline int testkit_loop_reads(int kq, int fd) {
	struct kevent k;
	EV_SET(&k, fd, EVFILT_READ, EV_ENABLE, 0, 0, 0);
	return kevent(kq, &k, 1, 0, 0, 0) == 0;
}
// How many TCP sockets below `limit` kqueue kq reads: a worker's connections.
// Only TCP sockets are asked about (testkit_loop_reads rewrites the udata of
// the registration it finds, which is 0 for a connection and the watch's
// generation for a watched fd), so a watched fd must not be a TCP socket
// where this is used.
static inline int testkit_loop_conns(int kq, int limit) {
	int n = 0;
	for (int fd = 0; fd < limit; fd++) {
		struct sockaddr_storage ss;
		socklen_t len = sizeof(ss);
		if (getsockname(fd, (struct sockaddr *)&ss, &len) != 0) continue;
		if (ss.ss_family != AF_INET && ss.ss_family != AF_INET6) continue;
		n += testkit_loop_reads(kq, fd);
	}
	return n;
}
#elif defined(_WIN32)
// Renames the file `from` over `to`, which may be open (with FILE_SHARE_DELETE):
// a rename with POSIX semantics. MoveFileEx replaces no open file, and tcc knows
// neither the call nor its struct. An antivirus may hold a file that was just
// written for a moment, so a refusal is tried again for a second.
static inline int testkit_rename(const char *from, const char *to) {
	struct { DWORD flags; HANDLE root; DWORD len; WCHAR name[1024]; } r;
	WCHAR src[1024], dst[1024];
	BOOL (WINAPI *set_info)(HANDLE, int, void *, DWORD);
	int i, ok = 0;
	*(FARPROC *)&set_info = GetProcAddress(GetModuleHandleA("kernel32.dll"), "SetFileInformationByHandle");
	if (MultiByteToWideChar(CP_UTF8, 0, from, -1, src, 1024) == 0
		|| MultiByteToWideChar(CP_UTF8, 0, to, -1, dst, 1024) == 0) {
		return -1;
	}
	memset(&r, 0, sizeof r);
	r.flags = 1 | 2; // FILE_RENAME_FLAG_REPLACE_IF_EXISTS, _POSIX_SEMANTICS
	r.len = GetFullPathNameW(dst, 1024, r.name, NULL) * sizeof(WCHAR);
	for (i = 0; i < 100 && !ok; i++) {
		HANDLE file = CreateFileW(src, DELETE | SYNCHRONIZE, 7, NULL, OPEN_EXISTING, 0, NULL);
		if (i > 0) Sleep(10);
		if (file == INVALID_HANDLE_VALUE) continue;
		ok = set_info(file, 22 /* FileRenameInfoEx */, &r, sizeof r);
		CloseHandle(file);
	}
	return ok ? 0 : -1;
}
// Whether fd is a connection of a worker (kq is its completion port): one
// that is associated with a port. Windows checks that before it looks at the
// port it is given, here a handle that is none, so nothing changes.
static inline int testkit_loop_reads(int kq, int fd) {
	(void)kq;
	return CreateIoCompletionPort((HANDLE)(INT_PTR)fd, GetCurrentProcess(), 0, 0) == NULL
		&& GetLastError() == ERROR_INVALID_PARAMETER;
}
// How many sockets the workers of this process serve, among the first `limit`
// handles (a handle is a multiple of 4).
static inline int testkit_loop_conns(int kq, int limit) {
	int n = 0, fd;
	for (fd = 4; fd < limit * 4; fd += 4) {
		if (vt_is_socket(fd)) n += testkit_loop_reads(kq, fd);
	}
	return n;
}
#else
static inline int testkit_loop_reads(int kq, int fd) {
	(void)kq;
	(void)fd;
	return 0;
}
static inline int testkit_loop_conns(int kq, int limit) {
	(void)kq;
	(void)limit;
	return 0;
}
#endif

#endif
