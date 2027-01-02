#!/bin/bash
# The only thing the console's SSH key can run on this server. provision/05-fleet-access.sh installs
# it, owned by root, as /usr/local/lib/adam-fleet/gate, and adam-fleet's authorized_keys names it as
# the forced command: sshd runs it whatever the client asked for, and puts that request in
# SSH_ORIGINAL_COMMAND.
#
# A request must equal one of the words in REQUESTS. It is compared and never evaluated or split into
# arguments, so it cannot carry a command of its own. What a request needs to know (a school, a
# release, a value) arrives on standard input, and adam-deploy checks it (lib/console.sh).
#
#   inventory    what this server hosts. Changes nothing.
#   the others   adam-deploy console <request>, described in lib/console.sh.
#
# Every request runs as the deploy user, never as root. templates/sudoers-fleet lists the same words.

set -euo pipefail

# adam-deploy inventory reads this line from the installed gate, to tell the console what it accepts.
REQUESTS="inventory deploy lock unlock rollback config:show config:set"

CONF="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/fleet.conf"

refuse ()
{
    echo "fleet-gate: $1" >&2
    exit 2
}

DEPLOY_USER=$(sed -n 's/^deploy_user=//p' "$CONF" 2> /dev/null | head -n 1)
[[ "$DEPLOY_USER" =~ ^[a-z_][a-z0-9_.-]*$ ]] || refuse "$CONF names no deploy user. Run provision/05-fleet-access.sh again."

if [ "${SSH_ORIGINAL_COMMAND:-}" = "inventory" ]; then
    exec sudo -n -u "$DEPLOY_USER" /usr/local/bin/adam-deploy inventory
fi
for request in $REQUESTS; do
    if [ "${SSH_ORIGINAL_COMMAND:-}" = "$request" ]; then
        exec sudo -n -u "$DEPLOY_USER" /usr/local/bin/adam-deploy console "$request"
    fi
done
refuse "that request is not allowed."
