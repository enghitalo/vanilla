// suite runs e2e test files the way docs/VTEST.md describes: one binary for
// all of them, and one process per file, several at a time, in a random order.
//
//   v run suite [options] <test file or folder>... [-- <v flags>]
//
//   -j <n>          files at a time (default: half the CPUs)
//   -seed <n>       the order of a round that printed this seed
//   -timeout <s>    how long one file may run (default 60)
//   -before <cmd>   shell command run before each file; the KEY=value lines it
//                   prints are added to that file's environment
//   -after <cmd>    shell command run after each file, whatever became of it;
//                   a failure fails the file (a round ended by a signal does
//                   not run it)
//   -free <name>    this round needs no turn for `one-at-a-time <name>`
//   -keep           keep the generated sources (.suite/src) and the logs
//
// Both commands, and the test, get SUITE_NAME (tests/foo for
// tests/foo_test.v) and TMPDIR, a folder of the file's own.
module main

import os
import rand
import runtime
import time

struct Options {
mut:
	paths   []string
	vflags  []string
	jobs    int
	seed    u32
	timeout int = 60
	before  string
	after   string
	free    []string
	keep    bool
}

fn parse_options(args []string) !Options {
	mut o := Options{
		jobs: if runtime.nr_cpus() > 3 { runtime.nr_cpus() / 2 } else { 1 }
		seed: rand.u32() % 1_000_000
	}
	mut i := 0
	for i < args.len {
		arg := args[i]
		i++
		if arg == '--' {
			o.vflags = args[i..].clone()
			break
		}
		if arg == '-keep' {
			o.keep = true
			continue
		}
		if !arg.starts_with('-') {
			o.paths << arg
			continue
		}
		value := args[i] or { return error('${arg} needs a value') }
		i++
		match arg {
			'-j' { o.jobs = number(arg, value)! }
			'-seed' { o.seed = u32(number(arg, value)!) }
			'-timeout' { o.timeout = number(arg, value)! }
			'-before' { o.before = value }
			'-after' { o.after = value }
			'-free' { o.free << value }
			else { return error('unknown option ${arg}') }
		}
	}
	if o.paths.len == 0 {
		return error('no test file or folder given')
	}
	if '-prod' in o.all_vflags() {
		return error("-prod drops the asserts of a binary that is not `v test`'s, so nothing could fail; use `-cflags -O2`")
	}
	if o.jobs < 1 || o.timeout < 1 {
		return error('-j and -timeout take a number above 0')
	}
	return o
}

// all_vflags is what the compiler will see: it reads VFLAGS too.
fn (o &Options) all_vflags() []string {
	mut flags := os.getenv('VFLAGS').fields()
	flags << o.vflags
	return flags
}

fn number(option string, value string) !int {
	n := value.int()
	if n < 0 || n.str() != value {
		return error('${option} takes a number, not `${value}`')
	}
	return n
}

fn main() {
	o := parse_options(os.args[1..]) or { quit(err.msg()) }
	root := project_root(o.paths[0]) or { quit(err.msg()) }
	build := os.join_path(root, '.suite')
	os.mkdir_all(build) or { quit(err.msg()) }
	os.write_file(os.join_path(build, '.gitignore'), '*\n') or { quit(err.msg()) }
	// One round at a time in a checkout: they share the build folder.
	lock_file(os.join_path(build, 'lock'), true) or { quit(err.msg()) }
	for signal in [os.Signal.int, .term, .hup, .quit, .pipe] {
		os.signal_opt(signal, interrupted) or {}
	}
	mut files := collect(root, o) or { quit(err.msg()) }
	mut sw := time.new_stopwatch()
	compile(mut files, build, o)
	compiled := sw.elapsed().seconds()
	sw.restart()
	run_all(mut files, build, o)
	mut passed := 0
	mut red := 0
	mut skipped := 0
	mut functions := 0
	for f in files {
		match f.state {
			.passed {
				passed++
				functions += f.functions
			}
			.skipped {
				skipped++
			}
			else {
				red++ // `waiting` too: a file that nothing ran did not pass
			}
		}
	}
	println('${passed} passed, ${red} failed, ${skipped} skipped; ${functions} test functions; seed ${o.seed}; compiled in ${compiled:.1f} s, ran in ${sw.elapsed().seconds():.1f} s')
	if !o.keep {
		os.rmdir_all(os.join_path(build, 'src')) or {}
		os.rmdir_all(os.join_path(build, 'bin')) or {}
		if red == 0 {
			os.rmdir_all(os.join_path(build, 'logs')) or {}
		}
	}
	if red > 0 {
		exit(1)
	}
}

@[noreturn]
fn quit(why string) {
	groups.kill()
	eprintln('suite: ${why}')
	exit(2)
}

// project_root is the folder with the v.mod that `path` is under: imports and
// @VMODROOT resolve from there, so the generated sources go in it.
fn project_root(path string) !string {
	mut dir := os.real_path(path)
	if !os.exists(dir) {
		return error('${path} does not exist')
	}
	for {
		if os.exists(os.join_path(dir, 'v.mod')) {
			return dir
		}
		parent := os.dir(dir)
		if parent == dir {
			return error('no v.mod above ${path}')
		}
		dir = parent
	}
	return error('unreachable')
}
