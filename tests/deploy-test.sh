#!/bin/bash
# Runs the real deploy.sh against a temporary APP_BASE_DIR, with curl, composer, php and sudo
# replaced by fakes on PATH. The fake curl answers the GitHub API from $WORK/api and serves
# tarballs from $WORK/tarballs, so no network is used.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
FAILS=0

pass () { echo "ok:   $1"; }
fail () { echo "FAIL: $1"; FAILS=$((FAILS + 1)); }
check ()
{
    local description="$1"
    shift
    if "$@"; then pass "$description"; else fail "$description"; fi
}
contains () { grep -qF -- "$2" "$1"; }
lacks () { ! grep -qF -- "$2" "$1"; }
equals () { [ "$1" = "$2" ]; }

# --- Fakes ---
mkdir -p "$WORK/bin" "$WORK/api" "$WORK/tarballs" "$WORK/assets" "$WORK/reports"

# curl: the API URL answers $WORK/api/latest.json; a tarball URL (…/tarball/<tag>) is served
# from $WORK/tarballs/<tag>.tar.gz, or fails like curl --fail on a 404.
cat > "$WORK/bin/curl" <<'EOF'
#!/bin/bash
# The API answers with an ETag (the body's checksum) and 304 to a matching If-None-Match.
out="" url="" headers="" format="" match=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        -D) headers="$2"; shift 2 ;;
        -w) format="$2"; shift 2 ;;
        -H) case "$2" in If-None-Match:*) match="${2#If-None-Match: }" ;; esac; shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
echo "curl $url${match:+ if-none-match}" >> "$FAKE_LOG"
case "$url" in
    https://notify.test*)
        [ -z "${FAKE_NOTIFY_FAILS:-}" ] || exit 7
        cat > "$FAKE_REPORTS/$(date +%s%N).json"
        exit 0 ;;
    */releases/latest)
        if [ -n "${FAKE_API_STATUS:-}" ]; then
            echo '{"message":"Server Error"}' > "${out:-/dev/stdout}"
            [ -z "$format" ] || printf '%s' "$FAKE_API_STATUS"
            exit 0
        fi
        etag="\"$(md5sum < "$FAKE_API/latest.json" | cut -c1-16)\""
        [ -z "$headers" ] || printf 'HTTP/2 200\r\netag: %s\r\n\r\n' "$etag" > "$headers"
        if [ -n "$match" ] && [ "$match" = "$etag" ]; then
            echo "304" >> "$FAKE_LOG"
            : > "${out:-/dev/null}"
            [ -z "$format" ] || printf '304'
            exit 0
        fi
        body="$FAKE_API/latest.json" ;;
    */tarball/*) body="$FAKE_TARBALLS/${url##*/}.tar.gz" ;;
    */releases/assets/*) body="$FAKE_ASSETS/${url##*/}" ;;
    *) exit 22 ;;
esac
[ -f "$body" ] || exit 22
if [ -n "$out" ]; then cp "$body" "$out"; else cat "$body"; fi
[ -z "$format" ] || printf '200'
EOF

cat > "$WORK/bin/composer" <<'EOF'
#!/bin/bash
echo "composer $*" >> "$FAKE_LOG"
if [ -n "${FAKE_COMPOSER_FAILS:-}" ]; then
    echo "Your requirements could not be resolved (token ghp_abcdefghijklmnopqrstuvwxyz0123456789)"
    exit 1
fi
EOF

# php <release>/adam <command>: logs which release ran which command.
cat > "$WORK/bin/php" <<'EOF'
#!/bin/bash
echo "php $(basename "$(dirname "$(readlink -f "$1")")") ${*:2}" >> "$FAKE_LOG"
EOF

# sudo: -n -l prints $FAKE_SUDO_RULES; reset_opcache.sh fails when FAKE_OPCACHE_FAILS is set.
cat > "$WORK/bin/sudo" <<'EOF'
#!/bin/bash
echo "sudo $*" >> "$FAKE_LOG"
if [ "$*" = "-n -l" ]; then printf '%s\n' "${FAKE_SUDO_RULES:-}"; exit 0; fi
case "$*" in *reset_opcache.sh*) [ -z "${FAKE_OPCACHE_FAILS:-}" ] ;; esac
EOF
chmod +x "$WORK/bin/"*

