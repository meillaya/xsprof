#!/usr/bin/env bash
# Build a sched_ext scheduler for the lab kernel.
#
# The result is the candidate arm's `scheduler_artifact`: a binary the guest
# runs inside the microVM, which owns the BPF programs and the userspace loop.
# Nothing here touches the host scheduler; the scheduler only ever loads inside
# a lab VM.
#
# Why this is not just `cargo build`: a struct_ops map must match the target
# kernel's sched_ext_ops layout exactly, so the scheduler has to be compiled
# against the *lab kernel's* BTF. The upstream build vendors a vmlinux.h
# snapshot keyed to the build host's kernel, which is why an off-the-shelf
# scx binary fails to load with EINVAL on a different kernel.
#
# Output (under $XSPROF_SCX_BUILD, default lab/scx/build):
#   scx_bpfland                 the scheduler binary
#   vmlinux.tar.zst            the header snapshot it was built against
#
# Usage: lab/scx/build.sh [--variant scx_bpfland]
# Exit:  0 built, 1 prerequisite missing or build failed, 2 usage.
set -euo pipefail
cd -- "$(dirname -- "$(readlink -f -- "$0")")"
ROOT=$(CDPATH= cd -- ../.. && pwd)

# A release whose BPF sources match this lab kernel's sched_ext ABI. Newer
# releases need kfuncs and structures the lab kernel predates; see README.md.
SCX_COMMIT="7298f797b83a105e74a8742355c58e3661f83091" # v1.0.20
SCHEDULER="scx_bpfland"

usage() {
	cat <<'EOF'
usage: lab/scx/build.sh [--variant <name>]

  scx_bpfland   an interactive-oriented scheduler (default)
  scx_lavd      a latency-criticality scheduler (builds; does not load here)
  scx_flash     a latency-oriented scheduler      (builds; does not load here)
  scx_p2dq      a pick-two scheduler              (builds; does not load here)
  scx_tickless  a tickless scheduler              (builds; does not load here)
  xsprof_fifo   the repository's own reference scheduler: one global FIFO
                dispatch queue, small enough to audit, used as a control arm

XSPROF_SCX_BUILD sets the build root (default lab/scx/build).
XSPROF_LAB_KERNEL_BUILD sets the kernel build root (default lab/kernel/build);
the sched-ext kernel variant must exist there first.
EOF
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--variant)
			[ "$#" -ge 2 ] || { echo "error: --variant needs a name" >&2; exit 2; }
			SCHEDULER=$2
			shift 2
			;;
		--variant=*)
			SCHEDULER=${1#--variant=}
			shift
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			echo "error: unknown argument: $1" >&2
			usage >&2
			exit 2
			;;
	esac
done

case "$SCHEDULER" in
	scx_bpfland|scx_lavd|scx_flash|scx_p2dq|scx_tickless|xsprof_fifo) ;;
	*)
		echo "error: unknown variant \"$SCHEDULER\" (scx_bpfland, scx_lavd, scx_flash, scx_p2dq, scx_tickless, xsprof_fifo)" >&2
		exit 2
		;;
esac

BASE_DIR="${XSPROF_SCX_BUILD:-$PWD/build}"
KERNEL_BASE="${XSPROF_LAB_KERNEL_BUILD:-$ROOT/lab/kernel/build}"
SRC="$BASE_DIR/scx"
CACHE="$BASE_DIR/cache"
mkdir -p "$BASE_DIR"

need() {
	command -v "$1" >/dev/null 2>&1 || {
		echo "error: $1 is required but not on PATH" >&2
		exit 1
	}
}
need git
need clang
need bpftool
need tar
if [ "$SCHEDULER" != "xsprof_fifo" ]; then
	need cargo
fi

KERNEL_VMLINUX="$KERNEL_BASE/sched-ext/libkrunfw/linux-6.18.60/vmlinux"
if [ ! -f "$KERNEL_VMLINUX" ]; then
	echo "error: the sched-ext lab kernel is missing: $KERNEL_VMLINUX" >&2
	echo "       run: lab/kernel/build.sh --variant sched-ext" >&2
	exit 1
fi

