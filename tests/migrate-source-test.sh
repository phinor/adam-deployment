#!/bin/bash
# Tests for migrate-source.sh: inspect, keyring and argument handling, plus retire and finish
# with fake system commands. Needs no root, network or MySQL; everything happens in a
# temporary folder.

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

has_line () { grep -qxF -- "$2" "$1"; }
lacks_line () { ! grep -qxF -- "$2" "$1"; }
contains () { grep -qF -- "$2" "$1"; }
first_line_is () { [ "$(head -n 1 "$1")" = "$2" ]; }

DOMAIN="test.adam.co.za"

# A copy of the script with its libraries and a deploy.sh, so tests can change deploy.sh.
mkdir -p "$WORK/tool"
cp -r "$ROOT/lib" "$WORK/tool/lib"
cp "$ROOT/migrate-source.sh" "$ROOT/sync-configs.sh" "$WORK/tool/"
echo 'carry_maintenance_locks "$a" "$b"' > "$WORK/tool/deploy.sh"
SCRIPT="$WORK/tool/migrate-source.sh"

# A fake ADAM: canned storage status; the other commands log themselves.
cat > "$WORK/fake-adam" <<'FAKE'
#!/bin/bash
echo "$*" >> "$FAKE_LOG"
case "$1" in
    docrep:storage-status) cat "$FAKE_STATUS" ;;
    secrets:generate) [ -n "${FAKE_FAIL_GENERATE:-}" ] && exit 1; touch "$FAKE_KEYRING_FILE" ;;
    secrets:check) [ -n "${FAKE_FAIL_CHECK:-}" ] && exit 1 ;;
esac
exit 0
FAKE
chmod +x "$WORK/fake-adam"

STATUS_LOCAL='{"stores":{"documents":{"target":"local","root":"/var/webdata/adam/school/docrep/"},"thumbnails":{"target":"local","root":"/var/webdata/adam/school/docrep/thumbs/"},"staging":{"target":"s3","root":null},"exports":{"target":"s3","root":null}},"documents":{"local":12},"target":"local","pendingStaged":0,"verification":null}'

# new_case [documents-root]: a fresh APP_BASE_DIR with configuration, keyring and sites folder.
new_case ()
{
    BASE="$WORK/case-$RANDOM$RANDOM"
    mkdir -p "$BASE/configs" "$BASE/live/database" "$BASE/sites-available" "$BASE/sites-enabled"
    cat > "$BASE/configs/config.$DOMAIN.ini" <<INI
[database]
db_host = "localhost"
db_name = "school_db"
db_user = "school_user"
db_pass = "secret"
[settings]
settings [ dir_temp ] = "/var/webdata/temp/school/"
settings [ cron_backup_location ] = "/var/webdata/adam/school/backup/"
INI
    echo "keyring" > "$BASE/configs/keyring.$DOMAIN.ini"
    echo " 2026.12.1 " > "$BASE/current.txt"
    cat > "$BASE/sites-available/$DOMAIN.conf" <<SITE
<VirtualHost *:80>
    ServerName $DOMAIN
    ServerAlias www.$DOMAIN
    ServerAlias custom.example.org other.example.org
</VirtualHost>
SITE
    echo "$STATUS_LOCAL" > "$BASE/status.json"
    : > "$BASE/fake.log"
}

run ()
{
    MOVE_ALLOW_NON_ROOT=1 APP_BASE_DIR="$BASE" ADAM_CMD="$WORK/fake-adam" \
        MIGRATE_APACHE_DIR="$BASE/sites-available" FAKE_LOG="$BASE/fake.log" \
        FAKE_STATUS="$BASE/status.json" FAKE_KEYRING_FILE="$BASE/configs/keyring.$DOMAIN.ini" \
        "$SCRIPT" "$@" > "$BASE/out" 2> "$BASE/err"
}