# --- The clone and the server ---
CLONE="$WORK/clone"
mkdir -p "$CLONE"
cp -R "$ROOT/deploy.sh" "$ROOT/sync-configs.sh" "$ROOT/fetch-secrets.sh" "$ROOT/restore-school-backup.sh" "$ROOT/tools" "$ROOT/lib" "$ROOT/bin" "$CLONE/"
cp "$ROOT/tools/reset_opcache.sh" "$WORK/installed-reset_opcache.sh"
# The fake releases carry no secrets.ini asset, so most cases run with the requirement off; the last
# section turns it back on. fetch-secrets-test.sh covers the asset itself.
check "secrets: the shipped deploy.sh requires secrets.ini" contains "$CLONE/deploy.sh" "REQUIRE_SECRETS=1"
sed -i 's/^REQUIRE_SECRETS=1$/REQUIRE_SECRETS=0/' "$CLONE/deploy.sh"
# Most fake releases have no build either; section 20 turns that requirement back on.
check "build: the shipped deploy.sh requires a build" contains "$CLONE/deploy.sh" "REQUIRE_BUILD=1"
sed -i 's/^REQUIRE_BUILD=1$/REQUIRE_BUILD=0/' "$CLONE/deploy.sh"
BASE="$WORK/base"
echo "secret-token" > "$WORK/token"

write_conf ()
{
    cat > "$CLONE/deploy.conf" <<EOF
GITHUB_REPO="phinor/adam"
TOKEN_PATH="$WORK/token"
APP_BASE_DIR="$BASE"
KEEP_RELEASES=${1:-3}
FPM_USER="$(id -un)"
EOF
}

# make_release <tag>: builds a tarball for the tag (one top-level folder, as GitHub's) and points
# the API's latest release at it.
make_release ()
{
    local tag="$1" src="$WORK/src/phinor-adam-$1"
    mkdir -p "$src/includes"
    echo "<?php // $tag" > "$src/adam"
    echo "$tag" > "$src/VERSION"
    tar -czf "$WORK/tarballs/$tag.tar.gz" -C "$WORK/src" "phinor-adam-$tag"
    point_latest_at "$tag"
}

# point_latest_at <tag> [<asset>...]: the API's latest release is <tag>, with the named files in
# $WORK/assets as its assets.
point_latest_at ()
{
    local tag="$1" assets="" name
    shift
    for name in "$@"; do
        assets="$assets${assets:+,}{\"name\":\"$name\",\"url\":\"https://api.github.com/repos/phinor/adam/releases/assets/$name\"}"
    done
    printf '{"tag_name":"%s","tarball_url":"https://api.github.com/repos/phinor/adam/tarball/%s","assets":[%s]}\n' \
        "$tag" "$tag" "$assets" > "$WORK/api/latest.json"
}

# make_build <tag>: builds adam-<tag>.tar.gz (as create-release.yml does: one top-level folder
# adam-<tag>/, with vendor/) and its .sha256 in $WORK/assets, and points the latest release at
# them. GitHub's tarball for the tag is made too, so a test sees which one was installed.
make_build ()
{
    local tag="$1" src="$WORK/build/adam-$1"
    make_release "$tag"
    mkdir -p "$src/includes" "$src/vendor"
    echo "<?php // $tag" > "$src/adam"
    echo "$tag build" > "$src/VERSION"
    echo "<?php // autoload" > "$src/vendor/autoload.php"
    tar -czf "$WORK/assets/adam-$tag.tar.gz" -C "$WORK/build" "adam-$tag"
    (cd "$WORK/assets" && sha256sum "adam-$tag.tar.gz" > "adam-$tag.tar.gz.sha256")
    point_latest_at "$tag" "adam-$tag.tar.gz" "adam-$tag.tar.gz.sha256"
}

# deploy: runs deploy.sh as cron does; output in $WORK/out, exit code in $RC.
deploy ()
{
    : > "$WORK/fake.log"
    (cd "$CLONE" && PATH="$WORK/bin:$PATH" FAKE_LOG="$WORK/fake.log" FAKE_API="$WORK/api" \
        FAKE_TARBALLS="$WORK/tarballs" FAKE_ASSETS="$WORK/assets" FAKE_REPORTS="$WORK/reports" \
        BUGSNAG_NOTIFY_URL="https://notify.test/" OPCACHE_SCRIPT_INSTALLED="$WORK/installed-reset_opcache.sh" \
        DEPLOY_CHECKS_PER_RUN="${CHECKS:-1}" DEPLOY_CHECK_INTERVAL="${INTERVAL:-0}" \
        ./deploy.sh) > "$WORK/out" 2>&1
    RC=$?
}

live_release () { basename "$(readlink -f "$BASE/live")"; }

