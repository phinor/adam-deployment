#!/bin/bash
# Tests for move-database.sh: argument handling and refusals only. Needs no root, network or
# MySQL; everything happens in a temporary folder.

HERE=$(dirname "$(readlink -f "$0")")
ROOT="$HERE/.."
SCRIPT="$ROOT/move-database.sh"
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

DOMAIN="test.adam.co.za"

# A fake ADAM: "help" prints the text in $FAKE_HELP; anything else succeeds silently.
cat > "$WORK/fake-adam" <<'FAKE'
#!/bin/bash
if [ "$1" = "help" ]; then cat "$FAKE_HELP"; fi
exit 0
FAKE
chmod +x "$WORK/fake-adam"

# A fake mysql that always refuses, so the script stops at the source login.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/mysql" <<'FAKE'
#!/bin/bash
if [ "$1" = "--version" ]; then echo "mysql  Ver 8.0.0"; exit 0; fi
echo "ERROR 1045 (28000): Access denied for user 'x'@'localhost'" >&2
exit 1
FAKE
chmod +x "$WORK/bin/mysql"

echo "move-database.sh schema:refresh  Rebuild views" > "$WORK/help-good"
echo "something else" > "$WORK/help-bad"

# new_case [db_host] [db_name]: a fresh APP_BASE_DIR with a configuration.
new_case ()
{
    BASE="$WORK/case-$RANDOM$RANDOM"
    mkdir -p "$BASE/configs" "$BASE/live/database"
    cat > "$BASE/configs/config.$DOMAIN.ini" <<INI
[database]
db_host = "${1:-localhost}"
db_name = "${2:-school_db}"
db_user = "school_user"
db_pass = "secret"
INI
}

# run_script <args...>: runs the script, output in $OUT, status in $STATUS.
run_script ()
{
    OUT="$BASE/out.txt"
    APP_BASE_DIR="$BASE" ADAM_CMD="$WORK/fake-adam" FAKE_HELP="${FAKE_HELP:-$WORK/help-good}" \
        MOVE_ALLOW_NON_ROOT=1 PATH="$WORK/bin:$PATH" \
        bash "$SCRIPT" "$@" > "$OUT" 2>&1 < /dev/null
    STATUS=$?
}

# --- 1. Arguments ---
new_case
run_script "$DOMAIN" mysql1 --bogus
check "unknown option exits 2" [ "$STATUS" -eq 2 ]
check "unknown option prints usage" contains "$OUT" "Usage"
check "usage advises tmux" contains "$OUT" "tmux"

run_script "$DOMAIN"
check "missing server exits 2" [ "$STATUS" -eq 2 ]

run_script "$DOMAIN" mysql1 --name "bad name;"
check "invalid --name exits 2" [ "$STATUS" -eq 2 ]

# --- 2. Not root ---
if [ "$(id -u)" -ne 0 ]; then
    new_case
    OUT="$BASE/out.txt"
    APP_BASE_DIR="$BASE" ADAM_CMD="$WORK/fake-adam" bash "$SCRIPT" "$DOMAIN" mysql1 > "$OUT" 2>&1 < /dev/null
    STATUS=$?
    check "non-root exits 1" [ "$STATUS" -eq 1 ]
    check "non-root says root is needed" contains "$OUT" "root"
fi

# --- 3. Missing configuration ---
new_case
rm "$BASE/configs/config.$DOMAIN.ini"
run_script "$DOMAIN" mysql1
check "missing configuration exits 1" [ "$STATUS" -eq 1 ]
check "missing configuration names the file" contains "$OUT" "config.$DOMAIN.ini"

# --- 4. Database not local ---
new_case mysql1.invalid
run_script "$DOMAIN" mysql1
check "remote database exits 1" [ "$STATUS" -eq 1 ]
check "remote database says not local" contains "$OUT" "not local"

# --- 5. Mirrored database ---
new_case localhost school_db
echo '<?php return ["school_db" => ["other_db"]];' > "$BASE/live/database/db_mirrors.php"
run_script "$DOMAIN" mysql1
check "mirrored database exits 1" [ "$STATUS" -eq 1 ]
check "mirrored database names mirroring" contains "$OUT" "mirror"

# --- 6. ADAM release without schema:refresh ---
new_case
FAKE_HELP="$WORK/help-bad" run_script "$DOMAIN" mysql1
check "old ADAM exits 1" [ "$STATUS" -eq 1 ]
check "old ADAM names schema:refresh" contains "$OUT" "schema:refresh"

# --- 7. Checks pass, then the source login fails ---
new_case
run_script "$DOMAIN" mysql1
check "reaches the source login and exits 1" [ "$STATUS" -eq 1 ]
check "names the source database login" contains "$OUT" "source database"
check "leaves no password file" [ -z "$(ls "$BASE/migrations" 2> /dev/null | grep password)" ]
check "does not print the source password" bash -c '! grep -q secret "$1"' _ "$OUT"

# --- 8. A re-run closes the school again and copies again ---
# Fakes: ADAM logs its arguments; mysql answers the few queries the steps ask; mysqldump logs
# its call (and fails when FAKE_DUMP_FAIL=1).
mkdir -p "$WORK/rbin"
cat > "$WORK/rbin/mysql" <<'FAKE'
#!/bin/bash
if [ "$1" = "--version" ]; then echo "mysql  Ver 8.0.0"; exit 0; fi
query=""
while [ $# -gt 0 ]; do [ "$1" = "-e" ] && query="$2"; shift; done
[ -t 0 ] || cat > /dev/null
case "$query" in
    *VERSION*) echo "8.0.0" ;;
    *PROCESSLIST*) echo "drain" >> "$FAKE_LOG_DIR/order.log"; echo "${FAKE_BUSY_REQUESTS:-0}" ;;
    *information_schema*) echo "t1" ;;
    *COUNT*) echo "1" ;;
