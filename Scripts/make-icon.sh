#!/bin/bash
# Render the app icon as .icns.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$ROOT/Resources/AppIcon.icns}"
mkdir -p "$(dirname "$OUT")"
swift "$ROOT/Scripts/make-icon.swift" "$OUT"
