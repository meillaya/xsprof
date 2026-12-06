#!/bin/sh
# CI entry for the KVM gates. Unlike the individual host gates, a missing
# prerequisite is a failure here: a CI run that silently skips is worse than no
# run at all.
#
# Environment:
#   XSPROF_SCX_IMAGE       required: a glibc image/rootfs the scheduler runs in
#   XSPROF_SMOLVM          smolvm 1.38.x (or on PATH)
#   XSPROF_SCX_SCHEDULER   scheduler artifact (default lab/scx/build/scx_bpfland)
#   XSPROF_KVM_FULL=1      also build baseline+candidate kernels and run lab-smoke
#   XSPROF_KVM_BUILD=0     never build artifacts; fail when one is missing
#
# Exit: 0 all gates passed, 1 a gate failed, 2 a runner prerequisite is missing.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
BIN=${XSPROF_BIN:-"$ROOT/zig-out/bin/xsprof"}
SCHEDULER=${XSPROF_SCX_SCHEDULER:-"$ROOT/lab/scx/build/scx_bpfland"}
FULL=${XSPROF_KVM_FULL:-0}
BUILD=${XSPROF_KVM_BUILD:-1}

say() { printf 'kvm_ci: %s\n' "$*"; }
fail() {
    printf 'kvm_ci: FAIL: %s\n' "$*" >&2
    exit 1
}
missing() {
    printf 'kvm_ci: MISSING: %s\n' "$*" >&2
    exit 2
}

[ -e /dev/kvm ] || missing "/dev/kvm is not available; this runner cannot run the KVM gates"
if [ -z "${XSPROF_SMOLVM:-}" ] && ! command -v smolvm >/dev/null 2>&1; then
    missing "smolvm 1.38.x not found (set XSPROF_SMOLVM or PATH)"
fi
[ -n "${XSPROF_SCX_IMAGE:-}" ] || missing "XSPROF_SCX_IMAGE is not set (a glibc image/rootfs that can run the scheduler)"
[ -e "$XSPROF_SCX_IMAGE" ] || missing "XSPROF_SCX_IMAGE does not exist: $XSPROF_SCX_IMAGE"
[ -x "$BIN" ] || fail "missing $BIN; run ./tools/zig build first"
[ -x "$ROOT/zig-out/bin/xsprof-guest" ] || fail "missing zig-out/bin/xsprof-guest"
[ -x "$ROOT/zig-out/bin/xsprof-workload" ] || fail "missing zig-out/bin/xsprof-workload"

SX_KERNEL="$ROOT/lab/kernel/build/sched-ext/libkrunfw/libkrunfw.so.5.5.0"
if [ ! -f "$SX_KERNEL" ]; then
    [ "$BUILD" = "1" ] || missing "sched-ext kernel library: $SX_KERNEL"
    say "building the sched-ext kernel (about 12 minutes on first run)"
    sh "$ROOT/lab/kernel/build.sh" --variant sched-ext || fail "sched-ext kernel build failed"
fi

variant=$(basename "$SCHEDULER")
case "$variant" in
    scx_bpfland | scx_lavd | scx_flash | scx_p2dq | scx_tickless | xsprof_fifo) ;;
    *) missing "unknown scheduler variant '$variant' (known: scx_bpfland, scx_lavd, scx_flash, scx_p2dq, scx_tickless, xsprof_fifo)" ;;
esac
if [ ! -f "$SCHEDULER" ]; then
    [ "$BUILD" = "1" ] || missing "scheduler artifact: $SCHEDULER"
    say "building $variant"
    sh "$ROOT/lab/scx/build.sh" --variant "$variant" || fail "$variant build failed"
fi

FIFO="$ROOT/lab/scx/build/xsprof_fifo"
if [ ! -f "$FIFO" ]; then
    [ "$BUILD" = "1" ] || missing "reference scheduler: $FIFO"
    say "building xsprof_fifo"
    sh "$ROOT/lab/scx/build.sh" --variant xsprof_fifo || fail "xsprof_fifo build failed"
fi

if [ "$FULL" = "1" ]; then
    for variant in baseline candidate; do
        case "$variant" in
            baseline) LIB="$ROOT/lab/kernel/build/libkrunfw/libkrunfw.so.5.5.0" ;;
            candidate) LIB="$ROOT/lab/kernel/build/candidate/libkrunfw/libkrunfw.so.5.5.0" ;;
        esac
        if [ ! -f "$LIB" ]; then
            [ "$BUILD" = "1" ] || missing "$variant kernel library: $LIB"
            say "building the $variant kernel"
            sh "$ROOT/lab/kernel/build.sh" --variant "$variant" || fail "$variant kernel build failed"
        fi
    done
fi

run_gate() {
    name=$1
    shift
    say "running $name"
    if "$@"; then
        say "$name: PASS"
    else
        fail "$name failed"
    fi
}

run_gate "sched-ext-smoke ($variant)" env \
    XSPROF_SCX_KERNEL_LIB="$SX_KERNEL" \
    XSPROF_SCX_SCHEDULER="$SCHEDULER" \
    sh "$ROOT/qa/sched_ext_smoke.sh"
# The bisect demo is a measurement gate: on a shared host a boot or an A/B run
# can fail for environmental reasons. One retry is allowed; a second failure is
# still a failure.
say "running bisect-demo"
if sh "$ROOT/qa/bisect_demo.sh"; then
    say "bisect-demo: PASS"
else
    say "bisect-demo failed; retrying once"
    run_gate "bisect-demo (retry)" sh "$ROOT/qa/bisect_demo.sh"
fi
if [ "$FULL" = "1" ]; then
    run_gate "lab-smoke" sh "$ROOT/qa/lab_smoke.sh"
fi
say "all KVM gates passed"
