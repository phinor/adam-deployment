#!/bin/bash
# Restores an ADAM backup into the database a school's configuration names, with the school
# closed while it does. Run as root on the server that holds the school's configuration.
#
#   sudo ./restore-school-backup.sh <domain> <dump.sql|dump.sql.gz> [--yes]
#
# The school is closed (maintenance mode) before the import and opened only after the schema
# checks pass. If anything fails, it stays closed: fix the cause and run the same command again.
# A re-run repeats the whole restore, which is safe because the dump drops and recreates each of
# its tables.

set -euo pipefail

SCRIPT_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/maintenance.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/mysql.sh"

usage ()
{
    cat >&2 <<USAGE
Usage: sudo $0 <domain> <dump.sql|dump.sql.gz> [--yes]

  <domain>   the school, for example school.adam.co.za
  <dump>     a full ADAM backup: the .sql file, or that file gzipped. ADAM's backup .zip files
             are encrypted: extract the .sql from them first (7z x <file>.zip).
  --yes      do not ask before replacing the database (it still asks when the dump's header
             names another database)

Run it inside tmux or screen: a large import takes a while, and a dropped SSH session stops it
part-way (the school then stays closed until the same command is run again).
USAGE
}

DOMAIN=""
DUMP=""
ASSUME_YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        --yes) ASSUME_YES=1; shift ;;
        -h | --help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; usage; exit 2 ;;
        *)
            if [ -z "$DOMAIN" ]; then DOMAIN="$1"
            elif [ -z "$DUMP" ]; then DUMP="$1"
            else echo "Unexpected argument: $1" >&2; usage; exit 2
            fi
            shift
            ;;
    esac
done

if [ -z "$DOMAIN" ] || [ -z "$DUMP" ]; then
    usage
    exit 2
