// <sys/socket.h> for the tests on Windows: the POSIX calls the end-to-end
// tests make (pipe, socketpair, read, write, close, fcntl, poll, ...), over
// Winsock, so that one check runs on every backend. A test file, or testkit,
// that includes <sys/socket.h> finds this one with
//     #flag windows -I @VMODROOT/testkit/windows
// Tests only: nothing in the server includes it.
//
// A pipe and a socketpair are both a connected pair of TCP sockets: a fd that
// a request parks on must be a socket there (server/async_windows.c.v). Only
// the calls and the errors the tests look at are made alike. read, write and
// close take the C runtime's descriptors (os.open) too; those are small
// numbers, and a socket's is a multiple of 4.
#ifndef VANILLA_TESTKIT_WINDOWS_SOCKET_H
#define VANILLA_TESTKIT_WINDOWS_SOCKET_H

#include <winsock2.h>
#include <windows.h>
#include <errno.h>
#include <fcntl.h>
#include <io.h>
#include <signal.h>
#include <stdlib.h>
#include <time.h>

#define MSG_NOSIGNAL 0
#define MSG_DONTWAIT 0x40000000
#define SHUT_RD SD_RECEIVE
#define SHUT_WR SD_SEND
#define SHUT_RDWR SD_BOTH
#define O_NONBLOCK 0x4000
#define F_GETFD 1
#define F_SETFD 2
#define F_GETFL 3
#define F_SETFL 4
#define F_DUPFD_CLOEXEC 1030
#define FD_CLOEXEC 1
#ifndef SIGPIPE
#define SIGPIPE 13
#endif
// Not in the errno.h that comes with tcc.
#ifndef ECONNRESET
#define ECONNRESET 108
#define ENOTCONN 126
#endif
#ifndef CLOCK_PROCESS_CPUTIME_ID
#define CLOCK_PROCESS_CPUTIME_ID 2
#endif

// Which sockets are the write end of a pipe, by number / 4.
static unsigned char vt_pipe_write_end[1 << 16];

// Whether fd can be a socket. The process also holds handles that it inherited,
// and a Winsock call on a pipe that another process is reading waits until that
// read ends: every program that a GitHub runner starts has such a pipe of the
// runner. The access a handle was opened with tells them apart, and asking for
// it leaves the pipe alone: a socket's has WRITE_DAC, a pipe's does not.
static inline int vt_maybe_socket(int fd) {
	static LONG (WINAPI *query)(HANDLE, int, void *, ULONG, ULONG *);
	ULONG info[14]; // a PUBLIC_OBJECT_BASIC_INFORMATION: info[1] is the access
	if (fd <= 2 || (fd & 3) != 0) return 0;
	if (query == NULL) *(FARPROC *)&query = GetProcAddress(GetModuleHandleA("ntdll.dll"), "NtQueryObject");
	return query((HANDLE)(ULONG_PTR)fd, 0, info, sizeof info, NULL) >= 0 && (info[1] & WRITE_DAC) != 0;
}

static inline int vt_is_socket(int fd) {
	int type, len = sizeof type;
	return vt_maybe_socket(fd) && getsockopt(fd, SOL_SOCKET, SO_TYPE, (char *)&type, &len) == 0;
}

// Sets errno as POSIX would after a Winsock call returned r.
static inline int vt_result(int r) {
	int e;
	if (r >= 0) return r;
	e = WSAGetLastError();
	errno = e == WSAEWOULDBLOCK ? EAGAIN : e == WSAEINTR ? EINTR : e == WSAENOTSOCK ? EBADF
		: e == WSAENOTCONN ? ENOTCONN : e == WSAECONNRESET ? ECONNRESET : EPIPE;
	WSASetLastError(e);
	return r;
}

