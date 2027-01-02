#!/bin/bash
# The steps of a deployment, for deploy.sh. Defines functions only; source it, do not run it. It
# changes no shell options.
#
# The functions share state through globals, set by set_release_paths and fetch_latest_release, and
# expect errexit and pipefail on (deploy.sh sets them): a failing command ends the deployment.
# Messages keep the wording deploy.sh has always written, so deployment.log reads as before.

# set_release_paths: the paths below APP_BASE_DIR (from load_config).
set_release_paths ()
{
    RELEASES_DIR="$APP_BASE_DIR/releases"
    OVERRIDE_DIR="$APP_BASE_DIR/override"
    # School configuration files (config.ini, config.<host>.ini) live here, outside every release,
    # and are linked into each release by sync_configs.
    CONFIGS_DIR="$APP_BASE_DIR/configs"
    LIVE_LINK="$APP_BASE_DIR/live"
    CURRENT_VERSION_FILE="$APP_BASE_DIR/current.txt"
    # Created by an admin to pause all deployments.
    MANUAL_LOCK_FILE="$APP_BASE_DIR/deploy.lock"
    # Held with flock while a deployment runs; provision/new-school.sh and the move scripts take it too.
    AUTO_LOCK_FILE="$APP_BASE_DIR/deploy.mutex"
    # The GitHub API; the tests point it at a stub.
    GITHUB_API_URL="${GITHUB_API_URL:-https://api.github.com}"
}

# run_step <name> <command...>: records the step's name (for a failure report), then runs it.
run_step ()
{
    echo "$1" > "$RUN_DIR/step"
    shift
    "$@"
}

# is_manually_locked: exit 0 while deploy.lock exists.
is_manually_locked ()
{
    [ -f "$MANUAL_LOCK_FILE" ]
}

# How often a run asks GitHub. Cron starts deploy.sh every five minutes, so five checks a minute
# apart reach a new release within about a minute without changing the crontab line. The mutex is
# held for each check, never while waiting, so new-school.sh and the move scripts are not kept
# waiting for a whole run.
DEPLOY_CHECKS_PER_RUN="${DEPLOY_CHECKS_PER_RUN:-5}"
DEPLOY_CHECK_INTERVAL="${DEPLOY_CHECK_INTERVAL:-60}"

# How long GitHub may go unanswered before a check that cannot reach it counts as a failure.
GITHUB_GRACE_SECONDS=1800

# run_checks: checks up to DEPLOY_CHECKS_PER_RUN times, and exits with the outcome: 0 when deployed,
# current, backing off, GitHub briefly down or manually locked; 99 when another run holds the mutex;
# otherwise the failing step's exit code. It stops once it has deployed or failed.
run_checks ()
{
    local start check rc next
    start=$(date +%s)
    for ((check = 1; check <= DEPLOY_CHECKS_PER_RUN; check++)); do
        if is_manually_locked; then
            # Said once a run, not once a check.
            [ "$check" -gt 1 ] || echo "Deployment is MANUALLY locked (found $MANUAL_LOCK_FILE). Aborting."
            exit 0
        fi

        # A plain call with errexit off, not `run_check || rc=$?`: under ||, Bash would ignore
        # errexit even in the subshell that runs the steps.
        set +e
        run_check
        rc=$?
        set -e
        if [ "$rc" -ne 0 ] || [ "$CHECK_RESULT" = "deployed" ]; then
            exit "$rc"
        fi

        next=$((start + check * DEPLOY_CHECK_INTERVAL))
        # The next cron run takes over from here.
        [ "$check" -lt "$DEPLOY_CHECKS_PER_RUN" ] || break
        [ "$next" -gt "$(date +%s)" ] || continue
        sleep $((next - $(date +%s)))
    done
    exit 0
}

