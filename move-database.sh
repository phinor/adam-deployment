#!/bin/bash
# Moves a school's local MySQL database to a database server (mysql1, mysql3) and points the
# school's configuration at it. Run as root on the server that hosts the school.
#
#   sudo ./move-database.sh <domain> <mysql-server> [--name <db-and-user-name>] [--restart]
#
# The school is closed while the data is copied and stays closed if a step fails: run the same
# command again to resume at the failed step. The operator creates the database and user on the
# target by hand, from SQL this script prints.

set -euo pipefail

SCRIPT_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/maintenance.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/mysql.sh"

SCRIPT_NAME="move-database"

usage ()
{
    cat >&2 <<USAGE
Usage: sudo $0 <domain> <mysql-server> [--name <db-and-user-name>] [--restart]

  <domain>        the school, for example school.adam.co.za
  <mysql-server>  the database server to move to, for example mysql1.adam.co.za
  --name          database and user name on the target (default: the current database name
                  and user name)
  --restart       forget the steps already done and start over

Run it inside tmux or screen: the copy can take a long time, and a dropped SSH session stops the
move part-way (the school then stays closed until the same command is run again).
USAGE
}

DOMAIN=""
TARGET=""
NAME=""
RESTART=0
while [ $# -gt 0 ]; do
    case "$1" in
        --name)
            [ $# -ge 2 ] || { echo "--name needs a value." >&2; usage; exit 2; }
            NAME="$2"
            shift 2
            ;;
        --name=*) NAME="${1#--name=}"; shift ;;
        --restart) RESTART=1; shift ;;
        -h | --help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; usage; exit 2 ;;
        *)
            if [ -z "$DOMAIN" ]; then DOMAIN="$1"
            elif [ -z "$TARGET" ]; then TARGET="$1"
            else echo "Unexpected argument: $1" >&2; usage; exit 2
            fi
            shift
            ;;
    esac
done

if [ -z "$DOMAIN" ] || [ -z "$TARGET" ]; then
    usage
    exit 2
fi
if ! [[ "$TARGET" =~ ^[A-Za-z0-9._:-]+$ ]]; then
    echo "Invalid database server: $TARGET" >&2
    exit 2
fi
if [ -n "$NAME" ] && ! [[ "$NAME" =~ ^[A-Za-z0-9_]{1,32}$ ]]; then
    echo "Invalid --name: use 1 to 32 letters, digits and underscores." >&2
    usage
    exit 2
fi

if [ "${MOVE_ALLOW_NON_ROOT:-}" != "1" ] && [ "$(id -u)" -ne 0 ]; then
    error_exit "Run this script as root."
fi

load_deploy_conf
CONFIG="$CONFIGS_DIR/config.$DOMAIN.ini"
# Root-owned (migrate_dir): the new password and the old configuration are kept here.
MIGRATIONS_DIR=$(migrate_dir) || error_exit "Cannot use the folder for this move's records."
PASSWORD_FILE="$MIGRATIONS_DIR/$DOMAIN.$SCRIPT_NAME.password"
SOURCE_FILE="$MIGRATIONS_DIR/$DOMAIN.$SCRIPT_NAME.source"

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
            echo "Fix the cause, then run the same command again: it resumes at the step that failed."
            echo "Use --restart only to start over from the beginning."
        } >&2
    fi
    exit "$rc"
}
trap on_exit EXIT
# A signal must reach on_exit as a failure, so the message about the closed school is printed.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

[ -f "$CONFIG" ] || error_exit "No configuration for $DOMAIN: $CONFIG does not exist."

# Once the configuration points at the target, a re-run only has the later steps to do.
RESUME=0
if [ "$RESTART" -eq 0 ] && grep -qxF "repoint" "$MIGRATIONS_DIR/$DOMAIN.$SCRIPT_NAME.state" 2> /dev/null; then
    RESUME=1
fi

SRC_HOST=""
SRC_NAME=""
SRC_USER=""
SRC_PASS=""

