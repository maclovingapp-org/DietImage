import Foundation

/// Computes collision-safe destination paths for Save Beside and Export.
public enum OutputPathPlanner {
    /// Extended attribute marking files created by Diet Image, so the
    /// "replace previous output" collision policy can never overwrite an original.
    public static let outputMarkerAttribute = "com.macloving.dietimage.output"

    public enum PlanError: Error, Sendable, Equatable {
        case collision(String)
        case invalidRelativePath
        case invalidSuffix
    }

    /// Validates a user-provided suffix: must be non-empty, no path separators,
    /// no leading/trailing whitespace, not just dots.
    public static func sanitizedSuffix(_ suffix: String) -> String? {
        let trimmed = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 32 else { return nil }
        guard !trimmed.contains("/"), !trimmed.contains(":"), !trimmed.contains("\0") else { return nil }
        guard trimmed.contains(where: { $0 != "." }) else { return nil }
        return trimmed
    }

    /// Normalizes a relative directory and rejects anything that could escape
    /// the export root (absolute paths, "..", empty components are dropped).
    public static func sanitizedRelativeDirectory(_ relative: String) -> String? {
        guard !relative.hasPrefix("/"), !relative.contains("\0") else { return nil }
        var components: [String] = []
        for component in relative.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." { return nil }
            components.append(String(component))
        }
        return components.joined(separator: "/")
    }

    public static func besideName(for source: URL, suffix: String, outputFormat: ImageFormat) -> String {
        let base = source.deletingPathExtension().lastPathComponent
        let originalExtension = source.pathExtension
        let ext = outputFormat.knownExtensions.contains(originalExtension.lowercased())
            ? originalExtension : outputFormat.preferredExtension
        return base + suffix + (ext.isEmpty ? "" : "." + ext)
    }

    /// Destination next to the original, e.g. photo.min.jpg.
    public static func besideURL(for source: URL, suffix: String, outputFormat: ImageFormat, collision: CollisionPolicy,
                                 fileExists: (URL) -> Bool = defaultExists,
                                 isPreviousOutput: (URL) -> Bool = defaultIsPreviousOutput) throws -> URL {
        guard let suffix = sanitizedSuffix(suffix) else { throw PlanError.invalidSuffix }
        let directory = source.deletingLastPathComponent()
        let name = besideName(for: source, suffix: suffix, outputFormat: outputFormat)
        return try resolveCollision(directory.appending(path: name), policy: collision, fileExists: fileExists,
                                    isPreviousOutput: isPreviousOutput, mustDifferFrom: source)
    }

    /// Destination inside the export root mirroring the added folder structure.
    public static func exportURL(for source: URL, root: URL, relativeDirectory: String, outputFormat: ImageFormat,
                                 collision: CollisionPolicy, fileExists: (URL) -> Bool = defaultExists,
                                 isPreviousOutput: (URL) -> Bool = defaultIsPreviousOutput) throws -> URL {
        guard let relative = sanitizedRelativeDirectory(relativeDirectory) else { throw PlanError.invalidRelativePath }
        var directory = root
        if !relative.isEmpty { directory = directory.appending(path: relative, directoryHint: .isDirectory) }
        let standardizedRoot = root.standardizedFileURL.path
        guard directory.standardizedFileURL.path.hasPrefix(standardizedRoot) else { throw PlanError.invalidRelativePath }
        let base = source.deletingPathExtension().lastPathComponent
        let originalExtension = source.pathExtension
        let ext = outputFormat.knownExtensions.contains(originalExtension.lowercased())
            ? originalExtension : outputFormat.preferredExtension
        let candidate = directory.appending(path: base + (ext.isEmpty ? "" : "." + ext))
        return try resolveCollision(candidate, policy: collision, fileExists: fileExists,
                                    isPreviousOutput: isPreviousOutput, mustDifferFrom: source)
    }

    static func resolveCollision(_ url: URL, policy: CollisionPolicy, fileExists: (URL) -> Bool,
                                 isPreviousOutput: (URL) -> Bool, mustDifferFrom source: URL) throws -> URL {
        let sourcePath = source.standardizedFileURL.path
        func taken(_ url: URL) -> Bool { fileExists(url) || url.standardizedFileURL.path == sourcePath }
        guard taken(url) else { return url }
        switch policy {
        case .skip:
            throw PlanError.collision(url.lastPathComponent)
        case .overwritePreviousOutput:
            if url.standardizedFileURL.path != sourcePath, isPreviousOutput(url) { return url }
            fallthrough
        case .keepBothWithNumber:
            let directory = url.deletingLastPathComponent()
            let base = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension
            for number in 2...9999 {
                let name = "\(base) \(number)" + (ext.isEmpty ? "" : "." + ext)
                let candidate = directory.appending(path: name)
                if !taken(candidate) { return candidate }
                if policy == .overwritePreviousOutput, candidate.standardizedFileURL.path != sourcePath,
                   isPreviousOutput(candidate) { return candidate }
            }
            throw PlanError.collision(url.lastPathComponent)
        }
    }

    public static func defaultExists(_ url: URL) -> Bool {
        var info = stat()
        return url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return lstat(path, &info) == 0
        }
    }

    public static func defaultIsPreviousOutput(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return getxattr(path, outputMarkerAttribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0
        }
    }

    /// The marker's value names the batch and the source, so two images of one
    /// batch that map to the same name (photo.png and photo.jpg, both to WebP)
    /// don't replace each other's output. Earlier versions wrote "1".
    static func outputTag(batchID: UUID, source: URL) -> String {
        batchID.uuidString + " " + Hashing.sha256(Data(source.standardizedFileURL.path.utf8)).prefix(16)
    }

    /// True for an output that may be replaced by the output tagged `tag`.
    static func isReplaceableOutput(_ url: URL, tag: String) -> Bool {
        guard defaultIsPreviousOutput(url) else { return false }
        guard let marker = outputMarker(url), marker != tag else { return true }
        return marker.prefix(36) != tag.prefix(36)
    }

    static func outputMarker(_ url: URL) -> String? {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return nil }
            var buffer = [UInt8](repeating: 0, count: 128)
            let length = getxattr(path, outputMarkerAttribute, &buffer, buffer.count, 0, XATTR_NOFOLLOW)
            return length >= 0 ? String(decoding: buffer.prefix(length), as: UTF8.self) : nil
        }
    }

    static func markAsOutput(_ url: URL, tag: String) {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return }
            let value = Array(tag.utf8)
            setxattr(path, outputMarkerAttribute, value, value.count, 0, XATTR_NOFOLLOW)
        }
    }
}
