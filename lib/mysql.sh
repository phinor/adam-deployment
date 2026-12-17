#!/bin/bash
# MySQL access for the school migration scripts, without an administrator login. Defines
# functions and variables only; source it after lib/common.sh. It changes no shell options and
# sets no trap.
#
# Passwords never go on a command line, in a log or in a state file: they are written to 0600
# option files in a private temporary folder. The calling script removes that folder from its
# own EXIT trap:
#     trap mysql_tmp_cleanup EXIT
# Call mysql_tmp_init in the main shell before mysql_options; mysql_options refuses to run
# without that folder, because one made inside $(...) could never be removed.
#
# MYSQL_INPUT names the stream the prompts read (default: standard input); tests override it.

MYSQL_TMP=""
MYSQL_LAST_ERROR=""
MYSQL_SSL_FLAG=""

# mysql_tmp_init: creates the private temporary folder (once).
mysql_tmp_init ()
{
    [ -n "$MYSQL_TMP" ] && [ -d "$MYSQL_TMP" ] && return 0
    MYSQL_TMP=$(mktemp -d)
    chmod 0700 "$MYSQL_TMP"
}

# mysql_tmp_cleanup: removes the temporary folder.
mysql_tmp_cleanup ()
{
    [ -n "$MYSQL_TMP" ] && rm -rf "$MYSQL_TMP"
    MYSQL_TMP=""
}

# mysql_detect_ssl: sets MYSQL_SSL_FLAG once from the client version: --ssl for a MariaDB client,
# --ssl-mode=PREFERRED otherwise.
mysql_detect_ssl ()
{
    if [ -n "$MYSQL_SSL_FLAG" ]; then
        return 0
    fi
    if mysql --version 2> /dev/null | grep -qi 'MariaDB'; then
        MYSQL_SSL_FLAG="--ssl"
    else
        MYSQL_SSL_FLAG="--ssl-mode=PREFERRED"
    fi
}

