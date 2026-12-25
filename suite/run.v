module main

import os
import rand
import rand.wyrand
import sync
import time

#include <fcntl.h>
#include <signal.h>
#include <sys/file.h>
#include <unistd.h>

fn C.open(path &char, flags int, mode int) int
fn C.flock(fd int, operation int) int
fn C.close(fd int) int
fn C.kill(pid int, sig int) int
fn C.getuid() u32

// Round is what the threads of a round share.
@[heap]
struct Round {
	o    Options
	logs string
	tmp  string
mut:
	mu    sync.Mutex
	queue []&TestFile
	files []&TestFile
	next  int // names each run's folder: short, a unix socket's path has 107 bytes
}

// Attempt is one run of a file.
struct Attempt {
	why     string // '' when it passed
	seconds f64
	log     string
}

// run_all runs the files that compiled.
fn run_all(mut files []&TestFile, build string, o Options) {
	mut r := &Round{
		o:     o
		logs:  os.join_path(build, 'logs')
		tmp:   os.join_path(os.temp_dir(), 'suite_${os.getpid()}')
		files: files
	}
	os.rmdir_all(r.logs) or {}
	os.mkdir_all(r.logs) or { quit(err.msg()) }
	// Those of rounds that a signal ended.
	for old in os.glob(os.join_path(os.temp_dir(), 'suite_*')) or { []string{} } {
		pid := os.base(old).all_after('suite_')
		if pid.int() > 0 && pid.int().str() == pid && C.kill(pid.int(), 0) != 0 {
			os.rmdir_all(old) or {}
		}
	}
	os.mkdir_all(r.tmp) or { quit(err.msg()) }
	for f in files {
		if f.state == .skipped {
			println('SKIP            ${f.name}')
		}
	}
	mut ready := files.filter(it.state == .waiting && it.bin != '')
	mut rng := &rand.PRNG(&wyrand.WyRandRNG{})
	rng.seed([o.seed, u32(0)])
	if ready.len > 1 {
		rng.shuffle(mut ready) or { quit(err.msg()) }
	}
	println('${ready.len} files, ${o.jobs} at a time, seed ${o.seed}')
	r.queue = ready.filter(!it.exclusive)
	mut threads := []thread{}
	for _ in 0 .. o.jobs {
		threads << spawn r.work()
	}
	threads.wait()
	// Then the ones that want no company.
	r.queue = ready.filter(it.exclusive)
	r.work()
	// Alone and once more: does it need the others to fail? Red either way.
	r.queue = ready.filter(it.state == .failed)
	for {
		f, again := r.run_next() or { break }
		verdict := if again.why == '' {
			'passes alone: another file, or the load, makes it fail (-seed ${o.seed} repeats the order)'
		} else {
			'fails alone too: ${again.why}'
		}
		println('       ${f.name}: ${verdict}')
	}
	os.rmdir_all(r.tmp) or {}
}

// work runs files off the queue until it is empty.
fn (mut r Round) work() {
	for {
		mut f, a := r.run_next() or { return }
		r.mu.lock()
		if a.why == '' {
			f.state = .passed
			println('OK    ${a.seconds:6.2f} s  ${f.name}')
			// A case that did not run must not look like one that passed.
			mut told := []string{}
			for line in a.log.split_into_lines() {
				if line.to_lower().contains('skip') && !line.starts_with('-- ') && line !in told {
					told << line
					println('                ${line}')
				}
			}
		} else {
			f.state = .failed
			println('FAIL  ${a.seconds:6.2f} s  ${f.name}: ${a.why}')
			println(indent(a.log))
		}
		r.mu.unlock()
	}
}

// run_next runs the next file of the queue, when it is its turn.
fn (mut r Round) run_next() ?(&TestFile, Attempt) {
	f, locks := r.take()?
	a := r.run_file(f)
	for fd in locks {
		C.close(fd)
	}
	return f, a
}

// take is the next file whose resources are all free, with the locks it now
// holds on them. It waits while there are only files whose turn it is not.
fn (mut r Round) take() ?(&TestFile, []int) {
	for {
		r.mu.lock()
		if r.queue.len == 0 {
			r.mu.unlock()
			return none
		}
		for i, f in r.queue {
			locks := r.turns(f) or { continue }
			r.queue.delete(i)
			r.mu.unlock()
			return f, locks
		}
		r.mu.unlock()
		time.sleep(20 * time.millisecond)
	}
	return none
}

// turns takes the turn of each resource of `f`, or none of them. A turn is the
// user's, not the round's: what it guards may be too (the kernel counts the
// memory of io_uring's rings per user).
fn (r &Round) turns(f &TestFile) ?[]int {
	mut locks := []int{}
	for name in f.resources {
		if name in r.o.free {
			continue
		}
		fd := lock_file('/tmp/vanilla-suite-${C.getuid()}-${name}.lock', false) or {
			if err.code() != C.EWOULDBLOCK {
				quit(err.msg())
			}
			for held in locks {
				C.close(held)
			}
			return none
		}
		locks << fd
	}
	return locks
}

