// vtest build: linux
module main

import os

// Each file of this project goes wrong in its own way, or must not.
const project = {
	'v.mod':                     "Module {\n\tname: 'p'\n}\n"
	'chk/chk.v':                 'module chk\n\n@[assert_continues]\npub fn eq(a int, b int) {\n\tassert a == b\n}\n'
	'tests/pass_test.v':         'fn test_same_name() {\n\tassert true\n}\n\nfn test_with_a_result() ! {\n}\n'
	'tests/also_pass_test.v':    "import os\n\nconst same = 1\n\nfn test_same_name() {\n\tprintln('[test] no such thing; skipping')\n\tassert os.exists(@FILE) && @FILE.ends_with('also_pass_test.v')\n}\n"
	'tests/hook_test.v':         "import os\n\nfn test_hook() {\n\tassert os.getenv('DB') == 'db_tests/hook'\n}\n"
	'tests/separate_test.v':     '// suite: separate\nimport os\n\nfn test_separate() {\n\tassert os.args.len == 1\n}\n'
	'tests/windows_only_test.v': '// vtest build: windows\nfn test_windows() {\n\tassert false\n}\n'
	'tests/turn_a_test.v':       turn_source
	'tests/turn_b_test.v':       turn_source
	'tests/alone_test.v':        "// suite: exclusive\nimport os\n\nfn test_alone() ! {\n\tassert os.ls(os.getenv('SHARED'))!.filter(it.starts_with('running')).len == 1\n}\n"
	'red/wrong_test.v':          'fn test_wrong() {\n\tone := 1\n\tassert one == 2\n}\n'
	'red/error_test.v':          "fn test_error() ! {\n\treturn error('no luck')\n}\n"
	'red/no_result_test.v':      "import os\n\nfn test_passes() {\n}\n\nfn test_no_result() {\n\tos.ls('nowhere')!\n}\n"
	'many/a_test.v':             []string{len: 25, init: 'fn test_${index}() {\n\tassert no_such_${index}\n}\n'}.join('')
	'many/b_test.v':             'fn test_one() {\n\tassert not_here\n}\n'
	'many/c_test.v':             '/*\nfn test_old() {\n}\n*/\nfn test_now() {\n}\n'
	'tests/own_way_test.v':      'fn test_comment() /* why */ {\n}\n\nfn test_option() ? {\n}\n'
	'tests/tls_d_test.v':        'fn test_name() {\n}\n'
	'red/called_test.v':         "import os\n\nfn test_makes() {\n\tos.mkdir(os.join_path(os.getenv('TMPDIR'), 'd'))!\n}\n\nfn test_calls() {\n\ttest_makes()\n}\n\nfn testsuite_end() {\n\tos.rmdir(os.join_path(os.getenv('TMPDIR'), 'd'))!\n}\n"
	'red/in_company_test.v':     "import os\n\nfn test_in_company() ! {\n\tmark := os.getenv('SHARED') + '/seen'\n\tseen := os.exists(mark)\n\tos.write_file(mark, '')!\n\tassert seen\n}\n"
	'red/hangs_test.v':          '// suite: timeout 1\nimport time\n\nfn test_hangs() {\n\ttime.sleep(time.hour)\n}\n'
	'red/leaves_process_test.v': "import os\n\nfn test_leaves_process() {\n\tassert os.system('sleep 300 >/dev/null 2>&1 &') == 0\n}\n"
	'red/leaves_file_test.v':    "import os\n\nfn test_leaves_file() ! {\n\tos.write_file(os.join_path(os.temp_dir(), 'mine'), '')!\n}\n"
	'red/does_not_build_test.v': 'fn test_does_not_build() {\n\tassert no_such_name\n}\n'
	'red/separate_wrong_test.v': '// suite: separate\nfn test_separate_wrong() {\n\tassert 1 == no_such_name\n}\n'
	'tests/a-b_test.v':          'fn test_dash() {\n\tassert true\n}\n'
	'tests/a_b_test.v':          "import os\n\nfn test_dir() {\n\tassert os.base(@DIR) == 'tests'\n\tassert '@' + 'FILE' == '@FILE'\n}\n"
	'tests/hooks_test.v':        '__global before = 0\n\nfn before_each() {\n\tbefore++\n}\n\nfn test_hooks() {\n\tassert before == 1\n}\n'
	'red/hidden_test.v':         'fn test_seen() {\n\tassert true\n}\n\npub fn test_hidden() {\n\tassert false\n}\n'
	'red/begin_test.v':          'pub fn testsuite_begin() {\n\tassert false\n}\n\nfn test_begun() {\n\tassert true\n}\n'
	'red/spaces_test.v':         'fn test_seen() {\n\tassert true\n}\n\nfn  test_spaces() {\n\tassert false\n}\n'
	'red/continues_test.v':      'import chk\n\nfn test_continues() {\n\tchk.eq(1, 2)\n}\n'
	'flag/flag_test.v':          '// vtest build: some_flag?\nfn test_flag() {\n\tassert false\n}\n'
	'tests/arch_test.none.v':    'fn test_arch() {\n\tassert false\n}\n'
	'tests/no_result_test.v':    'import os\n\nfn testsuite_begin() {\n\tos.ls(@DIR)!\n}\n\nfn test_no_result() {\n\tos.read_file(@FILE)!\n}\n\nfn test_one_line() { os.ls(@DIR)! }\n\nfn testsuite_end() {\n\tos.ls(@DIR)!\n}\n'
	'red/empty_test.v':          'fn tested() {\n}\n'
	'red/exits_test.v':          'fn test_exits() {\n\texit(0)\n}\n\nfn test_never_ran() {\n\tassert false\n}\n'
	'clash/one_test.v':          clash_source.replace('NAME', 'one')
	'clash/two_test.v':          clash_source.replace('NAME', 'two')
	'clash/one.h':               'int suite_clash(void) { return 1; }\n'
	'clash/two.h':               'int suite_clash(void) { return 1; }\n'
	'red/after_test.v':          'fn test_after() {\n\tassert true\n}\n'
	'red/pass_test.v':           'fn test_pass() {\n\tassert true\n}\n'
}

