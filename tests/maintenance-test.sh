#!/bin/bash
# Tests for lib/maintenance.sh and its use in deploy.sh. Works in a temporary folder only.

HERE=$(dirname "$(readlink -f "$0")")
ROOT="$HERE/.."
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

FAILURES=0
fail () { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }
pass () { echo "ok:   $1"; }

# check <description> <command...>: passes when the command succeeds.
check ()
{
    local description="$1"
    shift
    if "$@"; then pass "$description"; else fail "$description"; fi
}

holds () { [ "$(cat "$1")" = "$2" ]; }

# shellcheck disable=SC1091
source "$ROOT/lib/maintenance.sh" 2> /dev/null || fail "lib/maintenance.sh can be sourced"

new_case ()
{
    BASE="$WORK/case-$RANDOM$RANDOM"
    FROM="$BASE/old"
    TO="$BASE/new"
    mkdir -p "$FROM" "$TO"
}

# --- 1. Locks are copied ---
new_case
echo "machine" > "$FROM/.maintenance"
echo "school-a" > "$FROM/.maintenance.a.adam.co.za"
echo "other" > "$FROM/readme.txt"
carry_maintenance_locks "$FROM" "$TO"
check "carry exits 0" [ $? -eq 0 ]
check "machine lock copied" holds "$TO/.maintenance" "machine"
check "school lock copied with its contents" holds "$TO/.maintenance.a.adam.co.za" "school-a"
check "other files not copied" [ ! -e "$TO/readme.txt" ]

# --- 2. Stale locks in the target are removed ---
new_case
echo "stale" > "$TO/.maintenance.b"
echo "stale" > "$TO/.maintenance"
echo "keep" > "$FROM/.maintenance.a"
echo "keep" > "$TO/other.txt"
carry_maintenance_locks "$FROM" "$TO"
check "stale school lock removed" [ ! -e "$TO/.maintenance.b" ]
check "stale machine lock removed" [ ! -e "$TO/.maintenance" ]
check "lock held by source kept" [ -f "$TO/.maintenance.a" ]
check "unrelated target file left" [ -f "$TO/other.txt" ]

# --- 3. Empty or missing source changes nothing ---
new_case
echo "x" > "$TO/.maintenance.b"
carry_maintenance_locks "" "$TO"
check "empty from argument exits 0" [ $? -eq 0 ]
check "empty from argument changes nothing" [ -f "$TO/.maintenance.b" ]
carry_maintenance_locks "$BASE/missing" "$TO"
check "missing from folder exits 0" [ $? -eq 0 ]
check "missing from folder changes nothing" [ -f "$TO/.maintenance.b" ]

# --- 4. deploy.sh uses it, in the right place ---
DEPLOY="$ROOT/deploy.sh"
SOURCE_LINE=$(grep -n 'lib/maintenance.sh' "$DEPLOY" | head -1 | cut -d: -f1)
CARRY_LINE=$(grep -n 'carry_maintenance_locks "\$RESOLVED_LIVE_PATH" "\$NEW_RELEASE_PATH"' "$DEPLOY" | head -1 | cut -d: -f1)
SYNC_CALLS=$(grep -c 'bash "\$SCRIPT_DIR/sync-configs.sh"' "$DEPLOY")
SECOND_SYNC=$(grep -n 'bash "\$SCRIPT_DIR/sync-configs.sh"' "$DEPLOY" | sed -n 2p | cut -d: -f1)
LN_LINE=$(grep -n 'ln -sfn' "$DEPLOY" | head -1 | cut -d: -f1)
check "deploy.sh sources lib/maintenance.sh" grep -q 'source "\$SCRIPT_DIR/lib/maintenance.sh"' "$DEPLOY"
check "deploy.sh calls carry_maintenance_locks" [ -n "$CARRY_LINE" ]
check "deploy.sh calls sync-configs.sh exactly twice" [ "$SYNC_CALLS" -eq 2 ]
check "call comes after the second sync-configs.sh" [ -n "$CARRY_LINE" ] && [ -n "$SECOND_SYNC" ] && [ "$CARRY_LINE" -gt "$SECOND_SYNC" ]
check "call comes before ln -sfn" [ -n "$CARRY_LINE" ] && [ -n "$LN_LINE" ] && [ "$CARRY_LINE" -lt "$LN_LINE" ]
check "source comes before the call" [ -n "$SOURCE_LINE" ] && [ -n "$CARRY_LINE" ] && [ "$SOURCE_LINE" -lt "$CARRY_LINE" ]

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES test(s) failed."
    exit 1
fi
echo "All tests passed."
