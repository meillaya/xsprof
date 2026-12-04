#!/bin/sh
# Check every relative Markdown link in the product documentation.
#
# Internal links are resolved against the file's directory; anchors are
# stripped; http(s), mailto, and absolute URLs are skipped. Code blocks are not
# parsed, so a link-looking string in a fence may produce a warning; the gate
# only fails on a missing target.
#
# Usage: sh qa/docs_links.sh
# Exit: 0 all links resolve, 1 a missing target.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
failed=0
checked=0
list=$(mktemp)
links_tmp=$(mktemp)
trap 'rm -f "$list" "$links_tmp"' EXIT HUP INT TERM
find "$ROOT" \
    -path "$ROOT/.git" -prune -o \
    -path "$ROOT/.zig-cache" -prune -o \
    -path "$ROOT/zig-out" -prune -o \
    -path "$ROOT/.tools" -prune -o \
    -path "$ROOT/.vm" -prune -o \
    -type f -name '*.md' -print | LC_ALL=C sort > "$list"
while IFS= read -r file; do
    # The changelog is a historical record and links to archived docs.
    case "${file#"$ROOT"/}" in
        CHANGELOG.md) continue ;;
    esac
    dir=$(dirname "$file")
    grep -oE '\]\([^)]*\)' "$file" 2>/dev/null | sed 's/^](//; s/)$//' > "$links_tmp" || true
    while IFS= read -r target; do
        [ -n "$target" ] || continue
        case "$target" in
            http://* | https://* | mailto:* | '#'* | /*) continue ;;
        esac
        link=${target%%#*}
        link=${link%% *}
        [ -n "$link" ] || continue
        checked=$((checked + 1))
        if [ ! -e "$dir/$link" ]; then
            printf 'docs_links: %s: missing %s\n' "${file#"$ROOT"/}" "$target" >&2
            failed=$((failed + 1))
        fi
    done < "$links_tmp"
done < "$list"
if [ "$failed" -ne 0 ]; then
    printf 'docs_links: FAIL (%s links checked, %s missing)\n' "$checked" "$failed" >&2
    exit 1
fi
printf 'docs_links: PASS (%s links checked)\n' "$checked"
