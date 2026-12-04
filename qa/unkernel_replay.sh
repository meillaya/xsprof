#!/bin/sh
# Portable replay lane: the aarch64 CLI and the canonical analysis run inside
# Debian 13 aarch64 under unkernel, a Linux kernel compiled to WebAssembly,
# with no KVM, no container runtime, and no host privilege.
#
# The gate:
#   1. finds a pinned unkernel source checkout (UNKERNEL_DIR) with its bundle;
#   2. cross-builds the CLI with the release flags (-Doptimize=ReleaseSafe
#      -Dcpu=baseline -Dtarget=aarch64-linux-gnu), unless XSPROF_AARCH64_BIN
#      names a prebuilt aarch64 CLI;
#   3. boots the pinned Debian erofs image under unkernel, mounts this
#      repository read-only and a scratch directory read-write over 9p, and
#      runs `xsprof version`, `why --json`, `why`, and `metrics --json` on
#      fixtures/ui/latency-mixed.ndjson inside the guest;
#   4. asserts the guest output is canonical wire and that the causal report
#      carries the fixture's expected lines and numbers, so a portable build
#      that silently changes the analysis fails the lane;
#   5. exits 0 PASS, 1 FAIL, 2 SKIP, and prints the exact log path.
#
# It proves the binary and the analysis are portable. It does not exercise the
# VM capture path, tracefs, or eBPF: those need the KVM backend in
# qa/lab_smoke.sh and are not part of this lane.
#
# Deliberately not wired into `check` or `check-ci`: it needs Node 24 with
# WebAssembly JSPI, an unkernel source checkout, and on first use a ~74 MiB
# Debian image download. Run it by hand or from a host-optional CI job:
#
#   UNKERNEL_DIR=/path/to/unkernel sh qa/unkernel_replay.sh
#
# Environment:
#   UNKERNEL_DIR           unkernel source checkout with the built bundle
#                          (js/unkernel.wasm); default: the first existing of
#                          ../unkernel-armory, ~/Documents/work/unkernel-armory,
#                          ~/unkernel
#   UNKERNEL_DISTRO_IMAGE  Debian erofs image to boot; default: the checkout's
#                          vendor build, else a verified cache image, else the
#                          image pinned by the checkout's release tag
#   XSPROF_AARCH64_BIN     use this aarch64 CLI instead of building it
#   XSPROF_QA_LOG_DIR      log directory (default: dist/, gitignored)
#   UNKERNEL_TIMEOUT       guest timeout seconds (default: 120)
#   UNKERNEL_NO_FETCH=1    never download the image; SKIP when it is absent
#
# Exit: 0 PASS, 1 FAIL, 2 SKIP.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
LOGDIR=${XSPROF_QA_LOG_DIR:-"$ROOT/dist"}
LOG=$LOGDIR/unkernel-replay-$STAMP.log
mkdir -p "$LOGDIR"
: >"$LOG"

say() {
    printf 'unkernel_replay: %s\n' "$*"
    printf 'unkernel_replay: %s\n' "$*" >>"$LOG"
}
fail() {
    printf 'unkernel_replay: FAIL: %s\n' "$*" >&2
    printf 'unkernel_replay: FAIL: %s\n' "$*" >>"$LOG"
    printf 'unkernel_replay: log: %s\n' "$LOG" >&2
    exit 1
}
skip() {
    printf 'unkernel_replay: SKIP: %s\n' "$*"
    printf 'unkernel_replay: SKIP: %s\n' "$*" >>"$LOG"
    exit 2
}
have() { command -v "$1" >/dev/null 2>&1; }

sha256_file() { # FILE -> hex digest on stdout
    python3 - "$1" <<'PY'
import hashlib
import sys

digest = hashlib.sha256()
with open(sys.argv[1], "rb") as handle:
    for chunk in iter(lambda: handle.read(1 << 20), b""):
        digest.update(chunk)
print(digest.hexdigest())
PY
}

