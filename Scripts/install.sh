#!/bin/bash
# Install a locally built Downright.app and the `down` CLI.
#
# This resolves and verifies the local candidate, then delegates the staged
# swap to Scripts/install-release.sh — the single installer implementation
# shared with the remote downright.cc/install path.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH="${SCRATCH:-.build-main}"
SWIFTPM_APP="$ROOT/$SCRATCH/bundle/Downright.app"
XCODE_APP="$ROOT/.build-xcode/Build/Products/Release/Downright.app"
APP_SOURCE="${APP_SOURCE:-}"
APP_DEST="${APP_DEST:-/Applications/Downright.app}"
BIN_DEST="${BIN_DEST:-/usr/local/bin}"

if [ -n "$APP_SOURCE" ] && [ ! -d "$APP_SOURCE" ]; then
    echo "error: requested app artifact does not exist: $APP_SOURCE" >&2
    exit 1
fi

if [ -z "$APP_SOURCE" ]; then
    if [ -d "$XCODE_APP/Contents/PlugIns/DownrightQL.appex" ] \
        && { [ ! -d "$SWIFTPM_APP" ] \
            || [ "$XCODE_APP/Contents/Info.plist" -nt "$SWIFTPM_APP/Contents/Info.plist" ]; }; then
        APP_SOURCE="$XCODE_APP"
    else
        APP_SOURCE="$SWIFTPM_APP"
    fi
fi

if [ ! -d "$APP_SOURCE" ]; then
    echo "Downright.app not built yet — running Scripts/bundle-app.sh"
    "$ROOT/Scripts/bundle-app.sh"
    APP_SOURCE="$SWIFTPM_APP"
fi

if [ ! -x "$APP_SOURCE/Contents/MacOS/Downright" ]; then
    echo "error: candidate has no Downright executable: $APP_SOURCE" >&2
    exit 1
fi
"$ROOT/Scripts/verify-bundle.sh" "$APP_SOURCE"

export DOWNRIGHT_APP_DEST="$APP_DEST"
export DOWNRIGHT_BIN_DIR="$BIN_DEST"
exec "$ROOT/Scripts/install-release.sh" --from-app "$APP_SOURCE"
