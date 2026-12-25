// <sys/resource.h> for the tests on Windows (see socket.h beside it): a
// process may open as many files as it likes.
#ifndef VANILLA_TESTKIT_WINDOWS_RESOURCE_H
#define VANILLA_TESTKIT_WINDOWS_RESOURCE_H

struct rlimit {
	unsigned long long rlim_cur, rlim_max;
};
#define RLIMIT_NOFILE 7

static inline int getrlimit(int resource, struct rlimit *r) {
	(void)resource;
	r->rlim_cur = r->rlim_max = 1 << 20;
	return 0;
}

static inline int setrlimit(int resource, const struct rlimit *r) {
	(void)resource;
	(void)r;
	return 0;
}

#endif
