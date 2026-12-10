#!/bin/bash
# Shared helpers for the school migration scripts and new_school.sh. Defines functions and
# variables only; source it, do not run it. It changes no shell options.

COMMON_LIB_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")

# --- Formatting ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# log <message>: prints the message with a time stamp and appends it to the log file.
# The file is $LOG_FILE, or migrations/<script>.log under APP_BASE_DIR; read at each call.
log ()
{
    local file="${LOG_FILE:-${APP_BASE_DIR:-/var/www/adam}/migrations/$(basename "$0" .sh).log}"
    mkdir -p "$(dirname "$file")" 2> /dev/null || true
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1" | tee -a "$file"
}

warn ()
{
    echo -e "${YELLOW}Warning: $1${NC}" >&2
    log "WARNING: $1" > /dev/null
}

error_exit ()
{
    echo -e "${RED}ERROR: $1${NC}" >&2
    log "ERROR: $1" > /dev/null
    exit 1
}

# generate_password: prints 20 characters with an upper-case letter, a lower-case letter, a
# digit and a symbol. Raw bytes (not base64) so the symbols are in the mix.
generate_password ()
{
    local pass
    while true; do
        pass=$(LC_ALL=C openssl rand 500 | tr -dc 'a-zA-Z0-9!@^_-' | head -c 20)

        if echo "$pass" | grep -q '[A-Z]' && \
           echo "$pass" | grep -q '[a-z]' && \
           echo "$pass" | grep -q '[0-9]' && \
           echo "$pass" | grep -q '[!@^_-]'; then
            echo "$pass"
            break
        fi
    done
}

# load_deploy_conf: takes APP_BASE_DIR from deploy.conf beside the scripts (unless already set;
# DEPLOY_CONF_FILE overrides the location) and derives the paths below it.
load_deploy_conf ()
{
    local conf="${DEPLOY_CONF_FILE:-$COMMON_LIB_DIR/../deploy.conf}"

    if [ -z "${APP_BASE_DIR:-}" ] && [ -f "$conf" ]; then
        # shellcheck disable=SC1090
        APP_BASE_DIR=$(source "$conf" > /dev/null 2>&1; echo "${APP_BASE_DIR:-}")
    fi
    APP_BASE_DIR="${APP_BASE_DIR:-/var/www/adam}"
    CONFIGS_DIR="$APP_BASE_DIR/configs"
    LIVE_DIR="$APP_BASE_DIR/live"
    DEPLOY_MUTEX="$APP_BASE_DIR/deploy.mutex"
}

# adam <domain> <args...>: runs ADAM for one school. ADAM_CMD replaces the prefix in tests.
adam ()
{
    local domain="$1"
    shift
    # The prefix is meant to split into words.
    # shellcheck disable=SC2086
    ${ADAM_CMD:-sudo -u www-data php ${LIVE_DIR:-/var/www/adam/live}/adam} "$@" --config="$domain"
}

