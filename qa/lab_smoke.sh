#!/bin/sh
# Host-only gate for the two-arm A/B product.
#
# Runs the committed smoke scenario baseline against the candidate kernel built
# by lab/kernel/ (lab/kernel/build/candidate/libkrunfw/libkrunfw.so.5.5.0) and asserts a
# PASS decision plus the complete evidence tree. This needs /dev/kvm, smolvm
# 1.38.x, both kernel builds, and the static guest/workload binaries. CI cannot
# run it; it is deliberately outside check/check-ci.
#
# Usage: sh qa/lab_smoke.sh [SCENARIO]
# Prereqs:
#   lab/kernel/build.sh                 # baseline + candidate libkrunfw
#   ./tools/zig build                   # host CLI + guest + workload
# Exit: 0 PASS, 1 run/evidence failure or missing prerequisite, 2 no KVM.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
BIN=${XSPROF_BIN:-"$ROOT/zig-out/bin/xsprof"}
SCENARIO=${1:-"$ROOT/fixtures/ab/smoke.scenario.json"}
BASELINE_KERNEL="$ROOT/lab/kernel/build/libkrunfw/libkrunfw.so.5.5.0"
CANDIDATE_KERNEL="$ROOT/lab/kernel/build/candidate/libkrunfw/libkrunfw.so.5.5.0"

say() { printf 'lab_smoke: %s\n' "$*"; }
fail() {
    printf 'lab_smoke: FAIL: %s\n' "$*" >&2
    exit 1
}

if [ ! -e /dev/kvm ]; then
    say "SKIP: /dev/kvm is not available; this gate needs KVM"
    exit 2
fi
[ -x "$BIN" ] || fail "missing $BIN; run ./tools/zig build first"
[ -x "$ROOT/zig-out/bin/xsprof-guest" ] || fail "missing zig-out/bin/xsprof-guest"
[ -x "$ROOT/zig-out/bin/xsprof-workload" ] || fail "missing zig-out/bin/xsprof-workload"
[ -f "$SCENARIO" ] || fail "scenario not found: $SCENARIO"
[ -f "$BASELINE_KERNEL" ] || fail "baseline kernel missing: $BASELINE_KERNEL"
[ -f "$CANDIDATE_KERNEL" ] || fail "candidate kernel missing: $CANDIDATE_KERNEL"
if [ -z "${XSPROF_SMOLVM:-}" ] && ! command -v smolvm >/dev/null 2>&1; then
    fail "smolvm 1.38.x not found (set XSPROF_SMOLVM or PATH)"
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
OUT=$TMP/out

say "running $SCENARIO"
set +e
"$BIN" ab "$SCENARIO" --out "$OUT" > "$TMP/stdout" 2> "$TMP/stderr"
status=$?
set -e
if [ "$status" -ne 0 ]; then
    cat "$TMP/stdout" >&2 || true
    cat "$TMP/stderr" >&2 || true
    if [ -f "$OUT/report.md" ]; then cat "$OUT/report.md" >&2; fi
    fail "xsprof ab exited $status (expected PASS/0)"
fi
cat "$TMP/stdout"

for run_index in 1 2 3 4 5; do
    for arm in baseline candidate; do
        for file in workload.json guest.json; do
            [ -s "$OUT/$arm/run-$run_index/$file" ] || fail "missing or empty $arm/run-$run_index/$file"
        done
    done
done
for file in lab/scenario.json lab/evidence.jsonl lab/compare.json report.md; do
    [ -s "$OUT/$file" ] || fail "missing or empty $file"
done

python3 - "$OUT" <<'PY'
import json
import os
import sys

out = sys.argv[1]
rows = []
with open(os.path.join(out, "lab/evidence.jsonl"), encoding="utf-8") as handle:
    for line in handle:
        if line.strip():
            rows.append(json.loads(line))
if len(rows) != 10:
    raise SystemExit(f"expected 10 evidence rows, got {len(rows)}")
expected = [(arm, run) for run in range(1, 6) for arm in ("baseline", "candidate")]
for index, (row, (arm, run_index)) in enumerate(zip(rows, expected)):
    if row.get("arm") != arm or row.get("run") != run_index:
        raise SystemExit(f"row {index} is {row.get('arm')}/{row.get('run')}, expected {arm}/{run_index}")
    if not row.get("kernel_sha256") or not row.get("workload_sha256"):
        raise SystemExit(f"row {index} lacks a kernel/workload hash")
    if row.get("samples", 0) == 0:
        raise SystemExit(f"row {index} has no samples")
    if not (row["p50_us"] <= row["p99_us"] <= row["p999_us"] <= row["max_us"]):
        raise SystemExit(f"row {index} has unordered percentiles")

