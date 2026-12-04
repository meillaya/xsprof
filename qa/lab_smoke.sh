#!/bin/sh
# Host-only smoke for lab mode: the M0 mutation/recorder lane, the M1a guest
# bpftrace lane, and the M1b branch A/B lane.
#
# This gate boots real smolvm microVMs with the pinned lab kernel. It needs
# /dev/kvm, smolvm 1.38.x, the built lab kernel library, the static guest
# agent, and (for the bpf fixture) network access inside the VM so Alpine can
# install bpftrace. CI cannot run it: there is no KVM in the CI sandbox and no
# smolvm. It is deliberately not wired into `check` or `check-ci`; the offline
# lab coverage lives in `zig build test` (scenario, probe refusal, argv,
# script generation, evidence bytes, refusal mapping).
#
# Usage: sh qa/lab_smoke.sh [SCENARIO...]
# Default: fixtures/lab/sched-tunable.scenario.json (mutation + recorder),
# fixtures/lab/bpf-sched.scenario.json (two bpftrace programs beside the
# recorder), and fixtures/lab/btf-core.scenario.json (a CO-RE kprobe, which
# only attaches when the kernel has BTF). Positional scenarios replace those
# `lab run` cases; the A/B case on fixtures/lab/ab-sched.scenario.json always
# runs.
# Prereqs:
#   lab/kernel/build.sh                         # builds the lab libkrunfw
#   ./tools/zig build                           # host binary + guest agent
# Exit: 0 PASS, 1 evidence/run failure, 2 precondition/SKIP (no KVM).
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
BIN=${XSPROF_BIN:-"$ROOT/zig-out/bin/xsprof"}
SCENARIOS=${*:-"$ROOT/fixtures/lab/sched-tunable.scenario.json $ROOT/fixtures/lab/bpf-sched.scenario.json $ROOT/fixtures/lab/btf-core.scenario.json"}

say() { printf 'lab_smoke: %s\n' "$*"; }
fail() {
    printf 'lab_smoke: FAIL: %s\n' "$*" >&2
    exit 1
}

if [ ! -e /dev/kvm ]; then
    say "SKIP: /dev/kvm is not available; CI cannot run this gate"
    exit 2
fi
if [ ! -x "$BIN" ]; then
    say "SKIP: $BIN is missing; run ./tools/zig build first"
    exit 2
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

for SCENARIO in $SCENARIOS; do
    [ -f "$SCENARIO" ] || fail "scenario not found: $SCENARIO"
    NAME=$(basename "$SCENARIO" .scenario.json)
    OUT=$TMP/run-$NAME

    say "running $SCENARIO"
    "$BIN" lab run "$SCENARIO" --out "$OUT" || fail "lab run exited non-zero"

    for f in window.ndjson lab/scenario.json lab/guest.json lab/mutations.jsonl; do
        [ -s "$OUT/$f" ] || fail "missing or empty evidence file: $f"
    done

    python3 - "$OUT" <<'PY'
import json
import os
import sys

out = sys.argv[1]
for name in ("lab/scenario.json", "lab/guest.json"):
    with open(os.path.join(out, name), encoding="utf-8") as handle:
        json.load(handle)
mutations = 0
with open(os.path.join(out, "lab/mutations.jsonl"), encoding="utf-8") as handle:
    for line in handle:
        if line.strip():
            row = json.loads(line)
            for key in ("id", "kind", "key", "before", "after", "result", "restored"):
                if key not in row:
                    raise SystemExit(f"mutations.jsonl row missing {key}")
            mutations += 1
events = 0
with open(os.path.join(out, "window.ndjson"), encoding="utf-8") as handle:
    for line in handle:
        if line.strip():
            json.loads(line)
            events += 1
if mutations == 0:
    raise SystemExit("mutations.jsonl has no rows")
if events == 0:
    raise SystemExit("window.ndjson has no events")
print(f"lab_smoke: parsed {events} events and {mutations} mutations")
PY

    if grep -q '"bpf"' "$SCENARIO"; then
        [ -s "$OUT/lab/bpf.jsonl" ] || fail "missing or empty evidence file: lab/bpf.jsonl"
        python3 - "$OUT" "$NAME" <<'PY'
import hashlib
import json
import os
import sys

out = sys.argv[1]
scenario = sys.argv[2]
rows = []
with open(os.path.join(out, "lab/bpf.jsonl"), encoding="utf-8") as handle:
    for line in handle:
        if line.strip():
            rows.append(json.loads(line))
if not rows:
    raise SystemExit("lab/bpf.jsonl has no rows")
ids = [row["id"] for row in rows]
if ids != sorted(ids):
    raise SystemExit(f"lab/bpf.jsonl is not ordered by id: {ids}")