fi
if ! [[ "$DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]]; then
    echo "Invalid domain: $DOMAIN" >&2
    exit 2
fi

if [ "${MOVE_ALLOW_NON_ROOT:-}" != "1" ] && [ "$(id -u)" -ne 0 ]; then
    error_exit "Run this script as root."
fi

load_deploy_conf

# The same lookup order ADAM uses: config.<full host>.ini, then config.<first label>.ini. SCHOOL is
# the name that matches the file, so ADAM's --config and the maintenance helpers find the same one.
SCHOOL="$DOMAIN"
CONFIG="$CONFIGS_DIR/config.$SCHOOL.ini"
if [ ! -f "$CONFIG" ]; then
    SCHOOL="${DOMAIN%%.*}"
    CONFIG="$CONFIGS_DIR/config.$SCHOOL.ini"
fi
[ -f "$CONFIG" ] || error_exit "No configuration for $DOMAIN in $CONFIGS_DIR (config.$DOMAIN.ini or config.${DOMAIN%%.*}.ini)."

CLOSE_STARTED=0

on_exit ()
{
    local rc=$?
    # A second signal must not cut the clean-up and the message short.
    trap '' HUP INT TERM
    trap - EXIT
    mysql_tmp_cleanup
    if [ "$rc" -ne 0 ] && [ "$CLOSE_STARTED" -eq 1 ]; then
        {
            echo ""
            echo "$DOMAIN is CLOSED (in maintenance mode) and stays closed."
            echo "Fix the cause, then run the same command again: it repeats the whole restore."
            echo "To open the school without restoring: sudo -u $FPM_USER php $LIVE_DIR/adam maintenance:disable --config=$SCHOOL"
        } >&2
    fi
    exit "$rc"
}
trap on_exit EXIT
# A signal must reach on_exit as a failure, so the message about the closed school is printed.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# --- The dump ---

[ -f "$DUMP" ] && [ -r "$DUMP" ] || error_exit "Cannot read $DUMP."

case "$DUMP" in
    *.zip | *.ZIP)
        error_exit "$DUMP is a ZIP file. ADAM's backup ZIP files are AES-256 encrypted: extract the .sql first (7z x $DUMP, with the backup password), then give the .sql file."
        ;;
esac

COMPRESSED=0
if gzip -t "$DUMP" 2> /dev/null; then
    COMPRESSED=1
elif [[ "$DUMP" == *.gz ]]; then
    error_exit "$DUMP is named .gz but is not a whole gzip file (gzip -t failed)."
fi

# dump_text: writes the dump's SQL to standard output.
dump_text ()
{
    if [ "$COMPRESSED" -eq 1 ]; then
        zcat -- "$DUMP"
    else
        cat -- "$DUMP"
    fi
}

# dump_head: the first lines of the dump, without the pipe failing when it is cut short.
dump_head ()
{
    head -n "$1" < <(dump_text 2> /dev/null)
}

# A "setup" backup is made with --skip-add-drop-table: importing it over a school's database would
# fail on the first table that exists, or mix old and new rows. Only a full backup drops its tables.
if ! grep -qm 1 '^DROP TABLE' < <(dump_text 2> /dev/null); then
    error_exit "$DUMP has no DROP TABLE statement. It is not a full backup (ADAM's setup backups are made without them), so it cannot replace the database."
fi

DUMP_DB=$(dump_head 20 | sed -n '/^-- Host: .*Database: /{s/^.*Database: *\([^ ]*\) *$/\1/p;q;}')

# The tables the dump creates. ADAM's normal and quick backups leave tables out (the messaging
# tables are only in a messaging backup), and a table not in the dump keeps its current rows.
# The backticks are literal SQL quoting, not command substitution.
# shellcheck disable=SC2016
DUMP_TABLES=$(sed -n 's/^CREATE TABLE `\([^`]*\)`.*/\1/p' < <(dump_text 2> /dev/null))
DUMP_TABLE_COUNT=$(grep -c . <<< "$DUMP_TABLES" || true)

# dump_has_table <table>: exit 0 when the dump creates the table.
dump_has_table ()
{
    grep -qxF -- "$1" <<< "$DUMP_TABLES"
}

# --- The school's database ---

DB_HOST=$(ini_get "$CONFIG" "db_host") || DB_HOST="127.0.0.1"
[ -n "$DB_HOST" ] || DB_HOST="127.0.0.1"
DB_NAME=$(ini_get "$CONFIG" "db_name") || error_exit "db_name is missing from $CONFIG."
DB_USER=$(ini_get "$CONFIG" "db_user") || error_exit "db_user is missing from $CONFIG."
DB_PASS=$(ini_get "$CONFIG" "db_pass") || error_exit "db_pass is missing from $CONFIG."
[[ "$DB_NAME" =~ ^[A-Za-z0-9_]+$ ]] || error_exit "The database name '$DB_NAME' in $CONFIG is not plain letters, digits and underscores."

mysql_tmp_init
OPTIONS=$(mysql_options school "$DB_HOST" "$DB_USER" "$DB_PASS" "$DB_NAME")
# Prove the credentials work before touching anything.
mysql_try_login "$OPTIONS" || error_exit "Cannot log in to $DB_NAME on $DB_HOST as $DB_USER: $MYSQL_LAST_ERROR"

RELEASE="unknown"
if [ -r "$APP_BASE_DIR/current.txt" ]; then
    RELEASE=$(head -n 1 "$APP_BASE_DIR/current.txt")
elif [ -e "$LIVE_DIR" ]; then
    RELEASE=$(basename "$(readlink -f "$LIVE_DIR")")
fi

echo "Config:   $CONFIG"
echo "Server:   $DB_HOST"
echo "User:     $DB_USER"
echo "Database: $DB_NAME"
echo "Dump:     $DUMP ($(du -h "$DUMP" | cut -f1)$([ "$COMPRESSED" -eq 1 ] && echo ", gzipped"))"
echo "Release:  $RELEASE (in $LIVE_DIR)"
echo "Tables:   the dump holds $DUMP_TABLE_COUNT table(s). Tables not in the dump keep their current contents."

MUST_ASK=$((1 - ASSUME_YES))
if [ -z "$DUMP_DB" ]; then
    warn "The dump's header names no database, so there is no telling which school it came from."
    MUST_ASK=1
elif [ "$DUMP_DB" != "$DB_NAME" ]; then
    warn "The dump was taken from the database $DUMP_DB, not $DB_NAME. Check that it is this school's backup."
    MUST_ASK=1
fi

if [ "$MUST_ASK" -eq 1 ]; then
    echo -n "Close $DOMAIN and replace $DB_NAME on $DB_HOST with this dump? Type yes: " >&2
    read -r ANSWER < "${MYSQL_INPUT:-/dev/stdin}" || ANSWER=""
    [ "$ANSWER" = "yes" ] || { echo "Stopped. Nothing was changed." >&2; exit 1; }
fi

log "Restoring $DUMP into $DB_NAME on $DB_HOST for $DOMAIN (release $RELEASE)."

# --- Close ---

# The lock is written here first, so the message on failure says CLOSED only once it is. school_close
# then writes it again (the same reason) and waits for the queue worker and cron run to finish.
with_deploy_lock adam "$SCHOOL" maintenance:enable "Restoring a backup" || \
    error_exit "Could not close $DOMAIN. Nothing was changed."
CLOSE_STARTED=1
school_close "$SCHOOL" "Restoring a backup"
# Requests that passed the maintenance check before the lock was written may still write.
wait_for_requests_to_drain "$OPTIONS" "$DOMAIN"

# --- Import ---

log "Importing $DUMP..."
dump_text | mysql --defaults-extra-file="$OPTIONS" "$DB_NAME" || \
    error_exit "The import into $DB_NAME failed. The database may be part-restored."
log "Imported. Tables created after the backup was taken are still there; the dump does not name them."

# --- Work the backup says is unfinished ---

RESTORED_ON=$(date +'%Y-%m-%d %H:%M')
sql ()
{
    mysql --defaults-extra-file="$OPTIONS" --batch --skip-column-names "$DB_NAME" -e "$1"
}

# A job that was queued or running when the backup was taken may have run since. Running it again
# could send or change things twice, so it is finished, as QueueWorker::recoverStaleJobs does
# with a job stuck too long.
if dump_has_table queue_work; then
    JOBS=$(mysql --defaults-extra-file="$OPTIONS" -t "$DB_NAME" -e \
        "SELECT queue_id, queue_description, queue_status, queue_processing_start
           FROM queue_work
          WHERE queue_status IN ('processing', 'waiting');") || error_exit "Could not read queue_work in $DB_NAME."
    if [ -n "$JOBS" ]; then
        echo "$JOBS"
        log "Finishing the queued jobs above: they may already have run after the backup was taken."
        sql "UPDATE queue_work
                SET queue_status = 'finished', queue_processing_end = NOW(),
                    queue_result = 'Stopped by a backup restore on $RESTORED_ON: it may already have run after the backup was taken.'
              WHERE queue_status IN ('processing', 'waiting');" || error_exit "Could not finish the queued jobs in $DB_NAME."
    else
        log "No queued job to finish."
    fi
else
    log "The dump holds no queue_work table: the queued jobs are today's, and are left alone."
fi

# Messages the backup holds as unsent were probably sent after it was taken. Paused, not deleted,
# so the school decides which to send again.
PAUSED_MESSAGES=0
if dump_has_table messages; then
    PENDING=$(sql "SELECT COUNT(*) FROM messages WHERE message_sent IN ('No', 'Processing');") || \
        error_exit "Could not count the unsent messages in $DB_NAME."
    if [[ "$PENDING" =~ ^[0-9]+$ ]] && [ "$PENDING" -gt 0 ]; then
        sql "UPDATE messages SET message_sent = 'Pause' WHERE message_sent IN ('No', 'Processing');" || \
            error_exit "Could not pause the unsent messages in $DB_NAME."
        PAUSED_MESSAGES="$PENDING"
        log "Paused $PENDING message(s) the backup held as unsent: they were probably sent after it was taken."
    else
        log "No unsent message to pause."
    fi
else
    log "The dump holds no messages table (only a messaging backup does): the messages waiting to be sent are today's, and are left alone."
fi

# --- Schema ---

# The live release may be newer than the backup, and ADAM's backups leave out triggers.
OUTPUT=$(adam "$SCHOOL" schema:migrate 2>&1) || { echo "$OUTPUT" >&2; error_exit "schema:migrate failed on the restored database."; }
log "Migrations applied."
OUTPUT=$(adam "$SCHOOL" schema:refresh 2>&1) || { echo "$OUTPUT" >&2; error_exit "schema:refresh failed: some views, triggers or the procedure are missing."; }
log "Schema objects refreshed."
OUTPUT=$(adam "$SCHOOL" schema:status 2>&1) || { echo "$OUTPUT" >&2; error_exit "schema:status failed on the restored database."; }
if ! grep -qF "Schema is up to date" <<< "$OUTPUT"; then
    echo "$OUTPUT" >&2
    error_exit "The schema of the restored database is not up to date (see above)."
fi

# --- Open ---

school_open "$SCHOOL" || error_exit "Could not open $DOMAIN."
CLOSE_STARTED=0
log "Opened $DOMAIN."

if OUTPUT=$(adam "$SCHOOL" health:check --deep 2>&1); then
    log "Health check passed."
else
    echo "$OUTPUT" >&2
    warn "The deep health check failed for $DOMAIN (output above). The school is open; decide whether to close it again."
fi

cat <<DONE

$DOMAIN is restored from $(basename "$DUMP") and open.
DONE
if [ "$PAUSED_MESSAGES" -gt 0 ]; then
    cat <<DONE
$PAUSED_MESSAGES message(s) were paused. Someone at the school should open Messaging's queue
(https://$DOMAIN/admin/messaging/queue), check each paused batch, and either "Resume delivery of
paused messages" or abort it.
DONE
fi
