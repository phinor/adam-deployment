#!/bin/bash
# Tests for move-school.sh: refusals, the state file and parsing of the source's answers. Needs
# no root, network, SSH or MySQL: the source is a fake remote command, rsync a fake that copies
# from a folder standing in for the source, and ADAM, Apache, certbot, crontab and mysql are
# fakes that log their calls.

HERE=$(dirname "$(readlink -f "$0")")
ROOT="$HERE/.."
SCRIPT="$ROOT/move-school.sh"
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
lacks () { ! grep -qF -- "$2" "$1"; }
has_line () { grep -qxF -- "$2" "$1"; }
lacks_line () { ! grep -qxF -- "$2" "$1"; }

# line_of <file> <prefix>: number of the first line starting with the prefix (0 when absent).
line_of () { grep -n -m 1 -F -- "$2" "$1" | cut -d: -f1 | grep . || echo 0; }

# before <file> <first> <second>: both present, the first earlier.
before ()
{
    local a b
    a=$(line_of "$1" "$2")
    b=$(line_of "$1" "$3")
    [ "$a" -gt 0 ] && [ "$b" -gt 0 ] && [ "$a" -lt "$b" ]
}

last_remote_is () { [ "$(grep '^remote ' "$1" | tail -n 1 | cut -d' ' -f2)" = "$2" ]; }

DOMAIN="test.adam.co.za"
FROM="deployer@old.example.org"
ME=$(id -un)
MY_GROUP=$(id -gn)
HELPER="/usr/local/lib/adam-migrate/migrate-source.sh"

mkdir -p "$WORK/bin"

# --- Fakes ---

# The source: answers each helper subcommand, logs "remote <subcommand> <all arguments>".
# A call without a subcommand is the plain shell call for the user name and crontab.
cat > "$WORK/fake-remote" <<'FAKE'
#!/bin/bash
sub=""
for a in "$@"; do
    case "$a" in
        prepare | inspect | keyring | close | reopen | retire | finish) sub="$a"; break ;;
    esac
done
if [ -z "$sub" ]; then
    echo "remote-shell $*" >> "$FAKE_LOG"
    echo "deployer"
    echo "# */5 * * * * cd /old/deploy && ./deploy.sh"
    echo "*/5 * * * * cd /home/deployer/deploy && git pull && ./deploy.sh >> /var/log/deployment.log 2>&1"
    exit 0
fi
echo "remote $sub $*" >> "$FAKE_LOG"
# A retired source has no configuration left to close.
if [ "$sub" = "close" ] && [ -e "$FAKE_RETIRED" ]; then
    echo "No configuration for $FAKE_DOMAIN" >&2
    exit 1
fi
[ "$sub" = "close" ] && [ -n "${FAKE_SLEEP_CLOSE:-}" ] && sleep 20
if [ "$sub" = "retire" ]; then
    touch "$FAKE_RETIRED"
    # The work is done but the answer never arrives (the connection drops).
    [ -n "${FAKE_LOSE_RETIRE:-}" ] && exit 255
fi
fail_var="FAKE_FAIL_${sub^^}"
if [ -n "${!fail_var:-}" ]; then
    echo "${!fail_var}" >&2
    exit 1
fi
case "$sub" in
    prepare) printf '[sudo] password for deployer: \r\nprotocol=1\r\nhelper=/usr/local/lib/adam-migrate/migrate-source.sh\r\n' ;;
    inspect) cat "$FAKE_INSPECT" ;;
    keyring) printf 'protocol=1\nkeyring=/srv/adam/configs/keyring.%s.ini\n' "$FAKE_DOMAIN" ;;
    *) echo "protocol=1" ;;
esac
exit 0
FAKE

# rsync: logs; a dry run reports a size; otherwise copies from $FAKE_SRC_ROOT<path>.
cat > "$WORK/fake-rsync" <<'FAKE'
#!/bin/bash
echo "rsync $*" >> "$FAKE_LOG"
for a in "$@"; do
    if [ "$a" = "--dry-run" ]; then
        echo "Total file size: ${FAKE_SIZE:-1,000} bytes"
        exit 0
    fi
