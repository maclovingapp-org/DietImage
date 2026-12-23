import AppKit
import Foundation
import ImageIO
import DietImageKit
import MaclovingKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Where the sidebar points the main content.
enum SidebarSelection: Hashable {
    case filter(QueueFilter)
    case folder(UUID)
}

/// Transient UI state shared between the window, menus and inspector.
@MainActor
@Observable
final class UIState {
    var sidebarSelection: SidebarSelection? = .filter(.all)
    var selection: Set<UUID> = []
    var search = ""
    /// Edit ▸ Find bumps this; the top bar moves focus to its search field.
    var searchFocusRequests = 0
    var sortKey: QueueSortKey = .queueOrder
    var sortAscending = true
    var showInspector = false
    var quickLookURL: URL?
    var showSizeAndFormat = false
    var alert: AppAlert?
    var dataURLConfirmation: DataURLConfirmation?
    var toast: String?

    var filter: QueueFilter {
        if case .filter(let filter) = sidebarSelection { return filter }
        return .all
    }
}

/// What the current selection allows, for menu validation.
struct SelectionStatus: Equatable {
    var stop = false
    var retry = false
    var optimizeAgain = false
    var removeFinished = false
    var revert = false
}

struct AppAlert: Identifiable {
    let id = UUID()
    var title: String
    var message: String
}

struct DataURLConfirmation: Identifiable {
    let id = UUID()
    var url: URL
    var byteCount: Int
}

@MainActor
@Observable
final class AppModel {
    let settings: SettingsStore
    let queue: QueueStore
    let folders: FolderAccessStore
    /// Macloving: updates from macloving.app and Report a Problem. Diet Image is free,
    /// so it never signs in or checks a licence.
    let macloving: Macloving
    let updates: UpdateController
    let ui = UIState()
    var openWindowAction: OpenWindowAction?
    private(set) var engineStatuses: [EngineStatus] = []
    private(set) var selectionStatus = SelectionStatus()
    /// Totals for a multi-item selection (inspector), refreshed with selectionStatus.
    private(set) var selectionSummary = QueueLogic.Summary()

    init() {
        let settings = SettingsStore()
        self.settings = settings
        self.queue = QueueStore(settingsStore: settings)
        self.folders = FolderAccessStore()
        let macloving = Macloving(appSlug: "dietimage")
        self.macloving = macloving
        self.updates = UpdateController(updates: macloving.updates, settings: settings)
    }

    static let supportedContentTypes: [UTType] = ImageFormat.allCases.map(\.utType) + [.folder]

    // MARK: Engines

    func refreshEngineStatuses() async {
        engineStatuses = await EngineRegistry.shared.allStatuses()
    }

    // MARK: Opening

    func presentOpenPanel(folders chooseFolders: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !chooseFolders
        panel.canChooseDirectories = chooseFolders
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.prompt = chooseFolders ? "Add Folder" : "Add"
        panel.message = chooseFolders ? "Choose folders to optimize. Subfolders are included."
            : "Choose images to optimize."
        if !chooseFolders { panel.allowedContentTypes = ImageFormat.allCases.map(\.utType) }
        panel.begin { [weak self] response in
            guard response == .OK, let self else { return }
            let urls = panel.urls
            if chooseFolders && self.settings.settings.rememberAddedFolders { urls.forEach { self.folders.remember($0) } }
            self.queue.add(urls)
        }
    }

