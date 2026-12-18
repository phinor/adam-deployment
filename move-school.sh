#!/bin/bash
# Moves a school from another web server to this one. Run as root (with sudo, from your own
# account) on the destination. The school's database must already be on one of ADAM's MySQL
# servers (move-database.sh does that on the source).
#
#   sudo ./move-school.sh <domain> --from <ssh-destination> [--school <folder>]
#                         [--source-checkout <folder>] [--abort] [--restart]
#
# SSH to the source runs as you, with your key; the source's half is migrate-source.sh from its
# own checkout. The documents are copied while the school is open, then again, briefly, once the
# source is closed. The school is never open on both servers: this server opens it only after
# the source is closed and retired.
#
# A failed run stops and says what state each server is in. Run the same command again to carry
# on at the step that failed. Until the DNS step, --abort reopens the source and removes what this
# run created here.

set -euo pipefail

SCRIPT_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/maintenance.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/mysql.sh"

SCRIPT_NAME="move-school"
PROTOCOL=1
DEFAULT_HELPER="/usr/local/lib/adam-migrate/migrate-source.sh"

usage ()
{
    cat >&2 <<USAGE
Usage: sudo $0 <domain> --from <ssh-destination> [--school <folder>]
                    [--source-checkout <folder>] [--abort] [--restart]

  <domain>         the school, for example school.adam.co.za
  --from           the source server as ssh knows it (user@host, or an alias in ~/.ssh/config)
  --school         the folder name under /var/webdata/adam here (default: the source's, when it
                   follows the standard layout; otherwise asked for)
  --source-checkout
                   the deploy checkout on the source (absolute path), when no crontab there runs
                   its deploy.sh; the source's half of the move runs from it
  --abort          before the DNS step only: reopen the school on the source and remove what this
                   move created here (copied data stays)
  --restart        forget the steps already done and start over (refused once this server has
                   the configuration or the source has been closed: --abort first)

Run it inside tmux or screen: the copies and the close can take a long time, and a dropped SSH
session stops the move part-way.
USAGE
}

DOMAIN=""
FROM=""
SCHOOL_ARG=""
SOURCE_CHECKOUT=""
ABORT=0
RESTART=0
while [ $# -gt 0 ]; do
    case "$1" in
        --from | --school | --source-checkout)
            [ $# -ge 2 ] || { echo "$1 needs a value." >&2; usage; exit 2; }
            case "$1" in
                --from) FROM="$2" ;;
                --school) SCHOOL_ARG="$2" ;;
                *) SOURCE_CHECKOUT="${2%/}" ;;
            esac
            shift 2
            ;;
        --abort) ABORT=1; shift ;;
        --restart) RESTART=1; shift ;;
        -h | --help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; usage; exit 2 ;;
        *)
            if [ -z "$DOMAIN" ]; then DOMAIN="$1"
            else echo "Unexpected argument: $1" >&2; usage; exit 2
            fi
            shift
            ;;
    esac
done

if [ -z "$DOMAIN" ] || [ -z "$FROM" ]; then
    usage
    exit 2
