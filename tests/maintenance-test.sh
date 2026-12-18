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

# --- 3b. The same release on both sides (current.txt stale) is left alone ---
new_case
echo "school-a" > "$FROM/.maintenance.a"
carry_maintenance_locks "$FROM" "$FROM"
check "carry onto the same folder exits 0" [ $? -eq 0 ]
check "carry onto the same folder keeps the lock" holds "$FROM/.maintenance.a" "school-a"
ln -s "$FROM" "$BASE/live"
carry_maintenance_locks "$BASE/live" "$FROM"
check "carry through a link to the same folder exits 0" [ $? -eq 0 ]
check "carry through a link keeps the lock" holds "$FROM/.maintenance.a" "school-a"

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
if [ -n "$CARRY_LINE" ] && [ -n "$SECOND_SYNC" ] && [ "$CARRY_LINE" -gt "$SECOND_SYNC" ]; then pass "call comes after the second sync-configs.sh"; else fail "call comes after the second sync-configs.sh"; fi
if [ -n "$CARRY_LINE" ] && [ -n "$LN_LINE" ] && [ "$CARRY_LINE" -lt "$LN_LINE" ]; then pass "call comes before ln -sfn"; else fail "call comes before ln -sfn"; fi
if [ -n "$SOURCE_LINE" ] && [ -n "$CARRY_LINE" ] && [ "$SOURCE_LINE" -lt "$CARRY_LINE" ]; then pass "source comes before the call"; else fail "source comes before the call"; fi

# --- 5. Closing and opening a school ---
# shellcheck disable=SC1091
source "$ROOT/lib/common.sh" 2> /dev/null || fail "lib/common.sh can be sourced"

BG_PIDS=""
# shellcheck disable=SC2154 # p is the loop variable inside the trap
trap 'for p in $BG_PIDS; do kill "$p" 2> /dev/null; done; rm -rf "$WORK"' EXIT
background () { "$@" > /dev/null 2>&1 & BG_PIDS="$BG_PIDS $!"; LAST_PID=$!; }

new_school ()
{
    APP_BASE_DIR="$WORK/app-$RANDOM$RANDOM"
    CONFIGS_DIR="$APP_BASE_DIR/configs"
    LIVE_DIR="$APP_BASE_DIR/live"
    DEPLOY_MUTEX="$APP_BASE_DIR/deploy.mutex"
    LOG_FILE="$APP_BASE_DIR/test.log"
    TEMP_DIR="$APP_BASE_DIR/temp/"
    mkdir -p "$CONFIGS_DIR" "$LIVE_DIR/database" "$TEMP_DIR"
    : > "$DEPLOY_MUTEX"
    cat > "$CONFIGS_DIR/config.x.test.ini" <<INI
[settings]
settings [ dir_temp ] = "$TEMP_DIR"
[database]
db_name = "adam_x"
INI
    CALLS="$APP_BASE_DIR/calls"
    FAKE="$APP_BASE_DIR/fake-adam"
    printf '#!/bin/bash\necho "$*" >> "%s"\n' "$CALLS" > "$FAKE"
    chmod +x "$FAKE"
    export ADAM_CMD="$FAKE" MIGRATE_POLL_SECONDS=1 MIGRATE_WAIT_SECONDS=2
}

new_school
school_close x.test "Moving server" > /dev/null 2>&1
check "close exits 0 when nothing runs" [ $? -eq 0 ]
check "close calls maintenance:enable with reason and --config" grep -qx 'maintenance:enable Moving server --config=x.test' "$CALLS"
school_open x.test > /dev/null 2>&1
check "open calls maintenance:disable" grep -qx 'maintenance:disable --config=x.test' "$CALLS"

new_school
queue_worker_idle x.test
check "queue idle when the lock file is missing" [ $? -eq 0 ]
touch "$TEMP_DIR/queue-worker-adam_x.lock"
queue_worker_idle x.test
check "queue idle when nobody holds the lock" [ $? -eq 0 ]
background flock "$TEMP_DIR/queue-worker-adam_x.lock" sleep 30
sleep 0.5
queue_worker_idle x.test
check "queue not idle while the lock is held" [ $? -ne 0 ]
kill "$LAST_PID" 2> /dev/null

