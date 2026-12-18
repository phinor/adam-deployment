#!/bin/bash
# Runs every tests/*-test.sh and exits non-zero if any of them fails.
#
# Run as an ordinary user, not root: several tests check that the scripts refuse folders that root
# does not own, or that someone else can write to, and those checks behave differently under root.
set -euo pipefail

main ()
{
    local dir test failed=()
    dir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")

    if [ "$(id -u)" -eq 0 ]; then
        echo "Run the tests as an ordinary user, not root." >&2
        exit 1
    fi

    # Folders a test makes must not be group-writable, or the ownership checks refuse them.
    umask 022

    for test in "$dir"/*-test.sh; do
        echo "=== $(basename "$test")"
        if ! bash "$test"; then
            failed+=("$(basename "$test")")
        fi
        echo
    done

    if [ "${#failed[@]}" -gt 0 ]; then
        echo "Failed: ${failed[*]}" >&2
        exit 1
    fi
    echo "Every test file passed."
}

main "$@"
