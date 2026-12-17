#!/bin/bash
# Tests for restore-school-backup.sh. Needs no root, network or MySQL: mysql and ADAM are fakes,
# and everything happens in a temporary folder.

HERE=$(dirname "$(readlink -f "$0")")
ROOT="$HERE/.."
SCRIPT="$ROOT/restore-school-backup.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

FAILURES=0
fail () { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }
pass () { echo "ok:   $1"; }

check ()
{
    local description="$1"
    shift
    if "$@"; then pass "$description"; else fail "$description"; fi
}

contains () { grep -qF -- "$2" "$1"; }
# lacks <file> <text>: the file does not hold the text (or does not exist).
lacks () { ! grep -qF -- "$2" "$1" 2> /dev/null; }

# in_order <n...>: each line number is above 0 and below the next, so check counts every comparison.
in_order ()
{
    local previous=0 n
    for n in "$@"; do
        [ "$n" -gt "$previous" ] || return 1
        previous="$n"
    done
}

# line_of <file> <text>: the number of the first line holding the text, or 0.
line_of ()
{
    local n
    n=$(grep -nF -- "$2" "$1" 2> /dev/null | head -n 1 | cut -d: -f1)
    echo "${n:-0}"
}

DOMAIN="test.adam.co.za"

# Fakes. Each call is written to order.log, so the tests can check what ran and in which order.
# mysql: answers the queries the script asks; with no -e it is the import, which reads the dump
# (and fails when FAKE_IMPORT_FAIL=1). FAKE_LOGIN_FAIL=1 refuses every login.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/mysql" <<'FAKE'
#!/bin/bash
if [ "$1" = "--version" ]; then echo "mysql  Ver 8.0.0"; exit 0; fi
if [ "${FAKE_LOGIN_FAIL:-0}" = "1" ]; then
    echo "ERROR 1045 (28000): Access denied for user 'x'@'localhost'" >&2
    exit 1
fi
query=""
while [ $# -gt 0 ]; do [ "$1" = "-e" ] && query="$2"; shift; done
case "$query" in
    "")
        cat > "$FAKE_LOG_DIR/imported.sql"
        echo "import" >> "$FAKE_LOG_DIR/order.log"
        [ "${FAKE_IMPORT_FAIL:-0}" = "1" ] && exit 1
        ;;
    "SELECT 1") ;;
    *PROCESSLIST*) echo "drain" >> "$FAKE_LOG_DIR/order.log"; echo "0" ;;
    *"SELECT queue_id"*) echo "| 7 | Year-end roll-over | processing |" ;;
    *"UPDATE queue_work"*) echo "finish jobs: $query" >> "$FAKE_LOG_DIR/order.log" ;;
    *"COUNT(*) FROM messages"*) echo "${FAKE_PENDING:-0}" ;;
    *"UPDATE messages"*) echo "pause messages: $query" >> "$FAKE_LOG_DIR/order.log" ;;
esac
exit 0
FAKE
cat > "$WORK/bin/fake-adam" <<'FAKE'
#!/bin/bash
echo "adam $*" >> "$FAKE_LOG_DIR/order.log"
case "$1" in
    maintenance:enable) [ "${FAKE_ENABLE_FAIL:-0}" = "1" ] && exit 1 ;;
    schema:status) echo "Schema is up to date" ;;
esac
exit 0
FAKE
chmod +x "$WORK/bin/"*

# new_case: a fresh APP_BASE_DIR with a configuration, the deploy mutex and a full dump.
new_case ()
{
    BASE="$WORK/case-$RANDOM$RANDOM"
    mkdir -p "$BASE/configs" "$BASE/live/database"
    cat > "$BASE/configs/config.$DOMAIN.ini" <<INI
[database]
db_host = "localhost"
db_name = "school_db"
db_user = "school_user"
db_pass = "secret"
settings[dir_temp] = "/nonexistent/"
INI
    : > "$BASE/deploy.mutex"
    echo "abc1234" > "$BASE/current.txt"
    DUMP="$BASE/backup.sql"
    cat > "$DUMP" <<'SQL'
-- MySQL dump 10.13  Distrib 8.0.0, for Linux (x86_64)
--
-- Host: localhost    Database: school_db
-- ------------------------------------------------------
DROP TABLE IF EXISTS `pupils`;
CREATE TABLE `pupils` (`pupil_id` int);
DROP TABLE IF EXISTS `queue_work`;
CREATE TABLE `queue_work` (`queue_id` int);
SQL
    export FAKE_LOG_DIR="$BASE"
}

