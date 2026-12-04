#!/bin/sh
# Host-only smoke for lab mode: the M0 mutation/recorder lane and the M1a
# guest bpftrace lane.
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
# Default: fixtures/lab/sched-tunable.scenario.json (mutation + recorder) and
# fixtures/lab/bpf-sched.scenario.json (two bpftrace programs beside the
# recorder).
# Prereqs:
#   lab/kernel/build.sh                         # builds the lab libkrunfw
#   ./tools/zig build                           # host binary + guest agent
# Exit: 0 PASS, 1 evidence/run failure, 2 precondition/SKIP (no KVM).
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
BIN=${XSPROF_BIN:-"$ROOT/zig-out/bin/xsprof"}
SCENARIOS=${*:-"$ROOT/fixtures/lab/sched-tunable.scenario.json $ROOT/fixtures/lab/bpf-sched.scenario.json"}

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
        python3 - "$OUT" <<'PY'
import hashlib
import json
import os
import sys

out = sys.argv[1]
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
print(f"lab_smoke: parsed {len(rows)} bpftrace rows ({', '.join(ids)})")
PY
    else
        [ ! -e "$OUT/lab/bpf.jsonl" ] || fail "unexpected lab/bpf.jsonl for a scenario without bpf"
    fi

    say "PASS: $SCENARIO -> $OUT"
done