# run_check: one check (and deployment, when there is something to deploy) in a subshell holding
# deploy.mutex. Records the outcome in deploy-status, reports a failure to BugSnag, and returns 0,
# 99 when another run holds the mutex, or the failing step's exit code. CHECK_RESULT is deployed,
# current, backing-off or github-down after a success.
#
# A check that finds nothing to do writes nothing to the log: at one a minute, "already up to date"
# would be 1,440 lines a day. Its time goes into deploy-status instead. Output is written as it
# happens on a terminal (adam-deploy deploy), and otherwise held until the check ends.
run_check ()
{
    local rc tee_pid live=0
    [ ! -t 1 ] || live=1
    [ "${DEPLOY_VERBOSE:-0}" != "1" ] || live=1
    CHECK_RESULT=""
    # This check's output, current step and target release, for the failure report. Each check has
    # its own folder, since a run that finds the mutex held must not touch the running one's.
    RUN_DIR=$(mktemp -d "$APP_BASE_DIR/.deploy-run.XXXXXX")
    : > "$RUN_DIR/output"

    # Not `( ... ) || rc=$?`: Bash ignores errexit inside the left side of ||, so a failing step
    # would not stop the deployment. errexit is off only while the subshell's status is taken.
    set +e
    if [ "$live" -eq 1 ]; then
        (
            set -e
            check_under_mutex
        ) 200> "$AUTO_LOCK_FILE" > >(tee -a "$RUN_DIR/output") 2>&1
        rc=$?
        tee_pid=$!
        wait "$tee_pid" 2> /dev/null
    else
        (
            set -e
            check_under_mutex
        ) 200> "$AUTO_LOCK_FILE" >> "$RUN_DIR/output" 2>&1
        rc=$?
    fi
    set -e

    if [ "$rc" -eq 99 ]; then
        rm -rf "$RUN_DIR"
        echo "Deployment is already in progress (another instance holds lock on $AUTO_LOCK_FILE). Aborting." >&2
        return 99
    fi

    if [ "$rc" -eq 0 ]; then
        CHECK_RESULT=$(cat "$RUN_DIR/result" 2> /dev/null || echo deployed)
        if [ "$CHECK_RESULT" = "deployed" ]; then
            [ "$live" -eq 1 ] || cat "$RUN_DIR/output"
            echo "Deployment finished and automatic lock released."
            status_set last_run "$(date +%s)" last_check "$(date +%s)" result deployed \
                release "$(cat "$RUN_DIR/target" 2> /dev/null || true)" step "" exit_code "" \
                failed_release "" failures "" failed_at "" || echo "Warning: could not write $(status_file)."
        elif [ "$CHECK_RESULT" = "current" ]; then
            # Nothing happened, so nothing is written to the log.
            status_set last_check "$(date +%s)" result current release "$(cat "$RUN_DIR/target" 2> /dev/null || true)" \
                step "" exit_code "" || true
        elif [ "$CHECK_RESULT" = "github-down" ]; then
            # One line, without the banner. The last result stays, and so does last_check.
            [ "$live" -eq 1 ] || tail -n 1 "$RUN_DIR/output"
        else
            # Backing off: the failure stays the last result.
            status_set last_check "$(date +%s)" || true
        fi
        rm -rf "$RUN_DIR"
        return 0
    fi

    [ "$live" -eq 1 ] || cat "$RUN_DIR/output"
    echo "Deployment FAILED with exit code $rc. Automatic lock released." >&2
    record_failure "$rc"
    rm -rf "$RUN_DIR"
    return "$rc"
}

# check_under_mutex: the body of a check, in run_check's subshell.
check_under_mutex ()
{
    flock -n -E 99 200
    echo "Automatic lock acquired on $AUTO_LOCK_FILE. Proceeding with deployment."
    # Folders left by a run that was killed; with the mutex held, none is in use.
    find "$APP_BASE_DIR" -maxdepth 1 -name '.deploy-run.*' ! -path "$RUN_DIR" -exec rm -rf {} +
    deploy_latest_release
}

# record_failure <exit-code>: writes the failure to deploy-status (with the count the back-off
# uses) and reports it.
record_failure ()
{
    local rc="$1" step target failures=1 before
    step=$(cat "$RUN_DIR/step" 2> /dev/null || echo "start")
    target=$(cat "$RUN_DIR/target" 2> /dev/null || true)
    if [ -n "$target" ] && [ "$(status_get failed_release)" = "$target" ]; then
        before=$(status_get failures)
        [[ "$before" =~ ^[0-9]+$ ]] || before=0
        failures=$((before + 1))
    fi
    status_set last_run "$(date +%s)" last_check "$(date +%s)" result failed release "$target" step "$step" \
        exit_code "$rc" failed_release "$target" failures "$failures" failed_at "$(date +%s)" \
        || echo "Warning: could not write $(status_file)."
    report_failure DeploymentFailed "$step" "Deployment failed in step '$step' (exit code $rc)" \
        "$target" "$RUN_DIR/output"
}

