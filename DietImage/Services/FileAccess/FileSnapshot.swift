import Darwin
import Foundation

/// Immutable, Sendable snapshot of everything Diet Image must know about a
/// source file before touching it: identity, size, dates, permissions, flags,
/// hard-link count and extended attributes.
public struct FileSnapshot: Sendable, Hashable {
    public var url: URL
    public var identity: FileIdentity
    public var size: Int64
    public var mode: mode_t
    public var ownerID: uid_t
    public var groupID: gid_t
    public var flags: UInt32
    public var linkCount: Int
    public var creationDate: Date?
    public var modificationDate: Date
    public var extendedAttributes: [String: Data]
    public var isRegularFile: Bool

    /// True when the user immutable flag (Finder "Locked") is set.
    public var isLocked: Bool { flags & UInt32(UF_IMMUTABLE) != 0 || flags & UInt32(SF_IMMUTABLE) != 0 }

    /// Maximum total size of extended attributes captured for restoration.
    public static let maximumAttributeBytes = 8 * 1024 * 1024

    public static func capture(_ url: URL, includeAttributes: Bool = true) throws -> FileSnapshot {
        var info = stat()
        let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &info)
        }
        guard status == 0 else { throw posixFailure(errno, url: url) }
        let isRegular = (info.st_mode & S_IFMT) == S_IFREG
        let values = try? url.resourceValues(forKeys: [.creationDateKey])
        return FileSnapshot(
            url: url,
            identity: FileIdentity(device: UInt64(bitPattern: Int64(info.st_dev)), inode: UInt64(info.st_ino)),
            size: Int64(info.st_size),
            mode: info.st_mode & 0o7777,
            ownerID: info.st_uid,
            groupID: info.st_gid,
            flags: info.st_flags,
            linkCount: Int(info.st_nlink),
            creationDate: values?.creationDate,
            modificationDate: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000),
            extendedAttributes: includeAttributes && isRegular ? (try? ExtendedAttributes.read(url)) ?? [:] : [:],
            isRegularFile: isRegular
        )
    }

    /// Identity of the file a URL resolves to (following symlinks).
    public static func identity(of url: URL) -> FileIdentity? {
        var info = stat()
        let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return stat(path, &info)
        }
        guard status == 0 else { return nil }
        return FileIdentity(device: UInt64(bitPattern: Int64(info.st_dev)), inode: UInt64(info.st_ino))
    }

    public static func size(of url: URL) throws -> Int64 {
        var info = stat()
        let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return stat(path, &info)
        }
        guard status == 0 else { throw posixFailure(errno, url: url) }
        return Int64(info.st_size)
    }

    static func posixFailure(_ code: Int32, url: URL) -> ItemFailure {
        switch code {
        case ENOENT: ItemFailure(kind: .fileMissing, message: "The file no longer exists.",
                                 recovery: "It may have been moved, renamed or deleted. Add it again from its new location.")
        case EACCES, EPERM: ItemFailure(kind: .accessDenied, message: "macOS blocked access to the file.",
                                        recovery: "Choose the file or its folder again so Diet Image is allowed to open it.")
        case ENOSPC: ItemFailure(kind: .outOfSpace, message: "The disk is full.",
                                 recovery: "Free up space on the destination volume and retry.")
        case EROFS: ItemFailure(kind: .readOnly, message: "The volume is read-only.",
                                recovery: "Use Save Beside or Export to a writable folder instead.")
        default: ItemFailure(kind: .internalError, message: String(cString: strerror(code)))
        }
    }
}

/// Reads and writes extended attributes (Finder tags, labels, quarantine,
/// "where from", resource forks are skipped).
public enum ExtendedAttributes {
    public static let finderTagKeys: Set<String> = [
        "com.apple.metadata:_kMDItemUserTags", "com.apple.FinderInfo",
    ]

    public static func read(_ url: URL) throws -> [String: Data] {
        url.withUnsafeFileSystemRepresentation { rawPath -> [String: Data] in
            guard let path = rawPath else { return [:] }
            let length = listxattr(path, nil, 0, XATTR_NOFOLLOW)
            guard length > 0 else { return [:] }
            var names = [CChar](repeating: 0, count: length)
            guard listxattr(path, &names, length, XATTR_NOFOLLOW) == length else { return [:] }
            var result: [String: Data] = [:]
            var total = 0
            let parts = names.split(separator: 0, omittingEmptySubsequences: true)
            for part in parts {
                let name = String(decoding: part.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if name == "com.apple.ResourceFork" { continue }
                let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
                guard size >= 0, total + size <= FileSnapshot.maximumAttributeBytes else { continue }
                var buffer = [UInt8](repeating: 0, count: size)
                let read = getxattr(path, name, &buffer, size, 0, XATTR_NOFOLLOW)
                guard read == size else { continue }
                result[name] = Data(buffer)
                total += size
            }
            return result
        }
    }

    /// Applies attributes; returns the names that could not be written.
    @discardableResult
    public static func write(_ attributes: [String: Data], to url: URL) -> [String] {
        var failures: [String] = []
        url.withUnsafeFileSystemRepresentation { rawPath in
            guard let path = rawPath else { failures = Array(attributes.keys); return }
            for (name, value) in attributes {
                let status = value.withUnsafeBytes { buffer in
                    setxattr(path, name, buffer.baseAddress, buffer.count, 0, XATTR_NOFOLLOW)
                }
                if status != 0 { failures.append(name) }
            }
        }
        return failures
    }

    /// Attributes owned by macOS (provenance tracking, sandbox quarantine and
    /// access-control lists). Apps cannot set them; the system manages them on
    /// every file, so they are neither copied nor reported as lost.
    public static let systemManaged: Set<String> = [
        "com.apple.provenance", "com.apple.quarantine", "com.apple.macl", "com.apple.rootless",
        "com.apple.lastuseddate#PS", "com.apple.decmpfs",
    ]

    public static func filtered(_ attributes: [String: Data], policy: ExtendedAttributePolicy) -> [String: Data] {
        let userAttributes = attributes.filter { !systemManaged.contains($0.key) }
        switch policy {
        case .preserveAll: return userAttributes
        case .preserveFinderTagsOnly: return userAttributes.filter { finderTagKeys.contains($0.key) }
        case .removeAll: return [:]
        }
    }
}
