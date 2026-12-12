#!/bin/bash
# Embed DownrightEngine.framework, the one copy of the parser and renderer that
# the app and its Quick Look preview both load.
#
# usage: embed-engine.sh /path/to/Downright.app PRODUCTS_DIR...
#
# Run before resource bundles are flattened and before anything is signed.
set -euo pipefail

APP="${1:?usage: embed-engine.sh Downright.app PRODUCTS_DIR...}"
shift
NAME=DownrightEngine.framework
DESTINATION="$APP/Contents/Frameworks/$NAME"

SOURCE=""
for candidate in "$@" "$APP/Contents/Frameworks"; do
    for directory in "$candidate" "$candidate/PackageFrameworks"; do
        if [ -d "$directory/$NAME" ]; then
            SOURCE="$directory/$NAME"
            break 2
        fi
    done
done
[ -n "$SOURCE" ] || {
    echo "error: $NAME was not built" >&2
    exit 1
}
if ! [ "$SOURCE" -ef "$DESTINATION" ]; then
    mkdir -p "$APP/Contents/Frameworks"
    rm -rf "$DESTINATION"
    if [ "$candidate" -ef "$(dirname "$APP")" ]; then
        mv "$SOURCE" "$DESTINATION"
    else
        ditto "$SOURCE" "$DESTINATION"
    fi
fi

# Headers and module maps are for compiling against the framework, and the
# local symbol table is in the dSYM.
find "$DESTINATION" \( -name Headers -o -name Modules \) -prune -exec rm -rf {} +
strip -STx "$DESTINATION/Versions/Current/DownrightEngine"

# The themes and math fonts ship once, beside the code that reads them.
RESOURCES="$DESTINATION/Versions/Current/Resources"
for bundle in Downright_MarkdownRender.bundle SwiftMath_SwiftMath.bundle; do
    for copy in "$APP/Contents/Resources/$bundle" "$APP"/Contents/PlugIns/*.appex/Contents/Resources/"$bundle"; do
        [ -d "$copy" ] || continue
        [ -d "$RESOURCES/$bundle" ] || ditto "$copy" "$RESOURCES/$bundle"
        rm -rf "$copy"
    done
done
echo "    embedded $DESTINATION"
