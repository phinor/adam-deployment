#!/bin/bash
# Tests for lib/common.sh. Works in a temporary folder only: needs no root, network or MySQL.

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

# fails <description> <command...>: passes when the command fails.
fails ()
{
    local description="$1"
    shift
    if "$@"; then fail "$description"; else pass "$description"; fi
}

equals () { [ "$1" = "$2" ]; }

# shellcheck disable=SC1091
source "$ROOT/lib/common.sh" 2> /dev/null || fail "lib/common.sh can be sourced"

# --- 1. generate_password ---
PW=$(generate_password)
check "password has 20 characters" equals "${#PW}" 20
check "password has an upper-case letter" grep -q '[A-Z]' <<< "$PW"
check "password has a symbol" grep -q '[!@^_-]' <<< "$PW"

# --- 2. log, warn, error_exit ---
export APP_BASE_DIR="$WORK/app"
unset LOG_FILE
log "hello default" > /dev/null
check "log writes to migrations/<script>.log by default" grep -q "hello default" "$APP_BASE_DIR/migrations/$(basename "$0" .sh).log"
LOG_FILE="$WORK/custom.log"
log "hello custom" > /dev/null
check "log honours LOG_FILE set later" grep -q "hello custom" "$WORK/custom.log"
OUT=$( (error_exit "it broke") 2>&1)
STATUS=$?
check "error_exit exits 1" equals "$STATUS" 1
check "error_exit says the message" grep -q "it broke" <<< "$OUT"
check "error_exit logs the message" grep -q "ERROR: it broke" "$WORK/custom.log"
warn "careful" 2>&1 | grep -q "careful"
check "warn prints the message" [ "${PIPESTATUS[0]}" -eq 0 ]

# --- 3. load_deploy_conf ---
mkdir -p "$WORK/conf"
echo 'APP_BASE_DIR="/srv/from-conf"' > "$WORK/conf/deploy.conf"
(
    unset APP_BASE_DIR
    DEPLOY_CONF_FILE="$WORK/conf/deploy.conf"
    load_deploy_conf
    echo "$APP_BASE_DIR|$CONFIGS_DIR|$LIVE_DIR|$DEPLOY_MUTEX"
) > "$WORK/conf.out"
check "load_deploy_conf reads deploy.conf" equals "$(cat "$WORK/conf.out")" "/srv/from-conf|/srv/from-conf/configs|/srv/from-conf/live|/srv/from-conf/deploy.mutex"
(
    APP_BASE_DIR="/srv/already"
    DEPLOY_CONF_FILE="$WORK/conf/deploy.conf"
    load_deploy_conf
    echo "$APP_BASE_DIR|$LIVE_DIR"
) > "$WORK/conf.out"
check "load_deploy_conf keeps APP_BASE_DIR when set" equals "$(cat "$WORK/conf.out")" "/srv/already|/srv/already/live"

# --- 4. adam ---
LIVE_DIR="$WORK/live"
ADAM_CMD="echo RAN" adam school.test schema:status --foo > "$WORK/adam.out"
check "adam appends --config=<domain>" equals "$(cat "$WORK/adam.out")" "RAN schema:status --foo --config=school.test"

# --- 5. ini_get ---
INI="$WORK/a.ini"
cat > "$INI" <<'INIEOF'
[database]
db_host = 10.0.0.5
db_pass = "p@ss$w=rd!^"
[settings]
settings[docrep_location]=/x/
settings [ dir_temp ] = /var/webdata/temp/a/
; comment = no
INIEOF
check "ini_get reads a spaced key" equals "$(ini_get "$INI" db_host)" "10.0.0.5"
check "ini_get strips one pair of quotes" equals "$(ini_get "$INI" db_pass)" 'p@ss$w=rd!^'
check "ini_get matches unspaced line by spaced key" equals "$(ini_get "$INI" 'settings [ docrep_location ]')" "/x/"
check "ini_get matches spaced line by unspaced key" equals "$(ini_get "$INI" 'settings[dir_temp]')" "/var/webdata/temp/a/"
fails "ini_get exits 1 when absent" ini_get "$INI" nothing
fails "ini_get ignores comments" ini_get "$INI" comment

