# Test Matrix

All fixtures are generated deterministically from code
(`DietImageTests/Support/FixtureFactory.swift`); no third-party images are used.
`Scripts/generate_fixtures.sh` writes the same set to `Fixtures/Generated` for
manual QA. Engine-level suites live next to the engines.

## Automated suites

| Suite | Runner | Scope |
|---|---|---|
| `DietImageTests` | `Scripts/test.sh` (Swift Testing; built with `build-for-testing`, run directly under `xctest`, against the built engines) | 112 tests in 28 suites: unit, integration, validation, CLI, performance |
| `Engines/dietimage-png/test.sh` | bash + lodepng/ImageIO checkers | 591 checks: every color type/bit depth, chunk policy, exactness (RGBA16), quantizer quality, exit codes, signals, fuzzed inputs, ASan/UBSan |
| `Engines/dietimage-gif/test.sh` | bash + independent decoder + ImageIO | 1160 checks: 40 fixtures × all efforts compared frame-by-frame with an independent decoder and ImageIO, lossy budgets, 9 corrupt inputs, 600 mutated inputs, LZW round trips, sanitizers, signals |
| `DietImageUITests` | `Scripts/test.sh --ui` (XCUITest) | 9 tests: onboarding, empty state, fixture queue and inspector, search, preset menu, ⌘A then Delete, Settings search, update status, compact window, menu validation. Runs with isolated preferences, window frames and data folders (`-DietImageUITesting`). Needs UI-automation permission for the test runner; with Developer Mode off, macOS asks for an administrator password. |
| Bundle verification | `Scripts/verify_bundle.sh` | Structure, arm64, signatures, hardened runtime on engines, entitlements, version agreement, licenses |

## Coverage by requirement

