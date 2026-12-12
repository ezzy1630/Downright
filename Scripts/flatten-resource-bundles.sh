#!/bin/bash
set -euo pipefail

APP="${1:?Usage: Scripts/flatten-resource-bundles.sh APP}"

# Lift Xcode's deep SwiftPM resources into the flat layout used by the app
# and its extensions. Run before signing so the resource seals stay valid.
while IFS= read -r bundle; do
    deep="$bundle/Contents/Resources"
    [ -d "$deep" ] || continue
    ditto "$deep" "$bundle"
    rm -rf "$bundle/Contents"
done < <(find "$APP" -type d -name "*.bundle")
