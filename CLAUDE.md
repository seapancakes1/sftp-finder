# Project Context

Native macOS SFTP/FTP app with Finder integration via File Provider Extension.

**Full specification:** See PROJECT_PROMPT.md (read this first)

## Working Principles

- Work through phases sequentially. Stop for review between phases.
- Use plan mode for architectural decisions (targets, entitlements, dependencies).
- Verify library choices against current sources before adopting.
- Do not fabricate technical details. Flag uncertainty with TODO comments.
- Prefer Swift Concurrency over completion handlers.
- No force unwraps in production code paths.

## Project State

- **Current phase:** Minecraft Plugin phase **M3 (Modrinth modpack drag-and-drop)** complete — dropping a `.mrpack` file onto `ConnectionDetailView` surfaces a preview sheet (pack name / MC version / loader / install+skip+override counts), then on confirm downloads each server-required/optional mod from the index's `downloads[0]`, SHA512-verifies it, and uploads to the server via the shared `RemoteFileClient`. `overrides/` copied first, then `server-overrides/` (overwrites); `client-overrides/` ignored. 4-way concurrent download→upload pipelines via `TaskGroup`. New `MoorCore` protocol `ConnectionDropHandler` + `ConnectionDropAction` closed-universe sum type; `MoorPluginRegistry.connectionDropHandlers()`. New `MoorMinecraft/Modpack/`: `ModrinthIndex` (Codable with path-traversal rejection + `Loader` derivation), `MRPackReader` (ZIPFoundation read), `MRPackError`, `PathSanitizer`, `HashVerifier` (streaming SHA-512), `ModpackInstaller` (actor), `ModpackDropHandler`. App-side sheet: `ModpackInstallModel` + `ModpackInstallSheet` (preview → installing → done phases, per-failure list). `ConnectionDetailView` gains `.onDrop(of: [.fileURL])` with tinted overlay. `MoorMinecraftPlugin` now conforms to 5 plugin protocols (presets + detection + detail section + bulk-modify guard + drop handler). **ModrinthClient deferred to M4** — install works entirely from the `.mrpack`'s embedded direct URLs. 93 MoorCoreTests + 65 MoorMinecraftTests pass (35 new: `PathSanitizerTests`, `HashVerifierTests`, `ModrinthIndexTests`, `MRPackReaderTests`, `ModpackInstallerTests`). Zero build warnings. Only scope-reduced features from spec's v1.2: plain-zip-of-jars + folder drop + Finder-mount drop all deferred until M4 (they need client-only detection). Plan at `~/.claude/plans/m3-modrinth-modpack-drag-drop.md`. Previous M2: see earlier CLAUDE.md / git log.

- **Previous phase:** M2 (Smart Folder Recognition + delete flow) complete. New plugin protocols in `MoorCore/Plugins/`: `ServerTypeDetector`, `ConnectionDetailSectionProvider`, `BulkModifyGuardProvider`/`ProtectedPath`, plus `PluginStateStore` and `ProtectedPathRegistry` (both App Group UserDefaults-backed, cross-process) and `ProtectedPathMatcher` (pure path-match). ZIPFoundation 0.9.20 added as SPM dep (used by `MoorMinecraft` only) for local-zip backups. `MoorMinecraftPlugin` now implements all three new protocols — `MinecraftServerTypeDetector` runs the `mods/ + plugins/ + eula.txt` heuristic (≥2 signals), sub-classifies engine (Fabric/Forge/NeoForge/Paper/Spigot/Vanilla), persists `MinecraftDetection` to `PluginStateStore`, and declares protected paths (`world/`, `world_nether/`, `world_the_end/`, `config/`) into `ProtectedPathRegistry`. UI: server-type badge in `ConnectionDetailView` title + `ConnectionSidebar` ConnectionRow, "Quick Access" GroupBox renders one button per detected folder (reveals via `DomainManager.userVisibleURL(connectionID:path:)`). `ConnectionListViewModel.detectServerTypes(for:)` runs post Test-Connection success; `detectionVersion` @Published bumps trigger UI refresh. **Full delete-guard flow**: `FileProviderExtension.deleteItem` consults `ProtectedPathRegistry` + `PluginEnabledStore`, rejects protected deletes with `NSFileProviderError.cannotSynchronize` + localized description, and fires `NSWorkspace.shared.open(moor://delete-request?server=&path=&reason=)`. `MoorApp.handleIncomingURL` handles the new host; `DeleteRemoteFolderSheet` + `DeleteRemoteFolderModel` show file count + size (via `RemoteFolderWalker`), "Back up first" checkbox (via `RemoteFolderBackup` → ZIPFoundation → `~/Downloads/<nickname>-<folder>-<ISO8601>.zip`), and typed-confirmation (`delete <humanName>`). Removing a connection clears `PluginStateStore` + `ProtectedPathRegistry` for that ID. 93 MoorCoreTests + 30 MoorMinecraftTests pass (38 new: `PluginStateStoreTests`, `ProtectedPathMatcherTests`, `ProtectedPathRegistryTests`, `EngineClassifierTests`, `MinecraftServerTypeDetectorTests`). Zero build warnings. Extension links only MoorCore — `MoorMinecraft` stays app-only. Plan at `~/.claude/plans/m2-smart-folder-recognition.md`. Previous M1: plugin seam + presets; see earlier CLAUDE.md history. Previous Phase 6 (core FTP/FTPS): see git log for RemoteFileClient/libcurl/FTP tests.
- **App name:** Moor
- **Team ID:** 3VB6MP29FK
- **Min macOS target:** 14.0 Sonoma (bumped from 13.0 Ventura — Citadel 0.12.1 requires 14.0)
- **SFTP library:** Citadel 0.12.1
- **FTP/FTPS library:** libcurl via local SPM package at `Vendor/CLibcurl/` — currently a `systemLibrary` target against `/usr/lib/libcurl.4.dylib` + a C shim providing typed `curl_easy_setopt` wrappers. Swift can't call libcurl's variadic setopt directly. TODO to swap to vendored xcframework (e.g. `greatfire/curl-apple`) for CVE / TLS-backend / ABI stability — one-file change in `Vendor/CLibcurl/Package.swift`; Swift wrappers in `MoorCore/Services/Curl/` don't care where libcurl comes from.
- **Project generator:** xcodegen — source of truth is `project.yml`; run `xcodegen generate` after editing. `Moor.xcodeproj` is gitignored.

## Session Protocol

1. On session start, read this file and PROJECT_PROMPT.md if current phase is unclear
2. Confirm current phase with user before making changes
3. Update the "Current phase" line in this file when a phase completes