    func chooseExportFolder(completion: (() -> Void)? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Export Folder"
        panel.message = "Optimized copies will be written here, mirroring the folders you add."
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            self.queue.setExportFolder(url)
            completion?()
        }
    }

    /// Re-grants access for a permission issue with the narrowest possible scope.
    func resolvePermission(_ issue: PermissionIssue) {
        let panel = NSOpenPanel()
        switch issue.kind {
        case .folderWriteAccess, .exportFolder:
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.directoryURL = issue.location
            panel.prompt = "Grant Access"
            panel.message = issue.kind == .exportFolder
                ? "Choose the export folder again so Diet Image can write optimized copies there."
                : "Select “\(issue.location.lastPathComponent)” so Diet Image can save optimized copies beside the originals."
            panel.canCreateDirectories = issue.kind == .exportFolder
        case .readAccess:
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.directoryURL = issue.location.deletingLastPathComponent()
            panel.nameFieldStringValue = issue.location.lastPathComponent
            panel.prompt = "Choose"
            panel.message = "Select “\(issue.location.lastPathComponent)” again so Diet Image can open it."
        }
        panel.begin { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url else { return }
            if self.settings.settings.rememberAddedFolders, issue.kind == .folderWriteAccess { self.folders.remember(url) }
            self.queue.resolvePermission(issue, grantedURL: url)
        }
    }

    // MARK: Selection actions

    /// Resolved by ID lookup (O(selection)) so views and menus never observe
    /// every item in the queue just to know what is selected.
    var selectedItems: [QueueItem] {
        ui.selection.compactMap { queue.item($0) }.sorted { $0.order < $1.order }
    }

    func refreshSelectionStatus() {
        var status = SelectionStatus()
        var summary = QueueLogic.Summary()
        let summarize = ui.selection.count > 1
        for id in ui.selection {
            guard let item = queue.item(id) else { continue }
            let state = item.state
            if state.isProcessing || item.kind == .waiting { status.stop = true }
            if state.canRetry { status.retry = true }
            if state.isTerminal { status.optimizeAgain = true }
            if state.succeeded { status.removeFinished = true }
            if let result = item.result, result.committed, result.recoveryRecordID != nil { status.revert = true }
            if summarize {
                summary.apply(state: item.kind, originalSize: item.summaryOriginalSize, resultSize: item.resultSize, sign: 1)
            }
        }
        if status != selectionStatus { selectionStatus = status }
        if summary != selectionSummary { selectionSummary = summary }
    }

    func reveal(_ ids: Set<UUID>? = nil) {
        let targets = (ids ?? ui.selection).compactMap { queue.item($0)?.primaryURL }
        guard !targets.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(targets)
    }

    func quickLook() {
        guard let first = selectedItems.first else { return }
        ui.quickLookURL = ui.quickLookURL == nil ? first.primaryURL : nil
    }

    func copyFiles(_ ids: Set<UUID>? = nil) {
        let urls = (ids ?? ui.selection).compactMap { queue.item($0)?.primaryURL }
        guard !urls.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
    }

    func copyPaths() {
        let paths = selectedItems.map { $0.primaryURL.path(percentEncoded: false) }
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    /// File reading, the TIFF fallback and base64 encoding run off the main
    /// thread; only the pasteboard write happens here.
    func copyOptimizedImage() {
        guard let item = selectedItems.first else { return }
        let url = item.primaryURL
        let type = item.result?.outputFormat.utType ?? item.format?.utType ?? .image
        let name = item.fileName
        Task {
            let payload = await Task.detached(priority: .userInitiated) { () -> (Data, Data?)? in
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                let needsTIFF = type != .png && type != .tiff
                return (data, needsTIFF ? Self.tiffData(from: data) : nil)
            }.value
            guard let (data, tiff) = payload else {
                ui.alert = AppAlert(title: "The image couldn't be copied", message: "“\(name)” couldn't be read.")
                return
            }
            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
            if let tiff { pasteboardItem.setData(tiff, forType: .tiff) }
            pasteboardItem.setString(url.absoluteString, forType: .fileURL)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([pasteboardItem])
            ui.toast = "Copied \(name)"
        }
    }

    /// TIFF for apps that don't read the image's own pasteboard type.
    nonisolated private static func tiffData(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.tiff.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    static let dataURLWarningThreshold = 100 * 1024

    func copyDataURL(confirmed: Bool = false) {
        guard let item = selectedItems.first else { return }
        let url = item.primaryURL
        let size = (try? FileSnapshot.size(of: url)) ?? 0
        if !confirmed && size > Self.dataURLWarningThreshold {
            ui.dataURLConfirmation = DataURLConfirmation(url: url, byteCount: Int(size))
            return
        }
        let mime = (item.result?.outputFormat ?? item.format)?.utType.preferredMIMEType ?? "application/octet-stream"
        Task {
            let string = await Task.detached(priority: .userInitiated) { () -> String? in
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                return "data:\(mime);base64," + data.base64EncodedString()
            }.value
            guard let string else {
                ui.alert = AppAlert(title: "The data URL couldn't be created",
                                    message: "“\(url.lastPathComponent)” couldn't be read.")
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(string, forType: .string)
            ui.toast = "Copied data URL (\(Formatting.bytes(Int64(string.utf8.count))))"
        }
    }

    func paste() {
        let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self],
                                                    options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        queue.add(urls)
    }

    func revertSelected() {
        let ids = ui.selection
        Task {
            let errors = await queue.revert(ids)
            if !errors.isEmpty {
                ui.alert = AppAlert(title: "Some files couldn't be reverted", message: errors.joined(separator: "\n"))
            }
        }
    }

    func exportReport() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText, .json]
        panel.nameFieldStringValue = "Diet Image Report.csv"
        panel.message = "Choose CSV for spreadsheets or JSON for scripts (set by the file extension)."
        let rows = ui.selection.isEmpty ? queue.snapshots() : queue.snapshots(for: ui.selection)
        let options = ReportExporter.Options(includeFullPaths: !settings.settings.redactPathsInLogs,
                                             presetName: settings.selectedPreset.name,
                                             outputMode: settings.settings.outputMode)
        let version = BuildInfo.current.displayVersion
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                if url.pathExtension.lowercased() == "json" {
                    try ReportExporter.json(rows, options: options, version: version).write(to: url, options: .atomic)
                } else {
                    try Data(ReportExporter.csv(rows, options: options).utf8).write(to: url, options: .atomic)
                }
            } catch {
                self.ui.alert = AppAlert(title: "The report couldn't be saved", message: error.localizedDescription)
            }
        }
    }

    func openWindow(_ id: String) {
        openWindowAction?(id: id)
    }

}
