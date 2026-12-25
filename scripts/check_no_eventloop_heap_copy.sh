#!/usr/bin/env bash
# check_no_eventloop_heap_copy.sh — the -prod C keeps the workers' EventLoop
# locals on the stack (vlang/v#34103, vanilla#389).
#
# V since 2026-11 copies a `mut` local to the heap (a memdup per call) when it
# is passed to a callback read from a struct field or a local, and keeps it on
# the stack when the callback is a function parameter. Every worker builds a
# core.EventLoop per request or async resume and hands it to such a callback,
# so the workers call them through call_wake / call_handler /
# call_conn_handler (server/callbacks.v, server/backend_epoll/callbacks_linux.c.v),
# whose parameter is the callback. A direct `slot.cont(..., mut event_loop)`
# brings the copy back without failing any test.
#
# Two checks on the -prod C of examples/simple and examples/http2_cleartext,
# and of examples/simple as generated for macOS and for Windows (`-os macos`,
# `-os windows`: the kqueue worker, server/async_darwin.c.v, and the IOCP one,
# server/async_windows.c.v, which no Linux build compiles):
#   - positive: each worker function below declares its EventLoop local by
#     value (`core__EventLoop event_loop = `), and http2_cleartext's
#     bridge_wake its WatchCapture. A copy in any shape V may emit (memdup,
#     HEAP, malloc + memcpy) turns that declaration into a pointer and fails
#     here. A renamed or removed function fails too: update the list.
#   - negative: no `memdup` of a core.EventLoop (or WatchCapture) anywhere,
#     to name the functions outside the list.
#     Nor of a ParkSlot, which a wait puts in its fd's queue: array.insert
#     copies its argument to the heap.
#
# Uses `v` from PATH, or $V. Run from the repo root. Exits non-zero on a copy,
# on a missing declaration, or when the C cannot be generated or read.

set -euo pipefail

V=${V:-v}
export V_C_ERROR_BUG_REPORT_DISABLED=1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# <C function>:<local>, all declared by value (`T <local> = `) in the -prod C.
eventloop_locals=(
    backend_epoll__deliver_wake:el
    backend_epoll__drain_pipelined:event_loop
    backend_epoll__drain_requests:event_loop
    backend_epoll__drain_takeover:event_loop
    backend_epoll__on_park_timeout:event_loop
    backend_epoll__on_watch_ready:event_loop
    backend_epoll__on_watch_ready:bg_loop
    backend_epoll__run_tombstone:dead_loop
    backend_epoll__call_wait:el
    backend_epoll__run_dead_wait:el
    backend_epoll__start_body_drain:event_loop
    server__iou_drain_requests:event_loop
    server__iou_start_body_drain:event_loop
    server__handle_io_uring_poll:event_loop
    server__drain_pipelined_iou:event_loop
    server__iou_run_tombstone:dead_loop
    server__iou_run_background:bg_loop
    server__iou_start_background:startup_loop
)
# The kqueue worker's, in the C generated for macOS.
kqueue_locals=(
    server__KqWorker__drain_requests:event_loop
    server__KqWorker__start_body_drain:event_loop
    server__KqWorker__resume:event_loop
    server__KqWorker__run_orphan:event_loop
    server__KqWorker__drain_takeover:event_loop
    server__KqWorker__deliver_wake:el
    server__KqWorker__notify_closed:el
    server__KqWorker__run_background:bg_loop
    server__KqWorker__call_wait:el
    server__KqWorker__run_dead_wait:el
    server__KqWorker__start_background:startup_loop
)
# The IOCP worker's, in the C generated for Windows.
iocp_locals=(
    server__WinWorker__drain_requests:event_loop
    server__WinWorker__start_body_drain:event_loop
    server__WinWorker__resume:event_loop
    server__WinWorker__run_orphan:event_loop
    server__WinWorker__drain_takeover:event_loop
    server__WinWorker__deliver_wake:el
    server__WinWorker__notify_closed:el
    server__WinWorker__run_background:bg_loop
    server__WinWorker__start_background:startup_loop
)

status=0

