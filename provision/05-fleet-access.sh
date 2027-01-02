#!/bin/bash
# Lets the ADAM console (adam-ping, on the central server) ask this server what it hosts, over SSH.
#
#   sudo provision/05-fleet-access.sh --key "ssh-ed25519 AAAA..." --from <central server's address>[,<address>]
#   sudo provision/05-fleet-access.sh                 # repair: keeps the key and addresses already set
#   sudo provision/05-fleet-access.sh --remove
#
# It makes the account adam-fleet, which has no password and no shell access: its one key works only
# from the addresses given, and can only run tools/fleet-gate.sh, which accepts a fixed list of
# requests. Everything that decides what the key may do belongs to root, so neither adam-fleet nor
# the deploy user can widen it. Run 04-deploy-agent.sh first.

set -euo pipefail

CLONE_DIR=$(readlink -f "$(dirname "$(readlink -f "$0")")/..")
# shellcheck source=lib/common.sh
source "$CLONE_DIR/lib/common.sh"

FLEET_USER="adam-fleet"
FLEET_HOME="/var/lib/adam-fleet"
FLEET_LIB="/usr/local/lib/adam-fleet"
SUDOERS_FILE="/etc/sudoers.d/adam-fleet"
KEYS_FILE="$FLEET_HOME/.ssh/authorized_keys"

info () { echo -e "\033[34m[INFO]\033[0m $1"; }
success () { echo -e "\033[32m[SUCCESS]\033[0m $1"; }
die () { echo -e "\033[31m[ERROR]\033[0m $1" >&2; exit 1; }
usage () { sed -n '4,6s/^#   //p' "$0"; }

main ()
{
    local key="" from="" remove=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --key | --from)
                [ $# -ge 2 ] || die "$1 needs a value."
                if [ "$1" = "--key" ]; then key="$2"; else from="$2"; fi
                shift 2
                ;;
            --remove) remove=1; shift ;;
            -h | --help) usage; return 0 ;;
            *) usage >&2; die "Unknown argument: $1" ;;
        esac
    done
    # Checked before anything else, so a typing mistake is reported without root too.
    [ -z "$key" ] || valid_key "$key" || die "--key must be one ssh-ed25519 public key: 'ssh-ed25519 AAAA... comment'."
    [ -z "$from" ] || valid_from "$from" || die "--from must be IP addresses separated by commas, with no names, ranges or wildcards."
    [ "$EUID" -eq 0 ] || die "Run this as root: sudo $0"

    if [ "$remove" -eq 1 ]; then
        remove_access
        return 0
    fi

    if [ -z "$key" ] || [ -z "$from" ]; then
        [ -z "$key$from" ] || die "Give --key and --from together."
        [ -f "$KEYS_FILE" ] || { usage >&2; die "This server has no key for the console yet: give --key and --from."; }
    fi

    DEPLOY_USER=$(stat -c %U "$CLONE_DIR")
    [ "$DEPLOY_USER" != "root" ] || die "$CLONE_DIR belongs to root. Clone these scripts as the deploy user."
    [ -e /usr/local/bin/adam-deploy ] || die "adam-deploy is not installed. Run sudo provision/04-deploy-agent.sh first."

    make_user
    install_gate
    [ -z "$key" ] || write_key "$key" "$from"
    write_sudoers
    check_sshd
    test_gate
    show_host_keys
}

# valid_key <line>: one ed25519 public key and nothing that authorized_keys would read as an option.
valid_key ()
{
    [[ "$1" =~ ^ssh-ed25519\ [A-Za-z0-9+/]+=*(\ [A-Za-z0-9@._-]+)?$ ]] && ssh-keygen -l -f - <<< "$1" > /dev/null 2>&1
}

