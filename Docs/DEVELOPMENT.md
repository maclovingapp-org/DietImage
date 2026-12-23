# Working on DietImage

## Requirements

* macOS 26 or later on Apple silicon
* Xcode 26 or later (built and tested with Xcode 27.0 / macOS 27.0 SDK)
* [XcodeGen](https://github.com/yonaskolb/XcodeGen) only if you change `project.yml`
  (the generated `DietImage.xcodeproj` is included)

End users need nothing else: all engines are built from source and bundled in the app.

## Build, run and test

```bash
Scripts/bootstrap.sh          # verify toolchain + pinned sources, resolve Sparkle, generate fixtures
Scripts/build_and_run.sh      # Release build → verify → install in /Applications → launch it (--no-install to skip)
Scripts/build_and_run.sh --verify   # same, but run the test suite first
Scripts/test.sh               # unit, integration, CLI and performance tests
Scripts/test.sh --ui          # UI tests (needs macOS UI-automation permission for Xcode)
Scripts/release_local.sh patch      # local release: version bump, tests, build, archive, checksums
Scripts/measure_performance.sh      # launch/idle/insertion/throughput measurements
```

The installed app is `/Applications/Diet Image.app` (the staged copy stays at
`Build/Products/Release/Diet Image.app`). Launch it again with:

```bash
open -n /Applications/Diet Image.app
```

## Command line

The tool ships inside the app. Settings ▸ Integrations can copy a ready-made alias.

```bash
T="/path/to/Diet Image.app/Contents/Helpers/dietimage"
"$T" optimize --preset lossless --recursive ./assets          # replace safely (recoverable)
"$T" optimize -m beside -r --json images/ > report.json       # photo.min.jpg next to each file
"$T" optimize -o dist -r src/                                  # export, mirroring folders
"$T" open photo.jpg                                            # add to the running app's queue
"$T" --help
```

Exit status: `0` success, `1` partial success, `2` failure, `64` invalid input, `130` cancelled.

## Project layout

See [Docs/Architecture.md](Architecture.md). Key documents:

| Document | Topic |
|---|---|
| [OptimizationPipeline.md](OptimizationPipeline.md) | Candidate plans, validation, concurrency |
| [FileSafetyAndRecovery.md](FileSafetyAndRecovery.md) | Atomic commits, recovery store, crash recovery |
| [PrivacyAndPermissions.md](PrivacyAndPermissions.md) | Entitlements and permissions not requested |
| [Performance.md](Performance.md) | Measured numbers |
| DependencyAudit.md | Third-party code, versions, licenses |
| ReleaseProcess.md | Versioning, releases, signing, updates |
| [TestMatrix.md](TestMatrix.md) | What is tested and how |

## Troubleshooting

* **"Diet Image needs permission to save beside your originals"** — you added files, not their
  folder; the sandbox only allows creating files in folders you choose. Click *Choose “folder”…*.
* **HEIC/AVIF are skipped under Lossless** — no lossless recompressor exists for them; choose
  Balanced or Smallest.
* **A JPEG is skipped with "HDR gain map"** — the file carries a gain map or extra images that
  would be lost. Allow removing them in Settings ▸ Metadata & Privacy if that is acceptable.
* **The Quick Action or Share item is missing** — enable it in System Settings ▸ General ▸ Login
  Items & Extensions (Finder / Sharing). Launch Diet Image once from its final location first.
* **Build fails with a signing or provisioning error**: builds use automatic signing with Team
  YOURTEAMID (`Config/Shared.xcconfig`). Sign in to that team in Xcode ▸ Settings ▸ Accounts, or
  pass `-allowProvisioningUpdates` to `xcodebuild` (see ReleaseProcess.md).
* **Package resolution fails for MaclovingKit**: the package is private. Add the GitHub account
  that can read `maclovingapp-org/MaclovingKit` in Xcode ▸ Settings ▸ Accounts.
* **macOS asks whether Diet Image may access data from other apps** after the signing identity
  changes: that is the system protecting the app's own container. Allow it once; a stable signing
  identity keeps the answer.

## License of third-party components

MozJPEG, libwebp, Zopfli, LodePNG and Sparkle are bundled under permissive licenses. Full texts are in
[Docs/Licenses](Licenses) and in the app under Help ▸ Acknowledgements.
