// transport_shim.h — module-local typedef aliases for the sockaddr shapes
// transport/ dials with. The socket/ module already declares V bindings for
// `struct sockaddr_in`/`sockaddr_un` under their real C names; aliasing here
// keeps transport/ free of any vanilla import (dependency rule,
// docs/ARCHITECTURE.md) without redeclaring the same C type name twice.
#ifndef VANILLA_TRANSPORT_SHIM_H
#define VANILLA_TRANSPORT_SHIM_H

#include <string.h>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>

typedef struct in_addr transport_in_addr;
typedef struct sockaddr_in transport_sockaddr_in;

// Windows 10; not in the headers that come with tcc.
#ifndef TCP_MAXRT
#define TCP_MAXRT 5
#endif
#ifndef TCP_KEEPIDLE
#define TCP_KEEPIDLE 3
#define TCP_KEEPCNT 16
#define TCP_KEEPINTVL 17
#endif

// transport_tune sets a TCP socket's options (0 leaves one at the OS
// default), best effort: see the other one below. TCP_MAXRT, in whole seconds,
// is TCP_USER_TIMEOUT here.
static inline void transport_tune(int fd, int nodelay, int ka_idle, int ka_intvl, int ka_cnt, int user_timeout_ms) {
	int one = 1, s = (user_timeout_ms + 999) / 1000;
	if (nodelay) setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, (char *)&one, sizeof(one));
	if (ka_idle > 0) {
		setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, (char *)&one, sizeof(one));
		setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, (char *)&ka_idle, sizeof(ka_idle));
		if (ka_intvl > 0) setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, (char *)&ka_intvl, sizeof(ka_intvl));
		if (ka_cnt > 0) setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, (char *)&ka_cnt, sizeof(ka_cnt));
	}
	if (user_timeout_ms > 0) setsockopt(fd, IPPROTO_TCP, TCP_MAXRT, (char *)&s, sizeof(s));
}

// transport_dial: as below, with minus the WSA error for -errno. A process that
// has no server yet may not have started Winsock.
static inline int transport_dial(int family, const void *sa, unsigned int len, int nodelay, int ka_idle, int ka_intvl, int ka_cnt, int user_timeout_ms) {
	u_long on = 1;
	WSADATA wsa;
	int e;
	SOCKET fd = socket(family, SOCK_STREAM, 0);
	if (fd == INVALID_SOCKET && WSAGetLastError() == WSANOTINITIALISED && WSAStartup(0x202, &wsa) == 0)
		fd = socket(family, SOCK_STREAM, 0);
	if (fd == INVALID_SOCKET) return -WSAGetLastError();
	ioctlsocket(fd, FIONBIO, &on);
	SetHandleInformation((HANDLE)fd, HANDLE_FLAG_INHERIT, 0);
	if (family == AF_INET || family == AF_INET6)
		transport_tune((int)fd, nodelay, ka_idle, ka_intvl, ka_cnt, user_timeout_ms);
	if (connect(fd, (const struct sockaddr *)sa, (int)len) != 0 && (e = WSAGetLastError()) != WSAEWOULDBLOCK) {
		closesocket(fd);
		return -e;
	}
	return (int)fd;
}

// transport_socket_error reads SO_ERROR (or the error of reading it).
static inline int transport_socket_error(int fd) {
	int v = 0, len = sizeof(v);
	if (getsockopt(fd, SOL_SOCKET, SO_ERROR, (char *)&v, &len) != 0) return WSAGetLastError();
	return v;
}
#else
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <sys/un.h>

typedef struct in_addr transport_in_addr;
typedef struct sockaddr_in transport_sockaddr_in;
typedef struct sockaddr_un transport_sockaddr_un;

// transport_tune sets a TCP socket's options (0 leaves one at the OS
// default): TCP_NODELAY, keepalive (idle seconds, probe interval, probe count)
// and TCP_USER_TIMEOUT (Linux: how long sent data may stay unacknowledged
// before the kernel drops the connection, the connect's SYN included). macOS
// has that bound as two options, in whole seconds: TCP_CONNECTIONTIMEOUT for
// the connect and TCP_RXT_CONNDROPTIME for data sent afterwards. Best effort:
// an option the platform lacks is skipped.
static inline void transport_tune(int fd, int nodelay, int ka_idle, int ka_intvl, int ka_cnt, int user_timeout_ms) {
	int one = 1;
	if (nodelay) setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
	if (ka_idle > 0) {
		setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
#if defined(TCP_KEEPIDLE)
		setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &ka_idle, sizeof(ka_idle));
#elif defined(TCP_KEEPALIVE)
		setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &ka_idle, sizeof(ka_idle));
