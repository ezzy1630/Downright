#!/bin/bash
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