# cli <args...>: runs bin/adam-deploy as deploy.sh is run; output in $WORK/out, exit code in $RC.
cli ()
{
    : > "$WORK/fake.log"
    (cd "$CLONE" && PATH="$WORK/bin:$PATH" FAKE_LOG="$WORK/fake.log" FAKE_API="$WORK/api" \
        FAKE_TARBALLS="$WORK/tarballs" FAKE_REPORTS="$WORK/reports" BUGSNAG_NOTIFY_URL="https://notify.test/" \
        OPCACHE_SCRIPT_INSTALLED="$WORK/installed-reset_opcache.sh" \
        bin/adam-deploy "$@") > "$WORK/out" 2>&1 < /dev/null
    RC=$?
}
reports () { find "$WORK/reports" -name '*.json' | wc -l; }
last_report () { find "$WORK/reports" -name '*.json' | sort | tail -n 1; }
status () { awk -v key="$1" 'index($0, key "=") == 1 { v = substr($0, length(key) + 2) } END { print v }' "$BASE/deploy-status"; }

mkdir -p "$BASE/configs"
echo "[settings]" > "$BASE/configs/config.school.test.ini"
write_conf 3

# --- 1. A first deployment ---
make_release aaa1111
deploy
check "first: exits 0" equals "$RC" 0
check "first: live points at the release" equals "$(live_release)" "aaa1111"
check "first: current.txt names it" equals "$(cat "$BASE/current.txt")" "aaa1111"
check "first: the release knows its version" equals "$(cat "$BASE/releases/aaa1111/includes/current.txt")" "aaa1111"
check "first: composer ran in the build" contains "$WORK/fake.log" "composer install --no-dev --optimize-autoloader --no-progress"
check "first: migrations ran on the new release" contains "$WORK/fake.log" "php tmp-aaa1111-"
check "first: the school's configuration is linked" [ -L "$BASE/releases/aaa1111/config.school.test.ini" ]
check "first: caches cleared on the live release" contains "$WORK/fake.log" "php aaa1111 cache:clear --all-tenants"
check "first: queue restarted" contains "$WORK/fake.log" "php aaa1111 queue:restart --all-tenants"
check "first: OPcache reset as FPM_USER" contains "$WORK/fake.log" "sudo -u $(id -un) /usr/local/bin/reset_opcache.sh"
check "first: says it succeeded" contains "$WORK/out" "Deployment of version aaa1111 successful!"
check "first: no temporary folder left" [ -z "$(find "$BASE/releases" -maxdepth 1 -name 'tmp-*')" ]
check "first: no run folder left" [ -z "$(find "$BASE" -maxdepth 1 -name '.deploy-run.*')" ]
check "first: status says deployed" equals "$(status result)|$(status release)" "deployed|aaa1111"
check "first: nothing reported" equals "$(reports)" 0

# --- 2. Nothing new ---
deploy
check "unchanged: exits 0" equals "$RC" 0
check "unchanged: writes nothing to the log" equals "$(cat "$WORK/out")" ""
check "unchanged: asks with the ETag" contains "$WORK/fake.log" "if-none-match"
check "unchanged: GitHub answers 304" contains "$WORK/fake.log" "304"
check "unchanged: the check is recorded" [ -n "$(status last_check)" ]
check "unchanged: downloads nothing" lacks "$WORK/fake.log" "tarball"
check "unchanged: runs no ADAM command" lacks "$WORK/fake.log" "php "
check "unchanged: status says current" equals "$(status result)" "current"

# --- 3. A failed build leaves live alone ---
make_release bbb2222
FAKE_COMPOSER_FAILS=1 deploy
check "failed build: exits non-zero" [ "$RC" -ne 0 ]
check "failed build: live unchanged" equals "$(live_release)" "aaa1111"
check "failed build: current.txt unchanged" equals "$(cat "$BASE/current.txt")" "aaa1111"
check "failed build: temporary folder removed" [ -z "$(find "$BASE/releases" -maxdepth 1 -name 'tmp-*')" ]
check "failed build: no release folder" [ ! -e "$BASE/releases/bbb2222" ]
check "failed build: no migrations" lacks "$WORK/fake.log" "schema:migrate"
check "failed build: status names the step" equals "$(status result)|$(status step)|$(status release)" "failed|composer install|bbb2222"
check "failed build: reported once" equals "$(reports)" 1
REPORT=$(last_report)
check "report: class" equals "$(jq -r '.events[0].exceptions[0].errorClass' "$REPORT")" "DeploymentFailed"
check "report: the step is the context" equals "$(jq -r '.events[0].context' "$REPORT")" "composer install"
check "report: grouped by class and step" equals "$(jq -r '.events[0].groupingHash' "$REPORT")" "DeploymentFailed:composer install"
check "report: target and live releases" equals "$(jq -r '.events[0].metaData.deployment | .target_release + "|" + .live_release' "$REPORT")" "bbb2222|aaa1111"
check "report: carries the output" grep -q "could not be resolved" <<< "$(jq -r '.events[0].metaData.deployment.output' "$REPORT")"
check "report: no token in it" lacks "$REPORT" "ghp_abcdefghij"
check "report: says it reported" contains "$WORK/out" "Reported to BugSnag"

