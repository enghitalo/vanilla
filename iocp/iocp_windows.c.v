module iocp

// Thin Win32 I/O-completion-port wrapper — the Windows counterpart of the
// `epoll` / `kqueue` helper modules: just the typed syscall surface the
// backend needs, no policy. The connection state machine lives in
// server/async_windows.c.v; readiness, which a port does not report by
// itself, is in afd_windows.c.v.

#flag windows -lws2_32
#include <winsock2.h>
#include <windows.h>
#include <ws2tcpip.h>
#include "@VMODROOT/iocp/iocp_shim.h"

// Field names must match the Win32 definitions EXACTLY (V emits C struct
// member access verbatim) — same declarations vlib/fasthttp uses.
@[typedef]
pub struct C.OVERLAPPED {
pub mut:
	Internal     u64
	InternalHigh u64
	Offset       u32
	OffsetHigh   u32
	hEvent       voidptr
}

@[typedef]
pub struct C.WSABUF {
pub mut:
	len u32
	buf &char = unsafe { nil }
}

// CloseHandle and WSAGetLastError are NOT redeclared here — builtin declares
// both (i32-typed), and V registers C signatures program-wide (vlang/v#27791),
// so an incompatible duplicate would break other modules' call sites.
fn C.CreateIoCompletionPort(file_handle voidptr, existing_completion_port voidptr, completion_key u64, number_of_concurrent_threads u32) voidptr
fn C.GetQueuedCompletionStatusEx(completion_port voidptr, entries voidptr, count u32, removed &u32, dw_milliseconds u32, alertable bool) bool
fn C.PostQueuedCompletionStatus(completion_port voidptr, dw_number_of_bytes_transferred u32, dw_completion_key u64, lp_overlapped &C.OVERLAPPED) bool
fn C.CancelIoEx(file_handle voidptr, lp_overlapped &C.OVERLAPPED) bool
fn C.vanilla_iocp_thread_init()
fn C.GetCurrentThread() voidptr
fn C.SetThreadAffinityMask(thread voidptr, mask u64) u64
fn C.WSARecv(s u64, lp_buffers &C.WSABUF, dw_buffer_count u32, lp_number_of_bytes_recvd &u32, lp_flags &u32, lp_overlapped &C.OVERLAPPED, lp_completion_routine voidptr) int
fn C.WSAIoctl(s u64, dw_io_control_code u32, lpv_in_buffer voidptr, cb_in_buffer u32, lpv_out_buffer voidptr, cb_out_buffer u32, lpcb_bytes_returned &u32, lp_overlapped &C.OVERLAPPED, lp_completion_routine voidptr) int

// Completion is one entry taken off a port: the layout of Win32's
// OVERLAPPED_ENTRY.
pub struct Completion {
pub:
	key        u64 // the key of the handle's association, or the one given to post
	overlapped &C.OVERLAPPED = unsafe { nil } // the finished operation's; nil for a post without one
	internal   u64 // reserved by Win32: an operation's status is overlapped.Internal
	bytes      u32 // how many bytes the operation moved
}

const wait_timeout = 258 // WAIT_TIMEOUT: nothing completed in time
// wsa_io_pending is WSA_IO_PENDING (ERROR_IO_PENDING): an overlapped op was
// queued successfully and will complete through the port — the NON-error
// "error" most of them get.
const wsa_io_pending = 997
const sio_tcp_info = u32(0xd8000027) // SIO_TCP_INFO: the state of a TCP connection
const tcp_close_wait = u32(7) // TCPSTATE_CLOSE_WAIT: the peer has ended its side, this one has not

// INVALID_HANDLE_VALUE spelled as a typed V constant — current V types the
// bare `C.INVALID_HANDLE_VALUE` ident as `int`, which no longer coerces to
// the declared `voidptr` parameter (same spelling vlib/os uses).
const invalid_handle_value = voidptr(-1)

// init_thread readies the calling thread for the garbage collector: every thread
// of the server calls it first. Without it, a thread's first collection may hang
// the whole process (iocp_shim.h says why).
pub fn init_thread() {
	C.vanilla_iocp_thread_init()
}

