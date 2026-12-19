#!/bin/bash
# Unit tests for lib/report.sh and lib/status.sh. deploy-test.sh covers reporting end to end.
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
equals () { [ "$1" = "$2" ]; }

# shellcheck source=lib/status.sh
source "$ROOT/lib/status.sh"
# shellcheck source=lib/report.sh
source "$ROOT/lib/report.sh"
APP_BASE_DIR="$WORK"

# --- status ---
check "an absent key is empty" equals "$(status_get result)" ""
status_set result failed step "composer install"
status_set result deployed
check "a key is replaced" equals "$(status_get result)" "deployed"
check "other keys are kept" equals "$(status_get step)" "composer install"
status_set step "two
lines"
check "a value stays on one line" equals "$(status_get step)" "two lines"
check "no temporary file left" [ -z "$(find "$WORK" -name 'deploy-status.tmp.*')" ]

# --- redact_tokens ---
check "a classic token" equals "$(redact_tokens <<< "x ghp_abcdefghijklmnopqrstuvwxyz0123456789 y")" "x ghp_[REDACTED] y"
check "a fine-grained token" equals "$(redact_tokens <<< "github_pat_11ABCDEFG0123456789_abcdefghijklmnop")" "github_pat_[REDACTED]"
check "a bearer header" equals "$(redact_tokens <<< 'Authorization: Bearer abc.def')" "Authorization: Bearer [REDACTED]"
check "ordinary text untouched" equals "$(redact_tokens <<< "composer install failed")" "composer install failed"

# --- should_report ---
check "never reported: report" should_report DeploymentFailed "composer install" abc
status_set reported_class DeploymentFailed reported_step "composer install" reported_release abc reported_at "$(date +%s)"
if should_report DeploymentFailed "composer install" abc; then fail "same failure within a day: not again"; else pass "same failure within a day: not again"; fi
check "another step: report" should_report DeploymentFailed "apply overrides" abc
check "another release: report" should_report DeploymentFailed "composer install" def
check "another class: report" should_report DeploymentStaleClone "composer install" abc
status_set reported_at "$(($(date +%s) - 86400))"
check "a day later: report" should_report DeploymentFailed "composer install" abc

# --- an empty key turns reporting off ---
BUGSNAG_API_KEY="" BUGSNAG_NOTIFY_URL="http://127.0.0.1:9/" report_failure DeploymentFailed x y z "" > "$WORK/out"
check "empty key: sends nothing, says nothing" equals "$(cat "$WORK/out")" ""

echo
if [ "$FAILS" -gt 0 ]; then
    echo "$FAILS test(s) failed."
    exit 1
fi
echo "All tests passed."
