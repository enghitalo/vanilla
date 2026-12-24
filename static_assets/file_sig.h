#ifndef VANILLA_SA_FILE_SIG_H
#define VANILLA_SA_FILE_SIG_H

/*
 * File signatures for static_assets' follow-the-disk mode.
 *
 * A representation is rebuilt when the signature of its file differs from the
 * one it was built from, by inequality and never by "newer mtime": a rename of
 * a new inode, a `cp -p` restore that puts an older mtime back and an in-place
 * rewrite all change at least one of (dev, ino, size, mtime_ns, ctime_ns).
 * ctime cannot be set from userspace, so a replacement that reuses an inode
 * number and restores size and mtime still differs. Nanosecond timestamps are
 * read here because V's os.Stat only has seconds.
 *
 * Only regular files are served: a stat of anything else (a FIFO, a directory,
 * a device put where the file was) fails like a missing file, so the last good
 * version keeps being served. open() is non-blocking so that a FIFO cannot
 * block the worker that opens it; O_NONBLOCK has no effect on reads (pread,
 * sendfile) of a regular file.
 *
 * A regular file with no link left (st_nlink 0) fails too: it is the outgoing
 * version of a file being replaced. rename(2) updates the ctime and link count
 * of the file it replaces before the name points at the new one, so a stat in
 * that gap sees the old file with a new signature; without this check it would
 * be republished as a duplicate snapshot of the version on its way out. The
 * two updates are not one atomic step, so such a duplicate stays possible,
 * only much rarer.
 *
 * vanilla_sa_now_ms() is the clock of the revalidate_ms window. On Linux it is
 * CLOCK_MONOTONIC_COARSE, served from the vDSO in a few nanoseconds, so a
 * request that is not due for a stat pays one clock read and one compare.
 *
 * On Windows the signature is read from a handle: the volume's serial number,
 * the file's index, size and time of the last write, and the time of the last
 * change of any kind (0 under tcc, whose headers lack that call). A file is
 * opened with every share mode, so others can still write to it, rename it and
 * delete it while it is served from disk. MoveFileEx is the exception: it never
 * replaces a file that is open. See static_assets.v for what replaces one.
 */

#include <stdint.h>

typedef struct vanilla_sa_sig {
	uint64_t dev;
	uint64_t ino;
	int64_t  size;
	int64_t  mtime_ns;
	int64_t  ctime_ns;
} vanilla_sa_sig;

#if defined(_WIN32)

#include <windows.h>
#include <fcntl.h>
#include <io.h>

// The most UTF-16 units in a path, with its end: a longer one is not opened.
#define VANILLA_SA_PATH_MAX 4096

static inline HANDLE vanilla_sa_handle(const char* path, DWORD access, DWORD flags) {
	WCHAR wide[VANILLA_SA_PATH_MAX];
	if (MultiByteToWideChar(CP_UTF8, 0, path, -1, wide, VANILLA_SA_PATH_MAX) == 0) {
		return INVALID_HANDLE_VALUE;
	}
	return CreateFileW(wide, access, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
		OPEN_EXISTING, flags, NULL);
}

// A FILETIME (100 ns units since 1601) as nanoseconds since 1970.
static inline int64_t vanilla_sa_ns(uint64_t filetime) {
	return (int64_t)((filetime - 116444736000000000ULL) * 100u);
}

