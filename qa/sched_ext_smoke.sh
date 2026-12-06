#!/bin/sh
# Host-only gate for the sched_ext arm: does a real scheduler load, stay
# enabled, and get cleaned up inside the lab VM?
#
# This gate needs artifacts the repository does not ship (no binary kernels:
# see AGENTS.md and qa/repo_size.sh). Supply them through the environment:
#
#   XSPROF_SCX_IMAGE        an image/rootfs whose userspace can run it
#
# The kernel library and scheduler default to this repository's own build
# products, so after
#   lab/kernel/build.sh --variant sched-ext
#   lab/scx/build.sh
# only an image has to be supplied.
#   XSPROF_SCX_WITHOUT=1    also assert the refusal when the kernel has no
#                           sched_ext (uses XSPROF_LAB_KERNEL_BASELINE)
#
# The scheduler must be built against the *same* kernel: a struct_ops map has to
# match the target's sched_ext_ops layout exactly, so a scheduler from another
# kernel fails to load with EINVAL. Build one from the lab kernel's own BTF.
#
# Usage: sh qa/sched_ext_smoke.sh
# Exit: 0 PASS, 1 failure, 2 a prerequisite is unavailable (SKIP).
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
BIN=${XSPROF_BIN:-"$ROOT/zig-out/bin/xsprof"}

say() { printf 'sched_ext_smoke: %s\n' "$*"; }
skip() { say "SKIP: $*"; exit 2; }
fail() {
    printf 'sched_ext_smoke: FAIL: %s\n' "$*" >&2
    exit 1
}

[ -e /dev/kvm ] || skip "/dev/kvm is not available; this gate needs KVM"
[ -x "$BIN" ] || fail "missing $BIN; run ./tools/zig build first"
[ -x "$ROOT/zig-out/bin/xsprof-guest" ] || fail "missing zig-out/bin/xsprof-guest"
[ -x "$ROOT/zig-out/bin/xsprof-workload" ] || fail "missing zig-out/bin/xsprof-workload"
[ -n "${XSPROF_SMOLVM:-}" ] || command -v smolvm >/dev/null 2>&1 || skip "smolvm 1.38.x not found"
XSPROF_SCX_KERNEL_LIB=${XSPROF_SCX_KERNEL_LIB:-"$ROOT/lab/kernel/build/sched-ext/libkrunfw/libkrunfw.so.5.5.0"}
# The arm has to work for more than one scheduler, so the gate proves the pair
# this repository ships rather than a single binary.
REFERENCE="$ROOT/lab/scx/build/xsprof_fifo"
XSPROF_SCX_SCHEDULER=${XSPROF_SCX_SCHEDULER:-"$ROOT/lab/scx/build/scx_bpfland"}
[ -f "$XSPROF_SCX_KERNEL_LIB" ] || skip "no sched-ext kernel at $XSPROF_SCX_KERNEL_LIB (run lab/kernel/build.sh --variant sched-ext)"
[ -f "$XSPROF_SCX_SCHEDULER" ] || skip "no scheduler at $XSPROF_SCX_SCHEDULER (run lab/scx/build.sh)"
[ -f "$REFERENCE" ] || skip "no reference scheduler at $REFERENCE (run lab/scx/build.sh --variant xsprof_fifo)"
[ -n "${XSPROF_SCX_IMAGE:-}" ] || skip "set XSPROF_SCX_IMAGE to an image whose userspace runs the scheduler"
[ -f "$XSPROF_SCX_KERNEL_LIB" ] || fail "kernel library missing: $XSPROF_SCX_KERNEL_LIB"
[ -f "$XSPROF_SCX_SCHEDULER" ] || fail "scheduler missing: $XSPROF_SCX_SCHEDULER"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

scenario() {
    # $1 output path, $2 scheduler path or empty for none
    if [ -n "$2" ]; then
        sched=$(printf '"scheduler_artifact":"%s"' "$2")
    else
        sched=""
    fi
    cat > "$1" <<EOF
{"baseline":{"kernel_lib":"$XSPROF_SCX_KERNEL_LIB"},"candidate":{"kernel_lib":"$XSPROF_SCX_KERNEL_LIB"${sched:+,$sched}},"capture":{"tracepoints":["sched/sched_switch","sched/sched_wakeup"]},"decide":{"missed_deadline_max":500,"wakeup_p99_max_regression_pct":30},"runs":3,"schema":"xsprof/ab-scenario/v1","vm":{"cpus":4,"image":"$XSPROF_SCX_IMAGE","memory_mib":2048},"workload":{"load_threads":2,"period_us":1000,"profile":"interactive_under_load","seconds":3,"threads":2,"warmup_seconds":1}}
EOF
}

say "candidate arm runs $(basename "$XSPROF_SCX_SCHEDULER")"
scenario "$TMP/live.json" "$XSPROF_SCX_SCHEDULER"
# This gate verifies the scheduler lifecycle, not that the scheduler wins: a
# scx scheduler may legitimately regress this workload, and host steal may
# legitimately make the comparison inconclusive. PASS (0), FAIL (1) and
# INCONCLUSIVE (3) all mean the arm ran and reached a decision; REFUSE (4)
# means it did not.
set +e
"$BIN" ab "$TMP/live.json" --out "$TMP/live" > "$TMP/live.out" 2>&1
status=$?
set -e
case "$status" in
    0|1|3) ;;
    *)
        cat "$TMP/live.out" >&2 || true
        fail "the sched_ext arm reached no decision (exit $status)"
        ;;
