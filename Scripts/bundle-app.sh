#!/bin/bash
# Assemble Downright.app from the SwiftPM build products.
#
# SwiftPM can build the AppKit executable but not an .app bundle, so we build
# the bundle by hand.  This keeps the whole project buildable with the Command
# Line Tools alone — no Xcode project to keep in sync, no .pbxproj merge
# conflicts.  The Quick Look extensions are the one exception: an .appex has to
# be produced by Xcode, see Docs/QUICKLOOK.md.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONFIGURATION="${CONFIGURATION:-release}"
SCRATCH="${SCRATCH:-.build-main}"
APP_NAME="Downright"
BUNDLE_ID="com.ezzy.downright"
# shellcheck disable=SC1091
source "$ROOT/Config/version.env"
VERSION="$MARKETING_VERSION"
# PRODUCTION=1 adds the Sparkle feed configuration; dev bundles omit it, which
# disables the updater (see UpdateCoordinator.isConfigured).
PRODUCTION="${PRODUCTION:-0}"
BUILD="$("$ROOT/Scripts/build-number.sh")"

OUT="$ROOT/$SCRATCH/bundle"
APP="$OUT/$APP_NAME.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

echo "==> Generating app icon"
"$ROOT/Scripts/make-icon.sh" "$ROOT/Resources/AppIcon.icns"

echo "==> Building ($CONFIGURATION, build $BUILD)"
swift build -c "$CONFIGURATION" --scratch-path "$SCRATCH" --product Downright
swift build -c "$CONFIGURATION" --scratch-path "$SCRATCH" --product down

BIN_DIR="$ROOT/$SCRATCH/$CONFIGURATION"

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$MACOS" "$RESOURCES"

cp "$BIN_DIR/Downright" "$MACOS/$APP_NAME"
cp "$BIN_DIR/down" "$MACOS/down"

# SwiftPM resource bundles (themes, SwiftMath's math fonts).  Contents/Resources
# is where both resolvers look first for a deep bundle — ThemeStore.resourceBundle
# and the vendored SwiftMath's MathResourceBundle — and it is the only place a
# .app may keep them: codesign rejects anything but Contents at the bundle root.
# verify-bundle.sh asserts the individual files at the end of this script.
for bundle in "$BIN_DIR"/*.bundle; do
    [ -e "$bundle" ] || continue
    cp -R "$bundle" "$RESOURCES/"
done

printf 'APPL????' > "$CONTENTS/PkgInfo"

INFO_PLIST="$CONTENTS/Info.plist"
cp "$ROOT/Config/Downright-Info.plist" "$INFO_PLIST"
plutil -replace CFBundleExecutable -string "$APP_NAME" "$INFO_PLIST"
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$INFO_PLIST"
plutil -replace CFBundleVersion -string "$BUILD" "$INFO_PLIST"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$INFO_PLIST"

cp "$ROOT/Resources/AppIcon.icns" "$RESOURCES/AppIcon.icns"
cp "$ROOT/Resources/AppIcon.png" "$RESOURCES/AppIcon.png"
# The tour.  AppDelegate looks it up with Bundle.main and hides the start
# window's guide action when it is absent, so a bundle without this file is
# degraded but not broken.
cp "$ROOT/Resources/Welcome.md" "$RESOURCES/Welcome.md"
# What's New reads its notes from here, so they work offline.  Without it the
# app just has nothing to announce.
cp "$ROOT/CHANGELOG.md" "$RESOURCES/CHANGELOG.md"
# Privacy manifest: required-reason APIs (UserDefaults, file timestamps) must
# be declared per bundle.  Xcode builds get this via project.yml resources;
# the SwiftPM bundle copies it here so both pipelines ship the same manifest.
cp "$ROOT/Resources/PrivacyInfo.xcprivacy" "$RESOURCES/PrivacyInfo.xcprivacy"
# Localization bundles (`en.lproj`, `zh-Hans.lproj`, ...). Xcode builds get
# these automatically via XcodeGen's variant groups; copy them here so both
# pipelines ship the same localized UI and InfoPlist strings.
for lproj in "$ROOT/Sources/DownrightApp/Resources"/*.lproj; do
    [ -d "$lproj" ] || continue
    cp -R "$lproj" "$RESOURCES/"
done

echo "==> Embedding Sparkle.framework"
FRAMEWORKS="$CONTENTS/Frameworks"
mkdir -p "$FRAMEWORKS"
if [ -d "$BIN_DIR/Sparkle.framework" ]; then
    cp -R "$BIN_DIR/Sparkle.framework" "$FRAMEWORKS/"
    # SwiftPM links the executable against the framework with an rpath that
    # points into the scratch build directory.  Inside a relocated bundle that
    # rpath is wrong, so add the bundle-relative one; the stale entry is
    # harmless.
    install_name_tool -add_rpath @executable_path/../Frameworks "$MACOS/$APP_NAME" 2>/dev/null || true
else
    echo "    WARNING: Sparkle.framework not found in SwiftPM products; bundle has no updater."
fi

if [ "$PRODUCTION" = "1" ]; then
    [ -n "${SPARKLE_ED25519_PUBLIC_KEY:-}" ] || {
        echo "PRODUCTION=1 requires SPARKLE_ED25519_PUBLIC_KEY" >&2
        exit 1
    }
    plutil -replace SUScheduledCheckInterval -integer 86400 "$INFO_PLIST"
    plutil -replace SUPublicEDKey -string "$SPARKLE_ED25519_PUBLIC_KEY" "$INFO_PLIST"
else
    for key in SUEnableAutomaticChecks SUAutomaticallyUpdate SUScheduledCheckInterval \
        SUVerifyUpdateBeforeExtraction SURequireSignedFeed SUEnableSystemProfiling \
        SUFeedURL SUPublicEDKey; do
        plutil -remove "$key" "$INFO_PLIST"
    done
    echo "    updater disabled: no Sparkle Info.plist keys in this dev bundle"
fi

echo "==> Embedding Spotlight importer"
APP="$APP" SPOTLIGHT_SCRATCH="$SCRATCH" \
    SPOTLIGHT_CONFIGURATION="$CONFIGURATION" \
    "$ROOT/Scripts/bundle-spotlight.sh"

echo "==> Signing (ad-hoc)"
# Sign Sparkle separately first (its XPC helpers are nested code), then the
# app without --deep so the framework's signature is preserved.  --deep is a
# development convenience only; the release pipeline signs every nested item
# explicitly (spec: no --deep as the production strategy).
if [ -d "$FRAMEWORKS/Sparkle.framework" ]; then
    codesign --force --deep --sign - "$FRAMEWORKS/Sparkle.framework" 2>/dev/null \
        || echo "    (codesign unavailable, continuing unsigned)"
fi
codesign --force --sign - "$APP" 2>/dev/null || echo "    (codesign unavailable, continuing unsigned)"

echo "==> Registering with Launch Services"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "$APP" 2>/dev/null || true

echo
echo "==> Verifying bundle layout"
# ${VAR:+x} expands for ANY non-empty value (including "0"), so guard on the
# exact value: a dev bundle must not run the production feed/key checks.
if [ "$PRODUCTION" = "1" ]; then
    "$ROOT/Scripts/verify-bundle.sh" "$APP" --production
else
    "$ROOT/Scripts/verify-bundle.sh" "$APP"
fi

echo
echo "Built $APP"
echo
echo "Next:"
echo "  open '$APP'                     launch it"
echo "  Scripts/install.sh              copy to /Applications and link \`down\` into /usr/local/bin"
