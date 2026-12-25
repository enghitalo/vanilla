# vtest — event-driven e2e testing for vanilla

Design document. Read this before touching `vtest/` or the e2e tests built on it.
Everything here was validated by spikes against the real server before the module
was written (128-conn pipelined storm: 1024 responses, one `poll(-1)` loop, 3 poll
iterations; 64-conn slowloris storm: all reaped by the server's own
`read_timeout_ms` with zero client-side timeouts).

## Goals (the contract)

1. **Concurrent by default.** A test fires N connections at once — heterogeneous
   traffic (well-behaved, pipelined, stalled, malformed) hitting all workers
   simultaneously, like production. The current one-connection-at-a-time tests
   cannot exercise SO_REUSEPORT sharding or cross-worker behavior; vtest can.
2. **No test-side clocks.** There is no timeout anywhere in a vtest test. The only
   clock in the program is the server's own config (`Limits.read_timeout_ms`,
   `write_timeout_ms`, `idle_timeout_ms`, shutdown grace). A stalled-client test *completes* because
   the server's reaper closes the connection — the test exercises the timeout
   machinery instead of duplicating it. If the server loses liveness entirely, the
   test hangs: that is the correct signal (CI step timeout is the backstop).
   The one bounded wait: `drive()` gives the server up to its shutdown grace to
   finish closing bookkeeping before it samples the leak counters
   (`inflight_after`, `active_after`). It never decides a test's outcome — a
   real leak never settles and the counters are then sampled as they are.
3. **Starts when the server is ready, ends when everything answered.** The test
   author never sees readiness: `drive()`/`start()` own the lifecycle and fire the
   client reactor from `after_server_start`. A run terminates exactly when every
   connection reached its terminal state (expectation met, or EOF from the server).
   Deterministic completion, not deadline expiry.
4. **The guts, mirrored.** The client is built from the same idioms as the server:
   non-blocking fds, one readiness loop, accumulated buffers, framing as a pure
   predicate over bytes, self-pipe wakeups. Reading vtest teaches you the server.
   Results expose server internals (post-drain `inflight`/`active_conns` counters)
   so every test asserts leak-freedom for free.

## API surface (all of it)

```v
// A Script is one connection's life, as data. No behavior hides in it.
pub struct Script {
pub:
	rounds   []Round // sequenced: round k+1 sends only after round k's expectation met
	then_eof bool    // after the last round, require the SERVER to close (EOF)
	shut_wr  bool    // half-close (SHUT_WR) after the final send — RFC 9112 §9.6 tests
}

pub struct Round {
pub:
	send  []u8
	want  int = 1                       // sugar: `until: frames(want)`
	until fn (acc []u8) bool = unsafe { nil } // general form: pure predicate over accumulated bytes
}

pub struct ConnResult {
pub mut:
	frames      [][]u8 // complete Content-Length-framed responses, in arrival order
	raw         []u8   // everything received (SSE/chunked asserts read this)
	eof         bool   // server closed the connection
	reset       bool   // ... with a reset (ECONNRESET), not an orderly close
	unmet       bool   // reached EOF before the script's expectations were satisfied
	connect_err string
}

pub struct Outcome {
pub:
	group          Group        // this call's connections, for a later wait()/send()
	conns          []ConnResult // SAME order as the scripts passed in: position = identity
	inflight_after i64          // server counters sampled after shutdown drain —
	active_after   i64          // assert == 0 to prove nothing leaked
}

// One-shot: new_server(port:0) → spawn run() → reactor at readiness → all scripts
// terminal → shutdown(grace) → Outcome.
pub fn drive(config server.ServerConfig, scripts []Script) !Outcome

// Session form, for cross-connection choreography (SSE, shutdown-while-in-flight):
pub fn start(config server.ServerConfig) !&Harness
pub fn (mut h Harness) fire(scripts []Script) !Outcome   // returns when THESE scripts' last round completed; conns stay open in the reactor
pub fn (mut h Harness) wait(group Group, until fn (acc []u8) bool) !Outcome // block until predicate holds on every conn of the group (or EOF)
pub fn (mut h Harness) send(group Group, bytes []u8, until fn (acc []u8) bool) !Outcome // write bytes on every still-open conn of the group, then wait like wait()
pub fn (mut h Harness) stop()                             // close client fds, end the server (its workers too, but on kqueue; panics when they do not end)

// Predicates (pure fns over accumulated bytes — the client-side mirror of the
// server's pure handler):
pub fn frames(n int) fn (acc []u8) bool      // n complete CL-framed responses
pub fn headers_seen(acc []u8) bool           // first \r\n\r\n arrived (SSE head, 100-continue…)
pub fn count(needle string, n int) fn (acc []u8) bool

pub fn repeat(n int, s Script) []Script
```

