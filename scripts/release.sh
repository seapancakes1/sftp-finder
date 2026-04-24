#!/usr/bin/env bash
# Build, sign, notarize, staple, and package Moor into a distributable DMG.
#
# Usage:
#   ./scripts/release.sh                # reads version from Moor/Info.plist
#   ./scripts/release.sh 1.0.0          # explicit version
#
# Prerequisites (one-time, per machine):
#   1. Install a "Developer ID Application" certificate for team 3VB6MP29FK
#      from https://developer.apple.com/account/resources/certificates
#      into your login Keychain.
#   2. Generate an app-specific password at https://appleid.apple.com
#      and store it in Keychain:
#         xcrun notarytool store-credentials moor-notary \
#             --apple-id you@example.com \
#             --team-id 3VB6MP29FK \
#             --password <app-specific-password>
#   3. Export these env vars (or set them inline):
#         export MOOR_APPLE_ID=you@example.com
#         export MOOR_NOTARY_KEYCHAIN_PROFILE=moor-notary
#   4. Install xcodegen: brew install xcodegen

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

VERSION="${1:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Moor/Info.plist)}"
BUILD_DIR="build"
ARCHIVE_PATH="$BUILD_DIR/Moor-$VERSION.xcarchive"
EXPORT_PATH="$BUILD_DIR/export-$VERSION"
APP_PATH="$EXPORT_PATH/Moor.app"
DMG_PATH="$BUILD_DIR/Moor-$VERSION.dmg"

: "${MOOR_APPLE_ID:?set MOOR_APPLE_ID to your Apple ID email}"
: "${MOOR_NOTARY_KEYCHAIN_PROFILE:?run 'xcrun notarytool store-credentials' then export MOOR_NOTARY_KEYCHAIN_PROFILE}"

echo "→ Preparing clean build dir"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

echo "→ Regenerating Moor.xcodeproj from project.yml"
xcodegen generate

echo "→ Archiving Moor $VERSION (Release configuration)"
xcodebuild \
    -project Moor.xcodeproj \
    -scheme Moor \
    -configuration Release \
    -archivePath "$ARCHIVE_PATH" \
    -destination 'generic/platform=macOS' \
    archive

echo "→ Exporting Developer ID–signed .app"
xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportPath "$EXPORT_PATH" \
    -exportOptionsPlist ExportOptions.plist

echo "→ Submitting to Apple notary service (this takes 1–5 minutes)"
xcrun notarytool submit "$APP_PATH" \
    --keychain-profile "$MOOR_NOTARY_KEYCHAIN_PROFILE" \
    --wait

echo "→ Stapling notarization ticket"
xcrun stapler staple "$APP_PATH"

echo "→ Verifying signature + Gatekeeper"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
spctl -a -vv "$APP_PATH"

echo "→ Packaging DMG"
hdiutil create \
    -volname "Moor $VERSION" \
    -srcfolder "$APP_PATH" \
    -ov -format UDZO \
    "$DMG_PATH"

echo ""
echo "✓ Built $DMG_PATH"
echo "  sha256: $(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