// pin_thread keeps the calling thread on one CPU (0 to 63). It fails, and the
// thread runs anywhere, for a CPU the process may not use.
pub fn pin_thread(cpu int) bool {
	return C.SetThreadAffinityMask(C.GetCurrentThread(), u64(1) << u32(cpu)) != 0
}

// create_iocp creates a completion port that wakes at most
// `max_concurrent_threads` threads at once (1 for a single-worker port).
pub fn create_iocp(max_concurrent_threads u32) !voidptr {
	handle := C.CreateIoCompletionPort(invalid_handle_value, unsafe { nil }, 0,
		max_concurrent_threads)
	if handle == unsafe { nil } {
		return error('CreateIoCompletionPort failed: WSA ${C.WSAGetLastError()}')
	}
	return handle
}

// associate associates a socket with a port; every overlapped completion on
// that socket is then delivered to the port along with `completion_key`.
pub fn associate(iocp_handle voidptr, socket_fd int, completion_key u64) bool {
	return C.CreateIoCompletionPort(voidptr(u64(socket_fd)), iocp_handle, completion_key, 0) != unsafe { nil }
}

// post delivers a completion of the caller's own, with no operation behind it
// (Completion.overlapped is nil): the accept→worker connection hand-off, the
// wake-ups. From any thread.
pub fn post(iocp_handle voidptr, completion_key u64) bool {
	return C.PostQueuedCompletionStatus(iocp_handle, 0, completion_key, unsafe { nil })
}

// wait takes up to `count` completions off the port into `entries`, blocking
// up to `timeout_ms` (negative: without limit) while there are none. Returns
// how many it took, 0 on a timeout, -1 on an error.
pub fn wait(iocp_handle voidptr, entries &Completion, count int, timeout_ms int) int {
	mut taken := u32(0)
	ms := if timeout_ms < 0 { u32(0xFFFFFFFF) } else { u32(timeout_ms) }
	if !C.GetQueuedCompletionStatusEx(iocp_handle, entries, u32(count), &taken, ms, false) {
		return if C.WSAGetLastError() == wait_timeout { 0 } else { -1 }
	}
	return int(taken)
}

// post_recv starts an overlapped receive of up to `length` bytes into `buf`.
// With length 0 it receives nothing and completes once there is something to
// read, the peer's end of the stream included. Returns 1 when what it waits
// for is there already, 0 when it is pending, -1 when it could not start. In
// the first two cases its completion arrives at the port, and until then
// `buf` and `overlapped` are the kernel's.
pub fn post_recv(socket_fd int, buf voidptr, length int, overlapped &C.OVERLAPPED) int {
	// Winsock copies the WSABUF before it returns: a local one will do.
	mut window := C.WSABUF{
		len: u32(length)
		buf: unsafe { &char(buf) }
	}
	mut flags := u32(0)
	mut received := u32(0)
	if C.WSARecv(u64(socket_fd), &window, 1, &received, &flags, overlapped, unsafe { nil }) == 0 {
		return 1
	}
	return if C.WSAGetLastError() == wsa_io_pending { 0 } else { -1 }
}

// peer_ended reports whether the peer of a TCP connection has ended its side, also
// behind bytes that nobody has read yet, where a receive does not tell of it. False
// where the system does not say (a unix socket, an old Windows, Wine). Not with
// WSAPoll(): one from the worker's thread disturbed the AFD poll that waited for room
// on the same socket, which then reported an end it had not been asked for.
pub fn peer_ended(socket_fd int) bool {
	version := u32(0) // TCP_INFO_v0: 88 bytes, the state first
	mut info := [11]u64{}
	mut size := u32(0)
	return C.WSAIoctl(u64(socket_fd), sio_tcp_info, &version, sizeof(u32), &info[0], sizeof(info),
		&size, unsafe { nil }, unsafe { nil }) == 0 && u32(info[0]) == tcp_close_wait
}

// cancel asks the kernel to give up one operation on `handle` (nil: every
// one). It still completes through the port, as cancelled, unless it finished
// first.
pub fn cancel(handle voidptr, overlapped &C.OVERLAPPED) {
	C.CancelIoEx(handle, overlapped)
}

pub fn close_handle(handle voidptr) bool {
	return C.CloseHandle(handle) != 0
}
