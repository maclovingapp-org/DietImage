# Changelog

All notable changes to Diet Image. Versions follow semantic versioning; the
build number increases by one for every release. `Scripts/release_local.sh`
moves the Unreleased section under the new version automatically.

## [Unreleased]

## [2.2.1] — 2026-12-24

- Important security fix: a crafted JPEG XL file could run code through an outdated decoder. Please update.
- If saving over an original stops partway, for example on a full disk, your original is put back.
- Save Beside and Export work on ExFAT and FAT drives.
- Images in the same batch no longer overwrite each other's results.
- JPEGs with a linear colour profile keep their colours.

## [2.2.0] — 2026-12-19

- A new app icon: a dial over a photo, in brighter green glass.
- The welcome guide has a cleaner look.
- The About window now names Space Cherries LLC, the company behind Macloving.

## [2.1.1] — 2026-11-21

- The main window opens smaller, so it fits better beside your other windows.
- Small behind-the-scenes maintenance.

## [2.1.0] — 2026-11-08

- A new welcome guide shows what Diet Image does and lets you choose what happens to your originals and photo details.
- Settings now lists its categories on the left, with search.
- The inspector is a rounded panel that slides in and out, and you can resize it.
- When the inspector narrows the list, scroll sideways to see every column.
- The About window shows the Macloving logo.

## [2.0.0] — 2026-11-07

- A new look: a translucent window with an always-visible sidebar and one clean card for your images.
- The toolbar is now a Liquid Glass bar at the top of the card, with the same buttons and menus.
- Diet Image now uses your Mac's accent color and system colors.
- Filter your images with ⌘F using the search field in the bar.
- The window keeps every queue column visible, so its minimum width is larger.

## [1.1.4] — 2026-11-06

- Refined the app icon with a much subtler glass edge.
- The icon artwork now has more room around the rounded square.

## [1.1.3] — 2026-11-06

- New app icon.
- The icon has a Liquid Glass edge and adapts to the light, dark, clear and tinted icon styles.

## [1.1.2] — 2026-11-04

- Now built for Apple silicon Macs.

## [1.1.1] — 2026-11-02

- New About window with links to the Macloving website, support and privacy policy.
- Open-source licenses are under Help ▸ Acknowledgements and Settings ▸ Acknowledgements.
- Settings and `dietimage --version` show just the version number.

## [1.1.0] — 2026-11-02

First release through Macloving.

### Changed
- The bundle ID is `com.macloving.dietimage` (extensions `com.macloving.dietimage.quickaction` and `.share`), following the Macloving convention.
- Updates come from Macloving (macloving.app) through MaclovingKit: Check for Updates…, Get Beta Updates and Report a Problem… are in the app menu, and Settings ▸ Updates has a beta toggle in place of the Stable/Preview channel picker. Diet Image is free, so it never signs in. The app now requests outgoing network access for update checks only; images never leave the Mac.
- Releases are built, signed with Developer ID, notarized and uploaded through Macloving. Local builds use automatic signing (Apple Development).
- ImageMinify is now **Diet Image** (`Diet Image.app`, your team). The command-line tool is `dietimage` and the engines are `dietimage-png`, `dietimage-gif`, `dietimage-webp`, `dietimage-jxl` and `dietimage-jpegcheck`. Because the bundle ID changed, settings, remembered folders, the recovery store and macOS privacy permissions start fresh; the old app's data stays in its own container (`~/Library/Containers/com.macloving.ImageMinify`).

