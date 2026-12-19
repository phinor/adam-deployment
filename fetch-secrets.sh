#!/bin/bash
#
# Download the shared secrets asset (secrets.ini) of a release into a release folder.
#
# Usage:  <release JSON on stdin> | GH_TOKEN=... REQUIRE_SECRETS=0|1 fetch-secrets.sh <target-dir>
#
# Exits 0 only when <target-dir>/secrets.ini is valid, or when the release has no
# such asset and REQUIRE_SECRETS=0. Never prints the token or any secret value.

set -eo pipefail

# The logic lives in lib/secrets.sh, which deploy.sh uses too.
# shellcheck source=lib/secrets.sh
source "$(dirname "$(readlink -f "$0")")/lib/secrets.sh"
fetch_release_secrets "$@"