# --- 6. ini_set ---
BEFORE=$(wc -l < "$INI")
ini_set "$INI" settings 'settings [ docrep_location ]' /y/
check "ini_set rewrites in place (same line count)" equals "$(wc -l < "$INI")" "$BEFORE"
check "ini_set value is read back" equals "$(ini_get "$INI" 'settings[docrep_location]')" "/y/"

for pass in 'a$b=c!d@e^f' 'sp ace' 'back\slash' '${notvar}x' '#hash' ''; do
    ini_set "$INI" database db_pass "$pass" 2> /dev/null
    GOT=$(ini_get "$INI" db_pass)
    if [ "${pass#*'${'}" != "$pass" ]; then
        # PHP would interpolate ${...}; refusal is the safe answer.
        check "ini_set refuses an interpolation sequence" equals "$GOT" "$LAST"
    else
        check "ini_set round-trips <$pass>" equals "$GOT" "$pass"
        LAST="$pass"
    fi
done

ini_set "$INI" database db_pass 'good$1' 2> /dev/null
cp "$INI" "$WORK/before.ini"
ini_set "$INI" database db_pass 'bad"quote' 2> /dev/null
check "a value with a double quote is refused" equals "$?" 1
check "the file is unchanged after a refusal" cmp -s "$INI" "$WORK/before.ini"
ini_set "$INI" database db_pass 'trailing\' 2> /dev/null
check "a value ending in a backslash is refused" equals "$?" 1
check "no temporary file is left behind" equals "$(ls "$WORK" | grep -c 'a.ini.tmp')" 0

ini_set "$INI" database db_port 3307
check "ini_set appends a new key" equals "$(ini_get "$INI" db_port)" 3307
check "the new key sits inside its section" equals "$(awk '/^\[/{s=$0} /^db_port/{print s}' "$INI")" "[database]"
ini_set "$INI" extra thing value
check "ini_set adds a missing section" equals "$(awk '/^\[/{s=$0} /^thing/{print s}' "$INI")" "[extra]"

chmod 640 "$INI"
ini_set "$INI" database db_host 10.0.0.9
check "ini_set keeps mode 640" equals "$(stat -c %a "$INI")" 640

# --- 7. is_local_db_host ---
check "localhost is local" is_local_db_host localhost
check "127.0.0.1 is local" is_local_db_host 127.0.0.1
check "::1 is local" is_local_db_host ::1
check "empty is local" is_local_db_host ""
check "the host's own name is local" is_local_db_host "$(hostname)"
fails "an unknown name is not local" is_local_db_host mysql1.invalid
fails "a foreign address is not local" is_local_db_host 203.0.113.9

# --- 8. state and step ---
COUNT_FILE="$WORK/count"
: > "$COUNT_FILE"
bump () { echo "$1" >> "$COUNT_FILE"; }
state_init school.test migrate
check "state_init makes a 0700 folder" equals "$(stat -c %a "$APP_BASE_DIR/migrations")" 700
step first bump one
step first bump one
check "step runs a function once across two calls" equals "$(wc -l < "$COUNT_FILE")" 1
step second bump two
check "a different step runs" equals "$(wc -l < "$COUNT_FILE")" 2
failing () { return 3; }
( step broken failing ) 2> /dev/null
check "a failing step is not recorded" equals "$(grep -c '^broken$' "$APP_BASE_DIR/migrations/school.test.migrate.state")" 0
state_reset
step first bump one
check "state_reset lets a step run again" equals "$(wc -l < "$COUNT_FILE")" 3

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES test(s) failed."
    exit 1
fi
echo "All tests passed."