done
src="${*: -2:1}"
dst="${*: -1}"
src="${src#*:}"
if [[ "$src" == */ ]]; then
    mkdir -p "$dst"
    cp -a "$FAKE_SRC_ROOT$src." "$dst"
else
    cp "$FAKE_SRC_ROOT$src" "$dst"
fi
FAKE

# ADAM: logs; enable/disable maintenance write and remove the lock file in live.
cat > "$WORK/fake-adam" <<'FAKE'
#!/bin/bash
echo "adam $*" >> "$FAKE_LOG"
case "$1" in
    maintenance:enable) touch "$FAKE_LIVE/.maintenance.$FAKE_DOMAIN" ;;
    maintenance:disable) rm -f "$FAKE_LIVE/.maintenance.$FAKE_DOMAIN" ;;
    schema:status) echo "Schema is up to date" ;;
    secrets:check) [ -n "${FAKE_FAIL_SECRETS:-}" ] && exit 1 ;;
    docrep:storage-status)
        if [ -n "${FAKE_MISSING:-}" ]; then
            echo '{"stores":{},"documents":{"local":2},"target":"local","verification":{"checked":2,"present":1,"missing":[{"id":17,"path":"2026/doc17.pdf"}]}}'
        else
            echo '{"stores":{},"documents":{"local":2},"target":"local","verification":{"checked":2,"present":2,"missing":[]}}'
        fi
        ;;
esac
exit 0
FAKE

cat > "$WORK/bin/mysql" <<'FAKE'
#!/bin/bash
if [ "$1" = "--version" ]; then echo "mysql  Ver 8.0.36"; exit 0; fi
echo "mysql $*" >> "$FAKE_LOG"
exit 0
FAKE

cat > "$WORK/bin/crontab" <<'FAKE'
#!/bin/bash
echo "crontab $*" >> "$FAKE_LOG"
for a in "$@"; do
    [ "$a" = "-l" ] && { cat "$FAKE_CRON" 2> /dev/null; exit 0; }
    [ "$a" = "-" ] && { cat > "$FAKE_CRON"; exit 0; }
done
FAKE

# sudo: logs, drops "-u <user>" and runs the rest as this user.
cat > "$WORK/bin/sudo" <<'FAKE'
#!/bin/bash
echo "sudo $*" >> "$FAKE_LOG"
[ "$1" = "-u" ] && shift 2
exec "$@"
FAKE

for c in a2ensite a2dissite apache2ctl service certbot; do
    printf '#!/bin/bash\necho "%s $*" >> "$FAKE_LOG"\n' "$c" > "$WORK/bin/$c"
done
chmod +x "$WORK/fake-remote" "$WORK/fake-rsync" "$WORK/fake-adam" "$WORK/bin/"*

# --- The source's files ---
SRC="$WORK/src"
mkdir -p "$SRC/srv/adam/configs" "$SRC/var/webdata/adam/school/docrep/thumbs" \
    "$SRC/var/webdata/adam/school/docrep/externalupload" "$SRC/var/webdata/adam/school/backup"
cat > "$SRC/srv/adam/configs/config.$DOMAIN.ini" <<INI
[database]
db_host = "mysql1.example.org"
db_name = "adam_school"
db_user = "adam_school"
db_pass = "Pw-secret_42"

[configuration]
installdir = /srv/adam/live/
url = https://$DOMAIN/

[settings]
settings[dir_temp] = "/var/webdata/temp/school/"
settings [ cron_backup_location ] = "/var/webdata/adam/school/backup/"
settings [ external_url ] = https://$DOMAIN/
INI
echo "; keyring" > "$SRC/srv/adam/configs/keyring.$DOMAIN.ini"
echo "pdf" > "$SRC/var/webdata/adam/school/docrep/a.pdf"
echo "png" > "$SRC/var/webdata/adam/school/docrep/thumbs/t.png"
echo "up" > "$SRC/var/webdata/adam/school/docrep/externalupload/x"
echo "sql" > "$SRC/var/webdata/adam/school/backup/b.sql"

