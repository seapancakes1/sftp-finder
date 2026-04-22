# macOS SFTP/FTP Finder Integration App — Claude Code Build Prompt

## Project Overview

Build a native macOS application that integrates SFTP, FTP, and FTPS servers directly into Finder using Apple's File Provider framework. The app should feel like iCloud Drive: servers appear as sidebar locations, files materialize on demand, and the experience is indistinguishable from local folders.

The primary user wants to drag files to a remote server without thinking about "FTP" as a concept. Existing tools target power users; this app differentiates on simplicity and ease of use.

**App name:** Placeholder. Propose 3 name options during initial setup (short, memorable, not too technical).

## Core Principles

1. **Finder-first.** The app window is secondary; Finder is the primary interface.
2. **Zero-friction connection.** Paste credentials, connect, drag files. Done.
3. **Invisible complexity.** No protocol dropdowns if it can be auto-detected. No advanced options unless needed.
4. **Native feel.** SwiftUI, system fonts, translucent materials, proper dark mode, keyboard shortcuts match macOS conventions.

## Technical Requirements

### Platform

- Minimum macOS: 13.0 Ventura (for File Provider replicated API improvements and SwiftUI maturity)
- Target latest stable macOS (verify current version before starting)
- Swift 5.9+, SwiftUI primary, AppKit bridges where needed
- Universal binary (Apple Silicon plus Intel)
- Code signed and notarization-ready (scaffold entitlements properly)

### Architecture

Three targets in a single Xcode project:

1. **Main App** (SwiftUI): Connection management, settings, activity log
2. **File Provider Extension** (`NSFileProviderReplicatedExtension`): Handles Finder integration
3. **Shared Framework**: SFTP/FTP client logic, credential management, data models

### Required Entitlements

- File Provider (app and extension)
- Keychain Sharing (app and extension share credentials via access group)
- App Groups (for shared container between app and extension)
- Outgoing Network Connections
- Hardened Runtime enabled

### Libraries (verify current recommendations before adopting)

- **SFTP:** Start with `Citadel` (pure Swift SSH/SFTP, actively maintained, SPM compatible). Confirm it still supports current macOS SDKs. Fallback: `NMSSH` (Obj-C wrapper around libssh2).
- **FTP/FTPS:** Build minimal client using `libcurl` via an SPM wrapper, or raw URLSession for passive FTP. Research the best current approach.
- **Keychain:** Use `KeychainAccess` SPM package OR native Security framework (either is fine, keep dependencies minimal).
- **No other dependencies** unless strictly necessary.

**Before installing any library, verify it is actively maintained, compatible with current macOS/Swift, and uses Swift Package Manager. Flag any concerns and ask for confirmation.**

## Feature Scope (v1)

### Must Have

1. **Connection management**
   - Add, edit, delete SFTP and FTP(S) connections
   - Fields: nickname, protocol (auto-detect from pasted URL), host, port (default 22 for SFTP, 21 for FTP), username, authentication method
   - Auth methods: password, SSH private key (with optional passphrase)
   - Store credentials in Keychain only, never plain text
   - Test connection button with live feedback
   - Default remote path per connection (optional)

2. **File Provider integration**
   - Each connected server appears in Finder sidebar under Locations
   - Directory enumeration with proper metadata (size, modified date, permissions)
   - Materialize-on-demand file downloads
   - Upload on save and on drag-drop
   - Basic operations: create folder, rename, delete, move within server
   - Sync status badges (downloading, uploaded, error)
   - Proper error propagation to Finder (permission denied, network error, host unreachable)

3. **Main app window (minimal)**
   - Left sidebar: list of connections with status dots
   - Right detail pane: connection settings plus "Reveal in Finder" button
   - Toolbar: Add connection, Connect/Disconnect toggle
   - Empty state with clear call-to-action
   - First-launch onboarding flow

4. **Menu bar extra**
   - Shows active connections
   - Quick connect and disconnect
   - Reveal any server in Finder
   - Link to main app window
   - Quit option

### Nice to Have (if time permits)

- Known host fingerprint verification with clear "Accept/Reject" UI
- Resume interrupted uploads for large files
- Exclude patterns (`.DS_Store`, `Thumbs.db`)
- Import from `~/.ssh/config`
- Pinned folder shortcuts per connection (one-click reveal of a frequently accessed subdirectory in Finder)

### Out of Scope (do not build)

- Dual-pane browser
- Team sharing and collaboration features
- CLI tool
- Apple Shortcuts actions
- Bandwidth throttling UI
- Scheduled sync
- Conflict resolution beyond "last write wins" with error log
- Any iOS or iPadOS support

## UI/UX Specifications

### Design Language

- SwiftUI `NavigationSplitView` for the main window (like Mail, Notes)
- Translucent sidebar background
- System accent color respected throughout
- SF Symbols for all icons (no custom icons in v1)
- Standard macOS window chrome, no custom traffic lights
- Full Dark Mode support via semantic colors
- Dynamic Type support
- Respect Reduce Motion accessibility setting

### Main Window Layout

```
┌──────────────────────────────────────────────────┐
│ [+] Add Connection            [Settings] [?]    │
├─────────────────┬────────────────────────────────┤
│ CONNECTIONS     │  My Server                     │
│ ● Server A      │  ┌──────────────────────────┐  │
│ ● Server B      │  │ sftp://example.com       │  │
│ ○ Server C      │  │ Connected for 12 min     │  │
│                 │  └──────────────────────────┘  │
│                 │                                │
│                 │  [Reveal in Finder]            │
│                 │                                │
│                 │  [Disconnect] [Edit] [Delete]  │
└─────────────────┴────────────────────────────────┘
```

### Add Connection Flow

