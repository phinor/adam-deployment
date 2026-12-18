#!/bin/bash
# End-to-end tests for rsync-sender.sh with the real rsync: the client runs it as its remote
# rsync, through a fake ssh that runs the remote command here. Needs no root or network. Skips
# when rsync is not installed. tests/migrate-source-test.sh tests the argument checks on their own.

HERE=$(dirname "$(readlink -f "$0")")
ROOT="$HERE/.."
RSYNC=$(command -v rsync || true)
if [ -z "$RSYNC" ]; then
    echo "skip: rsync is not installed."
    exit 0
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

FAILURES=0
fail () { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }
pass () { echo "ok:   $1"; }

check ()
{
    local description="$1"
    shift
    if "$@"; then pass "$description"; else fail "$description"; fi
}

contains () { grep -qF -- "$2" "$1"; }

# The wrapper as prepare installs it: beside its conf, allowed to send one school's folder.
mkdir -p "$WORK/helper" "$WORK/school/docs/sub" "$WORK/other"
install -m 0755 "$ROOT/rsync-sender.sh" "$WORK/helper/rsync-sender"
printf 'rsync=%s\nroot=%s\n' "$RSYNC" "$WORK/school/docs" > "$WORK/helper/rsync-sender.conf"
echo "hello" > "$WORK/school/docs/a.txt"
echo "below" > "$WORK/school/docs/sub/b.txt"
echo "secret" > "$WORK/other/c.txt"

# The fake ssh drops the host and runs the remote command here.
printf '#!/bin/bash\nshift\nexec sh -c "$*"\n' > "$WORK/fake-ssh"
chmod +x "$WORK/fake-ssh"

# pull <source> <destination> [rsync options...]: copies through the wrapper as move-school.sh does.
pull ()
{
    local src="$1" dst="$2"
    shift 2
    "$RSYNC" "$@" -e "$WORK/fake-ssh" --rsync-path="$WORK/helper/rsync-sender" "x:$src" "$dst" > "$WORK/pull.out" 2>&1
}

# --- 1. A move's copies still work ---
pull "$WORK/school/docs/" "$WORK/dest/" -aH --numeric-ids
check "a folder copy exits 0" [ $? -eq 0 ]
check "the folder's files arrive" cmp -s "$WORK/school/docs/a.txt" "$WORK/dest/a.txt"
check "files below it arrive" cmp -s "$WORK/school/docs/sub/b.txt" "$WORK/dest/sub/b.txt"

pull "$WORK/school/docs/a.txt" "$WORK/single.txt"
check "a single-file copy exits 0" [ $? -eq 0 ]
check "the single file arrives" cmp -s "$WORK/school/docs/a.txt" "$WORK/single.txt"

pull "$WORK/school/docs/" "$WORK/dry/" -aH --dry-run --stats
check "a dry run exits 0" [ $? -eq 0 ]
check "a dry run copies nothing" [ ! -e "$WORK/dry/a.txt" ]

# --- 2. Refusals ---
pull "$WORK/other/" "$WORK/stolen/" -aH
check "a folder outside the roots is refused" [ $? -ne 0 ]
check "nothing arrives from outside the roots" [ ! -e "$WORK/stolen/c.txt" ]

# An option planted as a path, run the way a person with the sudoers rule could: from inside the
# root, where a folder with the option's name makes the path check pass.
mkdir -p "$WORK/school/docs/--log-file=$WORK"
( cd "$WORK/school/docs" && "$WORK/helper/rsync-sender" --server --sender -e.LsfxCIvu . "--log-file=$WORK/pwned" \
    < /dev/null > /dev/null 2> "$WORK/attack.err" )
check "an option after . is refused" [ $? -eq 1 ]
check "the planted option writes no file" [ ! -e "$WORK/pwned" ]
check "the refusal says why" contains "$WORK/attack.err" "read as an option"

# rsync itself ends its options at "--": the second line of defence, without the wrapper.
( cd "$WORK/school/docs" && timeout 10 "$RSYNC" --server --sender -e.LsfxCIvu -- . "--log-file=$WORK/pwned2" \
    < /dev/null > /dev/null 2>&1 )
check "rsync reads nothing after -- as an option" [ ! -e "$WORK/pwned2" ]

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES test(s) failed."
    exit 1
fi
echo "All tests passed."