# backoff_minutes <failures>: how long to wait before trying a failed release again.
backoff_minutes ()
{
    case "$1" in
        1) echo 5 ;;
        2) echo 10 ;;
        3) echo 20 ;;
        *) echo 60 ;;
    esac
}

# backing_off <release>: exit 0 while a release that failed is waiting to be tried again. A new
# release, or DEPLOY_NOW=1 (adam-deploy deploy), tries at once.
backing_off ()
{
    local failures at
    [ "${DEPLOY_NOW:-0}" != "1" ] || return 1
    [ "$(status_get failed_release)" = "$1" ] || return 1
    failures=$(status_get failures)
    at=$(status_get failed_at)
    [[ "$failures" =~ ^[0-9]+$ ]] && [[ "$at" =~ ^[0-9]+$ ]] || return 1
    [ $(($(date +%s) - at)) -lt $(($(backoff_minutes "$failures") * 60)) ]
}

# deploy_latest_release: the whole deployment, run under the mutex.
deploy_latest_release ()
{
    echo "======================================================================"
    echo "Deployment started at: $(date)"
    echo "======================================================================"

    run_step "read the GitHub token" read_github_token
    mkdir -p "$RELEASES_DIR"
    run_step "fetch the latest release" fetch_latest_release
    echo "$LATEST_HASH" > "$RUN_DIR/target"

    local current_hash=""
    [ -f "$CURRENT_VERSION_FILE" ] && current_hash=$(cat "$CURRENT_VERSION_FILE")
    if [ "$LATEST_HASH" == "$current_hash" ]; then
        echo "Application is already up to date (Version: $current_hash)."
        echo current > "$RUN_DIR/result"
        exit 0
    fi
    if backing_off "$LATEST_HASH"; then
        echo "Release $LATEST_HASH failed $(status_get failures) time(s); waiting before trying it again."
        echo backing-off > "$RUN_DIR/result"
        exit 0
    fi
    echo "Target version detected: '$LATEST_HASH'. Current live version is '$current_hash'."

    NEW_RELEASE_PATH="$RELEASES_DIR/$LATEST_HASH"
    RESOLVED_LIVE_PATH=""
    if [ -L "$LIVE_LINK" ] && [ -d "$(readlink -f "$LIVE_LINK")" ]; then
        RESOLVED_LIVE_PATH="$(readlink -f "$LIVE_LINK")"
    fi

    if [ -d "$NEW_RELEASE_PATH" ]; then
        echo "Release directory for $LATEST_HASH already exists. Re-using."
    else
        build_release
    fi

    run_step "activate the release" activate_release
    run_step "prune old releases" prune_releases
    run_step "validate the live link" validate_live_link
    echo "Deployment of version $LATEST_HASH successful!"
}

# read_github_token: GH_TOKEN from TOKEN_PATH.
read_github_token ()
{
    if [ ! -f "$TOKEN_PATH" ]; then
        echo "Authentication Error: GitHub token file not found at $TOKEN_PATH"
        exit 1
    fi
    GH_TOKEN=$(cat "$TOKEN_PATH")
    if [ -z "$GH_TOKEN" ]; then
        echo "Error: Token file is empty at $TOKEN_PATH" >&2
        exit 1
    fi
}