new_school
touch "$TEMP_DIR/queue-worker-adam_x.lock"
background flock "$TEMP_DIR/queue-worker-adam_x.lock" sleep 2
HOLDER=$LAST_PID
sleep 0.3
export MIGRATE_WAIT_SECONDS=20
START=$(date +%s)
school_close x.test "Moving" > /dev/null 2>&1
RC=$?
ELAPSED=$(( $(date +%s) - START ))
if [ "$RC" -eq 0 ] && [ "$ELAPSED" -ge 1 ] && [ "$ELAPSED" -lt 15 ]; then pass "close waits for the queue worker, then succeeds"; else fail "close waits for the queue worker, then succeeds"; fi
kill "$HOLDER" 2> /dev/null

new_school
background bash -c 'exec -a "php cron.php --config=x.test" sleep 30'
CRON=$LAST_PID
sleep 0.5
cron_idle x.test
check "cron not idle while a cron run exists" [ $? -ne 0 ]
OUT=$(school_close x.test "Moving" 2>&1)
RC=$?
check "close fails when cron outlasts the wait" [ "$RC" -eq 1 ]
check "close names what still runs" grep -qi 'cron' <<< "$OUT"
check "school stays closed after the failure" grep -q 'maintenance:enable' "$CALLS"
check "close does not call maintenance:disable" bash -c "! grep -q maintenance:disable '$CALLS'"
kill "$CRON" 2> /dev/null
sleep 0.3
cron_idle x.test
check "cron idle once the run ends" [ $? -eq 0 ]

new_school
background flock "$DEPLOY_MUTEX" sleep 2
HOLDER=$LAST_PID
sleep 0.3
export MIGRATE_WAIT_SECONDS=10
( school_close x.test "Moving" > /dev/null 2>&1 ) &
CLOSER=$!
BG_PIDS="$BG_PIDS $CLOSER"
sleep 1
check "close blocks while deploy.mutex is held" [ ! -s "$CALLS" ]
wait "$CLOSER"
check "close proceeds once deploy.mutex is released" grep -q 'maintenance:enable' "$CALLS"
kill "$HOLDER" 2> /dev/null

# --- deploy.mutex is never created, and a missing one refuses the close ---
new_school
rm -f "$DEPLOY_MUTEX"
OUT=$(school_close x.test "Moving" 2>&1)
check "close fails without deploy.mutex" [ $? -eq 1 ]
check "close says deploy.mutex is missing" grep -q 'deploy.mutex does not exist' <<< "$OUT"
check "close does not create deploy.mutex" [ ! -e "$DEPLOY_MUTEX" ]
check "close does not close the school without the mutex" [ ! -s "$CALLS" ]

# --- a planted link at deploy.mutex is opened for reading only, never truncated ---
new_school
echo "precious" > "$APP_BASE_DIR/precious"
rm -f "$DEPLOY_MUTEX"
ln -s "$APP_BASE_DIR/precious" "$DEPLOY_MUTEX"
school_close x.test "Moving" > /dev/null 2>&1
check "close through a linked mutex leaves its target's contents" holds "$APP_BASE_DIR/precious" "precious"

# --- a configuration without dir_temp is reported as such, not as a running queue worker ---
new_school
sed -i '/dir_temp/d' "$CONFIGS_DIR/config.x.test.ini"
OUT=$(school_close x.test "Moving" 2>&1)
check "close fails when dir_temp cannot be read" [ $? -eq 1 ]
check "close names dir_temp" grep -q 'dir_temp' <<< "$OUT"
check "close does not blame a running queue worker" bash -c '! grep -q "is still running" <<< "$1"' _ "$OUT"

new_school
cat > "$LIVE_DIR/database/db_mirrors.php" <<'PHP'
<?php
$m = static function (string $g) { return new DatabaseMirror ("adam_stpeters_ap"); };
return [
    "adam_stpeters_girls" => $m ("2"),
    "adam_stpeters_boys"  => $m ("1"),
];
PHP
mirrored_database adam_stpeters_ap
check "mirrored_database finds a source database" [ $? -eq 0 ]
mirrored_database adam_stpeters_girls
check "mirrored_database finds a child database" [ $? -eq 0 ]
mirrored_database adam_other
check "mirrored_database refuses an unlisted database" [ $? -eq 1 ]
mirrored_database adam_stpeters
check "mirrored_database needs the whole name" [ $? -eq 1 ]

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES test(s) failed."
    exit 1
fi
echo "All tests passed."