# Back-off: the failed release waits 5 minutes, quietly, even though GitHub answers 304.
deploy
check "back-off: exits 0" equals "$RC" 0
check "back-off: no build" lacks "$WORK/fake.log" "composer"
check "back-off: nothing in the log" equals "$(cat "$WORK/out")" ""
DEPLOY_NOW=1 FAKE_COMPOSER_FAILS=1 deploy
check "DEPLOY_NOW: tries at once" contains "$WORK/fake.log" "composer"
check "same failure again: not reported again" equals "$(reports)" 1
check "same failure again: still fails" [ "$RC" -ne 0 ]
check "same failure again: counted" equals "$(status failures)" 2

# The report window: a failure reported over a day ago is reported again.
sed -i 's/^reported_at=.*/reported_at=1/' "$BASE/deploy-status"
DEPLOY_NOW=1 FAKE_NOTIFY_FAILS=1 FAKE_COMPOSER_FAILS=1 deploy
check "unreachable BugSnag: says so" contains "$WORK/out" "could not report this failure"
check "unreachable BugSnag: exit code unchanged" equals "$RC" 1
DEPLOY_NOW=1 FAKE_COMPOSER_FAILS=1 deploy
check "a day later: reported again" equals "$(reports)" 2
check "four failures: the back-off is an hour" equals "$(status failures)" 4
sed -i 's/^failed_at=.*/failed_at='"$(($(date +%s) - 30 * 60))"'/' "$BASE/deploy-status"
deploy
check "four failures, 30 minutes on: still waiting" lacks "$WORK/fake.log" "composer"

# --- 4. A later run retries it once the back-off is over ---
sed -i 's/^failed_at=.*/failed_at=1/' "$BASE/deploy-status"
deploy
check "retry: exits 0" equals "$RC" 0
check "retry: live is the new release" equals "$(live_release)" "bbb2222"
check "retry: the failure count is cleared" equals "$(status failures)" ""

# --- 5. Manual lock ---
make_release ccc3333
touch "$BASE/deploy.lock"
deploy
check "locked: exits 0" equals "$RC" 0
check "locked: says so" contains "$WORK/out" "Deployment is MANUALLY locked"
check "locked: live unchanged" equals "$(live_release)" "bbb2222"
check "locked: GitHub is not asked" lacks "$WORK/fake.log" "curl"
rm "$BASE/deploy.lock"

# --- 6. Another run holds deploy.mutex ---
exec 9> "$BASE/deploy.mutex"
flock -n 9
deploy
check "busy: exits 99" equals "$RC" 99
check "busy: live unchanged" equals "$(live_release)" "bbb2222"
flock -u 9
exec 9>&-

# --- 7. Pruning keeps KEEP_RELEASES ---
deploy
make_release ddd4444
deploy
make_release fff6666
deploy
check "prune: live is the newest" equals "$(live_release)" "fff6666"
# KEEP_RELEASES counts the releases kept besides the live one.
check "prune: live and three more kept" equals "$(find "$BASE/releases" -mindepth 1 -maxdepth 1 -type d | wc -l)" 4
check "prune: the oldest went" [ ! -e "$BASE/releases/aaa1111" ]
check "prune: the previous is kept" [ -d "$BASE/releases/ddd4444" ]

# --- 8. A release deleted on GitHub: the previous one is re-used, without a build ---
point_latest_at ddd4444
rm "$WORK/tarballs/ddd4444.tar.gz"
deploy
check "global rollback: exits 0" equals "$RC" 0
check "global rollback: live is the older release" equals "$(live_release)" "ddd4444"
check "global rollback: re-uses the folder" contains "$WORK/out" "Release directory for ddd4444 already exists. Re-using."
check "global rollback: builds nothing" lacks "$WORK/fake.log" "composer"
check "global rollback: the newer folder is kept" [ -d "$BASE/releases/fff6666" ]

