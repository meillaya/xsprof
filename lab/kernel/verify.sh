#!/usr/bin/env bash
# Verify the lab kernel under smolvm: tracing boot, host mount, lifecycle.
#
# Needs /dev/kvm and smolvm, so it runs on the host, never in CI:
#
#   lab/kernel/build.sh
#   lab/kernel/verify.sh
#
# No podman, docker, or containers. Everything stays under lab/kernel/build.
set -euo pipefail
cd -- "$(dirname -- "$(readlink -f -- "$0")")"

ROOT="$(cd ../.. && pwd)"
BUILD_DIR="${XSPROF_LAB_KERNEL_BUILD:-$PWD/build}"
KERNEL_LIB="${XSPROF_LAB_KERNEL_LIB:-$BUILD_DIR/libkrunfw/libkrunfw.so.5.5.0}"
SMOLVM_VERSION="1.38.3"
SMOLVM_ASSET="smolvm-${SMOLVM_VERSION}-linux-x86_64.tar.gz"
SMOLVM_URL="https://github.com/smol-machines/smolvm/releases/download/v${SMOLVM_VERSION}/${SMOLVM_ASSET}"
SMOLVM_DIR="$BUILD_DIR/smolvm/smolvm-${SMOLVM_VERSION}-linux-x86_64"
LIB_DIR="$BUILD_DIR/lib"
STATE="$BUILD_DIR/state/smolvm"
HOSTSHARE="$BUILD_DIR/share"
EVIDENCE="$BUILD_DIR/evidence"

mkdir -p "$BUILD_DIR" "$EVIDENCE"
LOG="$EVIDENCE/verify-$(date +%s).log"
exec > >(tee -a "$LOG") 2>&1
trap 'echo "lab kernel verify FAILED at line ${LINENO} (see ${LOG})" >&2' ERR

echo "== lab kernel verification =="
echo "date:   $(date -Is)"
echo "host:   $(uname -srm)"
echo "kernel: $KERNEL_LIB"
echo "log:    $LOG"

if [ ! -e /dev/kvm ]; then
	echo "WARNING: /dev/kvm is missing; smolvm cannot boot here." >&2
	exit 1
fi
[ -f "$KERNEL_LIB" ] || {
	echo "error: $KERNEL_LIB missing; run lab/kernel/build.sh" >&2
	exit 1
}

if [ ! -x "$SMOLVM_DIR/smolvm" ]; then
	echo "== downloading smolvm ${SMOLVM_VERSION} =="
	mkdir -p "$BUILD_DIR/smolvm"
	cd "$BUILD_DIR/smolvm"
	[ -f "$SMOLVM_ASSET" ] || curl -fL --retry 3 -o "$SMOLVM_ASSET" "$SMOLVM_URL"
	tar xzf "$SMOLVM_ASSET"
	cd - >/dev/null
fi

rm -rf "$LIB_DIR"
mkdir -p "$LIB_DIR"
# smolvm checks for libkrun.so and libkrunfw.so.5 by name. A missing name makes
# it fall back to its stock kernel silently, so build the directory it expects.
cp --dereference --preserve=mode,timestamps "$SMOLVM_DIR/lib/libkrun.so" "$LIB_DIR"/
cp --dereference --preserve=mode,timestamps "$SMOLVM_DIR/lib/libkrun.so.2" "$LIB_DIR"/
cp "$KERNEL_LIB" "$LIB_DIR"/
ln -sf libkrunfw.so.5.5.0 "$LIB_DIR/libkrunfw.so.5"

export SMOLVM_LIB_DIR="$LIB_DIR"
export HOME="$BUILD_DIR/home"
export XDG_CACHE_HOME="$HOME/.cache"
export XDG_DATA_HOME="$HOME/.local/share"
export XDG_STATE_HOME="$HOME/.local/state"
export XDG_CONFIG_HOME="$HOME/.config"
mkdir -p "$HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CONFIG_HOME" "$STATE"

smolvm() { "$SMOLVM_DIR/smolvm" --state-dir "$STATE" "$@"; }

echo
echo "== boot, tracefs, and a short sched_switch trace =="
mkdir -p "$HOSTSHARE"
smolvm machine run --net --image alpine -v "$HOSTSHARE:/mnt" -- sh -c '
	set -e
	echo "kernel: $(uname -r)"
	echo "mount points: $(ls -d /sys/kernel/tracing /sys/kernel/debug 2>&1 | tr "\n" " ")"
	mount -t tracefs tracefs /sys/kernel/tracing 2>/dev/null || true
	mount -t debugfs debugfs /sys/kernel/debug 2>/dev/null || true
	mount -t virtiofs none /mnt 2>/dev/null || true
	if [ ! -e /sys/kernel/tracing/events/sched/sched_switch ]; then
		echo "FAIL: sched_switch absent; the lab kernel did not boot" >&2
		exit 1
	fi
	echo "perf_event_paranoid: $(cat /proc/sys/kernel/perf_event_paranoid)"
	apk add --no-cache bpftrace >/dev/null
	out=$(timeout -s INT 3 bpftrace -e "tracepoint:sched:sched_switch { @[comm] = count(); }" 2>&1 || true)
	printf "%s\n" "$out"
	echo "$out" | grep -q "@\[" || { echo "FAIL: no sched_switch counts" >&2; exit 1; }
	echo "guest file" > /mnt/guest-file.txt
'

if grep -q "does not contain the expected" "$LOG"; then
	echo "FAIL: smolvm ignored SMOLVM_LIB_DIR and used its stock kernel" >&2
	exit 1
fi
[ -f "$HOSTSHARE/guest-file.txt" ] || {
	echo "FAIL: the host mount did not round-trip" >&2
	exit 1
}

echo
echo "== lifecycle: create, start, exec, delete =="
NAME="xsprof-kernel-verify-$$"
smolvm machine create --net --name "$NAME" --image alpine
smolvm machine start --name "$NAME"
smolvm machine exec --name "$NAME" -- sh -c 'echo "exec in $(uname -r)"'
smolvm machine delete --name "$NAME" --force

echo
echo "PASS: the lab kernel boots under smolvm and traces sched_switch"
echo "log: $LOG"
