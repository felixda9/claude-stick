#!/bin/sh
# Claude Stick helper for Linux and macOS. Gets the program for this computer from the stick, runs it
# in this terminal and removes it afterwards. Start it with:
#   curl 10.55.0.1 | sh

fail() {
    echo "$1" >&2
    exit 1
}

# /tmp and others can be set up to refuse running programs
can_run_from() {
    printf '#!/bin/sh\n' > "$1/test" && chmod 700 "$1/test" && "$1/test"
}

download() {
    if command -v curl > /dev/null 2>&1; then
        curl -fsS -o "$2" "$1"
    else
        wget -q -O "$2" "$1"
    fi
}

# Everything is in functions and starts on the last line, so half a download does nothing.
main() {
    case $(uname -s) in
        Linux) os=linux ;;
        Darwin) os=darwin ;;
        MINGW* | MSYS* | CYGWIN*) fail "On Windows, open PowerShell and run: iex (irm 10.55.0.1)" ;;
        *) fail "The Claude Stick helper does not support $(uname -s)." ;;
    esac
    case $(uname -m) in
        x86_64 | amd64) arch=amd64 ;;
        aarch64 | arm64) arch=arm64 ;;
        armv6* | armv7* | armv8*) arch=arm ;;
        i[3456]86) arch=386 ;;
        *) fail "The Claude Stick helper does not support $(uname -m) processors." ;;
    esac

    dir=
    trap '[ -z "$dir" ] || rm -rf "$dir"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    for place in "${TMPDIR:-/tmp}" /tmp "$HOME/.cache" "$HOME"; do
        dir=$(mktemp -d "$place/claude-stick.XXXXXX" 2> /dev/null) || continue
        can_run_from "$dir" 2> /dev/null && break
        rm -rf "$dir"
        dir=
    done
    [ -n "$dir" ] || fail "Found no folder to run the helper from. Set TMPDIR to one and try again."

    helper=$dir/claude-stick-helper
    download "${STICK_URL:-http://10.55.0.1}/helper-$os-$arch" "$helper" ||
        fail "Could not download the helper from the stick."
    chmod 700 "$helper"
    "$helper" "$@" < /dev/null
}

main "$@"
