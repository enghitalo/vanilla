module testkit

// Raw-fd companions to the TcpConn readers in testkit.v: end-to-end tests
// that dial through `transport` (or any raw socket) get the same
// deadline-bounded loops without redeclaring poll(2)/read(2)/write(2) per
// test file — before these landed, tests/uds_test.v and the mesh example's
// e2e test each carried their own copy. Same charter as testkit.v: NO vanilla
// imports (raw libc through the shim typedef keeps the dependency script
// honest), and every loop is deadline-bounded so a stalled peer fails the
// test fast instead of hanging it.
//
// On Windows the calls come from testkit/windows/sys/socket.h, over Winsock.
import os
import time

#flag windows -I @VMODROOT/testkit/windows
#include <poll.h>
#include <errno.h>
#include "@VMODROOT/testkit/testkit_shim.h"
#include "@VMODROOT/core/libc_shim.h"

@[typedef]
struct C.testkit_pollfd {
mut:
	fd      int
	events  i16
	revents i16
}

fn C.vanilla_poll(fds voidptr, nfds u64, timeout int) int

fn C.vanilla_read(fd int, buf voidptr, count u64) int

fn C.vanilla_write(fd int, buf voidptr, count u64) int

// poll bit values from <poll.h> (linux/darwin agree on these, and Windows'
// stand-in takes them).
const fd_pollin = i16(0x001)
const fd_pollout = i16(0x004)

fn C.testkit_rename(from &char, to &char) int

// replace_file renames the file at `from` over the one at `to`, the way a deploy
// replaces a file, while a server may hold `to` open. Windows' os.rename
// replaces nothing.
pub fn replace_file(from string, to string) ! {
	$if windows {
		if C.testkit_rename(&char(from.str), &char(to.str)) != 0 {
			return error('cannot rename ${from} over ${to}')
		}
	} $else {
		os.rename(from, to)!
	}
}

// remove_open removes the file at path, which the caller holds open: at once,
// or where an open file cannot go (Windows) as the process ends. A file that the
// caller never closes is closed then, if it is `fd` (else -1).
pub fn remove_open(path string, fd int) ! {
	$if windows {
		mut files := unsafe { open_files }
		if files.paths.len == 0 {
			at_exit(remove_open_files)!
		}
		files.paths << path
		files.fds << fd
	} $else {
		os.rm(path)!
	}
}

struct OpenFiles {
mut:
	paths []string
	fds   []int
}

const open_files = &OpenFiles{}

fn remove_open_files() {
	for i, path in open_files.paths {
		if open_files.fds[i] >= 0 {
			os.fd_close(open_files.fds[i])
		}
		os.rm(path) or {}
	}
}

// fd_wait_writable polls fd for writability within deadline_ms. For a
// non-blocking dial this is the connect-completion barrier: writable means
// connected (transport.dial_tcp returns with the connect still in flight).
pub fn fd_wait_writable(fd int, deadline_ms int) bool {
	mut pfd := C.testkit_pollfd{
		fd:     fd
		events: fd_pollout
	}
	return C.vanilla_poll(voidptr(&pfd), 1, deadline_ms) == 1
}

// fd_write_all writes the whole buffer to a (possibly non-blocking) fd,
// polling for writability between short writes; false when the deadline
// elapses (or the peer dies) with bytes still unwritten. A socket whose
// non-blocking connect is still in flight is not ready yet either: Linux
// answers a write there with EAGAIN, macOS with ENOTCONN.
pub fn fd_write_all(fd int, data []u8, deadline_ms int) bool {
	mut off := 0
	sw := time.new_stopwatch()
	for off < data.len {
		if sw.elapsed().milliseconds() >= deadline_ms {
			return false
		}
		n := C.vanilla_write(fd, unsafe { &data[off] }, u64(data.len - off))
		if n > 0 {
			off += n
			continue
		}
		if n < 0 && C.errno != C.EAGAIN && C.errno != C.EINTR && C.errno != C.ENOTCONN {
			return false
		}
		mut pfd := C.testkit_pollfd{
			fd:     fd
			events: fd_pollout
		}
		C.vanilla_poll(voidptr(&pfd), 1, 50)
	}
	return true
}

// fd_read_until accumulates bytes from a (possibly non-blocking) fd until
// `needle` appears, the peer closes, or deadline_ms elapses — poll(2)-paced,
// so a stalled stream fails the caller's assert instead of hanging the test
// binary. Returns everything read.
pub fn fd_read_until(fd int, needle string, deadline_ms int) string {
	mut acc := []u8{cap: 1024}
	mut buf := [4096]u8{}
	sw := time.new_stopwatch()
	for sw.elapsed().milliseconds() < deadline_ms {
		mut pfd := C.testkit_pollfd{
			fd:     fd
			events: fd_pollin
		}
		if C.vanilla_poll(voidptr(&pfd), 1, 50) <= 0 {
			continue
		}
		n := C.vanilla_read(fd, voidptr(&buf[0]), u64(buf.len))
		if n == 0 {
			break // EOF
		}
		if n < 0 {
			if C.errno == C.EAGAIN || C.errno == C.EINTR {
				continue
			}
			break // reset counts as close for test purposes
		}
		// Only what is new: a long response would be searched again every 4 KiB.
		from := if acc.len > needle.len { acc.len - needle.len } else { 0 }
		unsafe { acc.push_many(&buf[0], n) }
		if acc[from..].bytestr().contains(needle) {
			break
		}
	}
	return acc.bytestr()
}
