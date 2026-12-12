#!/bin/bash
# `Package.swift` declares `swift-tools-version: 6.0`.  A machine whose selected
# developer directory predates that fails at the very first `swift build` with
#
#     error: 'downright': package 'downright' is using Swift tools version
#            6.0.0 but the installed version is 5.10.0
#
# which says nothing about *which* Xcode is selected or which ones are present.
# GitHub's macOS images ship several Xcodes and the default selection is not
# guaranteed to be the newest, so relying on it silently couples every CI run to
# an image detail nobody controls.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

REQUIRED="$(sed -n 's|^// *swift-tools-version: *\([0-9][0-9.]*\).*|\1|p' "$ROOT/Package.swift" | head -1)"
[ -n "$REQUIRED" ] || { echo "select-toolchain: cannot read swift-tools-version from Package.swift" >&2; exit 1; }
REQUIRED_MAJOR="${REQUIRED%%.*}"
REQUIRED_MINOR="$(echo "$REQUIRED" | cut -s -d. -f2)"
REQUIRED_MINOR="${REQUIRED_MINOR:-0}"

CANDIDATES=()
CURRENT="$(xcode-select -p 2>/dev/null || true)"
case "$CURRENT" in
    */Contents/Developer) CANDIDATES+=("${CURRENT%/Contents/Developer}") ;;
esac

while IFS= read -r app; do
    [ -d "$app/Contents/Developer" ] || continue
    [ "${CANDIDATES[0]:-}" = "$app" ] && continue
    CANDIDATES+=("$app")
done < <(ls -d /Applications/Xcode*.app 2>/dev/null | sort -V -r)

swift_version_of() {
    DEVELOPER_DIR="$1/Contents/Developer" swift --version 2>/dev/null \
        | sed -n 's|.*Swift version \([0-9][0-9.]*\).*|\1|p' | head -1
}

satisfies() {
    local major minor
    major="${1%%.*}"
    minor="$(echo "$1" | cut -s -d. -f2)"
    minor="${minor:-0}"
    [ "$major" -gt "$REQUIRED_MAJOR" ] && return 0
    [ "$major" -eq "$REQUIRED_MAJOR" ] && [ "$minor" -ge "$REQUIRED_MINOR" ] && return 0
    return 1
}

echo "==> Toolchain (manifest needs Swift >= $REQUIRED)"

FOUND=""
REPORT=""
# macOS ships bash 3.2, where an empty array expands to an *unbound variable*
# error under `set -u` rather than to nothing.  A machine with no Xcode at all
# is precisely the case this script exists to report clearly, so it must not
# die here with a shell diagnostic instead.
for app in ${CANDIDATES[@]+"${CANDIDATES[@]}"}; do
    version="$(swift_version_of "$app")"
    [ -n "$version" ] || continue
    REPORT="$REPORT    $app -> Swift $version"$'\n'
    if satisfies "$version"; then
        FOUND="$app"
        SELECTED_VERSION="$version"
        # Probing every other installed Xcode initializes unused toolchains
        # on hosted runners. The first compatible candidate is the selection.
        break
    fi
done

if [ -z "$FOUND" ]; then
    echo "    FAILED: no installed Xcode provides Swift >= $REQUIRED" >&2
    if [ -n "$REPORT" ]; then
        echo "    Installed toolchains:" >&2
        printf '%s' "$REPORT" >&2
    else
        echo "    No /Applications/Xcode*.app with a usable swift was found." >&2
    fi
    exit 1
fi

DEVELOPER_DIR="$FOUND/Contents/Developer"
export DEVELOPER_DIR
echo "    $FOUND (Swift $SELECTED_VERSION)"

if [ -n "${GITHUB_ENV:-}" ]; then
    echo "DEVELOPER_DIR=$DEVELOPER_DIR" >> "$GITHUB_ENV"
fi

if ! (cd "$ROOT" && swift package dump-package > /dev/null 2>&1); then
    echo "    FAILED: the manifest does not parse under Swift $SELECTED_VERSION" >&2
    (cd "$ROOT" && swift package dump-package 2>&1 | head -5) >&2
    exit 1
fi
echo "    manifest parses"
