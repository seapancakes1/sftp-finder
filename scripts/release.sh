#!/usr/bin/env bash
# Builds a Moor release: archive, Developer ID export, notarize and staple
# the app, draw the disk-image art, build Moor.dmg, sign, notarize and staple
# it, then Sparkle-sign it and print the appcast entry.
#
# Usage: set -o pipefail; scripts/release.sh
#   The version and build number come from project.yml (via Info.plist).
#   Output: build/Moor.dmg (no version in the name; the GitHub release tag
#   carries it).
#
# One-time setup on the build Mac:
#   - A "Developer ID Application" certificate for team 3VB6MP29FK in the
#     login Keychain.
#   - Notary credentials:
#       xcrun notarytool store-credentials moor-notary --apple-id YOU \
#           --team-id 3VB6MP29FK --password APP-SPECIFIC-PASSWORD
#     (another profile name works with MOOR_NOTARY_KEYCHAIN_PROFILE=NAME).
#   - xcodegen and dmgbuild (pipx install dmgbuild).
#   - Sparkle's EdDSA private key in the Keychain (generate_keys, once; its
#     public half is SUPublicEDKey in project.yml).
#
# Everything is built in ~/Library/Caches/moor-release, outside ~/Documents:
# iCloud Drive and Moor's own File Provider tag files there with extended
# attributes, which break strict signature checks.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

PROFILE="${MOOR_NOTARY_KEYCHAIN_PROFILE:-moor-notary}"
DMGBUILD="${DMGBUILD:-$(command -v dmgbuild || echo "$HOME/.local/bin/dmgbuild")}"
WORK="${MOOR_RELEASE_DIR:-$HOME/Library/Caches/moor-release}"
ARCHIVE="$WORK/Moor.xcarchive"
EXPORT="$WORK/export"
STAGE="$WORK/stage"
APP="$STAGE/Moor.app"
ART="$WORK/art"
DMG="$WORK/Moor.dmg"
LOG="$WORK/build.log"

[[ -x "$DMGBUILD" ]] || { echo "✗ dmgbuild not found (pipx install dmgbuild)" >&2; exit 1; }

rm -rf "$WORK"
mkdir -p "$WORK" "$STAGE" build

echo "→ Regenerating project"
xcodegen generate >/dev/null
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Moor/Info.plist)"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Moor/Info.plist)"
echo "  Moor $VERSION ($BUILD)"

echo "→ Archiving (log: $LOG)"
if ! xcodebuild -project Moor.xcodeproj -scheme Moor -configuration Release \
        -archivePath "$ARCHIVE" -destination 'generic/platform=macOS' \
        -allowProvisioningUpdates archive >"$LOG" 2>&1; then
    grep -E "error:|\*\* " "$LOG" | tail -20
    exit 1
fi

echo "→ Exporting the Developer ID–signed app"
if ! xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT" \
        -exportOptionsPlist ExportOptions.plist -allowProvisioningUpdates >>"$LOG" 2>&1; then
    tail -20 "$LOG"
    exit 1
fi
ditto --norsrc --noextattr --noqtn "$EXPORT/Moor.app" "$APP"
codesign --verify --deep --strict "$APP"

echo "→ Notarizing the app (a few minutes)"
ditto -c -k --keepParent "$APP" "$WORK/Moor-app.zip"
xcrun notarytool submit "$WORK/Moor-app.zip" --keychain-profile "$PROFILE" --wait | tee -a "$LOG" | grep -E "status:|id:" | tail -2
xcrun stapler staple "$APP" >/dev/null
xcrun stapler validate "$APP"
spctl --assess --type execute "$APP"

echo "→ Drawing the disk image background"
swift scripts/dmg/background.swift "$ART"

echo "→ Building Moor.dmg"
"$DMGBUILD" -s scripts/dmg/settings.py -D app="$APP" -D background="$ART/background.png" Moor "$DMG" >>"$LOG" 2>&1

# Sign the disk image with the certificate that signed the app (the Keychain
# can hold two identities with the same name, so pick it by hash).
codesign -d --extract-certificates="$WORK/cert." "$APP" 2>/dev/null
IDENTITY="$(shasum -a 1 "$WORK/cert.0" | awk '{print toupper($1)}')"
codesign --sign "$IDENTITY" --timestamp "$DMG"
codesign --verify --strict "$DMG"

echo "→ Notarizing Moor.dmg"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait | tee -a "$LOG" | grep -E "status:|id:" | tail -2
xcrun stapler staple "$DMG" >/dev/null
xcrun stapler validate "$DMG"
spctl --assess --type open --context context:primary-signature "$DMG"

echo "→ Signing for Sparkle"
SIGN_UPDATE="${SPARKLE_BIN_DIR:+$SPARKLE_BIN_DIR/sign_update}"
if [[ -z "$SIGN_UPDATE" || ! -x "$SIGN_UPDATE" ]]; then
    SIGN_UPDATE="$(find "$HOME/Library/Developer/Xcode/DerivedData" "$HOME/Library/Caches" \
        -path '*artifacts/sparkle/Sparkle/bin/*' -name sign_update -type f 2>/dev/null | head -1)"
fi
[[ -x "$SIGN_UPDATE" ]] || { echo "✗ Sparkle's sign_update not found; set SPARKLE_BIN_DIR" >&2; exit 1; }
SIGNATURE="$("$SIGN_UPDATE" "$DMG")"

cp "$DMG" build/Moor.dmg
SHA256="$(shasum -a 256 build/Moor.dmg | awk '{print $1}')"

echo ""
echo "✓ build/Moor.dmg — Moor $VERSION ($BUILD)"
echo "  sha256: $SHA256"
echo ""
echo "appcast.xml <item>:"
cat <<APPCAST
        <item>
            <title>Moor $VERSION</title>
            <pubDate>$(date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
            <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
            <enclosure
                url="https://github.com/seapancakes1/sftp-finder/releases/download/v$VERSION/Moor.dmg"
                sparkle:version="$BUILD"
                sparkle:shortVersionString="$VERSION"
                type="application/octet-stream"
                $SIGNATURE />
        </item>
APPCAST
