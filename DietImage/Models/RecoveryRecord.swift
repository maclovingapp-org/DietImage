import Foundation

/// Canonical identity of a file on disk: device + inode. Two URLs that reach the
/// same file (aliases through symlinks, different spellings, hard links) share
/// an identity, which is what duplicate detection uses.
public struct FileIdentity: Sendable, Hashable, Codable, CustomStringConvertible {
    public var device: UInt64
    public var inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }

    public var description: String { "\(device):\(inode)" }
}

/// A saved original that can be restored with "Revert to Original".
public struct RecoveryRecord: Sendable, Hashable, Codable, Identifiable {
    public enum Status: String, Sendable, Codable, Hashable {
        /// The original was captured but the batch is still running.
        case pending
        /// The optimized file was committed; the original is recoverable.
        case committed
        /// The user reverted; the stored copy is kept until retention expires.
        case reverted
    }

    public var id: UUID
    public var batchID: UUID
    public var createdAt: Date
    public var originalPath: String
    public var fileName: String
    public var storedFileName: String
    public var originalSize: Int64
    public var optimizedSize: Int64?
    public var sha256: String
    public var status: Status
    /// Security-scoped bookmark for the committed file, created after commit so
    /// Revert works after relaunch. Stored only in the app's container.
    public var bookmark: Data?
    public var trashedCopyURL: URL?

    public init(id: UUID = UUID(), batchID: UUID, createdAt: Date = Date(), originalPath: String, fileName: String,
                storedFileName: String, originalSize: Int64, optimizedSize: Int64? = nil, sha256: String,
                status: Status = .pending, bookmark: Data? = nil, trashedCopyURL: URL? = nil) {
        self.id = id
        self.batchID = batchID
        self.createdAt = createdAt
        self.originalPath = originalPath
        self.fileName = fileName
        self.storedFileName = storedFileName
        self.originalSize = originalSize
        self.optimizedSize = optimizedSize
        self.sha256 = sha256
        self.status = status
        self.bookmark = bookmark
        self.trashedCopyURL = trashedCopyURL
    }
}

/// Retention settings for the recovery store.
public struct RecoveryRetention: Codable, Sendable, Hashable {
    public var maximumAgeDays: Int
    public var maximumBytes: Int64

    public init(maximumAgeDays: Int = 7, maximumBytes: Int64 = 2 * 1024 * 1024 * 1024) {
        self.maximumAgeDays = maximumAgeDays
        self.maximumBytes = maximumBytes
    }

    public static let ageChoices = [1, 3, 7, 14, 30]
    public static let sizeChoices: [Int64] = [512, 1024, 2048, 5120, 10240].map { Int64($0) * 1024 * 1024 }
}
