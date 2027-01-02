#!/bin/bash
# Checks on this clone of the deployment scripts, run by deploy.sh before it deploys. Defines
# functions only; source it, do not run it. It changes no shell options. Needs lib/report.sh.
#
# The crontab line runs `git pull` before deploy.sh. If the pull fails, this deploy.sh is stale,
# and it cannot run the newer copy; all it can do is say so, every run, until someone fixes the
# clone. None of these checks ever fails a deployment.

# clone_git <args...>: git in the clone (SCRIPT_DIR), never asking for anything.
clone_git ()
{
    GIT_TERMINAL_PROMPT=0 git -C "$SCRIPT_DIR" "$@"
}

# is_git_clone: exit 0 when SCRIPT_DIR is a git working tree.
is_git_clone ()
{
    command -v git > /dev/null && clone_git rev-parse --is-inside-work-tree > /dev/null 2>&1
}

# clone_problem: prints why the clone is stale, or nothing. Local changes to tracked files stop
# git pull; commits on the upstream branch that HEAD lacks mean the pull did not complete.
clone_problem ()
{
    local changes behind
    changes=$(clone_git status --porcelain --untracked-files=no 2> /dev/null) || {
        echo "git status failed"
        return 0
    }
    if [ -n "$changes" ]; then
        echo "it has local changes: $(awk '{ $1 = $1; printf "%s%s", (NR > 1 ? ", " : ""), $0 }' <<< "$changes")"
        return 0
    fi
    if behind=$(clone_git rev-list --count 'HEAD..@{upstream}' 2> /dev/null) && [ "$behind" -gt 0 ]; then
        echo "it is $behind commit(s) behind $(clone_git rev-parse --abbrev-ref '@{upstream}')"
    fi
}

# check_clone: warns, and reports once a day, when the clone is stale. Exit 1 when it is (so the
# branch is not switched), 0 otherwise.
check_clone ()
{
    local problem
    is_git_clone || return 0
    problem=$(clone_problem)
    [ -n "$problem" ] || return 0

    echo "Warning: the deployment scripts in $SCRIPT_DIR are stale: $problem." \
        "git pull cannot update them, so these older scripts keep running. Fix the clone (git status)."
    report_failure DeploymentStaleClone "git pull" "The deployment scripts are stale: $problem" \
        "$(clone_git rev-parse --short HEAD 2> /dev/null || true)" ""
    return 1
}

# follow_deploy_branch: makes the clone's branch match DEPLOY_BRANCH, so the next run's git pull
# follows it. This run carries on with the scripts it started with: Bash has already read them,
# and switching part-way would give a run that is half old, half new.
follow_deploy_branch ()
{
    local current
    is_git_clone || return 0
    current=$(clone_git symbolic-ref --quiet --short HEAD 2> /dev/null || true)
    [ "$current" != "$DEPLOY_BRANCH" ] || return 0

    if ! clone_git fetch --quiet origin "$DEPLOY_BRANCH" 2> /dev/null; then
        echo "Warning: DEPLOY_BRANCH is '$DEPLOY_BRANCH', but origin has no such branch (or could not be reached)." \
            "This clone stays on '${current:-a detached HEAD}'."
        report_failure DeploymentUnknownBranch "follow DEPLOY_BRANCH" \
            "DEPLOY_BRANCH '$DEPLOY_BRANCH' does not exist on origin" "$DEPLOY_BRANCH" ""
        return 0
    fi
    if clone_git checkout --quiet -B "$DEPLOY_BRANCH" --track "origin/$DEPLOY_BRANCH" 2> /dev/null; then
        echo "Switched the deployment scripts from '${current:-a detached HEAD}' to '$DEPLOY_BRANCH'." \
            "Its scripts run from the next run."
    else
        echo "Warning: could not switch the deployment scripts to '$DEPLOY_BRANCH' (git checkout failed)."
    fi
}

# check_drift: warns when root-owned files installed by provision/04-deploy-agent.sh or 05-fleet-access.sh differ from
# this clone. The deploy user cannot repair them; re-running the installer as root does.
check_drift ()
{
    local installed="${OPCACHE_SCRIPT_INSTALLED:-/usr/local/bin/reset_opcache.sh}" source="$SCRIPT_DIR/tools/reset_opcache.sh"
    local fix="Fix: sudo $SCRIPT_DIR/provision/04-deploy-agent.sh"

    if [ -f "$source" ] && ! cmp -s "$installed" "$source"; then
        echo "Warning: $installed differs from $source. $fix"
    fi
    # Only a server the console may reach has the gate.
    local gate="${FLEET_GATE_INSTALLED:-/usr/local/lib/adam-fleet/gate}"
    if [ -f "$gate" ] && ! cmp -s "$gate" "$SCRIPT_DIR/tools/fleet-gate.sh"; then
        echo "Warning: $gate differs from $SCRIPT_DIR/tools/fleet-gate.sh. Fix: sudo $SCRIPT_DIR/provision/05-fleet-access.sh"
    fi
    # sudo -n -l lists this user's rules without a password when they are NOPASSWD. If it cannot
    # list them at all, nothing is known, and nothing is said.
    local rules
    rules=$(sudo -n -l 2> /dev/null) || return 0
    if ! grep -qE "\\(${FPM_USER}( : [^)]*)?\\) NOPASSWD:.*${installed}" <<< "$rules"; then
        echo "Warning: no sudoers rule lets this user run $installed as $FPM_USER. $fix"
    fi
}
