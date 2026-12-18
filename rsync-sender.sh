#!/bin/bash
# The only rsync the source of a school move runs as root. migrate-source.sh prepare installs it as
# <helper>/rsync-sender, owned by root, beside rsync-sender.conf, and the sudoers rule names it
# instead of rsync. move-school.sh calls it through --rsync-path="sudo -n <helper>/rsync-sender".
#
# It runs "rsync --server --sender" with the arguments it was given only when:
#   - they start with --server --sender;
#   - every option is either one block of short options as rsync makes them (-lHogDtpr, maybe
#     followed by the e.<capabilities> part, as in -lHogDtpre.iLsfxCIvu) using only letters that
#     cannot make the sender follow links out of a folder, write anything or read its file list
#     from elsewhere, or --numeric-ids;
#   - then comes ".", then one or more paths, none starting with "-", each of which, with every
#     link resolved, is one of the "root=" entries of rsync-sender.conf or lies below one.
# rsync's server reads options anywhere on its command line, after "." too: a path such as
# --log-file=/etc/x would be read as an option and write that file as root. So no path may start
# with "-", and rsync gets "--" before ".", which ends its options whatever follows.
# rsync-sender.conf also names the rsync to run ("rsync=").
#
# Anything else exits 1 without running rsync.

set -euo pipefail

HERE=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
CONF="$HERE/rsync-sender.conf"

refuse ()
{
    echo "rsync-sender: $1" >&2
    exit 1
}

[ -f "$CONF" ] || refuse "$CONF does not exist."
RSYNC_BIN=$(sed -n 's/^rsync=//p' "$CONF" | head -n 1)
mapfile -t ROOTS < <(sed -n 's/^root=//p' "$CONF")
[ -n "$RSYNC_BIN" ] && [ -x "$RSYNC_BIN" ] || refuse "$CONF names no rsync to run."
[ ${#ROOTS[@]} -gt 0 ] || refuse "$CONF names no folder that may be sent."

if [ $# -lt 4 ] || [ "$1" != "--server" ] || [ "$2" != "--sender" ]; then
    refuse "only rsync --server --sender may run."
fi
shift 2

# Short options the sender may get. Not here, among others: L and k (follow links), s (paths
# sent outside the command line), e (only as the capability part), b, T, f, B, M.
SAFE_LETTERS='^[vqnlHgoDtpOJUNrxzcdmWSIAXCuRi]*$'

options=()
paths=()
seen_dot=0
for arg in "$@"; do
    if [ "$seen_dot" -eq 1 ]; then
        case "$arg" in
            -*) refuse "the path $arg starts with \"-\", which rsync would read as an option." ;;
            "") refuse "an empty path is not allowed." ;;
        esac
        paths+=("$arg")
        continue
    fi
    case "$arg" in
        .)
            seen_dot=1
            ;;
        --numeric-ids)
            options+=("$arg")
            ;;
        --log-file* | --remove-source-files | --files-from* | --temp-dir* | --partial-dir* | --backup* | \
        --write-batch* | --only-write-batch* | --daemon | --config*)
            refuse "the option $arg is not allowed."
            ;;
        --*)
            refuse "the option $arg is not on the list of allowed options."
            ;;
        -*)
            if [ "$arg" != "-" ] && [[ "$arg" =~ ^-([a-zA-Z]*)(e\.[a-zA-Z.]*)?$ ]] && \
               [[ "${BASH_REMATCH[1]}" =~ $SAFE_LETTERS ]]; then
                options+=("$arg")
            else
                refuse "the option block $arg is not allowed."
            fi
            ;;
        *)
            refuse "unexpected argument $arg before the \".\" argument."
            ;;
    esac
done

[ "$seen_dot" -eq 1 ] || refuse "the \".\" argument is missing."
[ ${#paths[@]} -gt 0 ] || refuse "no path to send."

for path in "${paths[@]}"; do
    real=$(readlink -f -- "$path") || refuse "$path cannot be resolved."
    allowed=0
    for root in "${ROOTS[@]}"; do
        if [ "$real" = "$root" ] || [[ "$real" == "$root"/* ]]; then
            allowed=1
            break
        fi
    done
    [ "$allowed" -eq 1 ] || refuse "$path is not part of the school being moved."
done

exec "$RSYNC_BIN" --server --sender ${options[@]+"${options[@]}"} -- . "${paths[@]}"
