#!/bin/sh
# Host-only gate: does `xsprof bisect` actually pinpoint a known regression?
#
# Builds a small repository of scheduler commits where one commit is a known
# regression, pins a reference build from the good commit as the baseline arm,
# then lets bisect search the range. It must name that commit, not just produce
# a plausible-looking report.
#
# Needs /dev/kvm, smolvm, the sched-ext kernel (lab/kernel/build.sh --variant
# sched-ext), a guest image in XSPROF_SCX_IMAGE, and clang/libbpf.
#
# Usage: sh qa/bisect_demo.sh
# Exit: 0 located the regression, 1 wrong commit or unusable evidence, 2 SKIP.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
BIN=${XSPROF_BIN:-"$ROOT/zig-out/bin/xsprof"}
KERNEL="$ROOT/lab/kernel/build/sched-ext/libkrunfw/libkrunfw.so.5.5.0"

say() { printf 'bisect_demo: %s\n' "$*"; }
skip() { say "SKIP: $*"; exit 2; }
fail() {
    printf 'bisect_demo: FAIL: %s\n' "$*" >&2
    exit 1
}

[ -e /dev/kvm ] || skip "/dev/kvm is not available"
[ -x "$BIN" ] || fail "missing $BIN; run ./tools/zig build first"
[ -f "$KERNEL" ] || skip "no sched-ext kernel (run lab/kernel/build.sh --variant sched-ext)"
[ -n "${XSPROF_SCX_IMAGE:-}" ] || skip "set XSPROF_SCX_IMAGE to a guest image"
[ -n "${XSPROF_SMOLVM:-}" ] || command -v smolvm >/dev/null 2>&1 || skip "smolvm not found"
command -v clang >/dev/null 2>&1 || skip "clang is required to build the demo scheduler"

WORK="$ROOT/lab/scx/build/bisect-demo"
REF="$ROOT/lab/scx/build/bisect-demo-ref"
rm -rf "$WORK" "$REF"
mkdir -p "$WORK"
cp "$ROOT/lab/scx/fifo/fifo.bpf.c" "$ROOT/lab/scx/fifo/loader.c" "$WORK/"
cat > "$WORK/build.sh" <<'EOS'
#!/bin/sh
set -eu
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
# Only vmlinux.h comes from the lab kernel's BTF snapshot; the libbpf headers
# are the host's, so the gate works from the CI cache without a kernel tree.
clang -target bpf -D__TARGET_ARCH_x86 -O2 -g -Wall \
  -I "$LAB/lab/scx/build/cache/vmlinux/arch/x86" -I /usr/include \
  -c fifo.bpf.c -o "$W/fifo.bpf.o"
(cd "$W" && xxd -i fifo.bpf.o > fifo_obj.h)
mkdir -p out
cc -O2 -Wall -I "$W" -o out/scheduler loader.c -lbpf -lelf -lz
EOS
chmod +x "$WORK/build.sh"

# History: a good 1ms slice, filler commits, one 500ms slice that starves the
# 1ms deadline threads, then filler commits.
cd "$WORK"
export GIT_EDITOR=true
git init -q .
git config user.email demo@xsprof
git config user.name demo
git config tag.gpgSign false
sed -i 's/(20ULL \* 1000000ULL)/(1ULL * 1000000ULL)/' fifo.bpf.c
git add -A && git commit -qm "fifo: 1ms slice"
GOOD=$(git rev-parse HEAD)
for i in 2 3 4; do
    printf '\n/* note %s */\n' "$i" >> fifo.bpf.c
    git add -A && git commit -qm "docs: note $i"
done
sed -i 's/(1ULL \* 1000000ULL)/(500ULL \* 1000000ULL)/' fifo.bpf.c
git add -A && git commit -qm "fifo: 500ms slice (regression)"
REGRESSION=$(git rev-parse HEAD)
for i in 6 7 8; do
    printf '\n/* note %s */\n' "$i" >> fifo.bpf.c
    git add -A && git commit -qm "docs: note $i"
done
BAD=$(git rev-parse HEAD)

# A pinned build of the good commit is the baseline arm, so an unchanged
# candidate matches it and any behavioural change shows up as a delta.
git checkout -q "$GOOD"
LAB="$ROOT" sh build.sh
mkdir -p "$REF"
cp out/scheduler "$REF/scheduler"
git checkout -q "$BAD"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
cat > "$TMP/scenario.json" <<EOF
{"baseline":{"kernel_lib":"$KERNEL","scheduler_artifact":"$REF/scheduler"},"candidate":{"kernel_lib":"$KERNEL"},"capture":{"tracepoints":["sched/sched_switch"]},"decide":{"missed_deadline_max":1000000000,"wakeup_p99_max_regression_pct":200},"runs":2,"schema":"xsprof/ab-scenario/v1","steal_policy":{"max_pair_delta_jiffies":400,"min_clean_pairs":1},"vm":{"cpus":2,"image":"$XSPROF_SCX_IMAGE","memory_mib":1024},"workload":{"load_threads":2,"period_us":1000,"profile":"periodic","seconds":2,"threads":2,"warmup_seconds":0}}
EOF

GOOD_SHORT=$(printf '%s' "$GOOD" | cut -c1-7)
BAD_SHORT=$(printf '%s' "$BAD" | cut -c1-7)
REGRESSION_SHORT=$(printf '%s' "$REGRESSION" | cut -c1-7)
# ab resolves its guest binaries against the cwd, and bisect runs from here.
XSPROF_GUEST_BIN=${XSPROF_GUEST_BIN:-"$ROOT/zig-out/bin/xsprof-guest"}
XSPROF_WORKLOAD_BIN=${XSPROF_WORKLOAD_BIN:-"$ROOT/zig-out/bin/xsprof-workload"}
export XSPROF_GUEST_BIN XSPROF_WORKLOAD_BIN

say "bisecting $GOOD_SHORT..$BAD_SHORT (regression $REGRESSION_SHORT)"
LAB="$ROOT" "$BIN" bisect --scenario "$TMP/scenario.json" --out "$TMP/bis" \
    --repo "$WORK" --good "$GOOD" --bad "$BAD" \
    --build "sh build.sh" --artifact out/scheduler --runs 2 > "$TMP/out.txt" 2>&1 || {
    cat "$TMP/out.txt" >&2
    fail "bisect did not complete (see report above)"
}
cat "$TMP/out.txt"

python3 - "$TMP/bis/bisect.json" "$REGRESSION" <<'PY'
import json
import sys

path, expected = sys.argv[1], sys.argv[2]
report = json.load(open(path, encoding="utf-8"))
found = report.get("first_bad")
if found != expected:
    raise SystemExit(f"bisect named {found}, expected the regression {expected}")
verdicts = [probe["verdict"] for probe in report.get("probes", [])]
if "good" not in verdicts or "bad" not in verdicts:
    raise SystemExit(f"the search never saw both outcomes: {verdicts}")
if not report.get("probes"):
    raise SystemExit("no probes were recorded")
print(f"bisect_demo: located {found[:7]} in {len(report['probes'])} probes {verdicts}")
PY

say "PASS"
