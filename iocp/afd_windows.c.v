module iocp

// Readiness through a completion port. A port reports operations that
// finished, not sockets that are ready; what bridges the two is the poll
// request of AFD, the driver under Winsock (select() and WSAPoll() are made
// of it): it completes, through the port, once a socket is in one of the
// states asked for. It is one-shot, like EPOLLONESHOT and EV_ONESHOT, and it
// looks at the state, not at a change: polled again with data still unread,
// it completes at once. libuv, wepoll and Rust's mio wait for readiness the
// same way. It polls sockets only: a file, a pipe or a console handle is
// refused. And a thread has one poll at a time on a socket: a second one never
// completes, whatever becomes of the first (seen on Windows 11; the polls of
// two threads do not get in each other's way).

fn C.DeviceIoControl(device voidptr, control_code u32, in_buffer voidptr, in_size u32, out_buffer voidptr, out_size u32, returned &u32, overlapped &C.OVERLAPPED) bool

// What a poll asks for (poll_socket) and reports (AfdPoll.events).
pub const afd_receive = u32(0x001) // there are bytes to read
pub const afd_send = u32(0x004) // there is room to write, or a connect() succeeded
pub const afd_disconnect = u32(0x008) // the peer ended its side of the stream
pub const afd_abort = u32(0x010) // the connection was reset
pub const afd_local_close = u32(0x020) // the socket was closed in this process
pub const afd_accept = u32(0x080) // a listener has a connection to accept
pub const afd_connect_fail = u32(0x100) // a connect() failed

const ioctl_afd_poll = u32(0x00012024)
const synchronize = u32(0x00100000)
const file_share_read_write = u32(3)
const open_existing = u32(3)
const file_flag_overlapped = u32(0x40000000)

// AfdPoll is a poll request for one socket, and its answer: the layout of the
// driver's AFD_POLL_INFO.
pub struct AfdPoll {
pub mut:
	timeout   i64 = max_i64 // never: the caller cancels it
	count     u32 = 1       // sockets in the request
	exclusive u32
	socket    u64
	events    u32 // in: the states to wait for; out: the ones the socket is in
	status    i32
}

// open_afd opens a handle to the driver, for poll_socket, and associates it
// with the port: its polls complete there.
pub fn open_afd(iocp_handle voidptr) !voidptr {
	// Any name under \Device\Afd opens the driver itself.
	path := '\\\\.\\GLOBALROOT\\Device\\Afd\\Vanilla'
	afd := C.CreateFileW(path.to_wide(), synchronize, file_share_read_write, unsafe { nil },
		open_existing, file_flag_overlapped, unsafe { nil })
	if afd == invalid_handle_value {
		return error('cannot open the AFD driver: error ${C.WSAGetLastError()}')
	}
	if C.CreateIoCompletionPort(afd, iocp_handle, 0, 0) == unsafe { nil } {
		code := C.WSAGetLastError()
		close_handle(afd)
		return error('cannot associate the AFD driver with the port: error ${code}')
	}
	return afd
}

// poll_socket asks for a completion once request.socket is in one of the
// states in request.events, or at once if it is in one now. False when it
// could not start (not an open socket): nothing was queued. Until its
// completion arrives, `request` and `overlapped` are the kernel's; cancel
// ends it early.
pub fn poll_socket(afd voidptr, mut request AfdPoll, overlapped &C.OVERLAPPED) bool {
	return C.DeviceIoControl(afd, ioctl_afd_poll, request, sizeof(AfdPoll), request,
		sizeof(AfdPoll), unsafe { nil }, overlapped) || C.WSAGetLastError() == wsa_io_pending
}
