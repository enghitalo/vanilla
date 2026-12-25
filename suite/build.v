module main

import os

// compile builds the binary of the round, and one of its own for each file
// that cannot be in it. A file that does not compile there either fails, and
// the others go on without it.
fn compile(mut files []&TestFile, build string, o Options) {
	for mut f in files {
		if f.state == .waiting && f.functions == 0 {
			f.state = .failed
			println('FAIL            ${f.name}: has no test function')
		}
	}
	src := os.join_path(build, 'src')
	bin := os.join_path(build, 'bin')
	os.rmdir_all(bin) or {}
	os.mkdir_all(bin) or { quit(err.msg()) }
	mut together := files.filter(it.state == .waiting && !it.separate)
	for together.len > 0 {
		generate(mut together, src) or { quit(err.msg()) }
		all := os.join_path(bin, 'all')
		v_build(o.vflags, all, os.join_path(src, 'all_test.v')) or {
			// What an error names, or all of them, may still compile alone.
			mut apart := blamed(together, err.msg())
			if apart.len == 0 {
				apart = together.clone()
			}
			println('suite: with a program of their own, as they do not compile with the others (`// suite: separate` in them saves the attempt): ${apart.map(it.name).join(' ')}')
			for mut f in apart {
				f.separate = true
			}
			together = together.filter(!it.separate)
			continue
		}
		for mut f in together {
			f.bin = all
		}
		break
	}
	mut last := ''
	for mut f in files {
		if f.state != .waiting || !f.separate {
			continue
		}
		f.bin = os.join_path(bin, f.id)
		mut vflags := o.vflags.clone()
		vflags << f.vflags
		v_build(vflags, f.bin, f.path) or {
			f.state = .failed
			println('FAIL            ${f.name}: does not compile')
			text := errors_only(err.msg())
			println(indent(if text == last { 'the same errors' } else { text }))
			last = text
		}
	}
}

// v_build runs the compiler this program was built with.
fn v_build(vflags []string, bin string, source string) ! {
	mut words := [@VEXE]
	words << vflags
	words << ['-o', bin, source]
	code, output := capture(words, os.environ(), bin + '.log', max_int) or { return err }
	if code != 0 {
		return error(output)
	}
}

// blamed lists the files that an error of the build names.
fn blamed(files []&TestFile, output string) []&TestFile {
	errors := output.split_into_lines().filter(it.contains(' error: ')).join('\n')
	return files.filter(errors.contains('/${it.id}/'))
}

// errors_only drops the compiler's notices and warnings, with the source lines
// under them.
fn errors_only(output string) string {
	mut kept := []string{}
	mut keep := true
	for line in output.split_into_lines() {
		if line.contains(' notice: ') || line.contains(' warning: ') {
			keep = false
		} else if line.contains('error: ') || !line.starts_with(' ') {
			keep = true
		}
		if keep {
			kept << line
		}
	}
	return kept.join('\n')
}

// ran_all is what the generated program prints after the last test: a test that
// calls exit(0) must not pass for the ones after it.
const ran_all = '-- all ran'

// generate writes one module per file, a copy with only its module line,
// `pub`, @FILE and @DIR changed, and a test that runs the file it is told to. A
// test, and not a main: V then counts the asserts of every module.
fn generate(mut files []&TestFile, src string) ! {
	os.rmdir_all(src) or {}
	mut imports := []string{}
	mut arms := []string{}
	for mut f in files {
		dir := os.join_path(src, f.id)
		os.mkdir_all(dir)!
		os.write_file(os.join_path(dir, f.id + '.v'), f.as_module())!
		imports << 'import ${f.id}'
		mut arm := "\t\t'${f.name}' {\n"
		for call in f.calls {
			name := call.trim_right('!')
			arm += "\t\t\teprintln('-- ${name}')\n\t\t\t${f.id}.${name}()"
			arm += if call.ends_with('!') { '!\n' } else { '\n' }
		}
		arms << arm + '\t\t}'
	}
	os.write_file(os.join_path(src, 'all_test.v'), 'module main

import os
${imports.join('\n')}

fn test_file() ! {
	match os.args[1] {
${arms.join('\n')}
		else { assert false, os.args[1] }
	}
	eprintln("${ran_all}")
}
')!
}

fn (mut f TestFile) as_module() string {
	mut lines := f.source.split_into_lines()
	mut named := false
	for i, line in lines {
		if line.starts_with('module ') {
			lines[i] = 'module ${f.id}'
			named = true
			break
		}
	}
	f.shift = 0
	if !named {
		lines.prepend('module ${f.id}')
		f.shift = 1
	}
	for i, line in lines {
		if line.starts_with('fn test') {
			lines[i] = 'pub ' + line
		}
		lines[i] = replace_word(lines[i], '@FILE', 'suite_source_file')
		lines[i] = replace_word(lines[i], '@DIR', 'suite_source_dir')
	}
	lines << ['', "const suite_source_file = '${f.path}'",
		"const suite_source_dir = '${os.dir(f.path)}'", '']
	return lines.join('\n')
}

// replace_word replaces `word` where no longer name starts with it (@FILE, not
// @FILE_LINE).
fn replace_word(line string, word string, by string) string {
	mut out := ''
	mut rest := line
	for {
		at := rest.index(word) or { break }
		end := at + word.len
		longer := end < rest.len && (rest[end].is_letter() || rest[end].is_digit() || rest[end] == `_`)
		out += rest[..at] + if longer { word } else { by }
		rest = rest[end..]
	}
	return out + rest
}

// original_paths names the project's own files again in the compiler's or a
// test's output: the generated copy of tests/foo_test.v is
// .suite/src/s_tests_foo/s_tests_foo.v, with the same line numbers, or one
// more (TestFile.shift).
fn original_paths(files []&TestFile, output string) string {
	mut text := output
	for f in files {
		tail := '${f.id}/${f.id}.v'
		if !text.contains(tail) {
			continue
		}
		mut lines := text.split_into_lines()
		for i, line in lines {
			at := line.index(tail) or { continue }
			start := (line[..at].last_index(' ') or { -1 }) + 1
			mut rest := line[at + tail.len..]
			if f.shift > 0 && rest.len > 1 && rest[0] == `:` && rest[1].is_digit() {
				n := rest[1..].int()
				rest = ':${n - f.shift}' + rest[1 + n.str().len..]
			}
			lines[i] = line[..start] + '${f.name}_test.v' + rest
		}
		text = lines.join('\n')
	}
	return text
}
