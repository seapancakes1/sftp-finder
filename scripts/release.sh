#!/usr/bin/env bash
# Build, sign, notarize, staple, package, and Sparkle-sign a Moor release.
#
# Usage:
#   ./scripts/release.sh                # reads version from Moor/Info.plist
#   ./scripts/release.sh 1.0.0          # explicit version
#
# Prerequisites (one-time, per machine):
#   1. Install a "Developer ID Application" certificate for team 3VB6MP29FK
#      from https://developer.apple.com/account/resources/certificates
#      into your login Keychain.
#
#   2. Generate an app-specific password at https://appleid.apple.com and
#      store it in Keychain:
#         xcrun notarytool store-credentials moor-notary \
#             --apple-id you@example.com \
#             --team-id 3VB6MP29FK \
#             --password <app-specific-password>
#
#   3. Install toolchain:
#         brew install xcodegen create-dmg
#
#   4. Sparkle's `sign_update` and `generate_keys` binaries ship inside the
#      Sparkle SPM artifact bundle; this script auto-discovers them under
#      ~/Library/Developer/Xcode/DerivedData/Moor-*/SourcePackages/artifacts/sparkle/Sparkle/bin/
#      after the first resolve. Set SPARKLE_BIN_DIR yourself to override.
#
#   5. One-time, generate a Sparkle EdDSA key pair (private key stored in
#      your login Keychain):
#         ~/Library/Developer/Xcode/DerivedData/Moor-*/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys
#      Paste the printed public key into SUPublicEDKey in both project.yml
#      and Moor/Info.plist. (Moor v1.0.0 already has a key baked in — this
#      step is only needed if you rotate it.)
#
#   6. Export env vars:
#         export MOOR_APPLE_ID=you@example.com
#         export MOOR_NOTARY_KEYCHAIN_PROFILE=moor-notary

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

if ! command -v create-dmg >/dev/null 2>&1; then
    echo "✗ create-dmg not found. Install it: brew install create-dmg" >&2
    exit 1
fi

find_sparkle_tool() {
    # Prefer an explicit SPARKLE_BIN_DIR override; otherwise auto-discover
    # the SPM-downloaded copy under DerivedData. If neither exists yet, the
    # archive step below will trigger the download and this will resolve on
    # second invocation.
    local name="$1"
    if [[ -n "${SPARKLE_BIN_DIR:-}" && -x "$SPARKLE_BIN_DIR/$name" ]]; then
        echo "$SPARKLE_BIN_DIR/$name"
        return 0
    fi
    find "$HOME/Library/Developer/Xcode/DerivedData" \
        -path '*Moor*/SourcePackages/artifacts/sparkle/Sparkle/bin/*' \
        -name "$name" -type f 2>/dev/null | head -1
}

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
    -allowProvisioningUpdates \
    archive

echo "→ Exporting Developer ID–signed .app"
xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportPath "$EXPORT_PATH" \
    -exportOptionsPlist ExportOptions.plist \
    -allowProvisioningUpdates


echo "→ Zipping .app for notary submission (notarytool rejects raw .app bundles)"
APP_ZIP="$EXPORT_PATH/Moor.zip"
/usr/bin/ditto -c -k --keepParent "$APP_PATH" "$APP_ZIP"

echo "→ Submitting .app to Apple notary service (this takes 1–5 minutes)"
xcrun notarytool submit "$APP_ZIP" \
    --keychain-profile "$MOOR_NOTARY_KEYCHAIN_PROFILE" \
    --wait
rm -f "$APP_ZIP"

echo "→ Stapling notarization ticket onto the .app"
xcrun stapler staple "$APP_PATH"

# Moor's own File Provider extension (if registered on the build machine)
# continuously decorates files inside the bundle with com.apple.FinderInfo
# and com.apple.fileprovider.fpfs#P xattrs — faster than `xattr -cr` can
# strip them. Side-step this by ditto'ing the stapled bundle to /tmp with
# --noextattr, which gives codesign --strict a clean tree. The stapled
# notarization ticket lives inside the bundle (not in xattrs) so it
# survives the copy.
CLEAN_PATH="/tmp/moor-release-$VERSION/Moor.app"
echo "→ Ditto'ing stapled .app to $CLEAN_PATH (xattr-free — codesign --strict fails otherwise)"
rm -rf "$(dirname "$CLEAN_PATH")"
mkdir -p "$(dirname "$CLEAN_PATH")"
ditto --norsrc --noextattr --noqtn "$APP_PATH" "$CLEAN_PATH"

echo "→ Verifying signature + Gatekeeper (on the clean copy)"
codesign --verify --deep --strict --verbose=2 "$CLEAN_PATH"
spctl -a -vv "$CLEAN_PATH"
xcrun stapler validate "$CLEAN_PATH"

echo "→ Packaging formatted DMG via create-dmg"
# create-dmg builds a proper installer DMG with a window layout, an icon for
# Moor.app on the left, and an "Applications" alias on the right for the
# drag-to-install flow.
create-dmg \
    --volname "Moor $VERSION" \
    --window-pos 200 120 \
    --window-size 540 380 \
    --icon-size 96 \
    --icon "Moor.app" 140 190 \
    --hide-extension "Moor.app" \
    --app-drop-link 400 190 \
    --hdiutil-quiet \
    "$DMG_PATH" \
    "$CLEAN_PATH"

echo "→ Notarizing the DMG itself (so Gatekeeper accepts the download too)"
xcrun notarytool submit "$DMG_PATH" \
    --keychain-profile "$MOOR_NOTARY_KEYCHAIN_PROFILE" \
    --wait
xcrun stapler staple "$DMG_PATH"

echo "→ Signing DMG for Sparkle auto-update"
SIGN_UPDATE="$(find_sparkle_tool sign_update)"
if [[ -z "$SIGN_UPDATE" || ! -x "$SIGN_UPDATE" ]]; then
    echo "✗ Can't locate Sparkle's sign_update binary. Run xcodebuild -resolvePackageDependencies once, or set SPARKLE_BIN_DIR." >&2
    exit 1
fi
SIGNATURE_LINE="$("$SIGN_UPDATE" "$DMG_PATH")"
DMG_LENGTH="$(stat -f%z "$DMG_PATH")"
DMG_SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"

echo ""
echo "✓ Built $DMG_PATH"
echo "  length: $DMG_LENGTH bytes"
echo "  sha256: $DMG_SHA256"
echo ""
echo "---- appcast.xml entry (paste into <channel>…</channel>) -----------------"
cat <<APPCAST
        <item>
            <title>Version $VERSION</title>
            <pubDate>$(date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
            <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
            <description><![CDATA[
                <!-- TODO: release notes for $VERSION -->
            ]]></description>
            <enclosure
                url="https://github.com/michaelboyd0407-hash/sftp-finder/releases/download/v$VERSION/Moor-$VERSION.dmg"
                sparkle:version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Moor/Info.plist)"
                sparkle:shortVersionString="$VERSION"
                length="$DMG_LENGTH"
                type="application/octet-stream"
                $SIGNATURE_LINE />
        </item>
APPCAST
echo "--------------------------------------------------------------------------"
echo ""
echo "Next steps:"
echo "  1. Create a GitHub Release tagged v$VERSION and attach Moor-$VERSION.dmg."
echo "  2. Paste the <item> block above into appcast.xml (inside <channel>)."
echo "  3. Commit + push appcast.xml so the feed URL picks it up."