# run_script <args...>: runs the script with $INPUT as its answer; output in $OUT, status in $STATUS.
run_script ()
{
    OUT="$BASE/out.txt"
    printf '%s\n' "${INPUT:-}" > "$BASE/input.txt"
    APP_BASE_DIR="$BASE" ADAM_CMD="$WORK/bin/fake-adam" MOVE_ALLOW_NON_ROOT=1 \
        MIGRATE_POLL_SECONDS=1 MIGRATE_DRAIN_GRACE_SECONDS=0 MIGRATE_DRAIN_WAIT_SECONDS=1 \
        MYSQL_INPUT="$BASE/input.txt" PATH="$WORK/bin:$PATH" \
        bash "$SCRIPT" "$@" > "$OUT" 2>&1 < /dev/null
    STATUS=$?
}

# --- 1. Arguments ---
new_case
run_script "$DOMAIN"
check "missing dump exits 2" [ "$STATUS" -eq 2 ]
check "missing dump prints usage" contains "$OUT" "Usage"

run_script "$DOMAIN" "$DUMP" --bogus
check "unknown option exits 2" [ "$STATUS" -eq 2 ]

# --- 2. Not root ---
if [ "$(id -u)" -ne 0 ]; then
    new_case
    OUT="$BASE/out.txt"
    APP_BASE_DIR="$BASE" ADAM_CMD="$WORK/bin/fake-adam" bash "$SCRIPT" "$DOMAIN" "$DUMP" > "$OUT" 2>&1 < /dev/null
    STATUS=$?
    check "non-root exits 1" [ "$STATUS" -eq 1 ]
    check "non-root says root is needed" contains "$OUT" "root"
fi

# --- 3. Refused dumps ---
new_case
echo "PK" > "$BASE/backup.zip"
run_script "$DOMAIN" "$BASE/backup.zip" --yes
check "a zip exits 1" [ "$STATUS" -eq 1 ]
check "a zip is explained as encrypted" contains "$OUT" "AES-256"
check "a zip closes nothing" lacks "$BASE/order.log" "maintenance:enable"

new_case
sed -i '/^DROP TABLE/d' "$DUMP"
run_script "$DOMAIN" "$DUMP" --yes
check "a dump without DROP TABLE exits 1" [ "$STATUS" -eq 1 ]
check "a dump without DROP TABLE says why" contains "$OUT" "no DROP TABLE"
check "a dump without DROP TABLE closes nothing" lacks "$BASE/order.log" "maintenance:enable"

new_case
echo "not gzip" > "$BASE/backup.sql.gz"
run_script "$DOMAIN" "$BASE/backup.sql.gz" --yes
check "a broken .gz exits 1" [ "$STATUS" -eq 1 ]
check "a broken .gz names gzip" contains "$OUT" "gzip"

new_case
run_script "$DOMAIN" "$BASE/missing.sql" --yes
check "an unreadable dump exits 1" [ "$STATUS" -eq 1 ]

# --- 4. Missing configuration and failed login ---
new_case
rm "$BASE/configs/config.$DOMAIN.ini"
run_script "$DOMAIN" "$DUMP" --yes
check "missing configuration exits 1" [ "$STATUS" -eq 1 ]
check "missing configuration names the file" contains "$OUT" "config.$DOMAIN.ini"

new_case
FAKE_LOGIN_FAIL=1 run_script "$DOMAIN" "$DUMP" --yes
check "a failed login exits 1" [ "$STATUS" -eq 1 ]
check "a failed login closes nothing" lacks "$BASE/order.log" "maintenance:enable"
check "a failed login does not print the password" bash -c '! grep -q secret "$1"' _ "$OUT"

# --- 5. The confirmation ---
new_case
INPUT="no" run_script "$DOMAIN" "$DUMP"
check "an answer other than yes exits 1" [ "$STATUS" -eq 1 ]
check "an answer other than yes says nothing changed" contains "$OUT" "Nothing was changed"
check "an answer other than yes closes nothing" lacks "$BASE/order.log" "maintenance:enable"
check "an answer other than yes imports nothing" [ ! -f "$BASE/imported.sql" ]

new_case
sed -i 's/Database: school_db/Database: other_db/' "$DUMP"
run_script "$DOMAIN" "$DUMP" --yes
check "another school's dump asks even with --yes" [ "$STATUS" -eq 1 ]
check "another school's dump is named in a warning" contains "$OUT" "other_db"
check "another school's dump imports nothing unconfirmed" [ ! -f "$BASE/imported.sql" ]

# with_messages: adds the messages table to the dump, as only a messaging backup has it.
with_messages ()
{
    printf '%s\n' 'DROP TABLE IF EXISTS `messages`;' 'CREATE TABLE `messages` (`message_id` int);' >> "$DUMP"
}

