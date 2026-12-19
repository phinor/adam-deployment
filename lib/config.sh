#!/bin/bash
# Reads deploy.conf. Defines functions only; source it, do not run it. It changes no shell options.
#
# Keys every server sets: GITHUB_REPO, TOKEN_PATH, APP_BASE_DIR, KEEP_RELEASES, FPM_USER.
# Optional keys, each defaulting to the value the scripts used before it existed, so an existing
# deploy.conf needs no edit:
#
#   WEB_DATA_DIR      /var/webdata               schools' documents, backups and temp folders
#   FPM_GROUP         $FPM_USER                  the web server's group
#   DEPLOY_LOG_FILE   /var/log/deployment.log    where cron sends deploy.sh's output (new servers)
#   DEPLOY_BRANCH     main                       the branch of these scripts this clone follows
#   BUGSNAG_API_KEY   ADAM's notifier key        where deployment failures are reported; empty: off
#
# DEPLOY_LOG_FILE is not called LOG_FILE because log () in lib/common.sh already uses that name.

# ADAM's BugSnag notifier key (includes/errorhandling.php in phinor/adam). It can only submit
# reports, which is why it may sit in source.
DEFAULT_BUGSNAG_API_KEY="1325f0c7b7ca7a153b94bd7ddd24a9e8"

# read_config_file <file>: prints the file's NAME=value lines and nothing else. Only these are
# evaluated, so a stray command in the file is never run.
read_config_file ()
{
    grep -E '^[a-zA-Z_][a-zA-Z0-9_]*=' "$1"
}

# config_value <file> <key>: prints the key's value from deploy.conf as written, without evaluating
# it: one pair of surrounding quotes is removed, and nothing is expanded. For scripts run as root,
# which must not run anything from a file the deploy user can write. Exit 1 when the key is absent.
config_value ()
{
    local line value
    line=$(grep -E "^$2=" "$1" 2> /dev/null) || return 1
    line="${line##*$'\n'}"
    value="${line#*=}"
    value="${value%$'\r'}"
    if [[ "$value" =~ ^\"(.*)\"$ ]] || [[ "$value" =~ ^\'(.*)\'$ ]]; then
        value="${BASH_REMATCH[1]}"
    fi
    printf '%s\n' "$value"
}

# apply_config_defaults: fills in every optional key that is unset.
apply_config_defaults ()
{
    WEB_DATA_DIR="${WEB_DATA_DIR:-/var/webdata}"
    FPM_GROUP="${FPM_GROUP:-${FPM_USER:-www-data}}"
    DEPLOY_LOG_FILE="${DEPLOY_LOG_FILE:-/var/log/deployment.log}"
    DEPLOY_BRANCH="${DEPLOY_BRANCH:-main}"
    # Set but empty means reporting is off, so only an unset key takes the default.
    BUGSNAG_API_KEY="${BUGSNAG_API_KEY-$DEFAULT_BUGSNAG_API_KEY}"
}

# load_config <file>: loads deploy.conf for deploy.sh, with deploy.sh's messages. Exits 1 when the
# file or a required key is missing.
load_config ()
{
    local file="$1"

    if [ ! -f "$file" ]; then
        echo "Error: Configuration file not found at $file" >&2
        exit 1
    fi
    eval "$(read_config_file "$file")"

    if [ -z "${GITHUB_REPO:-}" ]; then
        echo "Error: GITHUB_REPO is not set in deploy.conf." >&2
        exit 1
    fi
    if [ -z "${TOKEN_PATH:-}" ]; then
        echo "Error: TOKEN_PATH is not set in deploy.conf." >&2
        exit 1
    fi
    if [ -z "${KEEP_RELEASES:-}" ]; then
        echo "Warning: KEEP_RELEASES is not set in deploy.conf - assuming 5." >&2
        KEEP_RELEASES=5
    fi
    # Deleting a release on GitHub rolls the fleet back to the one before it, which needs that
    # release still on disk. Refusing a lower value would stop deployments, so it is raised.
    if ! [[ "$KEEP_RELEASES" =~ ^[0-9]+$ ]] || [ "$KEEP_RELEASES" -lt 2 ]; then
        echo "Warning: KEEP_RELEASES in deploy.conf must be a whole number of at least 2 - using 2." >&2
        KEEP_RELEASES=2
    fi
    if [ -z "${FPM_USER:-}" ]; then
        echo "Error: FPM_USER is not set in deploy.conf." >&2
        exit 1
    fi
    if [ -z "${APP_BASE_DIR:-}" ]; then
        echo "Error: APP_BASE_DIR is not set in deploy.conf." >&2
        exit 1
    fi

    apply_config_defaults
}
