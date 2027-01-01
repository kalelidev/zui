#!/bin/sh
# Compares ZUI's pinned C bindings against the installed system libraries.
#
# ZUI ships its C bindings as committed `zig translate-c` output (Zig 0.17 has
# no @cImport). When a system library updates, the bindings do not follow
# automatically and the compiler cannot see the drift: it surfaces at runtime
# as crashes or corrupted behaviour. This check reports the drift instead of
# failing silently (Decision 019, docs/UPGRADING.md).
#
# Usage:
#   sh tools/check-bindings.sh          strict: prints the full table and
#                                       exits 1 on any mismatch
#                                       (zig build check-bindings)
#   sh tools/check-bindings.sh --warn   report-only: prints problem lines only
#                                       and never fails
#                                       (hooked into zig build test)
#
# Pinned values are the versions the committed translations were generated
# against and must match the table in docs/UPGRADING.md. The SDL3 version is
# taken from the markers inside the binding itself and cross-checked against
# the pinned table here, so the script cannot drift from the binding either.

set -u

mode=strict
if [ "${1:-}" = "--warn" ]; then
    mode=warn
fi

# Keep in sync with docs/UPGRADING.md.
PINNED_SDL3=3.4.22
PINNED_XCB=1.17.0
PINNED_XCB_SHM=1.17.0
PINNED_XCB_IMAGE=0.4.1
PINNED_XCB_KEYSYMS=0.4.1

cd "$(dirname "$0")/.." || {
    echo "check-bindings: cannot reach the repository root" >&2
    [ "$mode" = "warn" ] && exit 0
    exit 2
}

binding=src/platform/sdl3/sdl3.zig
if [ ! -f "$binding" ]; then
    echo "check-bindings: $binding not found; run from the repository" >&2
    [ "$mode" = "warn" ] && exit 0
    exit 2
fi

problems=0
out=""

say() {
    out="$out$1
"
}

# The value of one `SDL_<name>_VERSION` marker in the binding, or empty when
# unreadable. The markers look like `pub const SDL_MICRO_VERSION = 18;` or
# `pub const SDL_MICRO_VERSION = @as(c_int, 18);`; the name itself contains no
# digits, so stripping everything else leaves the value.
marker() {
    grep "SDL_$1_VERSION = " "$binding" | head -n 1 | tr -cd '0-9'
}

# The version pkg-config reports for one library, or `missing`.
installed() {
    v=$(pkg-config --modversion "$1" 2>/dev/null) || v=missing
    printf '%s' "$v"
}

# row <library> <pinned> <system> <source>
row() {
    status=ok
    if [ -z "$2" ]; then
        status=UNKNOWN
        problems=$((problems + 1))
    elif [ "$3" = "missing" ]; then
        status=MISSING
        problems=$((problems + 1))
    elif [ "$2" != "$3" ]; then
        status=STALE
        problems=$((problems + 1))
    fi
    line=$(printf '%-13s %-9s %-9s %-8s %s' "$1" "$2" "$3" "$status" "$4")
    if [ "$mode" = "strict" ] || [ "$status" != "ok" ]; then
        say "$line"
    fi
}

if ! command -v pkg-config >/dev/null 2>&1; then
    echo "check-bindings: pkg-config not found; binding version check skipped"
    [ "$mode" = "warn" ] && exit 0
    exit 2
fi

sdl_major=$(marker MAJOR)
sdl_minor=$(marker MINOR)
sdl_micro=$(marker MICRO)
sdl_binding=""
if [ -n "$sdl_major" ] && [ -n "$sdl_minor" ] && [ -n "$sdl_micro" ]; then
    sdl_binding="$sdl_major.$sdl_minor.$sdl_micro"
fi

row "sdl3" "$sdl_binding" "$(installed sdl3)" "binding markers"
row "libxcb" "$PINNED_XCB" "$(installed xcb)" "pinned table"
row "xcb-shm" "$PINNED_XCB_SHM" "$(installed xcb-shm)" "pinned table"
row "xcb-image" "$PINNED_XCB_IMAGE" "$(installed xcb-image)" "pinned table"
row "xcb-keysyms" "$PINNED_XCB_KEYSYMS" "$(installed xcb-keysyms)" "pinned table"

# The pinned table must agree with the markers inside the binding too.
if [ -n "$sdl_binding" ] && [ "$sdl_binding" != "$PINNED_SDL3" ]; then
    say "$(printf '%-13s %-9s %-9s %-8s %s' "sdl3(table)" "$PINNED_SDL3" "$sdl_binding" "STALE" "update this script and docs/UPGRADING.md")"
    problems=$((problems + 1))
fi

if [ "$mode" = "strict" ] || [ "$problems" -gt 0 ]; then
    echo "check-bindings: pinned bindings vs installed libraries"
    printf '%s' "$out"
fi

if [ "$problems" -gt 0 ]; then
    echo "  -> $problems problem(s). Regenerate stale bindings: docs/UPGRADING.md"
    [ "$mode" = "warn" ] && exit 0
    exit 1
fi

if [ "$mode" = "strict" ]; then
    echo "  -> all pinned bindings match the installed libraries"
fi
exit 0
