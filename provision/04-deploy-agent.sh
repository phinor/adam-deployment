#!/bin/bash
# Sets up the deployment agent on a web server: deploy.conf, the GitHub token, jq and cachetool,
# the OPcache reset wrapper and its sudoers rule, the deployment log and its rotation, and the
# cron line that runs deploy.sh every five minutes.
#
# Usage: sudo provision/04-deploy-agent.sh      (from the deploy user's clone of these scripts)
#
# Safe to run again: it is also the repair for what deploy.sh reports as drift. It keeps an
# existing deploy.conf and token, asks only for what is missing, and never changes the ownership
# of files under APP_BASE_DIR (configs/ has the web server's group, which the deploy user's group
# would replace).

set -euo pipefail

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
CLONE_DIR=$(readlink -f "$SCRIPT_DIR/..")
TEMPLATES_DIR="$CLONE_DIR/templates"

# cachetool clears OPcache through PHP-FPM's socket. Pinned, with its checksum; 12.x needs PHP 8.4.
CACHETOOL_VERSION="12.0.0"
CACHETOOL_SHA256="4bd3df7435a47cf1034d0d6385f4d32e1da18e08acbe3894fb10e511414dba9d"

# shellcheck source=lib/common.sh
source "$CLONE_DIR/lib/common.sh"