#endif
#if defined(TCP_KEEPINTVL)
		if (ka_intvl > 0) setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &ka_intvl, sizeof(ka_intvl));
#endif
#if defined(TCP_KEEPCNT)
		if (ka_cnt > 0) setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &ka_cnt, sizeof(ka_cnt));
#endif
	}
#if defined(TCP_USER_TIMEOUT)
	if (user_timeout_ms > 0) {
		unsigned int t = (unsigned int)user_timeout_ms;
		setsockopt(fd, IPPROTO_TCP, TCP_USER_TIMEOUT, &t, sizeof(t));
	}
#elif defined(TCP_CONNECTIONTIMEOUT) && defined(TCP_RXT_CONNDROPTIME)
	if (user_timeout_ms > 0) {
		int s = (user_timeout_ms + 999) / 1000;
		setsockopt(fd, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &s, sizeof(s));
		setsockopt(fd, IPPROTO_TCP, TCP_RXT_CONNDROPTIME, &s, sizeof(s));
	}
#else
	(void)user_timeout_ms;
#endif
}

// transport_dial starts a non-blocking connect to the sockaddr `sa` (`len`
// bytes, address family `family`) on a new close-on-exec stream socket, tuned
// with transport_tune when it is TCP: the fd (the connect possibly still in
// flight), or -errno. No allocation, no message: a failed dial on a request
// path costs nothing.
static inline int transport_dial(int family, const void *sa, unsigned int len, int nodelay, int ka_idle, int ka_intvl, int ka_cnt, int user_timeout_ms) {
	int fd;
#if defined(SOCK_NONBLOCK) && defined(SOCK_CLOEXEC)
	fd = socket(family, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
	if (fd < 0) return -errno;
#else
	fd = socket(family, SOCK_STREAM, 0);
	if (fd < 0) return -errno;
	int fl = fcntl(fd, F_GETFL, 0);
	if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
		int e = errno;
		close(fd);
		return -e;
	}
#endif
#if defined(SO_NOSIGPIPE)
	{
		// No MSG_NOSIGNAL on macOS: a send to a closed peer must not kill the process.
		int one = 1;
		setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
	}
#endif
	if (family == AF_INET || family == AF_INET6) {
		transport_tune(fd, nodelay, ka_idle, ka_intvl, ka_cnt, user_timeout_ms);
	}
	if (connect(fd, (const struct sockaddr *)sa, (socklen_t)len) != 0 && errno != EINPROGRESS) {
		int e = errno;
		close(fd);
		return -e;
	}
	return fd;
}

// transport_socket_error reads SO_ERROR: 0 once a non-blocking connect has
// completed, else the errno it failed with (or errno if it cannot be read).
static inline int transport_socket_error(int fd) {
	int v = 0;
	socklen_t len = sizeof(v);
	if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &v, &len) != 0) return errno;
	return v;
}

// The Resolver's calls (resolver_nix.c.v): getaddrinfo, the pipes, the wait.
#include <netdb.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <time.h>

#if defined(__linux__)
// A GNU extension (glibc and musl have it): declared here, as <unistd.h> may
// already be in without _GNU_SOURCE.
extern int pipe2(int pipefd[2], int flags);
#endif

// transport_resolved is one resolved address, as transport_resolve copies it out.
typedef struct {
	int family;
	unsigned int len;
	unsigned char data[128];
} transport_resolved;

// transport_resolve resolves host:port (getaddrinfo, TCP) into out[0..max):
// the count of IPv4 / IPv6 addresses, in getaddrinfo's order, or -1 with the
// getaddrinfo error in *gai_err. Blocking: call it at startup or on a
// resolver's lookup thread, never on a worker.
static inline int transport_resolve(const char *host, const char *port, transport_resolved *out, int max, int *gai_err) {
	struct addrinfo hints, *res = NULL, *ai;
	memset(&hints, 0, sizeof(hints));
	hints.ai_family = AF_UNSPEC;
	hints.ai_socktype = SOCK_STREAM;
	int rc = getaddrinfo(host, port, &hints, &res);
	if (rc != 0) {
		*gai_err = rc;
		return -1;
	}
	int n = 0;
	for (ai = res; ai != NULL && n < max; ai = ai->ai_next) {
		if (ai->ai_family != AF_INET && ai->ai_family != AF_INET6) continue;
		if (ai->ai_addrlen == 0 || ai->ai_addrlen > sizeof(out[n].data)) continue;
		out[n].family = ai->ai_family;
		out[n].len = (unsigned int)ai->ai_addrlen;
		memcpy(out[n].data, ai->ai_addr, ai->ai_addrlen);
		n++;
	}
	freeaddrinfo(res);
	return n;
}