# inspect_fixture [key=value...]: the source's inspect answer, with replacements.
inspect_fixture ()
{
    local line key
    cat > "$BASE/inspect.txt" <<OUT
protocol=1
config=/srv/adam/configs/config.$DOMAIN.ini
keyring=
db_host=mysql1.example.org
db_name=adam_school
db_local=no
store_documents_root=/var/webdata/adam/school/docrep/
store_documents_disk=local
store_thumbnails_root=/var/webdata/adam/school/docrep/thumbs/
store_thumbnails_disk=local
store_staging_root=/var/webdata/adam/school/docrep/externalupload/
store_staging_disk=local
store_exports_root=
store_exports_disk=s3
document_disks=1
storage_keys=no
backup_dir=/var/webdata/adam/school/backup/
temp_dir=/var/webdata/temp/school/
school_folder=school
aliases=www.$DOMAIN
release=2026.12.1
locks_carried=yes
mirrored=no
warning=$DOMAIN has no keyring file yet.
OUT
    for line in "$@"; do
        key="${line%%=*}"
        sed -i "s|^$key=.*|$line|" "$BASE/inspect.txt"
    done
}

# new_case: a fresh destination: APP_BASE_DIR with configs, a live release, current.txt.
new_case ()
{
    BASE="$WORK/case-$RANDOM$RANDOM"
    mkdir -p "$BASE/configs" "$BASE/releases/r1" "$BASE/webdata" "$BASE/sites-available"
    ln -s "$BASE/releases/r1" "$BASE/live"
    echo "2026.12.1" > "$BASE/current.txt"
    : > "$BASE/deploy.mutex"
    : > "$BASE/fake.log"
    inspect_fixture
    STATE="$BASE/migrations/$DOMAIN.move-school.state"
}

# run_move <args...>: runs the script with every seam set; output in $OUT, status in $STATUS.
move_env ()
{
    ENV=(APP_BASE_DIR="$BASE" ADAM_CMD="$WORK/fake-adam" MOVE_ALLOW_NON_ROOT=1 SUDO_USER="$ME"
        MOVE_REMOTE_CMD="$WORK/fake-remote" MOVE_RSYNC_CMD="$WORK/fake-rsync"
        MOVE_WEBDATA_DIR="$BASE/webdata" MOVE_APACHE_DIR="$BASE/sites-available"
        MOVE_WEB_OWNER="$ME:$MY_GROUP" CONFIGS_GROUP="$MY_GROUP" ADAM_KEYRING_GROUP="$MY_GROUP"
        FAKE_LOG="$BASE/fake.log" FAKE_INSPECT="$BASE/inspect.txt" FAKE_SRC_ROOT="$SRC"
        FAKE_DOMAIN="$DOMAIN" FAKE_CRON="$BASE/cron" FAKE_LIVE="$BASE/live" FAKE_RETIRED="$BASE/retired"
        PATH="$WORK/bin:$PATH")
    OUT="$BASE/out.txt"
    printf '\n\n\n\n\n\n\n\n' > "$BASE/input"
}

run_move ()
{
    move_env
    env "${ENV[@]}" bash "$SCRIPT" "$@" > "$OUT" 2>&1 < "$BASE/input"
    STATUS=$?
}

# wait_for <file> <text>: up to 10 seconds.
wait_for ()
{
    local i
    for i in $(seq 1 100); do
        grep -qF -- "$2" "$1" 2> /dev/null && return 0
        sleep 0.1
    done
    return 1
}

# refused <description> <expected text> [key=value...]: inspect answers with the replacements;
# the move must exit 1, name the text, clean up the source's sudoers rule and change nothing here.
refused ()
{
    local description="$1" text="$2"
    shift 2
    new_case
    inspect_fixture "$@"
    run_move "$DOMAIN" --from "$FROM"
    check "$description: exits 1" [ "$STATUS" -eq 1 ]
    check "$description: says why" contains "$OUT" "$text"
    check "$description: removes the sudoers rule on the source" contains "$BASE/fake.log" "remote finish"
    check "$description: forgets prepare, so a re-run prepares again" lacks_line "$STATE" "prepare"
    check "$description: writes no configuration" [ ! -e "$BASE/configs/config.$DOMAIN.ini" ]
    check "$description: never closes the source" lacks "$BASE/fake.log" "remote close"
}

