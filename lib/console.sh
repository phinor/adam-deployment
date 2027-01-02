#!/bin/bash
# The requests of the ADAM console (adam-ping) that change something or read a school's configuration:
# adam-deploy console <request>, reached through tools/fleet-gate.sh. Defines functions only; source
# it, do not run it. Needs load_config, set_release_paths and lib/common.sh.
#
# What a request needs arrives on standard input as name=value lines, never as arguments: an argument
# shows in the process list, and sudo could then not be told exactly what to allow. Each value is
# checked here, on the server, whatever the console checked before.
#
#   deploy        nothing. adam-deploy deploy: one check now.
#   lock          reason=, user= (who asked for it on the console)
#   unlock        nothing
#   rollback      release= (a kept release), user=
#   config:show   config= (config.<name>.ini): the file as JSON, without its passwords and keys
#   config:set    config=, key=, value=: changes one of the settings tools/school-config.php allows

# console_read <name...>: reads standard input into CONSOLE[<name>]. Refuses other names, a name given
# twice, control characters and anything long.
console_read ()
{
    local line name allowed=" $* " input
    declare -gA CONSOLE=()
    input=$(head -c 4097 | tr '\0' '\n')
    [ "${#input}" -le 4096 ] || die "the request is too long."
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        name="${line%%=*}"
        [[ "$line" == *=* ]] && [[ "$name" =~ ^[a-z]+$ ]] && [[ "$allowed" == *" $name "* ]] \
            || die "the request holds a line this server does not know."
        [ -z "${CONSOLE[$name]+set}" ] || die "the request gives $name twice."
        [[ ! "${line#*=}" =~ [[:cntrl:]] ]] || die "$name holds a control character."
        CONSOLE[$name]="${line#*=}"
    done <<< "$input"
    for name in "$@"; do
        [ -n "${CONSOLE[$name]:-}" ] || die "the request has no $name."
    done
}

# console_detached <command...>: runs a command that must not stop half-way, and shows its output as it
# comes. The command writes to a file and not to the connection, so losing the connection ends only the
# showing of it: the command itself finishes.
console_detached ()
{
    local out pid rc=0
    out=$(mktemp)
    setsid "$@" > "$out" 2>&1 < /dev/null 200>&- &
    pid=$!
    tail -n +1 -f -s 0.5 --pid="$pid" "$out" || true
    wait "$pid" || rc=$?
    rm -f "$out"
    return "$rc"
}

console_deploy ()
{
    local attempt rc=0
    # 99: another check holds deploy.mutex. Cron's take a second or two when there is nothing to do.
    for attempt in 1 2 3; do
        rc=0
        DEPLOY_VERBOSE=1 console_detached "$CLONE_DIR/bin/adam-deploy" deploy || rc=$?
        [ "$rc" -eq 99 ] && [ "$attempt" -lt 3 ] || break
        sleep "${CONSOLE_RETRY_SECONDS:-10}"
    done
    return "$rc"
}

console_lock ()
{
    console_read reason user
    SUDO_USER="${CONSOLE[user]} (ADAM console)" cmd_lock "${CONSOLE[reason]}"
}

console_rollback ()
{
    console_read release user
    # cmd_rollback reads a leading dash as an option.
    [[ "${CONSOLE[release]}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "not a release name."
    # rollback_to writes SUDO_USER into the lock.
    SUDO_USER="${CONSOLE[user]} (ADAM console)" console_detached "$CLONE_DIR/bin/adam-deploy" rollback "${CONSOLE[release]}" --yes
}

# console_config_file: the path of the configuration file the request names.
console_config_file ()
{
    local name="${CONSOLE[config]}"
    [[ "$name" =~ ^config(\.[A-Za-z0-9-]+)*\.ini$ ]] || die "not the name of a school's configuration file."
    [ -f "$CONFIGS_DIR/$name" ] && [ ! -L "$CONFIGS_DIR/$name" ] || die "$CONFIGS_DIR holds no $name."
    printf '%s\n' "$CONFIGS_DIR/$name"
}

console_config_show ()
{
    local file
    console_read config
    file=$(console_config_file)
    php "$CLONE_DIR/tools/school-config.php" show "$file"
}

# console_config_set: changes one setting. The new file is made beside the old one, read back with PHP,
# and only then renamed into place; the old one is kept in configs/replaced/.
console_config_set ()
{
    local file name staged backup key value section live
    console_read config key value
    file=$(console_config_file)
    name=$(basename "$file")
    key="${CONSOLE[key]}"
    value="${CONSOLE[value]}"
    section=$(printf '%s' "$value" | php "$CLONE_DIR/tools/school-config.php" validate "$key")

    exec 200> "$AUTO_LOCK_FILE"
    flock -w "${CONSOLE_LOCK_SECONDS:-45}" 200 || die "a deployment is running on this server. Nothing was changed: try again once it has finished."

    # An ordinary file in the live release is newer than the shared copy and replaces it at the next
    # deployment (lib/configs.sh), which would undo this change.
    live="$LIVE_LINK/$name"
    [ "$live" -ef "$file" ] || die "the live release does not use $file. Run adam-deploy sync-configs on the server first."

    staged="$CONFIGS_DIR/.$name.console.$$"
    # shellcheck disable=SC2064 # the path is fixed now
    trap "rm -f '$staged'" EXIT
    cp -p "$file" "$staged"
    [ "$(stat -c %u:%g:%a "$file")" = "$(stat -c %u:%g:%a "$staged")" ] \
        || die "could not keep the owner and permissions of $file. Nothing was changed."
    ini_set "$staged" "$section" "$key" "$value" || die "could not write $key. Nothing was changed."
    printf '%s' "$value" | php "$CLONE_DIR/tools/school-config.php" check "$file" "$staged" "$key" \
        || die "the new file was refused. Nothing was changed."

    if cmp -s "$file" "$staged"; then
        echo "$key already has that value in $name."
        return 0
    fi
    mkdir -p "$CONFIGS_DIR/replaced"
    backup="$CONFIGS_DIR/replaced/$name.$(date +%Y%m%d-%H%M%S)"
    cp -p "$file" "$backup"
    mv -f "$staged" "$file"
    echo "Changed $key in $name. The previous file is kept as $backup."
}
