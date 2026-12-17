#!/bin/bash
# Tests for lib/mysql.sh. No MySQL server is needed.

HERE=$(dirname "$(readlink -f "$0")")
ROOT="$HERE/.."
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

export LOG_FILE="$WORK/test.log"
# shellcheck disable=SC1091
source "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
source "$ROOT/lib/mysql.sh" 2> /dev/null || fail "lib/mysql.sh can be sourced"

# --- 1. Options file: mode and password round trip ---
mysql_tmp_init
mysql_detect_ssl
PW='p$a!s\w#o"r=d'
FILE=$(mysql_options school1 db.example.com adam_x "$PW" adam_db)
check "options file exists" [ -f "$FILE" ]
check "options file is 0600" [ "$(stat -c %a "$FILE")" = "600" ]
check "temp folder is 0700" [ "$(stat -c %a "$MYSQL_TMP")" = "700" ]
check "password round-trips through my_print_defaults" \
    [ "$(my_print_defaults --show --defaults-extra-file="$FILE" client | grep '^--password=')" = "--password=$PW" ]
check "host, user and database are written" \
    [ "$(my_print_defaults --defaults-extra-file="$FILE" client | grep -c -E '^--(host=db.example.com|user=adam_x|database=adam_db)$')" = "3" ]
check "the SSL flag is detected" [ -n "$MYSQL_SSL_FLAG" ]
FILE2=$(mysql_options nodb h u 'plain')
check "no database line when none given" \
    [ "$(my_print_defaults --defaults-extra-file="$FILE2" client | grep -c '^--database=')" = "0" ]
check "ssl option is in the file" \
    [ "$(my_print_defaults --defaults-extra-file="$FILE" client | grep -c -E '^--ssl')" = "1" ]

# --- 2. mysql_seen_address ---
ERR="ERROR 1045 (28000): Access denied for user 'adam_x'@'102.130.112.19' (using password: YES)"
check "seen address is parsed" [ "$(mysql_seen_address "$ERR")" = "102.130.112.19" ]
check "text without the pattern fails" bash -c "source '$ROOT/lib/mysql.sh'; ! mysql_seen_address 'Unknown database x'"

# --- 3. Temp folder cleanup with the caller's own trap ---
DIRFILE="$WORK/dir"
( source "$ROOT/lib/common.sh"; source "$ROOT/lib/mysql.sh"
  trap mysql_tmp_cleanup EXIT
  mysql_tmp_init
  mysql_options a h u p > /dev/null 2>&1
  echo "$MYSQL_TMP" > "$DIRFILE" )
check "temp folder is gone after the subshell exits" bash -c "[ -n \"\$(cat '$DIRFILE')\" ] && [ ! -e \"\$(cat '$DIRFILE')\" ]"
check "lib sets no EXIT trap of its own" bash -c "source '$ROOT/lib/common.sh'; source '$ROOT/lib/mysql.sh'; [ -z \"\$(trap -p EXIT)\" ]"

# --- 4. SSL flag detection ---
check "MariaDB client gets --ssl" bash -c "
    source '$ROOT/lib/mysql.sh'; mysql() { echo 'mysql  Ver 15.1 Distrib 10.6.0-MariaDB'; }
    mysql_detect_ssl; [ \"\$MYSQL_SSL_FLAG\" = '--ssl' ]"
check "MySQL client gets --ssl-mode=PREFERRED" bash -c "
    source '$ROOT/lib/mysql.sh'; mysql() { echo 'mysql  Ver 8.0.46 for Linux'; }
    mysql_detect_ssl; [ \"\$MYSQL_SSL_FLAG\" = '--ssl-mode=PREFERRED' ]"

# --- 5. Login failure saves the error; the prompt reads the overridable stream ---
check "mysql_try_login fails with no server" bash -c "
    source '$ROOT/lib/common.sh'; source '$ROOT/lib/mysql.sh'
    ! mysql_try_login '$FILE'"
check "mysql_try_login saves the error text" bash -c "
    source '$ROOT/lib/common.sh'; source '$ROOT/lib/mysql.sh'
    mysql_try_login '$FILE' || true; [ -n \"\$MYSQL_LAST_ERROR\" ]"
check "mysql_grant_address uses the typed address when the default is refused" bash -c "
    source '$ROOT/lib/common.sh'; source '$ROOT/lib/mysql.sh'
    hostname() { echo '10.1.2.3 10.9.9.9'; }
    [ \"\$(echo '' | MYSQL_INPUT=/dev/stdin mysql_grant_address '$FILE' 2> /dev/null)\" = '10.1.2.3' ]"

# --- 6. mysql_options refuses without a temporary folder from the main shell ---
BEFORE=$(ls -d /tmp/tmp.* 2> /dev/null | wc -l)
check "mysql_options fails when MYSQL_TMP is unset" bash -c "
    source '$ROOT/lib/common.sh'; source '$ROOT/lib/mysql.sh'
    ! out=\$(mysql_options a h u p 2> /dev/null); [ -z \"\$out\" ]"
check "mysql_options created no folder" [ "$(ls -d /tmp/tmp.* 2> /dev/null | wc -l)" = "$BEFORE" ]

# --- 7. table_counts never reports success on an empty or failed listing ---
FAKE="$WORK/fakebin"
mkdir -p "$FAKE"
run_counts ()
{
    bash -c "
        export PATH='$FAKE':\$PATH LOG_FILE='$WORK/t.log'
        source '$ROOT/lib/common.sh'; source '$ROOT/lib/mysql.sh'
        table_counts '$FILE' db" 2> /dev/null
}
printf '#!/bin/bash\nexit 1\n' > "$FAKE/mysql"; chmod +x "$FAKE/mysql"
run_counts > /dev/null
check "table_counts fails when the client fails" [ $? -ne 0 ]
printf '#!/bin/bash\nexit 0\n' > "$FAKE/mysql"
run_counts > /dev/null
check "table_counts fails on an empty table list" [ $? -ne 0 ]
cat > "$FAKE/mysql" <<'FAKEEOF'
#!/bin/bash
case "$*" in
    *information_schema*) printf 'a\nb\n' ;;
    *'`a`'*) echo 5 ;;
    *) exit 1 ;;
esac
FAKEEOF
run_counts > /dev/null
check "table_counts fails when one COUNT fails" [ $? -ne 0 ]
cat > "$FAKE/mysql" <<'FAKEEOF'
#!/bin/bash
case "$*" in
    *information_schema*) printf 'b\na\n' ;;
    *) echo 7 ;;