# --- 9. Maintenance locks carry over ---
touch "$BASE/releases/ddd4444/.maintenance.school.test"
make_release eee5555
deploy
check "maintenance: the closed school stays closed" [ -f "$BASE/releases/eee5555/.maintenance.school.test" ]

# --- 10. A step that fails part-way (a corrupt archive) stops the run ---
echo "not a tarball" > "$WORK/tarballs/ggg7777.tar.gz"
point_latest_at ggg7777
BEFORE=$(reports)
deploy
check "corrupt archive: a new failure is reported at once" equals "$(reports)" $((BEFORE + 1))
check "corrupt archive: the step is named" equals "$(jq -r '.events[0].context' "$(last_report)")" "download the release"
check "corrupt archive: exits non-zero" [ "$RC" -ne 0 ]
check "corrupt archive: says it failed" contains "$WORK/out" "Deployment FAILED"
check "corrupt archive: live unchanged" equals "$(live_release)" "eee5555"
check "corrupt archive: no composer run" lacks "$WORK/fake.log" "composer"
check "corrupt archive: temporary folder removed" [ -z "$(find "$BASE/releases" -maxdepth 1 -name 'tmp-*')" ]

# --- 11. secrets.ini is carried, overrides applied, links not copied ---
echo "google_client_secret = x" > "$BASE/releases/eee5555/secrets.ini"
mkdir -p "$BASE/override/includes"
echo "override" > "$BASE/override/includes/site.txt"
make_release hhh8888
deploy
check "carry: exits 0" equals "$RC" 0
check "carry: secrets.ini carried from live" [ -f "$BASE/releases/hhh8888/secrets.ini" ]
check "carry: override applied" equals "$(cat "$BASE/releases/hhh8888/includes/site.txt" 2> /dev/null)" "override"
check "carry: the configuration is still a link" [ -L "$BASE/releases/hhh8888/config.school.test.ini" ]

# --- 12. OPcache reset failing after the switch is a warning; drift is reported in the log ---
make_release iii9999
echo "# changed" >> "$WORK/installed-reset_opcache.sh"
FAKE_OPCACHE_FAILS=1 FAKE_SUDO_RULES="    ($(id -un)) NOPASSWD: $WORK/installed-reset_opcache.sh" deploy
check "opcache: exits 0" equals "$RC" 0
check "opcache: warns" contains "$WORK/out" "Warning: OPcache reset failed, continuing..."
check "opcache: the queue still restarts" contains "$WORK/fake.log" "php iii9999 queue:restart --all-tenants"
check "opcache: the clean-up still runs" contains "$WORK/out" "Cleaning up old releases..."
check "drift: the changed copy is named" contains "$WORK/out" "installed-reset_opcache.sh differs from"
check "drift: the sudoers rule is found" lacks "$WORK/out" "no sudoers rule"
make_release jjj0000
cp "$ROOT/tools/reset_opcache.sh" "$WORK/installed-reset_opcache.sh"
FAKE_SUDO_RULES="    (someone-else) NOPASSWD: $WORK/installed-reset_opcache.sh" deploy
check "drift: a rule for another user is named" contains "$WORK/out" "no sudoers rule lets this user run"
check "drift: an unchanged copy is not named" lacks "$WORK/out" "differs from"
check "drift: never fails the run" equals "$RC" 0

# --- 13. adam-deploy ---
cli status
check "status: exits 0" equals "$RC" 0
check "status: names the live release" contains "$WORK/out" "Live release:     jjj0000"
check "status: names the latest on GitHub" contains "$WORK/out" "Latest on GitHub: jjj0000"
check "status: the last run" contains "$WORK/out" "deployed jjj0000"
check "status: deployments running" contains "$WORK/out" "Deployments:      running"

cli lock
check "lock without a reason: refused" [ "$RC" -ne 0 ]
cli lock testing a fix
check "lock: exits 0" equals "$RC" 0
check "lock: records the reason" contains "$BASE/deploy.lock" "reason=testing a fix"
check "lock: records who" contains "$BASE/deploy.lock" "user=$(id -un)"
cli status
check "status: says locked, and why" contains "$WORK/out" "LOCKED reason=testing a fix"
make_release kkk1111
deploy
check "lock: deploy.sh honours it" equals "$(live_release)" "jjj0000"
cli unlock
check "unlock: says whose lock it was" contains "$WORK/out" "user=$(id -un)"
check "unlock: removes it" [ ! -e "$BASE/deploy.lock" ]

