module main

import os
import v.build_constraint

enum State {
	waiting
	passed
	failed
	skipped
}

// Call is one test function of a file.
struct Call {
	name string
	line int
}

// TestFile is one _test.v file and what became of it.
@[heap]
struct TestFile {
	path string // absolute
	name string // from the project's root, without _test.v: tests/foo
	id   string // name as a V module, with a number that makes it unique: s_tests_foo_3
mut:
	source    string
	calls     []Call   // its test functions, in the order they run
	exclusive bool     // // suite: exclusive
	separate  bool     // // suite: separate, or needs_own_program
	vflags    []string // // vtest vflags:
	resources []string // // suite: one-at-a-time <name>
	timeout   int      // seconds
	shift     int      // lines the generated copy has before the first line of the file
	bin       string
	functions int // test functions it has
	state     State
}

// collect finds the test files under the paths of `o` and reads what each
// asks for.
fn collect(root string, o Options) ![]&TestFile {
	mut paths := []string{}
	for p in o.paths {
		if os.is_file(p) {
			paths << os.real_path(p)
		} else if os.is_dir(p) {
			find_tests(os.real_path(p), mut paths)
		} else {
			return error('${p} does not exist')
		}
	}
	paths.sort()
	os_name := os.user_os()
	mut defines := []string{}
	vflags := o.all_vflags()
	for i, flag in vflags {
		if flag in ['-d', '-define'] && i + 1 < vflags.len {
			defines << vflags[i + 1].all_before('=')
		}
	}
	env := build_constraint.new_environment([os_name], defines)
	mut files := []&TestFile{}
	for path in paths {
		if files.len > 0 && files.last().path == path {
			continue
		}
		if !path.starts_with(root + os.path_separator) {
			return error('${path} is not under ${root}')
		}
		name := path[root.len + 1..].trim_string_right('.c.v').trim_string_right('.v').trim_string_right('_test')
		source := os.read_file(path)!
		mut f := &TestFile{
			path:    path
			name:    name
			id:      module_name(name, files.len)
			source:  source
			timeout: o.timeout
		}
		f.read_directives(env, os_name)!
		if path.ends_with('.c.v') || needs_own_program(source) || needs_its_folder(path, root) {
			f.separate = true
		}
		files << f
	}
	if files.len == 0 {
		return error('no test file in ${o.paths.join(' ')}')
	}
	return files
}

fn find_tests(dir string, mut paths []string) {
	for entry in os.ls(dir) or { []string{} } {
		path := os.join_path(dir, entry)
		if os.is_dir(path) {
			if !entry.starts_with('.') && entry != 'testdata' && !os.is_link(path) {
				find_tests(path, mut paths)
			}
		} else if entry.contains('_test.') && entry.ends_with('.v') {
			paths << path
		}
	}
}

fn declared_module(source string) string {
	for line in source.split_into_lines() {
		if line.starts_with('module ') {
			return line['module '.len..].all_before('//').trim_space()
		}
	}
	return 'main'
}

fn module_name(name string, n int) string {
	mut id := 's_'
	for c in name.to_lower() {
		id += if c.is_letter() || c.is_digit() { c.ascii_str() } else { '_' }
	}
	return '${id}_${n}'
}

// needs_own_program reports whether `source` has something that V does for a
// test file and the generated program does not, or that would reach the other
// files in it. It errs on the side of a program too many: these words in a
// text or a comment count too.
fn needs_own_program(source string) bool {
	if declared_module(source) != 'main' {
		return true
	}
	for part in ['fn init(', 'fn cleanup(', 'fn before_each(', 'fn after_each(', '// vtest vflags:'] {
		if source.contains(part) {
			return true
		}
	}
	lines := source.split_into_lines()
	for i, line in lines {
		// `pub fn test_x`, `@[some] fn test_x`, one inside a `$if`, two spaces.
		if !line.starts_with('fn test') && has_fn(line, 'test') {
			return true
		}
		if line.starts_with('fn test') && i > 0 && lines[i - 1].starts_with('@[') {
			return true
		}
		// Is it the path, or the word in a text?
		for word in ['@FILE', '@DIR'] {
			before := line.all_before(word)
			if before != line && (line.starts_with('#') || before.count("'") % 2 == 1
				|| before.count('"') % 2 == 1) {
				return true
			}
		}
	}
	return false
}

// fn_name is the name of the function that a line starting with `fn ` declares.
fn fn_name(line string) string {
	return line['fn '.len..].all_before('(')
}