# github_briefly_down <http-code>: exit 0 when the code is one GitHub recovers from by itself (000:
# no connection, 429, 5xx) and it has gone on for less than GITHUB_GRACE_SECONDS. Records when the
# outage began; fetch_latest_release clears that at the next 200 or 304. With DEPLOY_NOW=1 somebody is
# waiting for the outcome, so it is a failure at once.
github_briefly_down ()
{
    local since
    case "$1" in
        000 | 429 | 5??) ;;
        *) return 1 ;;
    esac
    [ "${DEPLOY_NOW:-0}" != "1" ] || return 1
    since=$(status_get github_down_since)
    if [[ ! "$since" =~ ^[0-9]+$ ]]; then
        since=$(date +%s)
        status_set github_down_since "$since"
    fi
    [ $(($(date +%s) - since)) -lt "$GITHUB_GRACE_SECONDS" ]
}

# fetch_latest_release: LATEST_RELEASE_INFO (the API's JSON), TARBALL_URL and LATEST_HASH (the
# release's tag: a CalVer number such as 26.12.1, or the commit's short hash that older releases
# carry). The tag is only compared for equality and used as a folder name. Whatever
# /releases/latest names is installed, even an older release: deleting a release on GitHub is how
# the fleet is rolled back.
#
# The last answer and its ETag are kept in release-cache/, and each request sends If-None-Match. A
# 304 (which GitHub does not count against the rate limit) means the answer is unchanged, so the
# kept copy is used and the hash check runs exactly as after a 200: if the last attempt at this
# release failed, that is what tries it again. A 200 does not mean a new release either (the
# answer holds download counts), which is why the hash check stays.
fetch_latest_release ()
{
    local api_url="$GITHUB_API_URL/repos/${GITHUB_REPO}/releases/latest"
    local cache="$APP_BASE_DIR/release-cache" code etag
    local -a conditional=()

    mkdir -p "$cache"
    if [ -s "$cache/etag" ] && [ -s "$cache/latest.json" ]; then
        conditional=(-H "If-None-Match: $(cat "$cache/etag")")
    fi

    echo "Fetching latest release info from GitHub..."
    code=$(curl -s -L -D "$RUN_DIR/headers" -o "$RUN_DIR/latest.json" -w '%{http_code}' \
        -H "Accept: application/vnd.github+json" \
        -H "Authorization: Bearer $GH_TOKEN" \
        "${conditional[@]}" \
        "$api_url") || code="000"

    case "$code" in
        304)
            LATEST_RELEASE_INFO=$(cat "$cache/latest.json")
            ;;
        200)
            LATEST_RELEASE_INFO=$(cat "$RUN_DIR/latest.json")
            cp "$RUN_DIR/latest.json" "$cache/latest.json.tmp" && mv -f "$cache/latest.json.tmp" "$cache/latest.json"
            etag=$(awk 'tolower($1) == "etag:" { sub(/\r$/, ""); $1 = ""; sub(/^ /, ""); value = $0 } END { print value }' "$RUN_DIR/headers")
            if [ -n "$etag" ]; then
                printf '%s\n' "$etag" > "$cache/etag"
            else
                rm -f "$cache/etag"
            fi
            ;;
        *)
            if github_briefly_down "$code"; then
                echo "$(date): GitHub answered the release check with HTTP $code; the next check tries again."
                echo github-down > "$RUN_DIR/result"
                exit 0
            fi
            echo "Error: GitHub answered the release check with HTTP $code. Aborting."
            echo "Dumping API response for debugging:" >&2
            cat "$RUN_DIR/latest.json" >&2 2> /dev/null || true
            exit 1
            ;;
    esac
    [ -z "$(status_get github_down_since)" ] || status_set github_down_since "" || true

    TARBALL_URL=$(echo "$LATEST_RELEASE_INFO" | jq -r '.tarball_url')
    if [ -z "$TARBALL_URL" ] || [ "$TARBALL_URL" == "null" ]; then
        echo "Error: Could not find 'tarball_url' using jq. Aborting."
        echo "Dumping API response for debugging:" >&2
        echo "$LATEST_RELEASE_INFO" >&2
        exit 1
    fi
    LATEST_HASH=$(basename "$TARBALL_URL")
}

