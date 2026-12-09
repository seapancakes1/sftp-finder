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

# Submits a file, then polls until Apple has an answer. The notary service
# sometimes answers requests with server errors, so a failed submit or
# status check is retried; notarytool's own --wait gives up on the first one.
notarize() {
    local file="$1" id="" status="" attempt
    for attempt in 1 2 3 4 5; do
        id="$(xcrun notarytool submit "$file" --keychain-profile "$PROFILE" --output-format json 2>>"$LOG" \
            | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))' 2>/dev/null || true)"
        [[ -n "$id" ]] && break
        echo "  submit failed (attempt $attempt); retrying in 30 s" >&2
        sleep 30
    done
    [[ -n "$id" ]] || { echo "✗ Couldn't submit $file for notarization" >&2; return 1; }
    echo "  submission $id"
    for attempt in $(seq 1 120); do
        sleep 20
        status="$(xcrun notarytool info "$id" --keychain-profile "$PROFILE" --output-format json 2>>"$LOG" \
            | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))' 2>/dev/null || true)"
        case "$status" in
            Accepted) echo "  accepted"; return 0 ;;
            Invalid|Rejected)
                xcrun notarytool log "$id" --keychain-profile "$PROFILE" >&2 || true
                echo "✗ Notarization $status" >&2
                return 1 ;;
        esac
    done
    echo "✗ Gave up waiting for notarization $id" >&2
    return 1
}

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
notarize "$WORK/Moor-app.zip"
xcrun stapler staple "$APP" >/dev/null
xcrun stapler validate "$APP"
spctl --assess --type execute "$APP"

echo "→ Drawing the disk image background"
# Compiled rather than run with `swift`, whose interpreter sometimes crashes.
swiftc -O scripts/dmg/background.swift -o "$WORK/draw-background"
"$WORK/draw-background" "$ART"

echo "→ Building Moor.dmg"
"$DMGBUILD" -s scripts/dmg/settings.py -D app="$APP" -D background="$ART/background.png" Moor "$DMG" >>"$LOG" 2>&1

# Sign the disk image with the certificate that signed the app (the Keychain
# can hold two identities with the same name, so pick it by hash).
codesign -d --extract-certificates="$WORK/cert." "$APP" 2>/dev/null
IDENTITY="$(shasum -a 1 "$WORK/cert.0" | awk '{print toupper($1)}')"
codesign --sign "$IDENTITY" --timestamp "$DMG"
codesign --verify --strict "$DMG"

echo "→ Notarizing Moor.dmg"
notarize "$DMG"
xcrun stapler staple "$DMG" >/dev/null
xcrun stapler validate "$DMG"
spctl --assess --type open --context context:primary-signature "$DMG"

echo "→ Signing for Sparkle"
SIGN_UPDATE="${SPARKLE_BIN_DIR:+$SPARKLE_BIN_DIR/sign_update}"
if [[ -z "$SIGN_UPDATE" || ! -x "$SIGN_UPDATE" ]]; then
    SIGN_UPDATE="$(find "$HOME/Library/Developer/Xcode/DerivedData" "$HOME/Library/Caches" \
        -path '*artifacts/sparkle/Sparkle/bin/*' -name sign_update -type f -print -quit 2>/dev/null || true)"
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