# A struct_ops map must match the kernel it runs on, so the header snapshot is
# generated from that kernel's BTF and installed where the build reads it.
echo "== vmlinux.h from $KERNEL_VMLINUX"
rm -rf "$CACHE" && mkdir -p "$CACHE/vmlinux/arch/x86"
bpftool btf dump file "$KERNEL_VMLINUX" format c > "$CACHE/vmlinux/arch/x86/vmlinux-lab.h"
ln -s vmlinux-lab.h "$CACHE/vmlinux/arch/x86/vmlinux.h"
ln -s arch/x86/vmlinux.h "$CACHE/vmlinux/vmlinux.h"
tar --zstd -cf "$CACHE/vmlinux.tar.zst" -C "$CACHE" vmlinux

# The reference scheduler is ours, not scx's: it compiles straight against the
# lab kernel's own headers, so it needs no clone and no patches.
if [ "$SCHEDULER" = "xsprof_fifo" ]; then
	TOOLS="$KERNEL_BASE/sched-ext/libkrunfw/linux-6.18.60/tools"
	[ -d "$TOOLS/lib" ] || {
		echo "error: the lab kernel's tools/ headers are missing: $TOOLS" >&2
		exit 1
	}
	echo "== clang fifo.bpf.c"
	clang -target bpf -D__TARGET_ARCH_x86 -O2 -g -Wall \
		-I "$CACHE/vmlinux/arch/x86" \
		-I "$TOOLS/bpf/resolve_btfids/libbpf/include/bpf" \
		-I "$TOOLS/lib" -I "$TOOLS/include" \
		-c "$PWD/fifo/fifo.bpf.c" -o "$CACHE/fifo.bpf.o"
	(cd "$CACHE" && xxd -i fifo.bpf.o > fifo_obj.h)
	echo "== cc loader"
	cc -O2 -Wall -I "$CACHE" -o "$BASE_DIR/$SCHEDULER" "$PWD/fifo/loader.c" -lbpf -lelf -lz
	chmod 0755 "$BASE_DIR/$SCHEDULER"
	printf '\nvariant: %s\nbuilt: %s\n' "$SCHEDULER" "$BASE_DIR/$SCHEDULER"
	sha256sum "$BASE_DIR/$SCHEDULER"
	printf 'kernel: %s\n' "$KERNEL_VMLINUX"
	exit 0
fi

if [ ! -d "$SRC/.git" ]; then
	git clone https://github.com/sched-ext/scx "$SRC"
fi
git -C "$SRC" fetch --depth 1 origin "$SCX_COMMIT"
git -C "$SRC" checkout --detach "$SCX_COMMIT"

# The checkout is a build cache shared by every scheduler. Reset tracked files
# so a patch from another variant, or an experiment left in the tree, cannot
# leak into this build; the patch set below is authoritative.
git -C "$SRC" checkout -- .

# Both tarballs matter: scx_cargo packs the headers the BPF compiler includes,
# scx_utils uses its copy for bindgen. Patching only one silently builds
# against the wrong kernel.
cp "$CACHE/vmlinux.tar.zst" "$SRC/rust/scx_cargo/vmlinux.tar.zst"
cp "$CACHE/vmlinux.tar.zst" "$SRC/rust/scx_utils/vmlinux.tar.zst"

# Patches are per scheduler: they target that scheduler's BPF sources.
for PATCH in "$PWD/patches/$SCHEDULER"/*.patch; do
	[ -f "$PATCH" ] || continue
	if git -C "$SRC" apply --reverse --check "$PATCH" >/dev/null 2>&1; then
		echo "${PATCH##*/} already applied"
	else
		git -C "$SRC" apply --check "$PATCH"
		git -C "$SRC" apply "$PATCH"
	fi
done

# libbpf-cargo caches the compiled BPF object; force it whenever the header
# snapshot changed, or the build silently reuses a scheduler for another kernel.
rm -rf "$SRC"/target/release/build/scx_cargo "$SRC"/target/release/build/scx_bpfland \
	"$SRC"/target/release/build/scx_utils "$SRC"/target/release/build/libbpf-cargo

echo "== cargo build $SCHEDULER"
(cd "$SRC" && cargo build --release -p "$SCHEDULER")

BIN="$SRC/target/release/$SCHEDULER"
[ -x "$BIN" ] || {
	echo "error: expected $BIN after the build" >&2
	exit 1
}
install -m 0755 "$BIN" "$BASE_DIR/$SCHEDULER"

printf '\nvariant: %s\nscx commit: %s\nbuilt: %s\n' "$SCHEDULER" "$SCX_COMMIT" "$BASE_DIR/$SCHEDULER"
sha256sum "$BASE_DIR/$SCHEDULER"
printf 'kernel: %s\n' "$KERNEL_VMLINUX"
