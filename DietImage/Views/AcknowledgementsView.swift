import AppKit
import DietImageKit
import SwiftUI

/// Help ▸ Acknowledgements: the open-source software bundled with Diet Image and its licenses.
struct AcknowledgementsView: View {
    var body: some View {
        ScrollView {
            AcknowledgementsList()
                .padding(24)
        }
        .frame(width: 520, height: 420)
        .accessibilityIdentifier("acknowledgements")
    }
}

/// Third-party notices read from the bundled dependency manifest and license
/// texts (`Docs/Licenses`, copied into the app as `Licenses`).
struct AcknowledgementsList: View {
    struct Entry: Decodable, Identifiable {
        var name: String
        var version: String
        var license: String
        var purpose: String
        var licenseFile: String
        var source: String
        var id: String { name }
    }

    struct Manifest: Decodable { var dependencies: [Entry] }

    @State private var entries: [Entry] = []
    @State private var expanded: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Diet Image includes the following open-source software. Their licenses permit redistribution; the full texts follow.")
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(entries) { entry in
                DisclosureGroup(isExpanded: Binding(get: { expanded == entry.id }, set: { expanded = $0 ? entry.id : nil })) {
                    ScrollView {
                        Text(licenseText(entry))
                            .font(.subheadline.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 160)
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(entry.name) \(entry.version)").font(.body.weight(.medium))
                        Text("\(entry.license) · \(entry.purpose)").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            if entries.isEmpty {
                Text("The dependency manifest is missing from this build.").foregroundStyle(Theme.failure)
            }
        }
        .task { load() }
    }

    private func load() {
        guard let url = Bundle.main.url(forResource: "DependencyManifest", withExtension: "json", subdirectory: "Licenses"),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { return }
        entries = manifest.dependencies
    }

    private func licenseText(_ entry: Entry) -> String {
        guard let url = Bundle.main.url(forResource: (entry.licenseFile as NSString).deletingPathExtension,
                                        withExtension: (entry.licenseFile as NSString).pathExtension, subdirectory: "Licenses"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "License text missing." }
        return text
    }
}

struct HelpView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Diet Image Help").font(.title.weight(.semibold)).accessibilityAddTraits(.isHeader)
                helpSection("Getting started", """
                Drop images or folders on the window or the Dock icon, or press ⌘O. With “Start automatically” on, optimization begins right away. Every result is decoded and checked before a file is written.
                """)
                helpSection("Presets", """
                Balanced is the default: files get smaller with no visible change. Lossless never changes pixels; Smallest compresses hardest. Lossy results must stay above a visual-similarity threshold. In Settings ▸ Quality you can choose a level for each format (JPEG, PNG, GIF, WebP, HEIC, AVIF, SVG); mixing levels selects the Custom preset.
                """)
                helpSection("What happens to originals", """
                Replace Original swaps in the optimized file atomically and keeps the original in the recovery store (Image ▸ Revert to Original). Save Beside writes photo.min.jpg next to the original. Export to Folder mirrors your folders elsewhere. If nothing smaller and valid is found, the file is marked “Already optimal” and left untouched.
                """)
                helpSection("Keyboard", """
                Space: Quick Look · ⌘R: Start or Pause · ⌘.: Stop All · ⌘A then Delete (or ⌘⌫): Remove from the queue (files are never deleted) · ⌥⌘⌫: Remove Finished · ⌥⌘R: Optimize Again · ⌃⌘R: Reveal in Finder · ⌥⌘I: Inspector · ⌥⌘↑ and ⌥⌘↓: Reorder waiting items.
                """)
                helpSection("Permissions", """
                Diet Image only accesses files and folders you choose. If macOS blocks saving beside an original, Diet Image asks you to choose that one folder and nothing more. Full Disk Access is never needed.
                """)
                helpSection("Command line", """
                The bundled tool lives inside the app at Contents/Helpers/dietimage. Run it with --help. Settings ▸ Integrations can copy a ready-to-use shell alias.
                """)
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func helpSection(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(body).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct RecoveryBrowserView: View {
    @Environment(AppModel.self) private var model
    @State private var records: [RecoveryRecord] = []
    @State private var selection: Set<UUID> = []
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recovery Store").font(.title3.weight(.semibold))
                    Text("\(records.count) originals · \(Formatting.bytes(records.reduce(0) { $0 + $1.originalSize })) · kept \(model.settings.settings.retention.maximumAgeDays) days")
                        .font(.body).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Revert Selected") { Task { await revertSelected() } }
                    .disabled(selection.isEmpty)
                Button("Show Original Copy") { reveal() }
                    .disabled(selection.count != 1)
            }
            .padding(16)
            Divider()
            if records.isEmpty {
                ContentUnavailableView("No saved originals", systemImage: "arrow.uturn.backward.circle",
                                       description: Text("Originals replaced with Replace Original appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(records, selection: $selection) {
                    TableColumn("Name") { Text($0.fileName) }
                    TableColumn("Location") { Text(Formatting.abbreviatePath(($0.originalPath as NSString).deletingLastPathComponent)).foregroundStyle(.secondary) }
                    TableColumn("Saved") { Text(Formatting.date($0.createdAt)) }.width(150)
                    TableColumn("Original") { Text(Formatting.bytes($0.originalSize)).monospacedDigit() }.width(80)
                    TableColumn("Optimized") { record in Text(record.optimizedSize.map { Formatting.bytes($0) } ?? "–").monospacedDigit() }.width(80)
                    TableColumn("Status") { Text(statusText($0.status)) }.width(90)
                }
            }
            if let message {
                Text(message).font(.body).padding(12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task { await reload() }
    }

    private func statusText(_ status: RecoveryRecord.Status) -> String {
        switch status {
        case .pending: "In progress"
        case .committed: "Recoverable"
        case .reverted: "Reverted"
        }
    }

    private func reload() async { records = await RecoveryStore.shared.allRecords() }

    private func revertSelected() async {
        var restored = 0
        var failures: [String] = []
        for record in records where selection.contains(record.id) {
            guard let bookmark = record.bookmark, case .resolved(let url, _) = Bookmarks.resolve(bookmark) else {
                failures.append("\(record.fileName): access to the original location expired")
                continue
            }
            let started = url.startAccessingSecurityScopedResource()
            defer { if started { url.stopAccessingSecurityScopedResource() } }
            do {
                try await AtomicFileCommitter(recoveryStore: .shared).revert(record: record, destination: url)
                restored += 1
            } catch let failure as ItemFailure {
                failures.append("\(record.fileName): \(failure.message)")
            } catch {
                failures.append("\(record.fileName): \(error.localizedDescription)")
            }
        }
        message = failures.isEmpty ? "Restored \(restored) original\(restored == 1 ? "" : "s")." : failures.joined(separator: "\n")
        await reload()
    }

    private func reveal() {
        guard let id = selection.first, let record = records.first(where: { $0.id == id }) else { return }
        Task {
            let url = await RecoveryStore.shared.storedFileURL(for: record)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}