fi
if ! [[ "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
    echo "Invalid domain: $DOMAIN" >&2
    exit 2
fi
# Never an option: ssh would read "-oProxyCommand=..." as one.
if [[ "$FROM" == -* ]] || ! [[ "$FROM" =~ ^[A-Za-z0-9._@:/-]+$ ]]; then
    echo "Invalid --from: $FROM" >&2
    exit 2
fi
if [ -n "$SCHOOL_ARG" ] && ! [[ "$SCHOOL_ARG" =~ ^[A-Za-z0-9]+$ ]]; then
    echo "Invalid --school: use letters and digits only." >&2
    exit 2
fi
if [ -n "$SOURCE_CHECKOUT" ] && { ! [[ "$SOURCE_CHECKOUT" =~ ^/[A-Za-z0-9._/-]+$ ]] || [[ "$SOURCE_CHECKOUT/" == */../* ]]; }; then
    echo "Invalid --source-checkout: give the absolute path of the deploy checkout on the source." >&2
    exit 2
fi
if [ "$ABORT" -eq 1 ] && [ "$RESTART" -eq 1 ]; then
    echo "--abort and --restart cannot be combined." >&2
    exit 2
fi

if [ "${MOVE_ALLOW_NON_ROOT:-}" != "1" ] && [ "$(id -u)" -ne 0 ]; then
    error_exit "Run this script as root (sudo)."
fi
if [ -z "${SUDO_USER:-}" ] || [ "$SUDO_USER" = "root" ]; then
    error_exit "Run this script with sudo from your own account: SSH to the source uses your key."
fi

load_deploy_conf
WEBDATA="${MOVE_WEBDATA_DIR:-$WEB_DATA_DIR}"
APACHE_DIR="${MOVE_APACHE_DIR:-/etc/apache2/sites-available}"
WEB_OWNER="${MOVE_WEB_OWNER:-$FPM_USER:$FPM_GROUP}"
KEYRING_GROUP="${ADAM_KEYRING_GROUP:-$FPM_GROUP}"
export CONFIGS_GROUP="${CONFIGS_GROUP:-$FPM_GROUP}"
REMOTE_SSH="${MOVE_REMOTE_CMD:-sudo -u $SUDO_USER ssh}"
RSYNC="${MOVE_RSYNC_CMD:-rsync}"
RSYNC_SSH="sudo -u $SUDO_USER ssh"
RESOLVE="${MOVE_RESOLVE_CMD:-getent ahosts}"
CONFIG="$CONFIGS_DIR/config.$DOMAIN.ini"
KEYRING="$CONFIGS_DIR/keyring.$DOMAIN.ini"
SITE="$APACHE_DIR/$DOMAIN.conf"
MIGRATIONS_DIR=$(migrate_dir) || error_exit "Cannot use the folder for this move's records."
INSPECT_FILE="$MIGRATIONS_DIR/$DOMAIN.$SCRIPT_NAME.inspect"
VARS_FILE="$MIGRATIONS_DIR/$DOMAIN.$SCRIPT_NAME.vars"

state_init "$DOMAIN" "$SCRIPT_NAME"
if [ "$RESTART" -eq 1 ]; then
    # Forgetting these would leave the source closed, or files here, with nothing to undo them.
    if grep -qxE 'dns|retiring|retire' "$STATE_FILE"; then
        error_exit "The move of $DOMAIN is past the DNS switch: --restart is refused. Run the same command without --restart to finish it, or finish it by hand."
    fi
    if grep -qxE 'config_written|site_written|closing|close' "$STATE_FILE"; then
        error_exit "The move of $DOMAIN has already set up this server or closed the source: --restart is refused. Run it with --abort first, then start again."
    fi
    state_reset
    rm -f "$INSPECT_FILE" "$VARS_FILE"
    log "Restarting: forgot the steps recorded for $DOMAIN." > /dev/null
fi

has_step () { grep -qxF -- "$1" "$STATE_FILE" 2> /dev/null; }
# mark <name>: records a fact at once (step records only after its function returns).
mark () { has_step "$1" || echo "$1" >> "$STATE_FILE"; }
forget_step ()
{
    local kept
    kept=$(grep -vxF -- "$1" "$STATE_FILE" || true)
    if [ -n "$kept" ]; then printf '%s\n' "$kept" > "$STATE_FILE"; else : > "$STATE_FILE"; fi
}

# --- What this move remembers between runs (never a password) ---

declare -A VARS=() INFO=()
WARNINGS=()

# load_kv <file> <array>: reads key=value lines; warning= lines go to WARNINGS.
load_kv ()
{
    local file="$1" line
    local -n map="$2"
    [ -f "$file" ] || return 0
    while IFS= read -r line; do
        line="${line%$'\r'}"
        [[ "$line" == *=* ]] || continue
        if [ "${line%%=*}" = "warning" ]; then
            WARNINGS+=("${line#*=}")
        else
            # A name reference: this fills the caller's array.
            # shellcheck disable=SC2034
            map["${line%%=*}"]="${line#*=}"
        fi
    done < "$file"
}

save_var ()
{
    local key
    VARS["$1"]="$2"
    (
        umask 077
        for key in "${!VARS[@]}"; do printf '%s=%s\n' "$key" "${VARS[$key]}"; done > "$VARS_FILE"
    )
}

load_kv "$VARS_FILE" VARS
if [ -n "${VARS[from]:-}" ] && [ "${VARS[from]}" != "$FROM" ]; then
    error_exit "This move of $DOMAIN was started from ${VARS[from]}, not $FROM. Give --from ${VARS[from]}, or --restart."
fi
SOURCE_CHECKOUT="${SOURCE_CHECKOUT:-${VARS[source_checkout]:-}}"

# --- Reaching the source ---

# remote_shell <command>: a plain command on the source, as the operator.
remote_shell ()
{
    # The prefix is meant to split into words.
    # shellcheck disable=SC2086
    $REMOTE_SSH "$FROM" "$1"
}

# remote <subcommand> [argument]: the installed helper, as root, without a password or a tty.
# Prints the helper's key=value lines after checking the protocol line.
remote ()
{
    local sub="$1" out first
    shift
    # shellcheck disable=SC2086
    out=$($REMOTE_SSH "$FROM" sudo -n "${VARS[helper]:-$DEFAULT_HELPER}" "$sub" "$DOMAIN" "$@") || return 1
    first=$(head -n 1 <<< "$out" | tr -d '\r')
    if [ "$first" != "protocol=$PROTOCOL" ] && [ "$sub" != "inspect" ]; then
        echo "The source answered '$sub' with '$first', not protocol=$PROTOCOL." >&2
        return 1
    fi
    printf '%s\n' "$out"
}

# sender_path: the --rsync-path that reads on the source as root, through the helper's
# rsync-sender (the sudoers rule allows that, never rsync itself).
sender_path ()
{
    local helper="${VARS[helper]:-$DEFAULT_HELPER}"
    echo "sudo -n ${helper%/*}/rsync-sender"
}

# fetch_file <source-path> <local-path>: one file from the source, read as root there; arrives 0600.
fetch_file ()
{
    ( umask 077; $RSYNC -e "$RSYNC_SSH" --rsync-path="$(sender_path)" "$FROM:$1" "$2" )
}

# copy_tree <source-folder> <local-folder> [rsync options]: the folder's contents, owners by name.
# With VANISHED_OK=1, rsync's exit 24 (files that vanished while it ran) counts as success: right
# for the warm copy, which runs while the school is open; the final copy catches up.
copy_tree ()
{
    local src="${1%/}" dst="${2%/}" rc=0
    shift 2
    mkdir -p "$dst"
    $RSYNC -aH --info=progress2 -e "$RSYNC_SSH" --rsync-path="$(sender_path)" "$@" "$FROM:$src/" "$dst/" || rc=$?
    if [ "$rc" -eq 24 ] && [ "${VANISHED_OK:-0}" = "1" ]; then
        warn "Some files in $src vanished on $FROM while they were copied (the school is open). The final copy catches up."
        rc=0
    fi
    [ "$rc" -eq 0 ] || error_exit "Copying $src from $FROM failed (rsync exit $rc)."
    chown "$WEB_OWNER" "$dst"
    chmod 750 "$dst"
}

# link_config: runs sync-configs.sh as the owner of $CONFIGS_DIR. Run as root it could create
# configs/replaced/ owned by root, and deploy.sh (the deploy user) could no longer write there.
link_config ()
{
    local owner
    owner=$(configs_owner)
    with_deploy_lock sudo -u "$owner" "$SCRIPT_DIR/sync-configs.sh" "$CONFIGS_DIR" "$LIVE_DIR" "$LIVE_DIR" > /dev/null || \
        error_exit "sync-configs.sh failed, or deploy.mutex could not be taken (see above)."
}

configs_owner ()
{
    local owner
    owner=$(stat -c %U "$CONFIGS_DIR") || error_exit "Cannot read $CONFIGS_DIR."
    [ "$owner" != "root" ] || error_exit "$CONFIGS_DIR belongs to root. It must belong to the deploy user (see deploy.sh)."
    echo "$owner"
}

# --- What to say when a run stops ---

FINISH_NEEDED=0

print_state ()
{
    local src dst report line
    if has_step retiring && ! has_step retire; then
        src="CLOSED and being retired: its configuration may already be in configs/retired/. A re-run calls retire again."
    elif has_step retire; then
        src="RETIRED: closed, its configuration moved to configs/retired/ and its cron line commented out."
    elif has_step close || has_step closing; then
        src="CLOSED (in maintenance mode), or closing. It stays closed; nothing here reopens it."
    else
        src="open, serving the school as before."
    fi
    if has_step open; then
        dst="open, serving the school."
    elif has_step dest_close; then
        dst="holds the school's configuration$(has_step site_written && echo " and Apache site"), and is CLOSED (in maintenance mode)."
    elif has_step config_written; then
        dst="holds the school's configuration but no Apache site, so nothing reaches it; not yet in maintenance mode."
    else
        dst="not set up for the school."
    fi
    report=$(
        echo "The move of $DOMAIN stopped."
        echo "  Source ($FROM): $src"
        echo "  This server: $dst"
        echo "To carry on, fix the cause and run the same command again: it resumes at the step that failed."
        if has_step dns; then
            echo "The move is past the DNS switch and cannot be aborted: finish it."
        else
            echo "To abandon the move instead: sudo $0 $DOMAIN --from $FROM --abort"
        fi
    )
    printf '\n%s\n' "$report" >&2
    # Also in the log: after a hang-up, the terminal that showed the report is gone.
    while IFS= read -r line; do
        log "$line" > /dev/null
    done <<< "$report"
}

on_exit ()
{
    local rc=$?
    # A second signal (a hang-up after an interrupt) must not cut the clean-up and report short.
    trap '' HUP INT TERM
    trap - EXIT
    set +e
    mysql_tmp_cleanup
    if [ "$rc" -ne 0 ]; then
        if [ "$FINISH_NEEDED" -eq 1 ]; then
            # The sudoers rule must not outlive this run. A re-run prepares again.
            if remote finish > /dev/null; then
                log "Removed the sudoers rule on $FROM." > /dev/null
            elif has_step retiring; then
                warn "Could not reach the helper on $FROM; retire may already have removed it. Check that /etc/sudoers.d/adam-migrate is gone there."
            elif ! has_step prepare; then
                warn "prepare did not finish on $FROM, so the sudoers rule may not exist. If /etc/sudoers.d/adam-migrate exists there, run: sudo ${VARS[helper]:-$DEFAULT_HELPER} finish $DOMAIN (it also expires by itself after 24 hours)."
            else
                warn "Could not remove the sudoers rule on $FROM. Run there: sudo ${VARS[helper]:-$DEFAULT_HELPER} finish $DOMAIN"
            fi
            forget_step prepare
        fi
        print_state
    fi
    exit "$rc"
}

# --- Steps ---

prepare_source ()
{
    local info user deploy_dir out helper

    info=$(remote_shell 'id -un; crontab -l 2>/dev/null || true') || \
        error_exit "Cannot reach $FROM over SSH as $SUDO_USER."
    user=$(head -n 1 <<< "$info" | tr -d '\r')
    [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]] || error_exit "Could not read the user name on $FROM (got '$user')."
    # The deploy cron line: "cd <dir> && git pull && ./deploy.sh".
    deploy_dir=$(tail -n +2 <<< "$info" | tr -d '\r' | grep -v '^[[:space:]]*#' | grep 'deploy\.sh' | \
        sed -n 's/.*cd \([^ ;&]*\) *&&.*/\1/p' | head -n 1 || true)
    deploy_dir="${SOURCE_CHECKOUT:-${deploy_dir:-~/deploy}}"
    [[ "$deploy_dir" =~ ^[A-Za-z0-9._/~-]+$ ]] || error_exit "Unexpected deploy folder on $FROM: $deploy_dir"

    echo "Preparing $FROM: type your sudo password there when asked." >&2
    # From here the rule may exist on the source, even if the answer below never arrives.
    FINISH_NEEDED=1
    # Through a tty the output mixes stdout and stderr and ends lines in \r. tee shows the prompt.
    out=$($REMOTE_SSH -t "$FROM" sudo "$deploy_dir/migrate-source.sh" prepare "$DOMAIN" "$user" | tee /dev/stderr) || \
        error_exit "prepare failed on $FROM (its message is above)."
    helper=$(printf '%s\n' "$out" | tr -d '\r' | grep '^helper=' | head -n 1 | cut -d= -f2- || true)
    save_var from "$FROM"
    save_var ssh_user "$user"
    save_var deploy_dir "$deploy_dir"
    save_var helper "${helper:-$DEFAULT_HELPER}"
    [ -z "$SOURCE_CHECKOUT" ] || save_var source_checkout "$SOURCE_CHECKOUT"
}

check_destination ()
{
    local release owner report
    command -v jq > /dev/null || error_exit "jq is not installed here."
    [ -L "$LIVE_DIR" ] && [ -d "$LIVE_DIR" ] || error_exit "$LIVE_DIR is not a link to a deployed release. Run deploy.sh first."
    [ -d "$CONFIGS_DIR" ] || error_exit "$CONFIGS_DIR does not exist. Run deploy.sh first."
    owner=$(configs_owner)
    # The deploy.sh that matters is the one cron runs here, not necessarily this checkout's.
    report=$(locks_carried_report "" "$owner" root)
    case "${report%% *}" in
        yes) ;;
        no) error_exit "A deploy.sh that cron runs here does not carry maintenance locks (checked: ${report#* }). Update that checkout first." ;;
        *)
            deploy_script_carries_locks "$SCRIPT_DIR/deploy.sh" || \
                error_exit "This server's deploy.sh ($SCRIPT_DIR/deploy.sh) does not carry maintenance locks. Update this checkout first."
            warn "No crontab of $owner or root runs deploy.sh here; checked $SCRIPT_DIR/deploy.sh instead."
            ;;
    esac

    release=$(tr -d '[:space:]' < "$APP_BASE_DIR/current.txt" 2> /dev/null || true)
    if [ -z "${INFO[release]:-}" ] || [ "${INFO[release]}" != "$release" ]; then
        error_exit "The ADAM releases differ: $FROM runs '${INFO[release]:-}', this server runs '$release'. Bring both to the latest release first."
    fi
    if ! has_step config_written && { [ -e "$CONFIG" ] || [ -L "$LIVE_DIR/config.$DOMAIN.ini" ]; }; then
        error_exit "This server already has a configuration for $DOMAIN ($CONFIG), and this move did not create it."
    fi
    if ! has_step site_written && [ -e "$SITE" ]; then
        error_exit "This server already has an Apache site for $DOMAIN ($SITE), and this move did not create it."
    fi
}

check_source ()
{
    local alias
    [ "${INFO[protocol]:-}" = "$PROTOCOL" ] || \
        error_exit "The source's migrate-source.sh speaks protocol '${INFO[protocol]:-}', this script $PROTOCOL. Update both checkouts (git pull)."
    [ "${INFO[db_local]:-}" != "yes" ] || \
        error_exit "The database of $DOMAIN is on $FROM itself (db_host = ${INFO[db_host]:-}). Move it first: run move-database.sh on $FROM."
    if [ "${INFO[locks_carried]:-}" = "unknown" ]; then
        error_exit "No crontab on $FROM runs deploy.sh, so there is no telling whether its deployments would reopen the closed school. Give --source-checkout <path> with the deploy checkout on $FROM."
    fi
    [ "${INFO[locks_carried]:-}" = "yes" ] || \
        error_exit "A deploy.sh on $FROM does not carry maintenance locks (${INFO[deploy_scripts]:-its deploy checkout}), so its next deployment would reopen the closed school. Update that checkout first."
    [ "${INFO[storage_keys]:-}" != "yes" ] || \
        error_exit "The configuration of $DOMAIN declares storage[...] keys. Move this school by hand."
    [ "${INFO[document_disks]:-0}" -le 1 ] || \
        error_exit "The documents of $DOMAIN are on ${INFO[document_disks]} disks. Move this school by hand."
    [ "${INFO[mirrored]:-}" != "yes" ] || \
        error_exit "The database ${INFO[db_name]:-} is part of ADAM's database mirroring (db_mirrors.php). Move it by hand, as a group."
    [ -n "${INFO[config]:-}" ] || error_exit "The source did not report its configuration file."
    for alias in ${INFO[aliases]:-}; do
        [[ "$alias" =~ ^[A-Za-z0-9.-]+$ ]] || error_exit "Unexpected ServerAlias on $FROM: $alias. Move this school by hand."
    done
}

# resolve_school: the folder name under $WEBDATA/adam, chosen once.
resolve_school ()
{
    local school="${VARS[school]:-}"
    if [ -n "$school" ]; then
        [ -z "$SCHOOL_ARG" ] || [ "$SCHOOL_ARG" = "$school" ] || \
            error_exit "This move uses the folder '$school'; --school $SCHOOL_ARG differs. Use --restart to change it."
    else
        school="${SCHOOL_ARG:-${INFO[school_folder]:-}}"
        if [ -z "$school" ]; then
            echo -n "The source does not use the standard folders. Folder name for $DOMAIN under $WEBDATA/adam: " >&2
            read -r school || error_exit "No folder name given."
        fi
        [[ "$school" =~ ^[A-Za-z0-9]+$ ]] || error_exit "Invalid folder name: $school"
        if [ -e "$WEBDATA/adam/$school" ]; then
            error_exit "$WEBDATA/adam/$school already exists here; another school may use it. Give --school with another name, or remove it if it holds an earlier copy of this school."
        fi
        save_var school "$school"
    fi
    SCHOOL="$school"
    DEST_DIR="$WEBDATA/adam/$SCHOOL"
    DEST_DOCREP="$DEST_DIR/docrep"
    DEST_BACKUP="$DEST_DIR/backup"
    DEST_TEMP="$WEBDATA/temp/$SCHOOL"
}

# Thumbnails and exports regenerate: leave them out when they live under the documents root.
EXCLUDES=()
set_excludes ()
{
    local docs="${INFO[store_documents_root]:-}" store root
    docs="${docs%/}"
    EXCLUDES=()
    for store in thumbnails exports; do
        root="${INFO[store_${store}_root]:-}"
        root="${root%/}"
        [ -n "$root" ] && [ -n "$docs" ] && [ "$root" != "$docs" ] || continue
        case "$root" in
            "$docs"/*) EXCLUDES+=("--exclude=/${root#"$docs"/}/") ;;
        esac
    done
}

documents_local () { [ -n "${INFO[store_documents_root]:-}" ] && [ "${INFO[store_documents_disk]:-}" = "local" ]; }

check_space ()
{
    local probe need=0 size have existing=0 src
    mkdir -p "$WEBDATA"
    probe=$(mktemp -d)
    for src in "$(documents_local && echo "${INFO[store_documents_root]}")" "${INFO[backup_dir]:-}"; do
        [ -n "$src" ] || continue
        size=$($RSYNC -aH --dry-run --stats -e "$RSYNC_SSH" --rsync-path="$(sender_path)" ${EXCLUDES[@]+"${EXCLUDES[@]}"} \
            "$FROM:${src%/}/" "$probe/copy/" | sed -n 's/^Total file size: \([0-9,.]*\) bytes.*/\1/p' | tr -d ',.') || true
        [ -n "$size" ] || { rm -rf "$probe"; error_exit "Could not measure $src on $FROM."; }
        need=$((need + size))
    done
    rm -rf "$probe"
    [ -d "$DEST_DIR" ] && existing=$(du -sb "$DEST_DIR" | awk '{print $1}')
    need=$((need + need / 10 - existing))
    have=$(df -B1 --output=avail "$WEBDATA" | tail -n 1 | tr -d ' ')
    if [ "$have" -lt "$need" ]; then
        error_exit "Not enough space in $WEBDATA: the copy needs $need bytes (with 10 % to spare), $have are free."
    fi
    log "Space: the copy needs $need bytes with 10 % to spare; $have are free."
}

inspect_source ()
{
    local out w
    out=$(remote inspect ${SOURCE_CHECKOUT:+"$SOURCE_CHECKOUT"}) || error_exit "inspect failed on $FROM (its message is above)."
    ( umask 077; printf '%s\n' "$out" > "$INSPECT_FILE" )
    INFO=()
    WARNINGS=()
    load_kv "$INSPECT_FILE" INFO
    check_source
    check_destination
    for w in ${WARNINGS[@]+"${WARNINGS[@]}"}; do warn "$FROM: $w"; done
    resolve_school
    set_excludes
    check_space
}

sql_quote () { local s="${1//\\/\\\\}"; printf '%s' "${s//\'/\'\'}"; }

# Spec step 2: the school's own login must work from here.
db_access ()
{
    local cfg="$MYSQL_TMP/source-config.ini" user pass name host opts address answer
    fetch_file "${INFO[config]}" "$cfg" || error_exit "Could not copy the configuration from $FROM."
    user=$(ini_get "$cfg" db_user) || error_exit "db_user is missing from the source's configuration."
    pass=$(ini_get "$cfg" db_pass) || error_exit "db_pass is missing from the source's configuration."
    name="${INFO[db_name]}"
    host="${VARS[db_host]:-${INFO[db_host]}}"
    save_var db_user "$user"

    opts=$(mysql_options school "$host" "$user" "$pass" "$name")
    if mysql_try_login "$opts"; then
        log "The school's database login works from here."
        return 0
    fi
    # A server error number (1xxx, 3xxx and up) means the server answered; 2xxx is the client's.
    while ! grep -qE 'ERROR (1[0-9]{3}|[3-9][0-9]{3})' <<< "$MYSQL_LAST_ERROR"; do
        echo "$host does not answer from here: $MYSQL_LAST_ERROR" >&2
        echo -n "Address of the database server that answers from this machine: " >&2
        read -r answer < "${MYSQL_INPUT:-/dev/stdin}" || error_exit "No address given."
        [[ "$answer" =~ ^[A-Za-z0-9._:-]+$ ]] || { echo "Not a host name or address." >&2; continue; }
        host="$answer"
        opts=$(mysql_options school "$host" "$user" "$pass" "$name")
        if mysql_try_login "$opts"; then
            break
        fi
    done
    [ "$host" = "${INFO[db_host]}" ] || save_var db_host "$host"
    if [ -n "$MYSQL_LAST_ERROR" ]; then
        address=$(mysql_grant_address "$opts")
        print_sql_and_wait "$opts" "CREATE USER '$user'@'$address' IDENTIFIED BY '$(sql_quote "$pass")';
GRANT ALL ON \`$name\`.* TO '$user'@'$address';"
    fi
    log "The school's database login works from here (db_host $host)."
}

ensure_keyring ()
{
    local out keyring
    out=$(remote keyring) || error_exit "keyring failed on $FROM (its message is above)."
    keyring=$(sed -n 's/^keyring=//p' <<< "$out" | tr -d '\r' | head -n 1)
    [ -n "$keyring" ] || error_exit "The source reported no keyring path."
    save_var keyring "$keyring"
}

make_folders ()
{
    local dir
    for dir in "$DEST_DIR" "$DEST_DOCREP" "$DEST_BACKUP" "$DEST_TEMP"; do
        mkdir -p "$dir"
        chown "$WEB_OWNER" "$dir"
        chmod 750 "$dir"
    done
}

# copy_data [rsync options]: the documents root (with staging) and the backups.
copy_data ()
{
    if documents_local; then
        copy_tree "${INFO[store_documents_root]}" "$DEST_DOCREP" ${EXCLUDES[@]+"${EXCLUDES[@]}"} "$@"
    else
        warn "Documents not copied: their disk is '${INFO[store_documents_disk]:-}' (not local)."
    fi
    if [ -n "${INFO[backup_dir]:-}" ]; then
        copy_tree "${INFO[backup_dir]}" "$DEST_BACKUP" "$@"
    else
        warn "No backup folder (cron_backup_location) on $FROM: no backups copied."
    fi
}

warm_copy () { VANISHED_OK=1 copy_data; }
final_copy () { copy_data --delete; }

# stage_dir: a private folder (inside the 0700 temporary folder) for files on their way into
# configs/, which the deploy user controls. Nothing is written, chowned or chmodded inside
# configs/ except through install_into_configs.
stage_dir ()
{
    local dir="$MYSQL_TMP/stage"
    [ -d "$dir" ] || ( umask 077; mkdir "$dir" )
    echo "$dir"
}

install_keyring ()
{
    local owner tmp
    owner=$(configs_owner)
    tmp="$(stage_dir)/keyring.ini"
    rm -f "$tmp"
    fetch_file "${VARS[keyring]:?no keyring path recorded}" "$tmp" || error_exit "Could not copy the keyring from $FROM."
    install_into_configs "$tmp" "$KEYRING" "$owner" "$KEYRING_GROUP" 0640 || error_exit "Could not install the keyring as $KEYRING."
    rm -f "$tmp"
}

install_config ()
{
    local owner staged
    owner=$(configs_owner)
    staged="$(stage_dir)/config.ini"
    rm -f "$staged"
    fetch_file "${INFO[config]}" "$staged" || error_exit "Could not copy the configuration from $FROM."
    if ! { ini_set "$staged" configuration installdir "$LIVE_DIR/" &&
           ini_set "$staged" settings "settings [ dir_temp ]" "$DEST_TEMP/" &&
           ini_set "$staged" settings "settings [ cron_backup_location ]" "$DEST_BACKUP/" &&
           ini_set "$staged" settings "settings [ docrep_location ]" "$DEST_DOCREP/" &&
           { [ -z "${VARS[db_host]:-}" ] || ini_set "$staged" database db_host "${VARS[db_host]}"; }; }; then
        rm -f "$staged"
        error_exit "Could not rewrite the folders in the configuration."
    fi
    mark config_written
    install_into_configs "$staged" "$CONFIG" "$owner" "$CONFIGS_GROUP" 0640 || error_exit "Could not install the configuration as $CONFIG."
    rm -f "$staged"
    install_keyring
    link_config
    [ -L "$LIVE_DIR/config.$DOMAIN.ini" ] || error_exit "The configuration is not linked into $LIVE_DIR."
    log "Configuration of $DOMAIN written to $CONFIG and linked into $LIVE_DIR."
}

close_destination ()
{
    with_deploy_lock adam "$DOMAIN" maintenance:enable "Moving from $FROM" || error_exit "Could not close $DOMAIN here."
}

write_site ()
{
    local alias_line=""
    [ -z "${INFO[aliases]:-}" ] || alias_line="ServerAlias ${INFO[aliases]}"
    mark site_written
    cat > "$SITE.tmp" <<EOF
<VirtualHost *:80>
    ServerName $DOMAIN
    $alias_line
    DocumentRoot "$LIVE_DIR"
    <Directory "$LIVE_DIR">
        Options FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>
    ErrorLog \${APACHE_LOG_DIR}/$DOMAIN-error.log
    CustomLog \${APACHE_LOG_DIR}/$DOMAIN-access.log combined
</VirtualHost>
EOF
    mv -f "$SITE.tmp" "$SITE"
    a2ensite "$DOMAIN.conf" > /dev/null || error_exit "a2ensite $DOMAIN.conf failed."
    if ! apache2ctl configtest; then
        # Never leave a site enabled that breaks the next reload of every other site.
        a2dissite "$DOMAIN.conf" > /dev/null || true
        rm -f "$SITE"
        error_exit "The Apache configuration test failed with the new site, so it was disabled and removed again; Apache was not reloaded."
    fi
    service apache2 reload || error_exit "Apache did not reload."
}

close_source ()
{
    # Recorded first: a signal or a lost answer from here on may leave the source closed.
    mark closing
    log "Closing $DOMAIN on $FROM. From here the school is down."
    remote close > /dev/null || error_exit "close failed on $FROM (its message is above)."
}

# drain_source: requests on the source that passed ADAM's maintenance check just before the close
# may still write. Waits, with the school's own database login from this server's copy of the
# configuration, until none is at work.
drain_source ()
{
    local host user pass name opts
    host=$(ini_get "$CONFIG" db_host) || error_exit "db_host is missing from $CONFIG."
    user=$(ini_get "$CONFIG" db_user) || error_exit "db_user is missing from $CONFIG."
    pass=$(ini_get "$CONFIG" db_pass) || error_exit "db_pass is missing from $CONFIG."
    name=$(ini_get "$CONFIG" db_name) || error_exit "db_name is missing from $CONFIG."
    opts=$(mysql_options drain "$host" "$user" "$pass" "$name") || error_exit "Could not write the database options file."
    wait_for_requests_to_drain "$opts" "$DOMAIN"
}

# certificate_names: the names the certificate is to cover, the domain first.
certificate_names ()
{
    local name
    echo "$DOMAIN"
    for name in ${INFO[aliases]:-}; do echo "$name"; done
}

# warn_unresolved_names: a name that does not resolve at all cannot get a certificate. Said before
# the close, while there is still time to fix it or to plan to leave it out.
warn_unresolved_names ()
{
    local name
    for name in $(certificate_names); do
        # The command is meant to split into words.
        # shellcheck disable=SC2086
        if ! $RESOLVE "$name" > /dev/null 2>&1; then
            warn "$name does not resolve. The certificate cannot cover it until its DNS exists; at the certificate step you can leave it out."
        fi
    done
}

check_keyring ()
{
    local owner
    install_keyring
    owner=$(configs_owner)
    # www-data cannot write in $CONFIGS_DIR, so the check runs as its owner.
    ADAM_CMD="${ADAM_CMD:-sudo -u $owner php $LIVE_DIR/adam}" adam "$DOMAIN" secrets:check || \
        error_exit "secrets:check failed for $DOMAIN here."
}

run_checks ()
{
    local out
    out=$(adam "$DOMAIN" schema:status 2>&1) || { echo "$out" >&2; error_exit "schema:status failed here."; }
    grep -qF "Schema is up to date" <<< "$out" || { echo "$out" >&2; error_exit "schema:status does not report the schema up to date."; }

    verify_documents "The school stays closed on both servers."
    log "Checks passed: schema up to date, all documents present."
}

# verify_documents <what-state-to-report>: every document the database lists is present here.
# Prints the first 20 missing ones and stops otherwise.
verify_documents ()
{
    local status missing present total
    status=$(adam "$DOMAIN" docrep:storage-status --verify --json) || error_exit "docrep:storage-status failed here. $1"
    missing=$(jq -r '.verification.missing | length' <<< "$status") || error_exit "docrep:storage-status gave output that is not understood. $1"
    present=$(jq -r '.verification.present' <<< "$status")
    total=$(jq -r '[.documents[]] | add // 0' <<< "$status")
    if [ "$missing" != "0" ]; then
        echo "Missing here (the first 20):" >&2
        jq -c '.verification.missing[:20][]' <<< "$status" >&2 || true
        error_exit "$missing documents are missing here. $1"
    fi
    [ "$present" = "$total" ] || error_exit "$present documents found here, but the database lists $total. $1"
    log "All $total documents are present here."
}

# precheck_documents: the same check after the warm copy, while the source is still open, so a
# document missing on the source too (a stale row) stops the move before any downtime. A failure
# forgets the warm copy, so a re-run copies what changed and checks again.
precheck_documents ()
{
    local state="$DOMAIN is still OPEN on $FROM; nothing was closed there."
    if has_step closing; then
        state="$DOMAIN may be CLOSED on $FROM: an earlier run was stopped while closing it."
    fi
    if ! ( verify_documents "$state Check whether these files exist on $FROM, then run the same command again." ); then
        forget_step warm_copy
        exit 1
    fi
}

ask_dns ()
{
    local address name
    address=$(hostname -I 2> /dev/null | awk '{print $1}')
    [ -n "$address" ] || address="this server's address"
    cat >&2 <<EOF

=================================================================
 ACTION REQUIRED: DNS
=================================================================
$DOMAIN is closed on both servers. Point its DNS at this server ($address):
  $DOMAIN
EOF
    for name in ${INFO[aliases]:-}; do echo "  $name" >&2; done
    echo "(For a Cloudflare custom hostname, change its custom origin's record.)" >&2
    echo "The certificate will cover: $(certificate_names | paste -sd ' ' -)" >&2
    echo -n "Press Enter once DNS points here: " >&2
    read -r _ || error_exit "No input to wait on."
}

get_certificate ()
{
    local -a names=() args=() kept=()
    local name other answer drop command
    mapfile -t names < <(certificate_names)
    if [ -n "${INFO[aliases]:-}" ]; then
        cat >&2 <<EOF

=================================================================
 ACTION REQUIRED: CLOUDFLARE, BEFORE THE CERTIFICATE
=================================================================
If any of these names is a Cloudflare custom origin: ${INFO[aliases]}
Let's Encrypt checks it through Cloudflare, which answers with error 526 while this server
has no certificate for it. In the adam.co.za zone, add a temporary Configuration Rule:
    When: http.host eq "<that name>"
    Then: SSL = Full
Delete the rule once this script has finished.
-----------------------------------------------------------------
EOF
        echo -n "Press Enter once the rule is in place (or none is needed): " >&2
        read -r _ || error_exit "No input to wait on."
    fi
    while true; do
        args=()
        for name in "${names[@]}"; do args+=(-d "$name"); done
        if certbot --apache --cert-name "$DOMAIN" "${args[@]}"; then
            return 0
        fi
        command="sudo certbot --apache --cert-name $DOMAIN ${args[*]}"
        cat >&2 <<EOF

certbot failed (above). The school is closed on both servers. Names asked for: ${names[*]}
  1  try again (once DNS for every name points here)
  2  leave out some of the aliases, then try again
  3  carry on without a certificate: the school opens over HTTP only; run certbot later
EOF
        echo -n "Choose 1, 2 or 3 [1]: " >&2
        read -r answer || error_exit "No input to wait on. The school is closed on both servers; run the same command again."
        case "$answer" in
            "" | 1) ;;
            2)
                echo -n "Aliases to leave out (separated by spaces): " >&2
                read -r drop || error_exit "No input to wait on."
                for name in $drop; do
                    if [ "$name" = "$DOMAIN" ]; then
                        echo "$DOMAIN itself cannot be left out." >&2
                    elif grep -qxF -- "$name" < <(printf '%s\n' "${names[@]}"); then
                        kept=()
                        for other in "${names[@]}"; do [ "$other" = "$name" ] || kept+=("$other"); done
                        names=("${kept[@]}")
                        log "Left $name out of the certificate."
                    else
                        echo "$name is not on the certificate." >&2
                    fi
                done
                ;;
            3)
                save_var certificate_later "$command"
                warn "No certificate yet: $DOMAIN opens over HTTP only. Once DNS points here, run: $command"
                return 0
                ;;
            *) echo "Not a choice: $answer" >&2 ;;
        esac
    done
}

install_cron ()
{
    local entry="* * * * * php $LIVE_DIR/cron.php --config=$DOMAIN > /dev/null 2>&1" current
    current=$(crontab -l -u www-data 2> /dev/null || true)
    {
        [ -z "$current" ] || printf '%s\n' "$current" | grep -vE -- "--config=${DOMAIN//./\\.}([[:space:]]|\$)" || true
        echo "$entry"
    } | crontab -u www-data - || error_exit "Could not write www-data's crontab."
    log "Cron installed for $DOMAIN."
}

retire_source ()
{
    local me
    me=$(hostname -f 2> /dev/null || hostname)
    me="${me%.}"
    [[ "$me" =~ ^[A-Za-z0-9._-]+$ ]] || me="new-server"
    # Marked first: retire may move the configuration away and then fail, or succeed with its
    # answer lost. Either way the source can no longer be closed again; a re-run calls retire
    # again (it is safe to repeat) and carries on.
    [ -n "${VARS[retired_on]:-}" ] || save_var retired_on "$(date +%F)"
    mark retiring
    remote retire "$me" > /dev/null || error_exit "retire failed on $FROM (its message is above)."
    # retire removed the sudoers rule and the helper.
    FINISH_NEEDED=0
}

open_school ()
{
    adam "$DOMAIN" maintenance:disable || error_exit "Could not open $DOMAIN here."
    log "Opened $DOMAIN on this server."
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

# --- Abort ---

abort_move ()
{
    if has_step dns; then
        error_exit "The move of $DOMAIN is past the DNS switch: it can no longer be aborted. Run the same command without --abort to finish it."
    fi
    if [ ! -s "$STATE_FILE" ]; then
        log "Nothing is recorded for a move of $DOMAIN; nothing to abort."
        return 0
    fi

    # This server first, so nothing here can serve the school once the source reopens.
    if has_step site_written; then
        a2dissite "$DOMAIN.conf" > /dev/null || true
        rm -f "$SITE"
        if apache2ctl configtest; then service apache2 reload || true; fi
        log "Removed the Apache site $SITE."
    fi
    if has_step config_written; then
        rm -f "$CONFIG" "$KEYRING"
        link_config
        [ ! -L "$LIVE_DIR/config.$DOMAIN.ini" ] || error_exit "$LIVE_DIR/config.$DOMAIN.ini is still there."
        rm -f "$LIVE_DIR/.maintenance.$DOMAIN"
        log "Removed the configuration, keyring and maintenance lock of $DOMAIN here."
    fi

    # The source, only when this move began to close it: a source never closed is left alone.
    if has_step closing || has_step close; then
        # A failed run removed the sudoers rule, so prepare again when needed.
        step prepare prepare_source
        FINISH_NEEDED=1
        remote reopen > /dev/null || error_exit "reopen failed on $FROM (its message is above)."
        log "Reopened $DOMAIN on $FROM."
        FINISH_NEEDED=0
        remote finish > /dev/null || warn "Could not remove the sudoers rule on $FROM. Run there: sudo ${VARS[helper]:-$DEFAULT_HELPER} finish $DOMAIN"
        echo "Aborted: $DOMAIN is open on $FROM again." >&2
    else
        if has_step prepare; then
            remote finish > /dev/null || warn "Could not remove the sudoers rule on $FROM. Run there: sudo ${VARS[helper]:-$DEFAULT_HELPER} finish $DOMAIN"
        fi
        echo "Aborted: the source was never closed, so $DOMAIN still runs on $FROM as before." >&2
    fi

    state_reset
    rm -f "$INSPECT_FILE" "$VARS_FILE"
    if [ -n "${VARS[school]:-}" ] && [ -d "$WEBDATA/adam/${VARS[school]}" ]; then
        echo "Copied data stays here: $WEBDATA/adam/${VARS[school]} and $WEBDATA/temp/${VARS[school]}. Remove them when no longer wanted: a new move refuses that folder while it exists." >&2
    fi
}

# --- Main ---

mysql_tmp_init
trap on_exit EXIT
# A signal must reach on_exit as a failure: killed by SIGHUP or SIGTERM, bash runs the EXIT trap
# with status 0, which would skip finish and the state report.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$ABORT" -eq 1 ]; then
    abort_move
    exit 0
fi

if ! has_step retire; then
    # prepare_source sets FINISH_NEEDED before it asks the source; a recorded prepare means the
    # rule from an earlier run may still be there.
    step prepare prepare_source
    FINISH_NEEDED=1
fi
step inspect inspect_source
if [ ${#INFO[@]} -eq 0 ]; then
    load_kv "$INSPECT_FILE" INFO
    [ ${#INFO[@]} -gt 0 ] || error_exit "The source's answers ($INSPECT_FILE) are missing. Start over with --restart."
    resolve_school
    set_excludes
fi

step db_access db_access
step keyring ensure_keyring
step folders make_folders
step warm_copy warm_copy
step config install_config
# Closing is a state of the world, not a one-time act: someone may have reopened the school since
# an earlier run. So each run closes this copy again until it opens it, and closes the source
# again until it is retired, repeating the final copy and the checks, which may predate writes.
if ! has_step open; then
    close_destination
    mark dest_close
fi
step apache write_site
if ! has_step retire && ! has_step retiring; then
    if has_step close; then
        forget_step final_copy
        forget_step keyring_check
        forget_step checks
    else
        precheck_documents
    fi
    warn_unresolved_names
    close_source
    mark close
    drain_source
fi
step final_copy final_copy
step keyring_check check_keyring
step checks run_checks
step dns ask_dns
step certificate get_certificate
step cron install_cron
step retire retire_source
step open open_school
step health health_check

# --- Rollback and clean-up ---
SRC_CONFIGS=$(dirname "${INFO[config]}")
SRC_LIVE="$(dirname "$SRC_CONFIGS")/live"
RETIRED="$SRC_CONFIGS/retired/${VARS[retired_on]:-$(date +%F)}"
OWNER=$(configs_owner)
log "$DOMAIN now runs on this server; it is retired on $FROM."
cat <<DONE

$DOMAIN is open on this server and retired on $FROM.

ROLLBACK (only while nothing written here since the move needs keeping):
  1. Here, close the school: sudo -u www-data php $LIVE_DIR/adam maintenance:enable --config=$DOMAIN
  2. Here, stop serving it:
       sudo crontab -u www-data -e     (Here, delete the line with --config=$DOMAIN)
       sudo a2dissite $DOMAIN.conf && sudo systemctl reload apache2   (and $DOMAIN-le-ssl.conf, which certbot made)
       sudo -u $OWNER mkdir -p $CONFIGS_DIR/retired
       sudo -u $OWNER mv $CONFIG $KEYRING $CONFIGS_DIR/retired/
       sudo -u $OWNER $SCRIPT_DIR/sync-configs.sh $CONFIGS_DIR $LIVE_DIR $LIVE_DIR
  3. Point DNS for $DOMAIN ${INFO[aliases]:+(and ${INFO[aliases]}) }back at $FROM.
  4. On $FROM, put the configuration and keyring back and link them:
       sudo mv $RETIRED/config.$DOMAIN.ini $RETIRED/keyring.$DOMAIN.ini $SRC_CONFIGS/
       sudo -u ${VARS[ssh_user]:-<deploy user>} ${VARS[deploy_dir]:-<deploy folder>}/sync-configs.sh $SRC_CONFIGS $SRC_LIVE $SRC_LIVE
  5. On $FROM, enable the Apache sites and uncomment the cron line ("# moved to ..."):
       sudo a2ensite $DOMAIN.conf && sudo systemctl reload apache2   (and $DOMAIN-le-ssl.conf if it exists)
       sudo crontab -u www-data -e
  6. Copy documents added here back to $FROM:${INFO[store_documents_root]:-<documents folder>}
     (from $DEST_DOCREP/).
  7. On $FROM: sudo -u www-data php $SRC_LIVE/adam maintenance:disable --config=$DOMAIN
     If that fails: sudo rm $SRC_LIVE/.maintenance.$DOMAIN

CLEAN-UP on $FROM, once the school has run here for a while:
  sudo rm -rf $RETIRED
  sudo rm -f /etc/apache2/sites-available/$DOMAIN.conf /etc/apache2/sites-available/$DOMAIN-le-ssl.conf
  sudo certbot delete --cert-name $DOMAIN
  sudo rm -rf ${INFO[store_documents_root]:-} ${INFO[backup_dir]:-} ${INFO[temp_dir]:-}
And the source's database grant on ${INFO[db_host]:-the database server}:
  SELECT user, host FROM mysql.user WHERE user = '${VARS[db_user]:-<db user>}';
  DROP USER '${VARS[db_user]:-<db user>}'@'<the address of $FROM>';
Here, so key rotation stops waiting for the source's keyring report:
  sudo -u www-data php $LIVE_DIR/adam secrets:check --config=$DOMAIN --forget=${INFO[hostname]:-<host name of the source>}
If you added a Cloudflare rule for the certificate, delete it now.
DONE
if [ -n "${VARS[certificate_later]:-}" ]; then
    echo ""
    echo "NO CERTIFICATE YET: $DOMAIN is served over HTTP only. Once DNS points here, run:"
    echo "  ${VARS[certificate_later]}"
fi
