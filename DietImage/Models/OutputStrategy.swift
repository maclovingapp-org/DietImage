import Foundation

/// What happens to the original file when an optimized result is committed.
public enum OutputMode: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case replaceSafely
    case saveBeside
    case exportToFolder

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .replaceSafely: "Replace Original"
        case .saveBeside: "Save Beside Original"
        case .exportToFolder: "Export to Folder"
        }
    }

    public var shortTitle: String {
        switch self {
        case .replaceSafely: "Replace Original"
        case .saveBeside: "Save Beside"
        case .exportToFolder: "Export to Folder"
        }
    }

    public var symbolName: String {
        switch self {
        case .replaceSafely: "arrow.triangle.2.circlepath.doc.on.clipboard"
        case .saveBeside: "doc.on.doc"
        case .exportToFolder: "folder.badge.plus"
        }
    }

    public var consequence: String {
        switch self {
        case .replaceSafely:
            "The optimized file takes the original's place, keeping its name, tags and dates. "
                + "The original is kept in Diet Image's recovery store so you can revert."
        case .saveBeside:
            "A new file such as photo.min.jpg is created next to each original. Originals are never touched."
        case .exportToFolder:
            "Optimized copies are written to a folder you choose, mirroring the folder structure you added. "
                + "Originals are never touched."
        }
    }

    public var originalsStatement: String {
        switch self {
        case .replaceSafely: "Originals recoverable"
        case .saveBeside, .exportToFolder: "Originals untouched"
        }
    }
}

public enum CollisionPolicy: String, Codable, Sendable, CaseIterable, Hashable {
    /// Append a number: photo.min 2.jpg
    case keepBothWithNumber
    /// Overwrite a previous Diet Image output with the same name (never an original).
    case overwritePreviousOutput
    /// Skip the file and report it.
    case skip

    public var title: String {
        switch self {
        case .keepBothWithNumber: "Keep both (add a number)"
        case .overwritePreviousOutput: "Replace an existing output file"
        case .skip: "Skip the image"
        }
    }
}

public enum HardlinkPolicy: String, Codable, Sendable, CaseIterable, Hashable {
    /// Update the shared file in place so every link sees the optimized data. The
    /// original is copied to the recovery store first.
    case updateAllLinks
    /// Replace atomically; other hard links keep the old data.
    case breakLink

    public var title: String {
        switch self {
        case .updateAllLinks: "Update every hard link (recoverable)"
        case .breakLink: "Replace only this path (atomic)"
        }
    }
}

public enum RecoveryLocation: String, Codable, Sendable, CaseIterable, Hashable {
    /// Diet Image's own recovery store inside its sandbox container.
    case recoveryStore
    /// Additionally place a copy of each original in the Trash.
    case trashAndRecoveryStore

    public var title: String {
        switch self {
        case .recoveryStore: "Diet Image recovery store"
        case .trashAndRecoveryStore: "Recovery store and a copy in the Trash"
        }
    }
}

/// File-system facts preserved when replacing an original.
public struct PreservationOptions: Codable, Sendable, Hashable {
    public var permissions: Bool
    public var finderTagsAndAttributes: Bool
    public var creationDate: Bool
    public var modificationDate: Bool
    public var hardlinks: HardlinkPolicy

    public init(permissions: Bool = true, finderTagsAndAttributes: Bool = true, creationDate: Bool = true,
                modificationDate: Bool = true, hardlinks: HardlinkPolicy = .updateAllLinks) {
        self.permissions = permissions
        self.finderTagsAndAttributes = finderTagsAndAttributes
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.hardlinks = hardlinks
    }
}

/// Fully resolved output instructions for one item.
public struct OutputPlan: Codable, Sendable, Hashable {
    public var mode: OutputMode
    public var suffix: String
    public var collision: CollisionPolicy
    public var exportRoot: URL?
    /// Path of the item relative to the folder the user added (for export mirroring).
    public var relativeDirectory: String
    public var preservation: PreservationOptions
    public var recovery: RecoveryLocation

    public init(mode: OutputMode, suffix: String = ".min", collision: CollisionPolicy = .keepBothWithNumber,
                exportRoot: URL? = nil, relativeDirectory: String = "", preservation: PreservationOptions = .init(),
                recovery: RecoveryLocation = .recoveryStore) {
        self.mode = mode
        self.suffix = suffix
        self.collision = collision
        self.exportRoot = exportRoot
        self.relativeDirectory = relativeDirectory
        self.preservation = preservation
        self.recovery = recovery
    }
}
