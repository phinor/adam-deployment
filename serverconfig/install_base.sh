#!/bin/bash
# Moved to provision/01-base.sh. This stub stays until 2027-02-18 (two months), then goes.
echo "Note: serverconfig/install_base.sh has moved to provision/01-base.sh. Running that." >&2
exec "$(dirname "$(readlink -f "$0")")/../provision/01-base.sh" "$@"