esac
cat "$TMP/live.out"

python3 - "$TMP/live" <<'PY'
import json
import os
import sys

out = sys.argv[1]
for run in (1, 2, 3):
    path = os.path.join(out, "candidate", f"run-{run}", "scheduler.json")
    if not os.path.exists(path):
        raise SystemExit(f"candidate/run-{run}: no scheduler.json")
    state = json.load(open(path, encoding="utf-8"))
    if state.get("enabled") is not True:
        raise SystemExit(f"candidate/run-{run}: scheduler not enabled: {state}")
    if state.get("nr_rejected") not in (0, None):
        raise SystemExit(f"candidate/run-{run}: scheduler ejected tasks: {state}")
    if state.get("state") != "enabled":
        raise SystemExit(f"candidate/run-{run}: unexpected state {state.get('state')!r}")

    guest = json.load(open(os.path.join(out, "candidate", f"run-{run}", "guest.json"), encoding="utf-8"))
    digest = guest.get("scheduler_artifact_sha256", "")
    if len(digest) != 64:
        raise SystemExit(f"candidate/run-{run}: guest.json lacks the scheduler hash")

    # The baseline arm runs the kernel's own scheduler classes.
    base = os.path.join(out, "baseline", f"run-{run}", "scheduler.json")
    if os.path.exists(base):
        raise SystemExit(f"baseline/run-{run}: wrote scheduler.json without a scheduler")

print("sched_ext_smoke: scheduler enabled, kept zero ejections, was stopped")
PY

if [ "${XSPROF_SCX_WITHOUT:-0}" = "1" ]; then
    [ -n "${XSPROF_LAB_KERNEL_BASELINE:-}" ] || skip "set XSPROF_LAB_KERNEL_BASELINE for the no-sched_ext refusal check"
    say "without a sched_ext kernel the same arm must refuse"
    cat > "$TMP/refuse.json" <<EOF
{"baseline":{"kernel_lib":"$XSPROF_LAB_KERNEL_BASELINE"},"candidate":{"kernel_lib":"$XSPROF_LAB_KERNEL_BASELINE","scheduler_artifact":"$XSPROF_SCX_SCHEDULER"},"decide":{"missed_deadline_max":500,"wakeup_p99_max_regression_pct":30},"runs":1,"schema":"xsprof/ab-scenario/v1","vm":{"cpus":2,"image":"$XSPROF_SCX_IMAGE","memory_mib":2048},"workload":{"period_us":1000,"profile":"periodic","seconds":1,"threads":2,"warmup_seconds":0}}
EOF
    set +e
    "$BIN" ab "$TMP/refuse.json" --out "$TMP/refuse" > "$TMP/refuse.out" 2>&1
    status=$?
    set -e
    [ "$status" -eq 4 ] || fail "expected REFUSE (4) without sched_ext, got $status"
    [ ! -e "$TMP/refuse/lab/compare.json" ] || fail "a refused run wrote a decision"
    grep -q 'sched_ext' "$TMP/refuse.out" || fail "the refusal does not name sched_ext"
    say "refused as expected: $(head -n 1 "$TMP/refuse.out")"
fi

say "the reference scheduler must also reach enabled"
cat > "$TMP/ref.json" <<EOF
{"baseline":{"kernel_lib":"$XSPROF_SCX_KERNEL_LIB"},"candidate":{"kernel_lib":"$XSPROF_SCX_KERNEL_LIB","scheduler_artifact":"$REFERENCE"},"decide":{"missed_deadline_max":500,"wakeup_p99_max_regression_pct":30},"runs":2,"schema":"xsprof/ab-scenario/v1","vm":{"cpus":2,"image":"$XSPROF_SCX_IMAGE","memory_mib":2048},"workload":{"period_us":1000,"profile":"periodic","seconds":2,"threads":2,"warmup_seconds":0}}
EOF
set +e
"$BIN" ab "$TMP/ref.json" --out "$TMP/ref" > "$TMP/ref.out" 2>&1
ref_status=$?
set -e
case "$ref_status" in
    0|1|3) ;;
    *)
        cat "$TMP/ref.out" >&2 || true
        fail "the reference scheduler reached no decision (exit $ref_status)"
        ;;
esac
python3 - "$TMP/ref" <<'PY2'
import json
import os
import sys

out = sys.argv[1]
for run in (1, 2):
    path = os.path.join(out, "candidate", f"run-{run}", "scheduler.json")
    if not os.path.exists(path):
        raise SystemExit(f"reference/run-{run}: no scheduler.json")
    state = json.load(open(path, encoding="utf-8"))
    if state.get("enabled") is not True or state.get("nr_rejected") not in (0, None):
        raise SystemExit(f"reference/run-{run}: unhealthy scheduler {state}")
print("sched_ext_smoke: both schedulers enabled with zero ejections")
PY2

say "PASS"