// run_file runs one file: -before, its process, -after, and what they left.
fn (mut r Round) run_file(f &TestFile) Attempt {
	r.mu.lock()
	r.next++
	n := r.next
	r.mu.unlock()
	tmp := os.join_path(r.tmp, n.str())
	os.mkdir(tmp) or {
		return Attempt{
			why: err.msg()
		}
	}
	defer {
		os.rmdir_all(tmp) or {}
	}
	log := os.join_path(r.logs, '${f.id}.${n}.log')
	mut env := os.environ()
	env['SUITE_NAME'] = f.name
	env['TMPDIR'] = tmp
	env['VTMP'] = os.vtmp_dir() // the compiler's, which it does not empty
	mut why := ''
	if r.o.before != '' {
		code, output := r.shell(r.o.before, env, log)
		if code != 0 {
			why = '-before failed'
		}
		for line in output.split_into_lines() {
			key := line.all_before('=')
			if key in ['TMPDIR', 'VTMP', 'SUITE_NAME'] {
				why = '-before printed ${key}=, which the runner sets'
			} else if line.contains('=') && key != '' && !key.contains(' ') {
				env[key] = line.all_after_first('=')
			}
		}
	}
	before := if os.exists(log) { int(os.file_size(log)) } else { 0 }
	sw := time.new_stopwatch()
	if why == '' {
		why = run_process(f.bin, if f.separate { [] } else { [f.name] }, env, log, f.timeout)
	}
	seconds := sw.elapsed().seconds()
	if r.o.after != '' {
		code, _ := r.shell(r.o.after, env, log)
		if code != 0 && why == '' {
			why = '-after failed'
		}
	}
	text := os.read_file(log) or { '' }
	if why == '' && !f.separate && !text#[before..].contains(ran_all) {
		why = 'ended before its last test (the last `--` line below is the test it was in)'
	}
	left := os.ls(tmp) or { []string{} }
	if why == '' && left.len > 0 {
		why = 'left files in TMPDIR: ${left.join(' ')}'
	}
	return Attempt{
		why:     why
		seconds: seconds
		log:     original_paths(r.files, text)
	}
}

// shell runs one of the project's commands and returns what it printed, which
// goes to the file's log too.
fn (r &Round) shell(command string, env map[string]string, log string) (int, string) {
	mut code, mut output := capture(['/bin/sh', '-c', 'exec 2>>"$0"\n' + command, log], env,
		log + '.out', r.o.timeout) or { 1, err.msg() }
	os.rm(log + '.out') or {}
	mut file := os.open_append(log) or { return 1, '' }
	file.write_string(output) or {}
	file.close()
	return code, output
}

// capture runs a command and returns its exit code and what it printed, which
// goes through the file `out`: with a pipe, a process that another thread
// starts meanwhile could hold it open.
fn capture(words []string, env map[string]string, out string, timeout int) !(int, string) {
	mut p := os.new_process('/bin/sh')
	mut args := ['-c', 'exec "$@" >"$0" 2>&1 </dev/null', out]
	args << words
	p.set_args(args)
	p.set_environment(env)
	groups.start(mut p)!
	in_time := end_in_time(mut p, timeout)
	groups.remove(p.pid)
	p.close()
	output := os.read_file(out) or { '' }
	if !in_time {
		return 1, output + 'not done after ${timeout} s\n'
	}
	return p.code, output
}

// run_process runs a file's process in a process group of its own, and says
// what went wrong, or ''. The group is killed when the time is over, or when
// something of it outlives the process.
fn run_process(bin string, args []string, env map[string]string, log string, timeout int) string {
	mut p := os.new_process('/bin/sh')
	mut words := ['-c', 'exec "$@" >>"$0" 2>&1 </dev/null', log, bin]
	words << args
	p.set_args(words)
	p.set_environment(env)
	groups.start(mut p) or { return err.msg() }
	defer {
		groups.remove(p.pid)
		p.close()
	}
	if !end_in_time(mut p, timeout) {
		return 'not done after ${timeout} s (the last `--` line below is the test it was in)'
	}
	mut left := false
	for _ in 0 .. 100 {
		left = group_lives(p.pid)
		if !left {
			break
		}
		time.sleep(10 * time.millisecond) // it may be ending
	}
	if left {
		C.kill(-p.pid, C.SIGKILL)
	}
	if p.code != 0 {
		return 'exit code ${p.code}'
	}
	return if left { 'left a process running' } else { '' }
}

// group_lives reports whether a process of the group still runs. One that ended
// is still there until its parent asks, which the first process of a container
// may never do: it does not count.
fn group_lives(group int) bool {
	if C.kill(-group, 0) != 0 {
		return false
	}
	$if linux {
		for pid in os.ls('/proc') or { return true } {
			stat := os.read_file('/proc/${pid}/stat') or { continue }
			// pid (name) state parent group ...
			parts := stat.all_after_last(') ').fields()
			// (17: its threads, which may go on without the first one)
			if parts.len > 17 && parts[2].int() == group
				&& (parts[0] != 'Z' || parts[17].int() > 1) {
				return true
			}
		}
		return false
	}
	return true
}

// end_in_time waits for `p`, and kills it and its group after `timeout` seconds.
fn end_in_time(mut p os.Process, timeout int) bool {
	sw := time.new_stopwatch()
	for p.is_alive() {
		if sw.elapsed().seconds() > timeout {
			C.kill(-p.pid, C.SIGKILL)
			p.wait()
			return false
		}
		time.sleep(5 * time.millisecond)
	}
	p.wait()
	return true
}

fn indent(text string) string {
	return text.trim_space().split_into_lines().map('        ' + it).join('\n')
}

// lock_file takes an advisory lock that ends with the process, whatever ends
// it. With `wait` it waits for its turn; without, the error's code is
// EWOULDBLOCK when another has it.
fn lock_file(path string, wait bool) !int {
	fd := C.open(&char(path.str), C.O_RDWR | C.O_CREAT | C.O_CLOEXEC, 0o600)
	if fd < 0 {
		return error('cannot open ${path}: ${os.posix_get_error_msg(C.errno)}')
	}
	if C.flock(fd, if wait { C.LOCK_EX } else { C.LOCK_EX | C.LOCK_NB }) != 0 {
		code := C.errno
		C.close(fd)
		return error_with_code('cannot lock ${path}: ${os.posix_get_error_msg(code)}', code)
	}
	return fd
}
