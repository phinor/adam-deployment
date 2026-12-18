#!/bin/bash
# Tests for lib/clone.sh against a local bare repository standing in for origin: a stale clone is
# reported and left alone, and the clone follows DEPLOY_BRANCH.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
FAILS=0

pass () { echo "ok:   $1"; }
fail () { echo "FAIL: $1"; FAILS=$((FAILS + 1)); }
check ()
{
    local description="$1"
    shift
    if "$@"; then pass "$description"; else fail "$description"; fi
}
equals () { [ "$1" = "$2" ]; }
contains () { grep -qF -- "$2" <<< "$1"; }

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_GLOBAL=/dev/null

# shellcheck source=lib/status.sh
source "$ROOT/lib/status.sh"
# shellcheck source=lib/report.sh
source "$ROOT/lib/report.sh"
# shellcheck source=lib/clone.sh
source "$ROOT/lib/clone.sh"

# Reports go nowhere; what would have been sent is recorded by replacing report_failure.
report_failure () { echo "$1|$2|$3" >> "$WORK/reports"; }
reported () { cat "$WORK/reports" 2> /dev/null; }

# A fresh origin with main and canary, and a clone of it on main.
new_case ()
{
    rm -rf "$WORK/origin.git" "$WORK/seed" "$WORK/clone" "$WORK/reports" "$WORK/base"
    mkdir -p "$WORK/base"
    APP_BASE_DIR="$WORK/base"
    git init -q --bare -b main "$WORK/origin.git"
    git init -q -b main "$WORK/seed"
    echo one > "$WORK/seed/deploy.sh"
    git -C "$WORK/seed" add deploy.sh
    git -C "$WORK/seed" commit -q -m one
    git -C "$WORK/seed" push -q "$WORK/origin.git" main
    git -C "$WORK/seed" push -q "$WORK/origin.git" main:canary
    git clone -q "$WORK/origin.git" "$WORK/clone"
    SCRIPT_DIR="$WORK/clone"
}

branch () { git -C "$WORK/clone" symbolic-ref --short HEAD; }

# --- 1. Already on DEPLOY_BRANCH: nothing happens ---
new_case
DEPLOY_BRANCH=main
OUT=$(check_clone && follow_deploy_branch)
check "on the branch: silent" equals "$OUT" ""
check "on the branch: stays" equals "$(branch)" "main"
check "on the branch: nothing reported" equals "$(reported)" ""

# --- 2. Another branch that exists: switched, for the next run ---
DEPLOY_BRANCH=canary
OUT=$(check_clone && follow_deploy_branch)
check "canary: switched" equals "$(branch)" "canary"
check "canary: tracks origin" equals "$(git -C "$WORK/clone" rev-parse --abbrev-ref '@{upstream}')" "origin/canary"
check "canary: says scripts run from the next run" contains "$OUT" "Its scripts run from the next run."
DEPLOY_BRANCH=main
check_clone > /dev/null && follow_deploy_branch > /dev/null
check "back to main" equals "$(branch)" "main"

# --- 3. A branch origin does not have: nothing switched, reported ---
DEPLOY_BRANCH=nosuch
OUT=$(check_clone && follow_deploy_branch)
check "unknown branch: stays" equals "$(branch)" "main"
check "unknown branch: warns" contains "$OUT" "origin has no such branch"
check "unknown branch: reported" contains "$(reported)" "DeploymentUnknownBranch|follow DEPLOY_BRANCH|"

# --- 4. Local changes: stale, reported, never switched ---
new_case
echo edited >> "$WORK/clone/deploy.sh"
DEPLOY_BRANCH=canary
if check_clone > "$WORK/out"; then fail "local changes: check_clone fails"; else pass "local changes: check_clone fails"; fi
check "local changes: warns" contains "$(cat "$WORK/out")" "are stale: it has local changes: M deploy.sh"
check "local changes: reported" contains "$(reported)" "DeploymentStaleClone|git pull|"
check "local changes: not switched" equals "$(branch)" "main"

# --- 5. Behind origin (git pull fetched but could not merge): stale ---
new_case
echo two > "$WORK/seed/deploy.sh"
git -C "$WORK/seed" commit -q -am two
git -C "$WORK/seed" push -q "$WORK/origin.git" main
git -C "$WORK/clone" fetch -q
DEPLOY_BRANCH=main
if check_clone > "$WORK/out"; then fail "behind: check_clone fails"; else pass "behind: check_clone fails"; fi
check "behind: says how far" contains "$(cat "$WORK/out")" "it is 1 commit(s) behind origin/main"

# --- 6. Not a git clone: nothing to check ---
SCRIPT_DIR="$WORK/base"
check "not a clone: check_clone passes" check_clone
check "not a clone: follow_deploy_branch does nothing" equals "$(follow_deploy_branch)" ""

echo
if [ "$FAILS" -gt 0 ]; then
    echo "$FAILS test(s) failed."
    exit 1
fi
echo "All tests passed."
