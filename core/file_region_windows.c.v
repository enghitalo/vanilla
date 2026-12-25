module core

// The Windows twin of file_region_nix.c.v: a region of a file read into a
// buffer, for a worker that sends one (core.queue_file) or has to materialise
// it, and for handlers whose backend refused queue_file. The fd is one of the
// C runtime's (os.File.fd).

#include "@VMODROOT/core/regular_file_windows.h"

fn C.vanilla_read_at(fd int, buf voidptr, count u64, offset i64) i64

fn C.vanilla_regular_file_size(fd int) i64

// append_file_region appends the bytes [off, off+length) of a borrowed file fd
// to `buf` and returns how many it appended. It reads straight into `buf`'s
// spare capacity, grown in place, so a reused buffer (a connection's write
// buffer) costs no allocation once it reaches its high-water mark.
//
// A short read (the file shrank under the caller, or a read error) truncates
// `buf` to the bytes actually read, and the result is then < length: a caller
// that already promised `length` bytes (a Content-Length on the wire) must
// zero-fill the rest or close. length <= 0, or a region that would take `buf`
// past max_int bytes, appends nothing and returns 0. The fd is never closed. Its
// own position moves (it does not on the other OSes): do not mix this with reads
// that go by it.
@[manualfree]
pub fn append_file_region(mut buf []u8, file_fd int, off i64, length i64) i64 {
	if length <= 0 || length > i64(max_int) - i64(buf.len) {
		return 0
	}
	start := buf.len
	unsafe { buf.grow_len(int(length)) }
	mut got := i64(0)
	for got < length {
		n := C.vanilla_read_at(file_fd, unsafe { &u8(buf.data) + start + int(got) }, u64(length - got),
			off + got)
		if n <= 0 {
			break // EOF (the file shrank) or a read error: keep what was read
		}
		got += n
	}
	if got < length {
		unsafe {
			buf.len = start + int(got)
		}
	}
	return got
}

// regular_file_size returns the size of the regular file open on file_fd, or
// -1 when the fd is something else (a pipe, a console) or its size cannot be
// read: the check a handler makes before it promises a Content-Length and
// reads the file with append_file_region.
@[inline]
pub fn regular_file_size(file_fd int) i64 {
	return C.vanilla_regular_file_size(file_fd)
}