// transport_pipe opens a non-blocking, close-on-exec pipe: 0, or -errno. On
// macOS the pipe raises no SIGPIPE (F_SETNOSIGPIPE): a write without a reader
// fails with EPIPE, which transport_block_sigpipe cannot ensure there.
static inline int transport_pipe(int *fds) {
#if defined(__linux__)
	return pipe2(fds, O_NONBLOCK | O_CLOEXEC) == 0 ? 0 : -errno;
#else
	if (pipe(fds) != 0) return -errno;
	for (int i = 0; i < 2; i++) {
		fcntl(fds[i], F_SETFL, fcntl(fds[i], F_GETFL, 0) | O_NONBLOCK);
		fcntl(fds[i], F_SETFD, FD_CLOEXEC);
#if defined(F_SETNOSIGPIPE)
		fcntl(fds[i], F_SETNOSIGPIPE, 1);
#endif
	}
	return 0;
#endif
}

// transport_block_sigpipe blocks SIGPIPE on the calling thread: a write to a
// pipe without a reader then fails with EPIPE instead of killing the process.
// That holds on Linux, which sends the signal to the writing thread. macOS
// sends it to the process, where any thread that has not blocked it takes it:
// there only an fd that raises none is safe, as transport_pipe's and
// transport_dial's are.
static inline void transport_block_sigpipe(void) {
	sigset_t set;
	sigemptyset(&set);
	sigaddset(&set, SIGPIPE);
	pthread_sigmask(SIG_BLOCK, &set, NULL);
}

// transport_poll polls one fd for `events` (POLLIN / POLLOUT) up to timeout_ms
// (0: just look, < 0: no timeout): the revents, 0 on timeout, -1 on error. A
// signal does not start the wait over: the GC stops every thread with two, and
// a thread that waits longer than the time between two collections would never
// see its timeout.
static inline int transport_poll(int fd, int events, int timeout_ms) {
	struct pollfd p;
	p.fd = fd;
	p.events = (short)events;
	p.revents = 0;
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	long long end = t.tv_sec * 1000LL + t.tv_nsec / 1000000 + timeout_ms;
	int left = timeout_ms;
	for (;;) {
		int r = poll(&p, 1, left);
		if (r >= 0) return r == 0 ? 0 : p.revents;
		if (errno != EINTR) return -1;
		if (timeout_ms < 0) continue;
		clock_gettime(CLOCK_MONOTONIC, &t);
		long long rest = end - (t.tv_sec * 1000LL + t.tv_nsec / 1000000);
		left = rest > 0 ? (int)rest : 0;
	}
}

// transport_wait is transport_poll for readability: > 0 when readable (or
// failed), 0 on timeout, -1 on error.
static inline int transport_wait(int fd, int timeout_ms) {
	return transport_poll(fd, POLLIN, timeout_ms);
}
#endif

// transport_ip_addr parses the IPv4 or IPv6 literal `ip` (NUL-terminated, no
// brackets or zone) into a sockaddr for `port` in `out` (at least
// sizeof(struct sockaddr_in6) bytes, zeroed here): its length, or 0 if `ip` is
// neither. A zone is refused here: macOS's inet_pton takes `fe80::1%en0` and
// drops the zone, which would dial another address than the one written.
static inline unsigned int transport_ip_addr(const char *ip, int port, void *out, int *family) {
	struct sockaddr_in *v4 = (struct sockaddr_in *)out;
	struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)out;
	memset(out, 0, sizeof(struct sockaddr_in6));
	if (strchr(ip, '%') != NULL) return 0;
	if (inet_pton(AF_INET, ip, &v4->sin_addr) == 1) {
		v4->sin_family = AF_INET;
		v4->sin_port = htons((unsigned short)port);
		*family = AF_INET;
		return sizeof(struct sockaddr_in);
	}
	memset(out, 0, sizeof(struct sockaddr_in6));
	if (inet_pton(AF_INET6, ip, &v6->sin6_addr) == 1) {
		v6->sin6_family = AF_INET6;
		v6->sin6_port = htons((unsigned short)port);
		*family = AF_INET6;
		return sizeof(struct sockaddr_in6);
	}
	return 0;
}

#endif