kernels = {"baseline": set(), "candidate": set()}
for row in rows:
    kernels[row["arm"]].add(row["kernel"])
if len(kernels["baseline"]) != 1 or len(kernels["candidate"]) != 1:
    raise SystemExit(f"a kernel changed between runs of one arm: {kernels}")
baseline_sha = {row["kernel_sha256"] for row in rows if row["arm"] == "baseline"}
candidate_sha = {row["kernel_sha256"] for row in rows if row["arm"] == "candidate"}
if len(baseline_sha) != 1 or len(candidate_sha) != 1:
    raise SystemExit("an arm used more than one kernel library hash")
if baseline_sha == candidate_sha:
    raise SystemExit("baseline and candidate used the same kernel library")

for run_index in (1, 2, 3, 4, 5):
    for arm in ("baseline", "candidate"):
        base = os.path.join(out, arm, f"run-{run_index}")
        with open(os.path.join(base, "workload.json"), encoding="utf-8") as handle:
            workload = json.load(handle)
        if workload.get("schema") != "xsprof/workload/v2":
            raise SystemExit(f"{arm}/run-{run_index}: wrong workload schema")
        if workload.get("host_mutation") is not False:
            raise SystemExit(f"{arm}/run-{run_index}: host_mutation is not false")
        config = workload.get("config", {})
        if config.get("seconds") != 5 or config.get("period_us") != 1000 or config.get("threads") != 4:
            raise SystemExit(f"{arm}/run-{run_index}: workload config does not match the scenario")
        outliers = workload.get("outliers", [])
        if len(outliers) > 256:
            raise SystemExit(f"{arm}/run-{run_index}: {len(outliers)} outliers exceeds the 256 cap")
        previous = None
        for sample in outliers:
            if sample["late_us"] > workload["aggregate"]["max_us"]:
                raise SystemExit(f"{arm}/run-{run_index}: an outlier exceeds the reported max")
            if previous is not None and sample["deadline_ns"] < previous:
                raise SystemExit(f"{arm}/run-{run_index}: outliers are not deadline-ordered")
            previous = sample["deadline_ns"]
        steal = workload.get("steal", {})
        if "delta_jiffies" not in steal:
            raise SystemExit(f"{arm}/run-{run_index}: workload.json lacks a steal delta")
        with open(os.path.join(base, "guest.json"), encoding="utf-8") as handle:
            guest = json.load(handle)
        if guest.get("arm") != arm or guest.get("run") != run_index:
            raise SystemExit(f"{arm}/run-{run_index}: guest.json identity mismatch")
        if not guest.get("kernel") or not guest.get("kernel_sha256"):
            raise SystemExit(f"{arm}/run-{run_index}: guest.json lacks kernel identity")
        mutations = guest.get("mutations", [])
        if arm == "baseline" and len(mutations) != 1:
            raise SystemExit("baseline guest.json must carry the one baseline mutation")
        if arm == "candidate" and len(mutations) != 2:
            raise SystemExit("candidate guest.json must carry the two candidate mutations")
        if any(mutation.get("restored") is not True for mutation in mutations):
            raise SystemExit(f"{arm}/run-{run_index}: a mutation was not restored")

with open(os.path.join(out, "lab/compare.json"), encoding="utf-8") as handle:
    compare = json.load(handle)
if compare.get("schema") != "xsprof/ab-compare/v1":
    raise SystemExit("compare.json has the wrong schema")
if compare.get("decision") != "PASS":
    raise SystemExit(f"decision is {compare.get('decision')}, expected PASS")
for key in ("baseline", "candidate", "deltas", "noise", "steal", "thresholds", "reasons"):
    if key not in compare:
        raise SystemExit(f"compare.json lacks {key}")
steal = compare["steal"]
if steal.get("gated") is not False and steal.get("clean_pairs", 0) < steal.get("min_clean_pairs", 1):
    raise SystemExit("compare.json reports too few clean pairs but still decided")
print(f"lab_smoke: PASS (p99 {compare['candidate']['p99_us']} us candidate, noise {compare['noise']['wakeup_p99_pct']}%)")
PY

say "PASS: $OUT"
