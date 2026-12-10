#!/bin/bash
# Maintenance lock helpers. Defines functions only; source it, do not run it.
#
# A school is closed by a file named .maintenance.<domain> in the release folder; the machine-wide
# lock is .maintenance. A new release is built from a tarball, so it starts without them.

# carry_maintenance_locks <from-release-dir> <to-release-dir>
#
# Makes the locks in the second folder match the first: copies .maintenance and every
# .maintenance.* across (cp -p) and removes any lock the first folder no longer holds.
# Does nothing when the first folder is empty or missing.
carry_maintenance_locks ()
{
    local from="$1" to="$2" lock name

    if [ -z "$from" ] || [ ! -d "$from" ] || [ -z "$to" ] || [ ! -d "$to" ]; then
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
