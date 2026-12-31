#!/bin/bash
# Shared helpers for the school migration scripts and provision/new-school.sh. Defines functions and
# variables only; source it, do not run it. It changes no shell options.

COMMON_LIB_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
# shellcheck source=lib/config.sh
source "$COMMON_LIB_DIR/config.sh"

# --- Formatting ---
# Not every script that sources this file uses every colour.
# shellcheck disable=SC2034
RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m' NC='\033[0m'

# migrate_dir: creates and prints the folder for the move scripts' logs, state and kept copies.
# Run as root it is /var/log/adam-migrate, owned by root and 0700: those scripts write there as
# root, so it must not lie under APP_BASE_DIR, which the deploy user controls (a link planted
# there would have root write through it). ADAM_MIGRATE_LOG_DIR overrides it. Not run as root
# (the tests), it is $APP_BASE_DIR/migrations.
migrate_dir ()
{
    local dir
    if [ -n "${ADAM_MIGRATE_LOG_DIR:-}" ]; then
        dir="$ADAM_MIGRATE_LOG_DIR"
    elif [ "$(id -u)" -eq 0 ]; then
        dir="/var/log/adam-migrate"
    else
        dir="${APP_BASE_DIR:-/var/www/adam}/migrations"
    fi
    if [ ! -d "$dir" ]; then
        ( umask 077; mkdir -p "$dir" ) || return 1
    fi
    if [ "$(id -u)" -eq 0 ] && { [ -L "$dir" ] || [ "$(stat -c %u "$dir")" != "0" ]; }; then
        echo "$dir must be a folder owned by root, not a link." >&2
        return 1
    fi
    chmod 0700 "$dir" || return 1
    echo "$dir"
}

# log <message>: prints the message with a time stamp and appends it to the log file.
# The file is $LOG_FILE, or <migrate_dir>/<script>.log; read at each call.
log ()
{
    local file="${LOG_FILE:-}" dir line
    line="[$(date +'%Y-%m-%d %H:%M:%S')] $1"
    if [ -z "$file" ]; then
        if ! dir=$(migrate_dir 2> /dev/null); then
            echo "$line"
            return 0
        fi
        file="$dir/$(basename "$0" .sh).log"
    fi
    echo "$line" | ( umask 077; tee -a "$file" )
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

# create_install_token <file>: writes a new one-time token for ADAM's web installer to <file>, as FPM_USER, because
# ADAM reads the file and deletes it once the school's database is installed. Never prints the token.
create_install_token ()
{
    local token
    token=$(openssl rand -hex 32) || return 1
    [ "${#token}" -eq 64 ] || return 1

    # Through a pipe, so the token is never in a process's arguments.
    # shellcheck disable=SC2016 # $1 belongs to the inner shell
    printf '%s\n' "$token" | sudo -u "$FPM_USER" sh -c 'umask 077 && cat > "$1"' sh "$1"
}

# load_deploy_conf: takes APP_BASE_DIR, FPM_USER, FPM_GROUP and WEB_DATA_DIR from deploy.conf beside
# the scripts (DEPLOY_CONF_FILE overrides the location), each unless already set, and derives the
# paths below APP_BASE_DIR. Values are read, never evaluated: these scripts run as root.
load_deploy_conf ()
{
    local conf="${DEPLOY_CONF_FILE:-$COMMON_LIB_DIR/../deploy.conf}" key value

    for key in APP_BASE_DIR FPM_USER FPM_GROUP WEB_DATA_DIR; do
        [ -z "${!key:-}" ] || continue
        if value=$(config_value "$conf" "$key") && [ -n "$value" ]; then
            printf -v "$key" '%s' "$value"
        fi
    done
    APP_BASE_DIR="${APP_BASE_DIR:-/var/www/adam}"
    FPM_USER="${FPM_USER:-www-data}"
    FPM_GROUP="${FPM_GROUP:-$FPM_USER}"
    WEB_DATA_DIR="${WEB_DATA_DIR:-/var/webdata}"
    # shellcheck disable=SC2034 # read by the scripts that source this file
    CONFIGS_DIR="$APP_BASE_DIR/configs"
    LIVE_DIR="$APP_BASE_DIR/live"
    DEPLOY_MUTEX="$APP_BASE_DIR/deploy.mutex"
}

# render_template <file> [NAME=value...]: prints the template with every {{NAME}} replaced by its
# value, taken literally (no escapes or expansions). A placeholder left without a value is an
# error, so a template and its caller cannot drift apart unnoticed.
render_template ()
{
    local template="$1" pair
    shift
    [ -f "$template" ] || { echo "render_template: no template $template" >&2; return 1; }
    local -a names=() values=()
    for pair in "$@"; do
        names+=("${pair%%=*}")
        values+=("${pair#*=}")
    done
    NAMES=$(printf '%s\n' "${names[@]+"${names[@]}"}") VALUES=$(printf '%s\001' "${values[@]+"${values[@]}"}") awk '
        BEGIN {
            n = split(ENVIRON["NAMES"], name, "\n")
            split(ENVIRON["VALUES"], value, "\001")
            for (i = 1; i <= n; i++) if (name[i] != "") map["{{" name[i] "}}"] = value[i]
        }
        {
            out = ""
            line = $0
            while (match(line, /\{\{[A-Z_][A-Z0-9_]*\}\}/)) {
                key = substr(line, RSTART, RLENGTH)
                if (!(key in map)) { print "render_template: no value for " key > "/dev/stderr"; failed = 1; exit 1 }
                out = out substr(line, 1, RSTART - 1) map[key]
                line = substr(line, RSTART + RLENGTH)
            }
            print out line
        }
        END { if (failed) exit 1 }
    ' "$template"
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
# whitespace in both. A value in double or single quotes is what lies inside them; an unquoted
# value ends at the first ";" (PHP's comment) and is trimmed. Exit 1 when absent.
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
            q = substr(v, 1, 1)
            if ((q == "\"" || q == "\047") && (end = index(substr(v, 2), q)) > 0) {
                v = substr(v, 2, end - 1)
            } else {
                semi = index(v, ";")
                if (semi > 0) v = trim(substr(v, 1, semi - 1))
            }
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
# The temporary file is created under umask 077, so it is never readable by others, and with
# noclobber, so a file or link already at that name is never written through.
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

    if ! ( umask 077; set -o noclobber; KEY="$key" SECTION="$section" TEXT="$text" awk '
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
    ' "$file" > "$tmp" ) 2> /dev/null; then
        [ -L "$tmp" ] || [ ! -f "$tmp" ] || rm -f "$tmp"
        echo "ini_set: could not write $tmp" >&2
        return 1
    fi

    chmod --reference="$file" "$tmp" 2> /dev/null || true
    if ! chown -h --reference="$file" "$tmp" 2> /dev/null; then
        # Only root can give a file away. Acceptable when nothing needs to change.
        if [ "$(stat -c %u:%g "$file")" != "$(stat -c %u:%g "$tmp")" ]; then
            rm -f "$tmp"
            echo "ini_set: cannot keep the owner of $file" >&2
            return 1
        fi
    fi
    mv "$tmp" "$file"
}

# with_deploy_lock <command...>: runs the command in a subshell holding deploy.mutex, so a
# deployment is never half-way through while it runs. The file must already exist (deploy.sh
# makes it). It is opened for reading only, so this never creates or truncates it, even through a
# link someone planted. Gives up after DEPLOY_LOCK_WAIT_SECONDS (default 900).
with_deploy_lock ()
{
    local wait="${DEPLOY_LOCK_WAIT_SECONDS:-900}"
    if [ ! -f "$DEPLOY_MUTEX" ]; then
        echo "$DEPLOY_MUTEX does not exist. deploy.sh makes it on its first run: run deploy.sh first." >&2
        return 1
    fi
    (
        flock -w "$wait" 9 || { echo "A deployment still holds $DEPLOY_MUTEX after ${wait}s. Run this again once it has finished." >&2; exit 1; }
        "$@"
    ) 9< "$DEPLOY_MUTEX"
}

# install_into_configs <file> <destination> <owner> <group> <mode>: puts a copy of the file at the
# destination in a folder the deploy user controls, as root, without following any link there.
# install removes whatever is at its target and sets owner, group and mode on the open file; the
# rename then puts it in place at once, so the destination is never half written.
install_into_configs ()
{
    local src="$1" dest="$2" owner="$3" group="$4" mode="$5" tmp
    tmp="$(dirname "$dest")/.$(basename "$dest").new.$$"
    if ! install -o "$owner" -g "$group" -m "$mode" -T "$src" "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv -fT "$tmp" "$dest"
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

# state_init <domain> <script>: chooses the state file for one move, in migrate_dir.
state_init ()
{
    local dir
    dir=$(migrate_dir) || error_exit "Cannot use the folder for the move's state."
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