# --- inspect ---
new_case
run inspect "$DOMAIN"
check "inspect exits 0" [ $? -eq 0 ]
check "protocol is the first line" first_line_is "$BASE/out" "protocol=1"
check "config path" has_line "$BASE/out" "config=$BASE/configs/config.$DOMAIN.ini"
check "keyring path" has_line "$BASE/out" "keyring=$BASE/configs/keyring.$DOMAIN.ini"
check "db_host" has_line "$BASE/out" "db_host=localhost"
check "db_name" has_line "$BASE/out" "db_name=school_db"
check "db_local yes" has_line "$BASE/out" "db_local=yes"
check "documents root" has_line "$BASE/out" "store_documents_root=/var/webdata/adam/school/docrep/"
check "documents disk" has_line "$BASE/out" "store_documents_disk=local"
check "thumbnails root" has_line "$BASE/out" "store_thumbnails_root=/var/webdata/adam/school/docrep/thumbs/"
check "staging root empty when remote" has_line "$BASE/out" "store_staging_root="
check "staging disk" has_line "$BASE/out" "store_staging_disk=s3"
check "exports disk" has_line "$BASE/out" "store_exports_disk=s3"
check "document_disks" has_line "$BASE/out" "document_disks=1"
check "storage_keys no" has_line "$BASE/out" "storage_keys=no"
check "backup_dir" has_line "$BASE/out" "backup_dir=/var/webdata/adam/school/backup/"
check "temp_dir" has_line "$BASE/out" "temp_dir=/var/webdata/temp/school/"
check "school_folder from standard root" has_line "$BASE/out" "school_folder=school"
check "aliases from both ServerAlias lines" has_line "$BASE/out" "aliases=www.$DOMAIN custom.example.org other.example.org"
check "release trimmed" has_line "$BASE/out" "release=2026.12.1"
check "locks_carried yes" has_line "$BASE/out" "locks_carried=yes"
check "mirrored no" has_line "$BASE/out" "mirrored=no"
check "inspect writes nothing else to stdout" [ "$(grep -vc '^[a-z_]*=' "$BASE/out")" -eq 0 ]
check "storage status asked for the domain" contains "$BASE/fake.log" "docrep:storage-status --json --config=$DOMAIN"

# --- inspect: variations ---
new_case
echo '{"stores":{"documents":{"target":"local","root":"/srv/docs/"},"thumbnails":{"target":"local","root":"/srv/t/"},"staging":{"target":"local","root":"/srv/s/"},"exports":{"target":"local","root":"/srv/e/"}},"documents":{"local":3,"offsite":2},"target":"local"}' > "$BASE/status.json"
printf 'storage[disks.offsite.driver] = s3\n' >> "$BASE/configs/config.$DOMAIN.ini"
echo 'nothing here' > "$WORK/tool/deploy.sh"
echo '"school_db"' > "$BASE/live/database/db_mirrors.php"
run inspect "$DOMAIN"
check "school_folder empty for a non-standard root" has_line "$BASE/out" "school_folder="
check "storage_keys yes" has_line "$BASE/out" "storage_keys=yes"
check "document_disks counts keys" has_line "$BASE/out" "document_disks=2"
check "locks_carried no" has_line "$BASE/out" "locks_carried=no"
check "mirrored yes" has_line "$BASE/out" "mirrored=yes"
echo 'carry_maintenance_locks "$a" "$b"' > "$WORK/tool/deploy.sh"

new_case
rm "$BASE/configs/keyring.$DOMAIN.ini"
sed -i 's/localhost/db.far.example/' "$BASE/configs/config.$DOMAIN.ini"
run inspect "$DOMAIN"
check "keyring empty when absent" has_line "$BASE/out" "keyring="
check "db_local no for a remote host" has_line "$BASE/out" "db_local=no"

new_case
echo "not json" > "$BASE/status.json"
run inspect "$DOMAIN"
check "inspect fails on unreadable storage status" [ $? -ne 0 ]

new_case
rm "$BASE/configs/config.$DOMAIN.ini"
run inspect "$DOMAIN"
check "inspect fails without a configuration" [ $? -ne 0 ]

# --- keyring ---
new_case
rm "$BASE/configs/keyring.$DOMAIN.ini"
run keyring "$DOMAIN"
check "keyring exits 0" [ $? -eq 0 ]
check "keyring generates when absent" contains "$BASE/fake.log" "secrets:generate --config=$DOMAIN"
check "keyring checks" contains "$BASE/fake.log" "secrets:check --config=$DOMAIN"
check "keyring prints protocol first" first_line_is "$BASE/out" "protocol=1"
check "keyring prints path" has_line "$BASE/out" "keyring=$BASE/configs/keyring.$DOMAIN.ini"

new_case
run keyring "$DOMAIN"
check "keyring does not generate when present" lacks_line "$BASE/fake.log" "secrets:generate --config=$DOMAIN"
check "keyring still checks" contains "$BASE/fake.log" "secrets:check --config=$DOMAIN"

new_case
FAKE_FAIL_CHECK=1 run keyring "$DOMAIN"
check "keyring exits 1 when the check fails" [ $? -eq 1 ]
new_case
rm "$BASE/configs/keyring.$DOMAIN.ini"
FAKE_FAIL_GENERATE=1 run keyring "$DOMAIN"
check "keyring exits 1 when generate fails" [ $? -eq 1 ]

# --- arguments ---
new_case
run bogus "$DOMAIN"
check "unknown subcommand exits 2" [ $? -eq 2 ]
run
check "no subcommand exits 2" [ $? -eq 2 ]
run inspect
check "missing domain exits 2" [ $? -eq 2 ]
run inspect "bad domain;x"
check "invalid domain exits 2" [ $? -eq 2 ]
run prepare "$DOMAIN"
check "prepare without a user exits 2" [ $? -eq 2 ]
run retire "$DOMAIN"
check "retire without a destination exits 2" [ $? -eq 2 ]
env -u MOVE_ALLOW_NON_ROOT APP_BASE_DIR="$BASE" "$SCRIPT" finish "$DOMAIN" > /dev/null 2>&1
ROOT_RC=$?
if [ "$(id -u)" -ne 0 ]; then
    check "refuses to run as non-root" [ "$ROOT_RC" -ne 0 ]