if [ "$RESUME" -eq 0 ]; then
    SRC_HOST=$(ini_get "$CONFIG" "db_host") || SRC_HOST=""
    SRC_NAME=$(ini_get "$CONFIG" "db_name") || error_exit "db_name is missing from $CONFIG."
    SRC_USER=$(ini_get "$CONFIG" "db_user") || error_exit "db_user is missing from $CONFIG."
    SRC_PASS=$(ini_get "$CONFIG" "db_pass") || error_exit "db_pass is missing from $CONFIG."

    is_local_db_host "$SRC_HOST" || \
        error_exit "The database of $DOMAIN is not local (db_host = $SRC_HOST), so there is nothing to move here."

    if mirrored_database "$SRC_NAME"; then
        error_exit "The database $SRC_NAME is part of ADAM's database mirroring (db_mirrors.php). Moving it needs a different procedure."
    fi

    help_output=$(adam "$DOMAIN" help 2>&1) || error_exit "Could not run ADAM for $DOMAIN."
    if ! grep -qF "schema:refresh" <<< "$help_output"; then
        error_exit "This ADAM release has no schema:refresh command. Deploy the ADAM release that adds it, then run this again."
    fi

    NEW_NAME="${NAME:-$SRC_NAME}"
    NEW_USER="${NAME:-$SRC_USER}"
    if ! [[ "$NEW_NAME" =~ ^[A-Za-z0-9_]{1,64}$ ]] || ! [[ "$NEW_USER" =~ ^[A-Za-z0-9_]{1,32}$ ]]; then
        error_exit "The database name '$NEW_NAME' or user name '$NEW_USER' is not plain letters, digits and underscores (user at most 32). Give --name."
    fi
fi

state_init "$DOMAIN" "$SCRIPT_NAME"
if [ "$RESTART" -eq 1 ]; then
    state_reset
    rm -f "$PASSWORD_FILE" "$SOURCE_FILE"
    log "Restarting: forgot the steps recorded for $DOMAIN." > /dev/null
fi

mysql_tmp_init

