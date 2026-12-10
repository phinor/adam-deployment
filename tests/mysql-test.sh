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

if [ "$FAILURES" -gt 0 ]; then echo "$FAILURES test(s) failed."; exit 1; fi
echo "All tests passed."