# --- 1. Arguments ---
new_case
run_move "$DOMAIN"
check "missing --from exits 2" [ "$STATUS" -eq 2 ]
check "missing --from prints usage" contains "$OUT" "Usage"
run_move "$DOMAIN" --from "$FROM" --bogus
check "unknown option exits 2" [ "$STATUS" -eq 2 ]
run_move "bad domain;" --from "$FROM"
check "invalid domain exits 2" [ "$STATUS" -eq 2 ]
run_move "$DOMAIN" --from "-oProxyCommand=x"
check "an option as --from exits 2" [ "$STATUS" -eq 2 ]
run_move "$DOMAIN" --from "$FROM" --school "a/b"
check "invalid --school exits 2" [ "$STATUS" -eq 2 ]

if [ "$(id -u)" -ne 0 ]; then
    new_case
    APP_BASE_DIR="$BASE" SUDO_USER="$ME" bash "$SCRIPT" "$DOMAIN" --from "$FROM" > "$BASE/out.txt" 2>&1 < /dev/null
    check "non-root exits 1" [ $? -eq 1 ]
    check "non-root says root is needed" contains "$BASE/out.txt" "root"
fi

# --- 2. Refusals after inspect ---
refused "local database" "move-database.sh" db_local=yes
refused "deploy.sh without lock carrying" "deploy.sh" locks_carried=no
refused "other protocol" "protocol" protocol=2
refused "release mismatch" "2026.11.9" release=2026.11.9
check "release mismatch names this server's release too" contains "$OUT" "2026.12.1"
refused "storage keys" "storage" storage_keys=yes
refused "documents on two disks" "disk" document_disks=2
refused "mirrored database" "mirror" mirrored=yes

new_case
echo "[database]" > "$BASE/configs/config.$DOMAIN.ini"
run_move "$DOMAIN" --from "$FROM"
check "existing configuration here: exits 1" [ "$STATUS" -eq 1 ]
check "existing configuration here: names it" contains "$OUT" "config.$DOMAIN.ini"
check "existing configuration here: left alone" [ "$(cat "$BASE/configs/config.$DOMAIN.ini")" = "[database]" ]

new_case
echo "<VirtualHost>" > "$BASE/sites-available/$DOMAIN.conf"
run_move "$DOMAIN" --from "$FROM"
check "existing Apache site here: exits 1" [ "$STATUS" -eq 1 ]
check "existing Apache site here: left alone" [ "$(cat "$BASE/sites-available/$DOMAIN.conf")" = "<VirtualHost>" ]

new_case
FAKE_FAIL_INSPECT="$BASE/live/config.$DOMAIN.ini is not a link to $BASE/configs/config.$DOMAIN.ini. Run sync-configs.sh first." \
    run_move "$DOMAIN" --from "$FROM"
check "inspect refused on the source: exits 1" [ "$STATUS" -eq 1 ]
check "inspect refused on the source: its message is shown" contains "$OUT" "is not a link to"

# --- 3. A whole move ---
new_case
run_move "$DOMAIN" --from "$FROM"
LOG="$BASE/fake.log"
CONF="$BASE/configs/config.$DOMAIN.ini"
check "move exits 0" [ "$STATUS" -eq 0 ]
check "prepare runs from the source's checkout, found in its crontab" \
    contains "$LOG" "remote prepare -t $FROM sudo /home/deployer/deploy/migrate-source.sh prepare $DOMAIN deployer"
check "later calls use the installed helper without a password" \
    contains "$LOG" "remote inspect $FROM sudo -n $HELPER inspect $DOMAIN"
