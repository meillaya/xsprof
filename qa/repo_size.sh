#!/bin/sh
# Keep the product tree cheap to clone and review.
#
# Measured on the worktree (source, tests, docs, schemas, fixtures, tools, QA,
# packaging and root docs), never on build output or caches:
#   * total measured bytes <= 12 MiB
#   * no measured file > 2 MiB
#   * no tracked or worktree `.zig-cache/` entry may be part of the tree
#
# Usage: sh qa/repo_size.sh
# Exit:  0 within budget, 1 over budget or unmeasurable.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TOTAL_BUDGET=$((12 * 1024 * 1024))
FILE_BUDGET=$((2 * 1024 * 1024))
total=0
failed=0

measure_file() {
    path=$1
    [ -f "$path" ] || return 0
    size=$(wc -c < "$path" | tr -d ' ')
    total=$((total + size))
    if [ "$size" -gt "$FILE_BUDGET" ]; then
        printf 'repo_size: %s is %s bytes (max %s)\n' "${path#"$ROOT"/}" "$size" "$FILE_BUDGET" >&2
        failed=1
    fi
}

dirs="src tests tools qa schemas fixtures docs assets nix packaging"
for dir in $dirs; do
    [ -d "$ROOT/$dir" ] || continue
    find "$ROOT/$dir" \
        -path '*/.zig-cache/*' -prune -o \
        -path '*/zig-out/*' -prune -o \
        -type f -print | while IFS= read -r path; do
        size=$(wc -c < "$path" | tr -d ' ')
        printf '%s %s\n' "$size" "$path"
    done >> /tmp/xsprof_repo_size.$$ 2>/dev/null || true
done
for file in build.zig build.zig.zon flake.nix flake.lock AGENTS.md README.md SECURITY.md \
    THIRD_PARTY_NOTICES.md CHANGELOG.md LICENSE; do
    measure_file "$ROOT/$file"
done

while IFS=' ' read -r size path; do
    [ -n "${size:-}" ] || continue
    total=$((total + size))
    if [ "$size" -gt "$FILE_BUDGET" ]; then
        printf 'repo_size: %s is %s bytes (max %s)\n' "${path#"$ROOT"/}" "$size" "$FILE_BUDGET" >&2
        failed=1
    fi
done < "/tmp/xsprof_repo_size.$$"
rm -f "/tmp/xsprof_repo_size.$$"

if find "$ROOT/src" "$ROOT/tests" "$ROOT/tools" -name '.zig-cache' -print | grep -q .; then
    echo 'repo_size: a .zig-cache directory is inside the measured tree' >&2
    failed=1
fi

if [ "$failed" -ne 0 ]; then
    echo "repo_size: FAIL (total $total bytes)" >&2
    exit 1
fi
if [ "$total" -gt "$TOTAL_BUDGET" ]; then
    printf 'repo_size: total %s bytes exceeds %s\n' "$total" "$TOTAL_BUDGET" >&2
    exit 1
fi
printf 'repo_size: PASS (total %s bytes, budget %s)\n' "$total" "$TOTAL_BUDGET"