| Requirement | Test(s) |
|---|---|
| State transitions | `StateTests` (explicit states, terminal/retry/success rules, warnings → warning state) |
| Preset resolution | `PresetTests` (Lossless never lossy, globals can't enable lossy, clamping, custom defaults, per-format levels apply only to their format, Custom level threshold) and `PerFormatPipelineTests` (a Lossless PNG and a Smallest JPEG in one settings value) |
| Metadata policy | `MetadataPolicyTests`, `JPEGPipelineTests.privacyPolicy…`, `keepAllMetadata…`, `PNGPipelineTests.ancillaryChunksFollowPolicy` |
| File type sniffing | `FormatSnifferTests`, `SniffingTests` (ISO brands, SVG prolog, gzip, non-images), `wrongExtensionIsSniffed…` |
| Duplicate detection | `FolderScanTests.duplicateDetectionUsesFileIdentity`, `symlinkCyclesTerminate` |
| Path collisions / relative export | `OutputPathTests` (numbering, skip, previous-output replace, suffix validation, traversal rejection), `unicodeAndLongNamesAndExportMirroring` |
| Cache keys & invalidation | `CacheTests` (content, settings, metadata, effort, engine fingerprint), `FileSafetyTests.cacheSkipsKnownOptimalContent`, `PerformanceTests.cacheReuseSkipsWork` |
| Version consistency | `VersionTests` (semantic parse/bump, xcconfig single source, every Info.plist uses shared variables, feed dormant), `verify_bundle.sh` cross-target check |
| Engine argument construction | `MetadataPolicyTests.webpKeepArgument`, `pngKeepList…`, `PresetTests.gifQualityMapsToEngineLossyLevel`, `effortArguments`, `CommandLineTests` |
| Savings calculations | `StateTests.savingsNeverNegative…`, `QueueLogicTests.incrementalSummaryMatchesFullRecomputation`, `savingsOnlyCountFinishedResults`, final size read from disk in `losslessKeepsCoefficients…` |
| Security-scoped balancing | `SecurityScopeTests` (nested, unbalanced end, throw) |
| Recovery retention | `RetentionTests` (age, size, pending & active batches protected, changed-original rejection, pruning 2,000 records in linear time with empty batch folders removed) |
| Error redaction | `RedactionTests` |
| Process execution | `ProcessRunnerTests` (no shell interpretation, bounded capture, timeout, cancellation < 250 ms) |
| Resource policy | `ResourcePolicyTests` (≤ 4 jobs, 8 GB budget, Low Power, thermal, memory pressure, background, manual, notifications, memory budget admission) |
| JPEG baseline/progressive | `JPEGPipelineTests.losslessKeepsCoefficients…(progressive: false/true)` (DCT-identical via `dietimage-jpegcheck`) |
| JPEG orientation & wide gamut | `orientationAndWideGamutProfileArePreserved`, `orientationNormalizationRotatesPixelsLosslessly` |
| JPEG lossy | `lossyIsExplicitMarkedAndMeetsThreshold` |
| Gain maps / MPF | `secondaryImagesAreProtectedByDefault` |
| PNG alpha, palette, 16-bit, ICC, chunks | `PNGPipelineTests` (pixel-identical checks) |
| Animated PNG | `animatedPNGKeepsEveryFrame` |
| GIF static & animated | `GIFPipelineTests` (every frame pixel-identical, delays, loop count) |
| SVG gradients/masks/text | `SVGPipelineTests.minifiesAndRendersIdentically` (render comparison) |
| SVG external references / malformed / entities | `externalReferencesAreSkippedAndMalformedFails`, `entityDeclarationsAreRefused` |
| SVG number/color/path minification | `numberAndColorMinificationIsExact` |
| WebP lossless / lossy | `ModernFormatTests.losslessWebPIsRecompressedExactly`, `lossyWebPIsOnlyReencodedWhenLossyAllowed` |
| HEIC / AVIF | `heicAndAVIFNeedLossyAndReencodeWhenAllowed` |
| TIFF multi-page | `multiPageTIFFIsLosslessAndKeepsPages` |
| JPEG XL | `JXLPipelineTests.jpegConvertsToJXLWithVerifiedReconstruction` (metadata policy applied before transcoding), `pngConvertsLosslesslyAndJXLRecompressesExactly`, `lossyJXLOnlyWhenLossyAllowed`, `FormatSnifferTests.detectsCommonSignatures` |
| Conversion | `conversionToWebPOnlyInSaveBeside`, `jpegConvertsToJXLWithVerifiedReconstruction` |
| Target file size and format | `TargetSizeTests` (fits at full resolution using most of the budget, shrinks dimensions only when needed and keeps the aspect ratio, writes rotated photos upright, files already under the size stay lossless, Automatic keeps one best format, animated files skipped, no format change when replacing), `CommandLineTests.sizeAndFormatOptions` |
| Corrupt / truncated / not an image | `truncatedAndCorruptFilesFailWithoutTouchingThem` |
| Read-only / locked | `readOnlyAndLockedFilesAreRefusedUntouched` |
| Unicode & long names | `unicodeAndLongNamesAndExportMirroring` |
| Hardlinks | `hardlinkSemantics(policy:)` both policies |
| Permissions, dates, Finder tags | `preservesPermissionsDatesAndTags` |
| Cancellation at every stage | `CancellationTests.cancellingAtAnyStageLeavesOriginalIntact` (0/20/80/200 ms) and `batchRunnerStopsQuickly` |
| Termination recovery | `interruptedCommitIsRestoredOnNextLaunch` |
| Atomic replacement / revert byte-exact | `replaceSafelyKeepsRecoverableOriginalAndRevertIsByteExact` |
| No larger candidate accepted | `noCandidateLargerThanSourceIsAccepted` |
| Folder scanning (nested, hidden, depth, packages, symlinks) | `FolderScanTests` |
| CLI (version, help, JSON, exit codes 0/1/2/64, export) | `CLITests` |
| Format docs agree with app | `CapabilityTests.documentationMatchesInAppLabels` |
| Performance | `PerformanceTests` (1000-item queue ops, 3000-file scan with bounded batches, thumbnail memory cap, mixed-batch throughput, cache reuse, cancellation latency) + `Scripts/measure_performance.sh` |

## Manual / runtime verification performed

These were exercised in the launched, sandboxed app (see the final handoff for
the exact list): onboarding pages, empty state, Launch Services "Open With"
hand-off, Replace Safely, Save Beside with the permission-recovery sheet and
open-panel grant, lossy batch, per-format compression levels, ⌘A then Delete, inspector with split and
difference comparison, Settings sections, menus.

## Not automatable here

* External, network and cloud volumes — the code paths are shared with APFS
  (clone fallbacks, attribute warnings); only APFS was available.
* VoiceOver speech output — accessibility labels are asserted through the
  accessibility tree, not by listening.