# ini_get <file> <key>: prints the value of the first line whose key equals <key>, ignoring all
# whitespace in both, with one pair of surrounding double quotes removed. Exit 1 when absent.
ini_get ()
{
    KEY="$2" awk '
        function squeeze(s) { gsub(/[ \t\r]+/, "", s); return s }
        function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
        BEGIN { want = squeeze(ENVIRON["KEY"]) }
        /^[ \t]*[;#\[]/ { next }
        {
            eq = index($0, "=")
            if (eq == 0) next
            if (squeeze(substr($0, 1, eq - 1)) != want) next
            v = trim(substr($0, eq + 1))
            if (length(v) >= 2 && substr(v, 1, 1) == "\"" && substr(v, length(v), 1) == "\"")
                v = substr(v, 2, length(v) - 2)
            print v
            found = 1
            exit
        }
        END { exit (found ? 0 : 1) }
    ' "$1"
}

# ini_set <file> <section> <key> <value>: replaces the first line whose key matches, or adds
# "<key> = <value>" under [<section>] (adding the section at the end if missing). The file is
# rewritten through <file>.tmp.$$ and renamed, keeping mode, owner and group.
# Every value except a purely numeric one is written in double quotes, because PHP reads bare
# words such as yes, no, on, off, null, true, false and none as keywords. PHP's ini parser has no
# faithful way to write a double quote, a backslash or "${" (interpolation) inside quotes, so
# those values are refused (exit 1) and the file is left alone.
# The temporary file is created under umask 077, so it is never readable by others.
ini_set ()
{
    local file="$1" section="$2" key="$3" value="$4" tmp="$1.tmp.$$" text

    case "$value" in
        *\"* | *\\* | *'${'* | *$'\n'* | *$'\r'*)
            echo "ini_set: cannot write that value for $key in a PHP ini file" >&2
            return 1
            ;;
    esac

    if [[ "$value" =~ ^[0-9]+$ ]]; then
        text="$value"
    else
        text="\"$value\""
    fi

    if ! ( umask 077; KEY="$key" SECTION="$section" TEXT="$text" awk '
        function squeeze(s) { gsub(/[ \t\r]+/, "", s); return s }
        BEGIN { want = squeeze(ENVIRON["KEY"]); sec = ENVIRON["SECTION"]; line = ENVIRON["KEY"] " = " ENVIRON["TEXT"] }
        { lines[++n] = $0 }
        END {
            for (i = 1; i <= n && !done; i++) {
                l = lines[i]
                if (l ~ /^[ \t]*[;#\[]/) continue
                eq = index(l, "=")
                if (eq > 0 && squeeze(substr(l, 1, eq - 1)) == want) { lines[i] = line; done = 1 }
            }
            if (!done) {
                for (i = 1; i <= n; i++) {
                    if (squeeze(lines[i]) == "[" sec "]") { at = i; break }
                }
                if (at) {
                    for (i = n; i > at; i--) lines[i + 1] = lines[i]
                    lines[at + 1] = line
                    n++
                } else {
                    lines[++n] = "[" sec "]"
                    lines[++n] = line
                }
            }
            for (i = 1; i <= n; i++) print lines[i]
        }
    ' "$file" > "$tmp" ); then
        rm -f "$tmp"
        return 1
    fi

    chmod --reference="$file" "$tmp" 2> /dev/null || true
    if ! chown --reference="$file" "$tmp" 2> /dev/null; then
        # Only root can give a file away. Acceptable when nothing needs to change.
        if [ "$(stat -c %u:%g "$file")" != "$(stat -c %u:%g "$tmp")" ]; then
            rm -f "$tmp"
            echo "ini_set: cannot keep the owner of $file" >&2
            return 1
        fi
    fi
    mv "$tmp" "$file"
}

# is_local_db_host <host>: exit 0 when the host is this machine.
is_local_db_host ()
{
    local host="$1" addr own

    case "$host" in
        "" | localhost | 127.* | ::1) return 0 ;;
    esac
    if [ "$host" = "$(hostname 2> /dev/null)" ] || [ "$host" = "$(hostname -f 2> /dev/null)" ]; then
        return 0
    fi

    own=" $(hostname -I 2> /dev/null) "
    while read -r addr; do
        case "$addr" in
            127.* | ::1) return 0 ;;
        esac
        [ -n "$addr" ] && [[ "$own" == *" $addr "* ]] && return 0
    done < <(getent ahosts "$host" 2> /dev/null | awk '{print $1}' | sort -u)
    return 1
}

# state_init <domain> <script>: chooses the state file for one move; the folder is 0700.
state_init ()
{
    local dir="${APP_BASE_DIR:-/var/www/adam}/migrations"
    mkdir -p "$dir"
    chmod 0700 "$dir"
    STATE_FILE="$dir/$1.$2.state"
    touch "$STATE_FILE"
}

# step <name> <function> [args...]: runs the function unless <name> is already recorded, then
# records it. A failing function is not recorded.
step ()
{
    local name="$1"
    shift
    if grep -qxF -- "$name" "$STATE_FILE" 2> /dev/null; then
        log "Skipping step '$name' (already done)." > /dev/null
        return 0
    fi
    log "Step '$name'..." > /dev/null
    # A plain command, not "$@" || ...: errexit must stay active inside the function. Under
    # set -e a failure stops the caller here, before the record is written.
    local rc=0
    "$@"
    rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    echo "$name" >> "$STATE_FILE"
}

# state_reset: forgets every recorded step.
state_reset ()
{
    : > "$STATE_FILE"
}
