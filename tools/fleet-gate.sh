#!/bin/bash
# The only thing the console's SSH key can run on this server. provision/05-fleet-access.sh installs
# it, owned by root, as /usr/local/lib/adam-fleet/gate, and adam-fleet's authorized_keys names it as
# the forced command: sshd runs it whatever the client asked for, and puts that request in
# SSH_ORIGINAL_COMMAND.
#
# A request must equal one of the words below. It is compared and never evaluated, split into
# arguments or passed on, so it cannot carry a command of its own.
#
#   inventory    adam-deploy inventory, as the deploy user: what this server hosts. Changes nothing.

set -euo pipefail

CONF="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/fleet.conf"

refuse ()
{
    echo "fleet-gate: $1" >&2
    exit 2
}

DEPLOY_USER=$(sed -n 's/^deploy_user=//p' "$CONF" 2> /dev/null | head -n 1)
[[ "$DEPLOY_USER" =~ ^[a-z_][a-z0-9_.-]*$ ]] || refuse "$CONF names no deploy user. Run provision/05-fleet-access.sh again."

case "${SSH_ORIGINAL_COMMAND:-}" in
    inventory)
        exec sudo -n -u "$DEPLOY_USER" /usr/local/bin/adam-deploy inventory
        ;;
    *)
        refuse "that request is not allowed."
        ;;
esac
