import AppKit
import DietImageKit
import MaclovingKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Integrations

struct IntegrationsSettingsPane: View {
    @Environment(AppModel.self) private var model

    private var cliURL: URL { Bundle.main.bundleURL.appending(path: "Contents/Helpers/dietimage") }
    private var cliExists: Bool { FileManager.default.isExecutableFile(atPath: cliURL.path) }

    var body: some View {
        Form {
            Section("Finder") {
                IntegrationStatusRow(title: "Quick Action “Optimize with Diet Image”", symbol: "cursorarrow.click.2",
                                     detail: "Appears in Finder's Quick Actions and the Preview pane when enabled under Login Items & Extensions ▸ Finder.",
                                     installed: extensionInstalled("DietImageQuickAction.appex"))
                IntegrationStatusRow(title: "Services menu", symbol: "filemenu.and.selection",
                                     detail: "Finder ▸ Services ▸ Optimize with Diet Image. Manage it in Keyboard ▸ Keyboard Shortcuts ▸ Services.",
                                     installed: true)
                Button("Open Extensions Settings") { openSettings("x-apple.systempreferences:com.apple.ExtensionsPreferences") }
                Button("Open Keyboard Shortcuts Settings") { openSettings("x-apple.systempreferences:com.apple.Keyboard-Settings.extension") }
            }
            Section("Sharing") {
                IntegrationStatusRow(title: "Share extension", symbol: "square.and.arrow.up",
                                     detail: "Receives images from apps with a Share menu and sends them to your queue. Enable it under Login Items & Extensions ▸ Sharing.",
                                     installed: extensionInstalled("DietImageShare.appex"))
                Text("Apple Mail on macOS 26 has no public extension point for processing attachments. Use Share ▸ Diet Image or drag attachments onto the window instead.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Section("Command line") {
                LabeledContent("Location") {
                    Text(Formatting.abbreviatePath(cliURL.path(percentEncoded: false)))
                        .font(.subheadline.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                LabeledContent("Status", value: cliExists ? "Bundled and ready" : "Missing")
                VStack(alignment: .leading, spacing: 4) {
                    Text("Examples").font(.subheadline.weight(.semibold))
                    Text("dietimage optimize --preset lossless --recursive ./assets")
                    Text("dietimage optimize --output-mode export --output ./dist --json images/")
                    Text("dietimage open photo.jpg   # adds to this app's queue")
                }
                .font(.subheadline.monospaced())
                .foregroundStyle(.secondary)
                HStack {
                    Button("Copy Shell Command") { copyShellCommand() }
                    Button("Reveal Tool in Finder") { NSWorkspace.shared.activateFileViewerSelecting([cliURL]) }
                }
                Text("Diet Image never installs into /usr/local/bin. To use `dietimage` anywhere, add an alias to your shell profile yourself. The copied command includes one.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Section("Shortcuts and AppleScript") {
                Label("Optimize Images: returns optimized copies", systemImage: "arrow.down.right.and.arrow.up.left")
                Label("Add Images to Diet Image: adds them to the queue", systemImage: "plus.rectangle.on.rectangle")
                Label("Get Diet Image Queue Status", systemImage: "list.bullet.rectangle")
                Text("AppleScript: tell application \"Diet Image\" to optimize {POSIX file \"/path/image.png\"} · get queue status")
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button("Open Shortcuts") {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.shortcuts") {
                        NSWorkspace.shared.openApplication(at: url, configuration: .init())
                    }
                }
            }
        }
    }

    private func extensionInstalled(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appending(path: "Contents/PlugIns/\(name)").path)
    }

    private func openSettings(_ string: String) {
        if let url = URL(string: string) { NSWorkspace.shared.open(url) }
    }

    private func copyShellCommand() {
        let path = cliURL.path(percentEncoded: false)
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let command = "alias dietimage=\(quoted)\ndietimage --help"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        model.ui.toast = "Copied shell command"
    }
}

private struct IntegrationStatusRow: View {
    let title: String
    let symbol: String
    let detail: String
    let installed: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).frame(width: 22).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(title)
                    Spacer()
                    Text(installed ? "Installed" : "Not installed")
                        .font(.subheadline)
                        .foregroundStyle(installed ? Theme.success : Theme.failure)
                }
                Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Updates

struct UpdatesSettingsPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var store = model.settings
        let info = BuildInfo.current
        Form {
            Section {
                Label(model.updates.statusText, systemImage: "checkmark.seal")
                    .accessibilityIdentifier("settings.updates.status")
                LabeledContent("Version", value: info.displayVersion)
                LabeledContent("Channel", value: info.channel.capitalized)
                if !info.buildDate.isEmpty { LabeledContent("Build date", value: info.buildDate) }
                if let date = model.updates.lastCheckDate {
                    LabeledContent("Last checked", value: Formatting.date(date))
                }
                Button("Check for Updates Now") { model.updates.checkForUpdates() }
                    .disabled(!model.updates.canCheckForUpdates)
            }
            Section("Preferences") {
                Toggle("Check for updates automatically", isOn: $store.settings.automaticallyCheckForUpdates)
                Toggle("Download updates automatically", isOn: $store.settings.automaticallyDownloadUpdates)
                BetaUpdatesToggle(updates: model.macloving.updates)
            }
            .onChange(of: model.settings.settings) { _, _ in model.updates.applyPreferences() }
            Section("How updates are protected") {
                Text("Updates come from macloving.app through Sparkle 2. Every update must carry a valid EdDSA signature matching the public key built into Diet Image, and installation is rollback-safe. Update checks send only the app's version; your images never leave this Mac.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Reads the kit's beta setting (also in the app menu), so both stay in step.
private struct BetaUpdatesToggle: View {
    @ObservedObject var updates: MaclovingUpdates

    var body: some View {
        Toggle("Get beta updates", isOn: $updates.betaUpdates)
    }
}

// MARK: - Advanced

struct AdvancedSettingsPane: View {
    @Environment(AppModel.self) private var model
    @State private var confirmReset = false
    @State private var cacheCount = 0

    var body: some View {
        @Bindable var store = model.settings
        Form {
            Section("Concurrency") {
                Stepper("Concurrent folder scans: \(store.settings.concurrentScans)", value: $store.settings.concurrentScans, in: 1...4)
                Picker("Concurrent image jobs", selection: $store.settings.manualJobLimit) {
                    Text("Automatic").tag(Int?.none)
                    ForEach(ResourcePolicyCalculator.manualJobChoices, id: \.self) { Text("\($0)").tag(Int?.some($0)) }
                }
                .onChange(of: model.settings.settings.manualJobLimit) { _, _ in model.queue.applyResourceSettings() }
                Text("Thermal and memory limits always apply: Diet Image drops to one job when the Mac is hot or memory is critical, and pauses if thermal state becomes critical.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Section("Folder scanning") {
                Toggle("Include hidden files", isOn: $store.settings.scanOptions.includeHiddenFiles)
                Toggle("Look inside packages and bundles", isOn: $store.settings.scanOptions.descendIntoPackages)
                Toggle("Follow symbolic links (loops are always prevented)", isOn: $store.settings.scanOptions.followSymbolicLinks)
                Stepper("Maximum folder depth: \(store.settings.scanOptions.maximumDepth)",
                        value: $store.settings.scanOptions.maximumDepth, in: 1...128)
                Picker("Ask before adding more than", selection: $store.settings.scanOptions.largeFolderThreshold) {
                    ForEach([1_000, 5_000, 10_000, 25_000, 50_000], id: \.self) { Text(Formatting.count($0) + " images").tag($0) }
                }
            }
            Section("Logs and diagnostics") {
                Toggle("Detailed engine logs", isOn: $store.settings.detailedEngineLogs)
                Toggle("Redact file paths in logs, reports and diagnostics", isOn: $store.settings.redactPathsInLogs)
                Button("Export Diagnostics…") { exportDiagnostics() }
                Text("Diagnostics contain versions, engine checks and settings, never image data. Nothing is sent anywhere.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Section("Caches") {
                LabeledContent("Known-optimal cache", value: "\(cacheCount) entries")
                Button("Reset Caches") {
                    Task {
                        await ResultCache.shared.removeAll()
                        await ThumbnailPipeline.shared.removeAll()
                        cacheCount = await ResultCache.shared.count
                    }
                }
            }
            Section {
                Button("Restore All Settings…", role: .destructive) { confirmReset = true }
            }
        }
        .task { cacheCount = await ResultCache.shared.count }
        .confirmationDialog("Restore all settings to their defaults?", isPresented: $confirmReset) {
            Button("Restore Defaults", role: .destructive) { model.settings.restoreAllSettings() }
        } message: {
            Text("Presets, output behavior and metadata choices return to their defaults. Your queue and recovery store are not affected.")
        }
    }

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Diet Image Diagnostics.json"
        let redact = model.settings.settings.redactPathsInLogs
        let statuses = model.engineStatuses
        let settings = model.settings.settings
        let policy = model.queue.resourcePolicy
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            var payload: [String: Any] = [
                "version": BuildInfo.current.diagnosticVersion,
                "channel": BuildInfo.current.channel,
                "os": ProcessInfo.processInfo.operatingSystemVersionString,
                "processors": ProcessInfo.processInfo.activeProcessorCount,
                "memoryBytes": ProcessInfo.processInfo.physicalMemory,
                "resourcePolicy": policy.explanation,
                "engines": statuses.map { status in
                    ["engine": status.engine.rawValue, "status": status.summary,
                     "path": redact ? (status.path.map { Redaction.redact($0) } ?? "") : (status.path ?? "")]
                },
            ]
            if let data = try? JSONEncoder().encode(settings),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                var cleaned = object
                cleaned["exportFolderBookmark"] = nil
                if redact { cleaned["exportFolderPath"] = (settings.exportFolderPath.map { Redaction.redact($0) }) }
                payload["settings"] = cleaned
            }
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}

// MARK: - Acknowledgements

/// Privacy statement and the bundled engines' licenses. Name, version and links are in the
/// Macloving About window (app menu ▸ About Diet Image).
struct AcknowledgementsSettingsPane: View {
    var body: some View {
        Form {
            Section("Privacy") {
                Text("Diet Image processes images entirely on this Mac. It has no accounts, analytics, advertising or telemetry, and it does not upload images, metadata, file paths or diagnostics.")
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("Acknowledgements") {
                AcknowledgementsList()
            }
        }
    }
}
