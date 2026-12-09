# Moor

Moor puts your SFTP and FTP servers in Finder, the way iCloud Drive does. Add a server once and it shows up under **Locations** as a folder: browse it, drag files in and out, and save to it from any app.

## Install

Download **[Moor.dmg](https://github.com/seapancakes1/sftp-finder/releases/latest/download/Moor.dmg)**, open it, and drag Moor into Applications. Or with Homebrew:

```sh
brew install --cask seapancakes1/moor/moor
```

Moor needs macOS 15 Sequoia or newer. It's signed with a Developer ID and notarized by Apple, and it updates itself.

## What it does

- **Servers in Finder.** SFTP, FTP and FTPS servers appear under **Locations → Moor**, one folder per server. Each can also get a Finder location of its own.
- **Nothing downloads until you use it.** Browsing fetches names, sizes and dates only. A file downloads when you open it, preview it, or drag it somewhere.
- **Saves go back to the server.** Edit in any app and Moor uploads the change. A file that changed on both sides becomes a conflict copy instead of being overwritten, and an interrupted upload never leaves the server's copy half-written.
- **Always current.** Moor keeps checking the folders you've opened, faster while you're working in them, so changes made on the server appear within seconds. It keeps working with the app closed.
- **Honest when it can't connect.** When a server is offline or rejects your sign-in, its folder shows a badge, and Moor locks what it can no longer vouch for instead of showing stale files. Control-click the folder for **Try Connecting Now**, **Sign In…** or **Server Status…**.
- **Private by design.** Passwords and SSH keys (Ed25519, RSA and ECDSA) live in your Keychain. Host keys are pinned the first time you connect, and Moor stops if a server's key changes.
- **Minecraft tools** (optional plugin): recognizes Minecraft server folders, finds client-only mods that would crash a server, installs Modrinth `.mrpack` modpacks, and backs up before it changes anything.

On first launch, check that **Finder → Settings → Sidebar → Cloud Storage** is on. Without it, macOS hides every cloud location, Moor's included.

## Build

Needs Xcode (26 is used here) and [xcodegen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). `project.yml` is the source of truth; the generated `Moor.xcodeproj` is gitignored.

```sh
xcodegen generate
xcodebuild -project Moor.xcodeproj -scheme Moor -configuration Debug build
```

The File Provider extension only loads from a properly signed copy in `/Applications`, so test Finder behavior with `scripts/dev-install.sh`, which builds a Developer ID copy and installs it.

## Layout

```
Moor/                     the app: connection list, settings, menu bar, CLI (Moor --cli …)
FileProviderExtension/    the Finder integration (a thin adapter over the sync engine)
FileProviderUIExtension/  Sign In and Server Status windows shown inside Finder
MoorCore/                 shared framework: SFTP/FTP clients, sync engine, Keychain, models
MoorMinecraft/            the Minecraft plugin
```

The sync engine in `MoorCore/Sync/` knows nothing about File Provider: it keeps a per-server SQLite index, polls the folders Finder has open, and turns server changes into Finder updates. It's tested against an in-memory fake server.

## Test

```sh
scripts/test-sftp-server.sh   # local sshd on 127.0.0.1:2222
scripts/test-ftp-server.sh    # local FTP on 2121 (FTPS 2122)
xcodebuild test -project Moor.xcodeproj -scheme Moor -destination 'platform=macOS'
```

Integration tests read the servers' settings from `TEST_RUNNER_MOOR_TEST_*` environment variables (each server script prints them with `env`). `scripts/e2e/e2e.py` drives a real Finder location against the local sshd, including offline, sign-in and crash drills.

## Release

```sh
set -o pipefail; scripts/release.sh
```

Builds, notarizes and staples the app, draws the disk image background (`scripts/dmg/background.swift`), builds `build/Moor.dmg` with [dmgbuild](https://github.com/dmgbuild/dmgbuild), notarizes and staples that too, and prints the Sparkle appcast entry. One-time setup is described at the top of the script: a Developer ID Application certificate, a `notarytool` keychain profile and Sparkle's signing key.

To publish: paste the entry into [`appcast.xml`](appcast.xml) (Moor checks it on `master` for updates), push, upload `Moor.dmg` to a GitHub release tagged `v<version>`, and update the cask in [seapancakes1/homebrew-moor](https://github.com/seapancakes1/homebrew-moor).

## License

MIT — see [`LICENSE`](LICENSE).
