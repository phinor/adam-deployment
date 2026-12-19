#!/bin/bash
# Moved to provision/02-web.sh. This stub stays until 2027-02-18 (two months), then goes.
echo "Note: serverconfig/install_web.sh has moved to provision/02-web.sh. Running that." >&2
exec "$(dirname "$(readlink -f "$0")")/../provision/02-web.sh" "$@"
