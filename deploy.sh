#!/bin/bash
# Deploys the latest ADAM release. Cron runs it every five minutes as the deploy user:
#   cd <clone> && git pull && ./deploy.sh >> /var/log/deployment.log 2>&1
#
# Each run checks GitHub up to five times, a minute apart (run_checks). A check that finds nothing
# to do writes nothing to the log; deploy-status records it.
#
# Exit codes: 0 when deployed, already current, backing off a failed release, waiting out a short
# GitHub outage or manually locked; 99 when another run holds deploy.mutex; otherwise the failing
# step's code. The steps are in lib/release.sh.
#
# Only function definitions come before the last line, `main "$@"`: Bash reads a script as it runs
# it, and git pull may replace this file under a running process.

set -eo pipefail

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")

# Every release has carried a secrets.ini asset since 2026-12-18, and ADAM no longer has the secrets in source,
# so a release without one (and nothing carried from the live release) is refused.
# shellcheck disable=SC2034 # read by build_release in lib/release.sh
REQUIRE_SECRETS=1

# Every release has carried an adam-<tag>.tar.gz build since 26.12.1 (2026-12-19). GitHub's tarball has no browser
# scripts once ADAM stops committing them, so a release without a build is refused.
# shellcheck disable=SC2034 # read by build_release in lib/release.sh
REQUIRE_BUILD=1

# load_lib <file>: sources lib/<file>. A missing or broken one stops the deployment before
# anything is changed.
load_lib ()
{
    if [ ! -f "$SCRIPT_DIR/lib/$1" ]; then
        echo "Error: $SCRIPT_DIR/lib/$1 is missing. Check this clone (git status)." >&2
        exit 1
    fi
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/lib/$1" || { echo "Error: $SCRIPT_DIR/lib/$1 could not be loaded." >&2; exit 1; }
}

main ()
{
    local lib
    for lib in config.sh status.sh report.sh clone.sh configs.sh secrets.sh maintenance.sh release.sh; do
        load_lib "$lib"
    done

    # Reads only NAME=value lines, checks the required keys and fills in the optional ones.
    load_config "$SCRIPT_DIR/deploy.conf"
    set_release_paths
    # A stale clone is reported and never switched; otherwise the next run follows DEPLOY_BRANCH.
    if check_clone; then
        follow_deploy_branch
    fi
    run_checks
}

main "$@"