esac
FAKEEOF
check "table_counts succeeds and sorts when all work" [ "$(run_counts)" = "$(printf 'a 7\nb 7')" ]

# --- 8. print_sql_and_wait names the host from the options file, without my_print_defaults ---
cat > "$FAKE/mysql" <<'FAKEEOF'
#!/bin/bash
exit 0
FAKEEOF
printf '#!/bin/bash\nexit 1\n' > "$FAKE/my_print_defaults"; chmod +x "$FAKE/my_print_defaults"
SQLOUT=$(bash -c "
    export PATH='$FAKE':\$PATH LOG_FILE='$WORK/t.log'
    source '$ROOT/lib/common.sh'; source '$ROOT/lib/mysql.sh'
    echo | MYSQL_INPUT=/dev/stdin print_sql_and_wait '$FILE' 'SELECT 1;'" 2>&1)
check "print_sql_and_wait names the host from the options file" grep -q "Run this on db.example.com" <<< "$SQLOUT"
rm -f "$FAKE/my_print_defaults"

# --- 9. wait_for_requests_to_drain ---
# The fake answers the PROCESSLIST count with the next line of $FAKE_COUNTS (the last line repeats).
cat > "$FAKE/mysql" <<'FAKEEOF'
#!/bin/bash
echo "$*" >> "$FAKE_CALLS"
n=$(wc -l < "$FAKE_CALLS")
total=$(wc -l < "$FAKE_COUNTS")
[ "$n" -le "$total" ] || n=$total
sed -n "${n}p" "$FAKE_COUNTS"
FAKEEOF
drain ()
{
    bash -c "
        export PATH='$FAKE':\$PATH LOG_FILE='$WORK/t.log' FAKE_CALLS='$WORK/calls' FAKE_COUNTS='$WORK/counts'
        export MIGRATE_DRAIN_GRACE_SECONDS=0 MIGRATE_POLL_SECONDS=1 MIGRATE_DRAIN_WAIT_SECONDS=\${1:-5}
        source '$ROOT/lib/common.sh'; source '$ROOT/lib/mysql.sh'
        wait_for_requests_to_drain '$FILE' school.test" _ "$@"
}
: > "$WORK/calls"; printf '2\n0\n' > "$WORK/counts"
drain > "$WORK/drain.out" 2>&1
check "drain succeeds once the count reaches 0" [ $? -eq 0 ]
check "drain asks again until the count is 0" [ "$(wc -l < "$WORK/calls")" -eq 2 ]
check "drain counts busy connections other than its own" grep -q "information_schema.PROCESSLIST WHERE ID <> CONNECTION_ID() AND COMMAND <> 'Sleep'" "$WORK/calls"
check "drain uses the options file" grep -q -- "--defaults-extra-file=$FILE" "$WORK/calls"
: > "$WORK/calls"; printf '2\n' > "$WORK/counts"
drain 1 > "$WORK/drain.out" 2>&1
check "drain fails when requests outlast the wait" [ $? -eq 1 ]
check "drain names the count" grep -q "2 connection" "$WORK/drain.out"
check "drain says the school stays closed" grep -q "stays closed" "$WORK/drain.out"
check "drain says a re-run continues" grep -q "run the same command again" "$WORK/drain.out"

if [ "$FAILURES" -gt 0 ]; then echo "$FAILURES test(s) failed."; exit 1; fi
echo "All tests passed."
