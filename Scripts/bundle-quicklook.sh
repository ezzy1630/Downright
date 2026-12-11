#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONFIGURATION="${CONFIGURATION:-release}"
SCRATCH="${SCRATCH:-.build-main}"
APP="${APP:-$ROOT/$SCRATCH/bundle/Downright.app}"

[ -d "$APP" ] || { echo "No app bundle at $APP — run Scripts/bundle-app.sh first" >&2; exit 1; }

plist_value() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist"; }
VERSION="$(plist_value CFBundleShortVersionString)"
BUILD="$(plist_value CFBundleVersion)"

HELPER="$ROOT/$SCRATCH/quicklook"

echo "==> Generating helper package in $HELPER"
rm -rf "$HELPER"
mkdir -p "$HELPER/Sources/DownrightQL" "$HELPER/Sources/DownrightThumb"

cat > "$HELPER/Package.swift" <<SWIFT
// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "DownrightQuickLook",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "$ROOT")],
    targets: [
        .executableTarget(
            name: "DownrightQL",
            dependencies: [
                .product(name: "MarkdownCore", package: "Downright"),
                .product(name: "MarkdownRender", package: "Downright"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5), .define("DOWNRIGHT_QL_BUNDLE_MAIN_ONLY")]
        ),
        .executableTarget(
            name: "DownrightThumb",
            dependencies: [
                .product(name: "MarkdownCore", package: "Downright"),
                .product(name: "MarkdownRender", package: "Downright"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
SWIFT

# The extension host (`pluginkit`/`quicklookd`) launches the binary and expects
# NSExtensionMain to take over: it reads NSExtension from the Info.plist,
# instantiates NSExtensionPrincipalClass, and services the XPC connection.
# Xcode achieves this with `-e _NSExtensionMain`; calling it from top-level code
# is equivalent and needs no linker flags.
for target in DownrightQL DownrightThumb; do
    cp "$ROOT/Sources/$target"/*.swift "$HELPER/Sources/$target/"
    cat > "$HELPER/Sources/$target/main.swift" <<'SWIFT'
import Foundation

@_silgen_name("NSExtensionMain")
func downrightNSExtensionMain() -> Int32

exit(downrightNSExtensionMain())
SWIFT
done

echo "==> Building extensions ($CONFIGURATION)"
# `swift build` keeps only the last --product, so ask for them one at a time.
for target in DownrightQL DownrightThumb; do
    swift build --package-path "$HELPER" -c "$CONFIGURATION" \
        --scratch-path "$HELPER/.build" --product "$target"
done

HELPER_BIN="$HELPER/.build/$CONFIGURATION"

ENTITLEMENTS="$ROOT/Config/QuickLook.entitlements"

PLUGINS="$APP/Contents/PlugIns"
rm -rf "$PLUGINS"
mkdir -p "$PLUGINS"

# The extensions are assembled as *flat* bundles — Info.plist, executable, and
# resources side by side at the bundle root — rather than the usual macOS
# Contents/MacOS layout.  Both layouts resolve resources correctly now that
# SwiftMath is vendored (Vendor/SwiftMath/PATCHES.md); flat is kept because it
# is the shape codesign seals with no special handling: the bundle root *is*
# the sealed root, so the resource bundles beside the executable are covered.
# Putting them at the root of a *deep* bundle instead fails verification with
# "unsealed contents present in the bundle root" — which is the constraint that
# made SwiftPM's generated `Bundle.module` unusable in a shipped .app in the
# first place.
bundle_extension() {
    local name="$1" bundle_id="$2" src_plist="$3"
    local appex="$PLUGINS/$name.appex"

    echo "==> Assembling $name.appex"
    mkdir -p "$appex"
    cp "$HELPER_BIN/$name" "$appex/$name"

    sed -e "s|\$(EXECUTABLE_NAME)|$name|g" \
        -e "s|\$(PRODUCT_BUNDLE_IDENTIFIER)|$bundle_id|g" \
        -e "s|\$(PRODUCT_MODULE_NAME)|$name|g" \
        -e "s|\$(MARKETING_VERSION)|$VERSION|g" \
        -e "s|\$(CURRENT_PROJECT_VERSION)|$BUILD|g" \
        "$src_plist" > "$appex/Info.plist"

    for bundle in "$HELPER_BIN"/*.bundle; do
        [ -e "$bundle" ] || continue
        cp -R "$bundle" "$appex/"
    done
    for lproj in "$ROOT/Sources/$name/Resources"/*.lproj; do
        [ -d "$lproj" ] || continue
        cp -R "$lproj" "$appex/"
    done
    cp "$ROOT/Resources/PrivacyInfo.xcprivacy" "$appex/" 2>/dev/null || true

    codesign --force --sign - --entitlements "$ENTITLEMENTS" \
        --identifier "$bundle_id" "$appex" 2>/dev/null \
        || echo "    (codesign unavailable, continuing unsigned)"

    codesign --verify "$appex" 2>/dev/null \
        || echo "    WARNING: $name.appex failed signature verification"
}

bundle_extension DownrightQL com.ezzy.downright.quicklook "$ROOT/Config/DownrightQL-Info.plist"
bundle_extension DownrightThumb com.ezzy.downright.thumbnail "$ROOT/Config/DownrightThumb-Info.plist"

echo "==> Re-signing $APP"
codesign --force --sign - "$APP" 2>/dev/null \
    || echo "    (codesign unavailable, continuing unsigned)"

echo
echo "==> Verifying bundle layout"
"$ROOT/Scripts/verify-bundle.sh" "$APP"

echo
echo "Embedded:"
echo "  $PLUGINS/DownrightQL.appex"
echo "  $PLUGINS/DownrightThumb.appex"
echo
echo "Next: Scripts/install.sh  (registers and enables both extensions)"
