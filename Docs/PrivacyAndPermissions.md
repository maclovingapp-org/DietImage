# Privacy and Permissions

Diet Image processes images entirely on the Mac. It has no accounts,
analytics, advertising, telemetry, crash reporting or cloud storage. It never
uploads images, metadata, file paths, previews or diagnostics. The only
network traffic is MaclovingKit's: Sparkle checking
`https://macloving.app/api/v1/apps/dietimage/appcast.xml` (with the app's
version) and downloading signed updates, and "Report a Problem…", which opens
macloving.app/support in the browser. Diet Image is a free Macloving app, so it
never signs in or checks a licence.

## Entitlements

### Diet Image.app (`Config/DietImage.entitlements`)

| Entitlement | Why |
|---|---|
| `com.apple.security.app-sandbox` | The app runs in the App Sandbox. |
| `com.apple.security.files.user-selected.read-write` | Read and replace the images and folders the user drops, opens, or sends via Finder/Services/Share, and write Save Beside / Export outputs into folders the user chooses. |
| `com.apple.security.files.bookmarks.app-scope` | Security-scoped bookmarks for (1) folders the user explicitly asks Diet Image to remember, (2) the chosen export folder, and (3) recovery records so "Revert to Original" and crash recovery keep working after relaunch. |
| `com.apple.security.network.client` | MaclovingKit's update checks against macloving.app. Images are never sent anywhere. |
| `keychain-access-groups` (`YOURTEAMID.com.airlystudio.macloving`) | The Keychain group shared by all Macloving apps (installation ID), so one Mac counts once. |
| `com.apple.security.temporary-exception.mach-lookup.global-name` (`$(PRODUCT_BUNDLE_IDENTIFIER)-spks`, `-spki`) | Lets Sparkle hand an update to its installer from inside the sandbox. |

### Extensions (`Config/Extension.entitlements`)

| Entitlement | Why |
|---|---|
| `com.apple.security.app-sandbox` | Required for app extensions. |
| `com.apple.security.files.user-selected.read-only` | Read the items Finder or the sharing app hands to the extension before passing them to Diet Image. |

### Helper executables and command-line tool

The optimizer engines in `Contents/Helpers` carry no entitlements. When the
app launches them they inherit the app's sandbox, so they can only touch the
app-owned working copies in its temporary folder. They are signed with the
hardened runtime. The `dietimage` command-line tool is not sandboxed (a CLI
must accept arbitrary paths from the shell) and only acts on paths passed on
its command line. Its only entitlement is the `application-identifier` that
Xcode assigns when signing, which grants no access.

Release builds never carry the debugger-attach entitlement
(`get-task-allow`). `Scripts/verify_bundle.sh` checks the app, both extensions
and every helper for it.

## Permissions intentionally not requested

| Not requested | Why it isn't needed |
|---|---|
| Full Disk Access | Users choose files and folders; the sandbox grants exactly those. |
| `files.all` / Downloads / Pictures folder entitlements | User selection covers every workflow. |
| Accessibility | No control of other apps. |
| Screen Recording | Nothing is captured. |
| Input Monitoring | No keyboard monitoring. |
| Camera / Microphone | Not used. |
| Contacts / Calendars / Reminders / Photos library | Not used. Photos can share exported files through the Share extension. |
| Location Services | Not used; location metadata is only removed, never read for use. |
| Automation (Apple Events to other apps) | Diet Image does not script other apps. It *can be scripted* (AppleScript dictionary), which needs no entitlement. |
| Network client | No network use without a configured update feed. |
| Administrator privileges | No privileged helper; the CLI is never installed into `/usr/local/bin` automatically. |
| App Groups | Extensions hand files to the app through Launch Services, so no shared container is needed. |
| `cs.disable-library-validation` | Not used; see "Local builds" below. |

## Permission-denied recovery

When macOS refuses an operation, Diet Image shows a sheet that states:

1. what Diet Image tried (e.g. "Create optimized copies inside “Screenshots”");
2. why macOS blocked it (e.g. "You gave Diet Image the files, not their folder");
3. the narrowest access needed (that one folder or file);
4. a button that opens an open panel pre-pointed at exactly that item;
5. for protected locations, the path System Settings ▸ Privacy & Security ▸ Files & Folders,
   and a button that opens that pane via its public `x-apple.systempreferences` URL;
6. that Full Disk Access is not needed; and
7. how to revoke access later (Files & Folders, or Settings ▸ Files & Recovery ▸ Revoke Access).

After the user grants access, the affected items are retried automatically.
This flow was exercised in the running app (Save Beside with file-only access).

## Remembered folders

Remembered folders are stored as security-scoped bookmarks in the app's
preferences. Access is started through `SecurityScopeLedger`, which calls
`startAccessingSecurityScopedResource()` once per URL and
`stopAccessingSecurityScopedResource()` when the last user ends (unit-tested
for nesting, unbalanced ends and thrown errors). Stale bookmarks are refreshed
when possible and otherwise flagged with a **Reauthorize…** button. **Revoke
Access** deletes the bookmark.

## Data stored locally

| Data | Location (inside the sandbox container) | Contents |
|---|---|---|
| Settings | `Library/Preferences` | Preferences only. |
| Recovery store | `Library/Application Support/DietImage/Recovery/` | Byte-exact copies of replaced originals plus one small JSON record per original (path, hash, bookmark). Bounded by age and size (default 7 days / 2 GB). |
| Known-optimal cache | `Library/Caches/DietImage/known-optimal.json` | SHA-256 keys only. |
| Work files | `tmp/DietImage-Work/` | Per-job working copies, deleted after each job; stale folders are removed at launch. |

Logs use `os.Logger` with file paths marked private. Exported reports and
diagnostics redact paths by default (Settings ▸ Advanced).

## Signing and the hardened runtime

Every build is signed with the Studio Developer ID Application
certificate (your team), and every target (app, extensions, frameworks, engines and CLI)
runs with the hardened runtime; library validation accepts the embedded
frameworks because all code shares that Team ID. A stable signing identity
also lets macOS remember privacy decisions across rebuilds. Copies for
other Macs are re-signed with a secure timestamp and notarized by
`Scripts/notarize.sh` (see `Docs/ReleaseProcess.md`).

## Apple Mail

macOS 26 offers no public extension point for processing Mail attachments
(Mail extensions cover composing, actions, content blocking and security only).
Diet Image therefore does not integrate with Mail directly; users can save or
drag attachments to Diet Image, or use **Share ▸ Diet Image** where the
sharing app offers files.