### Semantics and guarantees

- **Ordering:** `Outcome.conns[i]` is the result of `scripts[i]`. Within one
  connection, `frames[j]` answers the j-th request (RFC 9112 response ordering).
  Across connections there is no global order — assert per index or in aggregate.
- **Terminal states per connection:** expectation of the final round met (client
  closes, `eof=false`), or `then_eof` satisfied by server close, or premature EOF
  (recorded as `unmet=true` + whatever arrived — the test's asserts catch it).
  Refused/reset connects land in `connect_err`.
- **Rounds** sequence *within* a connection with no barrier across connections.
  `fire()` sequences *groups* of connections: an ordering step for choreography
  (subscribe-all → publish → expect events) with completion, never sleeps.
- **Continuing a conversation:** `send(out.group, bytes, until)` writes more
  bytes on connections a previous `fire()` left open — e.g. a second request
  after the server's clock has moved on (a later `fire()` whose connections the
  server had to reap), proving the first connection was NOT reaped in between.
  `wait(group, until)` is `send` with no bytes.
- **No client timeouts, ever.** The reactor blocks in `poll(fds, -1)`. Progress
  comes from the server (bytes or close). See goal 2 for the hang contract.

## Reactor mechanics (one file, ~300 lines, read it once)

- One thread, started by `start()`/`drive()`, woken from `after_server_start` so
  the first connect happens at the readiness instant (listeners are bound+listening
  even earlier — `new_server` is synchronous — so the backlog would absorb earlier
  connects anyway; the hook is the honest signal).
- Per connection: `transport.dial_tcp` / `dial_unix` (raw non-blocking fd — no
  vlib TcpConn). A TCP connect may still be in flight when the fd enters the
  reactor (EINPROGRESS); the first round's unsent bytes arm `POLLOUT`, which
  resolves it, and a refused connect surfaces as `POLLERR`/`POLLHUP` ⇒ `eof`
  with the script unmet (the refusal asserts accept both shapes). When the
  server config sets `unix_socket_path`, `fire()` dials the socket file — a
  UDS e2e is a TCP e2e plus that one config line. State: bytes sent
  (partial-send loop), accumulated `acc []u8` (noscan, sized 8 KiB, grows),
  current round index, terminal flag.
- Sends use `MSG_NOSIGNAL` on Linux and `SO_NOSIGPIPE` (per socket, at dial)
  on darwin: a peer the server already closed must report an error, not raise
  SIGPIPE (vlib `net` used to SIG_IGN that process-wide; raw fds do not).
