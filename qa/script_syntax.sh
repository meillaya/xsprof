#!/bin/sh
# Offline syntax gate for every shell script in the worktree.
#
# Nothing is executed and nothing is written outside a temporary file: each
# script is only parsed with `sh -n` or `bash -n`, chosen from its shebang.
# A missing interpreter is a SKIP (this gate never reports a PASS it did not
# earn); a syntax error is a failure.
#
# Usage: sh qa/script_syntax.sh
# Exit:  0 PASS, 1 syntax failure.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SH_BIN=$(command -v sh 2>/dev/null || true)
BASH_BIN=$(command -v bash 2>/dev/null || true)
checked=0
skipped=0
failed=0
list=$(mktemp)
trap 'rm -f "$list"' EXIT HUP INT TERM
find "$ROOT/qa" -type f -name '*.sh' -print | LC_ALL=C sort > "$list"
# The toolchain wrapper is an extensionless shell script.
if [ -f "$ROOT/tools/zig" ]; then printf '%s\n' "$ROOT/tools/zig" >> "$list"; fi
while IFS= read -r path; do
    [ -n "$path" ] || continue
    rel=${path#"$ROOT"/}
    line=$(head -n 1 "$path" 2>/dev/null || true)
    case "$line" in
        '#!/bin/bash'* | '#!/usr/bin/env bash'* | '#!/usr/bin/env -S bash'*)
            if [ -z "$BASH_BIN" ]; then
                printf 'script_syntax: SKIP %s (bash not available)\n' "$rel"
                skipped=$((skipped + 1))
                continue
            fi
            if ! "$BASH_BIN" -n "$path"; then
                printf 'script_syntax: FAIL %s (bash -n)\n' "$rel" >&2
                failed=$((failed + 1))
                continue
            fi
            ;;
        *)
            if [ -z "$SH_BIN" ]; then
                printf 'script_syntax: SKIP %s (sh not available)\n' "$rel"
                skipped=$((skipped + 1))
                continue
            fi
            if ! "$SH_BIN" -n "$path"; then
                printf 'script_syntax: FAIL %s (sh -n)\n' "$rel" >&2
                failed=$((failed + 1))
                continue
            fi
            ;;
    esac
    checked=$((checked + 1))
done < "$list"
if [ "$failed" -ne 0 ]; then
    printf 'script_syntax: FAIL (%s checked, %s skipped, %s failed)\n' "$checked" "$skipped" "$failed" >&2
    exit 1
fi
printf 'script_syntax: PASS (%s checked, %s skipped)\n' "$checked" "$skipped"
