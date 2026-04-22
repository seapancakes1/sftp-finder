# Minecraft Integration Feature Spec — Claude Code Build Prompt

## Context

This document extends `PROJECT_PROMPT.md` (the core SFTP/FTP Finder integration app). Only work on this after Phase 1 through Phase 5 of the core app are complete and shipped.

The core app is positioned as a general-purpose SFTP client. These Minecraft-specific features are added as a layered value stack that differentiates the app for a specific high-value audience: Minecraft server owners uploading mods and plugins.

**Critical framing:** The app is not "a Minecraft tool." It is a general SFTP client that happens to have first-class Minecraft awareness. The Minecraft features should be discoverable but never in the way for users with other use cases.

**API choice:** This feature set uses **Modrinth exclusively** for mod metadata and downloads. CurseForge is intentionally not supported. Reasoning:
- Modrinth API is public, no key required, generous rate limits
- Modrinth has explicit `server_side` and `client_side` classification in its schema, which is essential for client-only mod detection
- Modrinth is open source and developer-friendly, with clear terms permitting third-party tool integration
- CurseForge requires API keys, has stricter redistribution terms, and has historically been hostile to third-party clients
- Modrinth's modpack format (`.mrpack`) is cleaner and more self-describing than CurseForge's

Users who work primarily in the CurseForge ecosystem can still use the core SFTP features to upload jars manually. They just won't get the modpack auto-install or metadata enrichment for CurseForge-exclusive mods.

## Strategic Goals

1. **Dual positioning:** Same product, two marketing faces (general SFTP + Minecraft mod uploader)
2. **Defensible niche:** Mountain Duck and ExpanDrive will never build this, it's outside their scope
3. **Wow moments:** Features that make users think "this app actually saved me an hour"
4. **Community loop:** Features that generate shareable stories for Reddit, Discord, and YouTube

## Feature Scope (phased rollout)

### v1.1: Minecraft-Aware Foundations

These features assume the core app is stable and shipped.

#### 1. Connection Presets (generalized)

Add a "Connection Presets" system to the core connection-add flow. Architecture is generic, initial content is Minecraft-focused.

**Preset data structure:**
```swift
struct ConnectionPreset {
    let id: String
    let category: String         // e.g. "Minecraft Hosting"
    let name: String             // e.g. "Apex Hosting"
    let defaultPort: Int
    let defaultProtocol: Protocol  // sftp, ftp, ftps
    let defaultRemotePath: String? // e.g. "/mods"
    let credentialHelpText: String // where to find credentials
    let credentialHelpURL: URL?    // link to host's help docs
    let iconName: String?          // SF Symbol or asset name
}
```