// Takes POSIX's POLLIN (1) and POLLOUT (4) as well as Winsock's own.
static inline int vt_poll(void *fds, unsigned long long n, int timeout) {
	WSAPOLLFD *p = (WSAPOLLFD *)fds;
	unsigned long long i;
	for (i = 0; i < n; i++) {
		if (p[i].events & 1) p[i].events = (SHORT)((p[i].events & ~1) | POLLRDNORM);
		if (p[i].events & 4) p[i].events = (SHORT)((p[i].events & ~4) | POLLWRNORM);
	}
	return vt_result(WSAPoll(p, (ULONG)n, timeout));
}

// Whether one of `events` is there on fd now.
static inline int vt_ready(int fd, SHORT events) {
	WSAPOLLFD p;
	p.fd = fd;
	p.events = events;
	p.revents = 0;
	return WSAPoll(&p, 1, 0) != 0;
}

static inline int vt_recv(int fd, void *buf, unsigned long long n, int flags) {
	if (flags & MSG_DONTWAIT) {
		if (!vt_ready(fd, POLLRDNORM)) {
			WSASetLastError(WSAEWOULDBLOCK);
			return vt_result(-1);
		}
		flags &= ~MSG_DONTWAIT;
	}
	return vt_result(recv(fd, (char *)buf, (int)n, flags));
}

static inline int vt_send(int fd, const void *buf, unsigned long long n, int flags) {
	if (flags & MSG_DONTWAIT) {
		if (!vt_ready(fd, POLLWRNORM)) {
			WSASetLastError(WSAEWOULDBLOCK);
			return vt_result(-1);
		}
		flags &= ~MSG_DONTWAIT;
	}
	return vt_result(send(fd, (const char *)buf, (int)n, flags));
}

static inline int vt_read(int fd, void *buf, unsigned long long n) {
	int r = vt_maybe_socket(fd) ? recv(fd, (char *)buf, (int)n, 0) : -2;
	return r == -2 || (r < 0 && WSAGetLastError() == WSAENOTSOCK) ? _read(fd, buf, (unsigned)n) : vt_result(r);
}

// The first write to a pipe whose read end is closed fails, as POSIX has it: a
// TCP socket takes one more before it learns.
static inline int vt_write(int fd, const void *buf, unsigned long long n) {
	int r = -2;
	if (vt_maybe_socket(fd)) {
		if ((unsigned)fd >> 2 < sizeof vt_pipe_write_end && vt_pipe_write_end[fd >> 2]
			&& vt_ready(fd, POLLRDNORM)) {
			WSASetLastError(WSAESHUTDOWN);
			return vt_result(-1);
		}
		r = send(fd, (const char *)buf, (int)n, 0);
	}
	return r == -2 || (r < 0 && WSAGetLastError() == WSAENOTSOCK) ? _write(fd, buf, (unsigned)n) : vt_result(r);
}

static inline int vt_close(int fd) {
	if (!vt_is_socket(fd)) return _close(fd);
	if ((unsigned)fd >> 2 < sizeof vt_pipe_write_end) vt_pipe_write_end[fd >> 2] = 0;
	return vt_result(closesocket(fd));
}

// Two connected sockets. One listener serves every pair of the process, so
// that a pair takes two numbers, the first ones free.
static inline int vt_socketpair(int *sv) {
	static volatile LONG busy;
	static SOCKET listener = INVALID_SOCKET;
	static struct sockaddr_in at;
	int len = sizeof at, one = 1, ok = 0;
	SOCKET a = INVALID_SOCKET, b = INVALID_SOCKET;
	WSADATA wsa;
	while (InterlockedExchange(&busy, 1) != 0) Sleep(0);
	if (listener == INVALID_SOCKET && WSAStartup(0x202, &wsa) == 0) {
		listener = socket(AF_INET, SOCK_STREAM, 0);
		at.sin_family = AF_INET;
		at.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
		if (bind(listener, (struct sockaddr *)&at, sizeof at) != 0 || listen(listener, 8) != 0
			|| getsockname(listener, (struct sockaddr *)&at, &len) != 0) {
			closesocket(listener);
			listener = INVALID_SOCKET;
		}
	}
	if (listener != INVALID_SOCKET && (a = socket(AF_INET, SOCK_STREAM, 0)) != INVALID_SOCKET) {
		ok = connect(a, (struct sockaddr *)&at, sizeof at) == 0
			&& (b = accept(listener, NULL, NULL)) != INVALID_SOCKET;
	}
	InterlockedExchange(&busy, 0);
	if (!ok) {
		if (a != INVALID_SOCKET) closesocket(a);
		return vt_result(-1);
	}
	setsockopt(a, IPPROTO_TCP, TCP_NODELAY, (char *)&one, sizeof one);
	setsockopt(b, IPPROTO_TCP, TCP_NODELAY, (char *)&one, sizeof one);
	sv[0] = (int)a;
	sv[1] = (int)b;
	if (a >> 2 < sizeof vt_pipe_write_end) vt_pipe_write_end[a >> 2] = 0;
	if (b >> 2 < sizeof vt_pipe_write_end) vt_pipe_write_end[b >> 2] = 0;
	return 0;
}

