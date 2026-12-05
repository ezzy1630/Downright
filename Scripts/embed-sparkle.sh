#!/bin/bash
# Copy Sparkle.framework into an app bundle from the first existing candidate.
# XcodeGen's embed resolves to a bare product name instead of the versioned
# framework bundle, so every pipeline copies it by hand.
#
# Usage: embed-sparkle.sh <AppPath> <candidate>...
# EMBED_SPARKLE_REQUIRED=1 exits 1 when no candidate exists instead of warning.
set -euo pipefail

APP="${1:?usage: embed-sparkle.sh <AppPath> <candidate>...}"
shift
FRAMEWORKS="$APP/Contents/Frameworks"
DESTINATION="$FRAMEWORKS/Sparkle.framework"
mkdir -p "$FRAMEWORKS"

SOURCE=""
for candidate in "$@"; do
    if [ -d "$candidate" ]; then
        SOURCE="$candidate"
        break
    fi
done

if [ -z "$SOURCE" ]; then
    if [ "${EMBED_SPARKLE_REQUIRED:-0}" = "1" ]; then
        echo "embed-sparkle: Sparkle.framework not found in any candidate path" >&2
        exit 1
    fi
    echo "    WARNING: Sparkle.framework not found; bundle has no updater."
    exit 0
fi

# A candidate can be the destination itself (release archive layout).
SOURCE_REAL="$(cd "$SOURCE" && pwd)"
DEST_PARENT=""; [ -d "$DESTINATION" ] && DEST_PARENT="$(cd "$(dirname "$DESTINATION")" && pwd)/$(basename "$DESTINATION")"
if [ "$SOURCE_REAL" != "$DEST_PARENT" ]; then
    rm -rf "$DESTINATION"
    cp -R "$SOURCE" "$FRAMEWORKS/"
fi
