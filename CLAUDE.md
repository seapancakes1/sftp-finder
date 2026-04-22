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

- **Current phase:** Phase 6 (FTP + FTPS) complete — `SFTPClient` protocol renamed to `RemoteFileClient`; `RemoteFileClientFactory` is the single dispatch point from `NetworkProtocol` to a concrete client; libcurl-backed `FTPClientCurl` actor covers FTP and FTPS with port-based TLS mode (990 → implicit, else → explicit AUTH TLS); private-key auth gated to SFTP in the form; curl error codes mapped to `NSFileProviderError` by numeric `CURLcode`. 60 MoorCore tests pass (15 new: 10 `FTPListParserTests`, 5 `RemoteFileClientFactoryTests`). End-to-end docker smoke testing still TODO (see plan at `~/.claude/plans/`). Previous Phase 5: host-key TOFU, known-hosts store, retry with exponential backoff, pooled client eviction.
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