cli deploy
check "deploy: runs deploy.sh" equals "$(live_release)" "kkk1111"

cli rollback jjj0000
check "rollback without --yes and no answer: changes nothing" equals "$(live_release)" "kkk1111"
cli rollback nosuch --yes
check "rollback to a release not kept: refused" [ "$RC" -ne 0 ]
cli rollback kkk1111 --yes
check "rollback to the live release: refused" contains "$WORK/out" "already live"
cli rollback --yes
check "rollback: exits 0" equals "$RC" 0
check "rollback: live is the previous release" equals "$(live_release)" "jjj0000"
check "rollback: current.txt follows" equals "$(cat "$BASE/current.txt")" "jjj0000"
check "rollback: caches cleared on it" contains "$WORK/fake.log" "php jjj0000 cache:clear --all-tenants"
check "rollback: queue restarted" contains "$WORK/fake.log" "php jjj0000 queue:restart --all-tenants"
check "rollback: warns about migrations" contains "$WORK/out" "Migrations the newer release applied stay applied"
check "rollback: locks deployments" contains "$BASE/deploy.lock" "reason=rolled back from kkk1111"
deploy
check "rollback: the next run does not deploy kkk1111 again" equals "$(live_release)" "jjj0000"
cli unlock

rm "$BASE/live/config.school.test.ini"
cli sync-configs
check "sync-configs: exits 0" equals "$RC" 0
check "sync-configs: repairs the link in live" [ -L "$BASE/live/config.school.test.ini" ]

cli branch
check "branch: shows main by default" equals "$(cat "$WORK/out")" "main"
cli branch canary
check "branch: sets it" contains "$CLONE/deploy.conf" 'DEPLOY_BRANCH="canary"'
cli branch canary
check "branch: set twice, written once" equals "$(grep -c '^DEPLOY_BRANCH=' "$CLONE/deploy.conf")" 1
cli branch "bad..name"
check "branch: refuses a bad name" [ "$RC" -ne 0 ]
cli branch
check "branch: shows it" equals "$(cat "$WORK/out")" "canary"

cli rollback kkk1111
check "rollback unanswered: says nothing changed" contains "$WORK/out" "Nothing changed."

cli school:restore school.test /nonexistent.sql
check "school:restore: hands over to restore-school-backup.sh" [ "$RC" -ne 0 ]

cli frobnicate
check "an unknown command: exits 1" equals "$RC" 1
cli help
check "help lists school:restore" contains "$WORK/out" "school:restore"

# --- 14. Several checks a run ---
make_release lll2222
# The release appears while the run is waiting between checks.
point_latest_at "$(live_release)"
( sleep 1; point_latest_at lll2222 ) &
CHECKS=3 INTERVAL=2 deploy
wait
check "checks: a release that appears mid-run is deployed" equals "$(live_release)" "lll2222"
check "checks: stops once deployed" equals "$(grep -c 'releases/latest' "$WORK/fake.log")" 2
START=$(date +%s)
CHECKS=3 INTERVAL=1 deploy
check "checks: nothing new, all three asked" equals "$(grep -c 'releases/latest' "$WORK/fake.log")" 3
check "checks: a minute apart (here a second)" [ $(($(date +%s) - START)) -ge 2 ]
check "checks: quiet" equals "$(cat "$WORK/out")" ""

# --- 15. GitHub not answering is tried again, and fails the run only after half an hour ---
BEFORE=$(reports)
CHECKS=3 FAKE_API_STATUS=502 deploy
check "GitHub down: exits 0" equals "$RC" 0
check "GitHub down: the run's other checks still ask" equals "$(grep -c 'releases/latest' "$WORK/fake.log")" 3
check "GitHub down: one line a check in the log" equals "$(grep -c 'HTTP 502' "$WORK/out")|$(wc -l < "$WORK/out")" "3|3"
check "GitHub down: not reported" equals "$(reports)" "$BEFORE"
check "GitHub down: not a failed run" equals "$(status result)" "current"
check "GitHub down: live unchanged" equals "$(live_release)" "lll2222"
check "GitHub down: its start is recorded" [ -n "$(status github_down_since)" ]

deploy
check "GitHub back: the outage is cleared" equals "$(status github_down_since)" ""

# 000: curl could not connect at all.
FAKE_API_STATUS=000 deploy
check "unreachable: exits 0" equals "$RC" 0
check "unreachable: not reported" equals "$(reports)" "$BEFORE"

FAKE_API_STATUS=502 DEPLOY_NOW=1 deploy
check "DEPLOY_NOW, GitHub down: fails at once" [ "$RC" -ne 0 ]
BEFORE=$(reports)