# build_release: builds NEW_RELEASE_PATH in a temporary folder and moves it into place. On any
# failure the temporary folder and archive are removed and live is untouched.
build_release ()
{
    TMP_RELEASE_PATH="$RELEASES_DIR/tmp-$LATEST_HASH-$(date +%s)"
    TMP_ARCHIVE=""
    mkdir -p "$TMP_RELEASE_PATH"
    trap 'echo "Deployment failed. Cleaning up..."; rm -rf "$TMP_RELEASE_PATH"; [ -z "$TMP_ARCHIVE" ] || rm -f "$TMP_ARCHIVE"; exit 1' EXIT SIGHUP SIGINT SIGTERM

    echo "New release detected. Building in temporary directory: $TMP_RELEASE_PATH"
    echo "download the release" > "$RUN_DIR/step"

    TMP_ARCHIVE=$(mktemp /tmp/release.XXXXXX.tar.gz)
    local built=0
    if fetch_release_build "$TMP_ARCHIVE"; then
        built=1
    elif [ "$REQUIRE_BUILD" = "1" ]; then
        echo "Error: this release has no adam-$LATEST_HASH.tar.gz build. Aborting."
        exit 1
    else
        echo "Downloading release archive from $TARBALL_URL"
        curl -s -L --fail -o "$TMP_ARCHIVE" \
            -H "Authorization: Bearer $GH_TOKEN" \
            "$TARBALL_URL"
    fi

    # -m sets the files' times to now, so the new release is the newest for ls -t when pruning.
    tar -xzmf "$TMP_ARCHIVE" -C "$TMP_RELEASE_PATH" --strip-components=1
    rm "$TMP_ARCHIVE"

    if [ -z "$(ls -A "$TMP_RELEASE_PATH")" ]; then
        echo "Error: The release directory is empty after extraction. Aborting."
        exit 1
    fi

    echo "$LATEST_HASH" > "$TMP_RELEASE_PATH/includes/current.txt"

    echo "fetch the shared secrets" > "$RUN_DIR/step"

    carry_release_ini "$RESOLVED_LIVE_PATH" "$TMP_RELEASE_PATH"

    echo "Fetching shared secrets..."
    echo "$LATEST_RELEASE_INFO" | GH_TOKEN="$GH_TOKEN" REQUIRE_SECRETS="$REQUIRE_SECRETS" fetch_release_secrets "$TMP_RELEASE_PATH"

    if [ "$built" = "1" ]; then
        if [ ! -f "$TMP_RELEASE_PATH/vendor/autoload.php" ]; then
            echo "Error: the build of $LATEST_HASH has no vendor/autoload.php. Aborting."
            exit 1
        fi
        echo "The build carries vendor/: composer install skipped."
    else
        echo "composer install" > "$RUN_DIR/step"
        echo "Running composer install..."
        if (cd "$TMP_RELEASE_PATH" && composer install --no-dev --optimize-autoloader --no-progress); then
            echo "Composer install successful."
        else
            echo "Composer install failed. Aborting."
            exit 1
        fi
    fi

    run_step "apply overrides" apply_overrides "$TMP_RELEASE_PATH"
    echo "link school configurations" > "$RUN_DIR/step"

    # After the overrides, so an override cannot replace a link, and before the migrations, which
    # need every school's configuration.
    echo "Linking school configuration files from $CONFIGS_DIR..."
    CONFIGS_GROUP="$FPM_GROUP" sync_configs "$CONFIGS_DIR" "$TMP_RELEASE_PATH" "$RESOLVED_LIVE_PATH"

    echo "Running database migrations for all tenants..."
    # Against the temporary folder, so a failure leaves the live site untouched.
    if php "$TMP_RELEASE_PATH/adam" schema:migrate --all-tenants; then
        echo "Migrations completed successfully."
    else
        echo "Error: Database migrations failed! Continuing. This should be reported by ADAM."
    fi

    echo "move the release into place" > "$RUN_DIR/step"
    echo "Build successful. Moving to final destination."
    touch "$TMP_RELEASE_PATH"
    mv "$TMP_RELEASE_PATH" "$NEW_RELEASE_PATH"
    trap - EXIT SIGHUP SIGINT SIGTERM
}

# release_asset_url <name>: the API URL of the latest release's asset called <name>, or nothing.
release_asset_url ()
{
    echo "$LATEST_RELEASE_INFO" | jq -r --arg name "$1" '[.assets[]? | select(.name == $name) | .url][0] // empty'
}