**Initial preset list (research each host's current documentation before committing):**
- Apex Hosting
- Shockbyte
- Bisect Hosting
- Pebblehost
- PloudOS
- MCProHosting
- Nodecraft
- GGServers

**IMPORTANT:** Do not fabricate host-specific details. For each host, verify the current SFTP port, credential location in their panel, and any quirks. If information is uncertain or the host's docs are unclear, use a generic template and add a `// TODO: verify` comment.

**UI integration:**
- Add "Browse Presets" button to the Add Connection flow
- Presets appear as a searchable grid with host logos
- Selecting a preset pre-fills port, protocol, default path, and shows credential help text inline
- User still enters host, username, password/key themselves

#### 2. Smart Folder Recognition

When the app detects a connected server's root contains standard Minecraft server folders, it enters "Minecraft mode" for that connection.

**Detection heuristic:**
- Root contains at least 2 of: `mods/`, `plugins/`, `world/`, `config/`, `server.properties`, `eula.txt`
- Cache the detection result per connection

**Behaviors in Minecraft mode:**
- Pin common folders as quick-access shortcuts in the connection detail view:
  - Mods (if `mods/` exists)
  - Plugins (if `plugins/` exists)
  - World (if `world/` exists)
  - Config (if `config/` exists)
- One-click "Reveal Mods Folder in Finder" button
- Show server type badge if detectable (Vanilla, Forge, Fabric, Spigot, Paper, NeoForge)

**Server type detection:**
- Presence of `forge-*.jar` or `neoforge-*.jar` at root → Forge/NeoForge
- Presence of `fabric-server-launch.jar` or `.fabric/` folder → Fabric
- Presence of `spigot*.jar` or `paper*.jar` → Spigot/Paper
- Presence of `minecraft_server*.jar` only → Vanilla
- Otherwise → Unknown, no badge

#### 3. Destructive Action Protection

When the user attempts to delete `world/`, `playerdata/`, `config/`, or any folder matching common Minecraft save data patterns, show a confirmation dialog with:
- Clear warning about what this folder contains
- File count and total size
- Option to "Back up first" (copies folder to timestamped zip before deletion)
- Typed confirmation ("delete world") for high-risk actions

---

### v1.2: Modrinth Modpack Drag and Drop

The headline feature. Dragging a Modrinth modpack onto a connection should upload all server-appropriate mods to the correct folder automatically.

#### Supported formats

**Modrinth modpack (`.mrpack`):**
- Primary and recommended format
- Contains `modrinth.index.json` with full mod list, download URLs, file hashes, and environment declarations per mod
- Each mod entry includes `env.server` field ("required", "optional", "unsupported")
- Overrides folder contains files to be placed on server (configs, resource packs, scripts)

**Plain zip of jars:**
- If a dropped zip contains `.jar` files at root or in a `mods/` folder, treat as raw mod bundle
- Extract and upload to server's mods folder
- Run client-only detection on each jar before upload (see v1.3)

**Plain folder of jars:**
- Dragging a folder full of jars directly into the Finder-mounted mods folder also triggers the detection flow
- Same client-only detection logic applies

#### Modrinth index schema (reference)

The `.mrpack` zip contains `modrinth.index.json` with this structure:

```json
{
  "formatVersion": 1,
  "game": "minecraft",
  "versionId": "1.0.0",
  "name": "My Modpack",
  "files": [
    {
      "path": "mods/sodium-fabric-0.5.8.jar",
      "hashes": {
        "sha1": "abc123...",
        "sha512": "def456..."
      },
      "env": {
        "client": "required",
        "server": "unsupported"
      },
      "downloads": [
        "https://cdn.modrinth.com/data/AANobbMI/versions/..."
      ],
      "fileSize": 872634
    }
  ],
  "dependencies": {
    "minecraft": "1.20.1",
    "fabric-loader": "0.15.0"
  }
}
```

Use `env.server` to determine whether to upload each file. Default behavior: upload only files where `env.server` is `"required"` or `"optional"`. Skip files marked `"unsupported"`. Verify downloads against the provided SHA512 hash.

#### UI flow

```
[User drops modpack.mrpack on connection]
        ↓
┌─────────────────────────────────────────────┐
│ Installing Modpack: Fabulously Optimized    │
│                                              │
│ Pack version: 5.8.0                          │
│ Minecraft: 1.20.1                            │
│ Loader: Fabric 0.15.0                        │
│                                              │
│ Server check: ✓ Compatible                   │
│                                              │
│ 142 mods total                               │
│   • 89 server mods will be installed         │
│   • 53 client-only mods will be skipped      │
│                                              │
│ Overrides: 12 config files will be copied    │
│                                              │
│ [Install to Server]   [Show Details]  [X]   │
└─────────────────────────────────────────────┘
```

"Show Details" expands to a list with per-file status and override toggles.

#### Modrinth API integration

**Base URL:** `https://api.modrinth.com/v2/`

**Key endpoints used:**
- `GET /project/{id|slug}` — project metadata including `server_side` and `client_side` fields
- `GET /version/{id}` — specific version metadata including `loaders`, `game_versions`, dependencies
- `GET /version_file/{hash}` — look up version by file hash (useful for identifying unknown jars)

**User-Agent requirement:** Modrinth requires a descriptive User-Agent header, format: `AppName/Version (contact@email.com)`. This is enforced and API calls without it may be rejected.

**Rate limits:** 300 requests per minute per IP. Cache aggressively. For modpack installs, batch lookups where possible.

**Authentication:** Not required for read operations. The app does not need users to log in or provide API keys for any v1.x feature.

**Offline fallback:** If Modrinth API is unreachable, allow modpack install to proceed using only the data in the `.mrpack` file itself (which contains direct download URLs and hashes). The API is primarily used for enrichment (fetching additional metadata, update checks), not for core install functionality.

---

### v1.3: Client-Only Mod Detection

The killer feature. Detects mods that will crash or error on a server and prompts the user before uploading.

#### Detection strategies (hybrid approach)

**Strategy 1: Modrinth API lookup (most reliable for published mods)**
- Compute SHA1 hash of the jar file
- Query `GET /version_file/{sha1}?algorithm=sha1`
- If the mod is on Modrinth, response includes the parent project's `server_side` field
- Values: `"required"`, `"optional"`, `"unsupported"`, `"unknown"`
- `"unsupported"` = flag as client-only

**Strategy 2: Fabric metadata (works offline, reliable for Fabric mods)**
- Every Fabric mod jar contains `fabric.mod.json` at root
- Read the `environment` field:
  - `"client"` = client-only, flag for strip
  - `"server"` = server-only, keep
  - `"*"` or missing = both, keep
- Reliable when mod authors populate the field correctly

**Strategy 3: Forge metadata (works offline, less reliable for Forge mods)**
- Modern Forge mods have `META-INF/mods.toml`
- NeoForge mods have `META-INF/neoforge.mods.toml`
- Less consistent than Fabric about declaring side explicitly
- Read any `side` or `displayTest` fields if present

**Strategy 4: Curated bundled database (offline safety net)**
- Ship with a bundled database of well-known client-only mods
- Match by mod ID extracted from metadata or by jar filename pattern
- Data source: scrape Modrinth API on a periodic basis where `server_side: "unsupported"`
- Ship ~200-500 high-confidence entries, update via app updates

**Strategy 5: Community reporting**
- "Report this mod" button sends misdetections to a moderation queue
- Feeds database updates in future app versions

#### Resolution order

When classifying a jar, try strategies in this order:
1. Modrinth API by SHA1 hash (if online)
2. Local metadata (fabric.mod.json or mods.toml)
3. Bundled database match by mod ID
4. Default: classify as "unknown", do not strip by default, show in UI as uncertain

#### Known client-only categories

Seed the curated database with these commonly mis-uploaded mods:
- Shader mods (Iris, Sodium when client-only, OptiFine)
- Minimap mods (Xaero's, JourneyMap, Voxelmap)
- HUD mods (AppleSkin, Inventory HUD+)
- Input mods (Mouse Tweaks, Controllable)
- UI mods (ModMenu, Cloth Config when client-only)
- Audio mods (Presence Footsteps, AmbientSounds)

#### UI flow

```
[User drops 45 .jar files into server's /mods folder]
        ↓
[App reads each jar's metadata + queries Modrinth in background]
        ↓
┌─────────────────────────────────────────────┐
│ Scanning mods...                             │
│                                              │
│ ✓ 38 mods will work on your server          │
│ ⚠ 7 mods appear to be client-only           │
│                                              │
│ Client-only mods (won't work on server):    │
│ • sodium-fabric-0.5.8.jar                   │
│   Source: Modrinth (marked "unsupported")   │
│ • iris-1.7.0.jar                            │
│   Source: Modrinth (marked "unsupported")   │
│ • xaeros-minimap-24.1.0.jar                 │
│   Source: fabric.mod.json (client env)      │
│ • optifine-1.20.1.jar                       │
│   Source: bundled database                  │
│                                              │
│ Why? These mods only run on the Minecraft   │
│ client, not a dedicated server. Uploading   │
│ them will cause server errors or crashes.   │
│                                              │
│ [Upload 38 server mods]                     │
│ [Upload everything anyway]                  │
│ [Cancel]                                    │
└─────────────────────────────────────────────┘
```

**Design requirements:**
- Never silently strip mods. Always show the dialog.
- Always allow override ("Upload everything anyway")
- Show clear reasoning and source for each flagged mod
- Per-mod override toggles for advanced users
- "Report misdetection" link per mod
- Indicate data source (Modrinth API, local metadata, bundled database) so user can judge confidence

---

### v1.4: Version and Loader Matching

Warn users when they upload mods incompatible with their server's version or loader.

#### Detection

**Minecraft version (server side):** Read from `server.properties` (if `version` is set) or parse server jar filename. Fallback: ask user on first connect to a detected Minecraft server.

**Minecraft version (mod side):** 
- Modrinth: version metadata includes `game_versions` array
- Fabric jar: `fabric.mod.json` `depends.minecraft` field
- Forge jar: `mods.toml` dependency blocks

**Mod loader (server side):** Already detected via server type detection in v1.1.

**Mod loader (mod side):** 
- Modrinth: version metadata includes `loaders` array
- Fabric vs Forge detected by which metadata file is present in the jar

#### UI

Inline warnings on the same confirmation dialog as client-only detection, not a separate flow. Group by issue type:
- Client-only
- Wrong Minecraft version
- Wrong mod loader
- Missing dependencies (if `depends` declares other mods not present)

---

### v1.5: Mod Management Conveniences

Smaller features that polish the Minecraft experience.

#### Backup before bulk modify

Before any operation that modifies more than 5 files in `mods/`, `plugins/`, or `config/`:
- Automatically create a timestamped zip backup in a `backups/` folder on the server
- Keep last 10 backups per connection
- Show in UI: "Last backup: 2 minutes ago, [Restore]"

#### One-click mod pack swap

If user has multiple modpacks saved as `.mrpack` files locally:
- Right-click connection → "Swap Modpack"
- Shows list of recently installed packs
- Selecting one: backup current mods, wipe mods folder, install selected pack
- Useful for users who switch between modpack configurations

#### Update checker

For mods identified via Modrinth (by hash lookup on install):
- Periodically check for newer versions (daily, background)
- Badge the connection in sidebar if updates available
- One-click "Update all" with changelog preview from Modrinth's version changelog field
- Respect the user's current Minecraft version and loader when suggesting updates

---

## Technical Architecture

### New module: `MinecraftCore` framework

Add a fourth target to the Xcode project:

```
AppNameMinecraft/
├── Models/
│   ├── ModMetadata.swift
│   ├── ModPack.swift
│   ├── ModrinthIndex.swift       // .mrpack manifest parsing
│   ├── ServerType.swift
│   └── ModEnvironment.swift
├── Services/
│   ├── JarInspector.swift        // reads fabric.mod.json, mods.toml
│   ├── ModrinthClient.swift      // Modrinth API client
│   ├── ClientModDetector.swift   // orchestrates detection strategies
│   ├── ModPackInstaller.swift    // handles .mrpack extraction + upload
│   └── ServerTypeDetector.swift  // detects Forge/Fabric/etc from server files
├── Database/
│   └── ClientOnlyMods.json       // bundled curated database
└── Utilities/
    ├── ZipReader.swift            // reads jar contents without extracting
    └── HashCalculator.swift       // SHA1/SHA512 for Modrinth lookups
```

### Dependencies to add

- **ZIPFoundation** (SPM) for reading jar and `.mrpack` files
- **TOMLKit** or equivalent for parsing `mods.toml` (Fabric uses JSON, already supported via `JSONDecoder`)
- Native `JSONDecoder` for `fabric.mod.json`, `modrinth.index.json`, and Modrinth API responses
- Native `CryptoKit` for SHA1/SHA512 hashing (Modrinth hash lookups and integrity checks)
- No new networking library, reuse URLSession

### Modrinth API client

Build a dedicated `ModrinthClient` service with:

- Proper User-Agent header on every request (format: `AppName/Version (contact@domain.com)`)
- Response caching via `URLCache` with 1-hour TTL for project/version queries
- Rate limit awareness (300/min per IP) with exponential backoff on 429 responses
- Graceful degradation: all features that use the API must work in reduced form when API is unavailable
- No authentication, no API key management needed

### Data flow for modpack install

1. User drops `.mrpack` on connection
2. App unzips in memory to read `modrinth.index.json`
3. Parse file list and filter by `env.server != "unsupported"`
4. For each file: download from `downloads[0]` URL, verify SHA512 hash
5. Upload verified jars to server's `mods/` folder via existing SFTP client
6. Copy `overrides/` folder contents to corresponding paths on server
7. Show success UI with per-file status

### Data flow for client-only detection

1. User drops files (or folder) on server's mods folder
2. App computes SHA1 hash for each jar in parallel
3. Batch-query Modrinth `/version_file/{hash}` endpoint (with caching)
4. For jars not found on Modrinth: fall back to local metadata inspection
5. For jars still unknown: check bundled database
6. Classify each jar, present consolidated UI

---

## Implementation Phases

### Phase M1: Connection Presets

**Scope:** Generalized preset system with Minecraft host content.

**Deliverables:**
- Preset data model and bundled preset JSON
- "Browse Presets" UI in add-connection flow
- Researched preset content for 5+ major hosts (verify each one)

### Phase M2: Smart Folder Recognition

**Scope:** Minecraft mode detection and quick-access folder shortcuts.

**Deliverables:**
- Server folder structure scanning on connect
- Server type detection
- Pinned folder UI in connection detail view
- Destructive action protection dialogs

### Phase M3: Modrinth Modpack Drag and Drop

**Scope:** `.mrpack` installation with Modrinth API integration.

**Deliverables:**
- `.mrpack` zip parsing and `modrinth.index.json` decoding
- Modrinth API client (read-only, no auth)
- Modpack install confirmation UI with metadata preview
- Download + hash verification + upload pipeline
- Overrides folder handling
- Progress UI for multi-file uploads
- Error handling for API failures and partial installs

### Phase M4: Client-Only Mod Detection

**Scope:** Detect and prompt to strip client-only mods before upload.

**Deliverables:**
- Jar metadata reader (Fabric first, Forge second)
- SHA1 hash computation and Modrinth lookup flow
- Bundled client-only mod database (~200-500 entries, sourced from real Modrinth data)
- Pre-upload confirmation dialog
- Override controls and misdetection reporting
- Clear source attribution in UI (which strategy flagged the mod)

### Phase M5: Version/Loader Matching

**Scope:** Warn on version and loader mismatches.

**Deliverables:**
- Server version detection from `server.properties` or jar name
- Mod dependency parsing (Fabric + Forge + Modrinth metadata)
- Consolidated warning UI grouping all issues

### Phase M6: Polish Features

**Scope:** Backups, modpack swapping, update checking.

**Deliverables:**
- Automatic backup system
- Modpack swap flow
- Background update checker using Modrinth
- Update notification UI

---

## Quality Bar

All standards from the core `PROJECT_PROMPT.md` apply, plus:

- **Never silently modify user data.** Always show confirmation before stripping mods or backing up folders.
- **Offline graceful degradation.** Every feature that uses the Modrinth API must have a sensible fallback when offline or rate-limited. The `.mrpack` format contains direct download URLs, so modpack install works without API access.
- **No fabricated mod data.** If the database has a mod flagged as client-only, it should be verifiable against real Modrinth metadata. Do not invent mod IDs, project slugs, or version numbers.
- **Respect user expertise.** Override controls for every "we think this is wrong" warning.
- **Performance.** Scanning 500 mods should complete in under 10 seconds on an M-series Mac (parallelize hash computation and API lookups).
- **Proper User-Agent.** Every Modrinth API request must include a descriptive User-Agent per their terms.

---

## Acceptance Criteria

1. User can add a connection using a Minecraft host preset in under 30 seconds
2. Connecting to a Minecraft server auto-detects server type and shows relevant shortcuts
3. Dropping a Modrinth `.mrpack` installs all server-appropriate mods to the correct folder
4. Overrides folder contents are correctly placed on the server
5. SHA512 hash verification passes for every downloaded file
6. Uploading a folder of mixed client/server mods correctly identifies and flags client-only mods using Modrinth API + local metadata + bundled database
7. Override controls work: user can force-upload any flagged mod
8. API failures result in clear error messages, not silent failures
9. All Minecraft features remain optional and invisible for non-Minecraft connections
10. No false positives on server-capable mods in the default database
11. Bundled database has at least 200 entries sourced from real Modrinth data (no fabrication)
12. All Modrinth API requests include a proper User-Agent header

---

## Starting Instructions

When you begin this work:

1. Confirm the core app (Phases 1-5 of `PROJECT_PROMPT.md`) is complete and stable.
2. Review the current Modrinth API documentation at `https://docs.modrinth.com/` and confirm endpoints, rate limits, and User-Agent requirements are unchanged.
3. Review the current Modrinth modpack format spec at `https://support.modrinth.com/en/articles/8802351-modrinth-modpack-format-mrpack` and confirm the index schema.
4. Review current Fabric Loader documentation for `fabric.mod.json` schema changes.
5. Review current Forge/NeoForge documentation for `mods.toml` schema.
6. Research each Minecraft host's current SFTP documentation before committing preset data. Flag any hosts where information is unclear.
7. Work through phases sequentially (M1 → M6). Stop between phases for user review.
8. Build the bundled client-only mod database from real Modrinth API data. Query for projects where `server_side: "unsupported"` and sort by popularity. Start with 50-100 high-confidence entries and expand over time. Do not fabricate entries.
9. Test each feature with real `.mrpack` files from Modrinth before marking a phase complete.

---

## Notes on Research Fidelity

- **Mod ecosystem changes frequently.** Mod IDs, loader versions, and API endpoints evolve. Verify current information before shipping.
- **Modrinth API schema may evolve.** The v2 API has been stable but always verify against the current docs.
- **Some host documentation is outdated.** Cross-reference with recent user reports (Reddit, host forums) before finalizing preset data.
- **Client/server classification is not always clear-cut.** When in doubt, default to keeping the mod and flagging it as "unknown" rather than stripping it.
- **No mod redistribution.** The app downloads mods from Modrinth's CDN at install time, never bundles them. This respects mod authors' distribution preferences and Modrinth's terms.

---

## Marketing Alignment (informational, not for the code)

These features enable specific marketing stories. The developer should be aware of them to ensure the features deliver on the promises:

- "Drag mods to a folder. Done." → delivered by core SFTP + smart folder recognition
- "Install any Modrinth modpack in one drag." → delivered by Phase M3
- "This app literally told me which mods would break my server." → delivered by Phase M4
- "It even warned me when I had the wrong Minecraft version." → delivered by Phase M5

Each feature should be demoable in under 60 seconds for video content.

The Modrinth-first positioning is itself a marketing asset. Modrinth has strong community affinity with the open-source Minecraft modding crowd, and aligning with them signals the right values to power users.
