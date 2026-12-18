#!/bin/bash
# Keeps ADAM's school configuration files in one shared folder, outside every release, and links
# them into a release.
#
# Usage: sync-configs.sh <configs-dir> <release-dir> [<live-release-dir>]
#
# A configuration file is config.ini or config.<host>.ini. Other .ini files (secrets.ini) belong to
# the release and are not touched.
#
#   1. Collect: an ordinary file (not a link) in the live release is copied into <configs-dir>. Once
#      a server has been converted the live release holds only links, so an ordinary file there was
#      written after the shared copy: by a script, or by an edit (sed -i, mv) that replaced the
#      link. It therefore replaces the shared copy, which is kept in <configs-dir>/replaced/.
#   2. Link: every configuration file in <configs-dir> is linked into <release-dir>, replacing
#      whatever has that name there.
#   3. Tidy: a link in <release-dir> whose file has gone is removed. ADAM would otherwise still list
#      that school for --all-tenants and, finding no file, run the command against config.ini.
#
# Running it again changes nothing, so it is also the repair command for a live release:
#   sync-configs.sh /var/www/adam/configs /var/www/adam/live /var/www/adam/live
#
# CONFIGS_GROUP (default www-data) is the group given read access to a newly created <configs-dir>.

set -eo pipefail

if [ $# -lt 2 ] || [ $# -gt 3 ]; then
    echo "Usage: $0 <configs-dir> <release-dir> [<live-release-dir>]" >&2
    exit 2
fi

# The logic lives in lib/configs.sh, which deploy.sh uses too.
# shellcheck source=lib/configs.sh
source "$(dirname "$(readlink -f "$0")")/lib/configs.sh"
sync_configs "$@"
