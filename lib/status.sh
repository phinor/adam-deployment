#!/bin/bash
# deploy-status: what the last deployment run did, for `adam-deploy status` and for reporting each
# failure once. Defines functions only; source it, do not run it. It changes no shell options.
#
# The file is $APP_BASE_DIR/deploy-status, one key=value per line. Keys written by deploy.sh:
#   last_run       when the last run ended (seconds since 1970)
#   result         deployed | current | failed
#   release        the release the run was installing
#   step           the step that failed (failed only)
#   exit_code      the run's exit code (failed only)
#   github_down_since
#                  when GitHub stopped answering the release check; empty while it answers
#   reported_class, reported_step, reported_release, reported_at
#                  the failure last sent to BugSnag, so the same one is not sent every run

# status_file: the path of deploy-status.
status_file ()
{
    echo "$APP_BASE_DIR/deploy-status"
}

# status_get <key>: prints the key's value; empty when it is absent.
status_get ()
{
    local file
    file=$(status_file)
    [ -f "$file" ] || return 0
    awk -v key="$1" 'index($0, key "=") == 1 { value = substr($0, length(key) + 2) } END { print value }' "$file"
}

# status_set <key> <value> [<key> <value>...]: sets the keys, keeping the others. Written beside the
# file and renamed, so a reader never sees half of it.
status_set ()
{
    local file tmp key
    file=$(status_file)
    tmp="$file.tmp.$$"
    {
        if [ -f "$file" ]; then
            local -a keys=()
            local i
            for ((i = 1; i <= $#; i += 2)); do keys+=("${!i}"); done
            awk -v drop="$(printf '%s\n' "${keys[@]}")" '
                BEGIN { n = split(drop, list, "\n"); for (i = 1; i <= n; i++) skip[list[i]] = 1 }
                { key = $0; sub(/=.*/, "", key); if (!(key in skip)) print }
            ' "$file"
        fi
        while [ $# -ge 2 ]; do
            key="$1"
            # A value is one line.
            printf '%s=%s\n' "$key" "${2//$'\n'/ }"
            shift 2
        done
    } > "$tmp" && mv -f "$tmp" "$file"
}