info () { echo -e "\033[34m[INFO]\033[0m $1"; }
success () { echo -e "\033[32m[SUCCESS]\033[0m $1"; }
die () { echo -e "\033[31m[ERROR]\033[0m $1" >&2; exit 1; }
# ask <question> <default>: prints the answer, or the default when the answer is empty.
ask ()
{
    local answer
    read -r -p "$(echo -e "\033[33m[PROMPT]\033[0m $1 [$2]: ")" answer
    echo "${answer:-$2}"
}

main ()
{
    [ "$EUID" -eq 0 ] || die "Run this as root: sudo $0"

    info "Setting up the ADAM deployment agent in $CLONE_DIR..."
    DEPLOY_USER=$(stat -c %U "$CLONE_DIR")
    [ "$DEPLOY_USER" != "root" ] || die "$CLONE_DIR belongs to root. Clone these scripts as the deploy user."
    info "The deploy user is $DEPLOY_USER, the owner of this clone."

    write_deploy_conf
    write_token
    install_packages
    install_opcache_reset
    link_command
    write_sudoers_rule
    set_up_log
    install_cron_line

    echo
    success "The deployment agent is set up. deploy.sh runs every five minutes as $DEPLOY_USER."
    info "Log out and back in for $DEPLOY_USER's new group (deployers) to take effect."
}

# write_deploy_conf: creates deploy.conf from deploy.dist.conf when there is none, then reads the
# values the rest of this script needs.
write_deploy_conf ()
{
    local conf="$CLONE_DIR/deploy.conf" repo base
    if [ -f "$conf" ]; then
        info "Keeping the existing $conf."
    else
        repo=$(ask "GitHub repository (owner/repo)" "phinor/adam")
        base=$(ask "Application base directory" "/var/www/adam")
        sed -e "s|^GITHUB_REPO=.*|GITHUB_REPO=\"$repo\"|" \
            -e "s|^TOKEN_PATH=.*|TOKEN_PATH=\"/home/$DEPLOY_USER/.github_token\"|" \
            -e "s|^APP_BASE_DIR=.*|APP_BASE_DIR=\"$base\"|" \
            "$CLONE_DIR/deploy.dist.conf" > "$conf"
        chown "$DEPLOY_USER:" "$conf"
        chmod 640 "$conf"
        success "Created $conf."
    fi

    TOKEN_PATH=$(config_value "$conf" TOKEN_PATH) || die "TOKEN_PATH is not set in $conf."
    APP_BASE_DIR=$(config_value "$conf" APP_BASE_DIR) || die "APP_BASE_DIR is not set in $conf."
    FPM_USER=$(config_value "$conf" FPM_USER) || FPM_USER=""
    FPM_USER="${FPM_USER:-www-data}"
    LOG_PATH=$(config_value "$conf" DEPLOY_LOG_FILE) || LOG_PATH=""
    LOG_PATH="${LOG_PATH:-/var/log/deployment.log}"
    id "$FPM_USER" > /dev/null 2>&1 || die "FPM_USER '$FPM_USER' in $conf is not a user on this server."

    if [ ! -d "$APP_BASE_DIR" ]; then
        mkdir -p "$APP_BASE_DIR"
        chown "$DEPLOY_USER:" "$APP_BASE_DIR"
        success "Created $APP_BASE_DIR."
    fi
}

# write_token: asks for the GitHub token only when the file is missing or empty. The answer is
# not shown as it is typed.
write_token ()
{
    local token
    if [ -s "$TOKEN_PATH" ]; then
        info "Keeping the existing GitHub token in $TOKEN_PATH."
    else
        read -r -s -p "$(echo -e "\033[33m[PROMPT]\033[0m GitHub personal access token: ")" token
        echo
        [ -n "$token" ] || die "No token given."
        ( umask 077; printf '%s\n' "$token" > "$TOKEN_PATH" )
        success "Token saved in $TOKEN_PATH."
    fi
    chown "$DEPLOY_USER:" "$TOKEN_PATH"
    chmod 600 "$TOKEN_PATH"
}

install_packages ()
{
    if ! command -v jq > /dev/null; then
        info "Installing jq..."
        apt-get update -q
        apt-get install -y -q jq
    fi

    local tmp
    if [ -x /usr/local/bin/cachetool ] && echo "$CACHETOOL_SHA256  /usr/local/bin/cachetool" | sha256sum -c --quiet - 2> /dev/null; then
        info "cachetool $CACHETOOL_VERSION is installed."
    else
        info "Installing cachetool $CACHETOOL_VERSION..."
        tmp=$(mktemp)
        curl -fsSL -o "$tmp" "https://github.com/gordalina/cachetool/releases/download/$CACHETOOL_VERSION/cachetool.phar" \
            || { rm -f "$tmp"; die "Could not download cachetool."; }
        echo "$CACHETOOL_SHA256  $tmp" | sha256sum -c --quiet - || { rm -f "$tmp"; die "cachetool's checksum does not match."; }
        install -m 0755 "$tmp" /usr/local/bin/cachetool
        rm -f "$tmp"
        success "cachetool installed."
    fi
}

# install_opcache_reset: the root-owned copy that the sudoers rule names. deploy.sh warns when it
# differs from tools/reset_opcache.sh in the clone.
install_opcache_reset ()
{
    install -m 0755 -o root -g root "$CLONE_DIR/tools/reset_opcache.sh" /usr/local/bin/reset_opcache.sh
    success "Installed /usr/local/bin/reset_opcache.sh."
}

# link_command: adam-deploy on every user's PATH, and root's (sudo's secure_path has /usr/local/bin).
link_command ()
{
    ln -sfn "$CLONE_DIR/bin/adam-deploy" /usr/local/bin/adam-deploy
    success "Linked /usr/local/bin/adam-deploy."
}

write_sudoers_rule ()
{
    local tmp
    tmp=$(mktemp)
    render_template "$TEMPLATES_DIR/sudoers-opcache" "DEPLOY_USER=$DEPLOY_USER" "FPM_USER=$FPM_USER" > "$tmp"
    visudo -cf "$tmp" > /dev/null || { rm -f "$tmp"; die "The sudoers rule did not pass visudo -c."; }
    install -m 0440 -o root -g root "$tmp" /etc/sudoers.d/deploy-user-cachetool
    rm -f "$tmp"
    success "Sudoers rule: $DEPLOY_USER may reset OPcache as $FPM_USER."
}

set_up_log ()
{
    groupadd -f deployers
    usermod -aG deployers "$DEPLOY_USER"
    touch "$LOG_PATH"
    chown root:deployers "$LOG_PATH"
    chmod 664 "$LOG_PATH"
    render_template "$TEMPLATES_DIR/logrotate-deployment" "LOG_FILE=$LOG_PATH" > /etc/logrotate.d/adam-deployment
    success "Log $LOG_PATH, rotated daily."
}

# install_cron_line: adds the line unless a line already runs this clone's deploy.sh.
install_cron_line ()
{
    local line="*/5 * * * * cd $CLONE_DIR && git pull && ./deploy.sh >> $LOG_PATH 2>&1" current
    current=$(crontab -u "$DEPLOY_USER" -l 2> /dev/null || true)
    if grep -qF "cd $CLONE_DIR && " < <(grep -v '^[[:space:]]*#' <<< "$current"); then
        info "$DEPLOY_USER's crontab already runs deploy.sh from $CLONE_DIR."
    else
        printf '%s\n%s\n' "$current" "$line" | sed '/^$/d' | crontab -u "$DEPLOY_USER" -
        success "Cron line added for $DEPLOY_USER."
    fi
    chown -R "$DEPLOY_USER:" "$CLONE_DIR"
}

main "$@"