check "the source is asked for a keyring" contains "$LOG" "remote keyring"
check "configuration copied from the path inspect reported" contains "$LOG" ":/srv/adam/configs/config.$DOMAIN.ini"
check "keyring copied from the path keyring reported" contains "$LOG" ":/srv/adam/configs/keyring.$DOMAIN.ini"
check "configuration written" [ -f "$CONF" ]
check "sync-configs.sh runs as the owner of configs" contains "$LOG" "sudo -u $ME $(readlink -f "$ROOT")/sync-configs.sh $BASE/configs"
check "configuration linked into live" [ "$(readlink "$BASE/live/config.$DOMAIN.ini")" = "$CONF" ]
check "docrep_location rewritten" has_line "$CONF" "settings [ docrep_location ] = \"$BASE/webdata/adam/school/docrep/\""
check "dir_temp rewritten (unspaced key)" has_line "$CONF" "settings [ dir_temp ] = \"$BASE/webdata/temp/school/\""
check "cron_backup_location rewritten" has_line "$CONF" "settings [ cron_backup_location ] = \"$BASE/webdata/adam/school/backup/\""
check "installdir rewritten" has_line "$CONF" "installdir = \"$BASE/live/\""
check "password kept" has_line "$CONF" 'db_pass = "Pw-secret_42"'
check "keyring installed" [ -f "$BASE/configs/keyring.$DOMAIN.ini" ]
check "keyring mode 0640" [ "$(stat -c %a "$BASE/configs/keyring.$DOMAIN.ini")" = "640" ]
check "secrets:check run here" contains "$LOG" "adam secrets:check --config=$DOMAIN"
check "documents copied" [ -f "$BASE/webdata/adam/school/docrep/a.pdf" ]
check "staging copied with the documents" [ -f "$BASE/webdata/adam/school/docrep/externalupload/x" ]
check "backups copied" [ -f "$BASE/webdata/adam/school/backup/b.sql" ]
check "thumbnails excluded from the copy" contains "$LOG" "--exclude=/thumbs/"
check "temp folder made" [ -d "$BASE/webdata/temp/school" ]
check "data folder mode 750" [ "$(stat -c %a "$BASE/webdata/adam/school/docrep")" = "750" ]
check "a dry run measured the source" contains "$LOG" "--dry-run"
check "the final copy deletes" [ "$(grep -c -- '--delete' "$LOG")" -ge 2 ]
check "Apache site written with the alias" contains "$BASE/sites-available/$DOMAIN.conf" "ServerAlias www.$DOMAIN"
check "Apache site enabled" contains "$LOG" "a2ensite $DOMAIN.conf"
check "certbot asked for every name" contains "$LOG" "certbot --apache --cert-name $DOMAIN -d $DOMAIN -d www.$DOMAIN"
check "cron installed" contains "$BASE/cron" "cron.php --config=$DOMAIN"
check "schema checked" contains "$LOG" "adam schema:status --config=$DOMAIN"
check "documents verified" contains "$LOG" "adam docrep:storage-status --verify --json --config=$DOMAIN"
check "health checked" contains "$LOG" "adam health:check --deep --config=$DOMAIN"
check "the destination is closed before the source" before "$LOG" "adam maintenance:enable" "remote close"
check "the source is closed before the destination opens" before "$LOG" "remote close" "adam maintenance:disable"
check "the final copy follows the close" before "$LOG" "remote close" "rsync -aH --info=progress2 -e sudo -u $ME ssh --rsync-path=sudo -n rsync --exclude=/thumbs/ --delete"
check "retire names this server" contains "$LOG" "remote retire $FROM sudo -n $HELPER retire $DOMAIN $(hostname -f 2> /dev/null | sed 's/\.$//' || hostname)"
check "retire is the last remote call" last_remote_is "$LOG" "retire"
check "finish is not called after retire" lacks "$LOG" "remote finish"
check "the source is never reopened" lacks "$LOG" "remote reopen"
check "the school is open here" [ ! -e "$BASE/live/.maintenance.$DOMAIN" ]
check "rollback names the retired folder on the source" contains "$OUT" "/srv/adam/configs/retired/$(date +%F)"
check "rollback names the source" contains "$OUT" "$FROM"
check "the password is never printed" lacks "$OUT" "Pw-secret_42"
check "the password is not in the state folder" bash -c '! grep -rq "Pw-secret_42" "$1"' _ "$BASE/migrations"
check "every step recorded" has_line "$STATE" "health"

