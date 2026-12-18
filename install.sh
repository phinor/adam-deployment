#!/bin/bash
# Moved to provision/04-deploy-agent.sh. This stub stays until 2027-02-18 (two months), then goes.
echo "Note: install.sh has moved to provision/04-deploy-agent.sh. Running that." >&2
exec "$(dirname "$(readlink -f "$0")")/provision/04-deploy-agent.sh" "$@"
