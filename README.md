# Moor

Moor is a native macOS app that makes SFTP and FTP servers appear as folders in Finder — the way iCloud Drive does. Add a server once and drag files to it from anywhere on your Mac.

**Status:** v1.0.0 — released. Feature-complete through M6 (Polish + RestartAdvisory) with M7 plugin-parity work in progress on `master`. Developer ID–signed, notarized, and distributed via a [Homebrew tap](https://github.com/seapancakes1/homebrew-moor) plus direct DMG download on [GitHub Releases](https://github.com/seapancakes1/sftp-finder/releases).

## Install

```sh
brew install --cask seapancakes1/moor/moor
```

Or download [Moor-1.0.0.dmg](https://github.com/seapancakes1/sftp-finder/releases/latest) directly, drag `Moor.app` into `/Applications`, and launch. macOS 14.0 Sonoma or newer. Updates land automatically via [Sparkle](https://sparkle-project.org) after the first launch.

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

Current coverage: **108 tests in `MoorCoreTests` + 334 tests in `MoorMinecraftTests`** covering Keychain-backed persistence, File Provider identifier scheme, host-key trust, exponential-backoff retry, URL parsing, path sanitization, Minecraft detection/classification, Modrinth client, modpack install, restart advisory, backup rotation, and more. Run with `xcodebuild … test` (see below).

## Configuration

`project.yml` holds the build surface:

- **Team ID**: `3VB6MP29FK` — set in `DEVELOPMENT_TEAM`. Replace with your own for distribution.
- **Bundle IDs**: `io.moor.Moor` (app), `io.moor.Moor.FileProvider` (extension), `io.moor.MoorCore` (framework). Rename alongside Team ID.
- **App Group**: `group.3VB6MP29FK.io.moor.Moor`.
- **Keychain Access Group**: `3VB6MP29FK.io.moor.Moor.shared`.

## Distribution / notarization

Automated via `scripts/release.sh` — one command takes the repo from source to a stapled, notarized DMG.

**One-time setup per machine:**

1. From Apple Developer → Certificates, create a **Developer ID Application** certificate for team `3VB6MP29FK` and install it into your login Keychain.
2. Generate an app-specific password at <https://appleid.apple.com> and store it in Keychain:
   ```sh
   xcrun notarytool store-credentials moor-notary \
     --apple-id you@example.com --team-id 3VB6MP29FK \
     --password <app-specific-password>
   ```
3. Export the env vars the script expects:
   ```sh
   export MOOR_APPLE_ID=you@example.com
   export MOOR_NOTARY_KEYCHAIN_PROFILE=moor-notary
   ```

**Release cut:**

```sh
brew install create-dmg                 # one-time; for formatted DMGs
./scripts/release.sh 1.0.0
# → build/Moor-1.0.0.dmg (notarized, stapled, Sparkle-signed)
```

The script runs `xcodegen generate` → `xcodebuild archive` → `xcodebuild -exportArchive` (with [`ExportOptions.plist`](ExportOptions.plist), `method=developer-id`, `signingStyle=automatic`) → `notarytool submit --wait` → `stapler staple` → `create-dmg` (formatted DMG with a proper window layout and drag-to-Applications target) → notarize + staple the DMG → Sparkle `sign_update` → print an appcast entry ready to paste into [`appcast.xml`](appcast.xml). Signing uses `CODE_SIGN_STYLE: Automatic` from [`project.yml`](project.yml); flip it to `Manual` and add `CODE_SIGN_IDENTITY` + `PROVISIONING_PROFILE_SPECIFIER` if auto-signing can't pick the right cert.

**Auto-update:** Moor ships with [Sparkle 2](https://sparkle-project.org). On launch the updater pulls [`appcast.xml`](appcast.xml) from this repo's `master` branch (`SUFeedURL` in [`Moor/Info.plist`](Moor/Info.plist)) and verifies every download against the `SUPublicEDKey` baked into the bundle. The private half of that EdDSA keypair lives in your login Keychain — generated by `generate_keys` (ships inside the Sparkle SPM artifacts at `~/Library/Developer/Xcode/DerivedData/Moor-*/SourcePackages/artifacts/sparkle/Sparkle/bin/`). For each new release, append the `<item>` block printed by `release.sh` to the `<channel>` in `appcast.xml`, commit + push, then publish the DMG as a GitHub Release asset under the matching `v<version>` tag.

**Before shipping to real users**, also obtain from Apple:
- File Provider production entitlement (`com.apple.developer.file-provider-testing-mode = NO` is already the default; the production capability is enabled per-team by Apple on request).
- Automatic or manual provisioning profiles for the app + extension targets.

## Known limitations

- **Finder sidebar icon scope**: resolved in Phase 4/5 — the extension's `Info.plist` uses `CFBundleIcons > CFBundlePrimaryIcon > CFBundleSymbolName = sailboat`, which Finder reads specifically for Locations sidebar entries. Top-level `CFBundleIconFile` alone isn't enough.
- **FTP/FTPS**: the protocol picker is wired, persistence works, but the Test Connection button refuses non-SFTP and the extension doesn't route FTP/FTPS. Citadel is SSH only; a future build needs a different client library for pure FTP/FTPS.
- **SSH keys**: Ed25519 + RSA only (covers ~95% of real-world keys). P256/P384/P521 throw `.unsupportedKeyFormat`.
- **Fingerprint format**: our SHA-256 fingerprint is stable for Moor-internal matching but doesn't match `ssh-keygen -lf` output (Citadel / swift-nio-ssh doesn't expose canonical wire-format serialization of `NIOSSHPublicKey` publicly). Known-host pinning works; cross-comparing with `ssh-keygen` does not.
- **Strict concurrency**: set to `minimal` (the Swift 5.9 default). Apple's File Provider Obj-C API has unannotated `@escaping` completion handlers that trip `complete` mode throughout the extension with unresolvable warnings. Revisit with a Swift 6 migration once FileProvider ships proper Sendable annotations.

## License

MIT — see [`LICENSE`](LICENSE).