check_image() { # IMAGE DISTROS_JSON -> verified digest on stdout
    python3 - "$1" "$2" <<'PY'
import hashlib
import json
import os
import sys

image, index = sys.argv[1], sys.argv[2]
with open(index, encoding="utf-8") as handle:
    data = json.load(handle)
entry = next((item for item in data.get("distros", []) if item.get("name") == "debian"), None)
if entry is None:
    raise SystemExit(f"{index}: no debian entry")
size = os.path.getsize(image)
if size != entry["size"]:
    raise SystemExit(f"{image}: {size} bytes, the index says {entry['size']}")
digest = hashlib.sha256()
with open(image, "rb") as handle:
    for chunk in iter(lambda: handle.read(1 << 20), b""):
        digest.update(chunk)
if digest.hexdigest() != entry["sha256"]:
    raise SystemExit(f"{image}: sha256 {digest.hexdigest()}, the index says {entry['sha256']}")
print(digest.hexdigest())
PY
}

image_from_dir() { # DIR -> sets IMAGE and IMAGE_SHA; fails when DIR has no image
    [ -f "$1/debian.erofs" ] || return 1
    if [ -f "$1/distros.json" ]; then
        IMAGE_SHA=$(check_image "$1/debian.erofs" "$1/distros.json" 2>>"$LOG") || return 1
    else
        IMAGE_SHA=$(sha256_file "$1/debian.erofs" 2>>"$LOG") || return 1
    fi
    IMAGE=$1/debian.erofs
    return 0
}

say "start $(date -u +%Y-%m-%dT%H:%M:%SZ)"
say "log: $LOG"

# --- preconditions ---------------------------------------------------------
have node || skip "node is not installed; unkernel needs Node 24 with WebAssembly JSPI"
NODE_VERSION=$(node -p 'process.versions.node' 2>/dev/null) || skip "node cannot run"
NODE_MAJOR=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null) || skip "node cannot run"
[ "$NODE_MAJOR" -ge 24 ] || skip "node $NODE_VERSION is older than 24 (unkernel needs JSPI)"
node -e 'process.exit(typeof WebAssembly.Suspending === "function" ? 0 : 1)' 2>/dev/null ||
    skip "node $NODE_VERSION has no WebAssembly JSPI; unkernel cannot boot without it"
have python3 || skip "python3 is not installed; it checks the canonical evidence"

UNKERNEL_DIR=${UNKERNEL_DIR:-}
if [ -z "$UNKERNEL_DIR" ]; then
    for candidate in "$ROOT/../unkernel-armory" "$HOME/Documents/work/unkernel-armory" "$HOME/unkernel"; do
        if [ -f "$candidate/js/cli.ts" ]; then
            UNKERNEL_DIR=$candidate
            break
        fi
    done
fi
[ -n "$UNKERNEL_DIR" ] || skip "set UNKERNEL_DIR to an unkernel source checkout (js/cli.ts)"
[ -f "$UNKERNEL_DIR/js/cli.ts" ] || skip "not an unkernel source checkout: $UNKERNEL_DIR/js/cli.ts"
[ -f "$UNKERNEL_DIR/js/unkernel.wasm" ] ||
    skip "no kernel bundle at $UNKERNEL_DIR/js/unkernel.wasm; build it with ./setup.sh or kernel/build.sh"

UNKERNEL_HEAD=unknown
UNKERNEL_TAG=""
if have git && git -C "$UNKERNEL_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    UNKERNEL_HEAD=$(git -C "$UNKERNEL_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)
    UNKERNEL_TAG=$(git -C "$UNKERNEL_DIR" describe --tags --abbrev=0 2>/dev/null || true)
fi
BUNDLE_SHA=$(sha256_file "$UNKERNEL_DIR/js/unkernel.wasm") || fail "cannot hash $UNKERNEL_DIR/js/unkernel.wasm"
BUNDLE_SHORT=$(printf '%s' "$BUNDLE_SHA" | cut -c1-12)
say "unkernel: $UNKERNEL_DIR (${UNKERNEL_TAG:-no tag} ${UNKERNEL_HEAD}, bundle $BUNDLE_SHORT)"

