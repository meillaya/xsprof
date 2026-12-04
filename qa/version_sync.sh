#!/bin/sh
# Version lockstep gate.
#
# The release version lives in four places that must agree:
#   * build.zig.zon          .version (the package manifest)
#   * src/core/version.zig   pub const version (the runtime `xsprof version`)
#   * CHANGELOG.md           the first `## <version>` release heading
#   * README.md              the `Current release: **<version>**` line
#
# The archived 1.0 line is not checked here; it keeps its own version.
#
# Usage: sh qa/version_sync.sh
# Exit:  0 in lockstep, 1 a mismatch or an unreadable input.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
fail() {
    printf 'version_sync: FAIL: %s\n' "$*" >&2
    exit 1
}

zon=$(sed -n 's/^[[:space:]]*\.version = "\([^"]*\)",$/\1/p' "$ROOT/build.zig.zon" | head -n 1)
[ -n "$zon" ] || fail "no .version in build.zig.zon"
case "$zon" in
    *[!0-9A-Za-z._+-]*) fail "unsafe version in build.zig.zon: '$zon'" ;;
esac

core=$(sed -n 's/^pub const version = "\([^"]*\)";$/\1/p' "$ROOT/src/core/version.zig" | head -n 1)
[ -n "$core" ] || fail "no pub const version in src/core/version.zig"
[ "$core" = "$zon" ] || fail "src/core/version.zig is '$core', build.zig.zon is '$zon'"

changelog=$(awk '/^## / { sub(/^## /, ""); sub(/[[:space:]].*/, ""); print; exit }' "$ROOT/CHANGELOG.md")
[ -n "$changelog" ] || fail "no '## <version>' heading in CHANGELOG.md"
[ "$changelog" = "$zon" ] || fail "CHANGELOG.md starts at '$changelog', build.zig.zon is '$zon'"

grep -Fq "Current release: **$zon**" "$ROOT/README.md" \
    || fail "README.md lacks 'Current release: **$zon**'"

printf 'version_sync: PASS (%s)\n' "$zon"