sed -i -e 's/^github_down_since=.*/github_down_since=1/' -e '/^reported_/d' "$BASE/deploy-status"
CHECKS=3 FAKE_API_STATUS=502 deploy
check "long outage: exits non-zero" [ "$RC" -ne 0 ]
check "long outage: names the status" contains "$WORK/out" "HTTP 502"
check "long outage: reported" equals "$(reports)" $((BEFORE + 1))
check "long outage: live unchanged" equals "$(live_release)" "lll2222"
deploy

# An answer that will not change by itself (a bad token) fails at once.
FAKE_API_STATUS=401 deploy
check "API refusal: exits non-zero" [ "$RC" -ne 0 ]
check "API refusal: names the status" contains "$WORK/out" "HTTP 401"
check "API refusal: live unchanged" equals "$(live_release)" "lll2222"

# --- 16. A release with a build installs it, without composer ---
make_build bbb7777
deploy
check "build: exits 0" equals "$RC" 0
check "build: live is the release" equals "$(live_release)" "bbb7777"
check "build: the build was installed, not GitHub's tarball" equals "$(cat "$BASE/releases/bbb7777/VERSION")" "bbb7777 build"
check "build: GitHub's tarball not downloaded" lacks "$WORK/fake.log" "tarball/bbb7777"
check "build: composer skipped" lacks "$WORK/fake.log" "composer"
check "build: says so" contains "$WORK/out" "composer install skipped"
check "build: the release knows its version" equals "$(cat "$BASE/releases/bbb7777/includes/current.txt")" "bbb7777"
check "build: migrations ran" contains "$WORK/fake.log" "php tmp-bbb7777-"

# --- 17. A build that does not match its checksum is refused ---
make_build ccc8888
echo "0000000000000000000000000000000000000000000000000000000000000000  adam-ccc8888.tar.gz" > "$WORK/assets/adam-ccc8888.tar.gz.sha256"
point_latest_at ccc8888 adam-ccc8888.tar.gz adam-ccc8888.tar.gz.sha256
deploy
check "bad checksum: exits non-zero" [ "$RC" -ne 0 ]
check "bad checksum: says so" contains "$WORK/out" "does not match"
check "bad checksum: no fallback to GitHub's tarball" lacks "$WORK/fake.log" "tarball/ccc8888"
check "bad checksum: live unchanged" equals "$(live_release)" "bbb7777"
check "bad checksum: no release folder" [ ! -e "$BASE/releases/ccc8888" ]

# --- 18. A build without its checksum is refused ---
point_latest_at ccc8888 adam-ccc8888.tar.gz
DEPLOY_NOW=1 deploy
check "no checksum: exits non-zero" [ "$RC" -ne 0 ]
check "no checksum: says so" contains "$WORK/out" "no adam-ccc8888.tar.gz.sha256"
check "no checksum: live unchanged" equals "$(live_release)" "bbb7777"

# --- 19. A build without vendor/ is refused ---
rm -rf "$WORK/build/adam-ccc8888/vendor"
tar -czf "$WORK/assets/adam-ccc8888.tar.gz" -C "$WORK/build" "adam-ccc8888"
(cd "$WORK/assets" && sha256sum "adam-ccc8888.tar.gz" > "adam-ccc8888.tar.gz.sha256")
point_latest_at ccc8888 adam-ccc8888.tar.gz adam-ccc8888.tar.gz.sha256
DEPLOY_NOW=1 deploy
check "no vendor: exits non-zero" [ "$RC" -ne 0 ]
check "no vendor: says so" contains "$WORK/out" "no vendor/autoload.php"
check "no vendor: live unchanged" equals "$(live_release)" "bbb7777"
check "no vendor: temporary folder removed" [ -z "$(find "$BASE/releases" -maxdepth 1 -name 'tmp-*')" ]

# --- 20. REQUIRE_BUILD=1 refuses a release without one ---
make_release ddd9999
sed -i 's/^REQUIRE_BUILD=0$/REQUIRE_BUILD=1/' "$CLONE/deploy.sh"
DEPLOY_NOW=1 deploy
sed -i 's/^REQUIRE_BUILD=1$/REQUIRE_BUILD=0/' "$CLONE/deploy.sh"
check "build required: exits non-zero" [ "$RC" -ne 0 ]
check "build required: says so" contains "$WORK/out" "has no adam-ddd9999.tar.gz build"
check "build required: live unchanged" equals "$(live_release)" "bbb7777"
DEPLOY_NOW=1 deploy
check "build not required: GitHub's tarball installed" equals "$(live_release)" "ddd9999"
check "build not required: composer ran" contains "$WORK/fake.log" "composer install"

