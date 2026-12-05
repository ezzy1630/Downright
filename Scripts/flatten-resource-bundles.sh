#!/bin/bash
# Lift nested SwiftPM resource bundles to the flat layout everything ships.
# Xcode emits deep bundles (Contents/Resources/…), SwiftPM emits flat, and the
# flat layout is what the runtime resolvers probe and verify-bundle.sh asserts.
# Runs before signing: nothing signed yet may be mutated afterwards.
set -euo pipefail

APP="${1:?usage: flatten-resource-bundles.sh <AppPath>}"
[ -d "$APP" ] || { echo "flatten-resource-bundles: no such bundle: $APP" >&2; exit 1; }

while IFS= read -r bundle; do
    deep="$bundle/Contents/Resources"
    [ -d "$deep" ] || continue
    ditto "$deep" "$bundle"
    rm -rf "$bundle/Contents"
done < <(find "$APP" -type d -name "*.bundle")