// has_fn reports whether the line declares a function whose name starts so.
fn has_fn(line string, name string) bool {
	return !line.starts_with('//') && line.fields().join(' ').contains('fn ' + name)
}

// needs_its_folder reports whether a copy of the test elsewhere would not be
// the same: there are other sources of its module beside it, or a v.mod nearer
// than the project's.
fn needs_its_folder(path string, root string) bool {
	mut dir := os.dir(path)
	for entry in os.ls(dir) or { []string{} } {
		if entry.ends_with('.v') && !entry.contains('_test.') {
			return true
		}
	}
	for dir != root {
		if os.exists(os.join_path(dir, 'v.mod')) {
			return true
		}
		dir = os.dir(dir)
	}
	return false
}

// read_directives reads the `// suite:` lines at the top of the file, its
// `// vtest build:` and `// vtest vflags:` lines as `v test` does, and its test
// functions.
fn (mut f TestFile) read_directives(env &build_constraint.Environment, os_name string) ! {
	if !f.path.ends_with('_test.v') && !f.path.ends_with('_test.c.v') {
		f.state = .skipped // foo_test.amd64.v: of one backend or architecture
	}
	for platform in ['linux', 'windows', 'darwin', 'macos'] {
		if f.name.ends_with('_' + platform) && platform.replace('darwin', 'macos') != os_name {
			f.state = .skipped
		}
	}
	mut top := true
	for line in f.source.split_into_lines() {
		if line != '' && !line.starts_with('//') && !line.starts_with('module ') {
			top = false
		}
		if line.starts_with('// vtest build:') {
			expression := line.all_after('// vtest build:').all_before('//').trim_space()
			for word in expression.replace_each(['!', ' ', '(', ' ', ')', ' ', '&&', ' ', '||',
				' ', ' ?', '?']).fields() {
				if !word.ends_with('?') && word !in ['linux', 'windows', 'macos', 'freebsd', 'openbsd'] {
					return error('${f.path}: `// vtest build:` takes systems and `name?` here, not `${word}`')
				}
			}
			if !env.eval(expression)! {
				f.state = .skipped
			}
		} else if line.starts_with('// vtest vflags:') {
			f.vflags = line.all_after('// vtest vflags:').fields()
		} else if top && line.starts_with('// suite:') {
			words := line.all_after('// suite:').fields()
			ask := words[0] or { '' }
			if ask == 'exclusive' {
				f.exclusive = true
			} else if ask == 'separate' {
				f.separate = true
			} else if ask == 'one-at-a-time' && words.len > 1 && !words[1].contains('/') {
				if words[1] !in f.resources {
					f.resources << words[1]
				}
			} else if ask == 'timeout' && words.len > 1 && words[1].int() > 0 {
				f.timeout = words[1].int()
			} else {
				return error('${f.path}: unknown request `${line}`')
			}
		}
	}
	f.resources.sort()
	mut end := []Call{}
	for i, line in f.source.split_into_lines() {
		if has_fn(line, 'test_') {
			f.functions++
		}
		if !line.starts_with('fn test') {
			continue
		}
		call := Call{
			name: fn_name(line)
			line: i + 1
		}
		if call.name.starts_with('test_') {
			f.calls << call
		} else if call.name == 'testsuite_begin' {
			f.calls.prepend(call)
		} else if call.name == 'testsuite_end' {
			end << call
		}
	}
	f.calls << end
	if f.calls.any(!f.can_share(it)) {
		f.separate = true
	}
}

// can_share reports whether a copy of the file can have this test function,
// declaring a result if it does not (with_result). Not when the `{` is
// elsewhere, or the result is a `?`. Nor when the file names the function again:
// V lets a call ignore the result that the copy adds, and a failure with it.
fn (f &TestFile) can_share(call Call) bool {
	lines := f.source.split_into_lines()
	after := lines[call.line - 1].all_after(')').trim_space()
	if after.starts_with('!') {
		return true
	}
	return after.starts_with('{')
		&& lines.filter(!it.trim_space().starts_with('//') && has_word(it, call.name)).len == 1
		&& !has_word(after, call.name)
}

// has_word reports whether the name `word` is in the line, and not only as a
// part of longer ones.
fn has_word(line string, word string) bool {
	mut rest := line
	for {
		at := rest.index(word) or { return false }
		end := at + word.len
		if (at == 0 || !is_name_char(rest[at - 1])) && (end == rest.len || !is_name_char(rest[end])) {
			return true
		}
		rest = rest[end..]
	}
	return false
}

fn is_name_char(c u8) bool {
	return c.is_letter() || c.is_digit() || c == `_`
}
