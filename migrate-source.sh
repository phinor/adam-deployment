#!/bin/bash
# The source server's half of a school move. move-school.sh runs it on the source over SSH with
# sudo and reads the key=value lines it prints. The first line is always protocol=1.
#
#   sudo migrate-source.sh inspect <domain>
#   sudo migrate-source.sh keyring <domain>
#   sudo migrate-source.sh prepare <domain> <ssh-user>
#   sudo migrate-source.sh close <domain>
#   sudo migrate-source.sh reopen <domain>
#   sudo migrate-source.sh retire <domain> <destination-name>
#   sudo migrate-source.sh finish <domain>
#
# Standard output carries only the key=value lines of inspect and keyring. Every message for a
# person goes to standard error.

set -euo pipefail

SCRIPT_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
SCRIPT_PATH=$(readlink -f "${BASH_SOURCE[0]}")
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/maintenance.sh"

PROTOCOL=1
SUDOERS_FILE="${ADAM_SUDOERS_FILE:-/etc/sudoers.d/adam-migrate}"
APACHE_DIR="${MIGRATE_APACHE_DIR:-/etc/apache2/sites-available}"
APACHE_ENABLED_DIR="${MIGRATE_APACHE_ENABLED_DIR:-$APACHE_DIR/../sites-enabled}"
# prepare installs a root-owned copy of this script here, because the sudoers rule must not name
# a file the deploy user can edit.
HELPER_DIR="${ADAM_MIGRATE_HELPER_DIR:-/usr/local/lib/adam-migrate}"
KEYRING_GROUP="${ADAM_KEYRING_GROUP:-www-data}"
# The copy has no deploy.sh beside it; its "checkout" file names the folder it was copied from.
CHECKOUT_DIR="$SCRIPT_DIR"
if [ -f "$SCRIPT_DIR/checkout" ]; then
    CHECKOUT_DIR=$(cat "$SCRIPT_DIR/checkout")
fi

# File descriptor 3 is the real standard output; everything else, including log, goes to stderr.
exec 3>&1 1>&2
out () { echo "$1" >&3; }

usage ()
{
    cat >&2 <<USAGE
Usage: sudo $0 <subcommand> <domain> [argument]

  inspect <domain>                 print what move-school.sh needs to know about the school
  keyring <domain>                 make sure the school has a keyring that passes secrets:check
  prepare <domain> <ssh-user>      let <ssh-user> run rsync and this script as root
  close <domain>                   put the school into maintenance mode and wait for its jobs
  reopen <domain>                  take the school out of maintenance mode
  retire <domain> <destination>    stop serving the school from this server
  finish <domain>                  remove the sudoers file
USAGE
}

if [ $# -lt 2 ]; then
    usage
    exit 2
fi

SUBCOMMAND="$1"
DOMAIN="$2"
ARG="${3:-}"

case "$SUBCOMMAND" in
    inspect | keyring | close | reopen | finish) ;;
    prepare | retire)
        if [ -z "$ARG" ]; then
            usage
            exit 2
        fi
        ;;
    *)
        echo "Unknown subcommand: $SUBCOMMAND" >&2
        usage
        exit 2
        ;;
esac