# --- 4. A re-run skips what is done ---
new_case
mkdir -p "$BASE/migrations"
printf 'prepare\ninspect\nwarm_copy\n' > "$STATE"
cp "$BASE/inspect.txt" "$BASE/migrations/$DOMAIN.move-school.inspect"
printf 'from=%s\nhelper=%s\nssh_user=deployer\ndeploy_dir=/home/deployer/deploy\n' "$FROM" "$HELPER" > "$BASE/migrations/$DOMAIN.move-school.vars"
run_move "$DOMAIN" --from "$FROM"
check "re-run exits 0" [ "$STATUS" -eq 0 ]
check "re-run does not prepare again" lacks "$BASE/fake.log" "remote prepare"
check "re-run does not inspect again" lacks "$BASE/fake.log" "remote inspect"
check "re-run does not measure again" lacks "$BASE/fake.log" "--dry-run"
check "re-run copies the documents only once, with --delete" \
    [ "$(grep -c -- ":/var/webdata/adam/school/docrep/" "$BASE/fake.log")" -eq 1 ]
check "re-run still runs the steps not recorded" contains "$BASE/fake.log" "remote close"

# A run that failed after the close: the next run closes both copies again and repeats the
# final copy and the checks, because someone may have reopened the school in between.
new_case
FAKE_FAIL_SECRETS=1 run_move "$DOMAIN" --from "$FROM"
check "failed secrets:check exits 1" [ "$STATUS" -eq 1 ]
check "failed secrets:check never opens this copy" lacks "$BASE/fake.log" "adam maintenance:disable"
: > "$BASE/fake.log"
run_move "$DOMAIN" --from "$FROM"
check "re-run after a failed check exits 0" [ "$STATUS" -eq 0 ]
check "re-run closes this copy again" contains "$BASE/fake.log" "adam maintenance:enable"
check "re-run closes the source again" contains "$BASE/fake.log" "remote close"
check "re-run repeats the final copy" contains "$BASE/fake.log" "--delete"
check "re-run repeats the checks" contains "$BASE/fake.log" "adam schema:status"
check "re-run: the source is closed before this copy opens" before "$BASE/fake.log" "remote close" "adam maintenance:disable"
check "re-run: retire is the last remote call" last_remote_is "$BASE/fake.log" "retire"

# A retire that half-failed (configuration moved, then an error) or whose answer was lost: the
# source cannot be closed again, so the re-run calls retire again and carries on to open.
for how in FAKE_FAIL_RETIRE FAKE_LOSE_RETIRE; do
    new_case
    if [ "$how" = FAKE_FAIL_RETIRE ]; then
        FAKE_FAIL_RETIRE="retire: apache2ctl configtest failed" run_move "$DOMAIN" --from "$FROM"
    else
        FAKE_LOSE_RETIRE=1 run_move "$DOMAIN" --from "$FROM"
    fi
    check "$how: exits 1" [ "$STATUS" -eq 1 ]
    check "$how: this copy stays closed" lacks "$BASE/fake.log" "adam maintenance:disable"
    check "$how: the state says retire was under way" has_line "$STATE" "retiring"
    check "$how: the state report says the source is being retired" contains "$OUT" "being retired"
    : > "$BASE/fake.log"
    run_move "$DOMAIN" --from "$FROM"
    check "$how: re-run exits 0" [ "$STATUS" -eq 0 ]
    check "$how: re-run does not close the retired source" lacks "$BASE/fake.log" "remote close"
    check "$how: re-run does not copy again" lacks "$BASE/fake.log" "--delete"
    check "$how: re-run does not ask for the certificate again" lacks "$BASE/fake.log" "certbot"
    check "$how: re-run prepares again (the rule went with the failed run)" contains "$BASE/fake.log" "remote prepare"
    check "$how: re-run calls retire again, last" last_remote_is "$BASE/fake.log" "retire"
    check "$how: re-run opens this copy" contains "$BASE/fake.log" "adam maintenance:disable"
    check "$how: every step recorded" has_line "$STATE" "health"
