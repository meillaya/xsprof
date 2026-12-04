#!/bin/sh
# Host-side mutation gate for the A/B lab.
#
# The host CLI only parses, boots microVMs, copies evidence, and decides. It
# must not change scheduler/memory policy, write /proc or /sys, or issue a BPF
# syscall. The one allowlisted call is `sched_setaffinity` in the guest-only
# `xsprof-workload` binary (built for x86_64-linux-musl and mounted into the
# VM), which pins the measurement threads inside the guest.
#
# Usage: sh qa/no_host_mutation.sh
# Exit:  0 clean, 1 a forbidden call/path was found.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
fail=0

scan() { # pattern label
    pattern=$1
    label=$2
    if grep -RInE --include='*.zig' "$pattern" "$ROOT/src" 2>/dev/null | grep -v 'src/workload/main.zig' | grep -q .; then
        echo "no_host_mutation: $label" >&2
        grep -RInE --include='*.zig' "$pattern" "$ROOT/src" 2>/dev/null | grep -v 'src/workload/main.zig' >&2 || true
        fail=1
    fi
}

scan 'sched_setaffinity\(' 'sched_setaffinity outside the guest workload runner'
scan 'sched_setscheduler\(|sched_setattr\(|setpriority\(|capset\(|ioprio_set\(' 'direct scheduler/capability mutation syscall'
scan 'createFileAbsolute\([^)]*"/sys|createFileAbsolute\([^)]*"/proc' 'host write path under /proc or /sys'
scan 'openFileAbsolute\([^)]*"/sys[^"]*"[^)]*WRITE|openFileAbsolute\([^)]*"/proc[^"]*"[^)]*WRITE' 'writable /proc or /sys handle'
if grep -RIn --include='*.zig' 'linux\.bpf' "$ROOT/src" 2>/dev/null | grep -q .; then
    echo 'no_host_mutation: host BPF syscall' >&2
    fail=1
fi

[ "$fail" -eq 0 ] || exit 1
echo 'no_host_mutation: PASS'
