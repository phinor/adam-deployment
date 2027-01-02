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

# --- create_install_token ---
# sudo is faked: it records the user and runs the command as this one.
(
    sudo () { echo "$2" > "$WORK/sudo-user"; shift 2; "$@"; }
    FPM_USER="web-user"
    create_install_token "$WORK/install-token" && create_install_token "$WORK/install-token-2"
) > "$WORK/token.out"
check "install token is 64 hexadecimal characters" grep -qxE '[0-9a-f]{64}' "$WORK/install-token"
check "install token is readable by its owner only" equals "$(stat -c %a "$WORK/install-token")" 600
check "install token is written as the web server's user" equals "$(cat "$WORK/sudo-user")" "web-user"
check "install token is not printed" [ ! -s "$WORK/token.out" ]
fails "each install token is different" cmp -s "$WORK/install-token" "$WORK/install-token-2"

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

cat > "$WORK/conf/full.conf" <<'CONF'
APP_BASE_DIR='/srv/quoted'
FPM_USER=web
WEB_DATA_DIR="/data/$(touch "$WORK/ran")"
# FPM_GROUP=ignored
CONF
(
    unset APP_BASE_DIR FPM_USER FPM_GROUP WEB_DATA_DIR
    DEPLOY_CONF_FILE="$WORK/conf/full.conf"
    load_deploy_conf
    echo "$APP_BASE_DIR|$FPM_USER|$FPM_GROUP|$WEB_DATA_DIR"
) > "$WORK/conf.out"
check "load_deploy_conf reads the other keys, unquoted" equals "$(cat "$WORK/conf.out")" '/srv/quoted|web|web|/data/$(touch "$WORK/ran")'
check "load_deploy_conf runs nothing in deploy.conf" [ ! -e "$WORK/ran" ]
(
    unset APP_BASE_DIR FPM_USER FPM_GROUP WEB_DATA_DIR
    DEPLOY_CONF_FILE="$WORK/conf/none.conf"
    load_deploy_conf
    echo "$APP_BASE_DIR|$FPM_USER|$FPM_GROUP|$WEB_DATA_DIR"
) > "$WORK/conf.out"
check "load_deploy_conf defaults without deploy.conf" equals "$(cat "$WORK/conf.out")" "/var/www/adam|www-data|www-data|/var/webdata"