fi

# --- close and reopen ---
new_case
mkdir -p "$BASE/live"
run close "$DOMAIN"
check "close enables maintenance" contains "$BASE/fake.log" "maintenance:enable Moving to a new server --config=$DOMAIN"
run reopen "$DOMAIN"
check "reopen disables maintenance" contains "$BASE/fake.log" "maintenance:disable --config=$DOMAIN"

# --- finish ---
new_case
SUDOERS="$BASE/adam-migrate"
echo x > "$SUDOERS"
ADAM_SUDOERS_FILE="$SUDOERS" run finish "$DOMAIN"
check "finish exits 0" [ $? -eq 0 ]
check "finish removes the sudoers file" [ ! -e "$SUDOERS" ]
ADAM_SUDOERS_FILE="$SUDOERS" run finish "$DOMAIN"
check "finish is fine when the file is absent" [ $? -eq 0 ]

# --- retire, with fake system commands ---
new_case
mkdir -p "$WORK/bin"
cat > "$WORK/bin/crontab" <<'FAKE'
#!/bin/bash
echo "crontab $*" >> "$FAKE_LOG"
if [ "$1 $2" = "-u www-data" ] && [ "$3" = "-l" ]; then cat "$FAKE_CRON"; exit 0; fi
if [ "$3" = "-" ]; then cat > "$FAKE_CRON_OUT"; exit 0; fi
FAKE
for c in a2dissite apache2ctl service; do
    printf '#!/bin/bash\necho "%s $*" >> "$FAKE_LOG"\n' "$c" > "$WORK/bin/$c"
done
chmod +x "$WORK/bin/"*
cat > "$BASE/cron" <<CRON
MAILTO=""
* * * * * php /var/www/adam/live/cron.php --config=$DOMAIN > /dev/null
* * * * * php /var/www/adam/live/cron.php --config=$DOMAIN.other > /dev/null
* * * * * php /var/www/adam/live/cron.php --config=$DOMAIN
CRON
touch "$BASE/sites-enabled/$DOMAIN.conf"
mkdir -p "$BASE/live"
ln -s "$BASE/configs/config.$DOMAIN.ini" "$BASE/live/config.$DOMAIN.ini"
ln -s "$BASE/configs/keyring.$DOMAIN.ini" "$BASE/live/keyring.$DOMAIN.ini"
SUDOERS="$BASE/adam-migrate"
echo x > "$SUDOERS"
PATH="$WORK/bin:$PATH" FAKE_CRON="$BASE/cron" FAKE_CRON_OUT="$BASE/cron.out" \
    ADAM_SUDOERS_FILE="$SUDOERS" run retire "$DOMAIN" "school13"
check "retire exits 0" [ $? -eq 0 ]
TODAY=$(date +%F)
check "retire comments the exact domain lines" contains "$BASE/cron.out" "# moved to school13 $TODAY: * * * * * php /var/www/adam/live/cron.php --config=$DOMAIN > /dev/null"
check "retire comments a line ending with the domain" contains "$BASE/cron.out" "# moved to school13 $TODAY: * * * * * php /var/www/adam/live/cron.php --config=$DOMAIN"
check "retire leaves a longer domain alone" contains "$BASE/cron.out" "* * * * * php /var/www/adam/live/cron.php --config=$DOMAIN.other > /dev/null"
check "retire leaves other lines alone" has_line "$BASE/cron.out" 'MAILTO=""'
check "the other domain's line is not commented" lacks_line "$BASE/cron.out" "# moved to school13 $TODAY: * * * * * php /var/www/adam/live/cron.php --config=$DOMAIN.other > /dev/null"
check "retire disables the enabled site" contains "$BASE/fake.log" "a2dissite $DOMAIN.conf"
check "retire does not disable an absent site" lacks_line "$BASE/fake.log" "a2dissite $DOMAIN-le-ssl.conf"
check "retire tests and reloads Apache" contains "$BASE/fake.log" "service apache2 reload"
check "configuration moved" [ -f "$BASE/configs/retired/$TODAY/config.$DOMAIN.ini" ]
check "keyring moved" [ -f "$BASE/configs/retired/$TODAY/keyring.$DOMAIN.ini" ]
check "configuration gone from configs" [ ! -e "$BASE/configs/config.$DOMAIN.ini" ]
check "link gone from live" [ ! -L "$BASE/live/config.$DOMAIN.ini" ]
check "retired folder has the configs folder's group-readable setgid mode" [ "$(stat -c %a "$BASE/configs/retired/$TODAY")" = "2750" ]
check "retire removes the sudoers file" [ ! -e "$SUDOERS" ]

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES test(s) failed."
    exit 1
fi
echo "All tests passed."
