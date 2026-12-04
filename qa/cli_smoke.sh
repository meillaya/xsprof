#!/bin/sh
# Deterministic CLI contract smoke: help, version, usage, and a fail-closed
# refusal. No KVM is required or used: the refusal scenario points at two
# missing kernel libraries, so the probe refuses before a VM or output
# directory is created.
#
# Usage: sh qa/cli_smoke.sh
# Exit:  0 PASS, 1 a contract mismatch.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
BIN=${XSPROF_BIN:-"$ROOT/zig-out/bin/xsprof"}
fail() {
    printf 'cli_smoke: FAIL: %s\n' "$*" >&2
    exit 1
}
[ -x "$BIN" ] || fail "missing $BIN; run ./tools/zig build first"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

"$BIN" help > "$TMP/help.txt" || fail "help exited non-zero"
grep -q 'xsprof ab' "$TMP/help.txt" || fail "help does not document ab"

"$BIN" version > "$TMP/version.txt" || fail "version exited non-zero"
grep -q '^xsprof [0-9]' "$TMP/version.txt" || fail "version line is wrong"

"$BIN" ab --help > "$TMP/ab-help.txt" || fail "ab --help exited non-zero"
grep -q 'xsprof ab SCENARIO' "$TMP/ab-help.txt" || fail "ab help is wrong"

set +e
"$BIN" ab >/dev/null 2>&1
[ "$?" -eq 2 ] || { set -e; fail "bare ab must exit 2"; }
set -e
cat > "$TMP/scenario.json" <<EOF
{"baseline":{"kernel_lib":"$TMP/missing-baseline"},"candidate":{"kernel_lib":"$TMP/missing-candidate"},"decide":{"missed_deadline_max":0,"wakeup_p99_max_regression_pct":10},"runs":2,"schema":"xsprof/ab-scenario/v1","vm":{"cpus":2,"image":"alpine","memory_mib":1024},"workload":{"period_us":1000,"seconds":2,"threads":2,"warmup_seconds":0}}
EOF
set +e
"$BIN" ab "$TMP/scenario.json" --out "$TMP/out" > "$TMP/stdout" 2> "$TMP/stderr"
status=$?
set -e
[ "$status" -eq 4 ] || fail "missing kernels must REFUSE with exit 4 (got $status)"
grep -q 'REFUSE' "$TMP/stderr" || fail "refusal reason is missing"
grep -Eq 'no /dev/kvm|smolvm|baseline kernel library missing' "$TMP/stderr" || fail "refusal does not name the first missing capability"
[ ! -e "$TMP/out" ] || fail "refusal created the output directory"

set +e
"$BIN" ab "$TMP/bad.json" --out "$TMP/out2" >/dev/null 2>&1
[ "$?" -eq 4 ] || { set -e; fail "missing scenario must REFUSE with exit 4"; }
set -e

printf 'cli_smoke: PASS\n'
