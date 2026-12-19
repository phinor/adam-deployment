#!/bin/bash
# Tests for lib/config.sh: load_config (deploy.sh's loader) and config_value.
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

# load <conf text> <command>: loads the text as deploy.conf in a fresh shell, then runs the command.
# Prints its output and errors; the shell's exit code is in $WORK/rc.
load ()
{
    printf '%s\n' "$1" > "$WORK/deploy.conf"
    bash -c 'source "$1/lib/config.sh"; load_config "$2"; eval "$3"' _ "$ROOT" "$WORK/deploy.conf" "$2" 2>&1
    echo $? > "$WORK/rc"
}

BASE='GITHUB_REPO="phinor/adam"
TOKEN_PATH="/home/x/.github_token"
APP_BASE_DIR="/var/www/adam"
KEEP_RELEASES=5
FPM_USER="www-data"'

# --- 1. An existing deploy.conf needs no edit ---
OUT=$(load "$BASE" 'echo "$WEB_DATA_DIR|$FPM_GROUP|$DEPLOY_LOG_FILE|$DEPLOY_BRANCH|${#BUGSNAG_API_KEY}"')
check "defaults fill the new keys" equals "$OUT" "/var/webdata|www-data|/var/log/deployment.log|main|32"
check "and it loads" equals "$(cat "$WORK/rc")" 0

OUT=$(load "$BASE
FPM_GROUP=web
BUGSNAG_API_KEY=" 'echo "$FPM_GROUP|[$BUGSNAG_API_KEY]"')
check "set keys win; an empty BugSnag key stays empty" equals "$OUT" "web|[]"

# --- 2. Required keys, with deploy.sh's messages ---
for key in GITHUB_REPO TOKEN_PATH FPM_USER APP_BASE_DIR; do
    OUT=$(load "$(grep -v "^$key=" <<< "$BASE")" 'echo loaded')
    check "missing $key stops it" equals "$(cat "$WORK/rc")" 1
    check "missing $key is named" equals "$OUT" "Error: $key is not set in deploy.conf."
done

OUT=$(bash -c 'source "$1/lib/config.sh"; load_config "$2"' _ "$ROOT" "$WORK/none.conf" 2>&1)
check "a missing file stops it" equals "$OUT" "Error: Configuration file not found at $WORK/none.conf"

# --- 3. KEEP_RELEASES ---
OUT=$(load "$(grep -v '^KEEP_RELEASES=' <<< "$BASE")" 'echo "$KEEP_RELEASES"')
check "missing KEEP_RELEASES is 5, with today's warning" equals "$OUT" $'Warning: KEEP_RELEASES is not set in deploy.conf - assuming 5.\n5'
OUT=$(load "$BASE
KEEP_RELEASES=1" 'echo "$KEEP_RELEASES"')
check "KEEP_RELEASES below 2 becomes 2, and still deploys" equals "$(tail -n 1 <<< "$OUT")|$(cat "$WORK/rc")" "2|0"
check "and says so" grep -q "at least 2" <<< "$OUT"

# --- 4. Only NAME=value lines run ---
OUT=$(load "$BASE
touch \"$WORK/ran\"" 'echo loaded')
check "other lines are not run" [ ! -e "$WORK/ran" ]

# --- 5. config_value ---
printf '%s\n' 'A="double"' "B='single'" 'C=bare' 'D="$(touch x)"' 'C=later' > "$WORK/v.conf"
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"
check "double quotes removed" equals "$(config_value "$WORK/v.conf" A)" "double"
check "single quotes removed" equals "$(config_value "$WORK/v.conf" B)" "single"
check "the last line wins" equals "$(config_value "$WORK/v.conf" C)" "later"
check "nothing is expanded" equals "$(config_value "$WORK/v.conf" D)" '$(touch x)'
if config_value "$WORK/v.conf" E > /dev/null; then fail "an absent key fails"; else pass "an absent key fails"; fi

echo
if [ "$FAILS" -gt 0 ]; then
    echo "$FAILS test(s) failed."
    exit 1
fi
echo "All tests passed."
