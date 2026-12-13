#!/usr/bin/env sh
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
#   - examples/simple (epoll and io_uring workers): no core.EventLoop memdup.
#   - examples/http2_cleartext (bridge_wake): no core.EventLoop or WatchCapture
#     memdup.
#
# Uses `v` from PATH, or $V. Run from the repo root. Exits non-zero on a copy.

set -u

V=${V:-v}
export V_C_ERROR_BUG_REPORT_DISABLED=1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

status=0
# check <example> <C type regex>
check() {
    c="$tmp/$1.c"
    if ! "$V" -prod -o "$c" "examples/$1/src" >"$tmp/$1.log" 2>&1; then
        cat "$tmp/$1.log"
        printf 'examples/%s: v -prod -o %s.c failed\n' "$1" "$1"
        status=1
        return
    fi
    # memdup(&__esc_0, sizeof(T)) of a local, memdup(&(T){...}, ...) of a literal.
    hits=$(awk -v re="($2)\\\\*\\\\)\\\\(?memdup|memdup\\\\(&\\\\(($2)\\\\)" '
        /^[A-Za-z_].*\) \{$/ { fn = $0 }
        $0 ~ re { sub(/^[ \t]+/, ""); printf "  %s\n    in %s\n", $0, fn }
    ' "$c")
    if [ -n "$hits" ]; then
        printf 'examples/%s: a local copied to the heap per call (call the callback through call_wake / call_handler / call_conn_handler, vlang/v#34103):\n%s\n\n' "$1" "$hits"
        status=1
    fi
}

check simple 'core__EventLoop'
check http2_cleartext 'core__EventLoop|main__WatchCapture'

if [ "$status" -eq 0 ]; then
    echo 'no EventLoop heap copy in the -prod C'
fi
exit $status
