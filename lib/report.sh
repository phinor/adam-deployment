#!/bin/bash
# Reports deployment failures to BugSnag, in the same project as ADAM's own errors. Defines
# functions only; source it, do not run it. It changes no shell options. Needs lib/status.sh.
#
# Plain curl, no PHP, so it works when the release being installed is broken. Reporting never
# changes a run's exit code, and a failure to report is one line in the log.

# Where events are sent; the tests point it at a stub.
BUGSNAG_NOTIFY_URL="${BUGSNAG_NOTIFY_URL:-https://notify.bugsnag.com}"

# The same failure (class and step) for the same release is sent again only after this long.
REPORT_REPEAT_SECONDS=86400

# redact_tokens: copies standard input to standard output with anything shaped like a GitHub
# token or a bearer header replaced. The scripts never print the token; this is a second guard.
redact_tokens ()
{
    sed -E \
        -e 's/(gh[pousr]_)[A-Za-z0-9]{20,}/\1[REDACTED]/g' \
        -e 's/github_pat_[A-Za-z0-9_]{20,}/github_pat_[REDACTED]/g' \
        -e 's/([Bb]earer )[^ "]+/\1[REDACTED]/g'
}

# should_report <class> <step> <release>: exit 0 when this failure has not been sent for this
# release in the last REPORT_REPEAT_SECONDS.
should_report ()
{
    local class="$1" step="$2" release="$3" at
    if [ "$(status_get reported_class)" != "$class" ] || [ "$(status_get reported_step)" != "$step" ] \
        || [ "$(status_get reported_release)" != "$release" ]; then
        return 0
    fi
    at=$(status_get reported_at)
    [[ "$at" =~ ^[0-9]+$ ]] || return 0
    [ $(($(date +%s) - at)) -ge "$REPORT_REPEAT_SECONDS" ]
}

# report_failure <class> <step> <message> <target-release> <output-file-or-empty>
#
# Sends one event, unless the same failure was sent recently or BUGSNAG_API_KEY is empty. The
# grouping hash is the class and the step, so one cause on many servers is one BugSnag error. The
# event carries the last 50 lines of the output file.
report_failure ()
{
    local class="$1" step="$2" message="$3" target="$4" output_file="$5" output="" live="" payload

    [ -n "${BUGSNAG_API_KEY:-}" ] || return 0
    should_report "$class" "$step" "$target" || return 0

    if [ -n "$output_file" ] && [ -f "$output_file" ]; then
        output=$(tail -n 50 "$output_file" | redact_tokens)
    fi
    [ -f "$APP_BASE_DIR/current.txt" ] && live=$(cat "$APP_BASE_DIR/current.txt")
    message=$(redact_tokens <<< "$message")

    payload=$(jq -n \
        --arg key "$BUGSNAG_API_KEY" --arg class "$class" --arg step "$step" --arg message "$message" \
        --arg host "$(hostname -f 2> /dev/null || hostname)" --arg target "$target" --arg live "$live" \
        --arg branch "${DEPLOY_BRANCH:-}" --arg output "$output" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{
            apiKey: $key,
            payloadVersion: "5",
            notifier: { name: "adam-deploy", version: "1", url: "https://github.com/phinor/adam-deployment" },
            events: [{
                exceptions: [{ errorClass: $class, message: $message,
                               stacktrace: [{ file: "deploy.sh", method: $step, lineNumber: 0 }] }],
                context: $step,
                groupingHash: ($class + ":" + $step),
                severity: "error",
                unhandled: false,
                app: { releaseStage: "production", type: "deployment" },
                device: { hostname: $host, time: $now },
                metaData: { deployment: { host: $host, target_release: $target, live_release: $live,
                                          branch: $branch, output: $output } }
            }]
        }') || { echo "Warning: could not build the BugSnag report."; return 0; }

    if curl -s -o /dev/null --fail --max-time 10 \
        -H "Content-Type: application/json" \
        -H "Bugsnag-Api-Key: $BUGSNAG_API_KEY" \
        -H "Bugsnag-Payload-Version: 5" \
        -H "Bugsnag-Sent-At: $(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --data-binary @- "$BUGSNAG_NOTIFY_URL" <<< "$payload"; then
        echo "Reported to BugSnag: $class in step '$step'."
        status_set reported_class "$class" reported_step "$step" reported_release "$target" \
            reported_at "$(date +%s)" || true
    else
        echo "Warning: could not report this failure to BugSnag (is notify.bugsnag.com reachable?)."
    fi
    return 0
}