// Two of these cannot be in one program, and no error of the build names a file.
const clash_source = '#include "@VMODROOT/clash/NAME.h"\n\nfn C.suite_clash() int\n\nfn test_clash() {\n\tassert C.suite_clash() == 1\n}\n'

// The two files with this source must not run at the same time.
const turn_source = "// suite: one-at-a-time suite_test\nimport os\nimport time\n\nfn test_turn() ! {\n\tdir := os.getenv('SHARED') + '/turn'\n\tos.mkdir(dir)!\n\ttime.sleep(300 * time.millisecond)\n\tos.rmdir(dir)!\n}\n"

struct Bench {
	root string
	exe  string
}

fn new_bench() !Bench {
	b := Bench{
		root: os.join_path(os.temp_dir(), 'suite_test_${os.getpid()}')
		exe:  os.join_path(os.temp_dir(), 'suite_test_${os.getpid()}.exe')
	}
	for name, source in project {
		path := os.join_path(b.root, name)
		os.mkdir_all(os.dir(path))!
		os.write_file(path, source)!
	}
	os.mkdir(os.join_path(b.root, 'shared'))!
	built := os.exec([@VEXE, '-o', b.exe, os.dir(@FILE)])
	assert built.exit_code == 0, built.output
	return b
}

fn (b Bench) run(args string) os.Result {
	before := 'touch \$SHARED/running.\$\$; echo DB=db_\$SUITE_NAME; echo running=\$SHARED/running.\$\$'
	after := 'rm \$running; test \$SUITE_NAME != red/after'
	command := "cd ${b.root} && SHARED=${b.root}/shared ${b.exe} -j 4 -before '${before}' -after '${after}' ${args} 2>&1"
	return os.exec(['/bin/sh', '-c', command])
}