### Added
- File Size & Format (preset menu ▸ File Size & Format…): fit every image under a size in KB or MB. Quality is lowered only as much as needed (binary search over the encoder's quality); only when the lowest quality is still too large is the image made smaller, to the largest dimensions at which a moderate quality fits. Images already under the size are optimized without loss. The toolbar shows the limit, for example "Max 500 KB · WebP".
- Output format choice: Original, JPG, PNG, WebP, JPEG XL or Automatic. Automatic encodes each image as JPG, WebP and JPEG XL (PNG too for graphics) and keeps the smallest that passes the quality check, or the highest quality at the target size. Choosing a new format while Replace Original is selected switches to Save Beside, because originals keep their format.
- WebP, HEIC, AVIF, JPEG XL and still GIF images can be converted to other formats (previously only JPEG, PNG and TIFF).
- `dietimage --max-size 500KB` and `--format jpeg|png|webp|jxl|auto`.
- JPEG XL support through a bundled libjxl 0.12.0 engine (`dietimage-jxl`). JPEG XL files are recompressed losslessly (files holding JPEG reconstruction data must still rebuild the original JPEG byte for byte), and lossy re-encoding is available at Balanced, Smallest or Custom (Settings ▸ Quality has a JPEG XL level and a Custom quality slider). JPEG, PNG and TIFF can be converted to JPEG XL in Save Beside or Export; JPEG converts losslessly (verified by rebuilding the JPEG) after the metadata policy is applied. Animated JPEG XL is skipped.
- A Clear Finished button in the summary bar removes finished items from the queue.

### Changed
- Toolbar menus and the inspector button have more horizontal padding.
- Up to 16 images are processed at once (was 4): all cores but two, within the memory limits. The manual Parallel jobs setting offers 1 to 16 (was 1 to 4), and `dietimage --jobs` accepts up to 16.

### Performance
- Batches started from the app run at user-initiated priority, so they use the performance cores instead of only the efficiency cores. Each engine also gets a share of the cores (`DIETIMAGE_THREADS`), so PNG's parallel filter search and libjxl no longer oversubscribe the CPU when many jobs run at once.
- Measured with the command-line tool on 1,000 images at Balanced: Normal effort 21.3 s → 7.2 s and Maximum 238.2 s → 43.6 s, with identical output size (Docs/Performance.md).
- Candidate files in the job folder are written directly instead of through a temporary file and rename.

### Fixed
- Shift-click and ⌘-click select ranges and multiple rows right after clicking in the sidebar (the queue table now takes keyboard focus when its selection changes).

## [1.0.1] — 2026-10-13 (build 3)

### Changed
- Balanced is the default preset for new installs.
- Settings ▸ Quality sets a compression level (Lossless, Balanced, Smallest or Custom) for each format; mixing levels selects the Custom preset.
- The Lossy badges are gone from the toolbar, queue, sidebar and inspector.
- The preset and Originals toolbar menus are narrower, with short captions; the full explanation is in the tooltip.
- Recent Batches is no longer shown in the sidebar.
- The Originals menu offers exactly three choices: Replace Original (formerly Replace Safely), Save Beside Original and Export to Folder. Choosing Export to Folder asks for the folder if none is set.
- Builds are signed with the Apple Development certificate with the hardened runtime on every target, and `build_and_run.sh` installs the app in /Applications.
- The sidebar is navigation only (queue filters and remembered folders); presets are chosen from the toolbar or the Queue menu, and saved presets are managed in Settings ▸ Quality.
- The Saved column shows the percentage over its bar (the byte amount is in the tooltip); rows show a quiet "Show in Finder" button.
- Adding files now says what was skipped (already in the queue, not supported, couldn't be opened).
- The Metadata menu shows which policy is active; the resource chip reads "4 at a time".
- User-facing text no longer uses em dashes.

### Performance
- Maximum effort for PNG is adaptive: Zopfli runs Extra's 15 iterations first and goes deeper only on the winning candidate when that pays off (large, Zopfli-friendly images), and very expensive images use only the best candidate. On a 10-image test set Maximum took 114 s instead of 182 s and produced 1.6% smaller files.
- Batches hold a user-initiated activity: the main thread no longer stalls for seconds re-acquiring App Nap assertions (longest stall 4.9 s → 0.2 s in a measured 1,000-image batch).
- The queue table, menus and inspector refresh from throttled revisions instead of observing every row; scheduling the next job no longer rescans the queue.
- Each job clones the original and hashes it once (previously copied and hashed twice); recovery copies are verified outside the recovery actor.
- Row thumbnails decode a few at a time, skip rows scrolled away, and use embedded thumbnails when small.
- File inspection when adding, folder-bookmark resolution, work-folder cleanup, copy actions and settings saves moved off the main thread or were coalesced.

### Removed
- Batch history (no longer shown anywhere); the old history file is deleted at launch.
- The "Reduce animations while processing" setting, which had no effect.

### Fixed
- Dragging images and folders from Finder onto the window adds them (the drop handler no longer reads the drag pasteboard while the drag is in progress).
- ⌘A then Delete removes every item from the queue (Delete in the table previously did nothing).
- Folders dragged from Finder are recognized even when their URL has no trailing slash, so all their images are added.
- A crash when filtering the queue (table cells now receive the model directly).
- Animated previews stop when replaced and pause while the window is inactive.

## [1.0.0] — 2026-09-27 (build 2)

### Added
- Native macOS 26 app (SwiftUI + focused AppKit bridges) with sidebar, sortable multi-selection queue, inspector and summary bar.
- Lossless, Balanced, Smallest and Custom presets; lossy mode is always explicit and marked with a Lossy badge.
- JPEG: MozJPEG 4.1.5 lossless entropy optimization (verified bit-identical DCT coefficients) and opt-in lossy re-encoding.
- PNG: original lossless optimizer (lodepng + zlib/Zopfli) and original palette quantizer; animated PNG metadata filtering.
- GIF: original optimizer with frame-difference cropping and lossy LZW; every composited frame verified.
- SVG: native minifier with external-reference and entity rejection; rendering verified.
- WebP (libwebp 1.6.0), HEIC and AVIF (ImageIO, lossy only), TIFF (lossless, multi-page).
- Replace Safely with byte-exact recovery store, Save Beside and Export to Folder; permission-recovery sheet for sandboxed folders.
- Separate metadata categories, privacy preset, orientation and color-profile policies.
- Before/after comparison with split, difference, zoom and background controls.
- Finder Quick Action, Services menu item, Share extension, Dock/Open With, AppleScript, App Intents and the `dietimage` command-line tool.
- Adaptive concurrency (thermal, memory pressure, Low Power Mode, background) and bounded memory budget.
- Sparkle 2 update infrastructure, dormant until a feed and EdDSA public key are configured.
- Measured performance (Docs/Performance.md): 1,000 images insert in under half a second and optimize without main-thread stalls over 50 ms; idle CPU stays near zero; a 1.7 GB folder stays responsive.
