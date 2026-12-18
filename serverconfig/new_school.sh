#!/bin/bash
# Moved to provision/new-school.sh. This stub stays until 2027-02-18 (two months), then goes.
echo "Note: serverconfig/new_school.sh has moved to provision/new-school.sh. Running that." >&2
exec "$(dirname "$(readlink -f "$0")")/../provision/new-school.sh" "$@"
