import Foundation

public struct ScanOptions: Sendable, Hashable, Codable {
    public var includeHiddenFiles: Bool
    public var descendIntoPackages: Bool
    public var followSymbolicLinks: Bool
    public var maximumDepth: Int
    /// Count at which the consumer is warned and asked to confirm.
    public var largeFolderThreshold: Int
    public var batchSize: Int

    public init(includeHiddenFiles: Bool = false, descendIntoPackages: Bool = false, followSymbolicLinks: Bool = false,
                maximumDepth: Int = 32, largeFolderThreshold: Int = 10_000, batchSize: Int = 250) {
        self.includeHiddenFiles = includeHiddenFiles
        self.descendIntoPackages = descendIntoPackages
        self.followSymbolicLinks = followSymbolicLinks
        self.maximumDepth = maximumDepth
        self.largeFolderThreshold = largeFolderThreshold
        self.batchSize = batchSize
    }
}

/// A candidate file discovered by a scan.
public struct ScannedFile: Sendable, Hashable {
    public var url: URL
    public var identity: FileIdentity
    public var size: Int64
    /// Directory path relative to the folder the user added ("" for top level).
    public var relativeDirectory: String
    public var rootURL: URL

    public init(url: URL, identity: FileIdentity, size: Int64, relativeDirectory: String, rootURL: URL) {
        self.url = url
        self.identity = identity
        self.size = size
        self.relativeDirectory = relativeDirectory
        self.rootURL = rootURL
    }
}

public struct ScanProgress: Sendable, Hashable {
    public var foldersVisited: Int
    public var filesFound: Int
    public var skippedSymlinks: Int
    public var skippedDepth: Int
    public var skippedUnreadable: Int
}

public enum ScanEvent: Sendable {
    case files([ScannedFile], ScanProgress)
    case progress(ScanProgress)
}

/// Pull-based recursive folder scan. Work happens only when the consumer asks
/// for the next event, which gives natural backpressure between scanning and
/// queue insertion. Symbolic-link loops are impossible: every directory is
/// visited at most once by device/inode identity.
public struct FolderScan: AsyncSequence, Sendable {
    public typealias Element = ScanEvent

    public let root: URL
    public let options: ScanOptions

    public init(root: URL, options: ScanOptions = ScanOptions()) {
        self.root = root
        self.options = options
    }

    public func makeAsyncIterator() -> Iterator { Iterator(root: root, options: options) }

    public struct Iterator: AsyncIteratorProtocol {
        private let root: URL
        private let options: ScanOptions
        private var stack: [(url: URL, depth: Int, relative: String)]
        private var visitedDirectories = Set<FileIdentity>()
        private var progress = ScanProgress(foldersVisited: 0, filesFound: 0, skippedSymlinks: 0, skippedDepth: 0,
                                            skippedUnreadable: 0)
        private var finished = false

        private static let keys: [URLResourceKey] = [
            .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .isHiddenKey, .isRegularFileKey, .fileSizeKey,
        ]

        init(root: URL, options: ScanOptions) {
            self.root = root
            self.options = options
            self.stack = [(root, 0, "")]
            if let identity = FileSnapshot.identity(of: root) { visitedDirectories.insert(identity) }
        }

        public mutating func next() async throws -> ScanEvent? {
            guard !finished else { return nil }
            var batch: [ScannedFile] = []
            while let current = stack.popLast() {
                try Task.checkCancellation()
                visit(current, into: &batch)
                if batch.count >= options.batchSize {
                    return .files(batch, progress)
                }
                if progress.foldersVisited % 64 == 0 {
                    await Task.yield()
                }
            }
            finished = true
            return batch.isEmpty ? .progress(progress) : .files(batch, progress)
        }

        private mutating func visit(_ entry: (url: URL, depth: Int, relative: String), into batch: inout [ScannedFile]) {
            progress.foldersVisited += 1
            let manager = FileManager.default
            var listOptions: FileManager.DirectoryEnumerationOptions = []
            if !options.includeHiddenFiles { listOptions.insert(.skipsHiddenFiles) }
            guard let children = try? manager.contentsOfDirectory(at: entry.url, includingPropertiesForKeys: Self.keys,
                                                                  options: listOptions) else {
                progress.skippedUnreadable += 1
                return
            }
            // Deterministic order: directories are pushed in reverse so traversal
            // follows name order.
            let sorted = children.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            var subdirectories: [(URL, Int, String)] = []
            for child in sorted {
                autoreleasepool {
                    guard let values = try? child.resourceValues(forKeys: Set(Self.keys)) else {
                        progress.skippedUnreadable += 1
                        return
                    }
                    var target = child
                    var isDirectory = values.isDirectory ?? false
                    var isRegular = values.isRegularFile ?? false
                    if values.isSymbolicLink == true {
                        guard options.followSymbolicLinks else {
                            progress.skippedSymlinks += 1
                            return
                        }
                        target = child.resolvingSymlinksInPath()
                        let resolved = try? target.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                        isDirectory = resolved?.isDirectory ?? false
                        isRegular = resolved?.isRegularFile ?? false
                    }
                    if isDirectory {
                        if values.isPackage == true && !options.descendIntoPackages { return }
                        guard entry.depth + 1 <= options.maximumDepth else {
                            progress.skippedDepth += 1
                            return
                        }
                        guard let identity = FileSnapshot.identity(of: target),
                              visitedDirectories.insert(identity).inserted else {
                            progress.skippedSymlinks += 1
                            return
                        }
                        let relative = entry.relative.isEmpty
                            ? child.lastPathComponent
                            : entry.relative + "/" + child.lastPathComponent
                        subdirectories.append((target, entry.depth + 1, relative))
                        return
                    }
                    guard isRegular else { return }
                    guard ImageFormat.scanExtensions.contains(child.pathExtension.lowercased()) else { return }
                    guard let identity = FileSnapshot.identity(of: target) else {
                        progress.skippedUnreadable += 1
                        return
                    }
                    progress.filesFound += 1
                    batch.append(ScannedFile(url: child, identity: identity, size: Int64(values.fileSize ?? 0),
                                             relativeDirectory: entry.relative, rootURL: root))
                }
            }
            for directory in subdirectories.reversed() {
                stack.append((url: directory.0, depth: directory.1, relative: directory.2))
            }
        }
    }
}
