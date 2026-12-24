#ifndef VANILLA_CORE_REGULAR_FILE_WINDOWS_H
#define VANILLA_CORE_REGULAR_FILE_WINDOWS_H

/*
 * pread(2) and the size of a regular file, for an fd of the C runtime (_open,
 * os.File.fd), which has neither: through the Win32 handle behind it.
 */

#include <windows.h>
#include <io.h>

/* Reads up to n bytes at an explicit offset, for an fd other threads may be
 * reading too. Returns how many, 0 at the end of the file, -1 on an error.
 * Unlike pread it moves the fd's own position, as every ReadFile does.
 *
 * Windows lets one thread at a time read through a handle, unless the file was
 * opened with FILE_FLAG_OVERLAPPED (static_assets does): then the read may still
 * be on its way when ReadFile returns, and is waited for here. */
static inline long long vanilla_read_at(int fd, void *buf, unsigned long long n, long long off) {
	OVERLAPPED at = {0};
	HANDLE file;
	DWORD got = 0, err;
	BOOL ok;
	if (fd < 0) {
		return -1;
	}
	file = (HANDLE)_get_osfhandle(fd);
	at.Offset = (DWORD)(off & 0xFFFFFFFF);
	at.OffsetHigh = (DWORD)(off >> 32);
	at.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
	if (at.hEvent == NULL) {
		return -1;
	}
	ok = ReadFile(file, buf, n > 0x40000000 ? 0x40000000 : (DWORD)n, &got, &at)
		|| (GetLastError() == ERROR_IO_PENDING && GetOverlappedResult(file, &at, &got, TRUE));
	err = ok ? 0 : GetLastError();
	CloseHandle(at.hEvent);
	return ok ? (long long)got : err == ERROR_HANDLE_EOF ? 0 : -1;
}

/* The size of the regular file open on fd, or -1 when fd is not a regular file
 * (a pipe, a console) or its size cannot be read. */
static inline long long vanilla_regular_file_size(int fd) {
	LARGE_INTEGER size;
	HANDLE file;
	if (fd < 0) {
		return -1;
	}
	file = (HANDLE)_get_osfhandle(fd);
	if (GetFileType(file) != FILE_TYPE_DISK || !GetFileSizeEx(file, &size)) {
		return -1;
	}
	return size.QuadPart;
}

#endif