// A timeout comes as a struct timeval of 16 bytes; Winsock takes milliseconds.
static inline int vt_setsockopt(int fd, int level, int opt, const void *val, int len) {
	DWORD ms;
	if (level == SOL_SOCKET && (opt == SO_RCVTIMEO || opt == SO_SNDTIMEO) && len == 16) {
		ms = (DWORD)(((const long long *)val)[0] * 1000 + ((const long long *)val)[1] / 1000);
		return vt_result(setsockopt(fd, level, opt, (const char *)&ms, sizeof ms));
	}
	return vt_result(setsockopt(fd, level, opt, (const char *)val, len));
}

static inline int vt_pipe(int *fds) {
	if (vt_socketpair(fds) != 0) return -1;
	if ((unsigned)fds[1] >> 2 < sizeof vt_pipe_write_end) vt_pipe_write_end[fds[1] >> 2] = 1;
	return 0;
}

// Another number for socket fd.
static inline int vt_dup(int fd) {
	WSAPROTOCOL_INFOW info;
	if (WSADuplicateSocketW(fd, GetCurrentProcessId(), &info) != 0) return vt_result(-1);
	return vt_result((int)WSASocketW(FROM_PROTOCOL_INFO, FROM_PROTOCOL_INFO, FROM_PROTOCOL_INFO, &info, 0, WSA_FLAG_OVERLAPPED));
}

// Another number for socket fd: n if it is free, else some other one. Windows
// lets nobody choose, so this takes the free numbers up until n comes by, and
// gives n back right before the call: the number given back last is taken
// first. WSADuplicateSocketW opens handles of its own before the socket's, so
// n goes back before as many others as they take, which is found by trying.
static inline int vt_dup_at(int fd, int n) {
	enum { most = 16384 };
	HANDLE *held = (HANDLE *)malloc(most * sizeof(HANDLE));
	HANDLE last;
	int s = -1, count = 0, others, at, i;
	for (others = 1; others <= 8 && s != n; others++) {
		if (s != -1) closesocket(s);
		for (at = -1; count < most && (at < 0 || count < 4); count++) {
			if ((held[count] = CreateEventW(NULL, FALSE, FALSE, NULL)) == NULL) break;
			if ((int)(ULONG_PTR)held[count] == n) at = count;
		}
		if (at >= 0) {
			last = held[count - 1];
			held[count - 1] = held[at];
			held[at] = last;
		}
		for (i = 0; i <= others % 4; i++) CloseHandle(held[--count]);
		s = vt_dup(fd);
	}
	while (count > 0) CloseHandle(held[--count]);
	free(held);
	return s;
}

// Closes the socket that has number n, if one does.
static inline int vt_dup2(int fd, int n) {
	int d;
	if (vt_is_socket(n)) closesocket(n);
	d = vt_dup_at(fd, n);
	if (d >= 0 && d != n) {
		closesocket(d);
		errno = EMFILE;
		return -1;
	}
	return d;
}