# --- Debian image ----------------------------------------------------------
IMAGE=${UNKERNEL_DISTRO_IMAGE:-}
IMAGE_SHA=""
if [ -n "$IMAGE" ]; then
    [ -f "$IMAGE" ] || fail "UNKERNEL_DISTRO_IMAGE does not exist: $IMAGE"
    if [ -f "$(dirname "$IMAGE")/distros.json" ]; then
        IMAGE_SHA=$(check_image "$IMAGE" "$(dirname "$IMAGE")/distros.json" 2>>"$LOG") ||
            fail "UNKERNEL_DISTRO_IMAGE is not the pinned Debian image: $IMAGE"
    else
        IMAGE_SHA=$(sha256_file "$IMAGE" 2>>"$LOG") || fail "cannot read $IMAGE"
        say "note: no distros.json beside $IMAGE, so its size and sha256 are not checked against the index"
    fi
else
    CACHE_ROOT=${UNKERNEL_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/unkernel}
    if image_from_dir "$UNKERNEL_DIR/vendor/build/distro"; then
        :
    elif [ -d "$CACHE_ROOT" ]; then
        for dir in "$CACHE_ROOT"/*/; do
            [ -d "$dir" ] || continue
            if image_from_dir "${dir%/}"; then
                break
            fi
            IMAGE=""
            IMAGE_SHA=""
        done
    fi
    if [ -z "$IMAGE" ]; then
        if [ "${UNKERNEL_NO_FETCH:-0}" = 1 ]; then
            skip "no Debian image and UNKERNEL_NO_FETCH=1; set UNKERNEL_DISTRO_IMAGE to an image file"
        fi
        RELEASE_URL=""
        if [ -n "$UNKERNEL_TAG" ]; then
            RELEASE_URL="https://github.com/pithings/unkernel/releases/download/$UNKERNEL_TAG"
        fi
        say "no Debian image found; downloading the image pinned by ${UNKERNEL_TAG:-package.json} (about 74 MiB, once)"
        FETCHED=""
        if FETCHED=$(cd "$UNKERNEL_DIR" && UNKERNEL_RELEASE_URL="$RELEASE_URL" node --input-type=module -e '
import { fetchDistro } from "./js/node.ts";
process.stdout.write(await fetchDistro("debian", { local: false }));
' 2>>"$LOG"); then
            IMAGE=$FETCHED
            IMAGE_SHA=$(check_image "$IMAGE" "$(dirname "$IMAGE")/distros.json" 2>>"$LOG") ||
                fail "the downloaded image does not match its distros.json"
        else
            skip "no Debian image and the download failed (no network, or the release has no image)"
        fi
    fi
fi
[ -n "$IMAGE" ] || skip "no Debian image available"
say "image: $IMAGE ($(wc -c <"$IMAGE" | tr -d ' ') bytes, sha256 $IMAGE_SHA)"

# --- aarch64 CLI -----------------------------------------------------------
STATE=$(mktemp -d "${TMPDIR:-/tmp}/xsprof-unkernel-replay.XXXXXX")
trap 'rm -rf "$STATE"' EXIT HUP INT TERM
mkdir -p "$STATE/pkg" "$STATE/mnt/bin" "$STATE/mnt/out"

BIN=""
BIN_LABEL=""
if [ -n "${XSPROF_AARCH64_BIN:-}" ]; then
    BIN=$XSPROF_AARCH64_BIN
    case $BIN in
        /*) ;;
        *) BIN=$ROOT/$BIN ;;
    esac
    BIN_LABEL=$BIN
    say "using XSPROF_AARCH64_BIN=$BIN"
else
    [ -x "$ROOT/tools/zig" ] ||
        skip "./tools/zig is missing; set XSPROF_AARCH64_BIN to a prebuilt aarch64 CLI"
    if [ -z "${ZIG_GLOBAL_CACHE_DIR:-}" ]; then
        export ZIG_GLOBAL_CACHE_DIR="$ROOT/.cache/zig-global"
    fi
    say "cross-building the aarch64 CLI with the release flags (ReleaseSafe, baseline CPU)"
    if ! (cd "$ROOT" && ./tools/zig build -Doptimize=ReleaseSafe -Dcpu=baseline \
        -Dtarget=aarch64-linux-gnu --prefix "$STATE/pkg") >>"$LOG" 2>&1; then
        tail -n 5 "$LOG" >&2
        fail "the aarch64 build failed (log: $LOG)"
    fi
    BIN=$STATE/pkg/bin/xsprof
    BIN_LABEL="cross-built from $ROOT (ReleaseSafe, baseline CPU)"
fi
[ -x "$BIN" ] || fail "no executable aarch64 CLI at $BIN"
MACHINE=$(od -An -tx1 -j18 -N2 "$BIN" | tr -d ' \n')
[ "$MACHINE" = b700 ] || fail "$BIN is not an aarch64 ELF (e_machine bytes: $MACHINE)"
BIN_SHA=$(sha256_file "$BIN") || fail "cannot hash $BIN"
cp "$BIN" "$STATE/mnt/bin/xsprof"
chmod 0755 "$STATE/mnt/bin/xsprof"
say "binary: $BIN_LABEL (sha256 $BIN_SHA)"

# --- the guest run ---------------------------------------------------------
# The 9p mounts attach when the guest's kw layer reaches kwtty, which can be a
# moment after the console starts, so the script waits for both before running
# anything. The markers use arithmetic so the echoed command line differs from
# the printed marker.
INPUT=$(cat <<'EOF'
{2}
i=0; while [ $i -lt 30 ]; do if [ -f /mnt/xsprof/fixtures/ui/latency-mixed.ndjson ] && [ -d /mnt/replay/out ]; then break; fi; i=$((i+1)); sleep 1; done
[ -f /mnt/xsprof/fixtures/ui/latency-mixed.ndjson ] || echo REPLAY-$((1+1))-NOMOUNT
[ -d /mnt/replay/out ] || echo REPLAY-$((3+3))-NOOUT
cd /mnt/xsprof
uname -srm > /mnt/replay/out/facts.txt 2>&1
head -2 /etc/os-release >> /mnt/replay/out/facts.txt 2>&1
ls -l fixtures/ui/latency-mixed.ndjson >> /mnt/replay/out/facts.txt 2>&1
/mnt/replay/bin/xsprof version > /mnt/replay/out/version.txt 2>&1
/mnt/replay/bin/xsprof why --input fixtures/ui/latency-mixed.ndjson --json > /mnt/replay/out/why.json 2>/mnt/replay/out/why.err; echo $? > /mnt/replay/out/why.exit
/mnt/replay/bin/xsprof why --input fixtures/ui/latency-mixed.ndjson > /mnt/replay/out/why.txt 2>&1
/mnt/replay/bin/xsprof metrics --input fixtures/ui/latency-mixed.ndjson --json > /mnt/replay/out/metrics.json 2>/mnt/replay/out/metrics.err; echo $? > /mnt/replay/out/metrics.exit
echo REPLAY-$((20+22))-DONE
sudo poweroff
EOF
)
# Command substitution strips trailing newlines; the typed console needs one
# after the last line for `sudo poweroff` to run.
INPUT=$INPUT'
'

GUEST_TIMEOUT=${UNKERNEL_TIMEOUT:-120}
OUTER_TIMEOUT=$((GUEST_TIMEOUT + 60))
KILLER=$(command -v timeout 2>/dev/null || true)
run_bounded() {
    if [ -n "$KILLER" ]; then
        "$KILLER" -k 5 "$OUTER_TIMEOUT" "$@"
    else
        "$@"
    fi
}

say "run: (cd $UNKERNEL_DIR && node js/cli.ts --distro $IMAGE --size 240x60"
say "      --mount $ROOT:/mnt/xsprof:ro --mount $STATE/mnt:/mnt/replay"
say "      --timeout $GUEST_TIMEOUT --input <the replay script below>)"
say "booting Debian 13 aarch64 under unkernel (guest timeout ${GUEST_TIMEOUT}s)"
START=$(date +%s)
RC=0
if (cd "$UNKERNEL_DIR" && run_bounded node js/cli.ts \
    --distro "$IMAGE" --size 240x60 \
    --mount "$ROOT:/mnt/xsprof:ro" \
    --mount "$STATE/mnt:/mnt/replay" \
    --timeout "$GUEST_TIMEOUT" \
    --input "$INPUT") >>"$LOG" 2>&1; then
    RC=0
else
    RC=$?
fi
ELAPSED=$(( $(date +%s) - START ))
case $RC in
    0) ;;
    124) fail "the guest did not finish within ${GUEST_TIMEOUT}s; see $LOG" ;;
    *) fail "unkernel exited $RC; see $LOG" ;;
esac
if grep -q 'REPLAY-2-NOMOUNT' "$LOG"; then
    fail "the guest never saw the repository mount"
fi
if grep -q 'REPLAY-6-NOOUT' "$LOG"; then
    fail "the guest never saw the scratch mount"
fi
if ! grep -q 'REPLAY-42-DONE' "$LOG"; then
    fail "the guest did not reach the end of the replay; see $LOG"
fi

OUT=$STATE/mnt/out
for artifact in facts.txt version.txt why.json why.txt why.exit metrics.json metrics.exit; do
    [ -s "$OUT/$artifact" ] || fail "the guest did not write $artifact"
done
for artifact in why.err metrics.err; do
    if [ -s "$OUT/$artifact" ]; then
        fail "$artifact is not empty: $(head -c 200 "$OUT/$artifact")"
    fi
done

# --- canonical evidence assertions ----------------------------------------
if python3 - "$OUT" >"$STATE/assert.log" 2>&1 <<'PY'
import json
import os
import re
import sys

out = sys.argv[1]


def read(name):
    with open(os.path.join(out, name), "rb") as handle:
        return handle.read()


def canonical(name):
    raw = read(name)
    if not raw.endswith(b"\n"):
        raise SystemExit(f"{name}: no trailing newline")
    body = raw[:-1]
    try:
        value = json.loads(body)
    except ValueError as error:
        raise SystemExit(f"{name}: {error}")
    again = json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    if again != body:
        raise SystemExit(f"{name}: not canonical wire (keys must ascend, separators compact)")
    return value


facts = read("facts.txt").decode("utf-8", "replace")
first = facts.splitlines()[0] if facts else ""
if not re.fullmatch(r"Linux \S+ aarch64", first):
    raise SystemExit(f"facts.txt: not an aarch64 guest: {first!r}")
if "Debian GNU/Linux 13 (trixie)" not in facts:
    raise SystemExit("facts.txt: not Debian 13")
if "fixtures/ui/latency-mixed.ndjson" not in facts:
    raise SystemExit("facts.txt: the repository mount did not carry the fixture")

version = read("version.txt").decode().strip()
if not re.fullmatch(r"xsprof \d+\.\d+\.\d+", version):
    raise SystemExit(f"version.txt: unexpected version line {version!r}")
if read("why.exit").strip() != b"0":
    raise SystemExit(f"why --json exited {read('why.exit').strip()!r}")
if read("metrics.exit").strip() != b"0":
    raise SystemExit(f"metrics --json exited {read('metrics.exit').strip()!r}")

why = canonical("why.json")
for got, want, label in [
    (why.get("schema"), "xsprof/why/v1", "schema"),
    (why.get("source"), "fixtures/ui/latency-mixed.ndjson", "source"),
    (why.get("events"), 50, "events"),
    (why.get("window_ms"), 3, "window_ms"),
    (why.get("host_mutation"), False, "host_mutation"),
    (why.get("lost"), 0, "lost"),
    (why.get("malformed"), 0, "malformed"),
    (why.get("out_of_order"), 0, "out_of_order"),
]:
    if got != want:
        raise SystemExit(f"why.json: {label} is {got!r}, expected {want!r}")
if [cpu["switches"] for cpu in why["cpus"]] != [6, 7, 8, 9]:
    raise SystemExit(f"why.json: cpu switches {[cpu['switches'] for cpu in why['cpus']]}")
if why["findings"]:
    raise SystemExit(f"why.json: findings {why['findings']}")

top = why["tasks"][0]
if (top["comm"], top["pid"], top["wait_p95_us"], top["wait_p99_us"], top["offcpu_p95_us"]) != (
    "dispatcher", 4100, 2048, 2048, 2048,
):
    raise SystemExit(f"why.json: top wait task {top}")
pair = why["pairs"][0]
if (pair["waker_comm"], pair["waker_pid"], pair["woken_comm"], pair["woken_pid"], pair["count"], pair["p95_wait_us"]) != (
    "render", 4300, "dispatcher", 4100, 1, 2048,
):
    raise SystemExit(f"why.json: top wakeup pair {pair}")
latency = why["latency"]
if (latency["chain_roots"], latency["chain_edges"], latency["preemptions"]) != (4, 8, 6):
    raise SystemExit(
        "why.json: latency summary "
        f"{latency['chain_roots']}/{latency['chain_edges']}/{latency['preemptions']}"
    )
rules = [(rule["id"], rule["status"]) for rule in why["rules"]]
wanted_rules = [
    ("poor-numa-placement", "skip"),
    ("cpu-affinity-churn", "clear"),
    ("unnecessary-wakeups", "clear"),
    ("excessive-locking", "skip"),
    ("false-sharing", "skip"),
    ("allocator-fragmentation", "skip"),
    ("priority-inversion", "skip"),
]
if rules != wanted_rules:
    raise SystemExit(f"why.json: rule states {rules}")

metrics = canonical("metrics.json")
for got, want, label in [
    (metrics.get("schema"), "xsprof/metrics/v1", "schema"),
    (metrics.get("events"), 50, "events"),
    (metrics.get("switches"), 30, "switches"),
    (metrics.get("wakeups"), 8, "wakeups"),
    (metrics.get("migrations"), 1, "migrations"),
    (metrics.get("lost"), 0, "lost"),
    (metrics.get("host_mutation"), False, "host_mutation"),
]:
    if got != want:
        raise SystemExit(f"metrics.json: {label} is {got!r}, expected {want!r}")

text = read("why.txt").decode("utf-8", "replace")
for pattern, label in [
    (
        r"^xsprof why\s+source=fixtures/ui/latency-mixed\.ndjson\s+window=3ms\s+events=50 malformed=0$",
        "why header",
    ),
    (
        r"^\s*dispatcher\s+pid=4100\s+p95=2ms p99=2ms offcpu95=2ms switches=3$",
        "top wait task line",
    ),
    (
        r"^\s*render:4300 -> dispatcher:4100\s+count=1 p95=2ms$",
        "top wakeup chain line",
    ),
    (
        r"^\s*root=render:4300 -> leaf=worker-b:4102 depth=2 count=2 total=1ms p95=2ms$",
        "critical chain line",
    ),
]:
    if not re.search(pattern, text, re.M):
        raise SystemExit(f"why.txt: missing {label}")

print(
    f"{version}: {len(why['tasks'])} tasks, {len(why['pairs'])} wakeup pairs, "
    f"{len(why['rules'])} rules; why and metrics are canonical bytes"
)
PY
then
    cat "$STATE/assert.log" >>"$LOG"
else
    cat "$STATE/assert.log" >>"$LOG"
    cat "$STATE/assert.log" >&2
    fail "the replay output does not match the expected canonical evidence"
fi
ASSERTION=$(cat "$STATE/assert.log")

{
    printf '%s\n' '=== guest facts ==='
    cat "$OUT/facts.txt"
    printf '%s\n' '=== why.txt (first 12 lines) ==='
    sed -n '1,12p' "$OUT/why.txt"
    printf '%s\n' '=== why.json ==='
    cat "$OUT/why.json"
    printf '\n%s\n' '=== metrics.json ==='
    cat "$OUT/metrics.json"
} >>"$LOG"

printf 'unkernel_replay: %s\n' "$ASSERTION"
say "PASS (aarch64 CLI, canonical why/metrics in Debian 13 aarch64 under unkernel)"
say "  guest: $(head -n 1 "$OUT/facts.txt")"
say "  unkernel: ${UNKERNEL_TAG:-no tag} ${UNKERNEL_HEAD}"
say "  image: $IMAGE"
say "  binary: $BIN_LABEL"
say "  elapsed: ${ELAPSED}s"
say "log: $LOG"