# mysql_options <name> <host> <user> <password> [<database>]: writes $MYSQL_TMP/<name>.cnf
# (mode 0600) and prints its path. The password is double-quoted with \ and " escaped, which
# MySQL option files read back exactly.
mysql_options ()
{
    local name="$1" host="$2" user="$3" password="$4" database="${5:-}" file escaped

    if [ -z "$MYSQL_TMP" ] || [ ! -d "$MYSQL_TMP" ]; then
        echo "mysql_options: call mysql_tmp_init in the main shell first (and trap mysql_tmp_cleanup EXIT)." >&2
        return 1
    fi
    mysql_detect_ssl
    file="$MYSQL_TMP/$name.cnf"
    escaped=${password//\\/\\\\}
    escaped=${escaped//\"/\\\"}

    (
        umask 077
        {
            echo "[client]"
            echo "host=$host"
            echo "user=$user"
            echo "password=\"$escaped\""
            [ -n "$database" ] && echo "database=$database"
            echo "connect-timeout=10"
            if [ "$MYSQL_SSL_FLAG" = "--ssl" ]; then
                echo "ssl"
            else
                echo "ssl-mode=PREFERRED"
            fi
        } > "$file"
    )
    chmod 0600 "$file"
    echo "$file"
}

# mysql_try_login <options-file>: exit 0 when the login works; otherwise saves the client's
# error text in MYSQL_LAST_ERROR.
mysql_try_login ()
{
    if MYSQL_LAST_ERROR=$(mysql --defaults-extra-file="$1" --batch --skip-column-names -e "SELECT 1" 2>&1 > /dev/null); then
        MYSQL_LAST_ERROR=""
        return 0
    fi
    return 1
}

# mysql_seen_address <error-text>: prints the address from "Access denied for user 'u'@'addr'".
mysql_seen_address ()
{
    local address
    address=$(printf '%s\n' "$1" | sed -n "s/.*Access denied for user '[^']*'@'\([^']*\)'.*/\1/p" | head -n 1)
    [ -n "$address" ] || return 1
    echo "$address"
}

# mysql_grant_address <options-file>: prints the address MySQL sees this machine as. Taken from
# a refused login when it names one; otherwise asked for, defaulting to the first address of
# hostname -I. Prompts go to standard error.
mysql_grant_address ()
{
    local default answer address

    if ! mysql_try_login "$1" && address=$(mysql_seen_address "$MYSQL_LAST_ERROR"); then
        echo "$address"
        return 0
    fi
    default=$(hostname -I 2> /dev/null | awk '{print $1}')
    echo -n "Address the database server sees this machine as [$default]: " >&2
    read -r answer < "${MYSQL_INPUT:-/dev/stdin}" || true
    echo "${answer:-$default}"
}

# print_sql_and_wait <options-file> <sql>: shows the SQL for an administrator to run on the
# database server, then waits for Enter until the login in the options file works.
print_sql_and_wait ()
{
    local file="$1" sql="$2" host

    host=$(sed -n 's/^host=//p' "$file" | head -n 1)
    echo "------------------------------------------------------------" >&2
    echo "Run this on ${host:-the database server} as an administrator:" >&2
    echo "" >&2
    echo "$sql" >&2
    echo "------------------------------------------------------------" >&2
    while true; do
        echo -n "Press Enter when done: " >&2
        read -r _ < "${MYSQL_INPUT:-/dev/stdin}" || error_exit "No input to wait on."
        if mysql_try_login "$file"; then
            return 0
        fi
        echo "Login still fails: $MYSQL_LAST_ERROR" >&2
    done
}

# wait_for_requests_to_drain <options-file> <domain>: run after closing a school, before copying
# anything. A web request that passed ADAM's maintenance check just before the lock was written
# still runs, and may still write. Waits MIGRATE_DRAIN_GRACE_SECONDS (30), then counts the login's
# other connections that are not idle every MIGRATE_POLL_SECONDS (5) until none is left, for at
# most MIGRATE_DRAIN_WAIT_SECONDS (600). Without the PROCESS privilege a login sees only the
# connections of its own user name, which are the school's. Exits 1 on timeout; the school stays
# closed.
wait_for_requests_to_drain ()
{
    local file="$1" domain="$2"
    local grace="${MIGRATE_DRAIN_GRACE_SECONDS:-30}" poll="${MIGRATE_POLL_SECONDS:-5}"
    local limit="${MIGRATE_DRAIN_WAIT_SECONDS:-600}" start count busy=""

    log "Waiting ${grace}s for requests to $domain that began before the close..."
    sleep "$grace"
    start=$(date +%s)
    while true; do
        if count=$(mysql --defaults-extra-file="$file" --batch --skip-column-names -e \
                "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE ID <> CONNECTION_ID() AND COMMAND <> 'Sleep'" 2> /dev/null) && \
           [[ "$count" =~ ^[0-9]+$ ]]; then
            if [ "$count" -eq 0 ]; then
                log "No request to $domain is still at work in its database."
                return 0
            fi
            busy="$count connection(s) of the school's database user are still at work"
        else
            busy="the school's database connections could not be counted"
        fi
        if [ $(( $(date +%s) - start )) -ge "$limit" ]; then
            error_exit "$domain is closed, but after ${limit}s $busy. Nothing was copied. The school stays closed; once they have finished, run the same command again to continue."
        fi
        sleep "$poll"
    done
}

# mysql_connection_encrypted <options-file>: exit 0 when the session has a TLS cipher.
mysql_connection_encrypted ()
{
    local cipher
    cipher=$(mysql --defaults-extra-file="$1" --batch --skip-column-names \
        -e "SHOW SESSION STATUS LIKE 'Ssl_cipher'" 2> /dev/null | awk '{print $2}')
    [ -n "$cipher" ]
}

# base_tables <options-file> <db>: base table names, one per line, sorted.
base_tables ()
{
    local out
    out=$(mysql --defaults-extra-file="$1" --batch --skip-column-names -e \
        "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$2' AND TABLE_TYPE = 'BASE TABLE'") || return 1
    [ -z "$out" ] || printf '%s\n' "$out" | LC_ALL=C sort
}

# table_counts <options-file> <db>: "<table> <COUNT(*)>" lines, sorted.
table_counts ()
{
    local tables table count

    tables=$(base_tables "$1" "$2") || return 1
    [ -n "$tables" ] || return 1
    {
        while read -r table; do
            count=$(mysql --defaults-extra-file="$1" --batch --skip-column-names -e "SELECT COUNT(*) FROM \`$2\`.\`$table\`") || return 1
            echo "$table $count"
        done <<< "$tables"
    } | LC_ALL=C sort
    # The pipeline's status is sort's; the loop's failure is the first element.
    return "${PIPESTATUS[0]}"
}
