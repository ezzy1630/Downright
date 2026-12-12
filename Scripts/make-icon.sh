#!/bin/bash
# Build every checked-in form of the app icon from Resources/AppIcon.icon, the
# Icon Composer document that is the only master.  Run it by hand after changing
# the master and commit what it writes; the bundle scripts copy these files as
# they are, so an app never depends on which Xcode happened to build it.
#
#   Assets.car    what macOS draws: light, dark, clear and tinted versions
#   AppIcon.icns  the fallback named by CFBundleIconFile
#   AppIcon.png   the README, the start window and the GitHub card
#
# Needs Xcode 26 or later, which is what can read an Icon Composer document.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MASTER="$ROOT/Resources/AppIcon.icon"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# actool paints the inside of a stroked path solid, though Icon Composer does not.
python3 - "$MASTER"/Assets/*.svg <<'PYTHON'
import re
import sys
from pathlib import Path

stroke = re.compile(r"""\bstroke\s*[:=]\s*["']?\s*([^\s;}"'/>]+)""", re.I)
for path in sys.argv[1:]:
    if any(paint.lower() != "none" for paint in stroke.findall(Path(path).read_text())):
        sys.exit(f"make-icon: outline the strokes in {path} first")
PYTHON

xcrun actool "$MASTER" \
    --compile "$WORK" \
    --app-icon AppIcon \
    --platform macosx \
    --target-device mac \
    --minimum-deployment-target 14.0 \
    --development-region en \
    --enable-on-demand-resources NO \
    --output-partial-info-plist "$WORK/icon.plist" \
    --errors --warnings --output-format human-readable-text

DEVELOPER="${DEVELOPER_DIR:-$(xcode-select -p)}"
ICTOOL="${DEVELOPER%/}/../Applications/Icon Composer.app/Contents/Executables/ictool"
"$ICTOOL" "$MASTER" --export-image --output-file "$WORK/wide.png" \
    --platform macOS --rendition Default --width 1024 --height 1024 --scale 1 >/dev/null
# Icon Composer renders 16-bit Display P3; browsers and the start window want sRGB.
swift "$ROOT/Scripts/make-icon.swift" "$WORK/wide.png" "$WORK/AppIcon.png"

for file in Assets.car AppIcon.icns AppIcon.png; do
    [ -s "$WORK/$file" ] || { echo "make-icon: $file was not produced" >&2; exit 1; }
    cp "$WORK/$file" "$ROOT/Resources/$file"
    echo "wrote Resources/$file"
done
