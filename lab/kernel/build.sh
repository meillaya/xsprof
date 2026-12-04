#!/usr/bin/env bash
# Build the lab VM kernel: libkrunfw with the tracing options xsprof needs.
#
# Output: build/libkrunfw/libkrunfw.so.5.5.0, pinned by commit and config patch.
# Verification needs KVM and runs on the host, never in CI: see ./verify.sh.
set -euo pipefail
cd -- "$(dirname -- "$(readlink -f -- "$0")")"

LIBKRUNFW_COMMIT="db0518617a013fa4af34722aaa7268962b31085b"
BUILD_DIR="${XSPROF_LAB_KERNEL_BUILD:-$PWD/build}"
PATCHES=("$PWD/config-xsprof.patch" "$PWD/makefile-strip.patch")
SRC="$BUILD_DIR/libkrunfw"

mkdir -p "$BUILD_DIR"

if [ ! -d "$SRC/.git" ]; then
	git clone https://github.com/smol-machines/libkrunfw "$SRC"
fi
git -C "$SRC" fetch --depth 1 origin "$LIBKRUNFW_COMMIT"
git -C "$SRC" checkout --detach "$LIBKRUNFW_COMMIT"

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

cd "$SRC"
"${MAKE[@]}"

LIB="$SRC/libkrunfw.so.5.5.0"
[ -x "$LIB" ] || {
	echo "error: expected $LIB after the build" >&2
	exit 1
}
printf '\nbuilt: %s\n' "$LIB"
sha256sum "$LIB"
printf 'kernel: Linux 6.18.60, lab patches: %s\n' "$LIBKRUNFW_COMMIT"
