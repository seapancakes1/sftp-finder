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

- **Current phase:** Phase 4 (Polish) complete — menu bar extra, first-launch onboarding, per-connection status indicators, human-readable errors, four notification types with preferences, Settings scene, dual-mode (dock + menu bar) activation, "Show in Moor" Finder right-click action, `moor://` URL scheme. Phase 5 (Hardening) pending.
- **App name:** Moor
- **Team ID:** 3VB6MP29FK
- **Min macOS target:** 14.0 Sonoma (bumped from 13.0 Ventura — Citadel 0.12.1 requires 14.0)
- **SFTP library:** Citadel 0.12.1 (to be wired in Phase 2)
- **Project generator:** xcodegen — source of truth is `project.yml`; run `xcodegen generate` after editing. `Moor.xcodeproj` is gitignored.

## Session Protocol

1. On session start, read this file and PROJECT_PROMPT.md if current phase is unclear
2. Confirm current phase with user before making changes
3. Update the "Current phase" line in this file when a phase completes