# version_older <a> <b>: exit 0 when major.minor of a is lower than that of b.
version_older ()
{
    local a="${1%%-*}" b="${2%%-*}" a_major a_minor b_major b_minor
    a_major=${a%%.*}; a_minor=${a#*.}; a_minor=${a_minor%%.*}
    b_major=${b%%.*}; b_minor=${b#*.}; b_minor=${b_minor%%.*}
    [ "$a_major" -lt "$b_major" ] && return 0
    [ "$a_major" -eq "$b_major" ] && [ "$a_minor" -lt "$b_minor" ] && return 0
    return 1
}

server_version ()
{
    mysql --defaults-extra-file="$1" --batch --skip-column-names -e "SELECT VERSION()"
}

# --- Steps ---

create_target ()
{
    local address sql answer src_version dst_version existing

    mysql_try_login "$SRC_OPTIONS" || \
        error_exit "Cannot log in to the source database as $SRC_USER: $MYSQL_LAST_ERROR"

    address=$(mysql_grant_address "$DST_OPTIONS")
    sql="CREATE DATABASE \`$NEW_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER '$NEW_USER'@'$address' IDENTIFIED BY '$NEW_PASSWORD';
GRANT ALL PRIVILEGES ON \`$NEW_NAME\`.* TO '$NEW_USER'@'$address';"
    # The SQL holds the password the operator must use: terminal only, never the log.
    print_sql_and_wait "$DST_OPTIONS" "$sql"

    existing=$(base_tables "$DST_OPTIONS" "$NEW_NAME") || error_exit "Could not list the tables of $NEW_NAME on $TARGET."
    [ -z "$existing" ] || error_exit "The database $NEW_NAME on $TARGET already holds tables. Use an empty database."

    src_version=$(server_version "$SRC_OPTIONS") || error_exit "Could not read the source MySQL version."
    dst_version=$(server_version "$DST_OPTIONS") || error_exit "Could not read the target MySQL version."
    log "MySQL versions: source $src_version, target $dst_version"
    if version_older "$dst_version" "$src_version"; then
        error_exit "The target MySQL ($dst_version) is older than the source ($src_version)."
    fi
    if [[ "$src_version" == *MariaDB* && "$dst_version" != *MariaDB* ]] || \
       [[ "$src_version" != *MariaDB* && "$dst_version" == *MariaDB* ]]; then
        warn "The source ($src_version) and target ($dst_version) are different database products; the version comparison is only a guide."
    fi

    if mysql_connection_encrypted "$DST_OPTIONS"; then
        log "The connection to $TARGET is encrypted."
    else
        echo "The connection to $TARGET is NOT encrypted. The data would cross the network in clear text." >&2
        echo -n "Type yes to carry on: " >&2
        read -r answer < "${MYSQL_INPUT:-/dev/stdin}" || answer=""
        [ "$answer" = "yes" ] || error_exit "Not carried on over an unencrypted connection."
    fi
}

# close_school: closing is a state of the world, not a one-time act: someone may have reopened the
# school since an earlier run. So it runs on every run that still has the copy to do, and a copy
# or verification recorded by an earlier run is forgotten, because it may predate writes.
close_school ()
{
    local kept
    CLOSE_STARTED=1
    kept=$(grep -vxF -e copy -e verify "$STATE_FILE" || true)
    if [ -n "$kept" ]; then
        printf '%s\n' "$kept" > "$STATE_FILE"
    else
        : > "$STATE_FILE"
    fi
    school_close "$DOMAIN" "Moving the database to $TARGET"
    # Requests that passed the maintenance check before the lock was written may still write.
    wait_for_requests_to_drain "$SRC_OPTIONS" "$DOMAIN"
}

copy_data ()
{
    local tables gtid="" help
    local -a table_list dump_options

    tables=$(base_tables "$SRC_OPTIONS" "$SRC_NAME") || error_exit "Could not list the source tables."
    [ -n "$tables" ] || error_exit "The source database $SRC_NAME has no tables."
    mapfile -t table_list <<< "$tables"

    dump_options=(--single-transaction --skip-triggers --no-tablespaces --hex-blob --default-character-set=utf8mb4)
    help=$(mysqldump --help 2> /dev/null || true)
    if [[ "$help" == *--set-gtid-purged* ]]; then
        dump_options+=(--set-gtid-purged=OFF)
    fi

    log "Copying ${#table_list[@]} tables from $SRC_NAME to $NEW_NAME on $TARGET..."
    mysqldump --defaults-extra-file="$SRC_OPTIONS" "${dump_options[@]}" "$SRC_NAME" "${table_list[@]}" \
        | mysql --defaults-extra-file="$DST_OPTIONS" --compress "$NEW_NAME"
}

verify_copy ()
{
    local source_counts target_counts

    source_counts=$(table_counts "$SRC_OPTIONS" "$SRC_NAME") || error_exit "Could not count the source rows."
    target_counts=$(table_counts "$DST_OPTIONS" "$NEW_NAME") || error_exit "Could not count the target rows."
    if [ "$source_counts" != "$target_counts" ]; then
        diff <(echo "$source_counts") <(echo "$target_counts") >&2 || true
        error_exit "The tables or row counts differ between source and target (see above). The school stays closed."
    fi
    log "Verified: $(echo "$source_counts" | wc -l) tables with equal row counts."
}

# repoint_config: rewrites the configuration in configs/, which the deploy user controls. Nothing is
# written there by root except through install_into_configs: the file is read without following
# a link, edited in the private temporary folder, and installed with its old owner, group and
# mode. The old copy is kept in the root-owned migrate_dir, never in configs/.
repoint_config ()
{
    local stamp copy staged owner group mode

    if [ -L "$CONFIG" ] || [ ! -f "$CONFIG" ]; then
        error_exit "$CONFIG is not an ordinary file (a link?). It was not rewritten; the school stays closed."
    fi
    owner=$(stat -c %U "$CONFIG")
    group=$(stat -c %G "$CONFIG")
    mode=$(stat -c %a "$CONFIG")

    staged="$MYSQL_TMP/config.ini"
    rm -f "$staged"
    ( umask 077; dd if="$CONFIG" of="$staged" iflag=nofollow status=none ) || \
        error_exit "Could not read $CONFIG (it must not be a link). The school stays closed."

    stamp=$(date +%Y%m%d-%H%M%S)
    copy="$MIGRATIONS_DIR/$DOMAIN.config.ini.$stamp"
    ( umask 077; cp "$staged" "$copy" )
    chmod 0600 "$copy"
    log "Kept the old configuration as $copy"

    # What the clean-up SQL needs later (no password).
    ( umask 077; printf 'db_name=%s\ndb_user=%s\n' "$SRC_NAME" "$SRC_USER" > "$SOURCE_FILE" )

    ini_set "$staged" database db_host "$TARGET" || error_exit "Could not write db_host."
    ini_set "$staged" database db_name "$NEW_NAME" || error_exit "Could not write db_name."
    ini_set "$staged" database db_user "$NEW_USER" || error_exit "Could not write db_user."
    ini_set "$staged" database db_pass "$NEW_PASSWORD" || error_exit "Could not write db_pass."
    install_into_configs "$staged" "$CONFIG" "$owner" "$group" "$mode" || \
        error_exit "Could not install the new configuration as $CONFIG. The school stays closed."
    rm -f "$staged" "$PASSWORD_FILE"
    log "Configuration for $DOMAIN now points at $NEW_NAME on $TARGET."
}

check_schema ()
{
    local output

    output=$(adam "$DOMAIN" schema:status 2>&1) || { echo "$output" >&2; error_exit "schema:status failed on the new database."; }
    if ! grep -qF "Schema is up to date" <<< "$output"; then
        echo "$output" >&2
        error_exit "The schema on the new database is not up to date (see above)."
    fi
    output=$(adam "$DOMAIN" schema:refresh 2>&1) || { echo "$output" >&2; error_exit "schema:refresh failed: some views, triggers or the procedure are missing."; }
    log "Schema objects refreshed."
}

open_school ()
{
    school_open "$DOMAIN"
    CLOSE_STARTED=0
    log "Opened $DOMAIN."
}

health_check ()
{
    local output
    if output=$(adam "$DOMAIN" health:check --deep 2>&1); then
        log "Health check passed."
    else
        echo "$output" >&2
        warn "The deep health check failed for $DOMAIN (output above). The school is open; decide whether to close it again."
    fi
    return 0
}

# --- Main ---

if [ "$RESUME" -eq 0 ]; then
    SRC_OPTIONS=$(mysql_options src "$SRC_HOST" "$SRC_USER" "$SRC_PASS" "$SRC_NAME")
    mysql_try_login "$SRC_OPTIONS" || \
        error_exit "Cannot log in to the source database as $SRC_USER: $MYSQL_LAST_ERROR"

    # The new password is made once and kept until the configuration is rewritten.
    if [ -s "$PASSWORD_FILE" ]; then
        NEW_PASSWORD=$(cat "$PASSWORD_FILE")
    else
        NEW_PASSWORD=$(generate_password)
        ( umask 077; printf '%s' "$NEW_PASSWORD" > "$PASSWORD_FILE" )
    fi
    chmod 0600 "$PASSWORD_FILE"
    DST_OPTIONS=$(mysql_options dst "$TARGET" "$NEW_USER" "$NEW_PASSWORD" "$NEW_NAME")

    step create create_target
    close_school
    step copy copy_data
    step verify verify_copy
    step repoint repoint_config
else
    grep -qxF "open" "$STATE_FILE" || CLOSE_STARTED=1
    log "The configuration already points at the new database; resuming after that step."
fi

step schema check_schema
step open open_school
step health health_check

if [ -f "$SOURCE_FILE" ]; then
    OLD_NAME=$(sed -n 's/^db_name=//p' "$SOURCE_FILE")
    OLD_USER=$(sed -n 's/^db_user=//p' "$SOURCE_FILE")
else
    OLD_NAME="$SRC_NAME"
    OLD_USER="$SRC_USER"
fi

log "$DOMAIN now runs on the database server $(ini_get "$CONFIG" db_host)."
cat <<DONE

The old local database is untouched. Pointing db_host, db_name, db_user and db_pass in
$CONFIG back at it is a rollback until the school writes anything new.
Once the school has run on the new server for a while, drop the old database on this server:

  DROP DATABASE \`$OLD_NAME\`;
  DROP USER '$OLD_USER'@'localhost';

(Check the user's host first: SELECT user, host FROM mysql.user WHERE user = '$OLD_USER';)
To move this school again later, start with --restart.
DONE
