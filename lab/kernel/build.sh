#!/usr/bin/env bash
# Build a lab VM kernel: libkrunfw with the tracing and BTF options xsprof needs.
#
# Variants share one recipe and differ by a config overlay:
#   baseline   PREEMPT_NONE, dynamic preemption, 250 Hz (default)
#   candidate  static PREEMPT, 1000 Hz (the A/B candidate arm)
#   sched-ext  the candidate config plus CONFIG_SCHED_CLASS_EXT=y, so an arm can
#              load a BPF scheduler in the guest VM
#
# Outputs (under $XSPROF_LAB_KERNEL_BUILD, default lab/kernel/build):
#   baseline:  libkrunfw/libkrunfw.so.5.5.0
#   candidate: candidate/libkrunfw/libkrunfw.so.5.5.0
#   sched-ext: sched-ext/libkrunfw/libkrunfw.so.5.5.0
#
# Verification needs KVM and runs on the host, never in CI: see ./verify.sh.
set -euo pipefail
cd -- "$(dirname -- "$(readlink -f -- "$0")")"

LIBKRUNFW_COMMIT="db0518617a013fa4af34722aaa7268962b31085b"

usage() {
	cat <<'EOF'
usage: lab/kernel/build.sh [--variant baseline|candidate|sched-ext]

  baseline   PREEMPT_NONE with dynamic preemption at 250 Hz (default)
  candidate  static full preemption at 1000 Hz, same devices and tracing
  sched-ext  the candidate config plus CONFIG_SCHED_CLASS_EXT=y, for a
             scenario arm that loads a BPF scheduler inside the guest

XSPROF_LAB_KERNEL_VARIANT sets the variant when --variant is omitted.
XSPROF_LAB_KERNEL_BUILD sets the build root (default lab/kernel/build).
EOF
}

VARIANT="${XSPROF_LAB_KERNEL_VARIANT:-baseline}"
while [ "$#" -gt 0 ]; do
	case "$1" in
		--variant)
			[ "$#" -ge 2 ] || { echo "error: --variant needs a name" >&2; exit 2; }
			VARIANT=$2
			shift 2
			;;
		--variant=*)
			VARIANT=${1#--variant=}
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

BASE_DIR="${XSPROF_LAB_KERNEL_BUILD:-$PWD/build}"
case "$VARIANT" in
	baseline) BUILD_DIR=$BASE_DIR ;;
	candidate) BUILD_DIR="$BASE_DIR/candidate" ;;
	sched-ext) BUILD_DIR="$BASE_DIR/sched-ext" ;;
	*)
		echo "error: unknown variant \"$VARIANT\" (baseline, candidate, sched-ext)" >&2
		exit 2
		;;
esac

PATCHES=("$PWD/config-xsprof.patch" "$PWD/makefile-strip.patch")
if [ "$VARIANT" = candidate ]; then
	PATCHES+=("$PWD/config-candidate.patch")
fi
# sched-ext keeps the candidate preemption config: a scheduler A/B is most
# informative on a preemptible kernel, and this is the configuration the
# scheduler build in lab/scx/ is verified against.
if [ "$VARIANT" = sched-ext ]; then
	PATCHES+=("$PWD/config-candidate.patch" "$PWD/config-sched-ext.patch")
fi
SRC="$BUILD_DIR/libkrunfw"

mkdir -p "$BUILD_DIR"

if [ ! -d "$SRC/.git" ]; then
	git clone https://github.com/smol-machines/libkrunfw "$SRC"
fi
git -C "$SRC" fetch --depth 1 origin "$LIBKRUNFW_COMMIT"
git -C "$SRC" checkout --detach "$LIBKRUNFW_COMMIT"

# The checkout is disposable and the patch set is authoritative: reset it so a
# changed recipe (a new variant overlay, an edited patch) applies cleanly
# instead of colliding with what a previous run left behind.
git -C "$SRC" checkout -- .
git -C "$SRC" clean -fdq -- . 2>/dev/null || true

# Keep the patches idempotent: a repeated build must not fail on an applied diff.
for PATCH in "${PATCHES[@]}"; do
	if git -C "$SRC" apply --reverse --check "$PATCH" >/dev/null 2>&1; then
		echo "${PATCH##*/} already applied"
	else
		git -C "$SRC" apply --check "$PATCH"
		git -C "$SRC" apply "$PATCH"
	fi
done

# bin2cbundle.py needs pyelftools, which distribution Python often lacks.
VENV="$BUILD_DIR/venv"
if [ ! -x "$VENV/bin/python3" ]; then
	python3 -m venv "$VENV"
fi
"$VENV/bin/pip" install --quiet --disable-pip-version-check pyelftools
export PATH="$VENV/bin:$PATH"

JOBS="$(nproc)"
MAKE=(make -j"$JOBS")
if ! command -v bc >/dev/null 2>&1; then
	command -v nix >/dev/null 2>&1 || {
		echo "error: bc is missing and nix is not available" >&2
		exit 1
	}
	MAKE=(env XDG_CACHE_HOME="${TMPDIR:-/tmp}/xsprof-lab-nix" nix shell nixpkgs#bc -c make -j"$JOBS")
fi

# `make` keys the unpack-and-configure step on the kernel source directory, so
# a cached tree silently keeps the previous .config after an overlay edit. Re-copy
# the patched config first; olddefconfig is a no-op when it already matches, so
# an unchanged recipe does not rebuild the kernel.
KSRC=$(find "$SRC" -maxdepth 1 -type d -name 'linux-*' 2>/dev/null | head -n 1)
if [ -n "$KSRC" ] && [ -f "$SRC/config-libkrunfw_x86_64" ]; then
	cp "$SRC/config-libkrunfw_x86_64" "$KSRC/.config"
	( cd "$KSRC" && "${MAKE[@]}" olddefconfig >/dev/null )
fi

cd "$SRC"
"${MAKE[@]}"

LIB="$SRC/libkrunfw.so.5.5.0"
[ -x "$LIB" ] || {
	echo "error: expected $LIB after the build" >&2
	exit 1
}
printf '\nvariant: %s\nbuilt: %s\n' "$VARIANT" "$LIB"
sha256sum "$LIB"
printf 'kernel: Linux 6.18.60, lab patches: %s\n' "$LIBKRUNFW_COMMIT"