done

new_case
mkdir -p "$BASE/migrations"
printf 'from=elsewhere\nhelper=%s\n' "$HELPER" > "$BASE/migrations/$DOMAIN.move-school.vars"
printf 'prepare\n' > "$STATE"
run_move "$DOMAIN" --from "$FROM"
check "a re-run from another source exits 1" [ "$STATUS" -eq 1 ]
check "a re-run from another source names the first" contains "$OUT" "elsewhere"

# --- 5. A failure after the source is closed ---
new_case
FAKE_FAIL_CLOSE="close: the queue worker is still running" run_move "$DOMAIN" --from "$FROM"
check "failed close exits 1" [ "$STATUS" -eq 1 ]
check "failed close never opens the destination" lacks "$BASE/fake.log" "adam maintenance:disable"
check "failed close never reopens the source" lacks "$BASE/fake.log" "remote reopen"
check "failed close removes the sudoers rule" contains "$BASE/fake.log" "remote finish"
check "failed close says the source may be closed" contains "$OUT" "CLOSED"
check "failed close says the destination is closed" contains "$OUT" "This server"
check "failed close says how to abort" contains "$OUT" "--abort"
check "failed close keeps the copied configuration" [ -f "$BASE/configs/config.$DOMAIN.ini" ]

# A failing finish on that path is only a warning.
new_case
FAKE_FAIL_CLOSE="no" FAKE_FAIL_FINISH="no route" run_move "$DOMAIN" --from "$FROM"
check "a failing finish keeps the original exit status" [ "$STATUS" -eq 1 ]
check "a failing finish is reported" contains "$OUT" "sudoers"

# --- 6. --abort before the DNS switch ---
new_case
FAKE_FAIL_CLOSE="close failed" run_move "$DOMAIN" --from "$FROM"
: > "$BASE/fake.log"
run_move "$DOMAIN" --from "$FROM" --abort
check "abort exits 0" [ "$STATUS" -eq 0 ]
check "abort prepares again (finish removed the rule)" contains "$BASE/fake.log" "remote prepare"
check "abort reopens the source" contains "$BASE/fake.log" "remote reopen"
check "abort then removes the sudoers rule" last_remote_is "$BASE/fake.log" "finish"
check "abort removes the configuration" [ ! -e "$BASE/configs/config.$DOMAIN.ini" ]
check "abort removes the keyring" [ ! -e "$BASE/configs/keyring.$DOMAIN.ini" ]
check "abort removes the link in live" [ ! -L "$BASE/live/config.$DOMAIN.ini" ]
check "abort removes the Apache site" [ ! -e "$BASE/sites-available/$DOMAIN.conf" ]
check "abort disables the Apache site" contains "$BASE/fake.log" "a2dissite $DOMAIN.conf"
check "abort removes the maintenance lock" [ ! -e "$BASE/live/.maintenance.$DOMAIN" ]
check "abort leaves the copied data" [ -f "$BASE/webdata/adam/school/docrep/a.pdf" ]
check "abort says where the data is" contains "$OUT" "$BASE/webdata/adam/school"
check "abort forgets the steps" [ ! -s "$STATE" ]
check "abort never opens the destination" lacks "$BASE/fake.log" "adam maintenance:disable"

# --- 7. --abort after the DNS switch ---
new_case
mkdir -p "$BASE/migrations"
printf 'prepare\ninspect\ndns\n' > "$STATE"
printf 'from=%s\nhelper=%s\n' "$FROM" "$HELPER" > "$BASE/migrations/$DOMAIN.move-school.vars"
run_move "$DOMAIN" --from "$FROM" --abort
check "abort after dns exits 1" [ "$STATUS" -eq 1 ]
check "abort after dns says the move is past the DNS switch" contains "$OUT" "past the DNS switch"
check "abort after dns does not reopen the source" lacks "$BASE/fake.log" "remote reopen"
check "abort after dns keeps the state" has_line "$STATE" "dns"