Step 1: "How would you like to add this connection?"
- Paste server URL
- Manual configuration

Step 2a (URL paste): Parse URL, detect protocol, pre-fill what is available.

Step 2b (manual): Standard form with host, port, protocol selector.

Step 3: Username plus auth (password or key file picker). Test button. Save.

### Onboarding

Single screen on first launch:
- App icon and name
- One sentence: "Mount SFTP and FTP servers in Finder like local folders."
- Primary button: "Add Your First Server"
- Small link: "What is SFTP?" (popover with plain-English explainer)

### Keyboard Shortcuts

- ⌘N: New connection
- ⌘E: Edit selected connection
- ⌘⌫: Delete selected
- ⌘R: Reveal in Finder
- ⌘,: Settings

### Notifications

Use `UserNotifications` framework sparingly:
- Connection established (optional, default off)
- Connection lost (default on)
- Upload failed (default on)
- Large transfer complete over 100MB (default on)

## Project Structure

```
AppName/
├── AppName.xcodeproj
├── AppName/                      # Main app target
│   ├── AppNameApp.swift
│   ├── ContentView.swift
│   ├── Views/
│   │   ├── Sidebar/
│   │   ├── ConnectionDetail/
│   │   ├── AddConnection/
│   │   ├── Onboarding/
│   │   └── MenuBar/
│   ├── ViewModels/
│   ├── Resources/
│   └── Info.plist
├── FileProviderExtension/        # File Provider target
│   ├── FileProviderExtension.swift
│   ├── Enumerator.swift
│   ├── Item.swift
│   └── Info.plist
├── AppNameCore/                  # Shared framework
│   ├── Models/
│   │   ├── ServerConnection.swift
│   │   └── ConnectionStatus.swift
│   ├── Services/
│   │   ├── SFTPClient.swift
│   │   ├── FTPClient.swift
│   │   ├── KeychainStore.swift
│   │   └── ConnectionManager.swift
│   └── Utilities/
└── Tests/
```

## Implementation Phases

Work through these sequentially. At the end of each phase, stop and confirm with me before moving on.

### Phase 1: Foundation

- Xcode project with three targets (app, extension, shared framework)
- App group and entitlements configured
- Basic SwiftUI shell with `NavigationSplitView` layout
- Data models: `ServerConnection`, `ConnectionStatus`
- Keychain storage service
- Placeholder SFTP client protocol/interface

**Deliverable:** Project builds cleanly, main window displays empty state, targets are properly linked.

### Phase 2: Connection Management

- Add connection flow
- Edit and delete connections
- Test connection functionality (actually connects via Citadel)
- Persistence (SwiftData preferred, fallback UserDefaults plus Keychain for secrets)

**Deliverable:** User can add a real SFTP connection, test it, save it, edit it, delete it. No Finder integration yet.

### Phase 3: File Provider Core

- Implement `NSFileProviderReplicatedExtension`
- Domain registration per connection
- File enumeration against SFTP server
- Download on-demand
- Upload on change
- Finder sidebar integration confirmed working

**Deliverable:** A connected server appears in Finder sidebar. User can browse, download, upload, and delete files.

### Phase 4: Polish

- Menu bar extra
- Onboarding screen
- Status indicators throughout UI
- Error handling with human-readable messages
- Notifications
- Keyboard shortcuts

**Deliverable:** App feels polished and native.

### Phase 5: Hardening

- Connection retry logic with exponential backoff
- Graceful disconnection handling
- Host key verification
- Code signing and notarization config
- Basic unit tests for SFTP client and keychain
- README with build and run instructions

**Deliverable:** App is ready for distribution. Documentation complete.

## Quality Bar

- No force unwraps in production code paths
- All async work uses Swift Concurrency (`async`/`await`, Actors where appropriate)
- SwiftUI views should be small and composable
- Zero warnings at build time
- Error messages are human-readable (no raw `errno` or stack traces surfaced to users)
- Every user-facing string in a `Localizable.strings` file (English only for v1)
- Follow Apple Human Interface Guidelines for macOS
- Credentials never logged, never in UserDefaults, never in plain text

## Acceptance Criteria for v1

1. User can add an SFTP server in under 60 seconds
2. Server appears in Finder sidebar with proper icon
3. Dragging a file into the server uploads it successfully
4. Opening a file on the server downloads it on demand
5. Disconnecting removes the server from Finder cleanly
6. App survives network interruptions without crashing
7. Credentials never appear in plain text anywhere (logs, files, UserDefaults)
8. App is signed, notarization-ready, and runs under Hardened Runtime

## Starting Instructions

When you begin:

1. Confirm Xcode is installed (`xcodebuild -version`) and ask for the Apple Developer Team ID for code signing.
2. Propose 3 app name options with brief rationale for each.
3. Before writing any code, read the current Apple File Provider documentation and confirm you understand the Replicated Extension API. Summarize back key constraints you discovered.
4. Verify recommended libraries (Citadel, KeychainAccess) are still actively maintained and compatible with current macOS SDKs. Propose alternatives if not.
5. Set up the Xcode project with the three targets and correct entitlements.
6. Work through phases sequentially. At the end of each phase, show me a working build and wait for approval before continuing.
7. Ask questions if any architectural decision is ambiguous rather than assuming.
8. Do not fabricate technical details. When in doubt, use placeholders and flag them for verification.

## Notes on Research Fidelity

- Apple API behaviors (especially File Provider) change between macOS versions. Test against the actual minimum target (13.0) if possible, and verify on the latest stable version.
- If you encounter a deprecated API, flag it and propose the modern replacement before proceeding.
- All library version numbers and SDK compatibility claims must be verified against current sources before adoption.