fn (b Bench) close() {
	os.rmdir_all(b.root) or {}
	os.rm(b.exe) or {}
}

// has fails with the whole output when `part` is not in it.
fn has(output string, part string) {
	assert output.contains(part), output
}

fn test_a_round() ! {
	b := new_bench()!
	defer {
		b.close()
	}
	green := b.run('-seed 7 tests -- -enable-globals')
	assert green.exit_code == 0, green.output
	has(green.output, '13 passed, 0 failed, 2 skipped; 16 test functions; seed 7;')
	assert !green.output.contains('do not compile with the others'), green.output
	has(green.output, 'SKIP            tests/windows_only')
	has(green.output, '[test] no such thing; skipping')
	// The seed gives the order again.
	assert started(b.run('-seed 7 -j 1 tests -- -enable-globals').output) == started(b.run('-seed 7 -j 1 tests -- -enable-globals').output)
	assert started(b.run('-seed 7 -j 1 tests -- -enable-globals').output) != started(b.run('-seed 8 -j 1 tests -- -enable-globals').output)

	red := b.run('red')
	assert red.exit_code == 1, red.output
	has(red.output, '1 passed, 17 failed, 0 skipped')
	has(red.output, 'red/wrong_test.v:3: fn test_wrong')
	has(red.output, 'red/wrong: fails alone too: exit code 1')
	has(red.output, 'red/error_test.v:1: fn test_error failed propagation with error: no luck')
	has(red.output, 'red/no_result_test.v:6: fn test_no_result failed propagation with error: ')
	has(red.output, 'red/spaces: exit code 1')
	has(red.output, 'red/called: exit code 1')
	has(red.output, 'red/begin: exit code 1')
	has(red.output, 'red/continues: exit code 1')
	has(red.output, 'red/in_company: passes alone')
	has(red.output, 'red/hangs: not done after 1 s')
	has(red.output, 'red/leaves_process: left a process running')
	has(red.output, 'red/leaves_file: left files in TMPDIR: mine')
	has(red.output, 'red/after: -after failed')
	has(red.output, 'red/hidden: exit code 1')
	has(red.output, 'red/empty: has no test function')
	has(red.output, 'red/exits: ended before its last test')
	has(red.output, 'red/does_not_build: does not compile')
	has(red.output, 'red/does_not_build_test.v:2:')
	has(red.output, 'red/separate_wrong: does not compile')
	assert os.ls(os.join_path(b.root, 'shared'))! == ['seen']

	// V shows 20 errors by default, and one per function: a's would hide b's.
	many := b.run('many')
	assert many.exit_code == 1, many.output
	assert many.output.count('do not compile with the others') == 1, many.output
	has(many.output, '        many/a_test.v:2:9: error: undefined ident: `no_such_0`\n        many/b_test.v:2:9: error: undefined ident: `not_here`\n        many/c: unknown function: ')
	has(many.output, '1 passed, 2 failed')

	clash := b.run('clash')
	assert clash.exit_code == 0, clash.output
	has(clash.output, 'with a program of their own')
	has(clash.output, '2 passed, 0 failed')

	skipped := b.run('tests/windows_only_test.v')
	assert skipped.exit_code == 0, skipped.output

	for refused in ['tests -- -prod', '-seed abc tests', '-j 0 tests', 'nowhere'] {
		res := b.run(refused)
		assert res.exit_code == 2, res.output
	}
	assert b.run('flag').exit_code == 0
	os.setenv('VFLAGS', '-d some_flag', true)
	assert b.run('flag').exit_code == 1
	os.setenv('VFLAGS', '-prod', true)
	prod := b.run('tests')
	os.unsetenv('VFLAGS')
	assert prod.exit_code == 2, prod.output
}

fn started(output string) []string {
	return output.split_into_lines().filter(it.starts_with('OK ')).map(it.all_after(' s  '))
}