# download_asset <url> <file>: downloads a release asset through the asset API, as fetch_release_secrets does.
download_asset ()
{
    curl -sS -L --fail --connect-timeout 20 --max-time 600 \
        -H "Accept: application/octet-stream" -H "Authorization: Bearer $GH_TOKEN" \
        -o "$2" "$1"
}

# fetch_release_build <file>: downloads the release's build, adam-<tag>.tar.gz (made by ADAM's
# create-release.yml, with vendor/ installed), into <file>, and checks it against the
# adam-<tag>.tar.gz.sha256 asset. Returns 1 when the release has no build, so the caller can fall
# back to GitHub's tarball and composer install; exits when a build is there but cannot be
# downloaded or does not match its checksum, so a damaged build is never installed instead.
fetch_release_build ()
{
    local archive="$1" name="adam-$LATEST_HASH.tar.gz" url sum_url expected actual
    url=$(release_asset_url "$name")
    [ -n "$url" ] || return 1
    sum_url=$(release_asset_url "$name.sha256")
    if [ -z "$sum_url" ]; then
        echo "Error: the release has $name but no $name.sha256. Aborting."
        exit 1
    fi

    echo "Downloading the build $name"
    if ! download_asset "$url" "$archive" || ! download_asset "$sum_url" "$RUN_DIR/build.sha256"; then
        echo "Error: could not download $name or its checksum. Aborting."
        exit 1
    fi
    expected=$(awk 'NR == 1 { print tolower($1) }' "$RUN_DIR/build.sha256")
    actual=$(sha256sum "$archive" | awk '{ print $1 }')
    if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]] || [ "$expected" != "$actual" ]; then
        echo "Error: $name does not match $name.sha256. Aborting."
        exit 1
    fi
    echo "Checksum matches."
}

# apply_overrides <release-dir>: copies override/ (site-specific files) over the release.
apply_overrides ()
{
    if [ -d "$OVERRIDE_DIR" ] && [ -n "$(ls -A "$OVERRIDE_DIR")" ]; then
        echo "Override directory found with content. Applying site-specific overrides from $OVERRIDE_DIR..."
        # '/.' copies the contents, hidden files included; -a keeps permissions and links.
        cp -a "$OVERRIDE_DIR/." "$1/"
        echo "Overrides applied successfully."
    else
        echo "No override directory found at $OVERRIDE_DIR (or directory is empty). Skipping override step."
    fi
}

# activate_release: points live at NEW_RELEASE_PATH and makes the server use it.
activate_release ()
{
    # Link again just before the swap. A re-used release may predate the shared folder, and a
    # school added during the build must not be missing from the release that goes live.
    echo "Refreshing school configuration links in $NEW_RELEASE_PATH..."
    CONFIGS_GROUP="$FPM_GROUP" sync_configs "$CONFIGS_DIR" "$NEW_RELEASE_PATH" "$RESOLVED_LIVE_PATH"

    # Closed schools stay closed: the new release is built from a tarball and holds no locks.
    echo "Carrying maintenance locks over from the live release..."
    carry_maintenance_locks "$RESOLVED_LIVE_PATH" "$NEW_RELEASE_PATH"

    echo "Activating release: $LATEST_HASH"
    ln -sfn "$NEW_RELEASE_PATH" "$LIVE_LINK"
    echo "$LATEST_HASH" > "$CURRENT_VERSION_FILE"

    echo "Clearing discovery cache for all tenants..."
    php "$LIVE_LINK/adam" cache:clear --all-tenants || echo "Warning: cache:clear failed, continuing..."

    echo "Resetting PHP OPcache for the web server..."
    # The release is already live, so a failure here (no PHP-FPM socket, say) must not skip the
    # queue restart and the clean-up. PHP-FPM picks up the new files when it next restarts.
    check_drift
    sudo -u "$FPM_USER" /usr/local/bin/reset_opcache.sh || echo "Warning: OPcache reset failed, continuing..."

    echo "Restarting queue workers..."
    php "$LIVE_LINK/adam" queue:restart --all-tenants || echo "Warning: Queue worker restart encountered an error, but continuing deployment..."
}