# --- 6. The whole restore ---
new_case
with_messages
INPUT="yes" FAKE_PENDING=3 run_script "$DOMAIN" "$DUMP"
LOG="$BASE/order.log"
check "a restore completes" [ "$STATUS" -eq 0 ]
check "the dump reaches mysql" cmp -s "$DUMP" "$BASE/imported.sql"
ENABLE=$(line_of "$LOG" "maintenance:enable")
DRAIN=$(line_of "$LOG" "drain")
IMPORT=$(line_of "$LOG" "import")
JOBS=$(line_of "$LOG" "finish jobs")
PAUSE=$(line_of "$LOG" "pause messages")
MIGRATE=$(line_of "$LOG" "schema:migrate")
REFRESH=$(line_of "$LOG" "schema:refresh")
STATUS_LINE=$(line_of "$LOG" "schema:status")
DISABLE=$(line_of "$LOG" "maintenance:disable")
HEALTH=$(line_of "$LOG" "health:check")
check "the school is closed before the import" in_order "$ENABLE" "$IMPORT"
check "requests are drained before the import" in_order "$ENABLE" "$DRAIN" "$IMPORT"
check "queued jobs are finished after the import" [ "$JOBS" -gt "$IMPORT" ]
check "the jobs' result names the restore" contains "$LOG" "Stopped by a backup restore on"
check "unsent messages are paused after the import" [ "$PAUSE" -gt "$IMPORT" ]
check "the pause covers 'No' and 'Processing'" contains "$LOG" "message_sent IN ('No', 'Processing')"
check "migrations run after the import" [ "$MIGRATE" -gt "$PAUSE" ]
check "schema:refresh runs after the migrations" [ "$REFRESH" -gt "$MIGRATE" ]
check "the school is opened after schema:refresh and schema:status" in_order "$REFRESH" "$STATUS_LINE" "$DISABLE"
check "the health check runs after opening" [ "$HEALTH" -gt "$DISABLE" ]
check "ADAM is run for the school" contains "$LOG" "--config=$DOMAIN"
check "the paused messages are reported" contains "$OUT" "3 message(s) were paused"
check "the report says where to release them" contains "$OUT" "/admin/messaging/queue"
check "the release is shown" contains "$OUT" "abc1234"
check "the dump's table count is shown" contains "$OUT" "the dump holds 3 table(s)"
check "the summary says other tables keep their contents" contains "$OUT" "Tables not in the dump keep their current contents"

# A normal backup has no messages table: the messages waiting now are today's, and stay queued.
new_case
INPUT="yes" FAKE_PENDING=3 run_script "$DOMAIN" "$DUMP"
check "no messages table: the restore completes" [ "$STATUS" -eq 0 ]
check "no messages table: no message is paused" lacks "$BASE/order.log" "pause messages"
check "no messages table: nothing is reported as paused" lacks "$OUT" "were paused"
check "no messages table: says why messages are left alone" contains "$OUT" "holds no messages table"
check "no messages table: the queued jobs are still finished" contains "$BASE/order.log" "finish jobs"

# A dump without queue_work leaves today's queued jobs alone.
new_case
sed -i '/queue_work/d' "$DUMP"
run_script "$DOMAIN" "$DUMP" --yes
check "no queue_work table: the restore completes" [ "$STATUS" -eq 0 ]
check "no queue_work table: no job is finished" lacks "$BASE/order.log" "finish jobs"
check "no queue_work table: says why the jobs are left alone" contains "$OUT" "holds no queue_work table"

# A gzipped dump is read through zcat.
new_case
gzip -k "$DUMP"
run_script "$DOMAIN" "$DUMP.gz" --yes
check "a gzipped restore completes" [ "$STATUS" -eq 0 ]
check "a gzipped dump reaches mysql uncompressed" cmp -s "$DUMP" "$BASE/imported.sql"

# A configuration named by the first label only, as ADAM also accepts.
new_case
mv "$BASE/configs/config.$DOMAIN.ini" "$BASE/configs/config.test.ini"
run_script "$DOMAIN" "$DUMP" --yes
check "a short configuration name: completes" [ "$STATUS" -eq 0 ]
check "a short configuration name: ADAM gets that name" contains "$BASE/order.log" "maintenance:enable Restoring a backup --config=test"

# --- 7. A close that fails says nothing changed, not CLOSED ---
new_case
FAKE_ENABLE_FAIL=1 run_script "$DOMAIN" "$DUMP" --yes
check "a failed close exits 1" [ "$STATUS" -eq 1 ]
check "a failed close says nothing was changed" contains "$OUT" "Nothing was changed"
check "a failed close does not claim the school is CLOSED" lacks "$OUT" "is CLOSED"
check "a failed close imports nothing" [ ! -f "$BASE/imported.sql" ]

# --- 8. A failing import leaves the school closed ---
new_case
FAKE_IMPORT_FAIL=1 run_script "$DOMAIN" "$DUMP" --yes
check "a failed import exits non-zero" [ "$STATUS" -ne 0 ]
check "a failed import says the school is CLOSED" contains "$OUT" "is CLOSED"
check "a failed import says to run the same command" contains "$OUT" "run the same command again"
check "a failed import does not open the school" lacks "$BASE/order.log" "maintenance:disable"
check "a failed import runs no migration" lacks "$BASE/order.log" "schema:migrate"
unset FAKE_LOG_DIR

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES test(s) failed."
    exit 1
fi
echo "All tests passed."
