#!/bin/bash
# Moved to tools/tune.sh. This stub stays until 2027-02-18 (two months), then goes.
echo "Note: serverconfig/tune.sh has moved to tools/tune.sh. Running that." >&2
exec "$(dirname "$(readlink -f "$0")")/../tools/tune.sh" "$@"
