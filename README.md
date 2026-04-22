# Moor

Moor is a native macOS app that makes SFTP and FTP servers appear as folders in Finder — the way iCloud Drive does. Add a server once and drag files to it from anywhere on your Mac.

**Status:** Phase 5 (Hardening) — end of the implementation plan in `PROJECT_PROMPT.md`. All five phases complete; the app is feature-complete for v1 and ready for distribution work (notarization, code signing certificate, App Store / direct distribution decisions).

## What it does

- Saved SFTP/FTP servers appear under **Locations → Moor** in Finder, each as a subfolder named with the connection's nickname.
- Files materialize on demand: Finder shows the remote listing, downloads a file the moment you open it, and re-uploads when you save.
- Drag-in from anywhere on the Mac uploads to the server.
- Credentials live exclusively in Keychain; the connection list and trusted host keys are Keychain-backed too (the File Provider extension's sandbox blocks filesystem reads from the App Group container root, so we use Keychain as the only cross-process channel).
- Menu bar extra with per-server status, onboarding on first launch, notifications, and a "Show in Moor" action in Finder's right-click menu on any Moor item.

## Architecture

Three Xcode targets, all generated from `project.yml` via [xcodegen](https://github.com/yonaskolb/XcodeGen):

```
Moor/                       — main SwiftUI app (Dock + menu bar extra)
FileProviderExtension/      — NSFileProviderReplicatedExtension
MoorCore/                   — shared framework (models, services, SFTP client)
```

A single `NSFileProviderDomain` hosts all saved servers. The extension's root enumeration returns a virtual folder per connection; drilling into one routes SFTP operations to a pooled [Citadel](https://github.com/orlandos-nl/Citadel) SSH client keyed by connection UUID.

**Item identifier scheme** (path-based):

```
.rootContainer                   → Moor root (list of server folders)
"server:<UUID>"                  → that server's root
"item:<UUID>:/absolute/path"     → a specific file/folder on that server
```

Rename/move returns a new item identifier (documented pattern; survives macOS's File Provider replication).

**Host key verification.** Trust-on-first-use: first successful connect to a server captures the SHA-256 fingerprint and stores it in Keychain. Later connects (including those driven by the File Provider extension) verify strictly — a mismatch throws `HostKeyMismatchError` and surfaces an Accept-New / Keep-Old alert in the main app. Extension connects with a mismatch fail without UI; the user must resolve in the app.

**Retry.** `Retry.withExponentialBackoff` wraps `SFTPClientCitadel.connect` with 3 attempts at 1s / 2s / 4s. Transient network failures retry; auth failures, host-key mismatches, and DNS resolution failures do not.

## Build

Prerequisites:

- macOS 14.0 Sonoma or newer (macOS 26 for development here)
- Xcode 15+ with Command Line Tools pointing at Xcode, not CLT:
  ```sh
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  ```
- [xcodegen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`

```sh
git clone <this repo>
cd sftp-finder
xcodegen generate
xcodebuild -project Moor.xcodeproj -scheme Moor -configuration Debug \
  -destination 'platform=macOS,arch=arm64' build
```

The generated `Moor.xcodeproj` is gitignored; **`project.yml` is the source of truth**. Re-run `xcodegen generate` after editing it.

## Run

```sh
open ~/Library/Developer/Xcode/DerivedData/Moor-*/Build/Products/Debug/Moor.app
```

On first launch you'll see onboarding with a tip to enable **Cloud Storage** in Finder → Settings → Sidebar — without that system-wide checkbox, macOS hides every File Provider domain (not Moor-specific).

## Test

```sh
xcodebuild -project Moor.xcodeproj -scheme Moor \
  -destination 'platform=macOS,arch=arm64' test
```

Current coverage (45 tests in `MoorCoreTests`):

| Suite | Tests | What it exercises |
|---|---|---|
| `ConnectionStoreTests` | 4 | Keychain-backed connection persistence, cross-instance reads |
| `CredentialVaultTests` | 4 | Password + passphrase round-trips per connection UUID |
| `ItemLocationTests` | 8 | File Provider identifier scheme (moorRoot / serverRoot / file) |
| `KeychainStoreTests` | 4 | Security-framework wrapper |
| `KnownHostStoreTests` | 5 | Host-key trust persistence + forget |
| `NotificationPreferencesTests` | 2 | Per-event toggle persistence |
| `PersistentConnectionManagerTests` | 2 | Actor-based add/update/remove + persistence |
| `RemotePathTests` | 5 | Path ↔ identifier helpers |
| `RetryTests` | 5 | Exponential backoff, permanent vs transient error classification |
| `URLParserTests` | 6 | `sftp://user@host:port/path` + defaults |

## Configuration

`project.yml` holds the build surface:

- **Team ID**: `3VB6MP29FK` — set in `DEVELOPMENT_TEAM`. Replace with your own for distribution.
- **Bundle IDs**: `co.later.Moor` (app), `co.later.Moor.FileProvider` (extension), `co.later.MoorCore` (framework). Rename alongside Team ID.
- **App Group**: `group.3VB6MP29FK.co.later.Moor`.
- **Keychain Access Group**: `3VB6MP29FK.co.later.Moor.shared`.

## Distribution / notarization

Not automated yet. Manual steps for a signed, notarized DMG:

1. In Apple Developer → Certificates, create a **Developer ID Application** certificate (not App Store; not Development).
2. Download + install it into your login Keychain.
3. In `project.yml`, under `settings.base`, change `CODE_SIGN_STYLE` to `Manual` and add:
   ```yaml
   CODE_SIGN_IDENTITY: Developer ID Application: Your Name (3VB6MP29FK)
   PROVISIONING_PROFILE_SPECIFIER: <name of your Developer ID profile>
   ```
4. Build an archive:
   ```sh
   xcodegen generate
   xcodebuild -project Moor.xcodeproj -scheme Moor -configuration Release \
     -archivePath build/Moor.xcarchive archive
   ```
5. Export the app from the archive:
   ```sh
   xcodebuild -exportArchive -archivePath build/Moor.xcarchive \
     -exportPath build/export -exportOptionsPlist ExportOptions.plist
   ```
   where `ExportOptions.plist` sets `method = developer-id`.
6. Notarize:
   ```sh
   xcrun notarytool submit build/export/Moor.app \
     --apple-id you@example.com --team-id 3VB6MP29FK \
     --password "<app-specific password>" --wait
   xcrun stapler staple build/export/Moor.app
   ```
7. Package the stapled `.app` into a DMG (`hdiutil create`) and distribute.

**Before shipping**, also obtain from Apple:
- File Provider production entitlement (`com.apple.developer.file-provider-testing-mode = NO` is already our default; the production capability is enabled per-team by Apple on request).
- Automatic or manual provisioning profiles for the app + extension targets.

## Known limitations

- **Finder sidebar icon scope**: resolved in Phase 4/5 — the extension's `Info.plist` uses `CFBundleIcons > CFBundlePrimaryIcon > CFBundleSymbolName = sailboat`, which Finder reads specifically for Locations sidebar entries. Top-level `CFBundleIconFile` alone isn't enough.
- **FTP/FTPS**: the protocol picker is wired, persistence works, but the Test Connection button refuses non-SFTP and the extension doesn't route FTP/FTPS. Citadel is SSH only; a future build needs a different client library for pure FTP/FTPS.
- **SSH keys**: Ed25519 + RSA only (covers ~95% of real-world keys). P256/P384/P521 throw `.unsupportedKeyFormat`.
- **Fingerprint format**: our SHA-256 fingerprint is stable for Moor-internal matching but doesn't match `ssh-keygen -lf` output (Citadel / swift-nio-ssh doesn't expose canonical wire-format serialization of `NIOSSHPublicKey` publicly). Known-host pinning works; cross-comparing with `ssh-keygen` does not.
- **Strict concurrency**: set to `minimal` (the Swift 5.9 default). Apple's File Provider Obj-C API has unannotated `@escaping` completion handlers that trip `complete` mode throughout the extension with unresolvable warnings. Revisit with a Swift 6 migration once FileProvider ships proper Sendable annotations.

## License

TBD.