static inline int vanilla_sa_fill(HANDLE file, vanilla_sa_sig* out) {
	BY_HANDLE_FILE_INFORMATION info;
	if (GetFileType(file) != FILE_TYPE_DISK || !GetFileInformationByHandle(file, &info)
		|| (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0 || info.nNumberOfLinks == 0) {
		return -1;
	}
	out->dev = info.dwVolumeSerialNumber;
	out->ino = (uint64_t)info.nFileIndexHigh << 32 | info.nFileIndexLow;
	out->size = (int64_t)((uint64_t)info.nFileSizeHigh << 32 | info.nFileSizeLow);
	out->mtime_ns = vanilla_sa_ns((uint64_t)info.ftLastWriteTime.dwHighDateTime << 32
		| info.ftLastWriteTime.dwLowDateTime);
#if defined(__TINYC__)
	out->ctime_ns = 0;
#else
	{
		FILE_BASIC_INFO times;
		if (!GetFileInformationByHandleEx(file, FileBasicInfo, &times, sizeof(times))) {
			return -1;
		}
		out->ctime_ns = vanilla_sa_ns((uint64_t)times.ChangeTime.QuadPart);
	}
#endif
	return 0;
}

// Opens a file for reading, as an fd of the C runtime; it is not inherited by
// child processes. FILE_FLAG_OVERLAPPED lets several workers read it at once
// (core/regular_file_windows.h).
static inline int vanilla_sa_open(const char* path) {
	HANDLE file = vanilla_sa_handle(path, GENERIC_READ, FILE_FLAG_OVERLAPPED);
	int fd;
	if (file == INVALID_HANDLE_VALUE) {
		return -1;
	}
	fd = _open_osfhandle((intptr_t)file, _O_RDONLY | _O_BINARY | _O_NOINHERIT);
	if (fd < 0) {
		CloseHandle(file);
	}
	return fd;
}

static inline void vanilla_sa_close(int fd) {
	_close(fd);
}

// 0 and `*out` filled, or -1, as below.
static inline int vanilla_sa_stat(const char* path, vanilla_sa_sig* out) {
	HANDLE file = vanilla_sa_handle(path, FILE_READ_ATTRIBUTES, 0);
	int rc;
	if (file == INVALID_HANDLE_VALUE) {
		return -1;
	}
	rc = vanilla_sa_fill(file, out);
	CloseHandle(file);
	return rc;
}

static inline int vanilla_sa_fstat(int fd, vanilla_sa_sig* out) {
	return vanilla_sa_fill((HANDLE)_get_osfhandle(fd), out);
}

static inline uint64_t vanilla_sa_now_ms(void) {
	LARGE_INTEGER now, per_second;
	QueryPerformanceCounter(&now);
	QueryPerformanceFrequency(&per_second);
	return (uint64_t)now.QuadPart / ((uint64_t)per_second.QuadPart / 1000u);
}

#else

#include <fcntl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifndef O_CLOEXEC
#define O_CLOEXEC 0
#endif

static inline void vanilla_sa_fill(const struct stat* st, vanilla_sa_sig* out) {
	out->dev = (uint64_t)st->st_dev;
	out->ino = (uint64_t)st->st_ino;
	out->size = (int64_t)st->st_size;
#if defined(__APPLE__)
	out->mtime_ns = (int64_t)st->st_mtimespec.tv_sec * 1000000000LL + st->st_mtimespec.tv_nsec;
	out->ctime_ns = (int64_t)st->st_ctimespec.tv_sec * 1000000000LL + st->st_ctimespec.tv_nsec;
#else
	out->mtime_ns = (int64_t)st->st_mtim.tv_sec * 1000000000LL + st->st_mtim.tv_nsec;
	out->ctime_ns = (int64_t)st->st_ctim.tv_sec * 1000000000LL + st->st_ctim.tv_nsec;
#endif
}

// Opens a file for reading without blocking (a FIFO has no writer); the fd
// is not inherited across exec.
static inline int vanilla_sa_open(const char* path) {
	return open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
}

static inline void vanilla_sa_close(int fd) {
	close(fd);
}

// 0 and `*out` filled, or -1 (ENOENT while a file is being replaced, the old
// file in the middle of its replacement, not a regular file, ...).
static inline int vanilla_sa_stat(const char* path, vanilla_sa_sig* out) {
	struct stat st;
	if (stat(path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_nlink == 0) {
		return -1;
	}
	vanilla_sa_fill(&st, out);
	return 0;
}

// Like vanilla_sa_stat, for an open file: -1 as well once it has been unlinked
// or replaced, so a snapshot is never built from a version already gone.
static inline int vanilla_sa_fstat(int fd, vanilla_sa_sig* out) {
	struct stat st;
	if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_nlink == 0) {
		return -1;
	}
	vanilla_sa_fill(&st, out);
	return 0;
}

static inline uint64_t vanilla_sa_now_ms(void) {
	struct timespec ts;
#if defined(CLOCK_MONOTONIC_COARSE)
	clock_gettime(CLOCK_MONOTONIC_COARSE, &ts);
#elif defined(CLOCK_MONOTONIC_FAST)
	clock_gettime(CLOCK_MONOTONIC_FAST, &ts);
#else
	clock_gettime(CLOCK_MONOTONIC, &ts);
#endif
	return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

#endif // _WIN32

#endif // VANILLA_SA_FILE_SIG_H
