#!/bin/sh
# Host-only smoke for lab mode M0 (xsprof lab run).
#
# This gate boots a real smolvm microVM with the pinned lab kernel. It needs
# /dev/kvm, smolvm 1.38.x, the built lab kernel library, and the static guest
# agent. CI cannot run it: there is no KVM in the CI sandbox and no smolvm.
# It is deliberately not wired into `check` or `check-ci`; the offline lab
# coverage lives in `zig build test` (scenario, probe refusal, argv, evidence).
#
# Usage: sh qa/lab_smoke.sh [SCENARIO]
# Prereqs:
#   lab/kernel/build.sh                         # builds the lab libkrunfw
#   ./tools/zig build                           # host binary + guest agent
# Exit: 0 PASS, 1 evidence/run failure, 2 precondition/SKIP (no KVM).
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SCENARIO=${1:-"$ROOT/fixtures/lab/sched-tunable.scenario.json"}
BIN=${XSPROF_BIN:-"$ROOT/zig-out/bin/xsprof"}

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
if [ ! -f "$SCENARIO" ]; then
    fail "scenario not found: $SCENARIO"
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
OUT=$TMP/run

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

say "PASS: $OUT"
