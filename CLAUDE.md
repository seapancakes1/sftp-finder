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

- **Current phase:** Phase 5 (Hardening) complete — host key verification with TOFU + mismatch alert, known-hosts store in shared Keychain, Trusted Hosts settings tab, retry with exponential backoff, transient-only retry filtering (auth/mismatch/DNS never retry), pooled client eviction on transient connection errors, Finder sidebar icon fix via `CFBundleIcons>CFBundlePrimaryIcon>CFBundleSymbolName`, README with architecture/build/test/notarization. 45 MoorCore tests pass. v1 feature-complete; awaiting distribution-workflow work (Developer ID cert, notarization run).
- **App name:** Moor
- **Team ID:** 3VB6MP29FK
- **Min macOS target:** 14.0 Sonoma (bumped from 13.0 Ventura — Citadel 0.12.1 requires 14.0)
- **SFTP library:** Citadel 0.12.1 (to be wired in Phase 2)
- **Project generator:** xcodegen — source of truth is `project.yml`; run `xcodegen generate` after editing. `Moor.xcodeproj` is gitignored.

## Session Protocol

1. On session start, read this file and PROJECT_PROMPT.md if current phase is unclear
2. Confirm current phase with user before making changes
3. Update the "Current phase" line in this file when a phase completes