- Loop: build pollfd set of live conns (`POLLIN`, plus `POLLOUT` while the current
  round's send is unfinished) + the self-pipe (`fire`/`wait`/`stop` wake the loop
  the same way the server's own reactor is woken from outside) → `poll(-1)` →
  drain readable fds into `acc` → run the current round's predicate → advance
  round / mark terminal → notify the test thread over a channel when a group
  completes.
- `EAGAIN` ends a read burst; `recv == 0` is EOF (terminal); `POLLERR`/reset is
  recorded, never fatal to the run. A reset also sets `reset`, so a test can
  require an orderly close: a reset can cut off the tail of a response.
- Frame counting = the Content-Length predicate `testkit` uses today, generalized
  to N and kept as a pure `fn (acc []u8) bool`.
- Windows: `WSAPoll` behind `$if windows` (same struct). The WSAPoll
  POLLERR-on-connect quirk never applies: `transport`'s Windows side connects
  synchronously (then switches the fd non-blocking), so refusal surfaces as a
  dial error. Winsock init happens inside `transport.dial_tcp` (WSAStartup is
  refcounted).

## The enabler: `port: 0` = kernel-assigned ephemeral port

`drive()` defaults to `port: 0` so parallel test binaries never coordinate ports
(the old hand-maintained registry 8121–8162/18181–18184 dies). A config with
`unix_socket_path` set sidesteps ports entirely: the server listens on the
socket file and the harness dials it (`tests/uds_test.v`,
`test_uds_vtest_scripts`).

Server-side change in `new_server` (cold path only):

- After the first listener is created (`socket.create_server_socket`), if
  `config.port == 0`, resolve the real port via `socket.local_port(socket_fd)`
  (new helper: `getsockname` + `ntohs`, the exact `peer_addr` call shape; ws2_32
  exports both with identical signatures, so one body serves all platforms).
- Use the resolved port for the io_uring per-worker listener loop — **this fixes a
  latent bug**: previously `port: 0` + io_uring bound n_workers *different*
  ephemeral ports, silently destroying the SO_REUSEPORT group.
- Store the resolved port in `Server.port` (immutable `pub`, so resolution must
  precede struct construction). Banners and `after_server_start` consumers then
  see the real port everywhere.
- Measured non-risks: 60k ephemeral binds against a held REUSEPORT listener → 0
  collisions (the kernel skips busy ports); cross-UID joiners get EADDRINUSE;
  listening sockets never enter TIME_WAIT.

## Where things live (module cycles decide this)

- `vtest/` is a **top-level module** (`import vtest`). It imports `server`
  (plus `transport` for dialing and `socket` for `shutdown_write`/nosigpipe),
  so it can never be imported from files compiled *as part of* module
  `server` — including that module's own `_test.v` files.
- Therefore socket e2e tests for the server live in **`tests/`** (repo root),
  standalone `_test.v` files importing `server` + `vtest`. They only ever
  used public API; they never needed module-internal access.
- Example tests are `module main` and import `vtest` directly, in place.
- `testkit` (deadline-bounded readers) stays for the hand-rolled
  escape-hatch tests; vtest does not import it.

## What stays hand-rolled (deliberately)

- The `after_server_start` contract test (it tests the hook itself).
- Graceful-shutdown drain (calls `server.drain()` or `shutdown()` mid-flight —
  lifecycle owned by the test; `start()`'s Harness exposes the underlying `&Server` for this).
- Unit-style tests (parser, reactor invariants, date cache) — untouched.

## Rules that keep tests correct (verified against V 0.5.2 codegen)

1. A failed `assert` longjmps and runs only *same-frame* defers — keep every
   assert of a scenario in the fn that owns any `defer`; helpers return values.
2. `fn [mut x]` closures **copy** the struct (memdup); only reference fields
   (`&core.Counter`) are shared across copies. Never rely on closure-side struct
   mutation being visible outside.
3. io_uring allows one live ring per process: within one test binary, a test must
   fully `stop()`/shutdown its io_uring server before the next starts (the
   sequential-tests-per-file pattern already guarantees this).
4. Connections held open across `fire()` groups are subject to the server's
   idle deadline: with `read_timeout_ms` set, `idle_timeout_ms` inherits it, so a
   keep-alive connection that sits between groups gets EOF after `idle_ms()`.
   A test that parks connections (SSE subscribers, a later `send()`) needs
   `idle_timeout_ms: -1` or no read timeout. `-1` only exempts a connection
   that sits *between* requests: one whose first request is not complete yet
   (silent, or a partial head continued later with `send()`) stays under
   `read_timeout_ms` from accept, so such a test needs no read timeout at all
   (nor a positive `idle_timeout_ms`, which is then armed at accept instead).
   A "backstop" `read_timeout_ms` stays safe when the script sends all its
   bytes at once and never idles.

## Running many files: `v run suite`

`v test tests/` compiles a program per file and runs them one after the other.
[`suite/`](../suite/main.v) compiles one program with every file in it, and runs
it once per file, each in a process of its own, several at a time:

```sh
v run suite tests/
v run suite -j 4 -seed 7 tests/uds_test.v tests/late_detach_test.v -- -cc gcc -d vanilla_tls
```

A process per file keeps what a file does to itself (globals, signals, fds,
threads that outlive a test) out of the next one. What is outside the process
is still shared, so the runner looks for what one file does to another:

- The order is random. The last line of a round has its seed, and `-seed`
  repeats it.
- A file that fails runs again, alone. The round is red either way; the second
  run only tells whether the file is wrong by itself or needs company (another
  file, or the load) to fail.
- A file fails when it leaves a process running, or files in its `TMPDIR`,
  which is a folder of its own.
- A file has 60 seconds (`-timeout`). The runner then kills it with all it
  started, and shows the test it was in. A process that left the file's group
  (`setsid`) escapes this, and the check for processes left behind.

A file that does not compile with the others gets a program of its own, and fails
if it does not compile there either; the others run. The round starts with the
names of those files and the first error of each. A line of a test's output that
says it skipped something is shown even when the file passes.

What a file needs, it says at its top, under its `// vtest build:` line:

| Line | Meaning |
| --- | --- |
| `// suite: one-at-a-time <name>` | never at the same time as another file with the same name, in any round of this user on this machine |
| `// suite: exclusive` | after all the others, with nothing else of the round running |
| `// suite: separate` | a program of its own, for a file that cannot share one: C definitions that clash, or a `const` whose value does something (the constants of every file are set in every process) |
| `// suite: timeout <seconds>` | more, or less, than `-timeout` |

Some files get a program of their own without asking, the same one that `v test`
makes: those of a module other than `main`, or with other sources beside them (the
test of an example), and those with something only V's own test program does
(`before_each`, `init()`, `// vtest vflags:`, a test function inside a `$if`, one
that declares no result and is called by another function).
`v test` is as good for those.

What differs from `v test`:

- The first failed `assert` or `!` ends the file: its other tests do not run, nor
  does `testsuite_end`.
- A `!` that fails in a test is reported at the line of the test function, not at
  that of the `!`. (A test may use `!` without declaring a result, as in `v test`.)
- `-prod` is refused: V drops the asserts of a `-prod` program that `v test` did
  not build, so nothing could fail. Use `-- -cflags -O2`.
- A file is a module of its own: `typeof(x).name` and `@MOD` say so.
- `// vtest build:` knows systems and `-d` names, and refuses the rest (`gcc`,
  `amd64`). `// vtest retry:` and `// vtest flaky:` do nothing.
- A file for one architecture or backend (`foo_test.amd64.v`) is shown as
  skipped: leave it to `v test`.

### In your project

Nothing to copy: run it from the folder of your `v.mod`, with vanilla installed.

```sh
v run ~/.vmodules/enghitalo/vanilla/suite -before tests/db_up.sh -after tests/db_down.sh tests/
```

`-before` and `-after` are your part, run around each file. Both get
`SUITE_NAME` (`tests/orders` for `tests/orders_test.v`), and each `KEY=value`
line that `-before` prints becomes a variable of the test and of `-after`. They
have the time of a file each, and a round ended by a signal does not run
`-after`. What they leave running is theirs to end. A
database per file, copied from a template that has the migrations:

```sh
# tests/db_up.sh
db=t_$(echo "$SUITE_NAME" | tr / _)_$$
createdb --template=app_template "$db" >&2
echo "DATABASE=$db"

# tests/db_down.sh
dropdb --force "$DATABASE"
```

When only this round uses what a `one-at-a-time` name stands for, as on a CI
machine, `-free <name>` lets those files run together.

Start with the files as they are. Two that fight over something show up as
"passes alone": give each its own copy of it, or, if there is only one, the same
`one-at-a-time` name.

The generated sources go to `.suite/` beside your `v.mod`, which ignores itself
in git; `-keep` leaves them there to read. The runner needs flock and process
groups, so it does not run on Windows.

## Migration plan (each step = one commit, `v test .` green)

1. `docs/VTEST.md` (this file).
2. `socket.local_port()` + port-0 resolve in `new_server` (+ io_uring port-0 fix),
   with a test.
3. `vtest/` module: reactor + predicates + `drive`/`start`/`fire`/`wait`/`stop` +
   its own smoke tests in `tests/`.
4. Prova de fogo: migrate `tests/backend_behaviors_test.v` →
   `tests/backend_behaviors_test.v` on vtest (all 19 checks, same coverage,
   storms where they add value).
5. Migrate `server_test.v` (keep hook-contract test hand-rolled),
   `io_uring_backend_test.v`, `io_uring_queue_buf_test.v`.
6. Migrate example e2e tests (simple, simple3, async_pipe); delete every Harness
   copy and the port registry.
7. New capability tests: SSE fan-out (subscribe-all → publish → all receive,
   via `start`/`fire`/`wait`), mixed-traffic storm.

## Honest costs

- The reactor is new code (~300 lines) that itself must be trusted — mitigated by
  it being one file, spike-derived, and exercised by every e2e test in the tree.
- Declarative `Script`s are data, but they are one more concept; the escape hatch
  for anything they cannot express is "write the sockets by hand with testkit",
  which remains supported.
- Tests that would hang on a liveness bug hang instead of failing fast — accepted
  and intended (goal 2); the `timeout-minutes` on every CI job that runs `tests/`
  or example tests bound the damage (and run them under `timeout` locally).
