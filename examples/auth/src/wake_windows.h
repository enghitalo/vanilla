// A pair of connected sockets, for wake_windows.c.v: Windows has no
// socketpair(2).
#ifndef VANILLA_EXAMPLE_AUTH_WAKE_WINDOWS_H
#define VANILLA_EXAMPLE_AUTH_WAKE_WINDOWS_H

#include <string.h>
#include <winsock2.h>

// auth_socket_pair sets fds to two TCP sockets connected to each other over
// loopback, and returns 0, or -1 when it cannot. Any process on this machine can
// connect to the listener first, and what comes through the pair says whether a
// password was right: the accepted socket is only used when its peer is the
// socket connected here.
static inline int auth_socket_pair(int *fds) {
	struct sockaddr_in at, ours, peer;
	int len = sizeof at, on = 1, ok;
	SOCKET listener = socket(AF_INET, SOCK_STREAM, 0);
	SOCKET to = socket(AF_INET, SOCK_STREAM, 0);
	SOCKET from = INVALID_SOCKET;
	memset(&at, 0, sizeof at);
	at.sin_family = AF_INET;
	at.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	// Exclusive: no other process may bind this port as well.
	ok = setsockopt(listener, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, (const char *)&on, sizeof on) == 0
		&& bind(listener, (struct sockaddr *)&at, sizeof at) == 0 && listen(listener, 8) == 0
		&& getsockname(listener, (struct sockaddr *)&at, &len) == 0
		&& connect(to, (struct sockaddr *)&at, sizeof at) == 0
		&& (from = accept(listener, NULL, NULL)) != INVALID_SOCKET
		&& getsockname(to, (struct sockaddr *)&ours, &len) == 0
		&& getpeername(from, (struct sockaddr *)&peer, &len) == 0
		&& ours.sin_port == peer.sin_port && ours.sin_addr.s_addr == peer.sin_addr.s_addr;
	closesocket(listener);
	if (!ok) {
		closesocket(to);
		closesocket(from);
		return -1;
	}
	fds[0] = (int)from;
	fds[1] = (int)to;
	return 0;
}

#endif
