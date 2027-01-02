#!/bin/bash
# What this server hosts, as one JSON object, for adam-ping's Hosts page (`adam-deploy inventory`).
# Defines functions only; source it, do not run it. It changes no shell options.
#
# It reads and never changes anything, and it prints no password, token or key: of a school's
# database settings only the server and the database name. adam-ping reads this format
# (app/Hosts/Inventory.php there): add keys freely, but raise "protocol" before changing or
# removing one, and only once adam-ping accepts both.

INVENTORY_PROTOCOL=1

# inventory_url_host <url>: the host name in a URL, in lower case; empty when there is none.
inventory_url_host ()
{
    local host="$1"
    [[ "$host" == *://* ]] || return 0
    host="${host#*://}"
    host="${host%%[/?#]*}"
    host="${host##*@}"
    host="${host%%:*}"
    printf '%s\n' "${host,,}"
}

# inventory_school <configuration file>: one school as a JSON object.
inventory_school ()
{
    local file="$1" name domain db_host db_name readable=true db_local=false closed=false
    name=$(basename "$file" .ini)
    name="${name#config}"
    name="${name#.}"
    [ -r "$file" ] || readable=false

    domain=$(inventory_url_host "$(ini_get "$file" url 2> /dev/null || true)")
    [ -n "$domain" ] || domain=$(inventory_url_host "$(ini_get "$file" "settings[external_url]" 2> /dev/null || true)")
    db_host=$(ini_get "$file" db_host 2> /dev/null || true)
    db_name=$(ini_get "$file" db_name 2> /dev/null || true)
    # An absent db_host is not the same as a local one: nothing is known about it.
    if [ -n "$db_host" ] && is_local_db_host "$db_host"; then db_local=true; fi
    if [ -n "$name" ] && [ -e "$LIVE_LINK/.maintenance.$name" ]; then closed=true; fi

    jq -cn --arg config "$(basename "$file")" --arg name "$name" --arg domain "$domain" \
        --arg db_host "$db_host" --arg db_name "$db_name" \
        --argjson db_local "$db_local" --argjson closed "$closed" --argjson readable "$readable" \
        '{config: $config, name: $name, domain: $domain, db_host: $db_host, db_name: $db_name,
          db_local: $db_local, closed: $closed, readable: $readable}'
}

# inventory_requests: what the installed gate lets the console ask for, as a JSON list. The gate belongs
# to root and is updated by hand, so it can be older than these scripts; one from before it had a list
# accepts only the inventory.
inventory_requests ()
{
    local gate="${FLEET_GATE_INSTALLED:-/usr/local/lib/adam-fleet/gate}" requests=""
    requests=$(sed -n 's/^REQUESTS="\([a-z: ]*\)"$/\1/p' "$gate" 2> /dev/null | head -n 1 || true)
    jq -cn --arg requests "${requests:-inventory}" '$requests | split(" ")'
}

# inventory_releases: the kept releases a rollback can go to, newest first, as a JSON list.
inventory_releases ()
{
    kept_releases | jq -cR . | jq -cs .
}

# inventory: prints the JSON object. Needs load_config and set_release_paths to have run.
inventory ()
{
    local file schools warnings free locked=false lock_reason="" last_run
    schools=$(
        for file in "$CONFIGS_DIR"/config.ini "$CONFIGS_DIR"/config.*.ini; do
            [ -f "$file" ] || continue
            inventory_school "$file"
        done | jq -cs .
    )
    warnings=$(
        {
            if is_git_clone; then clone_problem | sed 's/^./The deployment scripts are stale: &/'; fi
            check_drift
        } | jq -cR . | jq -cs .
    )
    if [ -f "$MANUAL_LOCK_FILE" ]; then
        locked=true
        lock_reason=$(sed -n 's/^reason=//p' "$MANUAL_LOCK_FILE" | head -n 1)
    fi
    free=$(df -Pk "$WEB_DATA_DIR" 2> /dev/null | awk 'NR == 2 { print $4 }' || true)
    last_run=$(status_get last_check)
    [ -n "$last_run" ] || last_run=$(status_get last_run)

    jq -n --argjson protocol "$INVENTORY_PROTOCOL" \
        --arg hostname "$(hostname -f 2> /dev/null || hostname)" \
        --arg addresses "$(hostname -I 2> /dev/null || true)" \
        --arg release "$(cat "$CURRENT_VERSION_FILE" 2> /dev/null || true)" \
        --argjson locked "$locked" --arg lock_reason "$lock_reason" \
        --arg result "$(status_get result)" --arg step "$(status_get step)" --arg last_run "$last_run" \
        --argjson releases "$(inventory_releases)" --argjson requests "$(inventory_requests)" \
        --arg free "$free" --argjson schools "$schools" --argjson warnings "$warnings" \
        '{protocol: $protocol, hostname: $hostname,
          addresses: ($addresses | split(" ") | map(select(. != ""))),
          release: $release, releases: $releases, requests: $requests,
          deployments: {locked: $locked, lock_reason: $lock_reason, last_result: $result, failed_step: $step,
                        last_run: ($last_run | tonumber? // null)},
          disk_free_kb: ($free | tonumber? // null),
          schools: $schools, warnings: $warnings}'
}