esac
exit 0
FAKE
cat > "$WORK/rbin/mysqldump" <<'FAKE'
#!/bin/bash
if [ "$1" = "--help" ]; then exit 0; fi
echo "dump $*" >> "$FAKE_LOG_DIR/dump.log"
echo "dump" >> "$FAKE_LOG_DIR/order.log"
[ "${FAKE_DUMP_FAIL:-0}" = "1" ] && exit 1
exit 0
FAKE
cat > "$WORK/rbin/fake-adam-log" <<'FAKE'
#!/bin/bash
echo "$*" >> "$FAKE_LOG_DIR/adam.log"
case "$1" in
    help) echo "schema:refresh" ;;
    schema:status) echo "Schema is up to date" ;;
esac
exit 0
FAKE
chmod +x "$WORK/rbin/"*

# rerun_case: a configuration, and a state file from an earlier run that got as far as the copy.
rerun_case ()
{
    new_case
    echo 'settings[dir_temp] = "/nonexistent/"' >> "$BASE/configs/config.$DOMAIN.ini"
    mkdir -p "$BASE/migrations"
    : > "$BASE/deploy.mutex"
    printf 'create\nclose\ncopy\n' > "$BASE/migrations/$DOMAIN.move-database.state"
    chmod 640 "$BASE/configs/config.$DOMAIN.ini"
    export FAKE_LOG_DIR="$BASE"
    rm -f "$BASE/dump.log" "$BASE/adam.log" "$BASE/order.log"
}

rerun ()
{
    OUT="$BASE/out.txt"
    APP_BASE_DIR="$BASE" ADAM_CMD="$WORK/rbin/fake-adam-log" MOVE_ALLOW_NON_ROOT=1 \
        MIGRATE_POLL_SECONDS=1 MIGRATE_DRAIN_GRACE_SECONDS=0 MIGRATE_DRAIN_WAIT_SECONDS=1 \
        PATH="$WORK/rbin:$PATH" \
        bash "$SCRIPT" "$DOMAIN" mysql1 > "$OUT" 2>&1 < /dev/null
    STATUS=$?
}

rerun_case
rerun
check "re-run completes" [ "$STATUS" -eq 0 ]
check "re-run closes the school again" contains "$BASE/adam.log" "maintenance:enable"
check "re-run dumps again despite a recorded copy" [ -f "$BASE/dump.log" ]
check "re-run opens the school" contains "$BASE/adam.log" "maintenance:disable"
if [ "$(head -n 1 "$BASE/order.log")" = "drain" ] && contains "$BASE/order.log" "dump"; then pass "requests are drained before the dump"; else fail "requests are drained before the dump"; fi
check "the dump is in utf8mb4" contains "$BASE/dump.log" "--default-character-set=utf8mb4"
CONF="$BASE/configs/config.$DOMAIN.ini"
check "the configuration points at the target" contains "$CONF" 'db_host = "mysql1"'
check "the configuration keeps its mode" [ "$(stat -c %a "$CONF")" = "640" ]
if [ -f "$CONF" ] && [ ! -L "$CONF" ]; then pass "the configuration is a file, not a link"; else fail "the configuration is a file, not a link"; fi
check "nothing is created in configs/replaced" [ ! -e "$BASE/configs/replaced" ]
check "nothing is left behind in configs" [ "$(ls -A "$BASE/configs")" = "config.$DOMAIN.ini" ]
KEPT=$(ls "$BASE/migrations/" | grep "^$DOMAIN.config.ini." | head -n 1)
check "the old configuration is kept in the move's own folder" [ -n "$KEPT" ]
if [ -n "$KEPT" ] && [ "$(stat -c %a "$BASE/migrations/$KEPT")" = "600" ]; then pass "the kept copy is 0600"; else fail "the kept copy is 0600"; fi
if [ -n "$KEPT" ] && contains "$BASE/migrations/$KEPT" 'db_host = "localhost"'; then pass "the kept copy is the old one"; else fail "the kept copy is the old one"; fi

# Requests still at work after the close stop the move before the copy.
rerun_case
FAKE_BUSY_REQUESTS=2 rerun
check "busy requests: exits 1" [ "$STATUS" -eq 1 ]
check "busy requests: nothing is dumped" [ ! -f "$BASE/dump.log" ]
check "busy requests: names the count" contains "$OUT" "2 connection"
check "busy requests: the school stays closed" contains "$OUT" "is CLOSED"

# A configuration replaced by a link is never written through.
rerun_case
cp "$BASE/configs/config.$DOMAIN.ini" "$BASE/elsewhere.ini"
ln -sf "$BASE/elsewhere.ini" "$BASE/configs/config.$DOMAIN.ini"
cp "$BASE/elsewhere.ini" "$BASE/elsewhere.before"
rerun
check "a linked configuration: exits 1" [ "$STATUS" -eq 1 ]
check "a linked configuration: its target is unchanged" cmp -s "$BASE/elsewhere.ini" "$BASE/elsewhere.before"
check "a linked configuration: says why" contains "$OUT" "not an ordinary file"

rerun_case
FAKE_DUMP_FAIL=1 rerun
check "failed copy on a re-run exits non-zero" [ "$STATUS" -ne 0 ]
check "failed copy on a re-run says the school is closed" contains "$OUT" "is CLOSED"
check "failed copy on a re-run says to run the same command" contains "$OUT" "run the same command again"
check "failed copy on a re-run forgot the recorded copy" bash -c '! grep -qx copy "$1"' _ "$BASE/migrations/$DOMAIN.move-database.state"
unset FAKE_LOG_DIR

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES test(s) failed."
    exit 1
fi
echo "All tests passed."
