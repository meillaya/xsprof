#!/bin/sh
# Build the release tarball from the installed product binaries.
#
# The archive contains exactly five flat entries (no directories, no caches):
#   xsprof xsprof-guest xsprof-workload README.md LICENSE
# and is published with a per-asset .sha256 and an aggregate SHA256SUMS.
#
# The caller must run `./tools/zig build` first; this script never builds.
#
# Usage: sh tools/package.sh [--version VERSION] [--arch ARCH] [--out DIR]
#   --version  release version (default: build.zig.zon)
#   --arch     architecture suffix (default: uname -m)
#   --out      output directory (default: <repo>/dist)
# Exit: 0 packaged, 1 missing/invalid input, 2 usage.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
VERSION=
ARCH=$(uname -m)
OUT=$ROOT/dist

usage() {
    echo "usage: sh tools/package.sh [--version VERSION] [--arch ARCH] [--out DIR]" >&2
    exit 2
}
die() {
    printf 'package: %s\n' "$*" >&2
    exit 1
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --version) [ "$#" -ge 2 ] || usage; VERSION=$2; shift 2 ;;
        --arch) [ "$#" -ge 2 ] || usage; ARCH=$2; shift 2 ;;
        --out) [ "$#" -ge 2 ] || usage; OUT=$2; shift 2 ;;
        --help | -h) usage ;;
        *) printf 'package: unknown argument %s\n' "$1" >&2; usage ;;
    esac
done

if [ -z "$VERSION" ]; then
    VERSION=$(sed -n 's/^[[:space:]]*\.version = "\([^"]*\)",$/\1/p' "$ROOT/build.zig.zon" | head -n 1)
fi
[ -n "$VERSION" ] || die "no version in build.zig.zon; pass --version"
case "$VERSION" in
    *[!A-Za-z0-9._+-]*) die "unsafe version '$VERSION'" ;;
esac
case "$ARCH" in
    "" | *[!A-Za-z0-9._-]*) die "unsafe arch '$ARCH'" ;;
esac

for bin in xsprof xsprof-guest xsprof-workload; do
    [ -f "$ROOT/zig-out/bin/$bin" ] || die "missing zig-out/bin/$bin; run ./tools/zig build first"
    [ -x "$ROOT/zig-out/bin/$bin" ] || die "zig-out/bin/$bin is not executable"
done
[ -f "$ROOT/README.md" ] || die "missing README.md"
[ -f "$ROOT/LICENSE" ] || die "missing LICENSE"

NAME="xsprof-$VERSION-linux-$ARCH"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT HUP INT TERM
mkdir -p "$STAGE" "$OUT"

for bin in xsprof xsprof-guest xsprof-workload; do
    cp "$ROOT/zig-out/bin/$bin" "$STAGE/$bin"
    chmod 0755 "$STAGE/$bin"
done
cp "$ROOT/README.md" "$STAGE/README.md"
cp "$ROOT/LICENSE" "$STAGE/LICENSE"

TARBALL="$OUT/$NAME.tar.gz"
rm -f "$TARBALL" "$TARBALL.sha256" "$OUT/SHA256SUMS"
# Flat archive, sorted entry list, no host owner/mtime drift in the member
# names; the binaries are already built.
tar -czf "$TARBALL" -C "$STAGE" LICENSE README.md xsprof xsprof-guest xsprof-workload

expected=$(printf '%s\n' LICENSE README.md xsprof xsprof-guest xsprof-workload | LC_ALL=C sort)
actual=$(tar -tzf "$TARBALL" | LC_ALL=C sort)
[ "$actual" = "$expected" ] || die "unexpected tarball contents: $actual"

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1"
    else
        shasum -a 256 "$1"
    fi
}
(cd "$OUT" && sha256_of "$NAME.tar.gz" > "$NAME.tar.gz.sha256")
(cd "$OUT" && sha256_of "$NAME.tar.gz" > SHA256SUMS)

printf 'package: %s\n' "$TARBALL"