# --- 8. Documents missing before the close stop the move while the source is open ---
new_case
FAKE_MISSING=1 run_move "$DOMAIN" --from "$FROM"
check "missing documents before the close: exits 1" [ "$STATUS" -eq 1 ]
check "missing documents before the close: the source is never closed" lacks "$BASE/fake.log" "remote close"
check "missing documents before the close: names the document" contains "$OUT" "2026/doc17.pdf"
check "missing documents before the close: says the source is still open" contains "$OUT" "still OPEN"
check "missing documents before the close: removes the sudoers rule" contains "$BASE/fake.log" "remote finish"
check "missing documents before the close: forgets the warm copy" lacks_line "$STATE" "warm_copy"
check "missing documents before the close: the state report says the source is open" contains "$OUT" "open, serving the school"
: > "$BASE/fake.log"
run_move "$DOMAIN" --from "$FROM"
check "after the fix, the re-run exits 0" [ "$STATUS" -eq 0 ]
check "after the fix, the re-run copies warm again" contains "$BASE/fake.log" "rsync -aH --info=progress2 -e sudo -u $ME ssh --rsync-path=sudo -n rsync --exclude=/thumbs/ deployer"

# --- 9. --restart part-way through ---
for done_step in config_written close; do
    new_case
    mkdir -p "$BASE/migrations"
    printf 'prepare\ninspect\n%s\n' "$done_step" > "$STATE"
    run_move "$DOMAIN" --from "$FROM" --restart
    check "--restart after $done_step: exits 1" [ "$STATUS" -eq 1 ]
    check "--restart after $done_step: says to abort first" contains "$OUT" "--abort first"
    check "--restart after $done_step: keeps the state" has_line "$STATE" "$done_step"
    check "--restart after $done_step: calls nothing on the source" lacks "$BASE/fake.log" "remote"
done
new_case
mkdir -p "$BASE/migrations"
printf 'prepare\ninspect\nclose\ndns\n' > "$STATE"
run_move "$DOMAIN" --from "$FROM" --restart
check "--restart after dns: exits 1" [ "$STATUS" -eq 1 ]
check "--restart after dns: says the move is past the DNS switch" contains "$OUT" "past the DNS switch"
check "--restart after dns: keeps the state" has_line "$STATE" "dns"
new_case
mkdir -p "$BASE/migrations"
printf 'prepare\ninspect\n' > "$STATE"
run_move "$DOMAIN" --from "$FROM" --restart
check "--restart before anything changed: allowed, and the move completes" [ "$STATUS" -eq 0 ]
check "--restart before anything changed: inspects again" contains "$BASE/fake.log" "remote inspect"

# --- 10. A hang-up or termination still removes the rule and reports the state ---
if command -v setsid > /dev/null; then
    for sig in HUP TERM; do
        new_case
        move_env
        setsid env "${ENV[@]}" FAKE_SLEEP_CLOSE=1 bash "$SCRIPT" "$DOMAIN" --from "$FROM" > "$OUT" 2>&1 < "$BASE/input" &
        pid=$!
        if wait_for "$BASE/fake.log" "remote close"; then
            sleep 0.3
            kill -"$sig" -- -"$pid" 2> /dev/null || kill -"$sig" "$pid"
        fi
        wait "$pid"
        rc=$?
        check "SIG$sig during the close: exits non-zero" [ "$rc" -ne 0 ]
        check "SIG$sig during the close: removes the sudoers rule" contains "$BASE/fake.log" "remote finish"
        check "SIG$sig during the close: forgets prepare" lacks_line "$STATE" "prepare"
        check "SIG$sig during the close: reports the state" contains "$OUT" "The move of $DOMAIN stopped."
        check "SIG$sig during the close: never reopens the source" lacks "$BASE/fake.log" "remote reopen"
    done
else
    echo "skip: setsid is not installed, so the signal tests cannot run."
fi

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES test(s) failed."
    exit 1
fi
echo "All tests passed."