// What tells one connection from another, whatever number it has: its ports.
// 0: fd is not a TCP connection.
static inline unsigned long long vt_socket_id(int fd) {
	struct sockaddr_in a, b;
	int la = sizeof a, lb = sizeof b;
	if (!vt_maybe_socket(fd) || getsockname(fd, (struct sockaddr *)&a, &la) != 0
		|| getpeername(fd, (struct sockaddr *)&b, &lb) != 0) return 0;
	return (unsigned long long)a.sin_port << 16 | b.sin_port;
}

// How many sockets the process has open, among the first 4096 numbers.
static inline int vt_open_sockets(void) {
	int fd, n = 0;
	for (fd = 4; fd < 4 * 4096; fd += 4) n += vt_is_socket(fd);
	return n;
}

// F_GETFL never has O_NONBLOCK in it: Winsock does not tell.
static inline int vt_fcntl(int fd, int cmd, int arg) {
	u_long on = (arg & O_NONBLOCK) != 0;
	DWORD flags;
	if (cmd == F_DUPFD_CLOEXEC) return vt_dup_at(fd, arg);
	if (cmd == F_SETFL) return vt_result(ioctlsocket(fd, FIONBIO, &on));
	if (cmd == F_GETFD && vt_is_socket(fd))
		return GetHandleInformation((HANDLE)(ULONG_PTR)fd, &flags) && !(flags & HANDLE_FLAG_INHERIT) ? FD_CLOEXEC : 0;
	if (vt_is_socket(fd) || (fd >= 0 && fd < 2048 && _get_osfhandle(fd) != -1)) return 0;
	errno = EBADF;
	return -1;
}

// The CPU time of the process, in microseconds (clock() is wall time here).
static inline long long vt_cpu_us(void) {
	FILETIME created, ended, kernel, user;
	GetProcessTimes(GetCurrentProcess(), &created, &ended, &kernel, &user);
	return (((long long)kernel.dwHighDateTime << 32 | kernel.dwLowDateTime)
		+ ((long long)user.dwHighDateTime << 32 | user.dwLowDateTime)) / 10;
}

// The bytes in use in the process's heap, where the C runtime's malloc and the
// system's own code allocate.
static inline long long vt_heap_bytes(void) {
	PROCESS_HEAP_ENTRY e;
	long long n = 0;
	e.lpData = NULL;
	HeapLock(GetProcessHeap());
	while (HeapWalk(GetProcessHeap(), &e)) {
		if (e.wFlags & PROCESS_HEAP_ENTRY_BUSY) n += e.cbData;
	}
	HeapUnlock(GetProcessHeap());
	return n;
}

static inline int vt_clock_gettime(int clk, struct timespec *ts) {
	long long us = vt_cpu_us(); // CLOCK_PROCESS_CPUTIME_ID, the one the tests read
	(void)clk;
	ts->tv_sec = us / 1000000;
	ts->tv_nsec = (long)(us % 1000000) * 1000;
	return 0;
}

#define poll(fds, n, timeout) vt_poll(fds, n, timeout)
#define recv(fd, buf, n, flags) vt_recv(fd, buf, n, flags)
#define send(fd, buf, n, flags) vt_send(fd, buf, n, flags)
#define read(fd, buf, n) vt_read(fd, buf, n)
#define write(fd, buf, n) vt_write(fd, buf, n)
#define close(fd) vt_close(fd)
#define pipe(fds) vt_pipe(fds)
#define socketpair(domain, type, protocol, sv) vt_socketpair(sv)
#define fcntl(fd, cmd, arg) vt_fcntl(fd, cmd, arg)
#define dup(fd) vt_dup(fd)
#define dup2(fd, n) vt_dup2(fd, n)
#define setsockopt(fd, level, opt, val, len) vt_setsockopt(fd, level, opt, val, len)
#define clock() vt_cpu_us()
#define clock_gettime(clk, ts) vt_clock_gettime(clk, ts)
#define signal(sig, handler) ((sig) == SIGPIPE ? SIG_DFL : signal(sig, handler))

#endif