# --- 21. A CalVer release (YY.MM.n) after hash-named ones: the tag is only a name ---
make_build 26.12.1
deploy
check "calver: exits 0" equals "$RC" 0
check "calver: live is the release" equals "$(live_release)" "26.12.1"
check "calver: current.txt names it" equals "$(cat "$BASE/current.txt")" "26.12.1"
check "calver: the release knows its version" equals "$(cat "$BASE/releases/26.12.1/includes/current.txt")" "26.12.1"
check "calver: the build was installed" equals "$(cat "$BASE/releases/26.12.1/VERSION")" "26.12.1 build"
deploy
check "calver: unchanged the second time" lacks "$WORK/fake.log" "adam-26.12.1.tar.gz"
make_build 26.12.2
deploy
check "calver: the next number deploys" equals "$(live_release)" "26.12.2"
cli rollback 26.12.1 --yes
check "calver: rollback by number" equals "$(live_release)" "26.12.1"
cli unlock

# --- 22. An old release holding files the deploy user cannot delete (a root-owned ACME challenge) ---
# A folder without write permission stands in for another user's: rm fails on both alike.
OLD=$(find "$BASE/releases" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %f\n' | sort -n | head -n 1 | cut -d' ' -f2)
touch -r "$BASE/releases/$OLD" "$WORK/old-mtime"
mkdir -p "$BASE/releases/$OLD/public/.well-known/acme-challenge"
touch "$BASE/releases/$OLD/public/.well-known/acme-challenge/token"
chmod 555 "$BASE/releases/$OLD/public/.well-known/acme-challenge"
# Adding public/ made the folder the newest; pruning goes by age.
touch -r "$WORK/old-mtime" "$BASE/releases/$OLD"
BEFORE=$(reports)
make_release mmm3333
deploy
check "undeletable: exits 0, the release is live" equals "$RC|$(live_release)" "0|mmm3333"
check "undeletable: not reported as a failed deployment" equals "$(reports)" "$BEFORE"
check "undeletable: the live link is still validated" contains "$WORK/out" "Live symlink is valid"
check "undeletable: warns, naming what is left" contains "$WORK/out" "Warning: could not delete all of $BASE/releases/tmp-pruned-$OLD-"
check "undeletable: no longer a release" [ ! -e "$BASE/releases/$OLD" ]
make_release nnn4444
deploy
check "undeletable: the remains take no kept release's place" \
    equals "$(find "$BASE/releases" -mindepth 1 -maxdepth 1 -type d ! -name 'tmp-*' | wc -l)" 4
check "undeletable: tried again, and warned about again" contains "$WORK/out" "Warning: could not delete all of"
chmod -R u+w "$BASE/releases"
# What pruning left before it renamed first: the release's own name, newest, without its code.
mkdir -p "$BASE/releases/0ld0000/public/.well-known"
cli rollback --yes
check "undeletable: rollback skips a release without its code" equals "$RC|$(live_release)" "0|mmm3333"
cli unlock
rm -r "$BASE/releases/0ld0000"
make_release ooo5555
deploy
check "undeletable: the remains go once they can be deleted" [ -z "$(find "$BASE/releases" -maxdepth 1 -name 'tmp-pruned-*')" ]

# --- REQUIRE_SECRETS=1, as shipped ---
sed -i 's/^REQUIRE_SECRETS=0$/REQUIRE_SECRETS=1/' "$CLONE/deploy.sh"
echo "google_client_secret = x" > "$(readlink -f "$BASE/live")/secrets.ini"
make_release ppp6666
deploy
check "secrets required: a release without the asset deploys when the live file is carried" \
    equals "$RC|$(live_release)" "0|ppp6666"
check "secrets required: the carried file is in the new release" [ -f "$BASE/releases/ppp6666/secrets.ini" ]
rm -f "$BASE/releases/ppp6666/secrets.ini"
make_release qqq7777
deploy
check "secrets required: refused when there is neither an asset nor a carried file" [ "$RC" -ne 0 ]
check "secrets required: says so" contains "$WORK/out" "no secrets.ini asset and no secrets.ini is carried over"
check "secrets required: live unchanged" equals "$(live_release)" "ppp6666"

echo
if [ "$FAILS" -gt 0 ]; then
    echo "$FAILS test(s) failed."
    exit 1
fi
echo "All tests passed."
