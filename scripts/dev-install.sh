#!/usr/bin/env bash
# Builds Moor signed with the team's Developer ID certificate (no
# notarization, since the build never leaves this Mac) and installs it to
# /Applications, for end-to-end testing of the File Provider extension.
#
# File Provider only loads properly signed extensions, and two installed
# copies of the same extension confuse pluginkit, so testing has to go
# through /Applications.
#
# Usage: scripts/dev-install.sh [--no-launch]
#   The first run backs up the installed Moor.app to
#   build/backup/Moor-<version>.app.
#   Moor is launched hidden and without taking focus (open -g -j).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

LAUNCH=1
[[ "${1:-}" == "--no-launch" ]] && LAUNCH=0

# Outside the repo: ~/Documents may be synced by iCloud Drive, which tags
# fresh build output with Finder info and breaks strict signature checks.
DEV_DIR="${MOOR_DEV_BUILD_DIR:-$HOME/Library/Caches/moor-dev}"
ARCHIVE_PATH="$DEV_DIR/Moor.xcarchive"
EXPORT_PATH="$DEV_DIR/export"
INSTALLED="/Applications/Moor.app"
LOG="$DEV_DIR/build.log"

mkdir -p "$DEV_DIR" build/backup
rm -rf "$ARCHIVE_PATH" "$EXPORT_PATH"

echo "→ Regenerating project"
xcodegen generate >/dev/null

echo "→ Archiving (log: $LOG)"
if ! xcodebuild -project Moor.xcodeproj -scheme Moor -configuration Release \
        -archivePath "$ARCHIVE_PATH" -destination 'generic/platform=macOS' \
        -allowProvisioningUpdates archive >"$LOG" 2>&1; then
    grep -E "error:|\*\* " "$LOG" | tail -20
    exit 1
fi

echo "→ Exporting Developer ID–signed app"
if ! xcodebuild -exportArchive -archivePath "$ARCHIVE_PATH" -exportPath "$EXPORT_PATH" \
        -exportOptionsPlist ExportOptions.plist -allowProvisioningUpdates >>"$LOG" 2>&1; then
    tail -20 "$LOG"
    exit 1
fi
codesign --verify --deep --strict "$EXPORT_PATH/Moor.app"

if [[ -d "$INSTALLED" ]]; then
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INSTALLED/Contents/Info.plist" 2>/dev/null || echo unknown)"
    BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$INSTALLED/Contents/Info.plist" 2>/dev/null || echo 0)"
    BACKUP="build/backup/Moor-$VERSION-$BUILD.app"
    if [[ ! -d "$BACKUP" ]]; then
        echo "→ Backing up installed Moor $VERSION ($BUILD) to $BACKUP"
        ditto "$INSTALLED" "$BACKUP"
    fi
fi

echo "→ Stopping Moor and its extension"
# The background agent is KeepAlive: killed, launchd restarts it at once, and
# one that starts while the app is being copied crashes in sandbox setup
# ("Moor quit unexpectedly"). Unload it first; the app loads it again when it
# launches (BackgroundUpdates.enableOnFirstLaunch registers on every launch).
AGENT="gui/$(id -u)/io.moor.Moor.watchdog"
if launchctl print "$AGENT" >/dev/null 2>&1; then
    launchctl bootout "$AGENT" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do launchctl print "$AGENT" >/dev/null 2>&1 || break; sleep 0.5; done
    if [[ "$LAUNCH" != 1 ]]; then
        echo "  (background updates stay off until Moor is next opened)"
    fi
fi
osascript -e 'tell application id "io.moor.Moor" to quit' >/dev/null 2>&1 || true
for _ in 1 2 3 4 5; do pgrep -x Moor >/dev/null || break; sleep 1; done
pkill -x Moor 2>/dev/null || true
pkill -f "Moor.app/Contents/PlugIns/FileProviderExtension.appex" 2>/dev/null || true

echo "→ Installing to $INSTALLED"
rm -rf "$INSTALLED"
ditto "$EXPORT_PATH/Moor.app" "$INSTALLED"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALLED"
pluginkit -a "$INSTALLED/Contents/PlugIns/FileProviderExtension.appex" || true

if [[ "$LAUNCH" == 1 ]]; then
    echo "→ Launching hidden (no focus)"
    open -g -j "$INSTALLED"
fi
echo "✓ Installed $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INSTALLED/Contents/Info.plist") ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$INSTALLED/Contents/Info.plist"))"