if ! [[ "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
    echo "Invalid domain: $DOMAIN" >&2
    exit 2
fi

if [ "${MOVE_ALLOW_NON_ROOT:-}" != "1" ] && [ "$(id -u)" -ne 0 ]; then
    error_exit "Run this script as root."
fi

load_deploy_conf
CONFIG="$CONFIGS_DIR/config.$DOMAIN.ini"
KEYRING="$CONFIGS_DIR/keyring.$DOMAIN.ini"

# site_files: prints the school's Apache site files that exist.
site_files ()
{
    local name
    for name in "$DOMAIN.conf" "$DOMAIN-le-ssl.conf"; do
        [ -f "$APACHE_DIR/$name" ] && echo "$APACHE_DIR/$name"
    done
    return 0
}

inspect ()
{
    [ -f "$CONFIG" ] || error_exit "No configuration for $DOMAIN: $CONFIG does not exist."

    local live_config="$LIVE_DIR/config.$DOMAIN.ini"
    if [ ! -L "$live_config" ] || [ "$(readlink -f "$live_config")" != "$(readlink -f "$CONFIG")" ]; then
        error_exit "$live_config is not a link to $CONFIG. Run sync-configs.sh $CONFIGS_DIR $LIVE_DIR $LIVE_DIR first, and check which copy is current."
    fi

    local db_host db_name status store root disk disks storage_keys school_folder aliases
    local release locks_carried mirrored db_local keyring_path="" docs_root

    db_host=$(ini_get "$CONFIG" "db_host") || db_host=""
    db_name=$(ini_get "$CONFIG" "db_name") || db_name=""
    db_local=no
    is_local_db_host "$db_host" && db_local=yes

    status=$(adam "$DOMAIN" docrep:storage-status --json) || \
        error_exit "docrep:storage-status failed for $DOMAIN."
    jq -e '.stores and .documents' > /dev/null <<< "$status" || \
        error_exit "docrep:storage-status gave output that is not understood for $DOMAIN."

    [ -f "$KEYRING" ] && keyring_path="$KEYRING"

    storage_keys=no
    if grep -qE '^[[:space:]]*storage[[:space:]]*\[' "$CONFIG"; then
        storage_keys=yes
    fi

    aliases=$(site_files | xargs -r awk 'tolower($1) == "serveralias" { for (i = 2; i <= NF; i++) print $i }' | \
        awk '!seen[$0]++' | paste -sd ' ' -)

    release=$(tr -d '[:space:]' < "$APP_BASE_DIR/current.txt" 2> /dev/null) || release=""

    locks_carried=no
    grep -q carry_maintenance_locks "$CHECKOUT_DIR/deploy.sh" 2> /dev/null && locks_carried=yes

    mirrored=no
    [ -n "$db_name" ] && mirrored_database "$db_name" && mirrored=yes

    docs_root=$(jq -r '.stores.documents.root // ""' <<< "$status")
    school_folder=""
    if [[ "$docs_root" =~ ^/var/webdata/adam/([^/]+)/docrep/?$ ]]; then
        school_folder="${BASH_REMATCH[1]}"
    fi

    out "protocol=$PROTOCOL"
    out "config=$CONFIG"
    out "keyring=$keyring_path"
    out "db_host=$db_host"
    out "db_name=$db_name"
    out "db_local=$db_local"
    for store in documents thumbnails staging exports; do
        root=$(jq -r --arg s "$store" '.stores[$s].root // ""' <<< "$status")
        disk=$(jq -r --arg s "$store" '.stores[$s].target // ""' <<< "$status")
        out "store_${store}_root=$root"
        out "store_${store}_disk=$disk"
    done
    disks=$(jq -r '.documents | length' <<< "$status")
    out "document_disks=$disks"
    out "storage_keys=$storage_keys"
    out "backup_dir=$(ini_get "$CONFIG" "settings [ cron_backup_location ]" || true)"
    out "temp_dir=$(ini_get "$CONFIG" "settings [ dir_temp ]" || true)"
    out "school_folder=$school_folder"
    out "aliases=$aliases"
    out "release=$release"
    out "locks_carried=$locks_carried"
    out "mirrored=$mirrored"

    [ -z "$keyring_path" ] && out "warning=$DOMAIN has no keyring file yet."
    [ -z "$aliases" ] && out "warning=No ServerAlias names found in the Apache site of $DOMAIN."
    [ -z "$release" ] && out "warning=Could not read the ADAM release from $APP_BASE_DIR/current.txt."
    return 0
}

keyring ()
{
    # $CONFIGS_DIR belongs to the deploy user, so www-data cannot create the keyring there.
    local owner mode group
    owner=$(stat -c %U "$CONFIGS_DIR") || error_exit "Cannot read $CONFIGS_DIR."
    # A root-owned folder would have root run PHP from the deploy user's release, through a
    # passwordless sudoers entry. MIGRATE_ROOT_UID is a test seam.
    if [ "$(stat -c %u "$CONFIGS_DIR")" = "${MIGRATE_ROOT_UID:-0}" ]; then
        error_exit "$CONFIGS_DIR belongs to root. It must belong to the deploy user (chown it to the user who runs deploy.sh)."
    fi
    local cmd="${ADAM_CMD:-sudo -u $owner php $LIVE_DIR/adam}"

    if [ ! -f "$KEYRING" ]; then
        log "Generating the keyring for $DOMAIN."
        ADAM_CMD="$cmd" adam "$DOMAIN" secrets:generate || error_exit "secrets:generate failed for $DOMAIN."
    fi
    ADAM_CMD="$cmd" adam "$DOMAIN" secrets:check || error_exit "secrets:check failed for $DOMAIN."

    [ -f "$KEYRING" ] || error_exit "The keyring $KEYRING does not exist after secrets:check."
    group=$(stat -c %G "$KEYRING")
    mode=$(stat -c %a "$KEYRING")
    if [ "$group" != "$KEYRING_GROUP" ] || [ $((8#$mode & 8#040)) -eq 0 ]; then
        error_exit "The keyring $KEYRING must be readable by group $KEYRING_GROUP (it is $group, mode $mode)."
    fi
    out "protocol=$PROTOCOL"
    out "keyring=$KEYRING"
}

remove_helper ()
{
    rm -f "$SUDOERS_FILE"
    case "$HELPER_DIR" in
        "" | / | /usr | /usr/local | /usr/local/lib) ;;
        *) rm -rf "$HELPER_DIR" ;;
    esac
}

prepare ()
{
    local user="$ARG" rsync_path tmp parent want_uid stage f trusted rule sub

    [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]] || error_exit "Invalid user name: $user"
    rsync_path=$(command -v rsync) || error_exit "rsync is not installed on this server."

    # The installed copy must never install a new copy: its sources are in the deploy user's checkout.
    if [ -f "$SCRIPT_DIR/checkout" ] || [ "$SCRIPT_DIR" = "$(readlink -f "$HELPER_DIR" 2> /dev/null)" ]; then
        error_exit "prepare cannot run from the installed copy. Run it from the checkout."
    fi

    # The rule gives root to whatever it names, so every folder above the helper must be owned
    # by root and closed to group and others.
    want_uid=0
    [ "${MOVE_ALLOW_NON_ROOT:-}" = "1" ] && want_uid=$(id -u)
    trusted=$(readlink -f "${ADAM_MIGRATE_TRUSTED_ROOT:-/}")
    parent=$(dirname "$(readlink -f "$HELPER_DIR")")
    while true; do
        if [ "$(stat -c %u "$parent")" != "$want_uid" ] || [ $((8#$(stat -c %a "$parent") & 8#022)) -ne 0 ]; then
            error_exit "$parent must be owned by root and not writable by group or others."
        fi
        { [ "$parent" = "$trusted" ] || [ "$parent" = "/" ]; } && break
        parent=$(dirname "$parent")
    done

    stage="$HELPER_DIR.new.$$"
    rm -rf "$stage"
    install -d -m 0755 "$stage" "$stage/lib"
    install -m 0755 "$CHECKOUT_DIR/migrate-source.sh" "$CHECKOUT_DIR/sync-configs.sh" "$stage/"
    for f in "$CHECKOUT_DIR"/lib/*.sh; do
        install -m 0644 "$f" "$stage/lib/"
    done
    [ -f "$CHECKOUT_DIR/deploy.conf" ] && install -m 0644 "$CHECKOUT_DIR/deploy.conf" "$stage/"
    echo "$CHECKOUT_DIR" > "$stage/checkout"
    chmod 0644 "$stage/checkout"
    if [ "$(id -u)" -eq 0 ]; then
        chown -R root:root "$stage"
    fi
    rm -rf "$HELPER_DIR"
    mv "$stage" "$HELPER_DIR"

    tmp=$(mktemp "$SUDOERS_FILE.tmp.XXXXXX")
    # Never prepare, and never a bare *: prepare installs files from the deploy user's checkout.
    rule="$rsync_path --server --sender *"
    for sub in inspect keyring close reopen retire finish; do
        rule="$rule, $HELPER_DIR/migrate-source.sh $sub *"
    done
    printf '%s ALL=(root) NOPASSWD: %s\n' "$user" "$rule" > "$tmp"
    chmod 0440 "$tmp"
    if ! visudo -cf "$tmp" > /dev/null; then
        rm -f "$tmp"
        error_exit "The sudoers rule did not pass visudo."
    fi
    if [ "$(id -u)" -eq 0 ]; then
        chown root:root "$tmp"
    fi
    mv "$tmp" "$SUDOERS_FILE"
    log "Installed $SUDOERS_FILE for $user and the helper in $HELPER_DIR."
    out "protocol=$PROTOCOL"
    out "helper=$HELPER_DIR/migrate-source.sh"
}

# run_sync: links the configurations into live, as the owner of $CONFIGS_DIR. Run as root it
# could create configs/replaced/ owned by root, which the deploy user's next deployment cannot
# write to.
run_sync ()
{
    local owner
    owner=$(stat -c %U "$CONFIGS_DIR") || error_exit "Cannot read $CONFIGS_DIR."
    mkdir -p "$(dirname "$DEPLOY_MUTEX")"
    ( flock 9 || exit 1; sudo -u "$owner" "$SCRIPT_DIR/sync-configs.sh" "$CONFIGS_DIR" "$LIVE_DIR" "$LIVE_DIR" ) 9> "$DEPLOY_MUTEX" || \
        error_exit "sync-configs.sh failed."
}

retire ()
{
    local destination="$ARG" today dir name current

    [[ "$destination" =~ ^[A-Za-z0-9._-]+$ ]] || error_exit "Invalid destination name: $destination"
    today=$(date +%F)
    dir="$CONFIGS_DIR/retired/$today"

    # Crontab: comment the school's lines. The domain must end at whitespace or the line's end,
    # so school.adam.co.za does not match school.adam.co.za.other.
    if current=$(crontab -u www-data -l 2> /dev/null); then
        printf '%s\n' "$current" | MARK="# moved to $destination $today: " DOM="--config=$DOMAIN" awk '
            BEGIN { dom = ENVIRON["DOM"]; mark = ENVIRON["MARK"] }
            {
                hit = 0
                if ($0 !~ /^[ \t]*#/) {
                    rest = $0
                    while ((p = index(rest, dom)) > 0) {
                        nxt = substr(rest, p + length(dom), 1)
                        if (nxt == "" || nxt ~ /[ \t]/) { hit = 1; break }
                        rest = substr(rest, p + length(dom))
                    }
                }
                print (hit ? mark $0 : $0)
            }
        ' | crontab -u www-data - || error_exit "Could not write www-data's crontab."
        log "Commented $DOMAIN out of www-data's crontab."
    else
        warn "www-data has no crontab; nothing to comment out."
    fi

    # Apache.
    for name in "$DOMAIN.conf" "$DOMAIN-le-ssl.conf"; do
        if [ -e "$APACHE_ENABLED_DIR/$name" ]; then
            a2dissite "$name" || error_exit "a2dissite $name failed."
        fi
    done
    apache2ctl configtest || error_exit "Apache configuration test failed; Apache was not reloaded."
    service apache2 reload || error_exit "Apache reload failed."

    # Collect first: an ordinary file in live (left by an edit that replaced the link) is copied
    # into configs, so moving the configs copy away cannot leave a live copy to be copied back.
    run_sync

    # Configuration and keyring: a folder the deploy user can still work in, never root-only.
    for current in "$CONFIGS_DIR/retired" "$dir"; do
        if [ ! -d "$current" ]; then
            mkdir "$current"
            chown --reference="$CONFIGS_DIR" "$current" 2> /dev/null || true
            chmod 2750 "$current"
        fi
    done
    for name in "config.$DOMAIN.ini" "keyring.$DOMAIN.ini"; do
        [ -f "$CONFIGS_DIR/$name" ] && mv "$CONFIGS_DIR/$name" "$dir/$name"
    done
    log "Moved the configuration and keyring of $DOMAIN to $dir."

    run_sync
    for name in "$CONFIGS_DIR/config.$DOMAIN.ini" "$LIVE_DIR/config.$DOMAIN.ini"; do
        if [ -e "$name" ] || [ -L "$name" ]; then
            error_exit "$name still exists after retiring $DOMAIN, so the next deployment here would still serve it."
        fi
    done

    remove_helper
    log "Retired $DOMAIN. It stays closed here."
    out "protocol=$PROTOCOL"
}

case "$SUBCOMMAND" in
    inspect) inspect ;;
    keyring) keyring ;;
    prepare) prepare ;;
    close)
        school_close "$DOMAIN" "Moving to a new server"
        out "protocol=$PROTOCOL"
        ;;
    reopen)
        school_open "$DOMAIN"
        out "protocol=$PROTOCOL"
        ;;
    retire) retire ;;
    finish)
        remove_helper
        out "protocol=$PROTOCOL"
        ;;
esac
