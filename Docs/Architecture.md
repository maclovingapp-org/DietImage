# Architecture

Diet Image is a native macOS 26 application written in Swift 6 with strict
concurrency (SwiftUI for app structure and most surfaces, focused AppKit for
panels, pasteboard, services, Quick Look and window behavior). Optimizer
engines are separate, bundled, code-signed executables.

## Targets

| Target | Kind | Contents |
|---|---|---|
| `DietImage` | App | SwiftUI scenes, stores, views, integrations (Services, AppleScript, App Intents), Sparkle updater wrapper. Default actor isolation: `@MainActor`. |
| `DietImageKit` | Framework | Everything that does not need UI: models, pipeline, engines' Swift front ends, validation, metadata, file access, recovery, formatting, CLI option parsing. Nonisolated by default; mutable shared state lives in actors. Shared by the app, CLI and tests. |
| `DietImageCLI` (`dietimage`) | Tool | Headless batch runner and `open` hand-off. Installed at `Contents/Helpers/dietimage`. |
| `DietImageFinderExtension` | Action extension | Finder Quick Action "Optimize with Diet Image". |
| `DietImageShareExtension` | Share extension | Receives images from other apps. |
| `mozjpeg-jpegtran`, `mozjpeg-cjpeg`, `dietimage-jpegcheck` | Tools | Built from MozJPEG 4.1.5 (`mozjpeg` static library, Neon intrinsics). |
| `dietimage-png` | Tool | Original PNG optimizer + quantizer on lodepng and Zopfli. |
| `dietimage-gif` | Tool | Original GIF optimizer. |
| `dietimage-webp` | Tool | Front end on the `libwebp` static library. |
| `dietimage-jxl` | Tool | Front end on the `libjxl` static library (libjxl 0.13.0 with Highway, Brotli and skcms; sources listed in `Engines/dietimage-jxl/library_sources.txt`). |
| `DietImageTests` | Swift Testing bundle | Unit, integration, CLI and validation tests; runs against the built engines. |
| `DietImageUITests` | XCUITest bundle | Launch/onboarding/window tests. |

`project.yml` (XcodeGen) is the source of the Xcode project; the generated
`DietImage.xcodeproj` is committed so XcodeGen is only needed when targets change.

## Source layout

```
DietImage/App                 App entry, delegate, menus, diagnostics
DietImage/Models              Formats, capabilities, presets, metadata policy, item state, results
DietImage/Stores              AppModel, QueueStore, QueueItem, SettingsStore, FolderAccessStore
DietImage/Views               Main window, queue table, inspector, onboarding, settings, sheets
DietImage/Services/FileAccess Sniffing, snapshots/xattrs, scanning, security scopes, output paths
DietImage/Services/Optimization Pipeline, coordinator, resource control, engines, validation, cache, thumbnails
DietImage/Services/Metadata   JPEG segments, EXIF summary, PNG chunks, metadata classification/filtering, inspection
DietImage/Services/Recovery   Recovery store, atomic committer, interrupted-commit recovery
DietImage/Services/Updates    Sparkle wrapper (app only)
DietImage/Integrations        Services provider, AppleScript commands, App Intents
DietImage/Support             Formatting, redaction, hashing, logging, paths, versions, reports, CLI options
Engines/                        Engine sources owned by DietImage (+ MozJPEG config headers)
Vendor/                         Pinned third-party sources (checksummed)
```

## Core types

| Type | Role |
|---|---|
| `ImageFormat`, `FormatCapability` | Supported formats and the single capability table used by UI and docs. |
| `OptimizationPreset`, `OptimizationSettings`, `PresetResolver` | Presets and fully resolved settings; the lossy flag comes only from the preset. |
| `MetadataPolicy`, `MetadataClassifier`, `MetadataFilter` | Per-category metadata rules, classification of every tag, and filtered writers. |
| `OutputPlan`, `OutputPathPlanner` | Output strategy and collision-safe naming. |
| `ItemState`, `StateKind` | Explicit per-item state machine (no boolean combinations). |
| `OptimizationJob`, `OptimizationPipeline`, `JobOutcome` | One file's run from analysis to commit. |
| `OptimizationCandidate`, `CandidateValidator` | Engine proposals and their verification. |
| `OptimizationCoordinator` (actor), `BatchRunner` | Bounded concurrent execution; ordering stays with the caller. |
| `AdaptiveResourceController`, `ResourcePolicyCalculator`, `MemoryBudget` (actor) | Concurrency and memory limits from system conditions. |
| `EngineRegistry` (actor), `ProcessRunner` | Engine discovery/validation and safe process execution. |
| `AtomicFileCommitter`, `RecoveryStore` (actor), `InterruptedCommitRecovery` | Commits, recovery and crash restoration. |
| `FolderScan`, `SecurityScopeLedger` (actor) | Backpressured scanning and balanced sandbox access. |
| `ThumbnailPipeline` (actor), `ResultCache` (actor) | Bounded LRU thumbnails; measured "already optimal" cache. |
| `QueueStore`, `QueueItem` (`@MainActor @Observable`) | UI state. Each row observes its own item; summary totals are maintained incrementally. |

## Concurrency model

* UI state is `@MainActor` and `@Observable`. Background work never touches it
  directly: job events are delivered as Sendable values and applied on the main
  actor.
* Framework objects that are not Sendable (`CGImageSource`, `XMLDocument`,
  `Process`) never cross isolation boundaries. `Process` stays inside
  `ProcessRunner`; cancellation and timeouts signal the child by PID through a
  lock-protected handle.
* No `@unchecked Sendable` is used in production code. (Two test doubles use it
  to count calls.)
* Work runs at utility QoS in detached tasks started by the coordinator;
  cancellation is cooperative and checked between every stage.

## Data flow for one image

1. The user drops files (window, Dock, Finder Quick Action, Services, Share,
   AppleScript, App Intents or `dietimage open`). `QueueStore.add` inserts
   files in chunks of 250 with a yield in between; folders are scanned by
   `FolderScan` in the background.
2. `QueueStore.pump` asks the coordinator for free slots and launches the next
   waiting item with an `OptimizationJob` built from the batch's settings snapshot.
3. The pipeline emits stage events (`analyzing`, `optimizing(engine, step)`,
   `validating`, `writing`) that update only that row.
4. The outcome becomes the item's `ItemState`; the store updates the summary
   incrementally (O(1)) and pumps again.
5. When the batch finishes, the recovery retention policy runs in the
   background and the Dock tile is updated.
