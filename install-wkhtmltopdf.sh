#!/bin/bash
# Moved to provision/03-wkhtmltopdf.sh. This stub stays until 2027-02-18 (two months), then goes.
echo "Note: install-wkhtmltopdf.sh has moved to provision/03-wkhtmltopdf.sh. Running that." >&2
exec "$(dirname "$(readlink -f "$0")")/provision/03-wkhtmltopdf.sh" "$@"
