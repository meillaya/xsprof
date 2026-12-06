#!/bin/sh
# Host-only benchmark runner: record an A/B result for a committed scenario.
#
# Runs one scenario through the real two-arm lab and leaves its evidence under
# the gitignored build directory, so the numbers in docs/PERFORMANCE.md can be
# re-derived. PASS, FAIL and INCONCLUSIVE are all results; only a refusal or a
# missing prerequisite is an error.
#
# Usage: sh qa/benchmark.sh [SCENARIO]
#   SCENARIO defaults to fixtures/ab/scx-lavd.scenario.json.
#   XSPROF_BENCH_OUT moves the evidence root (default lab/scx/build/bench).
# Exit: 0 a decision was produced, 1 no decision, 2 a prerequisite is unavailable.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
BIN=${XSPROF_BIN:-"$ROOT/zig-out/bin/xsprof"}
SCENARIO=${1:-"$ROOT/fixtures/ab/scx-lavd.scenario.json"}
OUT_ROOT=${XSPROF_BENCH_OUT:-"$ROOT/lab/scx/build/bench"}
case "$OUT_ROOT" in
    /*) ;;
    *) OUT_ROOT="$ROOT/$OUT_ROOT" ;;
esac

say() { printf 'benchmark: %s\n' "$*"; }
skip() { say "SKIP: $*"; exit 2; }
fail() {
    printf 'benchmark: FAIL: %s\n' "$*" >&2
    exit 1
}

[ -e /dev/kvm ] || skip "/dev/kvm is not available; the benchmark needs KVM"
[ -x "$BIN" ] || skip "missing $BIN; run ./tools/zig build first"
[ -f "$SCENARIO" ] || skip "scenario not found: $SCENARIO"
if [ -z "${XSPROF_SMOLVM:-}" ] && ! command -v smolvm >/dev/null 2>&1; then
    skip "smolvm 1.38.x not found (set XSPROF_SMOLVM or PATH)"
fi

name=$(basename "$SCENARIO" .scenario.json)
OUT="$OUT_ROOT/$name"
case "$OUT" in
    "$ROOT"/lab/scx/build/*) ;;
    *) fail "refusing to clean an output path outside lab/scx/build: $OUT" ;;
esac
rm -rf "$OUT"
mkdir -p "$OUT_ROOT"
LOG="$OUT_ROOT/$name.log"

say "running $SCENARIO"
set +e
"$BIN" ab "$SCENARIO" --out "$OUT" > "$LOG" 2>&1
status=$?
set -e
tail -n 5 "$LOG" || true
case "$status" in
    0 | 1 | 3) ;;
    *)
        printf 'benchmark: FAIL: xsprof ab exited %s with no decision\n' "$status" >&2
        [ -f "$OUT/report.md" ] && cat "$OUT/report.md" >&2 || true
        exit 1
        ;;
esac
say "decision produced (exit $status)"
say "report: $OUT/report.md"
say "compare: $OUT/lab/compare.json"
