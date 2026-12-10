#!/bin/bash
# Maintenance lock helpers. Defines functions only; source it, do not run it.
#
# A school is closed by a file named .maintenance.<domain> in the release folder; the machine-wide
# lock is .maintenance. A new release is built from a tarball, so it starts without them.

# carry_maintenance_locks <from-release-dir> <to-release-dir>
#
# Makes the locks in the second folder match the first: copies .maintenance and every
# .maintenance.* across (cp -p) and removes any lock the first folder no longer holds.
# Does nothing when the first folder is empty or missing, or when both name the same folder
# (current.txt was stale and deploy.sh re-activates the live release).
carry_maintenance_locks ()
{
    local from="$1" to="$2" lock name

    if [ -z "$from" ] || [ ! -d "$from" ] || [ -z "$to" ] || [ ! -d "$to" ]; then
        return 0
    fi
    if [ "$from" -ef "$to" ]; then
        return 0
    fi

    for lock in "$to"/.maintenance "$to"/.maintenance.*; do
        [ -e "$lock" ] || [ -L "$lock" ] || continue
        name=$(basename "$lock")
        if [ ! -e "$from/$name" ]; then
            rm -f "$lock"
        fi
    done

    for lock in "$from"/.maintenance "$from"/.maintenance.*; do
        [ -f "$lock" ] || continue
        cp -p "$lock" "$to/$(basename "$lock")" || return 1
    done

    return 0
}

# queue_worker_idle <domain>: exit 0 when ADAM's queue worker for the school is not running, 1
# when it runs, 2 when the configuration does not say where its lock is.
# The worker holds an flock on <dir_temp>queue-worker-<db_name>.lock while it runs.
queue_worker_idle ()
{
    local config="$CONFIGS_DIR/config.$1.ini" dir_temp db_name lock

    dir_temp=$(ini_get "$config" "settings [ dir_temp ]") || return 2
    db_name=$(ini_get "$config" "db_name") || return 2
    [ -n "$dir_temp" ] && [ -n "$db_name" ] || return 2
    case "$dir_temp" in
        */) ;;
        *) dir_temp="$dir_temp/" ;;
    esac
    lock="${dir_temp}queue-worker-${db_name}.lock"

    [ -e "$lock" ] || return 0
    flock -n "$lock" true
}

# cron_idle <domain>: exit 0 when no cron run for the school exists.
cron_idle ()
{
    ! pgrep -f -- "cron.php --config=$1" > /dev/null 2>&1
}

# school_close <domain> <reason>: puts the school into maintenance mode, then waits until its
# queue worker and cron run have finished. Holds deploy.mutex (with_deploy_lock) while the
# maintenance file is written, so a running deployment finishes first and carries the lock into
# its release. Exits 1 after MIGRATE_WAIT_SECONDS if either still runs; the school stays closed.
school_close ()
{
    local domain="$1" reason="$2"
    local wait_seconds="${MIGRATE_WAIT_SECONDS:-2100}" poll="${MIGRATE_POLL_SECONDS:-5}"
    local start now last_report busy queue_rc

    with_deploy_lock adam "$domain" maintenance:enable "$reason" || \
        error_exit "Could not close $domain."
    log "Closed $domain: $reason"

    start=$(date +%s)
    last_report=$start
    while true; do
        busy=""
        queue_rc=0
        queue_worker_idle "$domain" || queue_rc=$?
        if [ "$queue_rc" -eq 2 ]; then
            error_exit "$domain is closed, but settings [ dir_temp ] or db_name cannot be read from $CONFIGS_DIR/config.$domain.ini, so there is no telling whether its queue worker still runs. It stays closed; fix the configuration, then run the same command again."
        fi
        [ "$queue_rc" -eq 0 ] || busy="the queue worker"
        if ! cron_idle "$domain"; then
            busy="${busy:+$busy and }a cron run"
        fi
        [ -z "$busy" ] && return 0

        now=$(date +%s)
        if [ $((now - start)) -ge "$wait_seconds" ]; then
            error_exit "$domain is closed but $busy is still running after ${wait_seconds}s."
        fi
        if [ $((now - last_report)) -ge 60 ]; then
            log "Waiting for $busy on $domain to finish..."
            last_report=$now
        fi
        sleep "$poll"
    done
}

# school_open <domain>: takes the school out of maintenance mode.
school_open ()
{
    adam "$1" maintenance:disable
}

# mirrored_database <db_name>: exit 0 when the database is named in ADAM's db_mirrors.php,
# as a source or as a mirroring school.
mirrored_database ()
{
    grep -qF -- "\"$1\"" "$LIVE_DIR/database/db_mirrors.php" 2> /dev/null
}