# --- render_template ---
printf 'a={{A}} b={{B}}\nplain\n' > "$WORK/t.tpl"
check "render_template fills placeholders" equals "$(render_template "$WORK/t.tpl" "A=x&y\\1" "B=/p/q")" "a=x&y\\1 b=/p/q
plain"
fails "render_template refuses a missing value" render_template "$WORK/t.tpl" "A=1"
for tpl in "$ROOT"/templates/*; do
    case "$(basename "$tpl")" in
        sudoers-opcache) want="DEPLOY_USER FPM_USER" ;;
        sudoers-fleet) want="DEPLOY_USER" ;;
        logrotate-deployment) want="LOG_FILE" ;;
        php-adam.ini) want="TIMEZONE" ;;
        apache-vhost.conf) want="DOMAIN LIVE_DIR SERVER_ALIAS_LINE" ;;
        school-config.ini) want="DB_HOST DB_NAME DB_PASS DB_USER DOMAIN INSTALL_TOKEN_FILE LIVE_DIR SCHOOL WEB_DATA_DIR" ;;
        *) want="(unknown template: add it here and to its caller)" ;;
    esac
    have=$(grep -oE '\{\{[A-Z_][A-Z0-9_]*\}\}' "$tpl" | tr -d '{}' | sort -u | paste -sd ' ' -)
    check "template $(basename "$tpl") takes exactly what its caller passes" equals "$have" "$want"
done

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

# A trailing comment is not part of the value; a quoted value keeps what is inside its quotes.
CINI="$WORK/comments.ini"
cat > "$CINI" <<'INIEOF'
[database]
db_host = db1.example.org ; moved 2026-12-10
db_name = adam_x;old
db_pass = "a;b" ; the password
db_user = 'raw;user' ; single quotes
db_port =   3306   
INIEOF
check "ini_get drops a trailing comment from an unquoted value" equals "$(ini_get "$CINI" db_host)" "db1.example.org"
check "ini_get cuts an unquoted value at the first semicolon" equals "$(ini_get "$CINI" db_name)" "adam_x"
check "ini_get keeps a semicolon inside double quotes, drops the comment" equals "$(ini_get "$CINI" db_pass)" "a;b"
check "ini_get keeps a semicolon inside single quotes, drops the comment" equals "$(ini_get "$CINI" db_user)" "raw;user"
check "ini_get trims an unquoted value" equals "$(ini_get "$CINI" db_port)" "3306"

# --- 6. ini_set ---
BEFORE=$(wc -l < "$INI")
ini_set "$INI" settings 'settings [ docrep_location ]' /y/
check "ini_set rewrites in place (same line count)" equals "$(wc -l < "$INI")" "$BEFORE"
check "ini_set value is read back" equals "$(ini_get "$INI" 'settings[docrep_location]')" "/y/"

for pass in 'a$b=c!d@e^f#g' 'sp ace' '${notvar}x' '#hash' 'yes' 'null' ''; do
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
ini_set "$INI" database db_pass 'back\slash' 2> /dev/null
check "a value with a backslash is refused" equals "$?" 1
check "the file is unchanged after a backslash refusal" cmp -s "$INI" "$WORK/before.ini"
check "no temporary file is left behind" equals "$(ls "$WORK" | grep -c 'a.ini.tmp')" 0

ini_set "$INI" database db_port 3307
check "ini_set appends a new key" equals "$(ini_get "$INI" db_port)" 3307
check "the new key sits inside its section" equals "$(awk '/^\[/{s=$0} /^db_port/{print s}' "$INI")" "[database]"
ini_set "$INI" extra thing value
check "ini_set adds a missing section" equals "$(awk '/^\[/{s=$0} /^thing/{print s}' "$INI")" "[extra]"

chmod 640 "$INI"
ini_set "$INI" database db_host 10.0.0.9
check "ini_set keeps mode 640" equals "$(stat -c %a "$INI")" 640

# A link planted at the temporary name is never written through.
echo "victim" > "$WORK/victim"
cp "$INI" "$WORK/before-link.ini"
ln -s "$WORK/victim" "$INI.tmp.$$"
ini_set "$INI" database db_host 10.0.0.11 2> /dev/null
check "ini_set refuses when its temporary name is taken" equals "$?" 1
check "ini_set does not write through a planted link" equals "$(cat "$WORK/victim")" "victim"
check "ini_set leaves the file alone then" cmp -s "$INI" "$WORK/before-link.ini"
rm -f "$INI.tmp.$$"

# umask: the temporary file is never more permissive than the target
chmod 600 "$INI"
( umask 022; ini_set "$INI" database db_host 10.0.0.10 )
check "ini_set under umask 022 keeps mode 600" equals "$(stat -c %a "$INI")" 600
check "ini_set leaves no temporary file" equals "$(ls "$WORK" | grep -c 'a.ini.tmp')" 0

# PHP reads back what was written
if command -v php > /dev/null; then
    PINI="$WORK/p.ini"
    printf '[s]\n' > "$PINI"
    ini_set "$PINI" s pw 'a$b!c@d^e=f#g'
    ini_set "$PINI" s word yes
    ini_set "$PINI" s nothing null
    ini_set "$PINI" s path /var/webdata/adam/x/docrep/
    ini_set "$PINI" s num 3306
    PHPOUT=$(php -r 'foreach (parse_ini_file($argv[1], true)["s"] as $k => $v) echo $k, "=", var_export($v, true), "\n";' "$PINI")
    check "PHP reads the password back" grep -qxF "pw='a\$b!c@d^e=f#g'" <<< "$PHPOUT"
    check "PHP reads yes as the string" grep -qxF "word='yes'" <<< "$PHPOUT"
    check "PHP reads null as the string" grep -qxF "nothing='null'" <<< "$PHPOUT"
    check "PHP reads the path back" grep -qxF "path='/var/webdata/adam/x/docrep/'" <<< "$PHPOUT"
    check "PHP reads the number back" grep -qxF "num='3306'" <<< "$PHPOUT"
else
    fail "php is needed for the read-back tests"
fi

# --- 7. is_local_db_host ---
check "localhost is local" is_local_db_host localhost
check "127.0.0.1 is local" is_local_db_host 127.0.0.1
check "::1 is local" is_local_db_host ::1
check "empty is local" is_local_db_host ""
check "the host's own name is local" is_local_db_host "$(hostname)"
fails "an unknown name is not local" is_local_db_host db1.invalid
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
# a failing step under set -e stops the script and is not recorded
cat > "$WORK/stepfail.sh" <<STEPEOF
set -euo pipefail
source "$ROOT/lib/common.sh"
APP_BASE_DIR="$WORK/app"
state_init stepfail test
midfail () { false; echo ran-after > "$WORK/after"; }
step mid midfail
echo reached > "$WORK/reached"
STEPEOF
bash "$WORK/stepfail.sh" > /dev/null 2>&1
check "a failing step stops the script" equals "$?" 1
check "the command after the failure did not run" [ ! -e "$WORK/after" ]
check "the script did not continue" [ ! -e "$WORK/reached" ]
check "the failed step is not recorded" equals "$(grep -c '^mid$' "$APP_BASE_DIR/migrations/stepfail.test.state")" 0

state_reset
step first bump one
check "state_reset lets a step run again" equals "$(wc -l < "$COUNT_FILE")" 3

# --- 9. ADAM_MIGRATE_LOG_DIR moves the log and the state out of APP_BASE_DIR ---
(
    unset LOG_FILE
    export ADAM_MIGRATE_LOG_DIR="$WORK/rootlog"
    log "to the seam" > /dev/null
    state_init seam.test migrate
    echo "$STATE_FILE" > "$WORK/seam.state"
)
check "migrate_dir is created 0700" equals "$(stat -c %a "$WORK/rootlog")" 700
check "log writes into ADAM_MIGRATE_LOG_DIR" grep -q "to the seam" "$WORK/rootlog/$(basename "$0" .sh).log"
check "the log file is 0600" equals "$(stat -c %a "$WORK/rootlog/$(basename "$0" .sh).log")" 600
check "state_init uses ADAM_MIGRATE_LOG_DIR" equals "$(cat "$WORK/seam.state")" "$WORK/rootlog/seam.test.migrate.state"
check "migrate_dir is APP_BASE_DIR/migrations when not root" equals "$(unset ADAM_MIGRATE_LOG_DIR; migrate_dir)" "$APP_BASE_DIR/migrations"

# --- 10. with_deploy_lock ---
DEPLOY_MUTEX="$WORK/locks/deploy.mutex"
mkdir -p "$WORK/locks"
with_deploy_lock true 2> "$WORK/lock.err"
check "with_deploy_lock refuses a missing deploy.mutex" equals "$?" 1
check "with_deploy_lock says what is missing" grep -q "does not exist" "$WORK/lock.err"
check "with_deploy_lock does not create deploy.mutex" [ ! -e "$DEPLOY_MUTEX" ]
: > "$DEPLOY_MUTEX"
check "with_deploy_lock runs the command" equals "$(with_deploy_lock echo ran)" "ran"
flock "$DEPLOY_MUTEX" sleep 3 &
HOLDER=$!
sleep 0.3
DEPLOY_LOCK_WAIT_SECONDS=1 with_deploy_lock echo ran > "$WORK/lock.out" 2> "$WORK/lock.err"
check "with_deploy_lock gives up after the wait" equals "$?" 1
check "with_deploy_lock says a deployment holds the lock" grep -q "still holds" "$WORK/lock.err"
check "with_deploy_lock did not run the command" [ ! -s "$WORK/lock.out" ]
kill "$HOLDER" 2> /dev/null
wait "$HOLDER" 2> /dev/null

# --- 11. install_into_configs: owner, group and mode set before the file appears; links replaced, not followed ---
DEST_DIR="$WORK/cfgdir"
mkdir -p "$DEST_DIR"
echo "new" > "$WORK/staged"
echo "victim" > "$WORK/victim2"
ln -s "$WORK/victim2" "$DEST_DIR/config.x.ini"
install_into_configs "$WORK/staged" "$DEST_DIR/config.x.ini" "$(id -un)" "$(id -gn)" 0640
check "install_into_configs exits 0" equals "$?" 0
if [ -f "$DEST_DIR/config.x.ini" ] && [ ! -L "$DEST_DIR/config.x.ini" ]; then pass "install_into_configs replaces a link with a file"; else fail "install_into_configs replaces a link with a file"; fi
check "install_into_configs does not write through the link" equals "$(cat "$WORK/victim2")" "victim"
check "install_into_configs writes the content" equals "$(cat "$DEST_DIR/config.x.ini")" "new"
check "install_into_configs sets the mode" equals "$(stat -c %a "$DEST_DIR/config.x.ini")" 640
check "install_into_configs leaves no temporary file" equals "$(ls -A "$DEST_DIR" | wc -l)" 1

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES test(s) failed."
    exit 1
fi
echo "All tests passed."
