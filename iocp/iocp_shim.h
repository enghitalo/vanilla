#ifndef VANILLA_IOCP_SHIM_H
#define VANILLA_IOCP_SHIM_H

/* GetQueuedCompletionStatusEx is in tcc's kernel32 import table, but not in the
 * headers tcc ships: this is its prototype there (a void pointer stands for
 * LPOVERLAPPED_ENTRY, a type those headers lack too). */

#include <winsock2.h>
#include <windows.h>
#include <signal.h>

#ifdef __TINYC__
WINBASEAPI BOOL WINAPI GetQueuedCompletionStatusEx(HANDLE, void *, ULONG, PULONG, DWORD, BOOL);
#endif

/* Has the C runtime allocate this thread's table of signal handlers now. It does
 * so in the thread's first signal(SIGSEGV), and V's collector, built with gcc,
 * makes that call while it marks, with every other thread suspended: if one of
 * them holds the heap's lock, the process hangs for good. */
static inline void vanilla_iocp_thread_init(void) {
	void (*old)(int) = signal(SIGSEGV, SIG_DFL);
	signal(SIGSEGV, old);
}

#endif