# prune_releases: keeps the live release and the KEEP_RELEASES newest others. Never fails the run:
# the new release is already live.
#
# An old release can hold files the deploy user may not delete, such as a certificate challenge root
# wrote under public/.well-known. rm then deletes the rest and makes the folder the newest, so under
# its own name it would be what a rollback activates. It is renamed first, and what is left is tried
# again by every later deployment.
prune_releases ()
{
    local dir
    echo "Cleaning up old releases..."
    # Release folders are named by release tag (or tmp-<tag>-<time>), so ls is safe here. grep
    # finds nothing when the live release is the only one, which is not a failure.
    # shellcheck disable=SC2010,SC2012
    ls -1dt "$RELEASES_DIR"/* \
        | { grep -vxF "$NEW_RELEASE_PATH" | grep -vF "$RELEASES_DIR/tmp-pruned-" || true; } \
        | tail -n +$((KEEP_RELEASES + 1)) \
        | while IFS= read -r dir; do
            mv -T "$dir" "$RELEASES_DIR/tmp-pruned-$(basename "$dir")-$(date +%s)" \
                || echo "Warning: could not rename $dir to delete it, so it is kept."
        done

    for dir in "$RELEASES_DIR"/tmp-pruned-*; do
        [ -d "$dir" ] || continue
        rm -rf "$dir" || echo "Warning: could not delete all of $dir, continuing. Delete it as root: sudo rm -rf $dir"
    done
}

# validate_live_link: fails the run, loudly, if live does not lead to a folder.
validate_live_link ()
{
    echo "Validating live symlink..."
    if [ -L "$LIVE_LINK" ] && [ -d "$LIVE_LINK" ]; then
        echo "Live symlink is valid and points to a directory."
    else
        echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" >&2
        echo "CRITICAL ERROR: Live symlink is broken or missing!" >&2
        echo "The symlink at $LIVE_LINK does not point to a valid directory." >&2
        echo "The site is likely DOWN. Manual intervention is required." >&2
        echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" >&2
        exit 1
    fi
}

# kept_releases: prints the names of the kept releases other than the live one, newest first.
# Temporary build folders are not releases, nor is a folder without ADAM's code (what pruning left of a
# release it could not delete, before it renamed them first).
kept_releases ()
{
    local live dir
    live=$(basename "$(readlink -f "$LIVE_LINK" 2> /dev/null)" 2> /dev/null || true)
    # Release folders are named by release tag, so ls is safe here.
    # shellcheck disable=SC2012
    { ls -1t "$RELEASES_DIR" 2> /dev/null || true; } | while IFS= read -r dir; do
        case "$dir" in tmp-*) continue ;; esac
        [ "$dir" != "$live" ] || continue
        [ -f "$RELEASES_DIR/$dir/adam" ] || continue
        echo "$dir"
    done
}

# previous_release: prints the newest of them, or nothing.
previous_release ()
{
    kept_releases | sed -n 1p
}

# rollback_to <release>: activates a kept release, as a deployment would, then locks deployments
# so the next run does not deploy the newer release again. Run under deploy.mutex.
rollback_to ()
{
    local target="$1" from
    from=$(cat "$CURRENT_VERSION_FILE" 2> /dev/null || true)

    LATEST_HASH="$target"
    NEW_RELEASE_PATH="$RELEASES_DIR/$target"
    RESOLVED_LIVE_PATH=""
    if [ -L "$LIVE_LINK" ] && [ -d "$(readlink -f "$LIVE_LINK")" ]; then
        RESOLVED_LIVE_PATH="$(readlink -f "$LIVE_LINK")"
    fi

    # A newer release ran its migrations; the older code now runs against that schema.
    echo "Rolling back from '$from' to '$target'. Migrations the newer release applied stay applied."
    activate_release
    validate_live_link
    printf 'reason=rolled back from %s\nuser=%s\ntime=%s\n' "$from" "${SUDO_USER:-$(id -un)}" "$(date '+%Y-%m-%d %H:%M:%S')" \
        > "$MANUAL_LOCK_FILE"
    echo "Rolled back to $target. Deployments are locked (adam-deploy unlock resumes them)."
}
