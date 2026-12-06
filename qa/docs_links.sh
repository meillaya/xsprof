#!/bin/sh
# Check every relative Markdown link in the documented tree.
#
# Only tracked and untracked-but-not-ignored Markdown is scanned: the cached
# kernel and scx checkouts under lab/*/build/ are ignored and must not be
# crawled. The changelog is a historical record, so it is skipped. Internal
# links resolve against the file's directory; anchors are stripped; http(s),
# mailto, and absolute URLs are skipped. The gate fails only on a missing
# target, never on an external link.
#
# Usage: sh qa/docs_links.sh
# Exit: 0 all links resolve, 1 a missing target.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
failed=0
checked=0
list=$(mktemp)
links_tmp=$(mktemp)
trap 'rm -f "$list" "$links_tmp"' EXIT HUP INT TERM

git ls-files --cached --others --exclude-standard -- '*.md' | LC_ALL=C sort > "$list"
while IFS= read -r rel; do
    # The changelog is a historical record and links to archived docs.
    case "$rel" in
        CHANGELOG.md) continue ;;
    esac
    file="$ROOT/$rel"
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
            printf 'docs_links: %s: missing %s\n' "$rel" "$target" >&2
            failed=$((failed + 1))
        fi
    done < "$links_tmp"
done < "$list"

if [ "$failed" -ne 0 ]; then
    printf 'docs_links: FAIL (%s links checked, %s missing)\n' "$checked" "$failed" >&2
    exit 1
fi
printf 'docs_links: PASS (%s links checked)\n' "$checked"
