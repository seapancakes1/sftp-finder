#!/usr/bin/env bash
# Build, sign, notarize, staple, package (PKG), and Sparkle-sign a Moor release.
#
# Usage:
#   ./scripts/release.sh                # reads version from Moor/Info.plist
#   ./scripts/release.sh 1.0.0          # explicit version
#
# Prerequisites (one-time, per machine):
#   1. TWO certificates are needed, both from https://developer.apple.com/account/resources/certificates :
#        • "Developer ID Application" — signs Moor.app (the app bundle itself).
#        • "Developer ID Installer"   — signs Moor-<version>.pkg (the installer).
#      Both must be for team 3VB6MP29FK and installed in your login Keychain.
#      Verify with:
#        security find-identity -v | grep "Developer ID"
#
#   2. Generate an app-specific password at https://appleid.apple.com and
#      store it in Keychain:
#         xcrun notarytool store-credentials moor-notary \
#             --apple-id you@example.com \
#             --team-id 3VB6MP29FK \
#             --password <app-specific-password>
#
#   3. Install toolchain:
#         brew install xcodegen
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
#
# Why PKG instead of DMG:
#   notarized DMGs can keep a com.apple.quarantine xattr even after first
#   launch, which on macOS 26 prevents the File Provider extension from
#   spawning (ExtensionKit error 2). PKGs install via Installer.app, which
#   deposits files into /Applications without leaving the quarantine flag.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

VERSION="${1:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Moor/Info.plist)}"
BUILD_DIR="build"
ARCHIVE_PATH="$BUILD_DIR/Moor-$VERSION.xcarchive"
EXPORT_PATH="$BUILD_DIR/export-$VERSION"
APP_PATH="$EXPORT_PATH/Moor.app"
PKG_PATH="$BUILD_DIR/Moor-$VERSION.pkg"

: "${MOOR_APPLE_ID:?set MOOR_APPLE_ID to your Apple ID email}"
: "${MOOR_NOTARY_KEYCHAIN_PROFILE:?run 'xcrun notarytool store-credentials' then export MOOR_NOTARY_KEYCHAIN_PROFILE}"

# Auto-detect the Developer ID Installer identity. Override with
# INSTALLER_IDENTITY=… if you have multiple and want to pick explicitly.
if [[ -z "${INSTALLER_IDENTITY:-}" ]]; then
    INSTALLER_IDENTITY="$(security find-identity -v | awk -F'"' '/Developer ID Installer/ {print $2; exit}')"
fi
if [[ -z "$INSTALLER_IDENTITY" ]]; then
    echo "✗ No 'Developer ID Installer' certificate found in Keychain." >&2
    echo "  Create one at https://developer.apple.com/account/resources/certificates" >&2
    echo "  (it's a separate cert type from 'Developer ID Application')." >&2
    exit 1
fi
echo "→ Using installer identity: $INSTALLER_IDENTITY"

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

echo "→ Building signed component .pkg with pkgbuild"
# pkgbuild --component makes a single-component flat installer that drops
# Moor.app into /Applications on install. --identifier becomes the BOM
# receipt id the brew cask's `uninstall pkgutil:` stanza targets.
pkgbuild \
    --component "$CLEAN_PATH" \
    --identifier io.moor.Moor \
    --version "$VERSION" \
    --install-location /Applications \
    --sign "$INSTALLER_IDENTITY" \
    "$PKG_PATH"

echo "→ Verifying pkg signature"
pkgutil --check-signature "$PKG_PATH" | head -20

echo "→ Notarizing the .pkg (notarytool accepts pkg directly)"
xcrun notarytool submit "$PKG_PATH" \
    --keychain-profile "$MOOR_NOTARY_KEYCHAIN_PROFILE" \
    --wait

echo "→ Stapling the .pkg"
xcrun stapler staple "$PKG_PATH"
xcrun stapler validate "$PKG_PATH"

echo "→ Signing .pkg for Sparkle auto-update"
SIGN_UPDATE="$(find_sparkle_tool sign_update)"
if [[ -z "$SIGN_UPDATE" || ! -x "$SIGN_UPDATE" ]]; then
    echo "✗ Can't locate Sparkle's sign_update binary. Run xcodebuild -resolvePackageDependencies once, or set SPARKLE_BIN_DIR." >&2
    exit 1
fi
SIGNATURE_LINE="$("$SIGN_UPDATE" "$PKG_PATH")"
PKG_LENGTH="$(stat -f%z "$PKG_PATH")"
PKG_SHA256="$(shasum -a 256 "$PKG_PATH" | awk '{print $1}')"

echo ""
echo "✓ Built $PKG_PATH"
echo "  length: $PKG_LENGTH bytes"
echo "  sha256: $PKG_SHA256"
echo ""
echo "---- appcast.xml entry (paste into <channel>…</channel>) -----------------"
cat <<APPCAST
        <item>
            <title>Version $VERSION</title>
            <pubDate>$(date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
            <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
            <description><![CDATA[
                <!-- TODO: release notes for $VERSION -->
            ]]></description>
            <enclosure
                url="https://github.com/seapancakes1/sftp-finder/releases/download/v$VERSION/Moor-$VERSION.pkg"
                sparkle:version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Moor/Info.plist)"
                sparkle:shortVersionString="$VERSION"
                sparkle:installationType="package"
                type="application/octet-stream"
                $SIGNATURE_LINE />
        </item>
APPCAST
echo "--------------------------------------------------------------------------"
echo ""
echo "Next steps:"
echo "  1. Update the Homebrew cask at seapancakes1/homebrew-moor:"
echo "       version \"$VERSION\""
echo "       sha256 \"$PKG_SHA256\""
echo "  2. Create a GitHub Release tagged v$VERSION and attach Moor-$VERSION.pkg."
echo "  3. Paste the <item> block above into appcast.xml (inside <channel>)."
echo "  4. Commit + push appcast.xml so the feed URL picks it up."