# gen <example> [os]: writes $tmp/<example>.c, or $tmp/<example>_<os>.c with
# the C generated for that OS, or fails the whole script.
gen() {
    local name="$1${2:+_$2}"
    local c="$tmp/$name.c"
    if ! "$V" ${2:+-os "$2"} -prod -o "$c" "examples/$1/src" >"$tmp/$name.log" 2>&1; then
        cat "$tmp/$name.log"
        echo "examples/$1: v ${2:+-os $2 }-prod -o $name.c failed" >&2
        exit 2
    fi
    if [ ! -s "$c" ]; then
        echo "examples/$1: v produced no C ($c)" >&2
        exit 2
    fi
}

# by_value <example> <C type> <function:local>...: each function declares the
# local by value.
by_value() {
    local ex=$1 type=$2
    shift 2
    local missing
    if ! missing=$(awk -v type="$type" -v want="$*" '
        BEGIN {
            n = split(want, w, " ")
            for (i = 1; i <= n; i++) {
                split(w[i], p, ":")
                need[p[1] SUBSEP p[2]] = 1
            }
        }
        /^[A-Za-z_].*\) \{$/ {
            # `__attribute__((noinline)) void f(` (V_NOINLINE on older V).
            line = $0
            sub(/^__attribute__\(\([^)]*\)\) */, "", line)
            o = index(line, "(")
            head = substr(line, 1, o - 1)
            k = split(head, parts, /[ *]+/)
            fn = parts[k]
            next
        }
        /^}/ { fn = ""; next }
        fn != "" && $1 == type && $3 == "=" {
            seen[fn SUBSEP $2] = 1
        }
        END {
            for (key in need) {
                if (!(key in seen)) {
                    split(key, p, SUBSEP)
                    printf "  %s: %s %s = (by value) not found\n", p[1], type, p[2]
                }
            }
        }
    ' "$tmp/$ex.c"); then
        echo "examples/$ex: awk failed on the generated C" >&2
        exit 2
    fi
    if [ -n "$missing" ]; then
        printf 'examples/%s: a local is no longer on the stack (call the callback through call_wake / call_handler / call_conn_handler, vlang/v#34103):\n%s\n\n' "$ex" "$missing"
        status=1
    fi
}

# no_memdup <example> <C type regex>
no_memdup() {
    local hits
    # memdup(&__esc_0, sizeof(T)) of a local, memdup(&(T){...}, ...) of a literal.
    if ! hits=$(awk -v re="($2)\\\\*\\\\)\\\\(?memdup|memdup\\\\(&\\\\(($2)\\\\)" '
        /^[A-Za-z_].*\) \{$/ { fn = $0 }
        $0 ~ re { sub(/^[ \t]+/, ""); printf "  %s\n    in %s\n", $0, fn }
    ' "$tmp/$1.c"); then
        echo "examples/$1: awk failed on the generated C" >&2
        exit 2
    fi
    if [ -n "$hits" ]; then
        printf 'examples/%s: a local copied to the heap per call (call the callback through call_wake / call_handler / call_conn_handler, vlang/v#34103):\n%s\n\n' "$1" "$hits"
        status=1
    fi
}

gen simple
by_value simple core__EventLoop "${eventloop_locals[@]}"
no_memdup simple 'core__EventLoop|backend_epoll__ParkSlot'

gen http2_cleartext
by_value http2_cleartext core__EventLoop "${eventloop_locals[@]}"
by_value http2_cleartext main__WatchCapture bridge_wake:capture
no_memdup http2_cleartext 'core__EventLoop|backend_epoll__ParkSlot|main__WatchCapture'

gen simple macos
by_value simple_macos core__EventLoop "${kqueue_locals[@]}"
no_memdup simple_macos 'core__EventLoop'

gen simple windows
by_value simple_windows core__EventLoop "${iocp_locals[@]}"
no_memdup simple_windows 'core__EventLoop'

if [ "$status" -eq 0 ]; then
    echo "no EventLoop heap copy in the -prod C ($((${#eventloop_locals[@]} + ${#kqueue_locals[@]} + ${#iocp_locals[@]})) worker locals and bridge_wake's capture on the stack)"
fi
exit "$status"
