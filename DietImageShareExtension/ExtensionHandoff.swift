import AppKit
import UniformTypeIdentifiers

/// Shared by the Quick Action and Share extensions: collects file URLs from
/// the extension items and hands them to the containing Diet Image app via
/// Launch Services (the same path as "Open With"), which grants the app access
/// to exactly those files. Nothing is copied or uploaded.
enum ExtensionHandoff {
    static let supportedExtensions: Set<String> = ["jpg", "jpeg", "jpe", "jfif", "png", "apng", "gif", "svg", "webp", "avif",
                                                   "heic", "heif", "hif", "tif", "tiff"]

    static var containingAppURL: URL {
        // <App>.app/Contents/PlugIns/<Extension>.appex
        Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Loads file URLs (and, for data-only items, writes the data to a file in
    /// the extension's own temporary folder).
    static func collectURLs(from items: [NSExtensionItem]) async -> [URL] {
        var urls: [URL] = []
        for item in items {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                   let url = await loadFileURL(provider) {
                    urls.append(url)
                } else if let url = await writeImageData(provider) {
                    urls.append(url)
                }
            }
        }
        return urls
    }

    static func loadFileURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { @Sendable url, _ in
                continuation.resume(returning: url)
            }
        }
    }

    static func writeImageData(_ provider: NSItemProvider) async -> URL? {
        let candidates: [UTType] = [.png, .jpeg, .gif, .heic, .webP, .tiff, .svg, .image]
        guard let type = candidates.first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) else {
            return nil
        }
        let data: Data? = await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(for: type) { @Sendable data, _ in continuation.resume(returning: data) }
        }
        guard let data else { return nil }
        let folder = FileManager.default.temporaryDirectory.appending(path: "Shared-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = (provider.suggestedName ?? "Shared Image") + "." + (type.preferredFilenameExtension ?? "png")
        let url = folder.appending(path: name)
        do {
            try data.write(to: url)
            return url
        } catch {
            return nil
        }
    }

    static func openInApp(_ urls: [URL]) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.open(urls, withApplicationAt: containingAppURL, configuration: configuration)
    }
}
