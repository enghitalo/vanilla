module testkit

import os
import time

// Fake is one running fake server: a program that stands in, on a loopback
// port, for a service the code under test dials (a database, a third-party
// API). It is started with its own arguments followed by
//
//	--port-file F --stats-file S
//
// It listens on a port the kernel picks and writes the number to F in one step
// (another name, then a rename). In S it may keep counters, a `key=value` per
// line, for stat. It should also end by itself when its parent is gone: a test
// that panics never stops it.
pub struct Fake {
pub:
	port int
mut:
	proc &os.Process = unsafe { nil }
	dir  string
}

// start_fake starts the program `exe` and returns once it listens. stop() it
// when done.
pub fn start_fake(exe string, args []string) !Fake {
	dir := os.join_path(os.temp_dir(), 'vanilla_fake_${os.getpid()}_${time.sys_mono_now()}')
	os.mkdir_all(dir)!
	port_file := os.join_path(dir, 'port')
	mut all := args.clone()
	all << ['--port-file', port_file, '--stats-file', os.join_path(dir, 'stats')]
	mut p := os.new_process(exe)
	p.set_args(all)
	p.run()
	mut f := Fake{
		proc: p
		dir:  dir
	}
	for _ in 0 .. 1000 {
		port := (os.read_file(port_file) or { '' }).trim_space().int()
		if port > 0 {
			return Fake{
				...f
				port: port
			}
		}
		if !p.is_alive() {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	f.stop()
	return error('the fake did not start: ${exe} ${args.join(' ')}')
}

// start_fake_py is start_fake for a Python script (python3, from PATH).
pub fn start_fake_py(script string, args []string) !Fake {
	python := os.find_abs_path_of_executable('python3') or {
		return error('python3 not found on PATH')
	}
	mut all := [script]
	all << args
	return start_fake(python, all)
}

// stop kills the fake and removes its files.
pub fn (mut f Fake) stop() {
	if f.proc != unsafe { nil } {
		f.proc.signal_kill()
		f.proc.wait()
		f.proc.close()
		f.proc = unsafe { nil }
	}
	os.rmdir_all(f.dir) or {}
}

// stat is one of the fake's counters, 0 when it has not written it yet.
pub fn (f &Fake) stat(key string) int {
	content := os.read_file(os.join_path(f.dir, 'stats')) or { return 0 }
	for line in content.split_into_lines() {
		if line.starts_with(key + '=') {
			return line.all_after('=').int()
		}
	}
	return 0
}