# valid_from <list>: IP addresses only, because sshd reads names, "*" and "!" in from= as patterns.
valid_from ()
{
    local address
    local -a list
    [[ "$1" =~ ^[0-9A-Fa-f.:,]+$ ]] && [[ "$1" != *, ]] || return 1
    IFS=',' read -r -a list <<< "$1"
    [ ${#list[@]} -gt 0 ] || return 1
    for address in "${list[@]}"; do
        [[ "$address" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$address" =~ ^[0-9A-Fa-f]*:[0-9A-Fa-f:]+$ ]] || return 1
    done
}

make_user ()
{
    if ! id "$FLEET_USER" > /dev/null 2>&1; then
        # sshd runs the forced command through the account's shell, so the shell must be a real one.
        useradd --system --user-group --home-dir "$FLEET_HOME" --no-create-home --shell /bin/sh "$FLEET_USER"
        success "Created the account $FLEET_USER."
    fi
    # "*" is no password, like "!", but "!" also means locked, and sshd refuses a locked account
    # when UsePAM is off, as 01-base.sh sets it.
    usermod -p '*' "$FLEET_USER"
    install -d -m 0755 -o root -g root "$FLEET_HOME" "$FLEET_HOME/.ssh"
}

install_gate ()
{
    install -d -m 0755 -o root -g root "$FLEET_LIB"
    install -m 0755 -o root -g root "$CLONE_DIR/tools/fleet-gate.sh" "$FLEET_LIB/gate"
    printf 'deploy_user=%s\n' "$DEPLOY_USER" > "$FLEET_LIB/fleet.conf"
    chmod 0644 "$FLEET_LIB/fleet.conf"
    success "Installed $FLEET_LIB/gate."
}

write_key ()
{
    local tmp
    tmp=$(mktemp)
    printf 'restrict,from="%s",command="%s/gate" %s\n' "$2" "$FLEET_LIB" "$1" > "$tmp"
    install -m 0644 -o root -g root "$tmp" "$KEYS_FILE"
    rm -f "$tmp"
    success "The console's key works from $2 only."
}

write_sudoers ()
{
    local tmp
    tmp=$(mktemp)
    render_template "$CLONE_DIR/templates/sudoers-fleet" "DEPLOY_USER=$DEPLOY_USER" > "$tmp"
    visudo -cf "$tmp" > /dev/null || { rm -f "$tmp"; die "The sudoers rule did not pass visudo -c."; }
    install -m 0440 -o root -g root "$tmp" "$SUDOERS_FILE"
    rm -f "$tmp"
    success "Sudoers rule: $FLEET_USER may run the console's requests as $DEPLOY_USER (listed in $SUDOERS_FILE)."
}

# check_sshd: warns about settings that would refuse the account. It changes none of them.
check_sshd ()
{
    local settings
    settings=$(sshd -T -C "user=$FLEET_USER,host=localhost,addr=127.0.0.1" 2> /dev/null) || return 0
    if grep -qE '^(allowusers|allowgroups) ' <<< "$settings"; then
        info "sshd_config limits who may log in (AllowUsers or AllowGroups). Make sure it includes $FLEET_USER."
    fi
    if ! grep -qE '^authorizedkeysfile .*\.ssh/authorized_keys' <<< "$settings"; then
        info "sshd_config keeps authorized keys somewhere else, so $KEYS_FILE may not be read."
    fi
    info "sshd listens on port $(awk '$1 == "port" { print $2 }' <<< "$settings" | paste -sd ' ' -). The firewall must let the console's server reach it."
}

# test_gate: runs the whole chain except sshd, so a mistake shows here and not on the console.
test_gate ()
{
    if sudo -u "$FLEET_USER" env SSH_ORIGINAL_COMMAND=inventory "$FLEET_LIB/gate" | jq -e '.protocol' > /dev/null; then
        success "The inventory works."
    else
        die "$FLEET_LIB/gate could not make the inventory (above)."
    fi
}

show_host_keys ()
{
    local file
    echo
    info "Add this server on the console's Hosts page. After its first check, the page must show this fingerprint:"
    for file in /etc/ssh/ssh_host_*_key.pub; do
        [ -f "$file" ] && ssh-keygen -l -f "$file" | awk '{ print "    " $2 " " $NF }'
    done
    return 0
}

remove_access ()
{
    # The key first: once it is gone nothing else can be used.
    rm -f "$KEYS_FILE" "$SUDOERS_FILE"
    rm -f "$FLEET_LIB/gate" "$FLEET_LIB/fleet.conf"
    rmdir "$FLEET_LIB" "$FLEET_HOME/.ssh" "$FLEET_HOME" 2> /dev/null || true
    if id "$FLEET_USER" > /dev/null 2>&1; then userdel "$FLEET_USER"; fi
    success "The console can no longer reach this server."
}

main "$@"