for row in rows:
    for key in ("attached", "error", "error_bytes", "exit", "id", "output", "output_bytes", "sha256"):
        if key not in row:
            raise SystemExit(f"lab/bpf.jsonl row missing {key}")
    if row["attached"] is not True:
        raise SystemExit(f"bpftrace program {row['id']} did not attach")
    base = os.path.join(out, "lab", "bpf", row["id"])
    for suffix in (".bt", ".txt", ".err"):
        if not os.path.isfile(base + suffix):
            raise SystemExit(f"missing bpftrace file: {row['id']}{suffix}")
    with open(base + ".bt", "rb") as handle:
        program = handle.read()
    if not program:
        raise SystemExit(f"empty bpftrace program: {row['id']}.bt")
    if hashlib.sha256(program).hexdigest() != row["sha256"]:
        raise SystemExit(f"sha256 mismatch for {row['id']}.bt")
    if os.path.getsize(base + ".txt") != row["output_bytes"]:
        raise SystemExit(f"output_bytes mismatch for {row['id']}.txt")
    if os.path.getsize(base + ".err") != row["error_bytes"]:
        raise SystemExit(f"error_bytes mismatch for {row['id']}.err")
    if scenario == "btf-core" and os.path.getsize(base + ".txt") == 0:
        raise SystemExit(f"bpftrace program {row['id']} produced no map output")
print(f"lab_smoke: parsed {len(rows)} bpftrace rows ({', '.join(ids)})")
PY
    else
        [ ! -e "$OUT/lab/bpf.jsonl" ] || fail "unexpected lab/bpf.jsonl for a scenario without bpf"
    fi

    say "PASS: $SCENARIO -> $OUT"
done

# --- Branch A/B ---------------------------------------------------------
AB_SCENARIO=$ROOT/fixtures/lab/ab-sched.scenario.json
AB_OUT=$TMP/run-ab
[ -f "$AB_SCENARIO" ] || fail "scenario not found: $AB_SCENARIO"

say "running A/B $AB_SCENARIO"
"$BIN" lab ab "$AB_SCENARIO" --out "$AB_OUT" || fail "lab ab exited non-zero"

for f in baseline.ndjson branch.ndjson lab/scenario.json lab/mutations.jsonl \
    lab/branches.jsonl lab/compare.json \
    baseline/window.ndjson baseline/summary.json baseline/report.html baseline/trace.json \
    branch/window.ndjson branch/summary.json branch/report.html branch/trace.json; do
    [ -s "$AB_OUT/$f" ] || fail "missing or empty A/B evidence file: $f"
done

python3 - "$AB_OUT" <<'PY'
import hashlib
import json
import os
import sys

out = sys.argv[1]


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def read_events(path):
    count = 0
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            if line.strip():
                json.loads(line)
                count += 1
    return count


baseline_events = read_events(os.path.join(out, "baseline.ndjson"))
branch_events = read_events(os.path.join(out, "branch.ndjson"))
if baseline_events == 0 or branch_events == 0:
    raise SystemExit("a window has no events")

rows = []
with open(os.path.join(out, "lab/branches.jsonl"), encoding="utf-8") as handle:
    for line in handle:
        if line.strip():
            rows.append(json.loads(line))
if [row.get("role") for row in rows] != ["baseline", "branch"]:
    raise SystemExit(f"branches.jsonl roles are wrong: {[row.get('role') for row in rows]}")
for row in rows:
    for key in ("role", "vm", "kernel", "events", "window_bytes", "window_sha256", "mutations"):
        if key not in row:
            raise SystemExit(f"branches.jsonl row missing {key}")
if rows[0]["mutations"] != []:
    raise SystemExit("baseline row names mutations")
if not rows[1]["mutations"]:
    raise SystemExit("branch row has no mutation ids")
if rows[0]["kernel"] != rows[1]["kernel"]:
    raise SystemExit("A/B kernels differ")
for row in rows:
    window = os.path.join(out, "baseline.ndjson" if row["role"] == "baseline" else "branch.ndjson")
    if sha256_file(window) != row["window_sha256"]:
        raise SystemExit(f"window hash mismatch for {row['role']}")
    if os.path.getsize(window) != row["window_bytes"]:
        raise SystemExit(f"window size mismatch for {row['role']}")

mutations = []
with open(os.path.join(out, "lab/mutations.jsonl"), encoding="utf-8") as handle:
    for line in handle:
        if line.strip():
            mutations.append(json.loads(line))
if not mutations or any(not row.get("restored") for row in mutations):
    raise SystemExit("mutation ledger is empty or not restored")

with open(os.path.join(out, "lab/compare.json"), encoding="utf-8") as handle:
    compare = json.load(handle)
if compare.get("schema") != "xsprof/compare/v1":
    raise SystemExit("compare.json is not xsprof/compare/v1")
if compare.get("base_runs") != 1 or compare.get("candidate_runs") != 1:
    raise SystemExit("compare.json run counts are wrong")
for side, name in (("base_source", "baseline.ndjson"), ("candidate_source", "branch.ndjson")):
    if not compare.get(side, "").endswith(name):
        raise SystemExit(f"compare.json {side} does not name {name}")

for role in ("baseline", "branch"):
    with open(os.path.join(out, role, "summary.json"), encoding="utf-8") as handle:
        json.load(handle)
print(
    f"lab_smoke: A/B parsed {baseline_events}/{branch_events} events, "
    f"{len(rows)} branch rows, {len(mutations)} mutations"
)
PY

say "PASS: A/B $AB_SCENARIO -> $AB_OUT"
