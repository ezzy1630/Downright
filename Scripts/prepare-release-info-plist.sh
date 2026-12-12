#!/bin/bash
# XcodeGen's Release configuration points only the host app target at this
# file. Do not pass INFOPLIST_FILE on the xcodebuild command line: command-line
# build settings are inherited by SwiftPM resource bundles too, which would
# make their paths resolve under Vendor/SwiftMath instead of the project root.
#
# The injection uses PlistBuddy, not sed: Ed25519 public keys are base64 and
# routinely contain '/' and '&', which would corrupt a plain-text substitution.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

KEY="${SPARKLE_ED25519_PUBLIC_KEY:-}"
[ -n "$KEY" ] || { echo "SPARKLE_ED25519_PUBLIC_KEY is required" >&2; exit 1; }

OUT="Config/Release-Info.plist"
cp Config/Downright-Info.plist "$OUT"
/usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $KEY" "$OUT"

if /usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$OUT" | grep -q "PLACEHOLDER"; then
    echo "key injection failed: placeholder still present in $OUT" >&2
    exit 1
fi
plutil -lint "$OUT" >/dev/null

echo "wrote $OUT (key injected via PlistBuddy, not echoed)"
